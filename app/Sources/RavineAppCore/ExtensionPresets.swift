import CryptoKit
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
    /// The SHA-256 of the bytes the manifest was read from, as the engine's grants write it:
    /// 64 lower-case hex digits. Enabling passes it back, so what is enabled is what was shown.
    public private(set) var digest = ""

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

    /// Reads a manifest and holds it to every rule the engine's reader
    /// (`engine/src/extensions/manifest.zig`) holds it to: its size, nesting and number of values,
    /// no key named twice, the integer version 1, its kind, no unknown key, no tool, and every
    /// id, text, host, place, variable, prefix, fact, match and file name as the engine takes
    /// it, within every list's limit, with no entry twice, and reading, secrets and rules only on
    /// hosts it allows.
    public static func read(_ data: Data) throws -> ExtensionManifest {
        guard data.count <= Limits.manifestBytes else { throw ExtensionManifestError.tooLarge }
        let scan = try ManifestScan(Array(data))
        guard scan.depth <= Limits.depth, scan.values <= Limits.values else { throw ExtensionManifestError.tooMany("manifest") }
        // The engine reads `v` as JSON's integer 1 only: `1.0` or `1e0` decode as 1 in Swift.
        if let v = scan.topLevelV, v != "1" { throw ExtensionManifestError.badVersion }
        var manifest: ExtensionManifest
        do {
            manifest = try JSONDecoder().decode(ExtensionManifest.self, from: data)
        } catch let error as ExtensionManifestError {
            throw error
        } catch {
            throw ExtensionManifestError.malformed
        }
        try manifest.validate()
        try Self.validatePanelDepth(data)
        manifest.digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return manifest
    }

    /// The limits of the engine's reader (`limits` in `engine/src/extensions/manifest.zig`).
    public enum Limits {
        public static let manifestBytes = 64 * 1024
        public static let idBytes = 64
        public static let nameBytes = 80
        public static let aboutBytes = 200
        public static let hosts = 32
        public static let secrets = 8
        public static let secretHosts = 8
        public static let places = 8
        public static let prefixBytes = 32
        public static let rules = 64
        public static let askBytes = 200
        public static let factBytes = 64
        public static let matchBytes = 128
        public static let decoders = 16
        public static let panels = 16
        public static let fileBytes = 64
        public static let panelDepth = 8
        public static let depth = panelDepth + 4
        public static let values = 4096
    }

    /// The largest manifest read, in bytes.
    public static let maxBytes = Limits.manifestBytes

    func validate() throws {
        guard Self.validId(id) else { throw ExtensionManifestError.badId(id) }
        try Self.text(name, max: Limits.nameBytes, field: "name")
        if let about { try Self.text(about, max: Limits.aboutBytes, field: "about") }
        if let tool = tools.first { throw ExtensionManifestError.unknownTool(tool) }
        try Self.validateHosts(presets.hosts, max: Limits.hosts, field: "presets.hosts")
        try Self.validateHosts(presets.read, max: Limits.hosts, field: "presets.read")
        let allowed = Set(presets.hosts)
        if let host = presets.read.first(where: { !allowed.contains($0) }) {
            throw ExtensionManifestError.hostNotListed(host)
        }
        guard presets.secrets.count <= Limits.secrets else { throw ExtensionManifestError.tooMany("presets.secrets") }
        var templates = Set<String>()
        for secret in presets.secrets {
            guard Self.validId(secret.template) else { throw ExtensionManifestError.badId(secret.template) }
            guard templates.insert(secret.template).inserted else {
                throw ExtensionManifestError.duplicateEntry(secret.template)
            }
            guard ExtensionPresetCatalog.validSecretEnvVar(secret.envVar) else {
                throw ExtensionManifestError.badEnvVar(secret.envVar)
            }
            guard !secret.hosts.isEmpty, !secret.places.isEmpty else { throw ExtensionManifestError.malformed }
            try Self.validateHosts(secret.hosts, max: Limits.secretHosts, field: "presets.secrets.hosts")
            if let host = secret.hosts.first(where: { !allowed.contains($0) }) {
                throw ExtensionManifestError.hostNotListed(host)
            }
            guard secret.places.count <= Limits.places else { throw ExtensionManifestError.tooMany("presets.secrets.places") }
            for (i, place) in secret.places.enumerated() {
                guard Self.validPlace(place) else { throw ExtensionManifestError.badPlace(place) }
                if secret.places[..<i].contains(where: { Self.samePlace($0, place) }) {
                    throw ExtensionManifestError.duplicateEntry(place)
                }
            }
            if let prefix = secret.knownPrefix, !Self.validPrefix(prefix) {
                throw ExtensionManifestError.badPrefix(prefix)
            }
        }
        guard rules.count <= Limits.rules else { throw ExtensionManifestError.tooMany("rules") }
        var ruleIds = Set<String>()
        for rule in rules {
            guard Self.validId(rule.id) else { throw ExtensionManifestError.badId(rule.id) }
            guard ruleIds.insert(rule.id).inserted else { throw ExtensionManifestError.duplicateEntry(rule.id) }
            if let ask = rule.ask { try Self.text(ask, max: Limits.askBytes, field: "ask") }
            guard (rule.action == .hold) == (rule.ask != nil) else { throw ExtensionManifestError.badAsk(rule.id) }
            guard Self.validHost(rule.when.host) else { throw ExtensionManifestError.badHost(rule.when.host) }
            guard allowed.contains(rule.when.host) else { throw ExtensionManifestError.hostNotListed(rule.when.host) }
            guard Self.validFact(rule.when.fact) else { throw ExtensionManifestError.badFact(rule.when.fact) }
            if let kind = rule.when.kind, let match = kind.versionedPrefix ?? kind.equals, !Self.validMatch(match) {
                throw ExtensionManifestError.badMatch(match)
            }
        }
        guard decoders.count <= Limits.decoders else { throw ExtensionManifestError.tooMany("decoders") }
        var files = Set<String>()
        for file in decoders {
            guard Self.validFile(file, ext: ".rvn") else { throw ExtensionManifestError.badPath(file) }
            guard files.insert(file).inserted else { throw ExtensionManifestError.duplicateEntry(file) }
        }
        guard panels.count <= Limits.panels else { throw ExtensionManifestError.tooMany("panels") }
        var panelNames = Set<String>()
        for panel in panels {
            switch panel {
            case .file(let file):
                guard Self.validFile(file, ext: ".json") else { throw ExtensionManifestError.badPath(file) }
            case .spec(let id, let title):
                guard Self.validId(id) else { throw ExtensionManifestError.badId(id) }
                try Self.text(title, max: Limits.nameBytes, field: "panels.title")
            }
            guard panelNames.insert(panel.name).inserted else { throw ExtensionManifestError.duplicateEntry(panel.name) }
        }
    }

    static func validateHosts(_ hosts: [String], max: Int, field: String) throws {
        guard hosts.count <= max else { throw ExtensionManifestError.tooMany(field) }
        var seen = Set<String>()
        for host in hosts {
            guard Self.validHost(host) else { throw ExtensionManifestError.badHost(host) }
            guard seen.insert(host).inserted else { throw ExtensionManifestError.duplicateEntry(host) }
        }
    }

    static func text(_ s: String, max: Int, field: String) throws {
        guard Self.validText(s, max: max) else { throw ExtensionManifestError.badText(field) }
    }

    /// A panel written in the manifest nests no deeper than `Limits.panelDepth`, itself counted.
    static func validatePanelDepth(_ data: Data) throws {
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let panels = top["panels"] as? [Any]
        else { return }
        func within(_ v: Any, _ depth: Int) -> Bool {
            if depth == 0 { return false }
            if let o = v as? [String: Any] { return o.values.allSatisfy { within($0, depth - 1) } }
            if let a = v as? [Any] { return a.allSatisfy { within($0, depth - 1) } }
            return true
        }
        for panel in panels where panel is [String: Any] && !within(panel, Limits.panelDepth) {
            throw ExtensionManifestError.tooMany("panels")
        }
    }

    /// A text a person reads, as the engine's `validText` takes it: 1 to `max` bytes of UTF-8,
    /// with no control character and no invisible or direction-changing one.
    public static func validText(_ s: String, max: Int) -> Bool {
        let count = s.utf8.count
        guard count > 0, count <= max else { return false }
        return s.unicodeScalars.allSatisfy { scalar in
            let cp = scalar.value
            if cp < 0x20 || (cp >= 0x7f && cp <= 0x9f) { return false }
            return !invisibleRanges.contains { cp >= $0.0 && cp <= $0.1 }
        }
    }

    /// The engine's `invisible`: soft hyphen, combining grapheme joiner, Arabic letter mark,
    /// Hangul fillers, Mongolian vowel separator, zero-width and direction marks, line and
    /// paragraph separators, embeddings and isolates, word joiner and invisible operators,
    /// variation selectors, the byte order mark, interlinear annotations and tag characters.
    static let invisibleRanges: [(UInt32, UInt32)] = [
        (0x00ad, 0x00ad), (0x034f, 0x034f), (0x061c, 0x061c), (0x115f, 0x1160), (0x180e, 0x180e),
        (0x200b, 0x200f), (0x2028, 0x202e), (0x2060, 0x206f), (0x3164, 0x3164), (0xfe00, 0xfe0f),
        (0xfeff, 0xfeff), (0xffa0, 0xffa0), (0xfff9, 0xfffb), (0xe0000, 0xe007f),
    ]

    /// The known beginning of a secret's values: printable ASCII with no space.
    public static func validPrefix(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        return !bytes.isEmpty && bytes.count <= Limits.prefixBytes && bytes.allSatisfy { $0 >= 0x21 && $0 <= 0x7e }
    }

    /// A fact a rule reads: a lower-case letter, then `[a-z0-9_]`.
    public static func validFact(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard let first = bytes.first, lower(first), bytes.count <= Limits.factBytes else { return false }
        return bytes.allSatisfy { lower($0) || digit($0) || $0 == UInt8(ascii: "_") }
    }

    /// The kind a rule matches: `[A-Za-z0-9._:/-]`.
    public static func validMatch(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty, bytes.count <= Limits.matchBytes else { return false }
        return bytes.allSatisfy { b in
            lower(b) || upper(b) || digit(b) || [UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: ":"), UInt8(ascii: "/")].contains(b)
        }
    }

    /// Whether two places name the same place: a header's name and an authorization's scheme
    /// are read whatever their case, a query's or a cookie's name is not (`samePlace`).
    public static func samePlace(_ a: String, _ b: String) -> Bool {
        for kind in ["header:", "authorization:"] where a.hasPrefix(kind) && b.hasPrefix(kind) {
            return a.lowercased() == b.lowercased()
        }
        return a == b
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
    /// An object that names one key twice, however the key is written.
    case duplicateKey(String)
    /// A list over its limit, or a manifest nested too deep or holding too many values.
    case tooMany(String)
    case badText(String)
    case badPrefix(String)
    case badFact(String)
    case badMatch(String)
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
    public let digest: String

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
        out.append("Digest: \(digest)")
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
            decoders: manifest.decoders, panels: manifest.panels.map(\.name), digest: manifest.digest)
    }

    /// Variables a program, a shell or an interpreter reads to find, load or start code, to know
    /// the user, or to choose where its connections go and which certificates it trusts
    /// (`system_env_vars` in the engine's reader).
    public static let systemEnvVars: Set<String> = [
        "PATH", "HOME", "USER", "SHELL", "TMPDIR", "PWD", "ENV", "BASH_ENV", "NODE_OPTIONS", "PYTHONPATH",
        "PYTHONSTARTUP", "PERL5OPT", "PERL5LIB", "RUBYOPT", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
        "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS", "GIT_SSH_COMMAND",
    ]

    /// A variable a secret template may name: one the engine attaches a secret under, and none
    /// of `systemEnvVars` or the dynamic loader's.
    public static func validSecretEnvVar(_ name: String) -> Bool {
        guard AttachNeeds.validEnvVar(name), !systemEnvVars.contains(name) else { return false }
        return !name.hasPrefix("LD_") && !name.hasPrefix("DYLD_")
    }
}

