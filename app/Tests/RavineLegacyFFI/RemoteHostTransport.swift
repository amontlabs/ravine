import Foundation
import RavineClient

/// Opens connections to one remote host's engine. Each `open` is one new client, as a
/// `EngineSessionController.ClientFactory` makes one; `shutDown` ends whatever the transport keeps
/// running for its host.
public protocol RemoteHostTransport: AnyObject, Sendable {
    var endpoint: SSHEndpoint { get }
    /// What the host reported once reached; nil before.
    var remotePlatform: RemotePlatform? { get }
    func open() throws(RavineError) -> any RavineClientProtocol
    func shutDown()
    /// Reaches the host at `endpoint` from the next `open` on.
    func updateEndpoint(_ endpoint: SSHEndpoint)
}

public extension RemoteHostTransport {
    func updateEndpoint(_ endpoint: SSHEndpoint) {}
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

    public func updateEndpoint(_ endpoint: SSHEndpoint) {
        lock.withLock { currentEndpoint = endpoint }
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
