import CryptoKit
import Foundation

/// The manifest of a data-only extension, as the files of `extensions/` hold it
/// (`extension-manifest-and-presets`): the hosts it allows, the hosts it reads by default, its
/// secret templates, its rules, decoders and panels. The engine's reader
/// (`engine/src/extensions/manifest.zig`) is what imports a manifest; the app reads the same
/// file to fill its forms, and refuses exactly what the engine refuses, for the same reason and
/// at the same place, so it never shows a manifest the engine would not import.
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

    /// Reads a manifest as the engine's `parseAndValidate` does, check for check and in its
    /// order: its size; its nesting and number of values; strict JSON (RFC 8259) of UTF-8 bytes,
    /// with no byte order mark and no key named twice in an object, keys told apart by their
    /// bytes; then each part, field by field, where an explicit `null` is a value of the wrong
    /// type. A refusal names the engine's reason and the engine's path to the part refused.
    public static func read(_ data: Data) throws(ExtensionManifestError) -> ExtensionManifest {
        guard data.count <= Limits.manifestBytes else { throw ExtensionManifestError(.tooLarge) }
        let bytes = [UInt8](data)
        // Nesting and the number of values are bounded before the JSON is read, as the engine
        // bounds them before it builds its tree.
        let shape = shapeOf(bytes)
        guard shape.depth <= Limits.depth, shape.values <= Limits.values else { throw ExtensionManifestError(.tooMany) }
        let root: ManifestJSON
        do throws(JSONFault) {
            root = try StrictJSON.parse(bytes)
        } catch {
            switch error {
            case .notJson: throw ExtensionManifestError(.notJson)
            case .duplicateKey(let at): throw ExtensionManifestError(.duplicateKey, at: at)
            }
        }
        var r = ManifestReader()
        return try r.manifest(root, digest: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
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

    // The checks below read bytes, as the engine's do: Swift's `String` compares and splits by
    // characters, which could take two different byte sequences as one.

    /// A text a person reads, as the engine's `validText` takes it: 1 to `max` bytes of UTF-8,
    /// with no control character and no invisible or direction-changing one.
    public static func validText(_ s: String, max: Int) -> Bool { validText(Array(s.utf8), max: max) }

    static func validText(_ s: [UInt8], max: Int) -> Bool {
        guard !s.isEmpty, s.count <= max else { return false }
        let decoded = String(decoding: s, as: UTF8.self)
        // Bytes that are not UTF-8 decode to U+FFFD and so read back as other bytes.
        guard Array(decoded.utf8) == s else { return false }
        return decoded.unicodeScalars.allSatisfy { scalar in
            let cp = scalar.value
            if cp < 0x20 || (cp >= 0x7f && cp <= 0x9f) { return false }
            return !invisibleRanges.contains { cp >= $0.0 && cp <= $0.1 }
        }
    }

    /// The engine's `invisible`: soft hyphen, combining grapheme joiner, Arabic letter mark,
    /// Hangul fillers, Mongolian variation selectors and vowel separator, zero-width and
    /// direction marks, line and paragraph separators, embeddings and isolates, word joiner and
    /// invisible operators, variation selectors and their supplement, the byte order mark,
    /// interlinear annotations and tag characters.
    static let invisibleRanges: [(UInt32, UInt32)] = [
        (0x00ad, 0x00ad), (0x034f, 0x034f), (0x061c, 0x061c), (0x115f, 0x1160), (0x180b, 0x180e),
        (0x200b, 0x200f), (0x2028, 0x202e), (0x2060, 0x206f), (0x3164, 0x3164), (0xfe00, 0xfe0f),
        (0xfeff, 0xfeff), (0xffa0, 0xffa0), (0xfff9, 0xfffb), (0xe0000, 0xe007f), (0xe0100, 0xe01ef),
    ]

    /// The known beginning of a secret's values: printable ASCII with no space.
    public static func validPrefix(_ s: String) -> Bool { validPrefix(Array(s.utf8)) }

    static func validPrefix(_ s: [UInt8]) -> Bool {
        !s.isEmpty && s.count <= Limits.prefixBytes && s.allSatisfy { $0 >= 0x21 && $0 <= 0x7e }
    }

    /// A fact a rule reads: a lower-case letter, then `[a-z0-9_]`.
    public static func validFact(_ s: String) -> Bool { validFact(Array(s.utf8)) }

    static func validFact(_ s: [UInt8]) -> Bool {
        guard let first = s.first, lower(first), s.count <= Limits.factBytes else { return false }
        return s.allSatisfy { lower($0) || digit($0) || $0 == UInt8(ascii: "_") }
    }

    /// The kind a rule matches: `[A-Za-z0-9._:/-]`.
    public static func validMatch(_ s: String) -> Bool { validMatch(Array(s.utf8)) }

    static func validMatch(_ s: [UInt8]) -> Bool {
        guard !s.isEmpty, s.count <= Limits.matchBytes else { return false }
        return s.allSatisfy { b in
            lower(b) || upper(b) || digit(b) || b == UInt8(ascii: "-") || b == UInt8(ascii: "_") || b == UInt8(ascii: ".")
                || b == UInt8(ascii: ":") || b == UInt8(ascii: "/")
        }
    }

    /// Whether two places name the same place: a header's name and an authorization's scheme
    /// are read whatever their case, a query's or a cookie's name is not (`samePlace`).
    public static func samePlace(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8)
        let b = Array(b.utf8)
        for kind in ["header:", "authorization:"].map({ Array($0.utf8) }) where a.starts(with: kind) && b.starts(with: kind) {
            return a.count == b.count && zip(a, b).allSatisfy { asciiLower($0) == asciiLower($1) }
        }
        return a == b
    }

    /// An id: `[a-z0-9]` with `-` between, up to 64 bytes (`validId` in the engine's reader).
    public static func validId(_ s: String) -> Bool { validId(Array(s.utf8)) }

    static func validId(_ s: [UInt8]) -> Bool {
        guard !s.isEmpty, s.count <= Limits.idBytes, s.first != UInt8(ascii: "-"), s.last != UInt8(ascii: "-") else {
            return false
        }
        return s.allSatisfy { lower($0) || digit($0) || $0 == UInt8(ascii: "-") }
    }

    /// Zones that never name a public host (`private_zones` in the engine's reader).
    static let privateZones: Set<String> = [
        "localhost", "local", "localdomain", "internal", "intranet", "lan", "home", "corp", "private", "test",
        "invalid", "example", "onion", "arpa",
    ]

    /// A public DNS name, as the engine's reader takes it (`validHost`): lower case, two labels
    /// at least, each of `[a-z0-9-]` with no `-` at either end, a last label of letters or
    /// `xn--`, and not in a private or reserved zone. No address, wildcard or port is one.
    public static func validHost(_ host: String) -> Bool { validHost(Array(host.utf8)) }

    static func validHost(_ h: [UInt8]) -> Bool {
        guard !h.isEmpty, h.count <= 253 else { return false }
        let labels = h.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63, label.first != UInt8(ascii: "-"), label.last != UInt8(ascii: "-") else {
                return false
            }
            guard label.allSatisfy({ lower($0) || digit($0) || $0 == UInt8(ascii: "-") }) else { return false }
        }
        let last = Array(labels[labels.count - 1])
        guard last.starts(with: Array("xn--".utf8)) || last.allSatisfy(lower) else { return false }
        return !privateZones.contains(String(decoding: last, as: UTF8.self))
    }

    /// A place the boundary swaps a secret into (`helper/boundary/config.zig`).
    public static func validPlace(_ place: String) -> Bool {
        let s = Array(place.utf8)
        guard s.count <= Limits.placeBytes else { return false }
        if s == Array("basic-password".utf8) || s == Array("path-segment".utf8) { return true }
        guard let colon = s.firstIndex(of: UInt8(ascii: ":")) else { return false }
        let kind = String(decoding: s[..<colon], as: UTF8.self)
        let arg = s[(colon + 1)...]
        guard !arg.isEmpty, ["header", "authorization", "query", "cookie"].contains(kind) else { return false }
        return arg.allSatisfy {
            lower($0) || upper($0) || digit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
                || $0 == UInt8(ascii: ".")
        }
    }

    /// A plain file name beside the manifest, ending in `ext`: never `..`, a directory or an
    /// absolute path.
    public static func validFile(_ file: String, ext: String) -> Bool { validFile(Array(file.utf8), ext: ext) }

    static func validFile(_ s: [UInt8], ext: String) -> Bool {
        let e = Array(ext.utf8)
        guard s.count > e.count, s.count <= Limits.fileBytes, s.suffix(e.count).elementsEqual(e) else { return false }
        let stem = s.dropLast(e.count)
        guard let first = stem.first, first != UInt8(ascii: "-"), first != UInt8(ascii: "_") else { return false }
        return stem.allSatisfy { lower($0) || digit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }
    }
}

