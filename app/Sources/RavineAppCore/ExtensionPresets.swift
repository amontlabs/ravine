import Foundation

/// The manifest of a data-only extension, as the files of `extensions/` hold it
/// (`extension-manifest-and-presets`): the hosts it allows, the hosts it reads by default, its
/// secret templates, its rules, decoders and panels. The engine's reader
/// (`engine/src/extensions/manifest.zig`) is what imports a manifest; the app reads the same
/// file to fill its forms, and refuses a manifest it could not show as it is.
public struct ExtensionManifest: Decodable, Equatable, Sendable {
    public let v: Int
    public let kind: String
    public let id: String
    public let name: String
    public let about: String?
    public let presets: Presets
    public let rules: [Rule]
    public let decoders: [String]
    public let panels: [Panel]
    public let tools: [String]

    public struct Presets: Decodable, Equatable, Sendable {
        public let hosts: [String]
        public let read: [String]
        public let secrets: [SecretTemplate]

        enum CodingKeys: String, CodingKey, CaseIterable { case hosts, read, secrets }

        public init(from decoder: Decoder) throws {
            try ExtensionManifest.refuseUnknownKeys(decoder, CodingKeys.self)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hosts = try c.decodeIfPresent([String].self, forKey: .hosts) ?? []
            read = try c.decodeIfPresent([String].self, forKey: .read) ?? []
            secrets = try c.decodeIfPresent([SecretTemplate].self, forKey: .secrets) ?? []
        }

        init() {
            hosts = []
            read = []
            secrets = []
        }
    }

    /// What the Add Secret form is filled with. It holds no value.
    public struct SecretTemplate: Decodable, Equatable, Sendable {
        public let template: String
        public let envVar: String
        public let hosts: [String]
        public let places: [String]
        public let knownPrefix: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case template, hosts, places
            case envVar = "env_var"
            case knownPrefix = "known_prefix"
        }

