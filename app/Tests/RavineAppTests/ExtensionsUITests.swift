import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// Presets, the Extensions panel and the Traffic panels, on the real store against `FakeEngine`
/// (`extension-manifest-and-presets`, `import-then-install`, `reading-maps-and-provider-extensions`).
@Suite @MainActor struct ExtensionsUITests {
    struct Setup {
        let h: Harness
        let computer: UInt64
    }

    /// Runs `body` on a limited computer, set up and settled, with the engine's list of extensions
    /// read, always stopping the harness on exit.
    func withSetup(_ body: @MainActor (Setup) async throws -> Void) async throws {
        let h = Harness()
        do {
            try await h.start()
            h.engine.locked { h.engine.autoFinish = true }
            _ = try #require(await h.store.submitAnswered(.setUpComputer(name: "dev-box", networkMode: .limited)))
            try await h.converge("set up")
            let c = try #require(h.store.projection?.computers.first { $0.name == "dev-box" }?.id)
            #expect(await h.store.loadExtensions())
            try await body(Setup(h: h, computer: c))
        } catch {
            await h.stop()
            throw error
        }
        await h.stop()
    }

    /// Waits until the store reads nothing and no read waits at the gate, releasing every read that
    /// reaches it.
    func drainReads(_ h: Harness) async throws {
        try await h.eventually("every read answered") {
            let gated = h.engine.locked { h.engine.gatedReads }
            for g in gated { h.engine.releaseRead(g.id) }
            return gated.isEmpty && h.store.readsInFlight.byEntry.isEmpty && h.store.readsInFlight.waitedOn.isEmpty
        }
    }

