import Foundation

// The words of the state and the rows a client sees, as `engine/src/protocol/api.zig` names them
// and `engine/src/io/json.zig` writes them: ids as numbers (absent as null), words as their
// snake_case names, texts as strings.

public enum NetworkMode: String, Codable, Sendable, CaseIterable {
    case open
    case limited
    case closed

    /// Its number in `ravine_client.h`.
    package var rawCode: Int32 {
        switch self {
        case .open: 1
        case .limited: 2
        case .closed: 3
        }
    }
}

public enum ComputerState: String, Codable, Sendable, CaseIterable {
    case settingUp = "setting_up"
    case stopped
    case starting
    case running
    case stopping
    case pausing
    case paused
    case resuming
    case dropping
    case restoring
    /// A start or a stop gave up on its deadline: whether the computer runs is not known until a
    /// stop proves it stopped or its helper is seen gone.
    case notObserved = "not_observed"
}

/// Why a computer is paused that nobody asked to pause: the disk of the machine it runs on had no
/// room for what its programs wrote, or failed in another way.
public enum PauseCause: String, Codable, Sendable, CaseIterable {
    case diskFull = "disk_full"
    case diskFailed = "disk_failed"
}

extension ComputerState {
    /// Whether a stop may be asked of a computer in this state: one that runs or is paused, and
    /// one the engine lost sight of, which a stop brings back to a state it knows. Every place
    /// that offers Stop asks this.
    public var canStop: Bool {
        switch self {
        case .running, .paused, .notObserved: true
        case .settingUp, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring: false
        }
    }

    /// Whether a checkpoint may be asked for: of a computer that runs or is paused. The engine takes
    /// none of one it lost sight of. Every place that offers one asks this.
    public var canCheckpoint: Bool { self == .running || self == .paused }

    /// Whether the computer is moving from one state to another. Not observed is not: it stays so
    /// until something is seen, and a stop may be asked of it.
    public var isTransitional: Bool {
        switch self {
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring: true
        case .running, .paused, .stopped, .notObserved: false
        }
    }
}

public enum PortKind: String, Codable, Sendable, CaseIterable {
    case oneshotCallback = "oneshot_callback"
    case forward
    /// The computer's isolated preview proxy: guest port 0, at most one per computer. Its host
    /// port is the loopback port of the proxy the preview browser sends every request through.
    case preview

    package var rawCode: Int32 {
        switch self {
        case .oneshotCallback: 1
        case .forward: 2
        case .preview: 3
        }
    }
}

/// What opened a port: a sign-in link, you, or a pre-grant you made.
public enum PortGrantedBy: String, Codable, Sendable, CaseIterable {
    case link
    case you
    case preGrant = "pre_grant"
}

public enum PortState: String, Codable, Sendable, CaseIterable {
    case opening
    case open
    case closing
}

public enum LinkOutcome: String, Codable, Sendable, CaseIterable {
    case approved
    case denied
    case expired
    /// The run that asked ended first: its computer stopped, was restored, exited or was closed.
    case cancelled
}

public enum OperationKind: String, Codable, Sendable, CaseIterable {
    case setup
    case start
    case stop
    case pause
    case resume
    case drop
    case setMode = "set_mode"
    case allowHost = "allow_host"
    case revokeHost = "revoke_host"
    case readHost = "read_host"
    case unreadHost = "unread_host"
    case attachSecret = "attach_secret"
    case detachSecret = "detach_secret"
    case deleteSecret = "delete_secret"
    case createCheckpoint = "create_checkpoint"
    case restoreCheckpoint = "restore_checkpoint"
    case fork
    case openLink = "open_link"
    case openPort = "open_port"
    case closePort = "close_port"
    case changeRules = "change_rules"
    case answerAsk = "answer_ask"
    case installExtension = "install_extension"
    case disableExtension = "disable_extension"
    case enableExtension = "enable_extension"
    /// A file or a folder of your Mac copied into a computer, asked for or a setup's copy-in.
    case importFiles = "import_files"
    case grantService = "grant_service"
    case revokeService = "revoke_service"
}

/// How an operation ended: `{"kind":"done"}`, or `{"kind":"failed","data":"<code>"}`.
public enum OperationOutcome: Hashable, Sendable, Decodable {
    case done
    case failed(RavineErrorCode)

    private enum Keys: String, CodingKey { case kind, data }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "done":
            self = .done
        case "failed":
            let name = try c.decode(String.self, forKey: .data)
            guard let code = RavineErrorCode(engineName: name), code.isEngineCode else {
                throw DecodingError.dataCorruptedError(forKey: .data, in: c, debugDescription: "unknown failure")
            }
            self = .failed(code)
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown outcome")
        }
    }
}

