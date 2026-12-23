internal import CRavineClient
import Foundation

/// Outcome of syncing one remote host's SSH entries on this Mac (`ravine_host_sync_ssh`).
public struct HostSshSyncResult: Equatable, Sendable, Decodable {
    public let ok: Bool
    public let computers: Int
    public let pinned: Int
    public let entries: Int
    public let error: String?
    public let message: String?
    public let certSigned: Bool
    /// The computers of the server whose host key is kept on this Mac: only these have an entry.
    public internal(set) var keyed: Set<UInt64> = []

    private enum CodingKeys: String, CodingKey {
        case ok, computers, pinned, entries, error, message, certSigned
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        computers = try c.decode(Int.self, forKey: .computers)
        pinned = try c.decode(Int.self, forKey: .pinned)
        entries = try c.decode(Int.self, forKey: .entries)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        certSigned = try c.decodeIfPresent(Bool.self, forKey: .certSigned) ?? false
    }

    public init(
        ok: Bool,
        computers: Int = 0,
        pinned: Int = 0,
        entries: Int = 0,
        error: String? = nil,
        message: String? = nil,
        certSigned: Bool = false,
        keyed: Set<UInt64> = []
    ) {
        self.ok = ok
        self.computers = computers
        self.pinned = pinned
        self.entries = entries
        self.error = error
        self.message = message
        self.certSigned = certSigned
        self.keyed = keyed
    }
}

/// Outcome of dropping one remote host's SSH entries on this Mac (`ravine_host_drop_ssh`).
public struct HostSshDropResult: Equatable, Sendable, Decodable {
    public let ok: Bool
    public let entries: Int
    public let error: String?
    public let message: String?

    public init(
        ok: Bool,
        entries: Int = 0,
        error: String? = nil,
        message: String? = nil
    ) {
        self.ok = ok
        self.entries = entries
        self.error = error
        self.message = message
    }
}

/// Operating system and architecture reported by a remote host over SSH (`ravine_host_platform`).
public struct HostPlatformProbeResult: Equatable, Sendable, Decodable {
    public let ok: Bool
    public let os: String?
    public let arch: String?

    public init(ok: Bool, os: String? = nil, arch: String? = nil) {
        self.ok = ok
        self.os = os
        self.arch = arch
    }

    public var platform: RemotePlatform? {
        guard ok, let os else { return nil }
        switch os {
        case "linux": return .linux
        case "darwin": return .mac
        default: return .other
        }
    }
}

/// Syncs one registered host's SSH entries (`ravine_host_sync_ssh`). Needs no started library.
public func syncHostSsh(dataDirectory: String, hostName: String, ravinePath: String, userSshConfig: String? = nil) throws(RavineError) -> HostSshSyncResult {
    var result = try callHostSshOp(HostSshSyncResult.self, { ravine_host_sync_ssh($0, $1, $2, $3, $4) }, dataDirectory, hostName, ravinePath, userSshConfig, "unreadable host ssh sync answer")
    if result.ok { result.keyed = keyedComputers(dataDirectory: dataDirectory, hostName: hostName) }
    return result
}

/// The computers of `hostName` whose host key the last sync kept, each in a file named for its id
/// (`engine/src/ssh/fleet.zig`). None when nothing is kept of the server.
func keyedComputers(dataDirectory: String, hostName: String) -> Set<UInt64> {
    let suffix = ".known_hosts"
    let files = (try? FileManager.default.contentsOfDirectory(atPath: "\(dataDirectory)/ssh/remote/\(hostName)")) ?? []
    return Set(files.compactMap { $0.hasSuffix(suffix) ? UInt64($0.dropLast(suffix.count)) : nil })
}

/// Removes kept SSH entries for `hostName` and rewrites `remote.conf` (`ravine_host_drop_ssh`).
public func dropHostSsh(dataDirectory: String, hostName: String, ravinePath: String, userSshConfig: String? = nil) throws(RavineError) -> HostSshDropResult {
    try callHostSshOp(HostSshDropResult.self, { ravine_host_drop_ssh($0, $1, $2, $3, $4) }, dataDirectory, hostName, ravinePath, userSshConfig, "unreadable host ssh drop answer")
}

private func callHostSshOp<T: Decodable>(
    _ type: T.Type, _ op: (RavineStr, RavineStr, RavineStr, RavineStr, UnsafeMutablePointer<RavineBuf>) -> RavineStatus,
    _ dataDirectory: String, _ hostName: String, _ ravinePath: String, _ userSshConfig: String?, _ failureMessage: String
) throws(RavineError) -> T {
    var out = emptyBuf
    let status = withRavineStrs([dataDirectory, hostName, ravinePath]) { s in
        withOptionalRavineStr(userSshConfig) { op(s[0], s[1], s[2], $0, &out) }
    }
    return try decodeLooseJSON(type, status: status, out: &out, failureMessage: failureMessage)
}

/// Reads the remote host's OS and architecture over SSH (`ravine_host_platform`).
public func probeHostPlatform(sshTarget: String, sshPath: String? = nil) throws(RavineError) -> HostPlatformProbeResult {
    var out = emptyBuf
    let status = withRavineStr(sshTarget) { t in withOptionalRavineStr(sshPath) { ravine_host_platform(t, $0, &out) } }
    return try decodeLooseJSON(HostPlatformProbeResult.self, status: status, out: &out, failureMessage: "unreadable host platform answer")
}