        public init(from decoder: Decoder) throws {
            try ExtensionManifest.refuseUnknownKeys(decoder, CodingKeys.self)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            template = try c.decode(String.self, forKey: .template)
            envVar = try c.decode(String.self, forKey: .envVar)
            hosts = try c.decode([String].self, forKey: .hosts)
            places = try c.decode([String].self, forKey: .places)
            knownPrefix = try c.decodeIfPresent(String.self, forKey: .knownPrefix)
        }
    }

    public enum Action: String, Decodable, Equatable, Sendable { case allow, hold, deny }

    public struct Rule: Decodable, Equatable, Sendable {
        public let id: String
        public let when: When
        public let action: Action
        /// The question a hold asks; only a hold has one.
        public let ask: String?

        public struct When: Decodable, Equatable, Sendable {
            public let host: String
            public let fact: String
            public let kind: Kind?

            /// Exactly one of the two: a kind that begins with a text, or one that is it.
            public struct Kind: Decodable, Equatable, Sendable {
                public let versionedPrefix: String?
                public let equals: String?

                enum CodingKeys: String, CodingKey, CaseIterable {
                    case equals
                    case versionedPrefix = "versioned_prefix"
                }

                public init(from decoder: Decoder) throws {
                    try ExtensionManifest.refuseUnknownKeys(decoder, CodingKeys.self)
                    let c = try decoder.container(keyedBy: CodingKeys.self)
                    versionedPrefix = try c.decodeIfPresent(String.self, forKey: .versionedPrefix)
                    equals = try c.decodeIfPresent(String.self, forKey: .equals)
                    guard (versionedPrefix == nil) != (equals == nil) else {
                        throw ExtensionManifestError.badRule
                    }
                }
            }

            enum CodingKeys: String, CodingKey, CaseIterable { case host, fact, kind }

            public init(from decoder: Decoder) throws {
                try ExtensionManifest.refuseUnknownKeys(decoder, CodingKeys.self)
                let c = try decoder.container(keyedBy: CodingKeys.self)
                host = try c.decode(String.self, forKey: .host)
                fact = try c.decode(String.self, forKey: .fact)
                kind = try c.decodeIfPresent(Kind.self, forKey: .kind)
            }
        }

        enum CodingKeys: String, CodingKey, CaseIterable { case id, when, action, ask }

        public init(from decoder: Decoder) throws {
            try ExtensionManifest.refuseUnknownKeys(decoder, CodingKeys.self)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            when = try c.decode(When.self, forKey: .when)
            guard let action = Action(rawValue: try c.decode(String.self, forKey: .action)) else {
                throw ExtensionManifestError.badAction
            }
            self.action = action
            ask = try c.decodeIfPresent(String.self, forKey: .ask)
        }
    }

    /// A panel: a file beside the manifest, or one written in it. Only its name is read here.
    public enum Panel: Decodable, Equatable, Sendable {
        case file(String)
        case spec(id: String, title: String)

        public var name: String {
            switch self {
            case .file(let file): file
            case .spec(let id, _): id
            }
        }

        struct Named: Decodable {
            let id: String
            let title: String
        }

        public init(from decoder: Decoder) throws {
            if let file = try? decoder.singleValueContainer().decode(String.self) {
                self = .file(file)
                return
            }
            let named = try Named(from: decoder)
            self = .spec(id: named.id, title: named.title)
        }
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case v, kind, id, name, about, presets, rules, decoders, panels, tools
    }

    public init(from decoder: Decoder) throws {
        try Self.refuseUnknownKeys(decoder, CodingKeys.self)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        guard v == 1 else { throw ExtensionManifestError.badVersion }
        kind = try c.decode(String.self, forKey: .kind)
        guard kind == "declarative" else { throw ExtensionManifestError.unsupportedKind }
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        about = try c.decodeIfPresent(String.self, forKey: .about)
        presets = try c.decodeIfPresent(Presets.self, forKey: .presets) ?? Presets()
        rules = try c.decodeIfPresent([Rule].self, forKey: .rules) ?? []
        decoders = try c.decodeIfPresent([String].self, forKey: .decoders) ?? []
        panels = try c.decodeIfPresent([Panel].self, forKey: .panels) ?? []
        tools = try c.decodeIfPresent([String].self, forKey: .tools) ?? []
    }

    struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    static func refuseUnknownKeys<K: CodingKey & CaseIterable>(_ decoder: Decoder, _: K.Type) throws {
        let all = try decoder.container(keyedBy: AnyKey.self).allKeys.map(\.stringValue)
        let known = Set(K.allCases.map(\.stringValue))
        if let unknown = all.first(where: { !known.contains($0) }) {
            throw ExtensionManifestError.unknownField(unknown)
        }
    }

    /// Reads a manifest and holds it to what the engine's reader holds it to that the app can
    /// see: its version and kind, no unknown key, no tool, ids, hosts, places and file names
    /// written as the engine takes them, and reading and secrets only on hosts it allows.
    public static func read(_ data: Data) throws -> ExtensionManifest {
        guard data.count <= maxBytes else { throw ExtensionManifestError.tooLarge }
        let manifest: ExtensionManifest
        do {
            manifest = try JSONDecoder().decode(ExtensionManifest.self, from: data)
        } catch let error as ExtensionManifestError {
            throw error
        } catch {
            throw ExtensionManifestError.malformed
        }
        try manifest.validate()
        return manifest
    }

    /// The largest manifest read, in bytes (`limits.manifest_bytes`).
    public static let maxBytes = 64 * 1024

    func validate() throws {
        guard Self.validId(id) else { throw ExtensionManifestError.badId(id) }
        if let tool = tools.first { throw ExtensionManifestError.unknownTool(tool) }
        try Self.validateHosts(presets.hosts)
        try Self.validateHosts(presets.read)
        let allowed = Set(presets.hosts)
        if let host = presets.read.first(where: { !allowed.contains($0) }) {
            throw ExtensionManifestError.hostNotListed(host)
        }
        var templates = Set<String>()
        for secret in presets.secrets {
            guard Self.validId(secret.template), templates.insert(secret.template).inserted else {
                throw ExtensionManifestError.badId(secret.template)
            }
            guard ExtensionPresetCatalog.validSecretEnvVar(secret.envVar) else {
                throw ExtensionManifestError.badEnvVar(secret.envVar)
            }
            guard !secret.hosts.isEmpty, !secret.places.isEmpty else { throw ExtensionManifestError.malformed }
            try Self.validateHosts(secret.hosts)
            if let host = secret.hosts.first(where: { !allowed.contains($0) }) {
                throw ExtensionManifestError.hostNotListed(host)
            }
            if let place = secret.places.first(where: { !Self.validPlace($0) }) {
                throw ExtensionManifestError.badPlace(place)
            }
        }
        var ruleIds = Set<String>()
        for rule in rules {
            guard Self.validId(rule.id), ruleIds.insert(rule.id).inserted else {
                throw ExtensionManifestError.badId(rule.id)
            }
            guard Self.validHost(rule.when.host) else { throw ExtensionManifestError.badHost(rule.when.host) }
            guard (rule.action == .hold) == (rule.ask != nil) else { throw ExtensionManifestError.badAsk(rule.id) }
        }
        for file in decoders where !Self.validFile(file, ext: ".rvn") {
            throw ExtensionManifestError.badPath(file)
        }
        for panel in panels {
            if case .file(let file) = panel, !Self.validFile(file, ext: ".json") {
                throw ExtensionManifestError.badPath(file)
            }
        }
    }

    static func validateHosts(_ hosts: [String]) throws {
        var seen = Set<String>()
        for host in hosts {
            guard Self.validHost(host) else { throw ExtensionManifestError.badHost(host) }
            guard seen.insert(host).inserted else { throw ExtensionManifestError.duplicateEntry(host) }
        }
    }

    /// An id: `[a-z0-9]` with `-` between, up to 64 bytes (`validId` in the engine's reader).
    public static func validId(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty, bytes.count <= 64, bytes.first != UInt8(ascii: "-"), bytes.last != UInt8(ascii: "-")
        else { return false }
        return bytes.allSatisfy { lower($0) || digit($0) || $0 == UInt8(ascii: "-") }
    }

    /// Zones that never name a public host (`private_zones` in the engine's reader).
    static let privateZones: Set<String> = [
        "localhost", "local", "localdomain", "internal", "intranet", "lan", "home", "corp", "private", "test",
        "invalid", "example", "onion", "arpa",
    ]

    /// A public DNS name, as the engine's reader takes it (`validHost`): lower case, two labels
    /// at least, each of `[a-z0-9-]` with no `-` at either end, a last label of letters or
    /// `xn--`, and not in a private or reserved zone. No address, wildcard or port is one.
    public static func validHost(_ host: String) -> Bool {
        let bytes = Array(host.utf8)
        guard !bytes.isEmpty, bytes.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            let b = Array(label.utf8)
            guard !b.isEmpty, b.count <= 63, b.first != UInt8(ascii: "-"), b.last != UInt8(ascii: "-") else {
                return false
            }
            guard b.allSatisfy({ lower($0) || digit($0) || $0 == UInt8(ascii: "-") }) else { return false }
        }
        let last = String(labels[labels.count - 1])
        guard last.hasPrefix("xn--") || last.utf8.allSatisfy(lower) else { return false }
        return !privateZones.contains(last)
    }

    /// A place the boundary swaps a secret into (`helper/boundary/config.zig`).
    public static func validPlace(_ place: String) -> Bool {
        if place == "basic-password" || place == "path-segment" { return true }
        guard place.utf8.count <= 72, let colon = place.firstIndex(of: ":") else { return false }
        let kind = place[..<colon]
        let arg = place[place.index(after: colon)...]
        guard ["header", "authorization", "query", "cookie"].contains(String(kind)), !arg.isEmpty else { return false }
        return arg.utf8.allSatisfy {
            lower($0) || upper($0) || digit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
                || $0 == UInt8(ascii: ".")
        }
    }

    /// A plain file name beside the manifest, ending in `ext`: never `..`, a directory or an
    /// absolute path.
    public static func validFile(_ file: String, ext: String) -> Bool {
        guard file.hasSuffix(ext), file.utf8.count > ext.utf8.count, file.utf8.count <= 64 else { return false }
        let stem = Array(file.utf8.dropLast(ext.utf8.count))
        guard let first = stem.first, first != UInt8(ascii: "-"), first != UInt8(ascii: "_") else { return false }
        return stem.allSatisfy { lower($0) || digit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }
    }
}

