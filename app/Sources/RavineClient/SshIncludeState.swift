internal import CRavineClient
import Foundation

/// Where one of Ravine's `Include` lines stands in this Mac's `~/.ssh/config`
/// (`engine/src/ssh/include.zig`).
public enum SshIncludeEntryState: String, Equatable, Sendable, Decodable {
    case first
    case misplaced
    case absent
}

/// Where this Mac's `~/.ssh/config` includes Ravine's unified `ssh/ravine.conf` (or legacy
/// `ssh/config` and `ssh/remote.conf`) managed SSH entries files.
public struct LocalSshIncludeState: Equatable, Sendable, Decodable {
    public let state: SshIncludeEntryState
    public let isSymlink: Bool
    public let includeLine: String
    public let ravineConfPath: String
    public let changed: Bool?
    public let local: SshIncludeEntryState
    public let remote: SshIncludeEntryState
    public let error: String?
    public let localConfigPath: String
    public let remoteConfigPath: String

    private enum CodingKeys: String, CodingKey {
        case state, isSymlink, includeLine, ravineConfPath, changed, local, remote, error, localConfigPath, remoteConfigPath
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        local = try c.decode(SshIncludeEntryState.self, forKey: .local)
        remote = try c.decode(SshIncludeEntryState.self, forKey: .remote)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        localConfigPath = try c.decode(String.self, forKey: .localConfigPath)
        remoteConfigPath = try c.decode(String.self, forKey: .remoteConfigPath)
        state = try c.decodeIfPresent(SshIncludeEntryState.self, forKey: .state)
            ?? Self.deriveState(local: local, remote: remote)
        isSymlink = try c.decodeIfPresent(Bool.self, forKey: .isSymlink) ?? false
        let fallbackConf = ((localConfigPath as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("ravine.conf")
        ravineConfPath = try c.decodeIfPresent(String.self, forKey: .ravineConfPath) ?? fallbackConf
        includeLine = try c.decodeIfPresent(String.self, forKey: .includeLine)
            ?? "Include \"\(ravineConfPath)\""
        changed = try c.decodeIfPresent(Bool.self, forKey: .changed)
    }

    public init(
        state: SshIncludeEntryState? = nil,
        isSymlink: Bool = false,
        includeLine: String? = nil,
        ravineConfPath: String? = nil,
        changed: Bool? = nil,
        local: SshIncludeEntryState,
        remote: SshIncludeEntryState,
        error: String? = nil,
        localConfigPath: String,
        remoteConfigPath: String
    ) {
        let resolvedConf = ravineConfPath
            ?? ((localConfigPath as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent("ravine.conf")
        self.state = state ?? Self.deriveState(local: local, remote: remote)
        self.isSymlink = isSymlink
        self.ravineConfPath = resolvedConf
        self.includeLine = includeLine ?? "Include \"\(resolvedConf)\""
        self.changed = changed
        self.local = local
        self.remote = remote
        self.error = error
        self.localConfigPath = localConfigPath
        self.remoteConfigPath = remoteConfigPath
    }

    private static func deriveState(
        local: SshIncludeEntryState,
        remote: SshIncludeEntryState
    ) -> SshIncludeEntryState {
        if local == .first && remote == .first { return .first }
        if local == .misplaced || remote == .misplaced || local == .first || remote == .first {
            return .misplaced
        }
        return .absent
    }

    public var localInstalled: Bool { error == nil && local == .first }
    public var remoteInstalled: Bool { error == nil && remote == .first }
    public var isEnabled: Bool { state == .first || (local == .first && remote == .first) }
    public var needsManualEdit: Bool { isSymlink && !isEnabled }

    public static func installed(dataDirectory: String) -> LocalSshIncludeState {
        fixed(dataDirectory: dataDirectory, state: .first, error: nil)
    }

    public static func absent(dataDirectory: String, error: String? = nil) -> LocalSshIncludeState {
        fixed(dataDirectory: dataDirectory, state: .absent, error: error)
    }

    private static func fixed(dataDirectory: String, state: SshIncludeEntryState, error: String?) -> LocalSshIncludeState {
        let base = (dataDirectory as NSString).appendingPathComponent("ssh")
        let ravineConf = (base as NSString).appendingPathComponent("ravine.conf")
        return LocalSshIncludeState(
            state: state, isSymlink: false, includeLine: "Include \"\(ravineConf)\"",
            ravineConfPath: ravineConf, changed: nil, local: state, remote: state, error: error,
            localConfigPath: (base as NSString).appendingPathComponent("config"),
            remoteConfigPath: (base as NSString).appendingPathComponent("remote.conf"))
    }
}

/// Reads this Mac's SSH include state through `ravine_ssh_include_state` (`ssh/include.zig`).
public func readLocalSshIncludeState(dataDirectory: String, userSshConfig: String? = nil) throws(RavineError) -> LocalSshIncludeState {
    try callSshIncludeOp({ ravine_ssh_include_state($0, $1, $2) }, dataDirectory: dataDirectory, userSshConfig: userSshConfig)
}

/// Installs `Include "{dataDirectory}/ssh/ravine.conf"` at the top of this Mac's SSH settings.
public func installLocalSshInclude(dataDirectory: String, userSshConfig: String? = nil) throws(RavineError) -> LocalSshIncludeState {
    try callSshIncludeOp({ ravine_ssh_include_install($0, $1, $2) }, dataDirectory: dataDirectory, userSshConfig: userSshConfig)
}

/// Removes Ravine's `Include` lines from this Mac's SSH settings.
public func uninstallLocalSshInclude(dataDirectory: String, userSshConfig: String? = nil) throws(RavineError) -> LocalSshIncludeState {
    try callSshIncludeOp({ ravine_ssh_include_uninstall($0, $1, $2) }, dataDirectory: dataDirectory, userSshConfig: userSshConfig)
}

private func callSshIncludeOp(
    _ op: (RavineStr, RavineStr, UnsafeMutablePointer<RavineBuf>) -> RavineStatus,
    dataDirectory: String, userSshConfig: String?
) throws(RavineError) -> LocalSshIncludeState {
    var out = emptyBuf
    let status = withRavineStr(dataDirectory) { d in withOptionalRavineStr(userSshConfig) { op(d, $0, &out) } }
    return try decodeLooseJSON(LocalSshIncludeState.self, status: status, out: &out, failureMessage: "unreadable ssh include state")
}
