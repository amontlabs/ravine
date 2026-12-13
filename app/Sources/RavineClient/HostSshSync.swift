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

    enum CodingKeys: String, CodingKey {
        case ok
        case computers
        case pinned
        case entries
        case error
        case message
        case certSigned = "cert_signed"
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
        certSigned: Bool = false
    ) {
        self.ok = ok
        self.computers = computers
        self.pinned = pinned
        self.entries = entries
        self.error = error
        self.message = message
        self.certSigned = certSigned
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

/// Syncs one registered host's SSH entries through the shared Zig implementation
/// (`ravine_host_sync_ssh`): authorizes this Mac's public key on the host, reads `ssh-entries`,
/// stores pinned host keys and rewrites `{dataDirectory}/ssh/remote.conf`. Needs no started library.
public func syncHostSsh(
    dataDirectory: String,
    hostName: String,
    ravinePath: String,
    userSshConfig: String? = nil
) throws(RavineError) -> HostSshSyncResult {
    var out = emptyBuf
    let status: RavineStatus = withRavineStr(dataDirectory) { dataStr in
        withRavineStr(hostName) { hostStr in
            withRavineStr(ravinePath) { ravineStr in
                if let userSshConfig {
                    return withRavineStr(userSshConfig) { cfgStr in
                        ravine_host_sync_ssh(dataStr, hostStr, ravineStr, cfgStr, &out)
                    }
                }
                return ravine_host_sync_ssh(dataStr, hostStr, ravineStr, RavineStr(ptr: nil, len: 0), &out)
            }
        }
    }
    let answer = consumeBuffer(&out)
    var message = status.message
    let text = consumeBuffer(&message)
    if status.code != Int32(RAVINE_OK.rawValue) {
        throw RavineError.failed(RavineErrorCode(rawCode: status.code), message: String(decoding: text, as: UTF8.self))
    }
    do {
        return try JSONDecoder().decode(HostSshSyncResult.self, from: answer)
    } catch {
        throw RavineError.failed(.protocolViolation, message: "unreadable host ssh sync answer")
    }
}

/// Removes kept SSH entries for `hostName` and rewrites `{dataDirectory}/ssh/remote.conf` for the
/// remaining hosts (`ravine_host_drop_ssh`). Needs no started library.
public func dropHostSsh(
    dataDirectory: String,
    hostName: String,
    ravinePath: String,
    userSshConfig: String? = nil
) throws(RavineError) -> HostSshDropResult {
    var out = emptyBuf
    let status: RavineStatus = withRavineStr(dataDirectory) { dataStr in
        withRavineStr(hostName) { hostStr in
            withRavineStr(ravinePath) { ravineStr in
                if let userSshConfig {
                    return withRavineStr(userSshConfig) { cfgStr in
                        ravine_host_drop_ssh(dataStr, hostStr, ravineStr, cfgStr, &out)
                    }
                }
                return ravine_host_drop_ssh(dataStr, hostStr, ravineStr, RavineStr(ptr: nil, len: 0), &out)
            }
        }
    }
    let answer = consumeBuffer(&out)
    var message = status.message
    let text = consumeBuffer(&message)
    if status.code != Int32(RAVINE_OK.rawValue) {
        throw RavineError.failed(RavineErrorCode(rawCode: status.code), message: String(decoding: text, as: UTF8.self))
    }
    do {
        return try JSONDecoder().decode(HostSshDropResult.self, from: answer)
    } catch {
        throw RavineError.failed(.protocolViolation, message: "unreadable host ssh drop answer")
    }
}

/// Reads the remote host's OS and architecture over SSH (`ravine_host_platform`).
/// Needs no started library.
public func probeHostPlatform(
    sshTarget: String,
    sshPath: String? = nil
) throws(RavineError) -> HostPlatformProbeResult {
    var out = emptyBuf
    let status: RavineStatus = withRavineStr(sshTarget) { targetStr in
        if let sshPath {
            return withRavineStr(sshPath) { pathStr in
                ravine_host_platform(targetStr, pathStr, &out)
            }
        }
        return ravine_host_platform(targetStr, RavineStr(ptr: nil, len: 0), &out)
    }
    let answer = consumeBuffer(&out)
    var message = status.message
    let text = consumeBuffer(&message)
    if status.code != Int32(RAVINE_OK.rawValue) {
        throw RavineError.failed(RavineErrorCode(rawCode: status.code), message: String(decoding: text, as: UTF8.self))
    }
    do {
        return try JSONDecoder().decode(HostPlatformProbeResult.self, from: answer)
    } catch {
        throw RavineError.failed(.protocolViolation, message: "unreadable host platform answer")
    }
}