    func row(_ s: Setup) throws -> ComputerRow { try #require(s.h.store.projection?.computer(s.computer)) }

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

    /// Picking a preset fills the Add Host form, and nothing reaches the engine until it is
    /// added: then each host is allowed and the ticked ones read, in order.
    @Test func aHostPresetPrefillsTheFormAndSendsNothingUntilAdded() async throws {
        try await withSetup { s in
            let h = s.h
            let options = ExtensionPresets.hostOptions(h.store.extensionList.value)
            #expect(options.map(\.id) == ["anthropic", "github", "google", "npm", "openai", "pypi"], "shipped presets by name")
            let github = try #require(options.first { $0.id == "github" })
            let seq = h.engine.currentState.seq
            let calls = h.engine.locked { h.engine.clientCalls }

            var draft = HostPresetDraft(option: github, computer: try row(s))
            #expect(draft.rows.map(\.host) == github.hosts)
            #expect(draft.rows.filter(\.read).map(\.host) == ["api.github.com"], "only what the preset reads starts ticked")
            let before = try row(s)
            #expect(draft.rows.allSatisfy { !HostPresetDraft.allowed($0.host, on: before) && !$0.signIn })
            draft.setRead("github.com", true)
            draft.remove("raw.githubusercontent.com")
            #expect(h.engine.currentState.seq == seq && h.engine.locked { h.engine.clientCalls } == calls, "filling the form sends nothing")

            let steps = draft.steps(computer: before)
            #expect(steps.map(\.kind) == [.allowHost, .allowHost, .allowHost, .allowHost, .readHost, .readHost])
            let sequence = h.store.submitInOrder(steps, history: h.store.projection?.history)
            try await h.eventually("added") { h.store.sequences[sequence]?.isDone == true }
            try await h.converge("hosts shown")
            let after = try row(s)
            #expect(Set(after.hosts) == Set(["github.com", "api.github.com", "codeload.github.com", "objects.githubusercontent.com"]))
            #expect(Set(after.readHosts) == Set(["github.com", "api.github.com"]))
            // A host already on the list is shown so and adds nothing again.
            let again = HostPresetDraft(option: github, computer: after)
            #expect(again.rows.filter { HostPresetDraft.allowed($0.host, on: after) }.count == 4)
            #expect(again.steps(computer: after).map(\.kind) == [.allowHost])
            h.checkConverged()
        }
    }

    /// A subscription's sign-in host starts unread even when a pack reads it, and the form warns
    /// once reading is turned on for it. The shared fixture draws the same form.
    @Test func aSubscriptionSignInIsNeverReadByDefault() async throws {
        try await withSetup { s in
            let h = s.h
            guard case .imported = await h.store.importExtension(manifest: try Self.geminiCLI()) else {
                Issue.record("the pack was not imported")
                return
            }
            try await h.eventually("list read again") { ExtensionPresets.hostOptions(h.store.extensionList.value).contains { $0.id == "gemini-cli" } }
            let option = try #require(ExtensionPresets.hostOptions(h.store.extensionList.value).first { $0.id == "gemini-cli" })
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

    /// A secret template fills the name and the hosts and says the variable and the beginning of its
    /// value; it never holds a value. The places it names are not said: Ravine does not keep to them.
    @Test func aSecretTemplatePrefillsTheFormWithNoValue() async throws {
        try await withSetup { s in
            let h = s.h
            let seq = h.engine.currentState.seq
            let options = ExtensionPresets.secretOptions(h.store.extensionList.value)
            let anthropic = try #require(options.first { $0.template.template == "anthropic-api-key" })
            let draft = anthropic.draft
            #expect(draft.name == "anthropic-api-key" && draft.hosts == ["api.anthropic.com"] && draft.envVar == "ANTHROPIC_API_KEY")
            #expect(draft.places == ["header:x-api-key", "authorization:Bearer"] && draft.knownPrefix == "sk-ant-")
            #expect(SecretsDock.templateHint(draft)
                == "Read as ANTHROPIC_API_KEY · Begins with sk-ant-")
            // GitHub's tokens begin in several ways: no beginning is said.
            let github = try #require(options.first { $0.template.template == "github-token" })
            #expect(github.draft.knownPrefix == nil)
            #expect(!SecretsDock.templateHint(github.draft).contains("Begins with"))
            // Nothing of a draft is a value: its fields are names, hosts and hints only.
            #expect(Mirror(reflecting: draft).children.allSatisfy { !($0.value is SecretBytes) })
            #expect(ExtensionPresets.envVar(forSecretNamed: "anthropic-api-key", in: h.store.extensionList.value) == "ANTHROPIC_API_KEY")
            #expect(ExtensionPresets.envVar(forSecretNamed: "stripe", in: h.store.extensionList.value) == nil)
            #expect(h.engine.currentState.seq == seq && h.engine.currentState.secrets.isEmpty, "filling the form sends nothing")
        }
    }

    // -----------------------------------------------------------------------------------------
    // Import, inspect and the lifecycle
    // -----------------------------------------------------------------------------------------

    /// Importing keeps the manifest and changes no computer (`importing-changes-nothing`); a
    /// manifest that asks for a tool is refused with the engine's reason and the path to it.
    @Test func importIsInertAndAMalformedManifestIsRefusedWithItsField() async throws {
        try await withSetup { s in
            let h = s.h
            let before = h.engine.currentState
            let result = await h.store.importExtension(manifest: try Self.geminiCLI())
            guard case .imported(let id, let digest) = result else {
                Issue.record("not imported: \(result)")
                return
            }
            #expect(id == "gemini-cli" && digest.count == 64)
            let after = h.engine.currentState
            #expect(after.seq == before.seq, "no event")
            #expect(after.computers == before.computers && after.rules == before.rules && after.extensions.isEmpty)
            try await h.eventually("listed") { h.store.extensionList.value?.extensions.contains { $0.id == "gemini-cli" } == true }
            let listed = ExtensionCatalog.rows(list: h.store.extensionList.value, projection: h.store.projection, computer: s.computer)
            let row = try #require(listed.first { $0.id == "gemini-cli" })
            #expect(row.origin == .imported && row.status == .notInstalled && row.offers == [.install, .remove])

            var tools = try JSONSerialization.jsonObject(with: Self.geminiCLI()) as? [String: Any] ?? [:]
            tools["id"] = "asks-for-a-tool"
            tools["tools"] = ["shell"]
            let refused = await h.store.importExtension(manifest: try Self.manifest(tools))
            guard case .refused(let refusal) = refused else {
                Issue.record("not refused: \(refused)")
                return
            }
            #expect(refusal.code == .manifestRefused && refusal.reason == "unknownTool" && refusal.field == "tools[0]")
            #expect(ExtensionsPanel.refusalText(refusal).hasSuffix(
                " (unknownTool at tools[0]): this Ravine gives an extension no tools: leave the list empty."))
            let notJSON = await h.store.importExtension(manifest: Data("{".utf8))
            guard case .refused(let broken) = notJSON else {
                Issue.record("not refused: \(notJSON)")
                return
            }
            #expect(broken.reason == "notJson" && broken.field.isEmpty)
            #expect(ExtensionsPanel.refusalText(broken) == "Refused: the manifest, line 1 (notJson): this is not JSON: look here for a comma, a quote or a bracket that is missing or is one too many.")
            #expect(ExtensionsPanel.refusalText(ExtensionImportRefusal(code: .manifestRefused, reason: "notJson", field: "")) == "Refused: notJson")
            // A shipped id is refused, not replaced.
            tools["id"] = "anthropic"
            tools["tools"] = []
            guard case .refused(let shipped) = await h.store.importExtension(manifest: try Self.manifest(tools)) else {
                Issue.record("a shipped id was imported")
                return
            }
            #expect(shipped.code == .shippedWithRavine)
            #expect(h.engine.currentState.seq == before.seq, "no refusal changed anything")
        }
    }