private func lower(_ b: UInt8) -> Bool { b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z") }
private func upper(_ b: UInt8) -> Bool { b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") }
private func digit(_ b: UInt8) -> Bool { b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") }
private func asciiLower(_ b: UInt8) -> UInt8 { upper(b) ? b + 32 : b }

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

/// How deeply `bytes` nest `[` and `{` outside strings, and how many `,`, `[` and `{` they hold
/// there, as the engine's `shapeOf` counts them. Bytes that are not JSON are refused by the
/// parser after; here they are only counted.
func shapeOf(_ bytes: [UInt8]) -> (depth: Int, values: Int) {
    var depth = 0
    var deepest = 0
    var values = 0
    var inString = false
    var escaped = false
    for c in bytes {
        if inString {
            if escaped {
                escaped = false
            } else if c == UInt8(ascii: "\\") {
                escaped = true
            } else if c == UInt8(ascii: "\"") {
                inString = false
            }
            continue
        }
        switch c {
        case UInt8(ascii: "\""): inString = true
        case UInt8(ascii: "["), UInt8(ascii: "{"):
            depth += 1
            values += 1
            deepest = max(deepest, depth)
        case UInt8(ascii: "]"), UInt8(ascii: "}"): depth = max(depth - 1, 0)
        case UInt8(ascii: ","): values += 1
        default: break
        }
    }
    return (deepest, values)
}

/// A JSON value as the engine's tree holds it: a string as its decoded UTF-8 bytes, a number as
/// it is written, an object's members in the order they are written.
indirect enum ManifestJSON: Sendable {
    case object([ManifestJSONMember])
    case array([ManifestJSON])
    case string([UInt8])
    case number([UInt8])
    case bool(Bool)
    case null
}

struct ManifestJSONMember: Sendable {
    let key: [UInt8]
    let value: ManifestJSON
}

enum JSONFault: Error, Equatable {
    case notJson
    /// A key named twice in one object, with its path as the engine's diagnostic writes it.
    case duplicateKey(String)
}

/// A strict JSON reader (RFC 8259) that refuses what the engine's `std.json` refuses, at the
/// same point of the bytes: a byte order mark, bytes that are not UTF-8 (overlong forms, encoded
/// surrogates and code points past U+10FFFF among them), a control character in a string, an
/// escape JSON does not have, a surrogate escape without its pair, a number JSON does not write
/// (`01`, `1.`, `.5`, `+1`), a trailing comma, and anything after the value. A key named twice
/// is refused once its second value is read, as the engine's tree refuses it, so a key named
/// twice inside that value is the one refused.
struct StrictJSON {
    private let b: [UInt8]
    private var i = 0
    /// Where the value being read sits: the key being read in each object around it, and the
    /// index in each array.
    private var path: [PathPart] = []

    private enum PathPart {
        case key([UInt8])
        case index(Int)
    }

    /// The byte order marks of UTF-8, UTF-16 and UTF-32, in either byte order.
    static let byteOrderMarks: [[UInt8]] = [
        [0xef, 0xbb, 0xbf], [0xff, 0xfe], [0xfe, 0xff], [0xff, 0xfe, 0x00, 0x00], [0x00, 0x00, 0xfe, 0xff],
    ]

    static func parse(_ bytes: [UInt8]) throws(JSONFault) -> ManifestJSON {
        if byteOrderMarks.contains(where: { bytes.starts(with: $0) }) { throw .notJson }
        var p = StrictJSON(b: bytes)
        p.skipSpace()
        let value = try p.value()
        p.skipSpace()
        guard p.i == bytes.count else { throw .notJson }
        return value
    }

    private init(b: [UInt8]) {
        self.b = b
    }

    private var peek: UInt8? { i < b.count ? b[i] : nil }

    private mutating func skipSpace() {
        while let c = peek, c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d { i += 1 }
    }

    private mutating func value() throws(JSONFault) -> ManifestJSON {
        guard let c = peek else { throw .notJson }
        switch c {
        case UInt8(ascii: "{"): return try object()
        case UInt8(ascii: "["): return try array()
        case UInt8(ascii: "\""): return .string(try string())
        case UInt8(ascii: "t"):
            try literal("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try literal("false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try literal("null")
            return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return .number(try number())
        default: throw .notJson
        }
    }

    private mutating func literal(_ word: StaticString) throws(JSONFault) {
        let w = UnsafeBufferPointer(start: word.utf8Start, count: word.utf8CodeUnitCount)
        guard b.count - i >= w.count, b[i..<i + w.count].elementsEqual(w) else { throw .notJson }
        i += w.count
    }

    private mutating func object() throws(JSONFault) -> ManifestJSON {
        i += 1
        skipSpace()
        var members: [ManifestJSONMember] = []
        if peek == UInt8(ascii: "}") {
            i += 1
            return .object(members)
        }
        while true {
            guard peek == UInt8(ascii: "\"") else { throw .notJson }
            let key = try string()
            skipSpace()
            guard peek == UInt8(ascii: ":") else { throw .notJson }
            i += 1
            skipSpace()
            path.append(.key(key))
            let v = try value()
            path.removeLast()
            if members.contains(where: { $0.key == key }) { throw .duplicateKey(pathTo(key)) }
            members.append(ManifestJSONMember(key: key, value: v))
            skipSpace()
            switch peek {
            case UInt8(ascii: ","):
                i += 1
                skipSpace()
            case UInt8(ascii: "}"):
                i += 1
                return .object(members)
            default: throw .notJson
            }
        }
    }

    private mutating func array() throws(JSONFault) -> ManifestJSON {
        i += 1
        skipSpace()
        var items: [ManifestJSON] = []
        if peek == UInt8(ascii: "]") {
            i += 1
            return .array(items)
        }
        while true {
            path.append(.index(items.count))
            items.append(try value())
            path.removeLast()
            skipSpace()
            switch peek {
            case UInt8(ascii: ","):
                i += 1
                skipSpace()
            case UInt8(ascii: "]"):
                i += 1
                return .array(items)
            default: throw .notJson
            }
        }
    }

    /// The path of `key` in the object being read, as the engine's `writePath` writes it: each
    /// object around it by the key being read, joined with `.`, each array by `[index]`, every
    /// key by its printable beginning, cut to the engine's diagnostic.
    private func pathTo(_ key: [UInt8]) -> String {
        var out: [UInt8] = []
        for part in path {
            switch part {
            case .key(let k):
                if !out.isEmpty { out.append(UInt8(ascii: ".")) }
                out += keyText(k)
            case .index(let n):
                out += Array("[\(n)]".utf8)
            }
        }
        if !out.isEmpty { out.append(UInt8(ascii: ".")) }
        out += keyText(key)
        return String(decoding: out.prefix(ManifestReader.diagnosticBytes), as: UTF8.self)
    }

    private mutating func string() throws(JSONFault) -> [UInt8] {
        i += 1
        var out: [UInt8] = []
        while true {
            guard let c = peek else { throw .notJson }
            switch c {
            case 0x00...0x1f: throw .notJson
            case UInt8(ascii: "\""):
                i += 1
                return out
            case UInt8(ascii: "\\"):
                i += 1
                try escape(into: &out)
            case 0x20...0x7f:
                out.append(c)
                i += 1
            default:
                try utf8(into: &out)
            }
        }
    }

    private mutating func escape(into out: inout [UInt8]) throws(JSONFault) {
        guard let c = peek else { throw .notJson }
        i += 1
        switch c {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(c)
        case UInt8(ascii: "b"): out.append(0x08)
        case UInt8(ascii: "f"): out.append(0x0c)
        case UInt8(ascii: "n"): out.append(0x0a)
        case UInt8(ascii: "r"): out.append(0x0d)
        case UInt8(ascii: "t"): out.append(0x09)
        case UInt8(ascii: "u"):
            var cp = try hex4()
            if (0xd800...0xdbff).contains(cp) {
                guard peek == UInt8(ascii: "\\") else { throw .notJson }
                i += 1
                guard peek == UInt8(ascii: "u") else { throw .notJson }
                i += 1
                let low = try hex4()
                guard (0xdc00...0xdfff).contains(low) else { throw .notJson }
                cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00)
            } else if (0xdc00...0xdfff).contains(cp) {
                throw .notJson
            }
            guard let scalar = Unicode.Scalar(cp) else { throw .notJson }
            out += Array(String(Character(scalar)).utf8)
        default: throw .notJson
        }
    }

    private mutating func hex4() throws(JSONFault) -> UInt32 {
        var cp: UInt32 = 0
        for _ in 0..<4 {
            guard let c = peek else { throw .notJson }
            let d: UInt8
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): d = c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): d = c - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): d = c - UInt8(ascii: "A") + 10
            default: throw .notJson
            }
            cp = cp << 4 | UInt32(d)
            i += 1
        }
        return cp
    }

    /// One UTF-8 sequence of more than one byte, held to the forms the engine's scanner takes:
    /// no overlong form, no encoded surrogate, nothing past U+10FFFF.
    private mutating func utf8(into out: inout [UInt8]) throws(JSONFault) {
        let lead = b[i]
        let count: Int
        var second: ClosedRange<UInt8> = 0x80...0xbf
        switch lead {
        case 0xc2...0xdf: count = 2
        case 0xe0:
            count = 3
            second = 0xa0...0xbf
        case 0xe1...0xec, 0xee...0xef: count = 3
        case 0xed:
            count = 3
            second = 0x80...0x9f
        case 0xf0:
            count = 4
            second = 0x90...0xbf
        case 0xf1...0xf3: count = 4
        case 0xf4:
            count = 4
            second = 0x80...0x8f
        default: throw .notJson
        }
        guard b.count - i >= count, second.contains(b[i + 1]) else { throw .notJson }
        for k in 2..<count where !(0x80...0xbf).contains(b[i + k]) { throw .notJson }
        out += b[i..<i + count]
        i += count
    }

    private mutating func number() throws(JSONFault) -> [UInt8] {
        let start = i
        func isDigit(_ c: UInt8?) -> Bool { c.map { (0x30...0x39).contains($0) } ?? false }
        if peek == UInt8(ascii: "-") { i += 1 }
        if peek == UInt8(ascii: "0") {
            i += 1
        } else if isDigit(peek) {
            while isDigit(peek) { i += 1 }
        } else {
            throw .notJson
        }
        if peek == UInt8(ascii: ".") {
            i += 1
            guard isDigit(peek) else { throw .notJson }
            while isDigit(peek) { i += 1 }
        }
        if peek == UInt8(ascii: "e") || peek == UInt8(ascii: "E") {
            i += 1
            if peek == UInt8(ascii: "+") || peek == UInt8(ascii: "-") { i += 1 }
            guard isDigit(peek) else { throw .notJson }
            while isDigit(peek) { i += 1 }
        }
        return Array(b[start..<i])
    }
}

