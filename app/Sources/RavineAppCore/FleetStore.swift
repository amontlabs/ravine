import Dispatch
import Foundation
import Observation
import RavineClient

/// Dedicated concurrent queue for blocking `FleetStore` I/O (SSH probes, server installs/uninstalls,
/// and per-host SSH config sync/drop). Blocking C FFI / subprocess calls must never run on Swift's
/// bounded cooperative thread pool, and this queue is separate from `CallQueue`'s `clientIO` queue
/// so stalled remote SSH probes cannot starve live engine RPCs.
private let fleetIO = DispatchQueue(label: "dev.ravine.fleet-io", qos: .utility, attributes: .concurrent)

/// Whether a host's engine is reached, as the app shows it beside the host.
public enum HostReachability: Equatable, Sendable {
    case live
    case connecting
    /// Server is being updated in place to match this Mac's release.
    case updating(from: String?, to: String)
    /// Server speaks a breaking newer protocol than this Mac app.
    case updateMacApp(localVersion: String, remoteVersion: String?)
    /// Not reached; `lastSeenNs` is when it last was, if ever.
    case offline(lastSeenNs: Int64?)

    public var isLive: Bool { self == .live }

    /// The host's badge: `Live`, `Connecting`, `Updating…`, `Update Mac app`,
    /// or `Offline · last seen 14:32`.
    public func badge(timeZone: TimeZone = .current) -> String {
        switch self {
        case .live: return "Live"
        case .connecting: return "Connecting"
        case .updating: return "Updating…"
        case .updateMacApp: return "Update Mac app"
        case .offline(nil): return "Offline"
        case .offline(let ns?):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let date = Date(timeIntervalSince1970: TimeInterval(ns) / 1_000_000_000)
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            return String(format: "Offline · last seen %02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        }
    }

    init(_ state: ConnectionState, lastSeenNs: Int64?) {
        switch state {
        case .live: self = .live
        case .syncing, .resyncing: self = .connecting
        // No connection made or failed yet: the first one is under way.
        case .disconnected(nil): self = .connecting
        case .disconnected: self = .offline(lastSeenNs: lastSeenNs)
        }
    }
}

/// How a remote server's Ravine release stands relative to this Mac app.
public enum ServerVersionState: Equatable, Sendable {
    case same
    case updating(from: String?, to: String)
    case newer(remoteVersion: String?)
}

/// Where the Add server flow stands (`server-set-up-from-add-server`).
public enum AddServerStage: Equatable, Sendable {
    case target
    case checking(target: String)
    case planReady(ServerCheckResult)
    case planRoot(ServerCheckResult)
    case planInstalled(ServerCheckResult)
    case versionMismatch(ServerCheckResult)
    case serverNewer(ServerCheckResult)
    case unsupportedPlatform(os: String, arch: String)
    case unreachable(target: String)
    case sending(ServerInstallProgress)
    case failHash(file: String)
    case failStart(journalCommand: String)
    case failInstall(title: String, detail: String)
    case live(serverName: String)
}

/// A computer of one host.
public struct FleetComputerRef: Hashable, Sendable {
    public let host: HostID
    public let computer: UInt64

    public init(host: HostID, computer: UInt64) {
        self.host = host
        self.computer = computer
    }
}

/// One computer as the host list shows it: its bare name, and the name `ravine` and SSH know it by.
public struct FleetComputerRow: Identifiable, Equatable, Sendable {
    public let ref: FleetComputerRef
    public let name: String
    /// `api` on this Mac, `api.devbox` on host `devbox`.
    public let qualifiedName: String
    public let state: ComputerState
    public let waitingAsks: Int
    /// False while its host is not reached: what is shown is the last state seen.
    public let actionsEnabled: Bool

    public var id: FleetComputerRef { ref }
}

/// One host and its computers, as the host list shows them. A host not reached is listed with
/// the computers last seen on it, never left out.
public struct FleetHostGroup: Identifiable, Equatable, Sendable {
    public let host: HostID
    public let sshTarget: String?
    public let reachability: HostReachability
    public let computers: [FleetComputerRow]

    public var id: HostID { host }
    public var displayName: String { host.displayName }
    public var actionsEnabled: Bool { reachability.isLive }
}

/// A held line of a computer's ask, with the host whose engine holds it.
public struct FleetAsk: Identifiable, Hashable, Sendable {
    public let host: HostID
    public let computerName: String
    public let line: AskLineRow

    public var qualifiedComputerName: String { host.qualifiedName(computerName) }
    public var id: String { "\(host.displayName)/\(line.computer)/\(line.fingerprint)/\(line.line)" }
}

/// What became of an action sent to one host.
public enum FleetSubmission: Equatable, Sendable {
    case submitted(HostID, Submission)
    /// The host is not reached: nothing was sent.
    case hostUnreachable(HostID)
    case unknownHost(HostID)
}

/// The SSH details shown and copied on this Mac for one computer of any host.
/// Never carries a command string produced by a remote engine.
public struct FleetSshDetails: Equatable, Sendable {
    public let alias: String
    public let user: String
    public let configText: String
    public let command: String
    public let installed: Bool
}

/// Every host the app follows: this Mac and each registered remote host, one independent
/// `RavineStore` and engine connection each (`multi-host-fleet`). Nothing is shared between
/// hosts: no fork, budget or secret crosses from one to another. The fleet only puts their
/// states side by side, tagged with their host, and sends each action to its host's store.
@MainActor
@Observable
public final class FleetStore {
    public typealias TransportFactory = @Sendable (HostEntry) -> any RemoteHostTransport
    public typealias StoreFactory = @MainActor (HostEntry, any RemoteHostTransport) -> RavineStore
    public typealias SshIncludeReader = @Sendable () -> LocalSshIncludeState
    public typealias CliLinkReader = @Sendable () -> LocalCliLinkState
    public typealias HostSshSyncer = @Sendable (_ hostName: String) -> HostSshSyncResult
    public typealias HostSshDropper = @Sendable (_ hostName: String) -> HostSshDropResult
    public typealias ServerChecker = @Sendable (
        _ sshTarget: String,
        _ remoteDataDir: String?,
        _ localVersion: String
    ) throws(RavineError) -> ServerCheckResult
    public typealias ServerInstaller = @Sendable (
        _ sshTarget: String,
        _ remoteDataDir: String?,
        _ version: String,
        _ bundleDirectory: String,
        _ onProgress: @escaping @Sendable (ServerInstallProgress) -> Void
    ) throws(RavineError) -> ServerInstallResult
    public typealias ServerUninstaller = @Sendable (
        _ sshTarget: String,
        _ remoteDataDir: String?
    ) throws(RavineError) -> ServerUninstallResult
    public typealias BundleDirectoryProvider = @Sendable () -> URL?

    private nonisolated static let linuxPayloadFiles = [
        "ravine",
        "ravine-engine",
        "ravine-helper",
        "libkrun.so",
        "gvproxy",
        "vmlinux",
    ]

    public let local: RavineStore
    /// This Mac app's Ravine release version.
    public private(set) var localVersion: String
    /// The registered remote hosts, by name.
    public private(set) var remoteHosts: [HostEntry] = []
    private var remoteStores: [String: RavineStore] = [:]
    public private(set) var selectedHost: HostID = .local
    /// When each host was last reached, kept in `hosts.json` for remote hosts.
    public private(set) var lastSeenNs: [HostID: Int64] = [:]
    /// Observed remote platforms so views re-render as soon as a host reports its OS.
    public private(set) var observedPlatforms: [HostID: RemotePlatform] = [:]
    /// Observed Ravine versions of remote servers.
    public private(set) var remoteVersions: [HostID: String] = [:]
    /// Version/update status per remote server.
    public private(set) var serverUpdateState: [HostID: ServerVersionState] = [:]
    /// The last failure to read or write `hosts.json`.
    public private(set) var registryError: HostRegistryError?
    /// Last SSH sync error per remote host (such as AliasCollision or unreadable user SSH config).
    public private(set) var sshSyncErrors: [HostID: String] = [:]
    /// Whether this Mac's `~/.ssh/config` includes Ravine's local and remote SSH entry files.
    public private(set) var localSshInclude: LocalSshIncludeState
    /// Where the `ravine` command symlink stands on this Mac's `PATH`.
    public private(set) var cliLinkState: LocalCliLinkState
    /// Last failure when updating local SSH include or CLI link state on this Mac.
    public private(set) var localSetupError: String?
    /// Current stage of the Add server flow.
    public private(set) var addServerStage: AddServerStage = .target
    /// Validation or setup failure message for the Add server flow.
    public private(set) var addServerError: String?
    /// Persisted Add server wizard draft fields, cleared by `resetAddServer()`.
    public var addServerTarget: String = ""
    public var addServerName: String = ""
    public var addServerDataDir: String = ""
    public var addServerShowOptions: Bool = false
    /// Most recent server check result kept for retries (e.g. after SHA-256 mismatch) and copy.
    public private(set) var addServerLastCheck: ServerCheckResult?
    /// True while an Add server submission (adding or installing) is in flight.
    public private(set) var addServerSubmitting: Bool = false

    private typealias SshIncludeOp = @Sendable () -> Result<LocalSshIncludeState, RavineError>
    private typealias CliLinkOp = @Sendable () -> Result<LocalCliLinkState, RavineError>

    @ObservationIgnored private var transports: [String: any RemoteHostTransport] = [:]
    @ObservationIgnored private let registry: HostRegistry?
    @ObservationIgnored private let transportFactory: TransportFactory
    @ObservationIgnored private let storeFactory: StoreFactory
    @ObservationIgnored private let sshIncludeReaderOp: SshIncludeOp
    @ObservationIgnored private let sshIncludeInstallerOp: SshIncludeOp
    @ObservationIgnored private let sshIncludeUninstallerOp: SshIncludeOp
    @ObservationIgnored private let cliLinkReaderOp: CliLinkOp
    @ObservationIgnored private let cliLinkInstallerOp: CliLinkOp
    @ObservationIgnored private let cliLinkRemoverOp: CliLinkOp
    @ObservationIgnored private let hostSshSyncer: HostSshSyncer?
    @ObservationIgnored private let hostSshDropper: HostSshDropper?
    @ObservationIgnored private let serverChecker: ServerChecker
    @ObservationIgnored private let serverInstaller: ServerInstaller
    @ObservationIgnored private let serverUninstaller: ServerUninstaller
    @ObservationIgnored private let bundleDirectoryProvider: BundleDirectoryProvider
    @ObservationIgnored private let hasCustomServerChecker: Bool
    @ObservationIgnored private let hasCustomServerInstaller: Bool
    @ObservationIgnored private let nowNs: @Sendable () -> Int64
    @ObservationIgnored private var started = false
    @ObservationIgnored private var syncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var syncDirty: Set<String> = []
    @ObservationIgnored private var updateTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var attemptedAutoUpdateVersions: [String: String] = [:]
    @ObservationIgnored private var probedNewerVersionHosts: Set<String> = []
    @ObservationIgnored private var versionProbeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var addServerGeneration: UInt64 = 0

    /// Resolves the current user's home directory, falling back to `NSHomeDirectory()` when
    /// `HOME` is absent or empty (e.g. Finder-launched app bundles).
    public nonisolated static func resolvedHomeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
    }

    /// Path of the `ravine` binary inside `Ravine.app` (`Contents/Helpers/ravine`).
    public static func defaultAppRavinePath(bundle: Bundle = .main) -> String {
        bundle.bundleURL.appendingPathComponent("Contents/Helpers/ravine").path
    }

    /// Path of the `ravine` binary written into managed SSH ProxyCommand entries.
    public static func defaultRavineProgramPath() -> String {
        let bundled = defaultAppRavinePath()
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        let homeBin = (resolvedHomeDirectory() as NSString).appendingPathComponent(".local/bin/ravine")
        if FileManager.default.isExecutableFile(atPath: homeBin) { return homeBin }
        return "/usr/local/bin/ravine"
    }

    /// Locates the directory holding all 6 bundled Linux x86_64 server payload files, if present.
    public nonisolated static func defaultLinuxBundleDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main
    ) -> URL? {
        var candidates: [URL] = []
        if let envDir = environment["RAVINE_LINUX_BUNDLE_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: envDir, isDirectory: true))
        }
        if let resourceDir = bundle.resourceURL {
            candidates.append(resourceDir.appendingPathComponent("linux_x86_64", isDirectory: true))
        }
        let fm = FileManager.default
        for dir in candidates {
            let allPresent = linuxPayloadFiles.allSatisfy { file in
                fm.fileExists(atPath: dir.appendingPathComponent(file).path)
            }
            if allPresent { return dir }
        }
        return nil
    }