    /// A rule of an extension is shown whole: eight values, the last of which lets a model that runs in
    /// the cloud be called, are not cut at the end of a line.
    @Test func aRuleAnExtensionBringsIsShownWhole() async throws {
        try await withSetup { s in
            let names = (1...7).map { "a-model-of-this-mac-number-\($0)" } + ["any-model-cloud"]
            let kept = await s.h.store.importExtension(manifest: try Self.manifest([
                "v": 1, "kind": "declarative", "id": "local-models", "name": "Local models",
                "presets": ["hosts": [], "read": [], "secrets": [], "services": [["port": 11_434, "name": "ollama"]]],
                "rules": [[
                    "id": "allow-chat", "action": "allow", "service": 11_434, "method": "POST", "path": "/api/chat",
                    "field": ["key": "model", "op": "equals", "values": names],
                ] as [String: Any]],
                "decoders": [], "panels": [], "tools": [],
            ]))
            guard case .imported = kept else {
                Issue.record("not imported: \(kept)")
                return
            }
            #expect(await s.h.store.loadExtensions())
            let panel = ExtensionsPanel(s.h.model()), hosted = HostedView(panel, width: ExtensionsPanel.width, height: ExtensionsPanel.height)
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
        }
    }

    /// A template of an imported extension is told from one Ravine ships: an extension chooses its own
    /// name, and may take that of a provider.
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
            guard case .imported = await h.store.importExtension(manifest: manifest) else {
                Issue.record("not imported: \(h.store.extensionImport)")
                return
            }
            #expect(await h.store.loadExtensions())
            let options = ExtensionPresets.secretOptions(h.store.extensionList.value)
            let shipped = try #require(options.first { $0.template.template == "anthropic-api-key" })
            let imported = try #require(options.first { $0.template.template == "anthropic-key" })
            #expect(SecretsDock.presetDetail(shipped) == "Anthropic")
            #expect(SecretsDock.presetDetail(imported) == "imported · Anthropic")
        }
    }

    /// The inspection of a computer shows every grant, the files as Ravine ships them, and what
    /// installing would change there.
    @Test func inspectShowsReadableFilesGrantsAndWhatInstallingChanges() async throws {
        try await withSetup { s in
            let h = s.h
            #expect(await h.store.loadExtensionInspect(id: "anthropic", computer: s.computer))
            let inspect = try #require(h.store.extensionInspect(id: "anthropic", computer: s.computer)?.value)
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

    /// Installing confirms the digest of the inspection shown and makes no computer; its hosts
    /// and reading defaults are on the computer once the engine says so.
    @Test func installSendsTheShownDigestAndCreatesNoComputer() async throws {
        try await withSetup { s in
            let h = s.h
            #expect(await h.store.loadExtensionInspect(id: "anthropic", computer: s.computer))
            let digest = try #require(h.store.extensionInspect(id: "anthropic", computer: s.computer)?.value?.digest)
            let computers = h.engine.currentState.computers.count
            // Without a shown digest there is nothing to install.
            #expect(ExtensionCatalog.action(.install, id: "anthropic", computer: s.computer, shownDigest: nil) == nil)
            let install = try #require(ExtensionCatalog.action(.install, id: "anthropic", computer: s.computer, shownDigest: digest))
            _ = try #require(await h.store.submitAnswered(install, history: h.store.projection?.history))
            try await h.eventually("installed") { h.store.projection?.extensions(of: s.computer).first?.enabled == true }
            try await h.converge("installed shown")
            #expect(h.engine.locked { h.engine.extensionCalls.contains("install:\(s.computer):anthropic:\(digest)") })
            #expect(h.engine.currentState.computers.count == computers, "no computer made")
            #expect(try row(s).hosts.contains("api.anthropic.com") && row(s).readHosts.contains("api.anthropic.com"))
            let listed = ExtensionCatalog.rows(list: h.store.extensionList.value, projection: h.store.projection, computer: s.computer)
            #expect(listed.first { $0.id == "anthropic" }?.status == .installed)
            #expect(listed.first { $0.id == "anthropic" }?.offers == [.disable], "a shipped extension is never removed")
            // The inspection asked for is read again from the extension's event.
            try await h.eventually("plan read again") {
                h.store.extensionInspect(id: "anthropic", computer: s.computer)?.value?.plan?.installed == true
            }
            try await h.eventually("list read again") {
                h.store.extensionList.value?.extensions.first { $0.id == "anthropic" }?.installations.count == 1
            }
            h.checkConverged()
        }
    }

    /// A digest other than the engine's is refused: the manifest changed since it was shown.
    @Test func installOfAManifestChangedSinceShownIsRefused() async throws {
        try await withSetup { s in
            let h = s.h
            let stale = String(repeating: "0", count: 64)
            _ = try #require(await h.store.submitAnswered(
                .installExtension(computer: s.computer, id: "anthropic", shownDigest: stale), history: h.store.projection?.history))
            let key = ActionKey.extensionOn(computer: s.computer, id: "anthropic")
            try await h.eventually("refused") { h.store.actions.lastEnd(key) != nil }
            guard case .refused(let error)? = h.store.actions.lastEnd(key)?.end else {
                Issue.record("not refused")
                return
            }
            #expect(error.code == .changedSinceShown)
            #expect(h.store.lastProblem(key)?.contains("changed since") == true)
            #expect(h.engine.currentState.extensions.isEmpty)
        }
    }

    /// Disable takes the rules off and keeps the hosts; enable confirms the digest shown again;
    /// an imported extension is removed only once no computer has it enabled, a shipped one never.
    @Test func disableEnableAndRemoveFollowTheLifecycle() async throws {
        try await withSetup { s in
            let h = s.h
            let history = h.store.projection?.history
            guard case .imported(let id, let digest) = await h.store.importExtension(manifest: try Self.geminiCLI()) else {
                Issue.record("not imported")
                return
            }
            @MainActor func listed() -> ExtensionCatalogRow? {
                ExtensionCatalog.rows(list: h.store.extensionList.value, projection: h.store.projection, computer: s.computer)
                    .first { $0.id == id }
            }
            _ = try #require(await h.store.submitAnswered(.installExtension(computer: s.computer, id: id, shownDigest: digest), history: history))
            try await h.converge("installed")
            try await h.eventually("installed listed") { listed()?.status == .installed }
            #expect(listed()?.offers == [.disable], "not removable while enabled")

            _ = try #require(await h.store.submitAnswered(.removeExtension(id: id), history: history))
            try await h.eventually("remove refused") { h.store.actions.lastEnd(.extension(id: id)) != nil }
            guard case .refused(let enabled)? = h.store.actions.lastEnd(.extension(id: id))?.end else {
                Issue.record("removed while enabled")
                return
            }
            #expect(enabled.code == .extensionEnabled)

            _ = try #require(await h.store.submitAnswered(.disableExtension(computer: s.computer, id: id), history: history))
            try await h.converge("disabled")
            try await h.eventually("disabled listed") { listed()?.status == .disabled }
            #expect(listed()?.offers == [.enable, .remove])
            #expect(try row(s).hosts.contains("oauth2.googleapis.com"), "its hosts stay")

            _ = try #require(await h.store.submitAnswered(.enableExtension(computer: s.computer, id: id, shownDigest: digest), history: history))
            try await h.converge("enabled")
            try await h.eventually("enabled listed") { listed()?.status == .installed }
            #expect(h.engine.locked { h.engine.extensionCalls.contains("enable:\(s.computer):\(id):\(digest)") })

            _ = try #require(await h.store.submitAnswered(.disableExtension(computer: s.computer, id: id), history: history))
            try await h.converge("disabled again")
            try await h.eventually("disabled again listed") { listed()?.status == .disabled }
            _ = try #require(await h.store.submitAnswered(.removeExtension(id: id), history: history))
            try await h.converge("removed")
            try await h.eventually("removed listed") {
                h.store.extensionList.value?.extensions.contains { $0.id == id } == false && h.store.projection?.extensions.isEmpty == true
            }

            _ = try #require(await h.store.submitAnswered(.removeExtension(id: "anthropic"), history: history))
            try await h.eventually("shipped refused") { h.store.actions.lastEnd(.extension(id: "anthropic")) != nil }
            guard case .refused(let shipped)? = h.store.actions.lastEnd(.extension(id: "anthropic"))?.end else {
                Issue.record("a shipped extension was removed")
                return
            }
            #expect(shipped.code == .shippedWithRavine)
            try await h.converge("settled")
            h.checkConverged()
        }
    }

    /// What each extension offers, by origin and place, as the panel's buttons show it.
    @Test func lifecycleOffersFollowImportThenInstall() {
        #expect(ExtensionCatalog.offers(origin: .shipped, status: .notInstalled, enabledAnywhere: false) == [.install])
        #expect(ExtensionCatalog.offers(origin: .shipped, status: .disabled, enabledAnywhere: false) == [.enable])
        #expect(ExtensionCatalog.offers(origin: .shipped, status: .installed, enabledAnywhere: true) == [.disable])
        #expect(ExtensionCatalog.offers(origin: .imported, status: .notInstalled, enabledAnywhere: true) == [.install])
        #expect(ExtensionCatalog.offers(origin: .imported, status: .disabled, enabledAnywhere: false) == [.enable, .remove])
        #expect(ExtensionCatalog.offers(origin: .missing, status: .disabled, enabledAnywhere: false) == [.remove])
        #expect(ExtensionCatalog.offers(origin: .missing, status: .installed, enabledAnywhere: true) == [.disable])
        #expect(ExtensionCatalog.offers(origin: .imported, status: nil, enabledAnywhere: false) == [.remove])
        // The words are the ones `import-then-install` keeps apart.
        #expect(UserAction.Kind.installExtension.title == DesignCopy.Extensions.install)
        #expect(UserAction.Kind.enableExtension.title == DesignCopy.Extensions.enable)
        #expect(UserAction.Kind.disableExtension.title == DesignCopy.Extensions.disable)
        #expect(UserAction.Kind.removeExtension.title == DesignCopy.Extensions.remove)
    }

    /// The list the store holds is shown at once and kept while it is read again: no blank.
    @Test func theCachedListStaysWhileItIsReadAgain() async throws {
        try await withSetup { s in
            let h = s.h
            let first = try #require(h.store.extensionList.value)
            try await drainReads(h)
            h.engine.locked { h.engine.gateReads = true }
            let again = Task { await h.store.loadExtensions() }
            func releaseAllGates() {
                let gates = h.engine.locked {
                    h.engine.gateReads = false
                    return h.engine.gatedReads
                }
                for gate in gates { h.engine.releaseRead(gate.id) }
            }
            do {
                try await h.eventually("read under way") {
                    let gated = h.engine.locked { h.engine.gatedReads }
                    if gated.contains(where: { $0.key == "extensions" }) { return true }
                    for gate in gated { h.engine.releaseRead(gate.id) }
                    return false
                }
                #expect(h.store.extensionList.isLoading && h.store.extensionList.value == first, "the last list stays in place")
            } catch {
                releaseAllGates()
                _ = await again.value
                throw error
            }
            releaseAllGates()
            #expect(await again.value)
        }
    }

    // -----------------------------------------------------------------------------------------
    // Panels
    // -----------------------------------------------------------------------------------------

    /// The Traffic panels of the extensions enabled on the computer, as the engine folded them.
    @Test func trafficPanelsShowTheEnginesFold() async throws {
        try await withSetup { s in
            let h = s.h
            #expect(await h.store.loadTrafficPanels())
            #expect(ExtensionStrip.keys(h.store.trafficPanels.value, projection: h.store.projection, computer: s.computer).isEmpty,
                    "no panel before an extension is enabled")
            let digest = try #require(h.store.extensionList.value?.extensions.first { $0.id == "anthropic" }?.digest)
            _ = try #require(await h.store.submitAnswered(
                .installExtension(computer: s.computer, id: "anthropic", shownDigest: digest), history: h.store.projection?.history))
            try await h.eventually("installed") { h.store.projection?.extensions(of: s.computer).first?.enabled == true }
            let keys = ExtensionStrip.keys(h.store.trafficPanels.value, projection: h.store.projection, computer: s.computer)
            #expect(keys == [PanelKey(computer: s.computer, extension: "anthropic", panel: "anthropic-traffic")])

            let key = keys[0]
            #expect(await h.store.loadPanel(key))
            let view = try #require(h.store.panelViews[key]?.value)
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

    /// A panel a view shows is folded again once the computer's record holds more lines; one
    /// read before but no longer shown is not read again.
    @Test func aPanelIsFoldedAgainWhenTheRecordGrows() async throws {
        try await withSetup { s in
            let h = s.h
            let key = PanelKey(computer: s.computer, extension: "anthropic", panel: "anthropic-traffic")
            let hidden = PanelKey(computer: s.computer, extension: "anthropic", panel: "closed-since")
            #expect(await h.store.loadRecords(computer: s.computer))
            #expect(await h.store.loadPanel(key))
            #expect(await h.store.loadPanel(hidden))
            h.store.panelShown(key)
            h.store.panelShown(hidden)
            h.store.panelHidden(hidden)
            let before = try #require(h.store.panelViews[key]?.value?.read)
            let hiddenBefore = try #require(h.store.panelViews[hidden]?.value?.read)
            _ = try #require(await h.store.submitAnswered(
                .allowHost(computer: s.computer, host: "pypi.org"), history: h.store.projection?.history))
            try await h.converge("allowed")
            #expect(await h.store.loadRecords(computer: s.computer))
            try await h.eventually("folded again") { (h.store.panelViews[key]?.value?.read ?? 0) > before }
            try await h.converge("settled")
            #expect(h.store.panelViews[hidden]?.value?.read == hiddenBefore && h.store.panelViews[hidden]?.isLoading == false,
                    "a panel no view shows is not read again")
            // A panel no longer listed for the computer is let go.
            h.store.keepPanels(of: s.computer, [key])
            #expect(h.store.panelViews[hidden] == nil && h.store.panelViews[key] != nil)
        }
    }

    /// A removed extension's inspections and panels go with it: they are never read again, and
    /// the same id imported again shows nothing of the old manifest while it is read.
    @Test func aRemovedExtensionLeavesNothingReadOfIt() async throws {
        try await withSetup { s in
            let h = s.h
            guard case .imported(let id, _) = await h.store.importExtension(manifest: try Self.geminiCLI()) else {
                Issue.record("not imported")
                return
            }
            try await h.eventually("listed") { h.store.extensionList.value?.extensions.contains { $0.id == id } == true }
            #expect(await h.store.loadExtensionInspect(id: id, computer: s.computer))
            #expect(await h.store.loadExtensionInspect(id: id, computer: nil))
            let panel = PanelKey(computer: s.computer, extension: id, panel: "traffic")
            #expect(await h.store.loadPanel(panel))
            h.store.panelShown(panel)
            #expect(h.store.extensionInspect(id: id, computer: s.computer)?.value != nil && h.store.panelViews[panel]?.value != nil)
            _ = try #require(await h.store.submitAnswered(.removeExtension(id: id), history: h.store.projection?.history))
            try await h.converge("removed")
            try await h.eventually("removed listed") { h.store.extensionList.value?.extensions.contains { $0.id == id } == false }
            #expect(h.store.extensionInspect(id: id, computer: s.computer) == nil)
            #expect(h.store.extensionInspect(id: id, computer: nil) == nil)
            #expect(h.store.panelViews[panel] == nil)
            // The record growing reads nothing of it again.
            h.engine.locked {
                h.engine.failNextRead["panel:\(s.computer):\(id):traffic"] = .failed(.unknownExtension, message: "unknown_extension")
            }
            _ = try #require(await h.store.submitAnswered(
                .allowHost(computer: s.computer, host: "pypi.org"), history: h.store.projection?.history))
            try await h.converge("allowed")
            #expect(await h.store.loadRecords(computer: s.computer))
            try await h.converge("settled")
            #expect(h.store.panelViews[panel] == nil, "never read again")
        }
    }

    /// The Add Host form filled from a preset counts what the computer holds as it is now: a host
    /// allowed or read by hand after the form was filled is not sent again.
    @Test func aPresetFormFollowsTheComputerAsItIsNow() async throws {
        try await withSetup { s in
            let h = s.h
            let github = try #require(ExtensionPresets.hostOptions(h.store.extensionList.value).first { $0.id == "github" })
            let draft = HostPresetDraft(option: github, computer: try row(s))
            #expect(draft.steps(computer: try row(s)).contains { if case .allowHost(_, "api.github.com") = $0 { true } else { false } })
            // Allowed and read by hand while the form is open. Both share `ActionKey.host`, so wait
            // for the allow to settle before submitting read.
            _ = try #require(await h.store.submitAnswered(
                .allowHost(computer: s.computer, host: "api.github.com"), history: h.store.projection?.history))
            try await h.converge("allowed by hand")
            _ = try #require(await h.store.submitAnswered(
                .readHost(computer: s.computer, host: "api.github.com"), history: h.store.projection?.history))
            try await h.converge("added by hand")
            let now = try row(s)
            #expect(HostPresetDraft.allowed("api.github.com", on: now) && HostPresetDraft.read("api.github.com", on: now))
            let steps = draft.steps(computer: now)
            #expect(!steps.contains { if case .allowHost(_, "api.github.com") = $0 { true } else { false } }, "not allowed again")
            #expect(!steps.contains { if case .readHost(_, "api.github.com") = $0 { true } else { false } }, "not read again")
        }
    }

    /// Installing a pack that reads a subscription's sign-in shows the warning beside the change,
    /// before Install; the Boundary switch and the Add Host field warn first too.
    @Test func readingASignInIsWarnedOfOnEveryPath() async throws {
        try await withSetup { s in
            let h = s.h
            guard case .imported(let id, _) = await h.store.importExtension(manifest: try Self.geminiCLI()) else {
                Issue.record("not imported")
                return
            }
            #expect(await h.store.loadExtensionInspect(id: id, computer: s.computer))
            let plan = try #require(h.store.extensionInspect(id: id, computer: s.computer)?.value?.plan)
            #expect(plan.hostsToRead.contains("cloudcode-pa.googleapis.com"))
            #expect(SubscriptionSignIn.reads(in: plan) == ["cloudcode-pa.googleapis.com"])
            #expect(await h.store.loadExtensionInspect(id: "anthropic", computer: s.computer))
            let plain = try #require(h.store.extensionInspect(id: "anthropic", computer: s.computer)?.value?.plan)
            #expect(SubscriptionSignIn.reads(in: plain).isEmpty)
            // The switch and the field: reading it is warned of, unreading it or another host is not.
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
            let calls = h.engine.locked { h.engine.clientCalls }

            let large = dir.appendingPathComponent("large.json")
            try Data(repeating: UInt8(ascii: " "), count: ManifestFile.limit + 4096).write(to: large)
            guard case .refused(let refusal) = await h.store.importExtension(file: large) else {
                Issue.record("a file too large was not refused: \(h.store.extensionImport)")
                return
            }
            #expect(refusal.reason == "tooLarge" && refusal.code == .manifestRefused)
            #expect(ExtensionsPanel.refusalText(refusal) == "\(DesignCopy.Extensions.refused): \(large.lastPathComponent) (tooLarge): the manifest is larger than the 64 KiB one may hold.")
            #expect(h.engine.locked { h.engine.clientCalls } == calls, "nothing was sent")
            if case .success(let data) = await ManifestFile.read(large) { Issue.record("read \(data.count) bytes") }

            guard case .unreadable(let why) = await h.store.importExtension(file: dir.appendingPathComponent("gone.json")) else {
                Issue.record("a missing file was not said: \(h.store.extensionImport)")
                return
            }
            #expect(!why.isEmpty)

            let good = dir.appendingPathComponent("gemini-cli.json")
            try Self.geminiCLI().write(to: good)
            guard case .imported(let id, _) = await h.store.importExtension(file: good) else {
                Issue.record("a manifest file was not imported: \(h.store.extensionImport)")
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
            let before = h.engine.locked { h.engine.extensionCalls }
            guard case .refused(let refusal) = await h.store.importExtension(file: file) else {
                Issue.record("a manifest with a broken map was not refused: \(h.store.extensionImport)")
                return
            }
            #expect(ExtensionsPanel.refusalText(refusal) == "Refused: calls.rvn, line 6: this side already has an \"envelope\" line.")
            #expect(h.engine.locked { h.engine.extensionCalls } == before, "nothing was sent")

            try Data("reading calls\nroute ends \"/calls\"\nframing json\nrequest {\n  envelope a\n  on string a { }\n}\n".utf8).write(to: map)
            guard case .imported = await h.store.importExtension(file: file) else {
                Issue.record("the map mended, the manifest was not imported: \(h.store.extensionImport)")
                return
            }
        }
    }

    /// The Extensions panel shows the computer picked while it is there, and another when it is
    /// dropped, never none while one is left.
    @Test func theComputerShownFallsBackWhenThePickedOneIsDropped() {
        #expect(ExtensionsPanel.shown(picked: 2, computers: [1, 2, 3]) == 2)
        #expect(ExtensionsPanel.shown(picked: 9, computers: [1, 2, 3]) == 1)
        #expect(ExtensionsPanel.shown(picked: nil, computers: [4]) == 4)
        #expect(ExtensionsPanel.shown(picked: 9, computers: []) == nil)
    }

    /// The Add Secret form says the template's variable, places and beginning only while its
    /// name is the template's.
    @Test func aSecretTemplateHintGoesOnceTheNameIsEdited() async throws {
        try await withSetup { s in
            let h = s.h
            let option = try #require(ExtensionPresets.secretOptions(h.store.extensionList.value).first { $0.template.template == "anthropic-api-key" })
            #expect(SecretsDock.keepsTemplate(option, name: "anthropic-api-key"))
            #expect(SecretsDock.keepsTemplate(option, name: " anthropic-api-key "))
            #expect(!SecretsDock.keepsTemplate(option, name: "anthropic-api-key-2"))
            #expect(!SecretsDock.keepsTemplate(option, name: ""))
            #expect(SecretsDock.keepsTemplate(nil, name: "anything"))
        }
    }

    /// A refusal that the manifest changed since it was shown is said in the panel's words.
    @Test func aChangedManifestIsSaidInThePanelsWords() async throws {
        try await withSetup { s in
            let h = s.h
            _ = try #require(await h.store.submitAnswered(
                .installExtension(computer: s.computer, id: "anthropic", shownDigest: String(repeating: "0", count: 64)),
                history: h.store.projection?.history))
            let key = ActionKey.extensionOn(computer: s.computer, id: "anthropic")
            try await h.eventually("refused") { h.store.actions.lastEnd(key) != nil }
            #expect(ExtensionsPanel.problem(h.store, key) == DesignCopy.Extensions.changedSinceShown)
            #expect(DesignCopy.Extensions.open == "Extensions")
        }
    }

    /// A panel not read keeps its place with its error; the value read before, if any, stays.
    @Test func aPanelNotReadSaysSoInItsPlace() async throws {
        try await withSetup { s in
            let h = s.h
            let key = PanelKey(computer: s.computer, extension: "anthropic", panel: "anthropic-traffic")
            h.engine.locked {
                h.engine.failNextRead["panel:\(s.computer):anthropic:anthropic-traffic"] = .failed(.unknownPanel, message: "unknown_panel")
            }
            #expect(await h.store.loadPanel(key))
            #expect(h.store.panelViews[key]?.value == nil && h.store.panelViews[key]?.error?.code == .unknownPanel)
            #expect(await h.store.loadPanel(key))
            let read = try #require(h.store.panelViews[key]?.value)
            h.engine.locked {
                h.engine.failNextRead["panel:\(s.computer):anthropic:anthropic-traffic"] = .failed(.panelRefused, message: "panel_refused")
            }
            #expect(await h.store.loadPanel(key))
            #expect(h.store.panelViews[key]?.value == read && h.store.panelViews[key]?.error != nil, "the fold read before stays")
        }
    }

    /// A number that is not an integer keeps its small digits and never grows wide: as
    /// `ravine panels show` prints it, short.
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

    /// A table cut short always says so: exactly how many rows were left out under the most
    /// groups the engine keeps, `+N+` once it reached them, and words alone when no count is left
    /// over; never a negative count.
    @Test func aTableCutShortAlwaysSaysSo() {
        #expect(PanelMore.text(truncated: false, total: 14, shown: 2, capped: true) == nil)
        #expect(PanelMore.text(truncated: true, total: 14, shown: 2, capped: true) == "+12 \(DesignCopy.Panels.more)")
        #expect(PanelMore.text(truncated: true, total: 256, shown: 20, capped: true) == "+236+ \(DesignCopy.Panels.more)")
        #expect(PanelMore.text(truncated: true, total: 256, shown: 256, capped: true) == DesignCopy.Panels.moreCapped)
        #expect(PanelMore.text(truncated: true, total: 3, shown: 5, capped: true) == DesignCopy.Panels.moreCapped, "fewer groups than rows")
        #expect(PanelMore.text(truncated: true, total: 300, shown: 20, capped: false) == "+280 \(DesignCopy.Panels.more)")
    }

    /// A sum priced from a table says how many rows found no price, as `ravine panels show` does.
    @Test func anUnpricedSumSaysHowManyRowsFoundNoPrice() {
        let summary = Wire.decode(PanelSummaryWidget.self, [
            "id": "t", "items": [
                ["label": "Cost", "value": 1.5, "unpriced": 2], ["label": "Calls", "value": 3, "unpriced": 0], ["label": "Model", "value": NSNull()],
            ],
        ] as [String: Any])
        #expect(summary.items.map(ExtensionStrip.unpriced) == ["(2 \(DesignCopy.Panels.notPriced))", nil, nil])
        #expect(DesignCopy.Panels.notPriced == "not priced")
    }

    /// A panel with no calls yet shows one `No calls yet`, as the workbench does, not rows of
    /// zeros over an empty line per table.
    @Test func aPanelWithNoCallsShowsOneEmptyLine() throws {
        let view = Wire.decode(PanelView.self, [
            "id": "p", "title": "Calls", "where": "traffic", "rows": "calls", "read": 12, "skipped": 0, "counted": 0, "calls_split": 0,
            "widgets": [
                ["kind": "summary", "id": "t", "items": [["label": "Calls", "value": 0], ["label": "Input", "value": 0], ["label": "Web fetch", "value": NSNull()]]],
                ["kind": "table", "id": "m", "columns": [["id": "model", "label": "Model"]], "rows": [[String]](), "groups": 0, "truncated": false],
                ["kind": "list", "id": "r", "columns": [["id": "stop", "label": "Stop"]], "rows": [[String]](), "seen": 0, "truncated": false],
            ],
        ] as [String: Any])
        #expect(ExtensionStrip.showsEmpty(view))
    }

    /// A panel's badge names the extension that brings it, its id when the list does not name it.
    @Test func aPanelsBadgeNamesItsExtension() async throws {
        try await withSetup { s in
            let h = s.h
            let names = ExtensionStrip.names(h.store.extensionList.value)
            #expect(names["anthropic"] == "Anthropic")
            #expect(ExtensionStrip.names(nil)["anthropic"] == nil)
        }
    }

    /// Values as a panel shows them, a table cut short, and the marks under a panel.
    @Test func panelValuesTruncationAndNotes() throws {
        #expect(PanelFormat.text(.null) == "—")
        #expect(PanelFormat.text(.string("")) == "—")
        #expect(PanelFormat.text(.string("end_turn")) == "end_turn")
        // A program chose the name of a file: it is not read as another.
        #expect(PanelFormat.text(.string("cod\u{202E}gpj.exe")) == #"cod\u{202e}gpj.exe"#)
        #expect(PanelFormat.text(.uint(1_284_310)) == "1\u{2009}284\u{2009}310")
        #expect(PanelFormat.text(.int(-42)) == "−42")
        #expect(PanelFormat.text(.double(0.5)) == "0.5")
        #expect(PanelFormat.text(.bool(true)) == "yes")
        #expect(PanelFormat.isNumber(.uint(1)) && !PanelFormat.isNumber(.string("1")) && !PanelFormat.isNumber(.null))

        let view = Wire.decode(PanelView.self, [
            "id": "p", "title": "Calls", "where": "traffic", "rows": "calls", "read": 212, "skipped": 1, "counted": 38, "calls_split": 2,
            "widgets": [
                ["kind": "summary", "id": "t", "items": [["id": "spend", "label": "Spend", "value": NSNull()]]],
                ["kind": "table", "id": "m", "columns": [["id": "model", "label": "Model"], ["id": "calls", "label": "Calls"]],
                 "rows": [["claude-fable-5-2", 31], ["claude-haiku-5-5", 7]], "groups": 14, "truncated": true],
                ["kind": "list", "id": "r", "columns": [["id": "stop", "label": "Stop"]], "rows": [[String]](), "seen": 0, "truncated": false],
            ],
        ] as [String: Any])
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

        // An empty fold: no rows counted and nothing in its tables.
        let empty = Wire.decode(PanelView.self, [
            "id": "p", "title": "Calls", "where": "traffic", "rows": "calls", "read": 0, "skipped": 0, "counted": 0, "calls_split": 0,
            "widgets": [["kind": "table", "id": "m", "columns": [["id": "model", "label": "Model"]], "rows": [[String]](), "groups": 0, "truncated": false]],
        ] as [String: Any])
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