/// A key as a diagnostic names it, as the engine's `keyText` writes it: its first 32 bytes,
/// each byte that is not printable ASCII, or that a path uses (`.`, `[`, `]`, `\`), written
/// `\xNN`, and an empty key written `""`. No key is left out of a path, and no key reads as two
/// parts of it.
func keyText(_ key: [UInt8]) -> [UInt8] {
    if key.isEmpty { return Array("\"\"".utf8) }
    var out: [UInt8] = []
    for c in key.prefix(32) {
        let plain = c >= 0x21 && c <= 0x7e && !Array(".[]\\".utf8).contains(c)
        out += plain ? [c] : Array(String(format: "\\x%02x", c).utf8)
    }
    return out
}

/// Reads the parts of a manifest out of its JSON tree as the engine's `Reader` does, check for
/// check and in its order, and keeps the path of the part it reads, such as `rules[3].when.`,
/// for a refusal to name.
struct ManifestReader {
    /// The bytes of the engine's `Diagnostic`, to which a path is cut.
    static let diagnosticBytes = 96

    private var path = ""

    private func fail(_ reason: ExtensionManifestError.Reason, _ suffix: String = "") -> ExtensionManifestError {
        var at = Array((path + suffix).utf8.prefix(Self.diagnosticBytes))
        // A path that ends at an object, such as `presets.`, is named without its dot.
        if at.last == UInt8(ascii: ".") { at.removeLast() }
        return ExtensionManifestError(reason, at: String(decoding: at, as: UTF8.self))
    }

