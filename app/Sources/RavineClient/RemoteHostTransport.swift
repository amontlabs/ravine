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
    public static let open: Open? = { (endpoint: SSHEndpoint) throws(RavineError) -> any RavineClientProtocol in
        LiveRavineClient(handle: try RavineClientHandle.openSSH(
            sshTarget: endpoint.sshTarget,
            remoteDataDir: endpoint.remoteDataDir,
            remoteRavinePath: endpoint.remoteRavinePath))
    }
}

/// The `ssh` invocations a relay makes, built apart from running them so they can be checked.
public enum SSHRelayCommand {
    /// Options every invocation gets: never a prompt (the user's key authenticates), a bounded
    /// connect, a dead link noticed within seconds, and no forward of agent or X11.
    static let commonOptions = [
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=5",
        "-o", "ServerAliveInterval=5",
        "-o", "ServerAliveCountMax=3",
        "-o", "ForwardAgent=no",
        "-o", "ForwardX11=no",
    ]

    /// Reports the remote system and the remote engine's default data directory, as
    /// `ravine-engine` finds it (`engine/src/io/default_data.zig`), one per line. Run by `sh` so
    /// a login shell of another family reads it the same.
    static let probeScript =
        #"sh -c 'p=$(uname -s); if [ -n "$RAVINE_DATA" ]; then d=$RAVINE_DATA; elif [ "$p" = Darwin ]; then d="$HOME/Library/Application Support/Ravine"; else d="${XDG_DATA_HOME:-$HOME/.local/share}/ravine"; fi; printf "%s\n%s\n" "$p" "$d"'"#

    public static func probeArguments(target: String) -> [String] {
        commonOptions + ["-T", "--", target, probeScript]
    }

    /// Forwards `localSocket` to the remote engine's socket and runs nothing else.
    public static func relayArguments(target: String, localSocket: String, remoteSocket: String) -> [String] {
        commonOptions + [
            "-o", "ExitOnForwardFailure=yes",
            "-o", "StreamLocalBindUnlink=yes",
            "-o", "StreamLocalBindMask=0177",
            "-N", "-T",
            "-L", "\(localSocket):\(remoteSocket)",
            "--", target,
        ]
    }

    /// The probe's answer: the remote system and the data directory, or nil when it is not two
    /// lines whose second is a path a relay can name. Allows spaces in macOS's default
    /// `Application Support` path while still forbidding `:`, control bytes, and relative segments.
    public static func parseProbe(_ output: String) -> (platform: RemotePlatform, dataDir: String)? {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.count == 2, validProbeDataDir(lines[1]) else { return nil }
        let platform: RemotePlatform = switch lines[0] {
        case "Linux": .linux
        case "Darwin": .mac
        default: .other
        }
        return (platform, lines[1])
    }

    private static func validProbeDataDir(_ s: String) -> Bool {
        guard s.utf8.count >= 2, s.utf8.count <= 512, s.hasPrefix("/"), !s.hasSuffix("/") else { return false }
        if s.unicodeScalars.contains(where: { $0 == ":" || $0.value < 0x20 || $0.value == 0x7F }) { return false }
        return s.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// The longest Unix socket path, in bytes, as `sockaddr_un` holds it.
    public static let socketPathMax = 103
}

/// Reaches a remote engine through `ssh`: one `ssh -N -L` per host forwards a socket under
/// `relayDirectory` (`<relay>/run/engine.sock`) to the remote engine's own socket, and each `open`
/// connects `libravine_client` to it as to a local engine. No port is opened on either side; the
/// user's SSH key authenticates. When `RavineSSHNative.open` exists it is used instead.
public final class SSHRelayTransport: RemoteHostTransport, @unchecked Sendable {
    public let relayDirectory: String
    private let native: RavineSSHNative.Open?
    private let sshPath: String
    private let connectLimit: Duration

    // `lock` guards every stored property below it.
    private let lock = NSLock()
    private var currentEndpoint: SSHEndpoint
    private var process: Process?
    private var probed: (platform: RemotePlatform, dataDir: String)?
    private var probedArch: String?
    private var stopped = false

    public var endpoint: SSHEndpoint { lock.withLock { currentEndpoint } }

    public init(
        endpoint: SSHEndpoint, relayDirectory: String, native: RavineSSHNative.Open? = RavineSSHNative.open,
        sshPath: String = "/usr/bin/ssh", connectLimit: Duration = .seconds(8)
    ) {
        self.currentEndpoint = endpoint
        self.relayDirectory = relayDirectory
        self.native = native
        self.sshPath = sshPath
        self.connectLimit = connectLimit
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
        lock.withLock { probed?.platform }
    }

    public var remoteArch: String? {
        lock.withLock { probedArch }
    }