/// A pass over a manifest's bytes before they are decoded: how deeply they nest, how many
/// values they hold (each `,`, `[` and `{`, as the engine's `shapeOf` counts), every object's
/// keys as they decode, so a key named twice is refused however it is escaped, and the raw text
/// of the top-level `v`. A byte order mark is refused, as the engine's JSON reader refuses it.
/// Other malformed JSON is left to the decoder that follows.
struct ManifestScan {
    private(set) var depth = 0
    private(set) var values = 0
    private(set) var topLevelV: String?

    private enum Frame {
        case object(keys: Set<String>, expectingKey: Bool, lastKey: String?)
        case array
    }

    init(_ bytes: [UInt8]) throws {
        if bytes.starts(with: [0xef, 0xbb, 0xbf]) { throw ExtensionManifestError.malformed }
        var stack: [Frame] = []
        var i = 0
        func readString() throws -> String {
            // `bytes[i]` is the opening quote.
            i += 1
            var out: [UInt8] = []
            var units: [UInt16] = []
            func flushUnits() {
                if !units.isEmpty {
                    out += Array(String(decoding: units, as: UTF16.self).utf8)
                    units.removeAll()
                }
            }
            while i < bytes.count {
                let c = bytes[i]
                if c == UInt8(ascii: "\"") {
                    i += 1
                    flushUnits()
                    return String(decoding: out, as: UTF8.self)
                }
                if c == UInt8(ascii: "\\"), i + 1 < bytes.count {
                    let e = bytes[i + 1]
                    if e == UInt8(ascii: "u"), i + 5 < bytes.count,
                        let unit = UInt16(String(decoding: bytes[(i + 2)...(i + 5)], as: UTF8.self), radix: 16)
                    {
                        units.append(unit)
                        i += 6
                        continue
                    }
                    flushUnits()
                    let simple: [UInt8: UInt8] = [
                        UInt8(ascii: "n"): 0x0a, UInt8(ascii: "t"): 0x09, UInt8(ascii: "r"): 0x0d,
                        UInt8(ascii: "b"): 0x08, UInt8(ascii: "f"): 0x0c,
                    ]
                    out.append(simple[e] ?? e)
                    i += 2
                    continue
                }
                flushUnits()
                out.append(c)
                i += 1
            }
            throw ExtensionManifestError.malformed
        }
        while i < bytes.count {
            let c = bytes[i]
            switch c {
            case UInt8(ascii: "\""):
                let s = try readString()
                if case .object(var keys, let expectingKey, _) = stack.last, expectingKey {
                    guard keys.insert(s).inserted else { throw ExtensionManifestError.duplicateKey(s) }
                    stack[stack.count - 1] = .object(keys: keys, expectingKey: false, lastKey: s)
                } else if stack.count == 1, case .object(_, _, "v") = stack.last {
                    topLevelV = "\"" + s + "\""
                }
                continue
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                values += 1
                stack.append(c == UInt8(ascii: "{") ? .object(keys: [], expectingKey: true, lastKey: nil) : .array)
                depth = max(depth, stack.count)
                if stack.count == 2, case .object(_, _, "v") = stack[0] { topLevelV = "[" }
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if !stack.isEmpty { stack.removeLast() }
            case UInt8(ascii: ","):
                values += 1
                if case .object(let keys, _, _) = stack.last {
                    stack[stack.count - 1] = .object(keys: keys, expectingKey: true, lastKey: nil)
                }
            case UInt8(ascii: " "), 0x0a, 0x0d, 0x09, UInt8(ascii: ":"):
                break
            default:
                // A number or a literal: its raw text, read whole.
                var end = i
                while end < bytes.count, !" \n\r\t,]}:".utf8.contains(bytes[end]) { end += 1 }
                if stack.count == 1, case .object(_, _, "v") = stack.last {
                    topLevelV = String(decoding: bytes[i..<end], as: UTF8.self)
                }
                i = end
                continue
            }
            i += 1
        }
    }
}