    private func object(_ v: ManifestJSON, _ at: String) throws(ExtensionManifestError) -> [ManifestJSONMember] {
        guard case .object(let members) = v else { throw fail(.wrongType, at) }
        return members
    }

    private func array(_ v: ManifestJSON, max: Int, _ at: String) throws(ExtensionManifestError) -> [ManifestJSON] {
        guard case .array(let items) = v else { throw fail(.wrongType, at) }
        guard items.count <= max else { throw fail(.tooMany, at) }
        return items
    }

    private func string(_ v: ManifestJSON, _ at: String) throws(ExtensionManifestError) -> [UInt8] {
        guard case .string(let s) = v else { throw fail(.wrongType, at) }
        return s
    }

    private func get(_ o: [ManifestJSONMember], _ key: String) -> ManifestJSON? {
        let k = Array(key.utf8)
        return o.first { $0.key == k }?.value
    }

    private func need(_ o: [ManifestJSONMember], _ key: String) throws(ExtensionManifestError) -> ManifestJSON {
        guard let v = get(o, key) else { throw fail(.missingField, key) }
        return v
    }

    /// Refuses a key of `o` that is not in `keys`.
    private func only(_ o: [ManifestJSONMember], _ keys: [String]) throws(ExtensionManifestError) {
        let known = keys.map { Array($0.utf8) }
        for m in o where !known.contains(m.key) {
            throw fail(.unknownField, String(decoding: keyText(m.key), as: UTF8.self))
        }
    }