public struct ComputerRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let name: String
    public let state: ComputerState
    public let networkMode: NetworkMode
    public let lastCheckpoint: UInt64?
    /// The computer this one was forked from and the checkpoint of it the fork was made from;
    /// both nil for a computer set up from nothing. The source may have been dropped since.
    public let parentComputer: UInt64?
    public let parentCheckpoint: UInt64?
    /// The operation that holds this computer, if any.
    public let op: UInt64?
    /// The hosts it may reach in limited mode.
    public let hosts: [String]
    /// The hosts whose encrypted traffic the boundary ends and reads, in every mode. Reading is
    /// apart from allowing: in limited mode a read host is reached only if it is in `hosts` too.
    public let readHosts: [String]
    /// Whether, in limited mode, a request to a host it does not list is held for your answer
    /// rather than refused at once (`limited-ask-unlisted-hosts`).
    public let askUnlisted: Bool
    /// The number of its open ask as it is now: each line raised or changed takes the next, and
    /// an answer is given on the number it was read at.
    public let askRevision: UInt64
    /// The ports of your Mac this computer is granted a channel to, in every network mode
    /// (`host-service-channel`). A grant is here once its helper applied it, and gone from your
    /// revoke on. A fork starts with none.
    public let services: [ServiceGrant]
    /// Why it is paused, when nobody asked for it. Kept while an operation that may leave it paused
    /// holds it, and nil once it runs again or stopped.
    public let pauseCause: PauseCause?
}

/// A channel you granted a computer to `127.0.0.1:port` of your Mac. `name` is the name you gave
/// it, a claim: the port is the fact. `grant` is the grant's id, the number of the policy that
/// made it, so a revoke then a new grant of the same port is a grant of its own.
public struct ServiceGrant: Hashable, Sendable, Decodable {
    public let port: UInt16
    public let name: String
    public let grant: UInt64

    public init(port: UInt16, name: String, grant: UInt64) {
        self.port = port
        self.name = name
        self.grant = grant
    }

    /// Where the service is on your Mac, as the boundary dials it.
    public var address: String { "127.0.0.1:\(port)" }
}

extension ComputerRow {
    private enum Keys: String, CodingKey { case id, name, state, networkMode, lastCheckpoint, op, hosts, readHosts, askUnlisted, askRevision, services, pauseCause }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(UInt64.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(ComputerState.self, forKey: .state)
        networkMode = try c.decode(NetworkMode.self, forKey: .networkMode)
        lastCheckpoint = try c.decodeIfPresent(UInt64.self, forKey: .lastCheckpoint)
        let parent = try ParentFields.decode(decoder)
        parentComputer = parent.computer
        parentCheckpoint = parent.checkpoint
        op = try c.decodeIfPresent(UInt64.self, forKey: .op)
        hosts = try c.decode([String].self, forKey: .hosts)
        readHosts = try c.decode([String].self, forKey: .readHosts)
        askUnlisted = try c.decode(Bool.self, forKey: .askUnlisted)
        askRevision = try c.decode(UInt64.self, forKey: .askRevision)
        services = try c.decode([ServiceGrant].self, forKey: .services)
        pauseCause = try c.decodeIfPresent(PauseCause.self, forKey: .pauseCause)
    }
}

/// Reads `parent_computer` and `parent_checkpoint`. The engine writes both for a fork and neither
/// for a computer set up from nothing (`engine/src/core/invariants.zig`): one without the other
/// is refused, so no computer read names half a parent.
///
/// A decoder whose `userInfo` sets `firstVersionForks` also reads the `computer_added` lines a
/// record kept from protocol v1, which name a fork's checkpoint and leave out `parent_computer`
/// (`engine/src/loop/server.zig`, `originOf`). Only that shape is let through: a parent computer
/// without its checkpoint, or one named as null beside a checkpoint, was never written.
enum ParentFields {
    private enum Keys: String, CodingKey { case parentComputer, parentCheckpoint }

    static let firstVersionForks = CodingUserInfoKey(rawValue: "ravine.parentFields.firstVersionForks")!

    static func decode(_ decoder: any Decoder) throws -> (computer: UInt64?, checkpoint: UInt64?) {
        let c = try decoder.container(keyedBy: Keys.self)
        let computer = try c.decodeIfPresent(UInt64.self, forKey: .parentComputer)
        let checkpoint = try c.decodeIfPresent(UInt64.self, forKey: .parentCheckpoint)
        if decoder.userInfo[firstVersionForks] as? Bool == true, checkpoint != nil, !c.contains(.parentComputer) {
            return (nil, checkpoint)
        }
        guard (computer == nil) == (checkpoint == nil) else {
            throw DecodingError.dataCorruptedError(
                forKey: .parentCheckpoint, in: c, debugDescription: "parent computer and checkpoint differ in presence")
        }
        return (computer, checkpoint)
    }
}

public struct SecretRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let name: String
    public let hosts: [String]
}

public struct AttachmentRow: Hashable, Sendable, Decodable {
    public let secret: UInt64
    public let computer: UInt64
    public let envVar: String
}

