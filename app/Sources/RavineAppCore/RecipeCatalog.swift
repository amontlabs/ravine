import Foundation

// What the app shows of the recipes Ravine keeps (`made-from-a-recipe`, `recipe-stored-by-ravine`):
// each one registered under `{data}/recipes/definitions/<name>/`, as its two files say it.
// `lock.json` (lock_version 2), which `ravine` writes as JSON, gives the system, nixpkgs commit(s)
// and locked packages; `recipe.toml` gives the hosts the recipe allows and the secrets it needs
// (`recipe-names-its-needs`). Reading them changes nothing, and decides nothing: whether a computer
// can be made from a recipe is the preflight `ravine` runs when it is asked to make one.

/// What a new computer starts from.
public enum ComputerSource: Hashable, Sendable {
    /// The base system and nothing added (`blank-computer`).
    case blank
    /// A registered recipe, by its name.
    case recipe(String)

    /// What the dialog calls a computer no recipe set up.
    public static let blankTitle = "Blank Ubuntu"

    public var recipeName: String? {
        switch self {
        case .blank: nil
        case .recipe(let name): name
        }
    }
}

/// A package a recipe adds, with the exact version its lock pins.
public struct RecipeItem: Equatable, Sendable {
    public let name: String
    public let version: String
    public let origin: String
    public let isUnfree: Bool

    public init(name: String, version: String, origin: String = "nixpkgs", isUnfree: Bool = false) {
        self.name = name
        self.version = version
        self.origin = origin
        self.isUnfree = isUnfree
    }
}

/// One line of what the dialog shows of a recipe before a computer is made from it.
public struct RecipeSummaryRow: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case system, packages, hosts, secrets
    }

    public let kind: Kind
    public let title: String
    public let values: [String]

    public var id: Kind { kind }

    /// The values on one line; what the recipe leaves out is said, never left blank.
    public var text: String {
        values.isEmpty ? "None" : values.joined(separator: ", ")
    }
}

/// A recipe registered with Ravine.
public struct RecipeEntry: Equatable, Sendable, Identifiable {
    public let name: String
    public let system: String
    public let packages: [RecipeItem]
    /// The hosts a computer made from it may reach.
    public let allowedHosts: [String]
    /// The secrets it needs: named here, attached by the person.
    public let requiredSecrets: [String]
    /// What names the disk built from it, with the Nix and primary nixpkgs commit its lock pins.
    public let contentHash: String
    public let nixVersion: String
    public let nixpkgsRev: String

    public var id: String { name }

    /// What the dialog shows of it, in this order.
    public var summary: [RecipeSummaryRow] {
        [
            RecipeSummaryRow(kind: .system, title: "System", values: [system]),
            RecipeSummaryRow(kind: .packages, title: "Packages", values: packages.map { "\($0.name) \($0.version)" }),
            RecipeSummaryRow(kind: .hosts, title: "Allowed hosts", values: allowedHosts),
            RecipeSummaryRow(kind: .secrets, title: "Secrets needed", values: requiredSecrets),
        ]
    }
}

/// The recipes of one data directory.
public struct RecipeCatalog: Sendable {
    public let dataDirectory: String

    public init(dataDirectory: String) {
        self.dataDirectory = dataDirectory
    }

    static let recipeFile = "recipe.toml"
    static let lockFile = "lock.json"
    /// The form of `lock.json` this Ravine reads.
    static let lockVersion = 2
    /// The largest of either file read: a recipe is at most 64 KiB, and its lock a little more.
    static let fileMax = 512 * 1024

    var definitionsDirectory: String {
        (dataDirectory as NSString).appendingPathComponent("recipes/definitions")
    }