    private func ident(_ v: ManifestJSON, _ at: String) throws(ExtensionManifestError) -> String {
        let s = try string(v, at)
        guard ExtensionManifest.validId(s) else { throw fail(.badId, at) }
        return text(s)
    }

    private func text(_ v: ManifestJSON, max: Int, _ at: String) throws(ExtensionManifestError) -> String {
        let s = try string(v, at)
        guard ExtensionManifest.validText(s, max: max) else { throw fail(.badText, at) }
        return text(s)
    }

    /// A string the parser read: UTF-8 it checked, so decoded as it is.
    private func text(_ s: [UInt8]) -> String { String(decoding: s, as: UTF8.self) }

    /// Item `i` of the list `at` as a string.
    private func itemString(_ v: ManifestJSON, _ at: String, _ i: Int) throws(ExtensionManifestError) -> [UInt8] {
        try string(v, "\(at)[\(i)]")
    }

    mutating func manifest(_ root: ManifestJSON, digest: String) throws(ExtensionManifestError) -> ExtensionManifest {
        let top = try object(root, "")
        try only(top, ["v", "kind", "id", "name", "about", "presets", "rules", "decoders", "panels", "tools"])
        guard case .number(let v) = try need(top, "v"), v == Array("1".utf8) else { throw fail(.badVersion, "v") }
        guard try string(try need(top, "kind"), "kind") == Array("declarative".utf8) else {
            throw fail(.unsupportedKind, "kind")
        }
        let id = try ident(try need(top, "id"), "id")
        let name = try text(try need(top, "name"), max: ExtensionManifest.Limits.nameBytes, "name")
        var about: String?
        if let x = get(top, "about") { about = try text(x, max: ExtensionManifest.Limits.aboutBytes, "about") }

        var hosts: [[UInt8]] = []
        var read: [[UInt8]] = []
        var secrets: [ExtensionManifest.SecretTemplate] = []
        if let p = get(top, "presets") {
            let presets = try object(p, "presets")
            let saved = path
            path += "presets."
            try only(presets, ["hosts", "read", "secrets"])
            hosts = try hostList(get(presets, "hosts"), max: ExtensionManifest.Limits.hosts, "hosts", allowed: nil)
            read = try hostList(get(presets, "read"), max: ExtensionManifest.Limits.hosts, "read", allowed: hosts)
            secrets = try secretList(get(presets, "secrets"), allowed: hosts)
            path = saved
        }
        let rules = try ruleList(get(top, "rules"), allowed: hosts)
        let decoders = try fileList(get(top, "decoders"), max: ExtensionManifest.Limits.decoders, ext: ".rvn", "decoders")
        let panels = try panelList(get(top, "panels"))
        if let t = get(top, "tools") {
            for (i, tool) in try array(t, max: ExtensionManifest.Limits.decoders, "tools").enumerated() {
                _ = try itemString(tool, "tools", i)
                throw fail(.unknownTool, "tools[\(i)]")
            }
        }
        return ExtensionManifest(
            v: 1, kind: "declarative", id: id, name: name, about: about,
            presets: .init(hosts: hosts.map(text), read: read.map(text), secrets: secrets), rules: rules,
            decoders: decoders, panels: panels, tools: [], digest: digest)
    }