public struct LinkRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let computer: UInt64
    public let url: String
    public let callbackPort: UInt16?
    public let requestedAwakeNs: UInt64
}

public struct PortRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let computer: UInt64
    public let guestPort: UInt16
    public let hostPort: UInt16
    public let kind: PortKind
    public let state: PortState
    public let grantedBy: PortGrantedBy

    public init(
        id: UInt64, computer: UInt64, guestPort: UInt16, hostPort: UInt16, kind: PortKind, state: PortState,
        grantedBy: PortGrantedBy
    ) {
        self.id = id
        self.computer = computer
        self.guestPort = guestPort
        self.hostPort = hostPort
        self.kind = kind
        self.state = state
        self.grantedBy = grantedBy
    }

    private enum CodingKeys: String, CodingKey { case id, computer, guestPort, hostPort, kind, state, grantedBy }

    /// A row recorded before ports named what opened them still reads: a callback was opened by
    /// its sign-in link, any other port by you.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UInt64.self, forKey: .id)
        computer = try c.decode(UInt64.self, forKey: .computer)
        guestPort = try c.decode(UInt16.self, forKey: .guestPort)
        hostPort = try c.decode(UInt16.self, forKey: .hostPort)
        kind = try c.decode(PortKind.self, forKey: .kind)
        state = try c.decode(PortState.self, forKey: .state)
        grantedBy = try c.decodeIfPresent(PortGrantedBy.self, forKey: .grantedBy)
            ?? (kind == .oneshotCallback ? .link : .you)
    }

    /// Where a program on the Mac reaches an open forward: a name of its own per computer and
    /// port, so two computers serving the same port never share an address or its cookies.
    public var address: String { "http://\(guestPort).c\(computer).localhost:\(hostPort)" }
}

/// A TCP port a program in the computer listens on, as the computer reports it: a report,
/// never opened by itself.
public struct ListenerRow: Hashable, Sendable, Decodable {
    public let computer: UInt64
    public let port: UInt16
    /// It listens on the computer's loopback only (127.0.0.1 or ::1); an open forward bridges to it.
    public let loopbackOnly: Bool
    /// Ravine will not open it by a pre-grant again: you closed it, or its open failed.
    public let passed: Bool

    public init(computer: UInt64, port: UInt16, loopbackOnly: Bool, passed: Bool) {
        self.computer = computer
        self.port = port
        self.loopbackOnly = loopbackOnly
        self.passed = passed
    }
}

/// Ports `first` through `last` of a computer that you pre-granted: a listener on one of them
/// opens with no click.
public struct PortRange: Hashable, Sendable, Decodable {
    public let computer: UInt64
    public let first: UInt16
    public let last: UInt16

    public init(computer: UInt64, first: UInt16, last: UInt16) {
        self.computer = computer
        self.first = first
        self.last = last
    }

    public func contains(_ port: UInt16) -> Bool { first <= port && port <= last }
    public func overlaps(first f: UInt16, last l: UInt16) -> Bool { f <= last && l >= first }
}

/// What `ports.list` answers: the open ports, what the computers listen on and the pre-grants.
public struct PortList: Hashable, Sendable, Decodable {
    public let rows: [PortRow]
    public let listeners: [ListenerRow]
    public let grants: [PortRange]

    public init(rows: [PortRow], listeners: [ListenerRow], grants: [PortRange]) {
        self.rows = rows
        self.listeners = listeners
        self.grants = grants
    }
}

public struct OperationRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let computer: UInt64?
    public let kind: OperationKind
}

/// The whole state the client holds, at one event of one history: what
/// `ravine_engine_snapshot` hands out.
public struct RavineProjection: Hashable, Sendable, Decodable {
    /// 32 lowercase hex digits.
    public let history: String
    public let seq: UInt64
    public let computers: [ComputerRow]
    public let secrets: [SecretRow]
    public let attachments: [AttachmentRow]
    public let links: [LinkRow]
    public let ports: [PortRow]
    /// The TCP ports programs in each computer listen on, as each computer reports them.
    public let listeners: [ListenerRow]
    /// The ports you pre-granted, per computer.
    public let portGrants: [PortRange]
    public let operations: [OperationRow]
    /// Every computer's rules, in the order each was added.
    public let rules: [RuleRow]
    /// The open lines of every computer's ask, oldest first.
    public let askLines: [AskLineRow]
    /// Every extension installed on a computer, one row per computer and extension.
    public let extensions: [ExtensionRow]

    public var historyId: HistoryId? { HistoryId(hex: history) }

    /// The open lines of `computer`'s ask, oldest first.
    public func askLines(of computer: UInt64) -> [AskLineRow] {
        askLines.filter { $0.computer == computer }
    }

    /// The rules of `computer`, in the order each was added.
    public func rules(of computer: UInt64) -> [Rule] {
        rules.filter { $0.computer == computer }.map(\.rule)
    }