    var localSocket: String { (relayDirectory as NSString).appendingPathComponent("run/engine.sock") }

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
        if let native {
            let client = try native(ep)
            if lock.withLock({ probed == nil }) {
                if let answer = try? probeHostPlatform(sshTarget: ep.sshTarget, sshPath: sshPath),
                   let platform = answer.platform {
                    lock.withLock {
                        probed = (platform, ep.remoteDataDir ?? "")
                        probedArch = answer.arch
                    }
                }
            }
            return client
        }
        guard localSocket.utf8.count <= SSHRelayCommand.socketPathMax else {
            throw .failed(.invalidArgument, message: "relay socket path too long")
        }
        try ensureRelay(ep)
        return try LiveRavineClient.open(dataDirectory: relayDirectory)
    }

    public func shutDown() {
        let running = lock.withLock { () -> Process? in
            stopped = true
            defer { process = nil }
            return process
        }
        if let running, running.isRunning { running.terminate() }
        try? FileManager.default.removeItem(atPath: localSocket)
    }

    /// Starts the host's `ssh -L` unless one runs, and waits until its socket is there.
    private func ensureRelay(_ ep: SSHEndpoint) throws(RavineError) {
        if lock.withLock({ stopped }) { throw .failed(.engineUnreachable, message: "relay stopped") }
        if let running = lock.withLock({ process }), running.isRunning,
           FileManager.default.fileExists(atPath: localSocket) {
            return
        }
        let remoteDir = try remoteDataDir(ep)
        let remoteSocket = (remoteDir as NSString).appendingPathComponent("run/engine.sock")
        let runDir = (relayDirectory as NSString).appendingPathComponent("run")
        do {
            try FileManager.default.createDirectory(
                atPath: runDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw .failed(.writeFailed, message: "relay directory")
        }
        try? FileManager.default.removeItem(atPath: localSocket)

        let relay = Process()
        relay.executableURL = URL(fileURLWithPath: sshPath)
        relay.arguments = SSHRelayCommand.relayArguments(
            target: ep.sshTarget, localSocket: localSocket, remoteSocket: remoteSocket)
        relay.standardInput = FileHandle.nullDevice
        relay.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        relay.standardError = errors
        do { try relay.run() } catch { throw .failed(.engineUnreachable, message: "ssh did not start") }
        let stoppedNow: Bool = lock.withLock {
            if stopped { return true }
            if let old = process, old.isRunning { old.terminate() }
            process = relay
            return false
        }
        if stoppedNow {
            if relay.isRunning { relay.terminate() }
            try? FileManager.default.removeItem(atPath: localSocket)
            throw .failed(.engineUnreachable, message: "relay stopped")
        }

        let clock = ContinuousClock()
        let deadline = clock.now + connectLimit
        while clock.now < deadline {
            if lock.withLock({ stopped }) {
                if relay.isRunning { relay.terminate() }
                lock.withLock { if process === relay { process = nil } }
                try? FileManager.default.removeItem(atPath: localSocket)
                throw .failed(.engineUnreachable, message: "relay stopped")
            }
            if FileManager.default.fileExists(atPath: localSocket) { return }
            if !relay.isRunning { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if relay.isRunning { relay.terminate() }
        lock.withLock { if process === relay { process = nil } }
        let said = String(decoding: errors.fileHandleForReading.availableDataNonBlocking(), as: UTF8.self)
        let last = said.split(separator: "\n").last.map(String.init) ?? "no answer"
        throw .failed(.engineUnreachable, message: "ssh \(ep.sshTarget): \(last)")
    }

    /// The remote data directory: the one given, else the remote engine's default, which the
    /// probe also learns the remote system with. The probe runs once per transport.
    private func remoteDataDir(_ ep: SSHEndpoint) throws(RavineError) -> String {
        if let cached = lock.withLock({ probed }) { return ep.remoteDataDir ?? cached.dataDir }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: sshPath)
        probe.arguments = SSHRelayCommand.probeArguments(target: ep.sshTarget)
        probe.standardInput = FileHandle.nullDevice
        let out = Pipe()
        probe.standardOutput = out
        probe.standardError = FileHandle.nullDevice
        do { try probe.run() } catch { throw .failed(.engineUnreachable, message: "ssh did not start") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        guard probe.terminationStatus == 0,
              let answer = SSHRelayCommand.parseProbe(String(decoding: data, as: UTF8.self))
        else {
            throw .failed(.engineUnreachable, message: "ssh \(ep.sshTarget): unreachable")
        }
        lock.withLock { probed = answer }
        return ep.remoteDataDir ?? answer.dataDir
    }
}

extension FileHandle {
    /// What is in the pipe now, without waiting for its writer to close it.
    fileprivate func availableDataNonBlocking() -> Data {
        let fd = fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            result.append(contentsOf: buffer[0..<n])
        }
        return result
    }
}