    /// A list of hosts, each one in `allowed` when that is given.
    private func hostList(_ v: ManifestJSON?, max: Int, _ at: String, allowed: [[UInt8]]?) throws(ExtensionManifestError)
        -> [[UInt8]]
    {
        guard let v else { return [] }
        var out: [[UInt8]] = []
        for (i, item) in try array(v, max: max, at).enumerated() {
            let h = try itemString(item, at, i)
            guard ExtensionManifest.validHost(h) else { throw fail(.badHost, "\(at)[\(i)]") }
            guard !out.contains(h) else { throw fail(.duplicateEntry, "\(at)[\(i)]") }
            if let allowed, !allowed.contains(h) { throw fail(.hostNotListed, "\(at)[\(i)]") }
            out.append(h)
        }
        return out
    }

    private mutating func secretList(_ v: ManifestJSON?, allowed: [[UInt8]]) throws(ExtensionManifestError)
        -> [ExtensionManifest.SecretTemplate]
    {
        guard let v else { return [] }
        var out: [ExtensionManifest.SecretTemplate] = []
        for (i, item) in try array(v, max: ExtensionManifest.Limits.secrets, "secrets").enumerated() {
            let saved = path
            path += "secrets[\(i)]."
            let s = try object(item, "")
            try only(s, ["template", "env_var", "hosts", "places", "known_prefix"])
            let template = try ident(try need(s, "template"), "template")
            guard !out.contains(where: { $0.template == template }) else { throw fail(.duplicateEntry, "template") }
            let envVar = try string(try need(s, "env_var"), "env_var")
            guard ExtensionPresetCatalog.validSecretEnvVar(text(envVar)) else { throw fail(.badEnvVar, "env_var") }
            let hosts = try hostList(try need(s, "hosts"), max: ExtensionManifest.Limits.secretHosts, "hosts", allowed: allowed)
            guard !hosts.isEmpty else { throw fail(.missingField, "hosts") }
            let placeItems = try array(try need(s, "places"), max: ExtensionManifest.Limits.places, "places")
            guard !placeItems.isEmpty else { throw fail(.missingField, "places") }
            var places: [String] = []
            for (j, p) in placeItems.enumerated() {
                let place = text(try itemString(p, "places", j))
                guard ExtensionManifest.validPlace(place) else { throw fail(.badPlace, "places[\(j)]") }
                guard !places.contains(where: { ExtensionManifest.samePlace($0, place) }) else {
                    throw fail(.duplicateEntry, "places[\(j)]")
                }
                places.append(place)
            }
            var prefix: String?
            if let p = get(s, "known_prefix") {
                let given = try string(p, "known_prefix")
                guard ExtensionManifest.validPrefix(given) else { throw fail(.badPrefix, "known_prefix") }
                prefix = text(given)
            }
            out.append(
                .init(template: template, envVar: text(envVar), hosts: hosts.map(text), places: places, knownPrefix: prefix))
            path = saved
        }
        return out
    }