    /// The extensions installed on `computer`.
    public func extensions(of computer: UInt64) -> [ExtensionRow] {
        extensions.filter { $0.computer == computer }
    }

    /// The ports of `computer`, its preview proxy among them.
    public func ports(of computer: UInt64) -> [PortRow] {
        ports.filter { $0.computer == computer }
    }

    /// What `computer` reports it listens on, by port.
    public func listeners(of computer: UInt64) -> [ListenerRow] {
        listeners.filter { $0.computer == computer }.sorted { $0.port < $1.port }
    }

    /// The pre-grants of `computer`, by first port.
    public func portGrants(of computer: UInt64) -> [PortRange] {
        portGrants.filter { $0.computer == computer }.sorted { $0.first < $1.first }
    }

    /// The preview proxy of `computer`, if it has one.
    public func previewPort(of computer: UInt64) -> PortRow? {
        ports.first { $0.computer == computer && $0.kind == .preview }
    }
}

/// What a rule does with what it names (`allow-hold-or-deny`).
public enum RuleAction: String, Codable, Sendable, CaseIterable {
    case allow
    case hold
    case deny

    package var rawCode: Int32 {
        switch self {
        case .allow: 1
        case .hold: 2
        case .deny: 3
        }
    }
}

/// Which tools of a model call that the provider runs a rule matches (`tools-the-provider-runs`).
/// `none`: the rule matches requests, by host, method and path, and no tool. Any other: the rule
/// matches only the tools a read model call to its host turns on, and names no method or path.
/// The engine writes it as `{"kind":"none"}`, `{"kind":"any"}`, or `{"kind":"equals","data":"<kind>"}`
/// and `{"kind":"versioned_prefix","data":"<kind>"}`.
public enum ToolMatch: Hashable, Sendable, Decodable {
    case none
    /// Every tool the provider runs. A tool whose kind Ravine does not know, or could not read,
    /// is matched only by a rule that holds or denies.
    case any
    /// A tool whose kind is exactly this text.
    case equals(String)
    /// A tool whose kind begins with this text: `web_search_` matches `web_search_20250305`.
    case versionedPrefix(String)

    /// Its number in `ravine_client.h` (`RavineToolMatch`).
    package var rawCode: Int32 {
        switch self {
        case .none: 1
        case .any: 2
        case .equals: 3
        case .versionedPrefix: 4
        }
    }

    /// The text of the kind it matches; empty for `none` and `any`.
    public var kind: String {
        switch self {
        case .none, .any: ""
        case .equals(let k), .versionedPrefix(let k): k
        }
    }

    private enum Keys: String, CodingKey { case kind, data }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "none": self = .none
        case "any": self = .any
        case "equals": self = .equals(try c.decode(String.self, forKey: .data))
        case "versioned_prefix": self = .versionedPrefix(try c.decode(String.self, forKey: .data))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown tool match")
        }
    }
}

/// How a field match compares the value a body's field holds with each value the rule names.
public enum FieldOp: String, Codable, Sendable, CaseIterable {
    case equals
    case prefix
    case suffix

    /// Its number in `ravine_client.h`.
    package var rawCode: Int32 {
        switch self {
        case .equals: 1
        case .prefix: 2
        case .suffix: 3
        }
    }

    /// The words a person reads for it.
    public var phrase: String {
        switch self {
        case .equals: "is"
        case .prefix: "starts with"
        case .suffix: "ends with"
        }
    }
}

/// A top-level field of a call's JSON body that a service rule matches (`operation-of-a-request`):
/// the field named `key`, compared by `op` with each of `values` (1 to 8).
public struct FieldMatch: Hashable, Sendable, Decodable {
    public let key: String
    public let op: FieldOp
    public let values: [String]

    public init(key: String, op: FieldOp, values: [String]) {
        self.key = key
        self.op = op
        self.values = values
    }

    /// `model is llama3 or mistral`.
    public var phrase: String { "\(key) \(op.phrase) \(values.joined(separator: " or "))" }
}

/// A rule of a computer: what it does, the host it names, and, when set, the method and the
/// start of the path it names on that host, or the tools of a model call to that host it
/// matches. A rule of a service names a port of your Mac in place of a host, and may name a
/// field of the call's JSON body too. `reason` is the plain words a refusal by it says;
/// `extension` names the extension that brought it, empty for a rule you added.
public struct Rule: Hashable, Sendable, Decodable {
    public let id: String
    public let action: RuleAction
    public let host: String
    public let method: String
    public let path: String
    public let reason: String
    public let tool: ToolMatch
    public let `extension`: String
    /// The port of your Mac this rule decides calls to; 0 for a rule on the network.
    public let service: UInt16
    public let field: FieldMatch?

    public init(
        id: String, action: RuleAction, host: String, method: String = "", path: String = "", reason: String = "",
        tool: ToolMatch = .none, extension: String = "", service: UInt16 = 0, field: FieldMatch? = nil
    ) {
        self.id = id
        self.action = action
        self.host = host
        self.method = method
        self.path = path
        self.reason = reason
        self.tool = tool
        self.extension = `extension`
        self.service = service
        self.field = field
    }