private func lower(_ b: UInt8) -> Bool { b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z") }
private func upper(_ b: UInt8) -> Bool { b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") }
private func digit(_ b: UInt8) -> Bool { b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") }

/// Why a manifest was refused.
public enum ExtensionManifestError: Error, Equatable, Sendable {
    case tooLarge
    case malformed
    case unknownField(String)
    case badVersion
    case unsupportedKind
    case unknownTool(String)
    case badId(String)
    case badHost(String)
    case duplicateEntry(String)
    case hostNotListed(String)
    case badEnvVar(String)
    case badPlace(String)
    case badAction
    case badAsk(String)
    case badRule
    case badPath(String)
}

/// One host of an extension as the Add Host form is filled with it.
public struct PresetHostDraft: Equatable, Sendable {
    public let host: String
    /// The extension reads this host by default: the form's `Read traffic` box starts ticked.
    public let readByDefault: Bool
    /// The computer already allows this host: adding it again changes nothing.
    public let alreadyPresent: Bool
}

/// A secret template as the Add Secret form is filled with it. It holds no value: the person
/// types or pastes the value.
public struct PresetSecretDraft: Equatable, Sendable {
    public let name: String
    public let envVar: String
    public let hosts: [String]
    /// The hosts to read for the secret to be swapped in: the boundary swaps a secret in only on
    /// traffic it reads.
    public let readSuggested: [String]
    public let places: [String]
    public let knownPrefix: String?
}

/// Everything enabling an extension would grant, before it is enabled (`rule-set-shows-grants`).
public struct ExtensionGrantPreview: Equatable, Sendable {
    public let id: String
    public let name: String
    /// Always false: a data-only extension runs in Ravine and makes no computer.
    public let needsComputer: Bool
    public let hostsToAllow: [String]
    public let hostsToRead: [String]
    public let secretTemplates: [ExtensionManifest.SecretTemplate]
    public let rules: [ExtensionManifest.Rule]
    public let decoders: [String]
    public let panels: [String]

    public var allowCount: Int { rules.filter { $0.action == .allow }.count }
    public var holdCount: Int { rules.filter { $0.action == .hold }.count }
    public var denyCount: Int { rules.filter { $0.action == .deny }.count }

    /// The preview one grant a line, as the engine's `GrantSummary.writeText` writes it.
    public var lines: [String] {
        func list(_ items: [String]) -> String { items.isEmpty ? "none" : items.joined(separator: ", ") }
        var out = ["\(name) (\(id)): data only, makes no computer"]
        out.append("Hosts allowed: \(list(hostsToAllow))")
        out.append("Hosts read: \(list(hostsToRead))")
        if secretTemplates.isEmpty {
            out.append("Secret templates: none")
        } else {
            out.append("Secret templates:")
            for t in secretTemplates {
                var line = "  \(t.template): \(t.envVar), sent to \(list(t.hosts)) in \(list(t.places))"
                if let prefix = t.knownPrefix { line += ", begins with \(prefix)" }
                out.append(line)
            }
        }
        out.append("Rules: \(allowCount) allow, \(holdCount) hold, \(denyCount) deny")
        for r in rules {
            var line = "  \(r.action.rawValue) \(r.id): \(r.when.fact) on \(r.when.host)"
            if let prefix = r.when.kind?.versionedPrefix { line += ", kind \(prefix)*" }
            if let equals = r.when.kind?.equals { line += ", kind \(equals)" }
            if let ask = r.ask { line += ", asks \"\(ask)\"" }
            out.append(line)
        }
        out.append("Decoders: \(list(decoders))")
        out.append("Panels: \(list(panels))")
        out.append("Tools: none")
        return out
    }
}

/// The extensions whose presets fill the app's forms, read from their manifests. Nothing here
/// changes a computer: each function returns what a form starts with, and the person confirms
/// it before anything is sent to the engine.
public struct ExtensionPresetCatalog: Equatable, Sendable {
    public let manifests: [ExtensionManifest]

    public init(manifests: [ExtensionManifest]) {
        self.manifests = manifests
    }

    /// Reads `<directory>/<id>/manifest.json` for each folder of `directory`, in the order of
    /// their names. One refused manifest refuses the catalog.
    public static func load(directory: URL) throws -> ExtensionPresetCatalog {
        let folders = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey]
        ).filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var manifests: [ExtensionManifest] = []
        for folder in folders {
            let url = folder.appendingPathComponent("manifest.json")
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let manifest = try ExtensionManifest.read(try Data(contentsOf: url))
            guard manifest.id == folder.lastPathComponent else { throw ExtensionManifestError.badId(manifest.id) }
            manifests.append(manifest)
        }
        return ExtensionPresetCatalog(manifests: manifests)
    }

    public func manifest(id: String) -> ExtensionManifest? {
        manifests.first { $0.id == id }
    }

    /// The Add Host form's rows for `manifest`: each host it allows, whether it is read by
    /// default, and whether the computer already allows it.
    public static func prefillAddHost(from manifest: ExtensionManifest, existingHosts: [String]) -> [PresetHostDraft] {
        let existing = Set(existingHosts.map { $0.lowercased() })
        let read = Set(manifest.presets.read)
        return manifest.presets.hosts.map {
            PresetHostDraft(host: $0, readByDefault: read.contains($0), alreadyPresent: existing.contains($0))
        }
    }

    /// The Add Secret form filled from `template`, with no value.
    public static func prefillAddSecret(from template: ExtensionManifest.SecretTemplate) -> PresetSecretDraft {
        PresetSecretDraft(
            name: template.template, envVar: template.envVar, hosts: template.hosts,
            readSuggested: template.hosts, places: template.places, knownPrefix: template.knownPrefix)
    }

    /// Every host, reading default, secret template and rule `manifest` brings.
    public static func grantPreview(for manifest: ExtensionManifest) -> ExtensionGrantPreview {
        ExtensionGrantPreview(
            id: manifest.id, name: manifest.name, needsComputer: false, hostsToAllow: manifest.presets.hosts,
            hostsToRead: manifest.presets.read, secretTemplates: manifest.presets.secrets, rules: manifest.rules,
            decoders: manifest.decoders, panels: manifest.panels.map(\.name))
    }

    /// A variable a secret template may name: one the engine attaches a secret under, and never
    /// one the system reads to find or load programs, or to know the user.
    public static func validSecretEnvVar(_ name: String) -> Bool {
        guard AttachNeeds.validEnvVar(name) else { return false }
        if ["PATH", "HOME", "USER", "SHELL", "TMPDIR", "PWD"].contains(name) { return false }
        return !name.hasPrefix("LD_") && !name.hasPrefix("DYLD_")
    }
}