    /// Locates the directory holding all 6 bundled Linux x86_64 server payload files, if present.
    public func defaultLinuxBundleDirectory() -> URL? {
        bundleDirectoryProvider()
    }

    private nonisolated static func defaultServerChecker(
        target: String,
        remoteDataDir: String?,
        version: String
    ) throws(RavineError) -> ServerCheckResult {
        try checkServer(sshTarget: target, remoteDataDir: remoteDataDir, localVersion: version)
    }

    private nonisolated static func defaultServerInstaller(
        target: String,
        remoteDataDir: String?,
        version: String,
        bundleDir: String,
        onProgress: @escaping @Sendable (ServerInstallProgress) -> Void
    ) throws(RavineError) -> ServerInstallResult {
        try installServer(
            sshTarget: target,
            remoteDataDir: remoteDataDir,
            version: version,
            bundleDirectory: bundleDir,
            onProgress: onProgress)
    }

    private nonisolated static func defaultServerUninstaller(
        target: String,
        remoteDataDir: String?
    ) throws(RavineError) -> ServerUninstallResult {
        try uninstallServer(sshTarget: target, remoteDataDir: remoteDataDir)
    }

    private static func stripBuildSuffix(_ version: String) -> String {
        String(version.split(separator: "+", maxSplits: 1).first ?? Substring(version))
    }

    private static func resolveLocalVersion(override: String?) -> String {
        if let override, !override.isEmpty { return override }
        if let version = try? readRavineVersionInfo().version, !version.isEmpty {
            return stripBuildSuffix(version)
        }
        if Bundle.main.bundleIdentifier?.hasPrefix("com.amontlabs.ravine") == true,
           let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
           !bundleVersion.isEmpty
        {
            return stripBuildSuffix(bundleVersion)
        }
        return "0.0.0"
    }