    /// Whether it matches the tools of a model call rather than requests.
    public var isToolRule: Bool { tool != .none }

    /// Whether it decides calls to a service on your Mac, and no request on the network.
    public var isServiceRule: Bool { service != 0 }

    /// Whether it decides every request to its host: it names no service, tool, method or path.
    public var namesWholeHost: Bool { !isServiceRule && !isToolRule && method.isEmpty && path.isEmpty && !host.isEmpty }

    /// Whether it lets every call to its service through: an allow rule that names the port and
    /// nothing else. The one rule that needs a warning.
    public var isAllCalls: Bool {
        isServiceRule && action == .allow && method.isEmpty && Self.namesNoPath(path) && field == nil
    }

    /// Whether a rule's path leaves none out. It is how a path starts, so `/` names every path, and
    /// so do several slashes, which the boundary reads as one.
    public static func namesNoPath(_ path: String) -> Bool { path.utf8.allSatisfy { $0 == UInt8(ascii: "/") } }
}

public struct RuleRow: Hashable, Sendable, Decodable {
    public let computer: UInt64
    public let rule: Rule
}

/// Your answer to one line of an ask. Allow once lets that one request pass; Allow & add also
/// adds a rule that allows its host; Deny refuses it; Always deny also adds a rule that denies
/// its host.
public enum AskAction: String, Codable, Sendable, CaseIterable {
    case allowOnce = "allow_once"
    case allowAndAdd = "allow_and_add"
    case deny
    case alwaysDeny = "always_deny"

    package var rawCode: Int32 {
        switch self {
        case .allowOnce: 1
        case .allowAndAdd: 2
        case .deny: 3
        case .alwaysDeny: 4
        }
    }
}

/// Where a line of an ask is. `held`: a request waits for your answer. `notAnswered`: it ended
/// unanswered; the line stays open, so the same request sent again passes once you allow it.
/// `answered`: your answer is on its way, or waits for a copy of the request. A line whose yes was
/// spent, or that was refused, closes.
public enum AskLineStatus: String, Codable, Sendable, CaseIterable {
    case held
    case notAnswered = "not_answered"
    case answered
}

/// One line of a computer's open ask: one request or connection held, by its fingerprint. A
/// burst of copies of the same request is one line, counted in `copies`.
public struct AskLineRow: Hashable, Sendable, Decodable {
    public let computer: UInt64
    /// 64 lowercase hex digits.
    public let fingerprint: String
    public let line: UInt32
    public let host: String
    /// The port it goes to. For a request Ravine read, 0 is port 443, and all an older engine sends.
    public let port: UInt16
    /// Empty for a connection held whole.
    public let method: String
    public let path: String
    /// The SHA-256 of a read request's body, 64 hex digits: a yes lets that body alone pass.
    public let bodySha256: String?
    public let ruleVersion: UInt64
    public let status: AskLineStatus
    public let answer: AskAction?
    public let copies: UInt16
    public let revision: UInt64
    /// The id of the rule that holds the request; empty when asking on unlisted hosts holds it.
    public let rule: String
    /// The kind of the tool a tool rule holds the model call for; empty when a rule on the
    /// request holds it, or the tool's kind could not be read.
    public let tool: String
    /// The port of the service on your Mac a held call goes to; 0 for a request on the network.
    /// A line of a service has no host, and is answered only Allow once or Deny.
    public let service: UInt16

    /// Whether the line is answered for this request alone, by Allow once or Deny: no rule comes of it.
    public var isAnsweredOnce: Bool { isServiceCall || !hostTakesARule }

    /// Whether the line holds a call to a service on your Mac.
    public var isServiceCall: Bool { service != 0 }

    /// Whether a rule can name its host, matching the engine's `input.validHost`: at most 253 bytes,
    /// no inside names (`.local`, `.home.arpa`, `.internal`, `.localhost`), and `_` allowed only
    /// inside non-final labels (such as `my_app.example.com`).
    public var hostTakesARule: Bool {
        let utf8 = host.utf8
        guard !utf8.isEmpty, utf8.count <= 253 else { return false }
        for suffix in [".local", ".home.arpa", ".internal", ".localhost"] {
            if host.hasSuffix(suffix) || host == suffix.dropFirst() { return false }
        }
        let labels = utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard labels.count >= 2,
              let last = labels.last,
              let first = last.first,
              (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(first),
              !last.contains(UInt8(ascii: "_"))
        else { return false }
        let hyphen = UInt8(ascii: "-")
        let underscore = UInt8(ascii: "_")
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63
                && label.first != hyphen && label.last != hyphen
                && label.first != underscore && label.last != underscore
                && label.allSatisfy {
                    $0 == hyphen || $0 == underscore
                        || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0)
                        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
                }
        }
    }

    /// Whether the line holds a whole connection, whose requests Ravine does not read. The method says
    /// so, and not the port, which a request Ravine read can have too.
    public var isConnection: Bool { method.isEmpty && !isServiceCall }

    /// The host it goes to, with the port beside it for a request to one that is not 443. The port of a
    /// connection is said on its own.
    public var destination: String { isConnection || port == 0 || port == 443 ? host : "\(host):\(port)" }

    /// Whether you may answer it now: it waits for you, or ended unanswered and waits for the
    /// same request sent again.
    public var awaitsAnswer: Bool {
        switch status {
        case .held, .notAnswered: true
        case .answered: false
        }
    }

    /// Whether you may set it aside: its request no longer waits. One answered is withdrawn at the
    /// helper with a Deny, which uses up any yes kept for the same request sent again, and closes
    /// once the helper says so.
    public var mayBeSetAside: Bool {
        switch status {
        case .notAnswered, .answered: true
        case .held: false
        }
    }
}

