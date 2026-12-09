import Foundation
import RavineClient

/// The manifest of a data-only extension, as the files of `extensions/` hold it
/// (`extension-manifest-and-presets`): the hosts it allows, the hosts it reads by default, its
/// secret templates, its rules, decoders and panels. The engine's reader
/// (`engine/src/extensions/manifest.zig`) is the only reader: the app reads a manifest through
/// the client library (`ravine_extension_manifest_read`), so it refuses exactly what the engine
/// refuses, for the same reason and at the same place, and never shows a manifest the engine
/// would not import.
public struct ExtensionManifest: Equatable, Sendable {
    public let v: Int
    public let kind: String
    public let id: String
    public let name: String
    public let about: String?
    public let presets: Presets
    public let rules: [Rule]
    public let decoders: [String]
    public let panels: [Panel]
    /// Always empty: a manifest that asks for a tool is refused.
    public let tools: [String]
    /// The SHA-256 of the bytes the manifest was read from, as the engine's grants write it:
    /// 64 lower-case hex digits. Enabling passes it back, so what is enabled is what was shown.
    public let digest: String

    public struct Presets: Equatable, Sendable {
        public let hosts: [String]
        public let read: [String]
        public let secrets: [SecretTemplate]
    }

    /// What the Add Secret form is filled with. It holds no value.
    public struct SecretTemplate: Equatable, Sendable {
        public let template: String
        public let envVar: String
        public let hosts: [String]
        public let places: [String]
        public let knownPrefix: String?
    }

    public enum Action: String, CaseIterable, Equatable, Sendable { case allow, hold, deny }

    public struct Rule: Equatable, Sendable {
        public let id: String
        public let when: When
        public let action: Action
        /// The question a hold asks; only a hold has one.
        public let ask: String?

        public struct When: Equatable, Sendable {
            public let host: String
            public let fact: String
            public let kind: Kind?

            /// Exactly one of the two: a kind that begins with a text, or one that is it.
            public struct Kind: Equatable, Sendable {
                public let versionedPrefix: String?
                public let equals: String?
            }
        }
    }

    /// A panel: a file beside the manifest, or one written in it. Only its name is read here.
    public enum Panel: Equatable, Sendable {
        case file(String)
        case spec(id: String, title: String)

        public var name: String {
            switch self {
            case .file(let file): file
            case .spec(let id, _): id
            }
        }
    }

    /// Reads a manifest as the engine's `parseAndValidate` does, through the client library: its
    /// size; its nesting and number of values; strict JSON (RFC 8259) of UTF-8 bytes, with no byte
    /// order mark and no key named twice in an object, keys told apart by their bytes; then each
    /// part, field by field, where an explicit `null` is a value of the wrong type. A refusal names
    /// the engine's reason and the engine's path to the part refused.
    public static func read(_ data: Data) throws(ExtensionManifestError) -> ExtensionManifest {
        let reading: ExtensionManifestReading
        do throws(RavineError) {
            reading = try readExtensionManifest(data)
        } catch {
            throw ExtensionManifestError(.notRead)
        }
        switch reading {
        case .refused(let reason, let field):
            guard let reason = ExtensionManifestError.Reason(rawValue: reason) else {
                throw ExtensionManifestError(.notRead)
            }
            throw ExtensionManifestError(reason, at: field)
        case .manifest(let json):
            guard let wire = try? JSONDecoder().decode(WireManifest.self, from: json), let manifest = wire.manifest else {
                throw ExtensionManifestError(.notRead)
            }
            return manifest
        }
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
        public static let placeBytes = 72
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
}

/// Why a manifest was refused, and where: the engine's reason (`Error` in
/// `engine/src/extensions/manifest.zig`) and the path its `Diagnostic` names, such as
/// `presets.hosts[2]` or `rules[0].when.kind.equals`.
public struct ExtensionManifestError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Reason: String, Equatable, Sendable {
        /// Larger than `Limits.manifestBytes`.
        case tooLarge
        /// Not JSON, JSON with something after its value, or bytes that are not UTF-8.
        case notJson
        /// An object that names one key twice.
        case duplicateKey
        /// A key this version of the manifest does not have.
        case unknownField
        case missingField
        /// A value of the wrong JSON type, an explicit `null` among them.
        case wrongType
        /// `v` is not the integer 1.
        case badVersion
        /// `kind` is not `declarative`.
        case unsupportedKind
        case badId
        /// A text that is empty, too long, or holds a control or an invisible character.
        case badText
        case badHost
        /// A host read, sent a secret or ruled on that the manifest does not allow.
        case hostNotListed
        case badEnvVar
        case badPlace
        case badPrefix
        case badAction
        /// A held rule with no question, or a question on a rule that does not hold.
        case badAsk
        case badRule
        /// A decoder or panel file that is not a plain file name beside the manifest.
        case badPath
        /// A panel that is neither a file name nor an object.
        case badPanel
        case unknownTool
        /// A list longer than its limit, a panel nested deeper than its limit, or a manifest
        /// nested too deep or holding too many values.
        case tooMany
        case duplicateEntry
        /// The engine's reader gave no answer the app reads: the library ran out of memory, or
        /// answered in a form this build does not know. Nothing was read.
        case notRead
    }

