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
        #expect(catalog.manifests.map(\.id) == ["anthropic", "github", "google", "local-model", "npm", "openai", "pypi"])
        for manifest in catalog.manifests {
            #expect(manifest.v == 1 && manifest.kind == "declarative")
            #expect(manifest.tools.isEmpty)
            // The Local Model asks to reach ports of your Mac and holds no secret template.
            #expect(manifest.presets.secrets.count == (manifest.id == "local-model" ? 0 : 1))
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
            "github.com", "api.github.com", "codeload.github.com", "objects.githubusercontent.com",
            "raw.githubusercontent.com",
        ])
        #expect(rows.map(\.readByDefault) == [false, true, false, false, false])
        #expect(rows.map(\.alreadyPresent) == [true, false, false, false, false])
    }

    @Test func addSecretIsFilledWithNoValue() throws {
        let github = try #require(try Self.catalog().manifest(id: "github"))
        let draft = ExtensionPresetCatalog.prefillAddSecret(from: github.presets.secrets[0])
        #expect(draft.name == "github-token")
        #expect(draft.envVar == "GITHUB_TOKEN")
        #expect(draft.hosts == ["api.github.com", "github.com"])
        #expect(draft.readSuggested == ["api.github.com", "github.com"])
        #expect(draft.places == ["authorization:Bearer", "authorization:token", "basic-password"])
        // GitHub's tokens begin in several ways, so the template names none.
        #expect(draft.knownPrefix == nil)
        let pypi = try #require(try Self.catalog().manifest(id: "pypi"))
        let upload = ExtensionPresetCatalog.prefillAddSecret(from: pypi.presets.secrets[0])
        #expect(upload.hosts == ["pypi.org", "upload.pypi.org"])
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
            "Rules: 1 allow, 1 hold, 0 deny",
            "  allow allow-anthropic-web-search: tool_declared on api.anthropic.com, kind web_search_*",
            "  hold hold-anthropic-web-fetch: tool_declared on api.anthropic.com, kind web_fetch_*, asks \"Let Anthropic fetch web pages for this call? The request turns on web_fetch, which reads any address from Anthropic's servers, outside the hosts this computer allows.\"",
            "Decoders: messages.rvn",
            "Panels: traffic.json",
            "Tools: none",
            "Digest: \(anthropic.digest)",
        ])
        // The digest is the SHA-256 of the file, as the engine writes it.
        #expect(anthropic.digest.count == 64)
        #expect(anthropic.digest.allSatisfy { "0123456789abcdef".contains($0) })
    }

    /// The Local Model asks to reach two ports of your Mac, shows each as a line of its own, and
    /// brings rules on them that name no host.
    @Test func theLocalModelShowsTheServicesItAsksToReachAndTheRulesOnThem() throws {
        let local = try #require(try Self.catalog().manifest(id: "local-model"))
        #expect(local.presets.hosts.isEmpty && local.presets.read.isEmpty && local.presets.secrets.isEmpty)
        #expect(local.presets.services == [
            .init(id: "ollama", name: "Ollama", port: 11434),
            .init(id: "lm-studio", name: "LM Studio", port: 1234),
        ])
        #expect(local.decoders.isEmpty && local.panels.isEmpty && local.tools.isEmpty)
        #expect(local.rules.count == 28)
        for rule in local.rules {
            #expect(rule.when.host.isEmpty && rule.when.fact.isEmpty && rule.when.kind == nil)
            #expect([11434, 1234].contains(rule.when.service ?? 0), "\(rule.id)")
        }
        let preview = ExtensionPresetCatalog.grantPreview(for: local)
        #expect(!preview.needsComputer)
        #expect(preview.lines.prefix(5) == [
            "Local Model (local-model): data only, makes no computer",
            "Hosts allowed: none",
            "Hosts read: none",
            "Asks to reach port 11434 on your Mac (Ollama)",
            "Asks to reach port 1234 on your Mac (LM Studio)",
        ])
        #expect(preview.lines.contains("  allow allow-ollama-list-models: port 11434, method GET, path /api/tags"))
        #expect(preview.lines.contains("  deny deny-ollama-pull: port 11434, path /api/pull"))
        #expect(preview.lines.contains {
            $0.hasPrefix("  allow allow-ollama-chat-model-tag: port 11434, method POST, path /api/chat, field model starts with \"llama3.2:\" or ")
        })
        #expect(preview.lines.contains {
            $0.hasPrefix("  deny deny-ollama-cloud-chat: port 11434, method POST, path /api/chat, field model ends with \"-cloud\" or \":cloud\"")
        })
        #expect(preview.allowCount == 13 && preview.holdCount == 0 && preview.denyCount == 15)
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

    /// Each refusal is the engine's: the same reason, at the same path, as
    /// `engine/src/extensions/extensions_test.zig` checks for its own copy of this manifest.
    @Test(arguments: [
        ("\"tools\":[]}", "\"tools\":[]", E(.notJson)),
        ("\"tools\":[]", "\"tools\":[\"read-record\"]", E(.unknownTool, "tools[0]")),
        ("\"tools\":[]", "\"tools\":[],\"exec\":\"sh\"", E(.unknownField, "exec")),
        ("\"v\":1", "\"v\":2", E(.badVersion, "v")),
        ("\"kind\":\"declarative\"", "\"kind\":\"computer\"", E(.unsupportedKind, "kind")),
        ("\"cdn.acme.dev\"", "\"printer.local\"", E(.badHost, "presets.hosts[1]")),
        ("\"cdn.acme.dev\"", "\"10.0.0.1\"", E(.badHost, "presets.hosts[1]")),
        ("\"cdn.acme.dev\"", "\"*.acme.dev\"", E(.badHost, "presets.hosts[1]")),
        ("\"read\":[\"api.acme.dev\"]", "\"read\":[\"evil.acme.io\"]", E(.hostNotListed, "presets.read[0]")),
        ("\"header:x-acme-key\"", "\"body\"", E(.badPlace, "presets.secrets[0].places[0]")),
        ("\"ACME_API_KEY\"", "\"LD_PRELOAD\"", E(.badEnvVar, "presets.secrets[0].env_var")),
        ("\"action\":\"deny\"", "\"action\":\"pause\"", E(.badAction, "rules[1].action")),
        (",\"ask\":\"Allow a delete call?\"", "", E(.badAsk, "rules[0].ask")),
        ("\"acme.rvn\"", "\"../acme.rvn\"", E(.badPath, "decoders[0]")),
        ("\"acme-calls.json\"", "\"/etc/acme-calls.json\"", E(.badPath, "panels[0]")),
        // Keys named twice, however written, named by their whole path.
        ("{\"v\":1,", "{\"v\":1,\"v\":1,", E(.duplicateKey, "v")),
        ("\"read\":[\"api.acme.dev\"]", "\"read\":[\"api.acme.dev\"],\"ho\\u0073ts\":[]", E(.duplicateKey, "presets.hosts")),
        ("\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\",\"kind\":{\"equals\"", "\"host\":\"api.acme.dev\",\"h\\u006fst\":\"x.acme.dev\",\"fact\":\"tool_declared\",\"kind\":{\"equals\"", E(.duplicateKey, "rules[1].when.host")),
        ("\"where\":\"traffic\"", "\"where\":[0,{\"a\":1,\"a\":2}]", E(.duplicateKey, "panels[1].where[1].a")),
        // Of a key named twice inside the value of another, the inner one is met first.
        ("\"tools\":[]", "\"tools\":[],\"tools\":{\"a\":1,\"a\":2}", E(.duplicateKey, "tools.a")),
        // A key that is not plain printable ASCII is named byte for byte, so none is left out.
        ("\"where\":\"traffic\"", "\"where\":\"traffic\",\"\\u00e9\":{\"\\u00e9\":1,\"\u{E9}\":2}", E(.duplicateKey, "panels[1].\\xc3\\xa9.\\xc3\\xa9")),
        ("\"where\":\"traffic\"", "\"where\":{\"\":1,\"\":2}", E(.duplicateKey, "panels[1].where.\"\"")),
        ("\"where\":\"traffic\"", "\"where\":{\"a.b[0]\\\\ c\":1,\"a.b[0]\\\\ c\":2}", E(.duplicateKey, "panels[1].where.a\\x2eb\\x5b0\\x5d\\x5c\\x20c")),
        ("\"tools\":[]", "\"tools\":[],\"\\u00e9\":1", E(.unknownField, "\\xc3\\xa9")),
        // A version other than the integer 1, even one equal to it.
        ("\"v\":1", "\"v\":1.0", E(.badVersion, "v")),
        ("\"v\":1", "\"v\":1e0", E(.badVersion, "v")),
        ("\"v\":1", "\"v\":10e-1", E(.badVersion, "v")),
        ("\"v\":1", "\"v\":\"1\"", E(.badVersion, "v")),
        // Text that hides or reorders what it says, or is empty.
        ("\"name\":\"Acme API\"", "\"name\":\"Acme\\u2066API\"", E(.badText, "name")),
        ("\"name\":\"Acme API\"", "\"name\":\"Acme\\udb40\\udc41API\"", E(.badText, "name")),
        ("\"name\":\"Acme API\"", "\"name\":\"Acme\\nAPI\"", E(.badText, "name")),
        ("\"Allow a delete call?\"", "\"\"", E(.badText, "rules[0].ask")),
        ("\"title\":\"Acme calls\"", "\"title\":\"Acme\\u202ecalls\"", E(.badText, "panels[1].title")),
        // Mongolian variation selectors and the supplementary variation selectors, escaped or not.
        ("\"name\":\"Acme API\"", "\"name\":\"Acme\\u180bAPI\"", E(.badText, "name")),
        ("\"name\":\"Acme API\"", "\"name\":\"Acme\u{180D}API\"", E(.badText, "name")),
        ("\"name\":\"Acme API\"", "\"name\":\"Acme\\udb40\\udd00API\"", E(.badText, "name")),
        ("\"name\":\"Acme API\"", "\"name\":\"Acme\u{E01EF}API\"", E(.badText, "name")),
        // Facts, matches, prefixes, places, variables, panels and rule hosts.
        ("\"fact\":\"tool_declared\",\"kind\":{\"equals\"", "\"fact\":\"Tool-Declared\",\"kind\":{\"equals\"", E(.badRule, "rules[1].when.fact")),
        ("{\"equals\":\"admin\"}", "{\"equals\":\"ad min\"}", E(.badRule, "rules[1].when.kind.equals")),
        ("{\"equals\":\"admin\"}", "{\"equals\":7}", E(.wrongType, "rules[1].when.kind.equals")),
        ("{\"versioned_prefix\":\"delete_\"}", "{\"versioned_prefix\":\"\"}", E(.badRule, "rules[0].when.kind.versioned_prefix")),
        ("\"places\":[\"header:x-acme-key\"]", "\"places\":[\"header:x-acme-key\"],\"known_prefix\":\"\"", E(.badPrefix, "presets.secrets[0].known_prefix")),
        ("\"places\":[\"header:x-acme-key\"]", "\"places\":[\"header:x-acme-key\"],\"known_prefix\":\"ac me\"", E(.badPrefix, "presets.secrets[0].known_prefix")),
        ("[\"header:x-acme-key\"]", "[\"header:x-acme-key\",\"header:X-Acme-Key\"]", E(.duplicateEntry, "presets.secrets[0].places[1]")),
        ("\"ACME_API_KEY\"", "\"NODE_OPTIONS\"", E(.badEnvVar, "presets.secrets[0].env_var")),
        ("[\"acme.rvn\"]", "[\"acme.rvn\",\"acme.rvn\"]", E(.duplicateEntry, "decoders[1]")),
        ("[\"acme-calls.json\",", "[\"acme-calls.json\",\"acme-calls.json\",", E(.duplicateEntry, "panels[1]")),
        ("{\"id\":\"acme-summary\"", "{\"id\":\"../x\"", E(.badId, "panels[1].id")),
        ("{\"id\":\"acme-summary\",", "{", E(.missingField, "panels[1].id")),
        ("\"panels\":[", "\"panels\":[7,", E(.badPanel, "panels[0]")),
        ("\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\",\"kind\":{\"equals\"", "\"host\":\"other.acme.io\",\"fact\":\"tool_declared\",\"kind\":{\"equals\"", E(.hostNotListed, "rules[1].when.host")),
        // An explicit null is a value of the wrong type, wherever the manifest reads one.
        ("\"name\":\"Acme API\"", "\"name\":\"Acme API\",\"about\":null", E(.wrongType, "about")),
        ("\"tools\":[]", "\"tools\":null", E(.wrongType, "tools")),
        ("\"decoders\":[\"acme.rvn\"]", "\"decoders\":null", E(.wrongType, "decoders")),
        ("{\"equals\":\"admin\"}", "{\"equals\":null}", E(.wrongType, "rules[1].when.kind.equals")),
        ("\"action\":\"deny\"", "\"action\":null", E(.wrongType, "rules[1].action")),
        ("\"read\":[\"api.acme.dev\"]", "\"read\":[null]", E(.wrongType, "presets.read[0]")),
        // JSON is read strictly everywhere, a panel's own layout too.
        ("\"tools\":[]}", "\"tools\":[],}", E(.notJson)),
        ("\"api.acme.dev\",\"cdn.acme.dev\"]", "\"api.acme.dev\",\"cdn.acme.dev\",]", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":\"\\q\"", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":\"\\ud800\"", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":\"\\udc00\\ud800\"", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":\"\\u12\"", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":\"a\tb\"", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":01", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":1.", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":.5", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":+1", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":tru", E(.notJson)),
        ("\"where\":\"traffic\"", "\"where\":[1,]", E(.notJson)),
        ("\"tools\":[]}", "\"tools\":[]} {}", E(.notJson)),
        // A panel nested deeper than it may is refused, whatever it holds.
        ("\"where\":\"traffic\"", "\"where\":[[[[[[[1e9999]]]]]]]", E(.tooMany, "panels[1]")),
    ])
    func malformedManifestsAreRefused(from: String, to: String, error: ExtensionManifestError) throws {
        let bad = Self.acme.replacingOccurrences(of: from, with: to)
        #expect(bad != Self.acme, "the case changes the manifest")
        #expect(throws: error) { try ExtensionManifest.read(Data(bad.utf8)) }
    }

    /// A manifest in another encoding than UTF-8 is not JSON, whatever it holds: here UTF-16,
    /// with its byte order mark, of a manifest that also names a key twice and writes `v: 1.0`.
    @Test func onlyUTF8IsRead() throws {
        let inner = Self.acme.replacingOccurrences(of: "{\"v\":1,", with: "{\"v\":1.0,\"v\":1,")
        var wide = Data([0xff, 0xfe])
        for c in inner.utf8 { wide.append(contentsOf: [c, 0]) }
        #expect(throws: E(.notJson)) { try ExtensionManifest.read(wide) }
        var big = Data([0xfe, 0xff])
        for c in inner.utf8 { big.append(contentsOf: [0, c]) }
        #expect(throws: E(.notJson)) { try ExtensionManifest.read(big) }
        for mark: [UInt8] in [[0xef, 0xbb, 0xbf], [0xff, 0xfe, 0, 0], [0, 0, 0xfe, 0xff]] {
            #expect(throws: E(.notJson)) { try ExtensionManifest.read(Data(mark) + Data(Self.acme.utf8)) }
        }
        // Overlong forms, encoded surrogates, code points past U+10FFFF, stray continuation
        // bytes and cut sequences, in a string where any other text is taken.
        for bytes: [UInt8] in [[0xc0, 0xaf], [0xed, 0xa0, 0x80], [0xf4, 0x90, 0x80, 0x80], [0x80], [0xe2, 0x82], [0xff]] {
            let parts = Self.acme.components(separatedBy: "traffic")
            let bad = Data(parts[0].utf8) + Data(bytes) + Data(parts[1].utf8)
            #expect(throws: E(.notJson)) { try ExtensionManifest.read(bad) }
        }
    }

    /// A panel's layout is any JSON within its depth, its keys told apart by their bytes: the
    /// same letter composed and decomposed is two keys, as the engine reads them.
    @Test(arguments: [
        "\"where\":\"traffic\",\"\\u00e9\":1,\"e\\u0301\":2",
        "\"where\":\"traffic\",\"\u{E9}\":1,\"e\u{301}\":2",
        "\"where\":[[[[[[1e9999]]]]]]",
        "\"where\":null,\"at\":-0.5e+3,\"on\":true,\"x\":\"\\ud83d\\ude00\\u0000\"",
    ])
    func panelLayoutsAreKept(layout: String) throws {
        let bytes = Self.acme.replacingOccurrences(of: "\"where\":\"traffic\"", with: layout)
        #expect(bytes != Self.acme)
        #expect(try ExtensionManifest.read(Data(bytes.utf8)).panels.map(\.name) == ["acme-calls.json", "acme-summary"])
    }

    /// Every list is held to the engine's limit, and the manifest to its depth and values.
    @Test func limitsAreHeldOnBothSides() throws {
        func manifest(hosts n: Int) -> String {
            let hosts = (0..<n).map { "\"h\($0).example.org\"" }.joined(separator: ",")
            return "{\"v\":1,\"kind\":\"declarative\",\"id\":\"many\",\"name\":\"Many\",\"presets\":{\"hosts\":[\(hosts)]}}"
        }
        #expect(try ExtensionManifest.read(Data(manifest(hosts: 32).utf8)).presets.hosts.count == 32)
        #expect(throws: E(.tooMany, "presets.hosts")) {
            try ExtensionManifest.read(Data(manifest(hosts: 33).utf8))
        }
        // The kind of a tool a rule names, as long as the app says it may be and one byte longer.
        func rule(kind n: Int) -> Data {
            Data(Self.acme.replacingOccurrences(of: "\"versioned_prefix\":\"delete_\"", with: "\"equals\":\"\(String(repeating: "k", count: n))\"").utf8)
        }
        #expect(try ExtensionManifest.read(rule(kind: ExtensionManifest.Limits.matchBytes)).rules.count == 2)
        #expect(throws: E(.badRule, "rules[0].when.kind.equals")) {
            try ExtensionManifest.read(rule(kind: ExtensionManifest.Limits.matchBytes + 1))
        }
        let deep = "{\"v\":1,\"kind\":\"declarative\",\"id\":\"deep\",\"name\":\"Deep\",\"panels\":[{\"id\":\"p\",\"title\":\"P\",\"x\":"
        func panel(_ k: Int) -> Data { Data((deep + String(repeating: "[", count: k) + String(repeating: "]", count: k) + "}]}").utf8) }
        #expect(try ExtensionManifest.read(panel(7)).panels.count == 1)
        #expect(throws: E(.tooMany, "panels[0]")) { try ExtensionManifest.read(panel(8)) }
        let wide = "[" + Array(repeating: "0", count: 4097).joined(separator: ",") + "]"
        #expect(throws: E(.tooMany)) { try ExtensionManifest.read(Data(wide.utf8)) }
        let tooDeep = String(repeating: "[", count: 13) + String(repeating: "]", count: 13)
        #expect(throws: E(.tooMany)) { try ExtensionManifest.read(Data(tooDeep.utf8)) }
        #expect(throws: E(.tooLarge)) {
            try ExtensionManifest.read(Data(repeating: 0x20, count: ExtensionManifest.maxBytes + 1))
        }
    }

    /// The cases the engine reads too (`engine/src/extensions/parity_corpus.json`): each one is
    /// read here as `engine/src/extensions/extensions_test.zig` reads it, and refused for the same
    /// reason at the same place, or read with every grant the engine's `GrantSummary.writeText`
    /// writes, line for line.
    @Test func everyCaseOfTheParityCorpusIsReadAsTheEngineReadsIt() throws {
        let url = Self.repository.appendingPathComponent("engine/src/extensions/parity_corpus.json")
        let corpus = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let base = Array(try #require(corpus["base"] as? String).utf8)
        let cases = try #require(corpus["cases"] as? [[String: Any]])
        #expect(cases.count >= 190)
        for c in cases {
            let name = c["name"] as? String ?? ""
            let bytes = try Self.caseBytes(base: base, case: c)
            if let reason = c["refused"] as? String {
                let want = ExtensionManifestError(try #require(ExtensionManifestError.Reason(rawValue: reason)), at: c["at"] as? String ?? "")
                do {
                    _ = try ExtensionManifest.read(Data(bytes))
                    Issue.record("\(name): read, where the engine refuses it for \(want)")
                } catch {
                    #expect(error == want, "\(name)")
                }
            } else {
                let want = try #require(c["accepted"] as? [String])
                let manifest = try ExtensionManifest.read(Data(bytes))
                #expect(ExtensionPresetCatalog.grantPreview(for: manifest).lines == want, "\(name)")
            }
        }
    }

    /// The bytes of a corpus case: its manifest, changed as the case says, byte for byte as the
    /// engine's test changes it.
    static func caseBytes(base: [UInt8], case c: [String: Any]) throws -> [UInt8] {
        var bytes = base
        if let id = c["shipped"] as? String {
            bytes = [UInt8](try Data(contentsOf: repository.appendingPathComponent("extensions/\(id)/manifest.json")))
        }
        if let from = c["from"] as? String {
            let to: [UInt8]
            if let hex = c["to_hex"] as? String {
                to = try hexBytes(hex)
            } else {
                to = Array(try #require(c["to"] as? String).utf8)
            }
            let changed = replacing(bytes, Array(from.utf8), to)
            #expect(changed != bytes, "every case changes the manifest it starts from")
            bytes = changed
        }
        if let prefix = c["prefix_hex"] as? String { bytes = try hexBytes(prefix) + bytes }
        if let order = c["utf16"] as? String {
            var wide: [UInt8] = order == "le" ? [0xff, 0xfe] : [0xfe, 0xff]
            for b in bytes { wide += order == "le" ? [b, 0] : [0, b] }
            bytes = wide
        }
        return bytes
    }

    /// Every `from` in `bytes` replaced by `to`, left to right, as the engine's `replaceOwned`.
    static func replacing(_ bytes: [UInt8], _ from: [UInt8], _ to: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            if i + from.count <= bytes.count, bytes[i..<(i + from.count)].elementsEqual(from) {
                out += to
                i += from.count
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    struct BadHex: Error, CustomStringConvertible {
        let hex: String
        var description: String { "not an even number of hex digits: \(hex)" }
    }

    /// The bytes `hex` writes two digits each; a case whose hex is odd or holds anything but hex
    /// digits fails the test rather than reading as other bytes.
    static func hexBytes(_ hex: String) throws -> [UInt8] {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { throw BadHex(hex: hex) }
        return try stride(from: 0, to: digits.count, by: 2).map {
            let pair = String(decoding: digits[$0..<($0 + 2)], as: UTF8.self)
            guard pair.allSatisfy(\.isHexDigit), let byte = UInt8(pair, radix: 16) else { throw BadHex(hex: hex) }
            return byte
        }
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
        #expect(throws: E(.badId, "id")) { try ExtensionPresetCatalog.load(directory: dir) }
    }
}

private func E(_ reason: ExtensionManifestError.Reason, _ at: String = "") -> ExtensionManifestError {
    ExtensionManifestError(reason, at: at)
}