/// An extension installed on a computer (`import-then-install`): the digest of the manifest whose
/// grants were confirmed when it was last installed or enabled, 64 hex digits, and whether its
/// rules are on the computer now.
public struct ExtensionRow: Hashable, Sendable, Decodable {
    public let computer: UInt64
    public let id: String
    public let digest: String
    public let enabled: Bool
}

/// A line of an ask, by its computer, fingerprint and number, with the ask revision it closed at.
public struct AskLineRef: Hashable, Sendable, Decodable {
    public let computer: UInt64
    public let fingerprint: String
    public let line: UInt32
    public let revision: UInt64
}

// ---------------------------------------------------------------------------------------------
// Replies to reads
// ---------------------------------------------------------------------------------------------

public enum RecorderState: String, Codable, Sendable, CaseIterable {
    case running
    case behind
    case stopped
}

public struct EngineStatus: Hashable, Sendable, Decodable {
    public let version: UInt16
    public let history: String
    public let eventSeq: UInt64
    public let recorderAckedSeq: UInt64
    public let recorderState: RecorderState
    public let computersCount: UInt16
}

/// A computer without its hosts.
public struct ComputerSummary: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let name: String
    public let state: ComputerState
    public let networkMode: NetworkMode
    public let sshAlias: String
    public let lastCheckpoint: UInt64?
    /// As `ComputerRow.parentComputer`.
    public let parentComputer: UInt64?
    public let parentCheckpoint: UInt64?
    public let op: UInt64?
    /// The ports of your Mac the computer is granted (`host-service-channel`).
    public let services: [ServiceGrant]
}

extension ComputerSummary {
    private enum Keys: String, CodingKey { case id, name, state, networkMode, sshAlias, lastCheckpoint, op, services }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(UInt64.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(ComputerState.self, forKey: .state)
        networkMode = try c.decode(NetworkMode.self, forKey: .networkMode)
        sshAlias = try c.decode(String.self, forKey: .sshAlias)
        lastCheckpoint = try c.decodeIfPresent(UInt64.self, forKey: .lastCheckpoint)
        let parent = try ParentFields.decode(decoder)
        parentComputer = parent.computer
        parentCheckpoint = parent.checkpoint
        op = try c.decodeIfPresent(UInt64.self, forKey: .op)
        services = try c.decodeIfPresent([ServiceGrant].self, forKey: .services) ?? []
    }
}

public struct SshInfo: Hashable, Sendable, Decodable {
    public let sshAlias: String
    public let user: String
    public let configInstalled: Bool
    public let sshCommand: String
}

extension SshInfo {
    private enum Keys: String, CodingKey { case sshAlias, user, configInstalled, sshCommand }

    /// An alias that is not one is refused: it goes into commands copied to a shell, and a server
    /// may name anything.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        sshAlias = try c.decode(String.self, forKey: .sshAlias)
        guard Self.validAlias(sshAlias) else {
            throw DecodingError.dataCorruptedError(forKey: .sshAlias, in: c, debugDescription: "not an SSH alias")
        }
        user = try c.decode(String.self, forKey: .user)
        configInstalled = try c.decode(Bool.self, forKey: .configInstalled)
        sshCommand = try c.decode(String.self, forKey: .sshCommand)
    }

    /// Whether a host of the person's own SSH settings, or a server's address, has the computer's name, so
    /// that `ssh <name>` reaches that one: the engine then keeps the computer's entry in a file no settings
    /// include (`aside_conf_name` in `engine/src/ssh/include.zig`), which its command names.
    public var isSetAside: Bool { !configInstalled && sshCommand.contains("/ssh/aside.conf\"") }

    /// A computer's name the engine writes an ssh entry for (`validAlias` in
    /// `engine/src/ssh/names.zig`): 1 to 32 bytes of lower-case letters, digits and `-`, a letter
    /// first, and never `localhost`. No shell and no `ssh` reads such a name as anything but itself,
    /// so it goes into a command unquoted.
    public static func validAlias(_ s: String) -> Bool {
        guard let first = s.utf8.first, (0x61...0x7a).contains(first), s.utf8.count <= 32 else { return false }
        guard s != "localhost" else { return false }
        return s.utf8.allSatisfy { (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2d }
    }
}

