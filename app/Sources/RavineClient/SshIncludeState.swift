internal import CRavineClient
import Foundation

/// Where one of Ravine's `Include` lines stands in this Mac's `~/.ssh/config`
/// (`engine/src/ssh/include.zig`).
public enum SshIncludeEntryState: String, Equatable, Sendable, Decodable {
    case first
    case misplaced
    case absent
}

/// Where this Mac's `~/.ssh/config` includes Ravine's local (`ssh/config`) and remote
/// (`ssh/remote.conf`) managed SSH entries files.
public struct LocalSshIncludeState: Equatable, Sendable, Decodable {
    public let local: SshIncludeEntryState
    public let remote: SshIncludeEntryState
    public let error: String?
    public let localConfigPath: String
    public let remoteConfigPath: String

    enum CodingKeys: String, CodingKey {
        case local
        case remote
        case error
        case localConfigPath = "local_config_path"
        case remoteConfigPath = "remote_config_path"
    }

    public init(
        local: SshIncludeEntryState,
        remote: SshIncludeEntryState,
        error: String? = nil,
        localConfigPath: String,
        remoteConfigPath: String
    ) {
        self.local = local
        self.remote = remote
        self.error = error
        self.localConfigPath = localConfigPath
        self.remoteConfigPath = remoteConfigPath
    }

    public var localInstalled: Bool { error == nil && local == .first }
    public var remoteInstalled: Bool { error == nil && remote == .first }

    /// Convenience state representing both includes active at the top of `~/.ssh/config`.
    public static func installed(dataDirectory: String) -> LocalSshIncludeState {
        let base = (dataDirectory as NSString).appendingPathComponent("ssh")
        return LocalSshIncludeState(
            local: .first,
            remote: .first,
            error: nil,
            localConfigPath: (base as NSString).appendingPathComponent("config"),
            remoteConfigPath: (base as NSString).appendingPathComponent("remote.conf"))
    }

    /// Convenience state representing neither include installed yet.
    public static func absent(dataDirectory: String, error: String? = nil) -> LocalSshIncludeState {
        let base = (dataDirectory as NSString).appendingPathComponent("ssh")
        return LocalSshIncludeState(
            local: .absent,
            remote: .absent,
            error: error,
            localConfigPath: (base as NSString).appendingPathComponent("config"),
            remoteConfigPath: (base as NSString).appendingPathComponent("remote.conf"))
    }
}

/// Reads this Mac's SSH include state through `ravine_ssh_include_state` (`ssh/include.zig`).
/// Reaches no engine and needs no started library.
public func readLocalSshIncludeState(
    dataDirectory: String,
    userSshConfig: String? = nil
) throws(RavineError) -> LocalSshIncludeState {
    var out = emptyBuf
    let status: RavineStatus = withRavineStr(dataDirectory) { dataStr in
        if let userSshConfig {
            return withRavineStr(userSshConfig) { cfgStr in
                ravine_ssh_include_state(dataStr, cfgStr, &out)
            }
        }
        return ravine_ssh_include_state(dataStr, RavineStr(ptr: nil, len: 0), &out)
    }
    let answer = consumeBuffer(&out)
    var message = status.message
    let text = consumeBuffer(&message)
    if status.code != Int32(RAVINE_OK.rawValue) {
        throw RavineError.failed(RavineErrorCode(rawCode: status.code), message: String(decoding: text, as: UTF8.self))
    }
    do {
        return try JSONDecoder().decode(LocalSshIncludeState.self, from: answer)
    } catch {
        throw RavineError.failed(.protocolViolation, message: "unreadable ssh include state")
    }
}
