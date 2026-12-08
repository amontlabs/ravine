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

    public init(secret: SecretRow, computer: ComputerRow) {
        self.init(
            secretHosts: secret.hosts, mode: computer.networkMode, allowed: computer.hosts,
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
