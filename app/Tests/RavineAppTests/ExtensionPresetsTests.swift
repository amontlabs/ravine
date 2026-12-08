import Foundation
import Testing

@testable import RavineAppCore

// The presets of data-only extensions (`extension-manifest-and-presets`): the app reads the same
// manifests the engine ships, from `extensions/`, and a preset fills the Add Host and Add Secret
// forms without changing any computer.

@Suite struct ExtensionPresetsTests {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func catalog() throws -> ExtensionPresetCatalog {
        try ExtensionPresetCatalog.load(directory: repository.appendingPathComponent("extensions"))
    }

    @Test func everyShippedManifestIsReadWithItsPresets() throws {
        let catalog = try Self.catalog()
        #expect(catalog.manifests.map(\.id) == ["anthropic", "github", "google", "npm", "openai", "pypi"])
        for manifest in catalog.manifests {
            #expect(manifest.v == 1 && manifest.kind == "declarative")
            #expect(manifest.tools.isEmpty)
            #expect(manifest.presets.secrets.count == 1)
            #expect(Set(manifest.presets.read).isSubset(of: Set(manifest.presets.hosts)))
        }
        let anthropic = try #require(catalog.manifest(id: "anthropic"))
        #expect(anthropic.presets.hosts == ["api.anthropic.com"])
        #expect(anthropic.presets.read == ["api.anthropic.com"])
        #expect(anthropic.presets.secrets[0].envVar == "ANTHROPIC_API_KEY")
        #expect(anthropic.presets.secrets[0].places == ["header:x-api-key", "authorization:Bearer"])
        #expect(anthropic.presets.secrets[0].knownPrefix == "sk-ant-")
        let npm = try #require(catalog.manifest(id: "npm"))
        #expect(npm.presets.read.isEmpty)
        #expect(catalog.manifest(id: "google")?.name == "Google Gemini")
    }