public struct HostLists: Hashable, Sendable, Decodable {
    public let allowed: [String]
    /// The hosts marked read.
    public let read: [String]
    public let seen: [String]
    public let denied: [String]
    /// How many hosts seen and denied the record holds past those listed, the ones named last.
    public var seenLeftOut: UInt32 = 0
    public var deniedLeftOut: UInt32 = 0
    /// The ports of your Mac the computer is granted, each with its label and grant id.
    public var services: [ServiceGrant] = []
}

extension HostLists {
    private enum Keys: String, CodingKey { case allowed, read, seen, denied, seenLeftOut, deniedLeftOut, services }

    /// A list from an engine that sends no `services` has none, and one of before protocol 10 counts nothing
    /// left out.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        allowed = try c.decode([String].self, forKey: .allowed)
        read = try c.decode([String].self, forKey: .read)
        seen = try c.decode([String].self, forKey: .seen)
        denied = try c.decode([String].self, forKey: .denied)
        seenLeftOut = try c.decodeIfPresent(UInt32.self, forKey: .seenLeftOut) ?? 0
        deniedLeftOut = try c.decodeIfPresent(UInt32.self, forKey: .deniedLeftOut) ?? 0
        services = try c.decodeIfPresent([ServiceGrant].self, forKey: .services) ?? []
    }
}

public struct SecretSummary: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let name: String
    public let allowedHosts: [String]
    public let attachedComputers: [UInt64]
    /// The engine no longer has its value. Nil from an engine that does not say.
    public var valueMissing: Bool? = nil
}

public enum CheckpointTrigger: String, Codable, Sendable, CaseIterable {
    case asked
    case scheduled
    case beforeRestore = "before_restore"
    case beforeDrop = "before_drop"
}

public struct CheckpointRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let createdAtNs: Int64
    public let trigger: CheckpointTrigger
    public let label: String?
    public let parent: UInt64?
}

public enum DiffKind: String, Codable, Sendable, CaseIterable {
    case added
    case removed
    case changed
}

public struct DiffRow: Hashable, Sendable, Decodable {
    public let path: String
    public let kind: DiffKind
    public let sizeBefore: UInt64?
    public let sizeAfter: UInt64?
}

/// The files that changed between two checkpoints, and what the record is missing of them: the
/// engine reads them from the record, whose lines about files come late or not at all.
public struct CheckpointDiff: Hashable, Sendable, Decodable {
    /// Each path once.
    public let rows: [DiffRow]
    /// The gaps that may hide a file, the oldest first; empty when nothing is missing. Nil from an
    /// engine that cannot say.
    public let gaps: [ReceiptFact]?
    /// How many more gaps there are than `gaps` holds.
    public let omittedGaps: UInt32

    /// Lines about files of the span are on their way to the record.
    public var waits: Bool { gaps?.contains(where: \.waits) ?? false }

    private enum Keys: String, CodingKey { case rows, gaps, omittedGaps }

    /// The rows of an answer come in pages, which two readings of the record can have made: of two
    /// with one path, the first is kept. A path is its bytes, as the computer's files have it: two
    /// that differ only in how an accent is written are one `String` and two files.
    public init(rows: [DiffRow], gaps: [ReceiptFact]? = nil, omittedGaps: UInt32 = 0) {
        var paths = Set<[UInt8]>()
        self.rows = rows.filter { paths.insert(Array($0.path.utf8)).inserted }
        self.gaps = gaps
        self.omittedGaps = omittedGaps
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        self.init(
            rows: try c.decode([DiffRow].self, forKey: .rows),
            gaps: try c.decodeIfPresent([ReceiptFact].self, forKey: .gaps),
            omittedGaps: try c.decodeIfPresent(UInt32.self, forKey: .omittedGaps) ?? 0)
    }
}

public struct RecordHead: Hashable, Sendable, Decodable {
    public let seq: UInt64
    /// 64 lowercase hex digits.
    public let hash: String
    public let timeNs: Int64
}

/// Whether a record holds together. `ok` is true exactly when no line is named bad.
public struct RecordVerify: Hashable, Sendable, Decodable {
    public let ok: Bool
    public let checkedLines: UInt64
    public let firstBadSeq: UInt64?
}

extension RecordVerify {
    private enum Keys: String, CodingKey { case ok, checkedLines, firstBadSeq }

    /// Refuses a verdict that says the record holds together and names a bad line, or says it
    /// does not and names none: `engine/src/loop/server.zig` writes `first_bad_seq` exactly when
    /// `ok` is false.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        checkedLines = try c.decode(UInt64.self, forKey: .checkedLines)
        firstBadSeq = try c.decodeIfPresent(UInt64.self, forKey: .firstBadSeq)
        guard ok == (firstBadSeq == nil) else {
            throw DecodingError.dataCorruptedError(
                forKey: .firstBadSeq, in: c, debugDescription: "ok and first_bad_seq disagree")
        }
    }
}

