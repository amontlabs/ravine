import Foundation

// The extensions the engine holds and the panels they show, as `ravine_extensions_list`,
// `ravine_extensions_inspect`, `ravine_extensions_import`, `ravine_panels_list` and
// `ravine_panels_show` hand them out. Lists, inspections and panels are JSON text the engine writes
// in a form of its own, with no `"v"` (`engine/src/loop/server.zig`,
// `engine/src/loop/panels_read.zig`, `engine/src/panels/eval.zig`); an import's answer is the
// protocol's own form, `{"v":10,"id":...,"digest":...}`.

// ---------------------------------------------------------------------------------------------
// Extensions
// ---------------------------------------------------------------------------------------------

/// Where an extension the engine lists comes from. `missing`: computers still have rows of it,
/// and its manifest left the engine's store.
public enum ExtensionOrigin: String, Codable, Sendable, CaseIterable {
    case shipped
    case imported
    case missing
}

/// Every extension the engine holds, and whether its store of imported extensions was read.
public struct ExtensionList: Hashable, Sendable, Decodable {
    public let store: ExtensionStore
    public let extensions: [ExtensionSummary]
}

/// The engine's store of imported extensions: whether it was read, and why not when it was not.
public struct ExtensionStore: Hashable, Sendable, Decodable {
    public let loaded: Bool
    public let refused: String?
}

/// One extension of the list: what its manifest brings and the computers it is installed on.
/// An extension whose manifest is `missing` has only its id and its installations.
public struct ExtensionSummary: Hashable, Sendable, Decodable {
    public let id: String
    public let origin: ExtensionOrigin
    public let name: String?
    public let about: String?
    /// The SHA-256 of its manifest, 64 hex digits.
    public let digest: String?
    public let grants: ExtensionGrants?
    public let installations: [ExtensionInstallation]

    private enum Keys: String, CodingKey { case id, origin, name, about, digest, grants, installations }

    /// Refuses a held extension, shipped or imported, without the name, digest and grants its
    /// manifest gives: the engine writes them for every extension it holds.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        origin = try c.decode(ExtensionOrigin.self, forKey: .origin)
        installations = try c.decode([ExtensionInstallation].self, forKey: .installations)
        switch origin {
        case .missing:
            name = nil
            about = nil
            digest = nil
            grants = nil
        case .shipped, .imported:
            name = try c.decode(String.self, forKey: .name)
            about = try c.decodeIfPresent(String.self, forKey: .about)
            digest = try c.decode(String.self, forKey: .digest)
            grants = try c.decode(ExtensionGrants.self, forKey: .grants)
        }
    }
}

/// An extension on one computer: the digest of the manifest whose grants were confirmed there,
/// and whether its rules are on the computer now.
public struct ExtensionInstallation: Hashable, Sendable, Decodable {
    public let computer: UInt64
    public let digest: String
    public let enabled: Bool
}

/// What installing an extension would grant, from its manifest alone (`rule-set-shows-grants`).
public struct ExtensionGrants: Hashable, Sendable, Decodable {
    public let id: String
    public let name: String
    public let digest: String
    /// Always `declarative`: an extension of data only.
    public let kind: String
    /// Always false: a data-only extension makes no computer.
    public let needsComputer: Bool
    public let hostsToAllow: [String]
    public let hostsToRead: [String]
    public let secretTemplates: [ExtensionSecretTemplate]
    public let rules: ExtensionRuleGrants
    public let decoders: [String]
    /// The names of its panels in its manifest.
    public let panels: [String]
    /// Always empty: a data-only extension runs no program.
    public let tools: [String]
    /// The ports of your Mac its presets name. Enabling it never grants one: the grant is a step
    /// of its own that you confirm (`host-service-channel`). Absent for an extension of none.
    public let services: [ExtensionServicePreset]?

    /// The services its presets name, none when it names none.
    public var servicePresets: [ExtensionServicePreset] { services ?? [] }
}

/// A port of your Mac an extension's preset names: `{"id":"ollama","name":"Ollama","port":11434}`.
public struct ExtensionServicePreset: Hashable, Sendable, Decodable {
    public let id: String
    public let name: String
    public let port: UInt16

    public init(id: String, name: String, port: UInt16) {
        self.id = id
        self.name = name
        self.port = port
    }
}