    /// Picking GitHub on a computer that already allows `github.com` fills one row per host,
    /// with only the API read by default, and changes nothing until the person confirms.
    @Test func addHostIsFilledWithoutApplying() throws {
        let github = try #require(try Self.catalog().manifest(id: "github"))
        let rows = ExtensionPresetCatalog.prefillAddHost(from: github, existingHosts: ["GitHub.com"])
        #expect(rows.map(\.host) == [
            "github.com", "api.github.com", "objects.githubusercontent.com", "raw.githubusercontent.com",
        ])
        #expect(rows.map(\.readByDefault) == [false, true, false, false])
        #expect(rows.map(\.alreadyPresent) == [true, false, false, false])
    }

    @Test func addSecretIsFilledWithNoValue() throws {
        let github = try #require(try Self.catalog().manifest(id: "github"))
        let draft = ExtensionPresetCatalog.prefillAddSecret(from: github.presets.secrets[0])
        #expect(draft.name == "github-token")
        #expect(draft.envVar == "GITHUB_TOKEN")
        #expect(draft.hosts == ["api.github.com", "github.com"])
        #expect(draft.readSuggested == ["api.github.com", "github.com"])
        #expect(draft.places == ["authorization:Bearer", "basic-password"])
        #expect(draft.knownPrefix == "ghp_")
    }

    /// The app shows a grant preview line for line as the engine writes it.
    @Test func grantPreviewShowsEveryGrant() throws {
        let anthropic = try #require(try Self.catalog().manifest(id: "anthropic"))
        let preview = ExtensionPresetCatalog.grantPreview(for: anthropic)
        #expect(!preview.needsComputer)
        #expect(preview.lines == [
            "Anthropic (anthropic): data only, makes no computer",
            "Hosts allowed: api.anthropic.com",
            "Hosts read: api.anthropic.com",
            "Secret templates:",
            "  anthropic-api-key: ANTHROPIC_API_KEY, sent to api.anthropic.com in header:x-api-key, authorization:Bearer, begins with sk-ant-",
            "Rules: 0 allow, 0 hold, 0 deny",
            "Decoders: none",
            "Panels: none",
            "Tools: none",
        ])
    }

    static let acme = """
        {"v":1,"kind":"declarative","id":"acme","name":"Acme API",
         "presets":{"hosts":["api.acme.dev","cdn.acme.dev"],"read":["api.acme.dev"],
          "secrets":[{"template":"acme-key","env_var":"ACME_API_KEY","hosts":["api.acme.dev"],"places":["header:x-acme-key"]}]},
         "rules":[
          {"id":"hold-acme-delete","when":{"host":"api.acme.dev","fact":"tool_declared","kind":{"versioned_prefix":"delete_"}},"action":"hold","ask":"Allow a delete call?"},
          {"id":"deny-acme-admin","when":{"host":"api.acme.dev","fact":"tool_declared","kind":{"equals":"admin"}},"action":"deny"}],
         "decoders":["acme.rvn"],
         "panels":["acme-calls.json",{"id":"acme-summary","title":"Acme calls","where":"traffic"}],
         "tools":[]}
        """

    @Test func rulesDecodersAndPanelsAreShown() throws {
        let manifest = try ExtensionManifest.read(Data(Self.acme.utf8))
        let preview = ExtensionPresetCatalog.grantPreview(for: manifest)
        #expect(preview.holdCount == 1 && preview.denyCount == 1 && preview.allowCount == 0)
        #expect(preview.panels == ["acme-calls.json", "acme-summary"])
        #expect(preview.lines.contains("  hold hold-acme-delete: tool_declared on api.acme.dev, kind delete_*, asks \"Allow a delete call?\""))
        #expect(preview.lines.contains("  deny deny-acme-admin: tool_declared on api.acme.dev, kind admin"))
        #expect(preview.lines.contains("Decoders: acme.rvn"))
    }

    @Test(arguments: [
        ("\"tools\":[]}", "\"tools\":[]", ExtensionManifestError.malformed),
        ("\"tools\":[]", "\"tools\":[\"read-record\"]", .unknownTool("read-record")),
        ("\"tools\":[]", "\"tools\":[],\"exec\":\"sh\"", .unknownField("exec")),
        ("\"v\":1", "\"v\":2", .badVersion),
        ("\"kind\":\"declarative\"", "\"kind\":\"computer\"", .unsupportedKind),
        ("\"cdn.acme.dev\"", "\"printer.local\"", .badHost("printer.local")),
        ("\"cdn.acme.dev\"", "\"10.0.0.1\"", .badHost("10.0.0.1")),
        ("\"cdn.acme.dev\"", "\"*.acme.dev\"", .badHost("*.acme.dev")),
        ("\"read\":[\"api.acme.dev\"]", "\"read\":[\"evil.acme.io\"]", .hostNotListed("evil.acme.io")),
        ("\"header:x-acme-key\"", "\"body\"", .badPlace("body")),
        ("\"ACME_API_KEY\"", "\"LD_PRELOAD\"", .badEnvVar("LD_PRELOAD")),
        ("\"action\":\"deny\"", "\"action\":\"pause\"", .badAction),
        (",\"ask\":\"Allow a delete call?\"", "", .badAsk("hold-acme-delete")),
        ("\"acme.rvn\"", "\"../acme.rvn\"", .badPath("../acme.rvn")),
        ("\"acme-calls.json\"", "\"/etc/acme-calls.json\"", .badPath("/etc/acme-calls.json")),
    ])
    func malformedManifestsAreRefused(from: String, to: String, error: ExtensionManifestError) throws {
        let bad = Self.acme.replacingOccurrences(of: from, with: to)
        #expect(bad != Self.acme, "the case changes the manifest")
        #expect(throws: error) { try ExtensionManifest.read(Data(bad.utf8)) }
    }

    @Test func aCatalogWithOneBadManifestIsRefused() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("acme"), withIntermediateDirectories: true)
        try Data(Self.acme.utf8).write(to: dir.appendingPathComponent("acme/manifest.json"))
        #expect(try ExtensionPresetCatalog.load(directory: dir).manifests.map(\.id) == ["acme"])
        // A folder whose manifest says another id is refused.
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("other"), withIntermediateDirectories: true)
        try Data(Self.acme.utf8).write(to: dir.appendingPathComponent("other/manifest.json"))
        #expect(throws: ExtensionManifestError.badId("acme")) { try ExtensionPresetCatalog.load(directory: dir) }
    }
}
