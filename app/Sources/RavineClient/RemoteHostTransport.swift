import Foundation

/// Where a remote engine is reached: an SSH destination on the user's own private network
/// (`reaching-a-host`) and, when it is not the remote engine's default, its data directory there.
public struct SSHEndpoint: Hashable, Sendable {
    /// What `ssh` is given as its destination: a `Host` of the user's SSH config (`devbox`) or
    /// `user@host`.
    public let sshTarget: String
    /// An absolute path on the remote host; nil reads the remote engine's own default.
    public let remoteDataDir: String?
    /// An absolute path to the `ravine` binary on the remote host; nil runs bare `ravine`.
    public let remoteRavinePath: String?

    public init(sshTarget: String, remoteDataDir: String? = nil, remoteRavinePath: String? = nil) {
        self.sshTarget = sshTarget
        self.remoteDataDir = remoteDataDir
        self.remoteRavinePath = remoteRavinePath
    }

    /// Longest destination taken, in bytes.
    public static let targetMax = 255

    /// What `ssh` is given to reach a host (`engine/src/io/hosts.zig` `validSshTarget`): `host` or
    /// `user@host`, 1 to 255 bytes total, each part non-empty, not starting with `-` or `.`, and
    /// holding only ASCII letters, digits, `.`, `_` and `-` (no `:`, space, quote or wildcard).
    public static func validTarget(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty, bytes.count <= targetMax else { return false }
        let at = UInt8(ascii: "@")
        let dash = UInt8(ascii: "-")
        let dot = UInt8(ascii: ".")
        let parts = bytes.split(separator: at, omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        return parts.allSatisfy { part in
            guard let first = part.first, first != dash, first != dot else { return false }
            return part.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
                    || b == dot || b == UInt8(ascii: "_") || b == dash
            }
        }
    }

    /// The data directory (or binary path) on a remote host (`engine/src/io/hosts.zig`
    /// `validRemoteData`): 2 to 512 bytes, starts with `/`, no trailing `/`, each segment
    /// non-empty, not `.` or `..`, not starting with `-`, and holding only ASCII `[A-Za-z0-9._-]`.
    public static func validRemoteDataDir(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard bytes.count >= 2, bytes.count <= 512,
              bytes.first == UInt8(ascii: "/"), bytes.last != UInt8(ascii: "/")
        else { return false }
        let slash = UInt8(ascii: "/")
        let dash = UInt8(ascii: "-")
        let dot = UInt8(ascii: ".")
        let underscore = UInt8(ascii: "_")
        for part in bytes.dropFirst().split(separator: slash, omittingEmptySubsequences: false) {
            guard let first = part.first, first != dash else { return false }
            if part.count == 1 && first == dot { return false }
            if part.count == 2 && first == dot && part[part.index(after: part.startIndex)] == dot { return false }
            let validChars = part.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
                    || b == dot || b == underscore || b == dash
            }
            if !validChars { return false }
        }
        return true
    }
}

/// The operating system a remote engine runs on, as the host reports it.
public enum RemotePlatform: String, Hashable, Sendable, Codable {
    case linux
    case mac
    case other
}

/// Opens connections to one remote host's engine. Each `open` is one new client, as a
/// `EngineSessionController.ClientFactory` makes one; `shutDown` ends whatever the transport keeps
/// running for its host.
public protocol RemoteHostTransport: AnyObject, Sendable {
    var endpoint: SSHEndpoint { get }
    /// What the host reported once reached; nil before.
    var remotePlatform: RemotePlatform? { get }
    func open() throws(RavineError) -> any RavineClientProtocol
    func shutDown()
    func updateRemoteRavinePath(_ path: String?)
}

public extension RemoteHostTransport {
    func updateRemoteRavinePath(_ path: String?) {}
}

/// Opens a client over the native Zig SSH stdio relay (`ravine_client_open_ssh`), using no
/// forwarded socket file or open port (`reaching-a-host`).
public enum RavineSSHNative {
    public typealias Open = @Sendable (SSHEndpoint) throws(RavineError) -> any RavineClientProtocol
    public static let open: Open = { (endpoint: SSHEndpoint) throws(RavineError) -> any RavineClientProtocol in
        LiveRavineClient(handle: try RavineClientHandle.openSSH(
            sshTarget: endpoint.sshTarget,
            remoteDataDir: endpoint.remoteDataDir,
            remoteRavinePath: endpoint.remoteRavinePath))
    }
}

/// Reaches a remote engine through `ssh`: each `open` runs one `ssh` whose standard input and output
/// carry the engine's protocol. No port or forwarded socket is opened on either side; the user's
/// SSH key authenticates.
public final class SSHRelayTransport: RemoteHostTransport, @unchecked Sendable {
    private let native: RavineSSHNative.Open
    private let sshPath: String

    // `lock` guards every stored property below it.
    private let lock = NSLock()
    private var currentEndpoint: SSHEndpoint
    private var probedPlatform: RemotePlatform?
    private var probedArch: String?

    public var endpoint: SSHEndpoint { lock.withLock { currentEndpoint } }

    public init(
        endpoint: SSHEndpoint, native: @escaping RavineSSHNative.Open = RavineSSHNative.open,
        sshPath: String = "/usr/bin/ssh"
    ) {
        self.currentEndpoint = endpoint
        self.native = native
        self.sshPath = sshPath
    }

    public func updateRemoteRavinePath(_ path: String?) {
        lock.withLock {
            currentEndpoint = SSHEndpoint(
                sshTarget: currentEndpoint.sshTarget,
                remoteDataDir: currentEndpoint.remoteDataDir,
                remoteRavinePath: path)
        }
    }

    public var remotePlatform: RemotePlatform? {
        lock.withLock { probedPlatform }
    }

    public var remoteArch: String? {
        lock.withLock { probedArch }
    }

    /// Opens one client, and asks the host for its platform once per transport.
    public func open() throws(RavineError) -> any RavineClientProtocol {
        let ep = endpoint
        guard SSHEndpoint.validTarget(ep.sshTarget) else {
            throw .failed(.invalidArgument, message: "ssh target")
        }
        if let dir = ep.remoteDataDir, !SSHEndpoint.validRemoteDataDir(dir) {
            throw .failed(.invalidArgument, message: "remote data dir")
        }
        if let path = ep.remoteRavinePath, !SSHEndpoint.validRemoteDataDir(path) {
            throw .failed(.invalidArgument, message: "remote ravine path")
        }
        let client = try native(ep)
        if remotePlatform == nil,
           let answer = try? probeHostPlatform(sshTarget: ep.sshTarget, sshPath: sshPath),
           let platform = answer.platform {
            lock.withLock {
                probedPlatform = platform
                probedArch = answer.arch
            }
        }
        return client
    }

    /// Nothing outlives a client here: closing the client ends its `ssh`.
    public func shutDown() {}
}