public struct ReceiptSummary: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let computer: UInt64
    public let from: UInt64?
    public let to: UInt64?
    public let startedNs: Int64
    public let endedNs: Int64
    public let title: String
}

public enum ReceiptFactKind: String, Codable, Sendable, CaseIterable {
    case modelCall = "model_call"
    case toolCall = "tool_call"
    case fileChange = "file_change"
    case hostReached = "host_reached"
    case gap
}

public struct ReceiptFact: Hashable, Sendable, Decodable {
    public let kind: ReceiptFactKind
    public let text: String

    /// Whether it says that lines about files are on their way to the record: a gap that is not
    /// one yet, which goes once they have come.
    public var waits: Bool {
        guard kind == .gap, case .object(let fields)? = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return false }
        return fields["cause"]?.stringValue == "not_yet_recorded"
    }
}

/// A receipt: the facts Ravine saw, oldest first, as many as one answer holds.
public struct ReceiptDetail: Hashable, Sendable, Decodable {
    public let summary: ReceiptSummary
    public let facts: [ReceiptFact]
    /// How many facts of the receipt come after `facts`: an export holds them all.
    public let omittedFacts: UInt32

    /// Lines about files of the span are on their way to the record. The engine says so first.
    public var waits: Bool { facts.contains(where: \.waits) }
}

public enum ExportFormat: String, Sendable, CaseIterable {
    case markdown
    case jsonl
    case bundle

    package var rawCode: Int32 {
        switch self {
        case .markdown: 1
        case .jsonl: 2
        case .bundle: 3
        }
    }
}

/// What `ravine_receipts_export` and `ravine_receipts_export_between` hand back: the export's text, or where the engine wrote it.
public enum ExportOutput: Hashable, Sendable {
    case inlineText(String)
    case written(path: String)

    /// Reads the answer of an export. Without a destination the answer is the export's own
    /// text; with one it is `{"v":10,"kind":"written","data":"<path>"}`.
    package static func decode(_ data: Data, wroteToPath: Bool) throws(RavineError) -> ExportOutput {
        if !wroteToPath {
            guard let text = String(data: data, encoding: .utf8) else {
                throw .decodingFailed("ExportOutput: text is not UTF-8")
            }
            return .inlineText(text)
        }
        let w = try RavineJSON.decode(Written.self, from: data)
        guard w.kind == "written" else { throw .decodingFailed("ExportOutput: not a written export") }
        return .written(path: w.data)
    }

    private struct Written: Decodable {
        let kind: String
        let data: String
    }
}

extension ExportOutput: Decodable {
    /// As a presenter answers: the export's own text, or where the engine wrote it.
    public init(from decoder: any Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            self = .inlineText(text)
            return
        }
        let written = try Written(from: decoder)
        guard written.kind == "written" else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a written export"))
        }
        self = .written(path: written.data)
    }
}

// ---------------------------------------------------------------------------------------------
// Accepted calls
// ---------------------------------------------------------------------------------------------

/// What the engine holds of a secret after `secrets.add` or `secrets.attach`: its name, its
/// hosts, and the placeholder a computer sees. Never its value.
public struct SecretAcceptedDetails: Hashable, Sendable, Decodable {
    public let op: UInt64?
    public let computer: UInt64?
    public let secret: UInt64?
    public let secretName: String?
    public let allowedHosts: [String]?
    public let placeholder: String?

    private enum CodingKeys: String, CodingKey {
        case op, computer, secret
        case secretName = "name"
        case allowedHosts, placeholder
    }
}

/// What an accepted mutating call returns. A field the call does not fill is nil.
public struct RavineAcceptedResult: Hashable, Sendable {
    public let op: UInt64?
    public let computer: UInt64?
    public let secret: UInt64?
    public let checkpoint: UInt64?
    public let link: UInt64?
    public let port: UInt64?
    public let hostPort: UInt16?
    public let secretDetails: SecretAcceptedDetails?

    public init(
        op: UInt64? = nil, computer: UInt64? = nil, secret: UInt64? = nil, checkpoint: UInt64? = nil,
        link: UInt64? = nil, port: UInt64? = nil, hostPort: UInt16? = nil,
        secretDetails: SecretAcceptedDetails? = nil
    ) {
        self.op = op
        self.computer = computer
        self.secret = secret
        self.checkpoint = checkpoint
        self.link = link
        self.port = port
        self.hostPort = hostPort
        self.secretDetails = secretDetails
    }

    /// The state already was what the call asked for: nothing was started.
    public var isUnchanged: Bool {
        op == nil && computer == nil && secret == nil && checkpoint == nil && link == nil && port == nil
    }
}