    public let reason: Reason
    /// The path to the part refused, empty for the manifest as a whole.
    public let at: String

    public init(_ reason: Reason, at: String = "") {
        self.reason = reason
        self.at = at
    }

    public var description: String { at.isEmpty ? reason.rawValue : "\(reason.rawValue) at \(at)" }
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
            guard manifest.id == folder.lastPathComponent else { throw ExtensionManifestError(.badId, at: "id") }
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
}

// ---------------------------------------------------------------------------------------------
// The manifest as the client library writes it
// ---------------------------------------------------------------------------------------------

/// The manifest as `ravine_extension_manifest_read` answers it. Every field is always written:
/// one the manifest left out is `null` or an empty list.
private struct WireManifest: Decodable {
    let v: Int
    let kind: String
    let id: String
    let name: String
    let about: String?
    let digest: String
    let presets: WirePresets
    let rules: [WireRule]
    let decoders: [String]
    let panels: [WirePanel]
    let tools: [String]

    /// The manifest, or nil when the library wrote an action this build does not know.
    var manifest: ExtensionManifest? {
        var out: [ExtensionManifest.Rule] = []
        for r in rules {
            guard let action = ExtensionManifest.Action(rawValue: r.action) else { return nil }
            let kind = r.when.kind.map { ExtensionManifest.Rule.When.Kind(versionedPrefix: $0.versionedPrefix, equals: $0.equals) }
            out.append(.init(id: r.id, when: .init(host: r.when.host, fact: r.when.fact, kind: kind), action: action, ask: r.ask))
        }
        return ExtensionManifest(
            v: v, kind: kind, id: id, name: name, about: about,
            presets: .init(
                hosts: presets.hosts, read: presets.read,
                secrets: presets.secrets.map {
                    .init(template: $0.template, envVar: $0.envVar, hosts: $0.hosts, places: $0.places, knownPrefix: $0.knownPrefix)
                }),
            rules: out, decoders: decoders, panels: panels.map(\.panel), tools: tools, digest: digest)
    }
}

private struct WirePresets: Decodable {
    let hosts: [String]
    let read: [String]
    let secrets: [WireSecret]
}

private struct WireSecret: Decodable {
    let template: String
    let envVar: String
    let hosts: [String]
    let places: [String]
    let knownPrefix: String?

    enum CodingKeys: String, CodingKey {
        case template, hosts, places
        case envVar = "env_var"
        case knownPrefix = "known_prefix"
    }
}

private struct WireRule: Decodable {
    let id: String
    let when: WireWhen
    let action: String
    let ask: String?
}

private struct WireWhen: Decodable {
    let host: String
    let fact: String
    let kind: WireKind?
}

private struct WireKind: Decodable {
    let versionedPrefix: String?
    let equals: String?

    enum CodingKeys: String, CodingKey {
        case equals
        case versionedPrefix = "versioned_prefix"
    }
}

/// A panel: its file's name, or the name and title of one written in the manifest.
private struct WirePanel: Decodable {
    let panel: ExtensionManifest.Panel

    private struct Spec: Decodable {
        let id: String
        let title: String
    }

    init(from decoder: any Decoder) throws {
        let one = try decoder.singleValueContainer()
        if let file = try? one.decode(String.self) {
            panel = .file(file)
        } else {
            let spec = try one.decode(Spec.self)
            panel = .spec(id: spec.id, title: spec.title)
        }
    }
}