/// A secret template: what the Add Secret form is filled with. It holds no value.
public struct ExtensionSecretTemplate: Hashable, Sendable, Decodable {
    public let template: String
    public let envVar: String
    public let hosts: [String]
    /// Where in a request the secret goes, as the boundary writes it (`header:x-api-key`).
    public let places: [String]
    /// The text every value of the secret begins with; empty when none is known.
    public let knownPrefix: String
}

/// The rules an extension brings: how many of each action, and each rule.
public struct ExtensionRuleGrants: Hashable, Sendable, Decodable {
    public let allow: Int
    public let hold: Int
    public let deny: Int
    public let list: [ExtensionRuleGrant]
}

/// A rule as an extension's manifest writes it: on a fact of a model call to its host, here
/// always `tool_declared`, and the tools of that call it matches.
public struct ExtensionRuleGrant: Hashable, Sendable, Decodable {
    public let id: String
    public let action: RuleAction
    /// The host it names; empty for a rule of a service.
    public let host: String
    public let fact: String
    /// `any`, `equals` or `versionedPrefix`: a manifest's rule never matches no tool.
    public let match: ToolMatch
    /// The question a hold asks; only a hold has one.
    public let ask: String?
    /// The port of your Mac a rule of a service names; 0 for a rule on the network.
    public let service: UInt16
    public let method: String
    public let path: String
    public let field: FieldMatch?

    private enum Keys: String, CodingKey {
        case id, action, host, fact, versionedPrefix, equals, ask, service, method, path, field
    }

    /// The engine names the kind under `versioned_prefix` or `equals`, and neither for `any`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        action = try c.decode(RuleAction.self, forKey: .action)
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        fact = try c.decodeIfPresent(String.self, forKey: .fact) ?? ""
        ask = try c.decodeIfPresent(String.self, forKey: .ask)
        service = try c.decodeIfPresent(UInt16.self, forKey: .service) ?? 0
        method = try c.decodeIfPresent(String.self, forKey: .method) ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        field = try c.decodeIfPresent(FieldMatch.self, forKey: .field)
        let prefix = try c.decodeIfPresent(String.self, forKey: .versionedPrefix)
        let equals = try c.decodeIfPresent(String.self, forKey: .equals)
        switch (prefix, equals) {
        case (nil, nil): match = .any
        case (let p?, nil): match = .versionedPrefix(p)
        case (nil, let e?): match = .equals(e)
        case (.some, .some):
            throw DecodingError.dataCorruptedError(forKey: .equals, in: c, debugDescription: "two tool matches")
        }
    }
}

/// An extension as `ravine_extensions_inspect` shows it: its manifest as the engine read it, its
/// grants as JSON and as the lines a person reads, its digest, the files it is made of, and, when
/// a computer was named, what installing or enabling it there would change.
public struct ExtensionInspect: Hashable, Sendable {
    public let id: String
    public let origin: ExtensionOrigin
    /// The SHA-256 of its manifest, 64 hex digits: what installing or enabling it confirms.
    public let digest: String
    /// The manifest as the engine read it, with its own keys.
    public let manifest: JSONValue
    public let grants: ExtensionGrants
    /// The grants, one per line, exactly as the `ravine` command prints them.
    public let grantsText: String
    /// Its manifest first, then the files beside it that it names, as Ravine ships them.
    public let files: [ExtensionFile]
    public let plan: ExtensionPlan?

    /// Everything but the manifest, read with this build's names for the engine's snake_case keys.
    private struct Rest: Decodable {
        let id: String
        let origin: ExtensionOrigin
        let digest: String
        let grants: ExtensionGrants
        let grantsText: String
        let files: [ExtensionFile]
        let plan: ExtensionPlan?
    }

    /// The manifest, read with its keys as written.
    private struct Manifest: Decodable {
        let manifest: JSONValue
    }

    /// Reads the engine's answer in two passes: a key strategy renames the keys of every object it
    /// reads, a manifest's own among them, so the manifest is read apart with none.
    package static func decode(_ data: Data) throws(RavineError) -> ExtensionInspect {
        let rest = try RavineJSON.decodeText(Rest.self, from: data)
        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: data)
        } catch {
            throw .decodingFailed("ExtensionInspect: \(RavineJSON.describe(error))")
        }
        guard case .object = manifest.manifest else { throw .decodingFailed("ExtensionInspect: manifest is not an object") }
        return ExtensionInspect(
            id: rest.id, origin: rest.origin, digest: rest.digest, manifest: manifest.manifest, grants: rest.grants,
            grantsText: rest.grantsText, files: rest.files, plan: rest.plan)
    }
}