    /// The recipes registered, by name. A folder that is no recipe's (one `ravine` is still
    /// writing, or one whose two files do not read) is left out: `ravine recipe list` says what
    /// is wrong with it.
    public func recipes() -> [RecipeEntry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: definitionsDirectory)) ?? []
        return names.filter(Self.validName).sorted().compactMap(entry(named:))
    }

    /// The names of the recipes an earlier Ravine registered, whose lock this one does not read
    /// (`olderForm` in `engine/src/recipes/nix.zig`): no computer is made from one until it is registered again.
    public func recipesOfEarlierRavine() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: definitionsDirectory)) ?? []
        return names.filter(Self.validName).sorted().filter { name in
            let folder = (definitionsDirectory as NSString).appendingPathComponent(name)
            guard let lock = Self.read((folder as NSString).appendingPathComponent(Self.lockFile)),
                  let form = try? JSONDecoder().decode(LockForm.self, from: lock)
            else { return false }
            return form.lock_version >= 1 && form.lock_version < Self.lockVersion
        }
    }

    /// The recipe registered under `name`, or nil when there is none that reads.
    public func entry(named name: String) -> RecipeEntry? {
        guard Self.validName(name) else { return nil }
        let folder = (definitionsDirectory as NSString).appendingPathComponent(name)
        guard let lock = Self.read((folder as NSString).appendingPathComponent(Self.lockFile)),
              let recipe = Self.read((folder as NSString).appendingPathComponent(Self.recipeFile)),
              let text = String(data: recipe, encoding: .utf8)
        else { return nil }
        return Self.entry(name: name, recipe: text, lock: lock)
    }

    /// A name a recipe is registered under: 1 to 63 lower-case letters, digits and `-`, not
    /// starting with `-`. The folders `ravine` writes on the way have none.
    public static func validName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, bytes.count <= 63, bytes[0] != UInt8(ascii: "-") else { return false }
        return bytes.allSatisfy { b in
            (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z")) || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || b == UInt8(ascii: "-")
        }
    }

    private static func read(_ path: String) -> Data? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= fileMax
        else { return nil }
        return FileManager.default.contents(atPath: path)
    }

    /// What a `lock.json` of any form says first.
    private struct LockForm: Decodable {
        let lock_version: Int
    }

    /// What v2 `lock.json` holds that the dialog shows.
    private struct Lock: Decodable {
        struct Commit: Decodable {
            let id: String
            let branch: String
            let rev: String
            let nar_hash: String
        }

        struct Item: Decodable {
            let name: String
            let origin: String
            let asks: String
            let version: String
            let licence: String?
        }

        let lock_version: Int
        let system: String
        let nix_version: String
        let nixpkgs: [Commit]
        let packages: [Item]
        let content_hash: String
    }

    /// The entry the two files give, or nil when either does not read or is not lock_version 2.
    static func entry(name: String, recipe: String, lock: Data) -> RecipeEntry? {
        guard let held = try? JSONDecoder().decode(Lock.self, from: lock),
              held.lock_version == lockVersion,
              let primary = held.nixpkgs.first,
              let hosts = RecipeText.strings(in: recipe, section: "rules", key: "allow"),
              let secrets = RecipeText.strings(in: recipe, section: "secrets", key: "require")
        else { return nil }
        return RecipeEntry(
            name: name, system: held.system,
            packages: held.packages.map {
                RecipeItem(name: $0.name, version: $0.version, origin: $0.origin, isUnfree: $0.licence == "unfree")
            },
            allowedHosts: hosts, requiredSecrets: secrets,
            contentHash: held.content_hash, nixVersion: held.nix_version, nixpkgsRev: primary.rev)
    }
}

/// The two lists of a recipe's text the lock does not hold. A recipe is written in a small part
/// of TOML (`recipe-format`): comments, sections, and a list of strings in `"` or `'` with no
/// escapes, on one line or several. This reads those lists and nothing else of the text.
enum RecipeText {
    /// The strings of the list `key` of `[section]`: empty when the recipe has no such list, nil
    /// when what follows the key is no list of strings.
    static func strings(in text: String, section: String, key: String) -> [String]? {
        var current = ""
        var collecting: String?
        // By scalar, as `ravine` reads it by byte: a CRLF is one `Character`, and so is a `#` with a mark on it.
        for raw in text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = uncommented(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if var held = collecting {
                held += " " + line
                if closes(held) { return parseList(held) }
                collecting = held
                continue
            }
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                guard line.hasSuffix("]") else { return nil }
                current = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                continue
            }
            guard current == section, let equals = line.firstIndex(of: "=") else { continue }
            // A key is written bare or between quotes.
            let name = line[..<equals].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard name == key else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if closes(value) { return parseList(value) }
            guard value.hasPrefix("[") else { return nil }
            collecting = value
        }
        // A list that never closes is no list.
        return collecting == nil ? [] : nil
    }

    /// `line` without its comment: a `#` outside a string starts one.
    private static func uncommented(_ line: Substring.UnicodeScalarView) -> String {
        var quote: Unicode.Scalar?
        var out = String.UnicodeScalarView()
        for ch in line {
            if let open = quote {
                if ch == open { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "#" {
                break
            }
            out.append(ch)
        }
        return String(out)
    }

    /// Whether `value` holds a `]` outside a string: the list ends there.
    private static func closes(_ value: String) -> Bool {
        var quote: Character?
        for ch in value {
            if let open = quote {
                if ch == open { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "]" {
                return true
            }
        }
        return false
    }

    /// The strings of `[ "a", 'b' ]`, or nil when it is anything else.
    private static func parseList(_ value: String) -> [String]? {
        var rest = Substring(value.trimmingCharacters(in: .whitespaces))
        guard rest.hasPrefix("["), rest.hasSuffix("]") else { return nil }
        rest = rest.dropFirst().dropLast()
        var out: [String] = []
        var expectsValue = true
        while true {
            rest = rest.drop { $0 == " " || $0 == "\t" }
            guard let first = rest.first else { return out }
            if first == "," {
                // A comma follows a value; one after the last is TOML's own.
                guard !expectsValue else { return nil }
                expectsValue = true
                rest = rest.dropFirst()
                continue
            }
            guard expectsValue, first == "\"" || first == "'" else { return nil }
            let body = rest.dropFirst()
            guard let end = body.firstIndex(of: first) else { return nil }
            out.append(String(body[..<end]))
            rest = body[body.index(after: end)...]
            expectsValue = false
        }
    }
}
