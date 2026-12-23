import RavineClient

/// What attaching a secret to a computer needs that the computer does not have yet. The
/// boundary swaps the secret in only on traffic it reads, so each of the secret's hosts not
/// read on the computer is listed in `read`; in limited mode each one not allowed is listed in
/// `allow`; a closed computer reaches no host at all. Nothing here is turned on unless the
/// person ticks it.
public struct AttachNeeds: Equatable, Sendable {
    /// The secret's hosts the computer does not read, in the secret's order.
    public let read: [String]
    /// In limited mode, the secret's hosts not on the computer's list, in the secret's order.
    public let allow: [String]
    /// The computer's network is closed: the secret reaches no host until its mode changes.
    public let closed: Bool

    public init(secretHosts: [String], mode: NetworkMode, allowed: [String], readHosts: [String]) {
        let allowedSet = Set(allowed), readSet = Set(readHosts)
        var seen = Set<String>()
        let hosts = secretHosts.filter { seen.insert($0).inserted }
        read = hosts.filter { !readSet.contains($0) }
        allow = mode == .limited ? hosts.filter { !allowedSet.contains($0) } : []
        closed = mode == .closed
    }

    /// `rules`: the engine's. A host one of them lets through whole needs no place on the list.
    public init(secret: SecretRow, computer: ComputerRow, rules: [RuleRow]) {
        let byRule = rules.filter { $0.computer == computer.id && $0.rule.action == .allow && $0.rule.namesWholeHost }
        self.init(
            secretHosts: secret.hosts, mode: computer.networkMode, allowed: computer.hosts + byRule.map(\.rule.host),
            readHosts: computer.readHosts)
    }

    public var isEmpty: Bool { read.isEmpty && allow.isEmpty && !closed }

    /// The actions that attach `secret` under `envVar`, after the steps ticked: allowing each
    /// host first, then reading each, then attaching. A step left unticked is not in the list.
    public func steps(secret: UInt64, computer: UInt64, envVar: String, allow allowTicked: Bool, read readTicked: Bool)
        -> [UserAction]
    {
        var out: [UserAction] = []
        if allowTicked { out += allow.map { .allowHost(computer: computer, host: $0) } }
        if readTicked { out += read.map { .readHost(computer: computer, host: $0) } }
        out.append(.attachSecret(secret: secret, computer: computer, envVar: envVar))
        return out
    }
}

/// Why the engine would refuse to attach a secret to a computer, found before anything is sent.
/// An attach refused here sends nothing at all: no host is allowed or read for it.
public enum AttachRefusal: Equatable, Sendable, CaseIterable {
    /// The secret is no longer in the engine's state.
    case unknownSecret
    /// The computer is no longer in the engine's state.
    case unknownComputer
    /// The computer is being set up or dropped.
    case computerBusy
    /// The secret is already attached to the computer.
    case alreadyAttached
    /// The variable is not one the engine takes (`AttachNeeds.validEnvVar`).
    case invalidEnvVar
    /// Another secret is read under the same variable on the computer.
    case envVarTaken
    /// A secret is being attached to or detached from the computer, or a secret is being
    /// deleted: the change may be one of this secret or of this variable.
    case secretChangeUnderWay
    /// The attachments and the attaches under way fill the engine's table
    /// (`AttachNeeds.attachmentsMax`).
    case attachmentsFull
    /// The operations under way fill the engine's table (`AttachNeeds.operationsMax`).
    case operationsFull

    public var text: String {
        switch self {
        case .unknownSecret: UserText.attachUnknownSecret
        case .unknownComputer: UserText.attachUnknownComputer
        case .computerBusy: UserText.attachComputerBusy
        case .alreadyAttached: UserText.attachAlreadyAttached
        case .invalidEnvVar: UserText.attachInvalidEnvVar
        case .envVarTaken: UserText.attachEnvVarTaken
        case .secretChangeUnderWay: UserText.attachSecretChangeUnderWay
        case .attachmentsFull: UserText.attachAttachmentsFull
        case .operationsFull: UserText.attachOperationsFull
        }
    }
}

extension AttachNeeds {
    /// How many attachments the engine holds, with the attaches under way counted among them:
    /// `limits.secret_attachments` of the `prod` profile in `engine/src/core/limits.zig`.
    public static let attachmentsMax = 256

    /// How many operations the engine holds under way: `limits.operations` of the `prod` profile
    /// in `engine/src/core/limits.zig`.
    public static let operationsMax = 128

    /// The longest variable the engine takes, in bytes (`api.EnvVar`).
    public static let envVarMax = 63

    /// A variable the engine takes (`validEnvVar` in `engine/src/core/input.zig`): 1 to 63
    /// bytes, an uppercase letter or `_` first, then uppercase letters, digits and `_`.
    public static func validEnvVar(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard let first = bytes.first, bytes.count <= envVarMax else { return false }
        func upper(_ b: UInt8) -> Bool { b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") }
        func digit(_ b: UInt8) -> Bool { b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") }
        guard upper(first) || first == UInt8(ascii: "_") else { return false }
        return bytes.allSatisfy { upper($0) || digit($0) || $0 == UInt8(ascii: "_") }
    }

    /// Why the engine would refuse to attach `secret` to `computer` under `envVar` in the state
    /// `projection` shows, checked in the engine's order; nil when it would take it.
    public static func refusal(secret: UInt64, computer: UInt64, envVar: String, in projection: RavineProjection)
        -> AttachRefusal?
    {
        guard projection.secrets.contains(where: { $0.id == secret }) else { return .unknownSecret }
        guard let row = projection.computer(computer) else { return .unknownComputer }
        if row.state == .settingUp || row.state == .dropping { return .computerBusy }
        // The engine refuses an attach that races an attach or detach of this secret or this
        // variable on the computer, or a deletion of this secret (`pendingSecret`). An operation
        // row names its computer and kind only, so any of them that could be one is waited for.
        if projection.operations.contains(where: {
            switch $0.kind {
            case .attachSecret, .detachSecret: $0.computer == computer
            case .deleteSecret: true
            default: false
            }
        }) {
            return .secretChangeUnderWay
        }
        let here = projection.attachments.filter { $0.computer == computer }
        if here.contains(where: { $0.secret == secret }) { return .alreadyAttached }
        guard validEnvVar(envVar) else { return .invalidEnvVar }
        if here.contains(where: { $0.envVar == envVar }) { return .envVarTaken }
        // Attaches under way, on every computer, hold their row of the table until they end.
        let attaching = projection.operations.filter { $0.kind == .attachSecret }.count
        if projection.attachments.count + attaching >= attachmentsMax { return .attachmentsFull }
        // The attach is one more operation: it needs a free row of that table too.
        if projection.operations.count >= operationsMax { return .operationsFull }
        return nil
    }
}