    /// The rules, each on a host the manifest allows.
    private mutating func ruleList(_ v: ManifestJSON?, allowed: [[UInt8]]) throws(ExtensionManifestError)
        -> [ExtensionManifest.Rule]
    {
        guard let v else { return [] }
        var out: [ExtensionManifest.Rule] = []
        for (i, item) in try array(v, max: ExtensionManifest.Limits.rules, "rules").enumerated() {
            let saved = path
            path += "rules[\(i)]."
            let r = try object(item, "")
            try only(r, ["id", "when", "action", "ask"])
            let id = try ident(try need(r, "id"), "id")
            guard !out.contains(where: { $0.id == id }) else { throw fail(.duplicateEntry, "id") }
            let actionText = try string(try need(r, "action"), "action")
            guard let action = ExtensionManifest.Action.allCases.first(where: { Array($0.rawValue.utf8) == actionText }) else {
                throw fail(.badAction, "action")
            }
            var ask: String?
            if let x = get(r, "ask") { ask = try text(x, max: ExtensionManifest.Limits.askBytes, "ask") }
            guard (action == .hold) == (ask != nil) else { throw fail(.badAsk, "ask") }
            let when = try object(try need(r, "when"), "when")
            path += "when."
            try only(when, ["host", "fact", "kind"])
            let host = try string(try need(when, "host"), "host")
            guard ExtensionManifest.validHost(host) else { throw fail(.badHost, "host") }
            guard allowed.contains(host) else { throw fail(.hostNotListed, "host") }
            let fact = try string(try need(when, "fact"), "fact")
            guard ExtensionManifest.validFact(fact) else { throw fail(.badRule, "fact") }
            var kind: ExtensionManifest.Rule.When.Kind?
            if let k = get(when, "kind") {
                let members = try object(k, "kind")
                guard members.count == 1 else { throw fail(.badRule, "kind") }
                path += "kind."
                try only(members, ["versioned_prefix", "equals"])
                let key = text(members[0].key)
                guard case .string(let value) = members[0].value else { throw fail(.wrongType, key) }
                guard ExtensionManifest.validMatch(value) else { throw fail(.badRule, key) }
                kind = key == "equals" ? .init(versionedPrefix: nil, equals: text(value)) : .init(versionedPrefix: text(value), equals: nil)
            }
            out.append(
                .init(id: id, when: .init(host: text(host), fact: text(fact), kind: kind), action: action, ask: ask))
            path = saved
        }
        return out
    }