/// A file an extension is made of: its name and its text.
public struct ExtensionFile: Hashable, Sendable, Decodable {
    public let name: String
    public let text: String
}

/// What installing or enabling an extension on a computer would change there: everything its
/// manifest brings that the computer lacks.
public struct ExtensionPlan: Hashable, Sendable, Decodable {
    public let computer: UInt64
    /// Whether it is installed on the computer now, and whether enabled there.
    public let installed: Bool
    public let enabled: Bool
    public let hostsToAllow: [String]
    public let hostsToRead: [String]
    /// The ports of your Mac it asks to reach: shown, never granted by enabling it.
    public let servicesToReach: [ExtensionServicePreset]
    public let rulesToAdd: [PlannedRule]
    /// Rules of the computer whose ids the extension's rules take, with what each does now.
    public let rulesReplaced: [ReplacedRule]

    private enum Keys: String, CodingKey {
        case computer, installed, enabled, hostsToAllow, hostsToRead, servicesToReach, rulesToAdd, rulesReplaced
    }

    /// A plan from an engine that sends no `services_to_reach` asks for none.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        computer = try c.decode(UInt64.self, forKey: .computer)
        installed = try c.decode(Bool.self, forKey: .installed)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        hostsToAllow = try c.decode([String].self, forKey: .hostsToAllow)
        hostsToRead = try c.decode([String].self, forKey: .hostsToRead)
        servicesToReach = try c.decodeIfPresent([ExtensionServicePreset].self, forKey: .servicesToReach) ?? []
        rulesToAdd = try c.decode([PlannedRule].self, forKey: .rulesToAdd)
        rulesReplaced = try c.decode([ReplacedRule].self, forKey: .rulesReplaced)
    }

    public struct PlannedRule: Hashable, Sendable, Decodable {
        public let id: String
        public let action: RuleAction
        /// The host it names; empty for a rule of a service.
        public let host: String
        /// The port of your Mac a rule of a service names; 0 for a rule on the network.
        public let service: UInt16

        private enum Keys: String, CodingKey { case id, action, host, service }

        public init(id: String, action: RuleAction, host: String, service: UInt16 = 0) {
            self.id = id
            self.action = action
            self.host = host
            self.service = service
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            id = try c.decode(String.self, forKey: .id)
            action = try c.decode(RuleAction.self, forKey: .action)
            host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
            service = try c.decodeIfPresent(UInt16.self, forKey: .service) ?? 0
        }
    }

    public struct ReplacedRule: Hashable, Sendable, Decodable {
        public let id: String
        public let action: RuleAction
    }
}

/// What an import of a manifest came to. A refusal the engine names why and where is an answer,
/// not a failure: a manifest refused, an extension already imported or shipped with Ravine, a
/// store full or not written.
public enum ExtensionImportResult: Hashable, Sendable {
    /// Kept, and installed nowhere yet: its id, and the digest of its manifest, 64 hex digits.
    case imported(id: String, digest: String)
    case refused(ExtensionImportRefusal)
}

/// An import refused: `code` names why; `reason` is the engine's word for what was wrong with the
/// manifest (`badHost`), and `field` the path to it (`presets.hosts[1]`), empty for the manifest
/// as a whole. `about` names the file and the line and says what is wrong there, in words, when
/// this build knows them.
public struct ExtensionImportRefusal: Hashable, Sendable {
    public let code: RavineErrorCode
    public let reason: String
    public let field: String
    public let about: String?

    public init(code: RavineErrorCode, reason: String, field: String, about: String? = nil) {
        self.code = code
        self.reason = reason
        self.field = field
        self.about = about
    }

    /// The codes whose refusal carries `{"error":"<reason>","field":"<path>"}` as its message.
    static let codes: Set<RavineErrorCode> = [.manifestRefused, .alreadyImported, .shippedWithRavine, .tableFull, .writeFailed]

    private struct Message: Decodable {
        let error: String
        let field: String
    }

    /// The refusal a failed import says, or nil for a failure that is not one.
    package static func of(_ error: RavineError) -> ExtensionImportRefusal? {
        guard case .failed(let code, let message) = error, codes.contains(code),
              let m = try? JSONDecoder().decode(Message.self, from: Data(message.utf8))
        else { return nil }
        return ExtensionImportRefusal(code: code, reason: m.error, field: m.field)
    }
}

/// An import's answer: `{"v":10,"id":...,"digest":...}`.
package struct ExtensionImported: Decodable {
    package let id: String
    package let digest: String
}

