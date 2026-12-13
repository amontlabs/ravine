internal import CRavineClient
import Foundation

/// Where the `ravine` command link stands on this Mac's `PATH`.
public enum CliLinkStatus: String, Codable, Equatable, Sendable {
    case absent
    case linked
    case fileInWay = "file_in_way"
}

/// State of the `ravine` CLI symlink (`ravine_cli_link_state`, `install`, `remove`).
public struct LocalCliLinkState: Equatable, Sendable, Decodable {
    public let status: CliLinkStatus
    public let linkPath: String
    public let targetPath: String?
    public let dirOnPath: Bool

    enum CodingKeys: String, CodingKey {
        case status
        case linkPath = "link_path"
        case targetPath = "target_path"
        case dirOnPath = "dir_on_path"
    }

    public init(
        status: CliLinkStatus,
        linkPath: String,
        targetPath: String? = nil,
        dirOnPath: Bool = false
    ) {
        self.status = status
        self.linkPath = linkPath
        self.targetPath = targetPath
        self.dirOnPath = dirOnPath
    }
}

/// Inspects candidate `PATH` directories for a `ravine` CLI symlink pointing to `appRavinePath`.
/// Needs no engine and no started library.
public func readCliLinkState(
    appRavinePath: String,
    pathEnv: String? = nil,
    homeDir: String? = nil,
    includeMacosStandardDirs: Bool = true
) throws(RavineError) -> LocalCliLinkState {
    try callCliLinkOp(
        { ravine_cli_link_state($0, $1, $2, $3, $4) },
        appRavinePath: appRavinePath,
        pathEnv: pathEnv,
        homeDir: homeDir,
        includeMacosStandardDirs: includeMacosStandardDirs)
}

/// Links `ravine` to `appRavinePath` in the highest-priority user-writable `PATH` directory
/// (falling back to `~/.local/bin`), leaving regular files and foreign symlinks untouched.
public func installCliLink(
    appRavinePath: String,
    pathEnv: String? = nil,
    homeDir: String? = nil,
    includeMacosStandardDirs: Bool = true
) throws(RavineError) -> LocalCliLinkState {
    try callCliLinkOp(
        { ravine_cli_link_install($0, $1, $2, $3, $4) },
        appRavinePath: appRavinePath,
        pathEnv: pathEnv,
        homeDir: homeDir,
        includeMacosStandardDirs: includeMacosStandardDirs)
}

/// Removes a Ravine-owned `ravine` symlink, leaving regular files and foreign symlinks untouched.
public func removeCliLink(
    appRavinePath: String,
    pathEnv: String? = nil,
    homeDir: String? = nil,
    includeMacosStandardDirs: Bool = true
) throws(RavineError) -> LocalCliLinkState {
    try callCliLinkOp(
        { ravine_cli_link_remove($0, $1, $2, $3, $4) },
        appRavinePath: appRavinePath,
        pathEnv: pathEnv,
        homeDir: homeDir,
        includeMacosStandardDirs: includeMacosStandardDirs)
}

private func callCliLinkOp(
    _ op: (RavineStr, RavineStr, RavineStr, Bool, UnsafeMutablePointer<RavineBuf>) -> RavineStatus,
    appRavinePath: String,
    pathEnv: String?,
    homeDir: String?,
    includeMacosStandardDirs: Bool
) throws(RavineError) -> LocalCliLinkState {
    var out = emptyBuf
    let status: RavineStatus = withRavineStr(appRavinePath) { appStr in
        withOptionalRavineStr(pathEnv) { pathStr in
            withOptionalRavineStr(homeDir) { homeStr in
                op(appStr, pathStr, homeStr, includeMacosStandardDirs, &out)
            }
        }
    }
    return try decodeLooseJSON(
        LocalCliLinkState.self,
        status: status,
        out: &out,
        failureMessage: "unreadable cli link state")
}

func withOptionalRavineStr<R>(_ text: String?, _ body: (RavineStr) throws -> R) rethrows -> R {
    if let text {
        return try withRavineStr(text, body)
    }
    return try body(RavineStr(ptr: nil, len: 0))
}

func decodeLooseJSON<T: Decodable>(
    _ type: T.Type,
    status: RavineStatus,
    out: inout RavineBuf,
    failureMessage: String
) throws(RavineError) -> T {
    let answer = consumeBuffer(&out)
    var message = status.message
    let text = consumeBuffer(&message)
    if status.code != Int32(RAVINE_OK.rawValue) {
        throw RavineError.failed(RavineErrorCode(rawCode: status.code), message: String(decoding: text, as: UTF8.self))
    }
    do {
        return try JSONDecoder().decode(T.self, from: answer)
    } catch {
        throw RavineError.failed(.protocolViolation, message: failureMessage)
    }
}