    private func fileList(_ v: ManifestJSON?, max: Int, ext: String, _ at: String) throws(ExtensionManifestError) -> [String] {
        guard let v else { return [] }
        var out: [[UInt8]] = []
        for (i, item) in try array(v, max: max, at).enumerated() {
            let f = try itemString(item, at, i)
            guard ExtensionManifest.validFile(f, ext: ext) else { throw fail(.badPath, "\(at)[\(i)]") }
            guard !out.contains(f) else { throw fail(.duplicateEntry, "\(at)[\(i)]") }
            out.append(f)
        }
        return out.map(text)
    }

    private mutating func panelList(_ v: ManifestJSON?) throws(ExtensionManifestError) -> [ExtensionManifest.Panel] {
        guard let v else { return [] }
        var out: [ExtensionManifest.Panel] = []
        for (i, item) in try array(v, max: ExtensionManifest.Limits.panels, "panels").enumerated() {
            let saved = path
            path += "panels[\(i)]"
            let panel: ExtensionManifest.Panel
            switch item {
            case .string(let f):
                guard ExtensionManifest.validFile(f, ext: ".json") else { throw fail(.badPath) }
                panel = .file(text(f))
            case .object(let p):
                let mark = path
                path += "."
                let id = try ident(try need(p, "id"), "id")
                let title = try text(try need(p, "title"), max: ExtensionManifest.Limits.nameBytes, "title")
                path = mark
                guard Self.within(item, depth: ExtensionManifest.Limits.panelDepth) else { throw fail(.tooMany) }
                panel = .spec(id: id, title: title)
            default:
                throw fail(.badPanel)
            }
            guard !out.contains(where: { $0.name == panel.name }) else { throw fail(.duplicateEntry) }
            out.append(panel)
            path = saved
        }
        return out
    }

    /// Whether `v` nests objects and arrays no deeper than `depth`, itself counted (the
    /// engine's `withinDepth`).
    static func within(_ v: ManifestJSON, depth: Int) -> Bool {
        if depth == 0 { return false }
        switch v {
        case .object(let members): return members.allSatisfy { within($0.value, depth: depth - 1) }
        case .array(let items): return items.allSatisfy { within($0, depth: depth - 1) }
        case .string, .number, .bool, .null: return true
        }
    }
}