// ---------------------------------------------------------------------------------------------
// Panels
// ---------------------------------------------------------------------------------------------

/// The screen a panel is shown on.
public enum PanelWhere: String, Codable, Sendable, CaseIterable {
    case traffic
    case computer
    case overview

    /// Its number in `ravine_client.h` (`RavinePanelWhere`).
    package var rawCode: Int32 {
        switch self {
        case .traffic: 1
        case .computer: 2
        case .overview: 3
        }
    }
}

/// Every panel of every extension the engine holds, or those of one screen.
public struct PanelList: Hashable, Sendable, Decodable {
    public let panels: [PanelListRow]
}

/// One panel of the list. A panel whose spec is refused is named by its name in the manifest,
/// with the title the manifest gives it, if any, no screen, and the rule it breaks in `refused`
/// (`MissingFile` for a file the engine does not hold).
public struct PanelListRow: Hashable, Sendable, Decodable {
    public let `extension`: String
    public let panel: String
    public let title: String?
    public let `where`: PanelWhere?
    public let refused: String?

    private enum Keys: String, CodingKey { case `extension`, panel, title, `where`, refused }

    /// Refuses a row that is both shown and refused, or neither: the engine writes a screen and
    /// a title exactly when the spec is read.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        self.extension = try c.decode(String.self, forKey: .extension)
        panel = try c.decode(String.self, forKey: .panel)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        self.where = try c.decodeIfPresent(PanelWhere.self, forKey: .where)
        refused = try c.decodeIfPresent(String.self, forKey: .refused)
        guard (self.where == nil) == (refused != nil), refused != nil || title != nil else {
            throw DecodingError.dataCorruptedError(forKey: .refused, in: c, debugDescription: "where and refused disagree")
        }
    }
}

/// What a panel's rows are: each model call, joined from its lines, or each line of the record.
public enum PanelRows: String, Codable, Sendable, CaseIterable {
    case calls
    case lines
}

/// What a panel shows of a computer's record, as the engine folded it: the same record gives the
/// same panel. Its values from the record are numbers, strings, booleans or null.
public struct PanelView: Hashable, Sendable, Decodable {
    public let id: String
    public let title: String
    public let `where`: PanelWhere
    public let rows: PanelRows
    /// How many lines of the record were read, how many of them were skipped as unreadable, and
    /// how many rows were counted.
    public let read: UInt64
    public let skipped: UInt64
    public let counted: UInt64
    /// How many calls were split in two because too many were open at once.
    public let callsSplit: UInt64
    public let widgets: [PanelWidget]
}

/// One widget of a panel.
public enum PanelWidget: Hashable, Sendable, Decodable {
    case summary(PanelSummaryWidget)
    case table(PanelTableWidget)
    case list(PanelListWidget)

    /// The widget's id in its spec, if it has one.
    public var id: String? {
        switch self {
        case .summary(let w): w.id
        case .table(let w): w.id
        case .list(let w): w.id
        }
    }

    private enum Keys: String, CodingKey { case kind }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "summary": self = .summary(try PanelSummaryWidget(from: decoder))
        case "table": self = .table(try PanelTableWidget(from: decoder))
        case "list": self = .list(try PanelListWidget(from: decoder))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown widget")
        }
    }
}

/// A row of labelled values.
public struct PanelSummaryWidget: Hashable, Sendable, Decodable {
    public let id: String?
    public let items: [Item]

    public struct Item: Hashable, Sendable, Decodable {
        public let id: String?
        public let label: String
        public let value: JSONValue
        /// For a sum priced from a table: how many rows found no price, and were left out.
        public let unpriced: UInt64?
    }
}

/// A column of a table or a list.
public struct PanelColumn: Hashable, Sendable, Decodable {
    public let id: String?
    public let label: String
}

/// Rows grouped by a value, one row per group, as many as the spec's limit.
public struct PanelTableWidget: Hashable, Sendable, Decodable {
    public let id: String?
    public let columns: [PanelColumn]
    /// Each row a value per column.
    public let rows: [[JSONValue]]
    /// How many groups were found.
    public let groups: UInt64
    /// Whether rows were left out: more groups than the limit shows, or than were kept.
    public let truncated: Bool
}

/// The latest rows, oldest first, as many as the spec's limit.
public struct PanelListWidget: Hashable, Sendable, Decodable {
    public let id: String?
    public let columns: [PanelColumn]
    public let rows: [[JSONValue]]
    /// How many rows were seen, kept or not.
    public let seen: UInt64
    public let truncated: Bool
}