    public init(
        local: RavineStore,
        registry: HostRegistry?,
        transportFactory: @escaping TransportFactory,
        storeFactory: @escaping StoreFactory = FleetStore.defaultStore,
        dataDirectory: String? = nil,
        userSshConfig: String? = nil,
        sshIncludeReader: SshIncludeReader? = nil,
        sshIncludeInstaller: SshIncludeReader? = nil,
        sshIncludeUninstaller: SshIncludeReader? = nil,
        cliLinkReader: CliLinkReader? = nil,
        cliLinkInstaller: CliLinkReader? = nil,
        cliLinkRemover: CliLinkReader? = nil,
        hostSshSyncer: HostSshSyncer? = nil,
        hostSshDropper: HostSshDropper? = nil,
        serverChecker: ServerChecker? = nil,
        serverInstaller: ServerInstaller? = nil,
        serverUninstaller: ServerUninstaller? = nil,
        bundleDirectoryProvider: BundleDirectoryProvider? = nil,
        ravineProgramPath: String? = nil,
        localVersion: String? = nil,
        nowNs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000_000_000) }
    ) {
        self.local = local
        self.localVersion = Self.resolveLocalVersion(override: localVersion)
        self.registry = registry
        self.transportFactory = transportFactory
        self.storeFactory = storeFactory
        let resolvedData = dataDirectory ?? registry?.fileURL.deletingLastPathComponent().path
        let resolvedHome = Self.resolvedHomeDirectory()
        let resolvedUserSshConfig = userSshConfig
            ?? (resolvedHome as NSString).appendingPathComponent(".ssh/config")
        let ravinePath = ravineProgramPath ?? Self.defaultRavineProgramPath()
        let appRavinePath = ravineProgramPath ?? Self.defaultAppRavinePath()

        let sshReaderOp: SshIncludeOp
        if let sshIncludeReader {
            sshReaderOp = { .success(sshIncludeReader()) }
        } else if let dataDirectory {
            sshReaderOp = {
                do throws(RavineError) {
                    return .success(try readLocalSshIncludeState(
                        dataDirectory: dataDirectory,
                        userSshConfig: resolvedUserSshConfig))
                } catch {
                    return .failure(error)
                }
            }
        } else {
            let fallbackData = resolvedData ?? ""
            sshReaderOp = { .success(.installed(dataDirectory: fallbackData)) }
        }
        self.sshIncludeReaderOp = sshReaderOp

        let initialSshResult = sshReaderOp()
        var initialSetupError: String?
        switch initialSshResult {
        case .success(let state):
            self.localSshInclude = state
        case .failure(let error):
            self.localSshInclude = .absent(dataDirectory: resolvedData ?? "")
            initialSetupError = error.userMessage
        }

        if let sshIncludeInstaller {
            self.sshIncludeInstallerOp = { .success(sshIncludeInstaller()) }
        } else if let dataDirectory {
            self.sshIncludeInstallerOp = {
                do throws(RavineError) {
                    return .success(try installLocalSshInclude(
                        dataDirectory: dataDirectory,
                        userSshConfig: resolvedUserSshConfig))
                } catch {
                    return .failure(error)
                }
            }
        } else {
            let fallbackData = resolvedData ?? ""
            self.sshIncludeInstallerOp = { .success(.installed(dataDirectory: fallbackData)) }
        }

        if let sshIncludeUninstaller {
            self.sshIncludeUninstallerOp = { .success(sshIncludeUninstaller()) }
        } else if let dataDirectory {
            self.sshIncludeUninstallerOp = {
                do throws(RavineError) {
                    return .success(try uninstallLocalSshInclude(
                        dataDirectory: dataDirectory,
                        userSshConfig: resolvedUserSshConfig))
                } catch {
                    return .failure(error)
                }
            }
        } else {
            let fallbackData = resolvedData ?? ""
            self.sshIncludeUninstallerOp = { .success(.absent(dataDirectory: fallbackData)) }
        }

        let fallbackCliState = LocalCliLinkState(
            status: .absent,
            linkPath: "/opt/homebrew/bin/ravine",
            targetPath: nil,
            dirOnPath: false)
        let cliReaderOp: CliLinkOp
        if let cliLinkReader {
            cliReaderOp = { .success(cliLinkReader()) }
        } else {
            cliReaderOp = {
                do throws(RavineError) {
                    return .success(try RavineClient.readCliLinkState(
                        appRavinePath: appRavinePath,
                        homeDir: resolvedHome))
                } catch {
                    return .failure(error)
                }
            }
        }
        self.cliLinkReaderOp = cliReaderOp
        switch cliReaderOp() {
        case .success(let state):
            self.cliLinkState = state
        case .failure(let error):
            self.cliLinkState = fallbackCliState
            if initialSetupError == nil { initialSetupError = error.userMessage }
        }

        if let cliLinkInstaller {
            self.cliLinkInstallerOp = { .success(cliLinkInstaller()) }
        } else {
            self.cliLinkInstallerOp = {
                do throws(RavineError) {
                    return .success(try RavineClient.installCliLink(
                        appRavinePath: appRavinePath,
                        homeDir: resolvedHome))
                } catch {
                    return .failure(error)
                }
            }
        }

        if let cliLinkRemover {
            self.cliLinkRemoverOp = { .success(cliLinkRemover()) }
        } else {
            self.cliLinkRemoverOp = {
                do throws(RavineError) {
                    return .success(try RavineClient.removeCliLink(
                        appRavinePath: appRavinePath,
                        homeDir: resolvedHome))
                } catch {
                    return .failure(error)
                }
            }
        }
        self.localSetupError = initialSetupError

        // Sync spawns SSH to the remote host, so enable the default live syncer only when an
        // explicit dataDirectory was given (the app and integration tests) or a syncer was passed.
        if let hostSshSyncer {
            self.hostSshSyncer = hostSshSyncer
        } else if let dataDirectory {
            self.hostSshSyncer = { hostName in
                do {
                    return try syncHostSsh(
                        dataDirectory: dataDirectory,
                        hostName: hostName,
                        ravinePath: ravinePath,
                        userSshConfig: resolvedUserSshConfig)
                } catch let error as RavineError {
                    return HostSshSyncResult(ok: false, error: "sync_failed", message: error.userMessage)
                } catch {
                    return HostSshSyncResult(ok: false, error: "sync_failed", message: error.localizedDescription)
                }
            }
        } else {
            self.hostSshSyncer = nil
        }
        // Drop is purely local filesystem work (forgetting ssh/remote/<host> and rewriting
        // remote.conf), so run it whenever the data directory is known.
        if let hostSshDropper {
            self.hostSshDropper = hostSshDropper
        } else if let resolvedData {
            self.hostSshDropper = { hostName in
                do {
                    return try dropHostSsh(
                        dataDirectory: resolvedData,
                        hostName: hostName,
                        ravinePath: ravinePath,
                        userSshConfig: resolvedUserSshConfig)
                } catch let error as RavineError {
                    return HostSshDropResult(ok: false, error: "drop_failed", message: error.userMessage)
                } catch {
                    return HostSshDropResult(ok: false, error: "drop_failed", message: error.localizedDescription)
                }
            }
        } else {
            self.hostSshDropper = nil
        }

        self.hasCustomServerChecker = serverChecker != nil
        self.hasCustomServerInstaller = serverInstaller != nil
        if let serverChecker {
            self.serverChecker = serverChecker
        } else {
            self.serverChecker = FleetStore.defaultServerChecker
        }
        if let serverInstaller {
            self.serverInstaller = serverInstaller
        } else {
            self.serverInstaller = FleetStore.defaultServerInstaller
        }
        if let serverUninstaller {
            self.serverUninstaller = serverUninstaller
        } else {
            self.serverUninstaller = FleetStore.defaultServerUninstaller
        }
        if let bundleDirectoryProvider {
            self.bundleDirectoryProvider = bundleDirectoryProvider
        } else {
            self.bundleDirectoryProvider = { FleetStore.defaultLinuxBundleDirectory() }
        }

        self.nowNs = nowNs
        observe(local, as: .local)
        if let registry {
            do {
                for entry in try registry.load() { attach(entry) }
            } catch {
                registryError = error
            }
        }
    }

    /// The transport each registered host gets in the app: an SSH relay whose socket is under
    /// `{data}/r/<host>`, short enough for a Unix socket's path.
    public static func sshTransports(dataDirectory: String) -> TransportFactory {
        { entry in
            SSHRelayTransport(
                endpoint: entry.endpoint,
                relayDirectory: (dataDirectory as NSString).appendingPathComponent("r/\(entry.name)"))
        }
    }

    /// A store of its own for a remote host: no tracer (the trace follows this Mac's store) and no
    /// base image status, which is read from this Mac's data directory.
    public static func defaultStore(_ entry: HostEntry, _ transport: any RemoteHostTransport) -> RavineStore {
        RavineStore(
            clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try transport.open() },
            defaults: .standard, peerTabOrderKey: "ravine.peerTabOrder.\(entry.name)")
    }

    // -----------------------------------------------------------------------------------------
    // Hosts
    // -----------------------------------------------------------------------------------------

    /// This Mac, then each remote host by name.
    public var hosts: [HostID] { [.local] + remoteHosts.map(\.id) }

    public func store(for host: HostID) -> RavineStore? {
        switch host {
        case .local: local
        case .remote(let name): remoteStores[name]
        }
    }

    /// The store of the host selected: every screen of a computer reads and acts on it.
    public var selectedStore: RavineStore { store(for: selectedHost) ?? local }

    public func entry(for host: HostID) -> HostEntry? {
        guard case .remote(let name) = host else { return nil }
        return remoteHosts.first { $0.name == name }
    }

    public func reachability(of host: HostID) -> HostReachability {
        if case .updating(let from, let to) = serverUpdateState[host] {
            return .updating(from: from, to: to)
        }
        guard let store = store(for: host) else { return .offline(lastSeenNs: nil) }
        if case .disconnected(let error) = store.connectionState {
            if let error, Self.isVersionUnsupportedError(error) {
                let remote = remoteVersions[host].flatMap { $0 != localVersion ? $0 : nil }
                return .updateMacApp(localVersion: localVersion, remoteVersion: remote)
            }
            if case .newer(let remoteVersion) = serverUpdateState[host] {
                let remote = remoteVersion.flatMap { $0 != localVersion ? $0 : nil }
                return .updateMacApp(localVersion: localVersion, remoteVersion: remote)
            }
        }
        return HostReachability(store.connectionState, lastSeenNs: lastSeenNs[host] ?? entry(for: host)?.lastSeenNs)
    }

    private static func isVersionUnsupportedError(_ error: RavineError) -> Bool {
        switch error {
        case .failed(.versionUnsupported, _), .unsupportedVersion: true
        default: false
        }
    }

    /// Whether an action may be sent to `host` now.
    public func canAct(on host: HostID) -> Bool { reachability(of: host).isLive }

    /// The system the host runs, once it was reached (or cached in `hosts.json`).
    public func platform(of host: HostID) -> RemotePlatform? {
        switch host {
        case .local: .mac
        case .remote(let name): observedPlatforms[host] ?? transports[name]?.remotePlatform ?? entry(for: host)?.cachedPlatform
        }
    }

    /// Whether root on the host can read the secrets its engine keeps: on a remote Linux host,
    /// and on a remote host not reached yet, whose system is not known.
    public func secretsReadableByHostRoot(_ host: HostID) -> Bool {
        host.isRemote && platform(of: host) != .mac
    }

    /// The hosts a new computer can be set up on: empty while this Mac is the only one, so no
    /// choice is shown.
    public var newComputerHosts: [HostID] { remoteHosts.isEmpty ? [] : hosts }

    /// What grows a remote Linux host's XFS store (`fork-shares-disk-blocks-v3`): `ravine store
    /// grow` run on that host over SSH, with a terminal for its questions.
    public func storeGrowCommand(for host: HostID) -> String? {
        guard let entry = entry(for: host) else { return nil }
        return "ssh -t \(entry.sshTarget) ravine store grow"
    }

    /// Registers a remote host in `hosts.json` and starts following it.
    public func addHost(_ entry: HostEntry) throws(HostRegistryError) {
        try HostRegistry.validate(entry)
        if remoteHosts.contains(where: { $0.name == entry.name }) { throw .duplicate(entry.name) }
        var stamped = entry
        if let registry {
            let saved = try registry.add(entry, nowNs: nowNs())
            stamped = saved.first { $0.name == entry.name } ?? entry
        } else if stamped.addedAtNs == nil {
            stamped.addedAtNs = nowNs()
        }
        registryError = nil
        attach(stamped)
        if started { remoteStores[entry.name]?.start() }
    }

    /// Stops following a remote host, takes it out of `hosts.json`, and removes its kept SSH
    /// entries from `remote.conf`. Its engine and computers are left as they are.
    public func removeHost(_ name: String) async throws(HostRegistryError) {
        guard let index = remoteHosts.firstIndex(where: { $0.name == name }) else { throw .unknown(name) }
        if let registry { try registry.remove(name: name) }
        registryError = nil
        let host = HostID.remote(name)
        syncTasks.removeValue(forKey: name)?.cancel()
        syncDirty.remove(name)
        updateTasks.removeValue(forKey: name)?.cancel()
        attemptedAutoUpdateVersions.removeValue(forKey: name)
        versionProbeTasks.removeValue(forKey: name)?.cancel()
        probedNewerVersionHosts.remove(name)
        sshSyncErrors[host] = nil
        observedPlatforms[host] = nil
        remoteVersions[host] = nil
        serverUpdateState[host] = nil
        if selectedHost == host { selectedHost = .local }
        remoteHosts.remove(at: index)
        lastSeenNs[host] = nil
        let store = remoteStores.removeValue(forKey: name)
        let transport = transports.removeValue(forKey: name)
        if let dropper = hostSshDropper {
            _ = await Self.runBlockingIO { dropper(name) }
        }
        await store?.stop()
        transport?.shutDown()
    }

    /// Uninstalls Ravine's three user-owned paths on `name` over SSH (keeping its data folder),
    /// then removes it from `hosts.json` and drops its kept SSH entries when uninstall succeeds.
    public func uninstallAndRemoveHost(_ name: String) async throws -> ServerUninstallResult {
        guard let hostEntry = entry(for: .remote(name)) else { throw HostRegistryError.unknown(name) }
        let uninstaller = serverUninstaller
        let target = hostEntry.sshTarget
        let dataDir = hostEntry.remoteDataDir
        let result = try await Self.runBlockingIO { () throws(RavineError) -> ServerUninstallResult in
            try uninstaller(target, dataDir)
        }
        if result.outcome == .ok {
            try await removeHost(name)
        }
        return result
    }

    /// Runs synchronously blocking `FleetStore` I/O on `fleetIO` off Swift's cooperative thread
    /// pool and off `CallQueue`'s `clientIO` queue, resuming directly on the main actor.
    private static func runBlockingIO<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            fleetIO.async {
                continuation.resume(returning: work())
            }
        }
    }

    private static func runBlockingIO<T: Sendable>(
        _ work: @escaping @Sendable () throws(RavineError) -> T
    ) async throws(RavineError) -> T {
        let outcome: Result<T, RavineError> = await withCheckedContinuation { continuation in
            fleetIO.async {
                continuation.resume(returning: Result { () throws(RavineError) -> T in try work() })
            }
        }
        return try outcome.get()
    }

    private func attach(_ entry: HostEntry) {
        let transport = transportFactory(entry)
        let store = storeFactory(entry, transport)
        transports[entry.name] = transport
        remoteStores[entry.name] = store
        remoteHosts.append(entry)
        remoteHosts.sort { $0.name < $1.name }
        if let seen = entry.lastSeenNs { lastSeenNs[entry.id] = seen }
        if let cached = entry.cachedPlatform { observedPlatforms[entry.id] = cached }
        observe(store, as: entry.id)
    }

    private struct ComputerSyncKey: Equatable {
        let id: UInt64
        let name: String
        let state: ComputerState
    }

    /// Keeps when `host` was last reached, updates its observed platform, and schedules
    /// coalesced SSH entry syncs when a remote host connects or its computer list changes.
    private func observe(_ store: RavineStore, as host: HostID) {
        let previousConn = store.connectionObserver
        var wasLive = false
        var lastComputers: [ComputerSyncKey]? = nil

        store.connectionObserver = { [weak self] state in
            previousConn?(state)
            guard let self else { return }
            if state.isLive || wasLive {
                self.refreshPlatform(for: host)
                self.noteSeen(host)
            }
            if case .disconnected(let error) = state, let error, Self.isVersionUnsupportedError(error) {
                let alreadyNewer: String? = if case .newer(let probed) = self.serverUpdateState[host] {
                    probed.flatMap { $0 != self.localVersion ? $0 : nil }
                } else {
                    nil
                }
                if alreadyNewer == nil {
                    self.remoteVersions[host] = nil
                }
                self.serverUpdateState[host] = .newer(remoteVersion: alreadyNewer)
                if case .remote(let name) = host, alreadyNewer == nil {
                    self.scheduleNewerVersionProbeIfNeeded(for: name)
                }
            }
            if state.isLive, !wasLive, case .remote(let name) = host {
                self.probedNewerVersionHosts.remove(name)
                self.versionProbeTasks.removeValue(forKey: name)?.cancel()
                if case .newer = self.serverUpdateState[host] {
                    self.serverUpdateState[host] = .same
                }
                if let p = store.projection {
                    lastComputers = p.computers.map { ComputerSyncKey(id: $0.id, name: $0.name, state: $0.state) }
                }
                self.scheduleSshSync(for: name)
                self.scheduleAutoUpdateCheckIfNeeded(for: name)
            }
            wasLive = state.isLive
        }

        if case .remote(let name) = host {
            let previousProj = store.projectionObserver
            store.projectionObserver = { [weak self] projection in
                previousProj?(projection)
                guard let self else { return }
                let current = projection.computers.map { ComputerSyncKey(id: $0.id, name: $0.name, state: $0.state) }
                let changed = lastComputers != current
                lastComputers = current
                if changed, store.connectionState.isLive {
                    self.scheduleSshSync(for: name)
                }
            }
        }
    }

    private func refreshPlatform(for host: HostID) {
        guard case .remote(let name) = host else { return }
        if let plat = transports[name]?.remotePlatform {
            observedPlatforms[host] = plat
        }
    }

    /// Runs a coalesced, off-MainActor SSH sync for `hostName` so `remote.conf` and pinned keys
    /// stay up to date as computers start, fork or are dropped.
    public func scheduleSshSync(for hostName: String) {
        guard let syncer = hostSshSyncer, remoteStores[hostName] != nil else { return }
        if syncTasks[hostName] != nil {
            syncDirty.insert(hostName)
            return
        }
        syncTasks[hostName] = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let result = await Self.runBlockingIO { syncer(hostName) }
            guard let self else { return }
            guard !Task.isCancelled else { return }
            self.syncTasks.removeValue(forKey: hostName)
            guard self.remoteStores[hostName] != nil else {
                self.syncDirty.remove(hostName)
                return
            }
            let host = HostID.remote(hostName)
            if result.ok {
                self.sshSyncErrors[host] = nil
                self.refreshLocalSshInclude()
            } else {
                self.sshSyncErrors[host] = result.message ?? result.error ?? "SSH sync failed."
            }
            if self.syncDirty.remove(hostName) != nil, self.canAct(on: host) {
                self.scheduleSshSync(for: hostName)
            }
        }
    }

    private func runSshSyncNow(for hostName: String) async {
        guard hostSshSyncer != nil, remoteStores[hostName] != nil else { return }
        if let existing = syncTasks[hostName] {
            await existing.value
            return
        }
        scheduleSshSync(for: hostName)
        if let task = syncTasks[hostName] {
            await task.value
        }
    }

    // -----------------------------------------------------------------------------------------
    // Server setup, in-place update, SSH include and CLI link
    // -----------------------------------------------------------------------------------------

    /// Resets the Add server flow back to the target entry step. When `clearDraft` is true (the
    /// default), clears persisted draft inputs and check state too.
    public func resetAddServer(clearDraft: Bool = true) {
        addServerGeneration &+= 1
        addServerError = nil
        addServerStage = .target
        addServerSubmitting = false
        if clearDraft {
            addServerTarget = ""
            addServerName = ""
            addServerDataDir = ""
            addServerShowOptions = false
            addServerLastCheck = nil
        }
    }

    private static func isProtocolCompatible(_ installedProtocol: UInt16?) -> Bool {
        guard let installedProtocol else { return true }
        if let info = try? readRavineVersionInfo() {
            return info.versions.contains(installedProtocol)
                || (installedProtocol >= info.minProtocol && installedProtocol <= info.protocolVersion)
        }
        return (8...9).contains(installedProtocol)
    }

    private static func installFailureCopy(hostName: String, detail: String?) -> (title: String, detail: String) {
        switch detail {
        case "file_in_way":
            return (
                "File in the way on \(hostName)",
                "An existing file is in the way on \(hostName). Move or remove ~/.local/bin/ravine or ~/.local/lib/ravine and try again."
            )
        case "tar_failed":
            return (
                "Could not unpack files on \(hostName)",
                "Unpacking the server files failed on \(hostName). Check free disk space and permissions in ~/.local."
            )
        case "bad_manifest", "truncated_manifest":
            return (
                "Incomplete install manifest",
                "The server received an incomplete manifest. Try installing again."
            )
        case "missing_args":
            return (
                "Install failed on \(hostName)",
                "Install arguments were missing. Try installing again."
            )
        case let reason? where !reason.isEmpty:
            return ("Install failed on \(hostName)", reason)
        default:
            return ("Install failed on \(hostName)", "Install failed on \(hostName).")
        }
    }

    private func validateAddInputs(
        target: String,
        name: String?,
        remoteDataDir: String?
    ) -> Result<HostEntry, HostRegistryError> {
        let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (trimmedName?.isEmpty == false ? trimmedName! : HostRegistry.inferName(from: trimmedTarget))
        let trimmedDir = remoteDataDir?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDir = (trimmedDir?.isEmpty == false ? trimmedDir : nil)
        let candidate = HostEntry(name: resolvedName, sshTarget: trimmedTarget, remoteDataDir: resolvedDir)
        do {
            try HostRegistry.validate(candidate)
            if remoteHosts.contains(where: { $0.name == resolvedName }) {
                throw HostRegistryError.duplicate(resolvedName)
            }
            return .success(candidate)
        } catch let error as HostRegistryError {
            return .failure(error)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }
    }

    /// Probes a remote server over SSH without changing anything on it, and moves `addServerStage`
    /// to the matching plan or error step.
    @discardableResult
    public func checkServerForAdd(
        target: String,
        name: String?,
        remoteDataDir: String?
    ) async -> AddServerStage {
        addServerGeneration &+= 1
        let gen = addServerGeneration

        let candidate: HostEntry
        switch validateAddInputs(target: target, name: name, remoteDataDir: remoteDataDir) {
        case .success(let entry):
            candidate = entry
        case .failure(let error):
            addServerError = error.errorDescription
            addServerStage = .target
            return .target
        }

        addServerError = nil
        addServerStage = .checking(target: candidate.sshTarget)

        let checker = serverChecker
        let version = localVersion
        let result: ServerCheckResult
        do {
            result = try await Self.runBlockingIO { () throws(RavineError) -> ServerCheckResult in
                try checker(candidate.sshTarget, candidate.remoteDataDir, version)
            }
        } catch {
            guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
            addServerError = error.userMessage
            addServerStage = .unreachable(target: candidate.sshTarget)
            return addServerStage
        }

        guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }

        let stage: AddServerStage
        switch result.outcome {
        case .ready:
            addServerLastCheck = result
            stage = .planReady(result)
        case .rootNeeded:
            addServerLastCheck = result
            stage = .planRoot(result)
        case .installed:
            addServerLastCheck = result
            stage = .planInstalled(result)
        case .olderInstalled:
            addServerLastCheck = result
            if result.platform == .mac {
                if Self.isProtocolCompatible(result.installedProtocol) {
                    stage = .planInstalled(result)
                } else {
                    let ver = result.installedVersion ?? "an older version"
                    stage = .failInstall(
                        title: "\(candidate.name) runs Ravine \(ver)",
                        detail: "Update Ravine on \(candidate.name) to \(version), then check again.")
                }
            } else {
                stage = .versionMismatch(result)
            }
        case .newerInstalled:
            addServerLastCheck = result
            stage = .serverNewer(result)
        case .unreachable:
            stage = .unreachable(target: candidate.sshTarget)
        case .unsupportedPlatform:
            stage = .unsupportedPlatform(os: result.os, arch: result.arch)
        }
        addServerStage = stage
        return stage
    }

    /// Pushes and verifies the bundled Linux server files if needed, registers the server in
    /// `hosts.json`, and signs this Mac's SSH key with the server's CA.
    @discardableResult
    public func installAndAddServer(
        name: String,
        target: String,
        remoteDataDir: String?,
        check: ServerCheckResult,
        onProgress: @MainActor @escaping (ServerInstallProgress) -> Void = { _ in }
    ) async -> AddServerStage {
        addServerGeneration &+= 1
        let gen = addServerGeneration
        addServerSubmitting = true
        defer {
            if addServerGeneration == gen {
                addServerSubmitting = false
            }
        }

        let candidate: HostEntry
        switch validateAddInputs(target: target, name: name, remoteDataDir: remoteDataDir) {
        case .success(let entry):
            candidate = entry
        case .failure(let error):
            addServerError = error.errorDescription
            addServerStage = .target
            return .target
        }
        let resolvedName = candidate.name
        let trimmedTarget = candidate.sshTarget
        let resolvedDir = candidate.remoteDataDir
        addServerLastCheck = check

        let skipsLinuxInstall = check.outcome == .installed
            || (check.platform == .mac && check.outcome == .olderInstalled && Self.isProtocolCompatible(check.installedProtocol))
        if skipsLinuxInstall {
            do {
                try await addAlreadyInstalledServer(
                    name: resolvedName,
                    target: trimmedTarget,
                    remoteDataDir: resolvedDir,
                    check: check,
                    generation: gen)
                return addServerStage
            } catch let error as HostRegistryError {
                guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
                addServerError = error.errorDescription
                addServerStage = .target
                return .target
            } catch {
                guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
                addServerError = error.localizedDescription
                addServerStage = .target
                return .target
            }
        }

        if check.platform == .mac {
            let title = "Update Ravine on \(resolvedName)"
            let detail = "Automatic install supports Linux x86_64 servers. Update Ravine on \(resolvedName), then check again."
            addServerError = detail
            addServerStage = .failInstall(title: title, detail: detail)
            return addServerStage
        }

        let bundleURL = bundleDirectoryProvider()
        if bundleURL == nil && !hasCustomServerInstaller {
            let title = "Linux server files not bundled"
            let detail = "This build of Ravine does not include the Linux x86_64 server bundle."
            addServerError = detail
            addServerStage = .failInstall(title: title, detail: detail)
            return addServerStage
        }

        addServerError = nil
        let initial = ServerInstallProgress(phase: .programs, bytesSent: 0, bytesTotal: 0)
        addServerStage = .sending(initial)
        onProgress(initial)

        let installer = serverInstaller
        let version = localVersion
        let bundlePath = bundleURL?.path ?? ""
        let reportProgress: @Sendable (ServerInstallProgress) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.addServerGeneration == gen, case .sending = self.addServerStage else { return }
                self.addServerStage = .sending(progress)
                onProgress(progress)
            }
        }
        let result: ServerInstallResult
        do {
            result = try await Self.runBlockingIO { () throws(RavineError) -> ServerInstallResult in
                try installer(trimmedTarget, resolvedDir, version, bundlePath, reportProgress)
            }
        } catch {
            guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
            addServerError = error.userMessage
            addServerStage = .unreachable(target: trimmedTarget)
            return addServerStage
        }

        guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }

        switch result.outcome {
        case .ok:
            let entry = HostEntry(
                name: resolvedName,
                sshTarget: trimmedTarget,
                remoteDataDir: resolvedDir,
                remoteRavinePath: result.remoteRavinePath ?? check.installedRavinePath,
                arch: check.arch.isEmpty ? nil : check.arch,
                os: check.os.isEmpty ? nil : check.os)
            do {
                try addHost(entry)
            } catch {
                addServerError = error.errorDescription
                addServerStage = .target
                return .target
            }
            let host = HostID.remote(resolvedName)
            remoteVersions[host] = version
            serverUpdateState[host] = .same
            attemptedAutoUpdateVersions[resolvedName] = version
            await runSshSyncNow(for: resolvedName)
            guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
            addServerStage = .live(serverName: resolvedName)
            return addServerStage

        case .hashMismatch:
            let file = result.failedFile ?? "unknown"
            addServerStage = .failHash(file: file)
            return addServerStage

        case .serviceStartFailed:
            let cmd = result.journalCommand ?? "journalctl --user -u ravine-engine -n 50 --no-pager"
            addServerStage = .failStart(journalCommand: cmd)
            return addServerStage

        case .unreachable:
            addServerError = result.detail
            addServerStage = .unreachable(target: trimmedTarget)
            return addServerStage

        case .failed:
            let (title, detail) = Self.installFailureCopy(hostName: resolvedName, detail: result.detail)
            addServerError = detail
            addServerStage = .failInstall(title: title, detail: detail)
            return addServerStage
        }
    }

    /// Registers a server that already has Ravine installed, skipping binary upload and signing
    /// this Mac's SSH key with the server's CA.
    public func addAlreadyInstalledServer(
        name: String,
        target: String,
        remoteDataDir: String?,
        check: ServerCheckResult
    ) async throws {
        addServerGeneration &+= 1
        let gen = addServerGeneration
        addServerSubmitting = true
        defer {
            if addServerGeneration == gen {
                addServerSubmitting = false
            }
        }
        try await addAlreadyInstalledServer(
            name: name,
            target: target,
            remoteDataDir: remoteDataDir,
            check: check,
            generation: gen)
    }

    private func addAlreadyInstalledServer(
        name: String,
        target: String,
        remoteDataDir: String?,
        check: ServerCheckResult,
        generation gen: UInt64
    ) async throws {
        let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? HostRegistry.inferName(from: trimmedTarget) : trimmedName
        let trimmedDir = remoteDataDir?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDir = (trimmedDir?.isEmpty == false ? trimmedDir : nil)

        addServerLastCheck = check
        let entry = HostEntry(
            name: resolvedName,
            sshTarget: trimmedTarget,
            remoteDataDir: resolvedDir,
            remoteRavinePath: check.installedRavinePath,
            arch: check.arch.isEmpty ? nil : check.arch,
            os: check.os.isEmpty ? nil : check.os)
        try addHost(entry)
        let host = HostID.remote(resolvedName)
        if let installed = check.installedVersion {
            remoteVersions[host] = installed
        }
        serverUpdateState[host] = .same
        await runSshSyncNow(for: resolvedName)
        guard !Task.isCancelled, addServerGeneration == gen else { return }
        addServerStage = .live(serverName: resolvedName)
    }

    private func scheduleNewerVersionProbeIfNeeded(for hostName: String) {
        let host = HostID.remote(hostName)
        guard !probedNewerVersionHosts.contains(hostName), versionProbeTasks[hostName] == nil else { return }
        guard hasCustomServerChecker || transports[hostName] is SSHRelayTransport else { return }
        guard let hostEntry = entry(for: host) else { return }
        probedNewerVersionHosts.insert(hostName)

        let checker = serverChecker
        let version = localVersion
        versionProbeTasks[hostName] = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    self?.versionProbeTasks.removeValue(forKey: hostName)
                }
            }
            let check = await Self.runBlockingIO {
                try? checker(hostEntry.sshTarget, hostEntry.remoteDataDir, version)
            }
            guard !Task.isCancelled, let self, self.remoteStores[hostName] != nil else { return }
            guard case .newer = self.serverUpdateState[host] else { return }
            if let check, check.outcome == .newerInstalled,
               let installed = check.installedVersion, !installed.isEmpty, installed != self.localVersion
            {
                self.remoteVersions[host] = installed
                self.serverUpdateState[host] = .newer(remoteVersion: installed)
            }
        }
    }

    private func scheduleAutoUpdateCheckIfNeeded(for hostName: String) {
        let host = HostID.remote(hostName)
        guard platform(of: host) != .mac else { return }
        let version = localVersion
        guard attemptedAutoUpdateVersions[hostName] != version, updateTasks[hostName] == nil else { return }
        guard hasCustomServerChecker || bundleDirectoryProvider() != nil else { return }
        guard let hostEntry = entry(for: host) else { return }
        attemptedAutoUpdateVersions[hostName] = version

        let checker = serverChecker
        updateTasks[hostName] = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    self?.updateTasks.removeValue(forKey: hostName)
                }
            }
            let check = await Self.runBlockingIO {
                try? checker(hostEntry.sshTarget, hostEntry.remoteDataDir, version)
            }
            guard !Task.isCancelled, let self, let check, self.remoteStores[hostName] != nil else { return }
            if let installed = check.installedVersion {
                self.remoteVersions[host] = installed
            }
            if check.outcome == .olderInstalled, check.platform == .linux {
                await self.performInPlaceUpdate(hostName: hostName, entry: hostEntry, fromVersion: check.installedVersion)
            }
        }
    }

    /// Updates a registered Linux server in place to match `localVersion` while keeping running
    /// computers up, then reconnects and refreshes SSH sync. Explicitly bypasses the per-host
    /// auto-update latch when invoked manually.
    public func updateServer(_ name: String) async {
        let host = HostID.remote(name)
        guard let hostEntry = entry(for: host) else { return }
        if let existing = updateTasks[name] {
            await existing.value
            return
        }
        attemptedAutoUpdateVersions[name] = localVersion
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performInPlaceUpdate(
                hostName: name,
                entry: hostEntry,
                fromVersion: self.remoteVersions[host])
        }
        updateTasks[name] = task
        await task.value
        if !task.isCancelled {
            updateTasks.removeValue(forKey: name)
        }
    }

    private func performInPlaceUpdate(hostName: String, entry hostEntry: HostEntry, fromVersion: String?) async {
        guard !Task.isCancelled else { return }
        let bundleURL = bundleDirectoryProvider()
        guard bundleURL != nil || hasCustomServerInstaller else { return }

        let host = HostID.remote(hostName)
        let targetVersion = localVersion
        serverUpdateState[host] = .updating(from: fromVersion, to: targetVersion)

        let installer = serverInstaller
        let bundlePath = bundleURL?.path ?? ""
        let result = await Self.runBlockingIO {
            try? installer(hostEntry.sshTarget, hostEntry.remoteDataDir, targetVersion, bundlePath) { _ in }
        }

        guard !Task.isCancelled, remoteStores[hostName] != nil else { return }
        if result?.outcome == .ok {
            if let newPath = result?.remoteRavinePath, !newPath.isEmpty {
                if let idx = remoteHosts.firstIndex(where: { $0.name == hostName }),
                   remoteHosts[idx].remoteRavinePath != newPath
                {
                    remoteHosts[idx].remoteRavinePath = newPath
                }
                if let registry {
                    do {
                        try registry.updateRemoteRavinePath(name: hostName, path: newPath)
                    } catch {
                        registryError = error
                    }
                }
            }
            remoteVersions[host] = targetVersion
            serverUpdateState[host] = .same
            remoteStores[hostName]?.reconnectNow()
            scheduleSshSync(for: hostName)
        } else {
            serverUpdateState[host] = .same
        }
    }

    /// Adds Ravine's single `Include` line to `~/.ssh/config` and refreshes `localSshInclude`.
    @discardableResult
    public func enableLocalSsh() -> LocalSshIncludeState {
        switch sshIncludeInstallerOp() {
        case .success(let next):
            localSshInclude = next
            localSetupError = nil
            return next
        case .failure(let error):
            localSetupError = error.userMessage
            return localSshInclude
        }
    }

    /// Removes Ravine's `Include` lines from `~/.ssh/config` and refreshes `localSshInclude`.
    @discardableResult
    public func disableLocalSsh() -> LocalSshIncludeState {
        switch sshIncludeUninstallerOp() {
        case .success(let next):
            localSshInclude = next
            localSetupError = nil
            return next
        case .failure(let error):
            localSetupError = error.userMessage
            return localSshInclude
        }
    }

    /// Re-reads where the `ravine` command symlink stands on this Mac's `PATH`.
    public func refreshCliLinkState() {
        switch cliLinkReaderOp() {
        case .success(let next):
            cliLinkState = next
        case .failure(let error):
            localSetupError = error.userMessage
        }
    }

    /// Installs the `ravine` symlink on `PATH` pointing to `Contents/Helpers/ravine`.
    @discardableResult
    public func installCliLink() -> LocalCliLinkState {
        switch cliLinkInstallerOp() {
        case .success(let next):
            cliLinkState = next
            localSetupError = nil
            return next
        case .failure(let error):
            localSetupError = error.userMessage
            return cliLinkState
        }
    }

    /// Removes a Ravine-owned `ravine` symlink on `PATH`.
    @discardableResult
    public func removeCliLink() -> LocalCliLinkState {
        switch cliLinkRemoverOp() {
        case .success(let next):
            cliLinkState = next
            localSetupError = nil
            return next
        case .failure(let error):
            localSetupError = error.userMessage
            return cliLinkState
        }
    }

    private func noteSeen(_ host: HostID) {
        let now = nowNs()
        lastSeenNs[host] = now
        guard case .remote(let name) = host, let registry else { return }
        let osWord: String? = switch observedPlatforms[host] {
        case .linux: "linux"
        case .mac: "darwin"
        case .other, nil: nil
        }
        let archWord = (transports[name] as? SSHRelayTransport)?.remoteArch
        do {
            try registry.noteSeen(name: name, nowNs: now, os: osWord, arch: archWord)
        } catch {
            registryError = error
        }
    }

    // -----------------------------------------------------------------------------------------
    // Running
    // -----------------------------------------------------------------------------------------

    /// Connects to every host. Each follows its own engine and tries again on its own.
    public func start() {
        started = true
        refreshLocalSshInclude()
        refreshCliLinkState()
        local.start()
        for host in remoteHosts { remoteStores[host.name]?.start() }
    }

    /// Re-reads whether this Mac's `~/.ssh/config` includes Ravine's SSH entries files.
    public func refreshLocalSshInclude() {
        switch sshIncludeReaderOp() {
        case .success(let next):
            localSshInclude = next
        case .failure(let error):
            localSetupError = error.userMessage
        }
    }

    /// Stops following the remote hosts and ends their relays. This Mac's store is left to its
    /// owner, which stops it with its own engine.
    public func stopRemoteHosts() async {
        started = false
        for (_, task) in syncTasks { task.cancel() }
        syncTasks.removeAll()
        syncDirty.removeAll()
        for (_, task) in updateTasks { task.cancel() }
        updateTasks.removeAll()
        attemptedAutoUpdateVersions.removeAll()
        for (_, task) in versionProbeTasks { task.cancel() }
        versionProbeTasks.removeAll()
        probedNewerVersionHosts.removeAll()
        for host in remoteHosts {
            await remoteStores[host.name]?.stop()
            transports[host.name]?.shutDown()
        }
    }

    // -----------------------------------------------------------------------------------------
    // What the window shows
    // -----------------------------------------------------------------------------------------

    /// Every host with its computers, this Mac first.
    public var groups: [FleetHostGroup] {
        hosts.map { host in
            let reach = reachability(of: host)
            let projection = store(for: host)?.projection
            let rows = (projection?.computers ?? []).map { c in
                FleetComputerRow(
                    ref: FleetComputerRef(host: host, computer: c.id),
                    name: c.name,
                    qualifiedName: host.qualifiedName(c.name),
                    state: c.state,
                    waitingAsks: projection?.askLines(of: c.id).filter { $0.status == .held }.count ?? 0,
                    actionsEnabled: reach.isLive)
            }
            return FleetHostGroup(host: host, sshTarget: entry(for: host)?.sshTarget, reachability: reach, computers: rows)
        }
    }

    /// Every held line of every reached host, each tagged with its host: one queue of asks.
    public var pendingAsks: [FleetAsk] {
        hosts.flatMap { host -> [FleetAsk] in
            guard reachability(of: host).isLive, let p = store(for: host)?.projection else { return [] }
            return p.askLines.filter { $0.status == .held }.map { line in
                FleetAsk(host: host, computerName: p.computer(line.computer)?.name ?? "#\(line.computer)", line: line)
            }
        }
    }

    /// The command that opens a shell in a computer from this Mac: `ssh api` here or
    /// `ssh api.devbox` on a host when this Mac's `~/.ssh/config` includes the matching entries
    /// file, else `ssh -F "<this Mac's entries file>" <qualified>`. Never returns a command string
    /// made by a remote engine.
    public func sshCommand(_ ref: FleetComputerRef, alias overrideAlias: String? = nil) -> String? {
        let bare: String
        if let overrideAlias {
            bare = overrideAlias
        } else if let s = store(for: ref.host) {
            if let alias = s.sshInfoByComputer[ref.computer]?.value?.sshAlias {
                bare = alias
            } else if let c = s.projection?.computer(ref.computer) {
                bare = c.name
            } else {
                return nil
            }
        } else {
            return nil
        }
        return sshCommandFor(host: ref.host, bareAlias: bare)
    }

    /// Formats the SSH command for `bareAlias` on `host` using this Mac's include state.
    public func sshCommandFor(host: HostID, bareAlias: String) -> String {
        let qualified = host.qualifiedName(bareAlias)
        if localSshInclude.isEnabled { return "ssh \(qualified)" }
        let ravineConf = localSshInclude.ravineConfPath
        var isDir: ObjCBool = false
        let hasRavineConf = !ravineConf.isEmpty
            && FileManager.default.fileExists(atPath: ravineConf, isDirectory: &isDir)
            && !isDir.boolValue
        let confPath = hasRavineConf
            ? ravineConf
            : (host.isRemote ? localSshInclude.remoteConfigPath : localSshInclude.localConfigPath)
        return "ssh -F \"\(confPath)\" \(qualified)"
    }

    /// The SSH details shown in the workspace More menu and SSH details popover for a computer.
    /// Both `configText` and `command` always reflect this Mac's `~/.ssh/config` and data folder.
    public func sshDetails(_ ref: FleetComputerRef, computerName: String, sshInfo: SshInfo?) -> FleetSshDetails {
        let bareAlias = sshInfo?.sshAlias ?? computerName
        let qualified = ref.host.qualifiedName(bareAlias)
        let user = sshInfo?.user ?? "agent"
        let installed = localSshInclude.isEnabled
        let configText: String = if installed {
            "installed in ~/.ssh/config"
        } else if let err = localSshInclude.error {
            switch err {
            case "not_regular", "symlink": "~/.ssh/config is a symlink"
            case "not_yours": "~/.ssh/config is owned by another user"
            case "writable_by_others": "~/.ssh/config is writable by others"
            default: "not installed"
            }
        } else if localSshInclude.needsManualEdit {
            "~/.ssh/config is a symlink"
        } else {
            switch localSshInclude.state {
            case .first: "installed in ~/.ssh/config"
            case .misplaced: "misplaced in ~/.ssh/config"
            case .absent: "not installed"
            }
        }
        return FleetSshDetails(
            alias: qualified,
            user: user,
            configText: configText,
            command: sshCommandFor(host: ref.host, bareAlias: bareAlias),
            installed: installed)
    }

    // -----------------------------------------------------------------------------------------
    // Selection and actions
    // -----------------------------------------------------------------------------------------

    /// Shows `host`, at the screen its store was on.
    public func select(host: HostID) {
        guard store(for: host) != nil else { return }
        selectedHost = host
    }

    /// Shows a computer of a host.
    public func open(_ ref: FleetComputerRef) {
        guard let store = store(for: ref.host) else { return }
        selectedHost = ref.host
        store.openComputer(ref.computer)
    }

    /// Sends `action` to the engine of `host`, and only while that host is reached. An action
    /// not sent has its secret's value wiped, as `RavineStore.submit` does.
    @discardableResult
    public func submit(_ action: UserAction, on host: HostID, history: String? = nil) -> FleetSubmission {
        guard let store = store(for: host) else {
            action.discard()
            return .unknownHost(host)
        }
        guard canAct(on: host) else {
            action.discard()
            return .hostUnreachable(host)
        }
        return .submitted(host, store.submit(action, history: history))
    }
}
