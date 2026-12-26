import Darwin
import Dispatch
import Foundation
import Observation
import RavineClient
import Synchronization

/// Dedicated concurrent queue for blocking `FleetStore` I/O (SSH probes, server installs/uninstalls,
/// and per-host SSH config sync/drop). Blocking C FFI / subprocess calls must never run on Swift's
/// bounded cooperative thread pool, so stalled remote SSH probes cannot starve cooperative tasks.
private let fleetIO = DispatchQueue(label: "dev.ravine.fleet-io", qos: .utility, attributes: .concurrent)

/// Whether a host's engine is reached, as the app shows it beside the host.
public enum HostReachability: Equatable, Sendable {
    case live
    case connecting
    /// Server is being updated in place to match this Mac's release.
    case updating(from: String?, to: String)
    /// Server shares no protocol version with this Mac app, and which release runs there is not known.
    case noSharedProtocol(localVersion: String)
    /// Server has this Mac app's release, and another engine answers there, which shares no protocol
    /// version with it: one started by hand, say, that keeps the data directory.
    case otherEngine(version: String)
    /// Server is known to be newer than this Mac app, and shares no protocol version with it.
    case updateMacApp(localVersion: String, remoteVersion: String?)
    /// Server is older than this Mac app, shares no protocol version with it, and could not be updated;
    /// `needs` when it cannot be until something is done there, `why` as the install said it.
    case updateFailed(from: String?, to: String, needs: ServerNeed? = nil, why: ServerInstallResult? = nil)
    /// Not reached; `lastSeenNs` is when it last was, if ever.
    case offline(lastSeenNs: Int64?)

    public var isLive: Bool { self == .live }

    private static let gregorianCalendar = Calendar(identifier: .gregorian)
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// The host's badge: `Live`, `Connecting`, `Updating…`, `Update Mac app`, `Different version`, `Other engine`, `Update failed`, `Needs an update`,
    /// or `Offline · last seen 14:32`, and `4 Dec` for another day than that of `now`.
    public func badge(timeZone: TimeZone = .current, now: Date = Date()) -> String {
        switch self {
        case .live: return "Live"
        case .connecting: return "Connecting"
        case .updating: return "Updating…"
        case .noSharedProtocol: return "Different version"
        case .otherEngine: return "Other engine"
        case .updateMacApp: return "Update Mac app"
        case .updateFailed(_, _, nil, _): return "Update failed"
        case .updateFailed: return "Needs an update"
        case .offline(nil): return "Offline"
        case .offline(let ns?):
            var calendar = Self.gregorianCalendar
            if calendar.timeZone != timeZone { calendar.timeZone = timeZone }
            let date = Date(timeIntervalSince1970: TimeInterval(ns) / 1_000_000_000)
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            if calendar.isDate(date, inSameDayAs: now) {
                return String(format: "Offline · last seen %02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
            }
            // A day is no wider than a clock, as in the timeline.
            let month = Self.months[(parts.month ?? 1) - 1]
            let thisYear = parts.year == calendar.component(.year, from: now)
            return "Offline · last seen " + (thisYear ? "\(parts.day ?? 0) \(month)" : "\(month) \(parts.year ?? 0)")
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
    /// The server shares no protocol version with this Mac, and nothing told its release.
    case unread
    /// The server has this Mac's release, and another engine answers there.
    case otherEngine
    /// The server is older, and is updated once it answers.
    case older(remoteVersion: String?)
    /// The server is older, and its last update did not succeed, or none can before what it `needs`;
    /// `why` is what the install answered.
    case updateFailed(from: String?, to: String, needs: ServerNeed? = nil, why: ServerInstallResult? = nil)
}

/// An update of a server that did not succeed. It stays said while the server goes on with the Ravine it has.
public struct ServerUpdateFailure: Equatable, Sendable {
    public var from: String?
    public let to: String
    public var needs: ServerNeed?
    public let why: ServerInstallResult?

    /// Whether another try can succeed, once a command is run there when it needs one.
    public var canTryAgain: Bool { needs.map { $0.command != nil } ?? true }
}

/// What an older server needs, there, before Ravine can update it.
public struct ServerNeed: Equatable, Sendable {
    /// What is missing, in whole sentences.
    public let missing: String
    /// The command, run in this Mac's terminal, after which Ravine can update the server; nil when
    /// none does all that is missing.
    public let command: String?

    /// Nil for a server that needs nothing.
    public init?(_ check: ServerCheckResult, hostName: String, version: String, hasServerFiles: Bool) {
        if check.platform == .mac {
            missing = "Update Ravine on \(hostName): this Mac cannot do it over ssh."
            command = nil
        } else if !hasServerFiles {
            missing = "This build of Ravine does not hold the files of a Linux server."
            command = nil
        } else if check.outcome == .rootNeeded {
            let noVirtualization = !check.kvmOk && check.kvmDetail.hasPrefix("/dev/kvm not found")
            var said: [String] = []
            if noVirtualization {
                said.append("Virtualization must be turned on for this server: it has no /dev/kvm.")
            } else if !check.kvmOk {
                said.append("Your user there may not use /dev/kvm.")
            }
            if !check.cowOk {
                said.append((check.cowDetail.hasPrefix("XFS without reflink")
                    ? "The XFS disk of the data directory was made without a feature Ravine needs (reflink), and must be "
                        + "made again, which erases it. "
                    : "The data directory must be on an XFS or Btrfs disk. ")
                    + "The script that makes one is engine/scripts/linux-setup-xfs-store.sh, at github.com/amontlabs/ravine.")
            }
            if !check.lingerOk { said.append("Ravine would stop there as you log out: lingering is off for your user.") }
            missing = said.joined(separator: " ")
            // The script is not on the server, so a command that runs it does nothing there.
            command = noVirtualization || !check.cowOk ? nil : check.rootCommand.flatMap { $0.isEmpty ? nil : $0 }
        } else {
            return nil
        }
    }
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
    /// Only checked: nothing can be done from here, and the server is left as it is.
    case leftAsIs(title: String, detail: String)
    case unreachable(target: String)
    case sending(ServerInstallProgress)
    case failHash(file: String)
    /// `detail` is what runs there instead, when the server said it.
    case failStart(journalCommand: String, detail: String? = nil)
    case failInstall(title: String, detail: String)
    /// The files are there, and whether their engine runs is not known yet.
    case installUnknown(title: String, detail: String)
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

/// A notice and the host whose window state holds it.
public struct FleetNotice: Hashable, Identifiable, Sendable {
    /// Each window numbers its own notices.
    public struct ID: Hashable, Sendable {
        let host: HostID
        let number: UInt64
    }

    public let host: HostID
    public let item: ToastItem

    public init(host: HostID, item: ToastItem) {
        self.host = host
        self.item = item
    }

    public var id: ID { ID(host: host, number: item.id) }
}

/// One computer as the host list shows it: its bare name, and the name `ravine` and SSH know it by.
public struct FleetComputerRow: Identifiable, Equatable, Sendable {
    public let ref: FleetComputerRef
    public let name: String
    /// `api` on this Mac, `api.devbox` on host `devbox`.
    public let qualifiedName: String
    public let state: ComputerState
    /// Why it is paused, when nobody asked for it.
    public let pauseCause: PauseCause?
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
    /// Nil when the computer's name cannot be used with ssh, and while its engine has not said how it is
    /// reached.
    public let command: String?
    public let installed: Bool
    /// Why the command is not `ssh <name>`: a host of the person's own SSH settings has the name. Nil
    /// while none has.
    public let nameTaken: String?

    /// Said where the command would stand.
    public static let nameRefused = "this computer's name cannot be used with ssh"

    static func nameTaken(_ name: String) -> String {
        "Your SSH settings have a host named \(name). Rename one of the two to use ssh \(name)."
    }
}

/// Every host the app follows: this Mac and each registered remote host, multiplexed through one
/// `PresenterBridge` and paired with per-host `WindowState` (`multi-host-fleet`). Nothing is shared
/// between hosts: no fork, budget or secret crosses from one to another. The fleet puts their states
/// side by side, tagged with their host, and sends each action to its host's engine through `bridge`.
@MainActor
@Observable
public final class FleetStore {
    public typealias SshIncludeReader = @Sendable () -> LocalSshIncludeState
    public typealias CliLinkReader = @Sendable () -> LocalCliLinkState
    public typealias HostSshSyncer = @Sendable (_ hostName: String) -> HostSshSyncResult
    public typealias HostSshDropper = @Sendable (_ hostName: String) -> HostSshDropResult
    public typealias HostPlatformProber = @Sendable (_ sshTarget: String) throws(RavineError) -> HostPlatformProbeResult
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
    /// Reopens a presenter bridge following this Mac's engine and `servers` (e.g. after staying open
    /// following a failed "Stop Computers and Quit").
    public typealias BridgeFactory = @MainActor (_ servers: [HostEntry]) throws(RavineError) -> PresenterBridge

    private nonisolated static let linuxPayloadFiles = [
        "ravine",
        "ravine-engine",
        "ravine-helper",
        "libkrun.so",
        "gvproxy",
        "vmlinux",
    ]

    /// The presenter bridge following this Mac and every registered remote server.
    public private(set) var bridge: PresenterBridge
    /// This Mac app's Ravine release version.
    public private(set) var localVersion: String
    /// The registered remote hosts, by name.
    public private(set) var remoteHosts: [HostEntry] = []
    /// Currently selected host shown in the main window.
    public var selectedHost: HostID = .local {
        didSet {
            guard selectedHost != oldValue else { return }
            syncSelectedView()
            reconcileSelectedWindow()
        }
    }
    /// When each host was last reached, kept in `hosts.json` for remote hosts.
    public private(set) var lastSeenNs: [HostID: Int64] = [:]
    /// Observed remote platforms so views re-render as soon as a host reports its OS.
    public private(set) var observedPlatforms: [HostID: RemotePlatform] = [:]
    /// Observed Ravine versions of remote servers.
    public private(set) var remoteVersions: [HostID: String] = [:]
    /// Version/update status per remote server.
    public private(set) var serverUpdateState: [HostID: ServerVersionState] = [:]
    /// The last update of each server that did not succeed, until it has one that did or is found to need none.
    public private(set) var failedUpdates: [HostID: ServerUpdateFailure] = [:]
    /// The servers found with an install that was cut, and not reached since: their Ravine may not run
    /// until an install ends it.
    public private(set) var cutUpdates: Set<HostID> = []
    /// The last failure to read or write `hosts.json`, until a later one succeeds.
    public private(set) var registryError: HostRegistryError?
    /// Last SSH sync error per remote host (such as AliasCollision or unreadable user SSH config).
    public private(set) var sshSyncErrors: [HostID: String] = [:]
    /// Why the presenter follows a server of the fleet no more, or not yet.
    public private(set) var presenterErrors: [HostID: RavineError] = [:]
    /// The servers one of whose computers has the name of a host in the person's own SSH settings, as the last
    /// sync said: which one it did not.
    private var serversWithNamesTaken: Set<HostID> = []
    /// Whether this Mac's `~/.ssh/config` includes Ravine's local and remote SSH entry files; absent
    /// until `firstLocalSetupRead` ends.
    public private(set) var localSshInclude: LocalSshIncludeState
    /// Where the `ravine` command symlink stands on this Mac's `PATH`. One that leads to another copy of the
    /// app is `absent`, with its `targetPath`: installing makes it lead to this one.
    public private(set) var cliLinkState: LocalCliLinkState
    /// Whether `localSshInclude` and `cliLinkState` were not read yet: what they hold says nothing of
    /// this Mac until then.
    public private(set) var isCheckingLocalSsh: Bool
    public private(set) var isCheckingCliLink = true
    /// Last failure when reading or changing the local SSH include or CLI link state on this Mac,
    /// until a change succeeds.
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

    /// Called whenever this Mac's engine reaches `.live` (used by `RavineAppDelegate` to inform
    /// `EngineLauncher.noteEngineAnswered()`).
    @ObservationIgnored public var onLocalLive: (@MainActor () -> Void)?

    /// Starts this Mac's engine where none answers; nil for a fleet that starts none.
    @ObservationIgnored public var localEngineStarter: LocalEngineStarter?
    /// The try to start this Mac's engine under way, and the wait for the next one. At most one of them is.
    @ObservationIgnored private var localEngineTry: Task<Void, Never>?
    @ObservationIgnored private var localEngineWait: Task<Void, Never>?

    private typealias SshIncludeOp = @Sendable () -> Result<LocalSshIncludeState, RavineError>
    private typealias CliLinkOp = @Sendable () -> Result<LocalCliLinkState, RavineError>

    /// Per-host window state (navigation, lenses, scopes, peer tabs, history filters, toasts).
    private var windows: [HostID: WindowState] = [:]
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let tracer: AppTracer?
    @ObservationIgnored private let bridgeFactory: BridgeFactory?
    @ObservationIgnored private let usesLiveBridge: Bool
    @ObservationIgnored let registry: HostRegistry?
    /// Whether the servers of `hosts.json` were read. Until they are, that they could not be stays said.
    @ObservationIgnored private var registryLoaded = false
    /// Counts the servers this app added to `hosts.json` or took out of it: a read made meanwhile says
    /// nothing of them.
    @ObservationIgnored private var registryChanges: UInt64 = 0
    @ObservationIgnored private var registryReread: Task<Void, Never>?
    @ObservationIgnored private let sshIncludeReaderOp: SshIncludeOp
    @ObservationIgnored private let sshIncludeInstallerOp: SshIncludeOp
    @ObservationIgnored private let sshIncludeUninstallerOp: SshIncludeOp
    @ObservationIgnored private let cliLinkReaderOp: CliLinkOp
    @ObservationIgnored private let cliLinkInstallerOp: CliLinkOp
    @ObservationIgnored private let cliLinkRemoverOp: CliLinkOp
    @ObservationIgnored private let hostSshSyncer: HostSshSyncer?
    @ObservationIgnored private let hostSshDropper: HostSshDropper?
    @ObservationIgnored private let hostPlatformProber: HostPlatformProber?
    @ObservationIgnored private let serverChecker: ServerChecker
    @ObservationIgnored private let serverInstaller: ServerInstaller
    @ObservationIgnored private let serverUninstaller: ServerUninstaller
    @ObservationIgnored private let bundleDirectoryProvider: BundleDirectoryProvider
    @ObservationIgnored private let hasCustomServerChecker: Bool
    @ObservationIgnored private let hasCustomServerInstaller: Bool
    @ObservationIgnored private var observedArchs: [HostID: String] = [:]
    @ObservationIgnored private var platformProbeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let nowNs: @Sendable () -> Int64
    /// A clock that stands still while this Mac sleeps.
    @ObservationIgnored private let awakeNs: @Sendable () -> UInt64
    /// A sleep of this Mac with a server connected: when, by that clock, and when something last came from
    /// the server since.
    private struct Slept {
        let awakeNs: UInt64
        var heardNs: Int64?
    }
    /// The last one of each server, while that connection lasts.
    @ObservationIgnored private var slept: [HostID: Slept] = [:]
    @ObservationIgnored private var started = false
    @ObservationIgnored private var remoteHostsStopped = false
    @ObservationIgnored private var isObservingBridge = false
    /// Holds each add until `hosts.json` holds it, each removal until the host's SSH entries are
    /// gone too, and each change of this Mac's SSH include or CLI link until it is made.
    @ObservationIgnored private let hostChanges = DispatchGroup()
    @ObservationIgnored private var syncTasks: [String: Task<Void, Never>] = [:]
    /// The syncs `stopRemoteHosts` let go of: cancelled, yet still writing until their `ssh` ends.
    @ObservationIgnored private var abandonedSyncs: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var syncDirty: Set<String> = []
    /// How long after a sync that found less than it looked for the next one of the server is made, each time
    /// until a change of the server begins the count again.
    @ObservationIgnored private let syncAgainAfter: [Duration]
    /// How many of them were made since the server's last change, and the one that waits.
    @ObservationIgnored private var syncsAgain: [String: (made: Int, waits: Bool, next: Task<Void, Never>)] = [:]
    @ObservationIgnored private var updateTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var attemptedAutoUpdateVersions: [String: String] = [:]
    /// The installs of each remote host in a row that were cut while its files were sent, or whose end
    /// is not known, and how many end in a failed update.
    @ObservationIgnored private var cutInstalls: [String: Int] = [:]
    private static let cutInstallsMax = 3
    /// The servers whose update began and whose end is not known, each with the task that asks it again
    /// once every `recheckAfter` until it is.
    @ObservationIgnored private var updateFollowUps: [String: Task<Void, Never>] = [:]
    /// How many times each remote host was reached.
    @ObservationIgnored private var timesReached: [String: UInt64] = [:]
    /// Until when each remote host that cannot connect is not asked for its version again: one that
    /// answered, or that failed its update, is asked once every `recheckAfter`, any other at each try.
    @ObservationIgnored private var nextVersionChecks: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private let recheckAfter: Duration
    @ObservationIgnored private let versionProbeRetry: Duration
    @ObservationIgnored private var versionProbeTasks: [String: Task<Void, Never>] = [:]
    /// Looks for a cut install on each server that is offline: once, after `recheckAfter`, and again after
    /// each look the server did not answer. Kept until the server is reached.
    @ObservationIgnored private var cutLooks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var addServerGeneration: UInt64 = 0
    /// Counts the changes made to this Mac's SSH include and CLI link, each once it is shown.
    @ObservationIgnored private var localSetupChanges: UInt64 = 0
    /// Ends once the last change asked for is shown: each waits for the one before.
    @ObservationIgnored private var lastLocalSetupChange: Task<Void, Never>?
    /// Ends once this Mac's SSH include and CLI link were read for the first time.
    @ObservationIgnored public private(set) var firstLocalSetupRead: Task<Void, Never> = Task {}
    /// Counts the reads made of them, and holds the number of the last one shown for each.
    @ObservationIgnored private var localSetupReads: UInt64 = 0
    @ObservationIgnored private var localSetupReadShown: [PartialKeyPath<FleetStore>: UInt64] = [:]
    @ObservationIgnored private var ravineConfExistsCache: (path: String, exists: Bool) = ("", false)
    /// The removal under way of each host, by name.
    @ObservationIgnored private var removals: [String: Task<Result<Void, HostRegistryError>, Never>] = [:]
    /// Makes the changes to `hosts.json` that do not hold up the main actor, one at a time in the
    /// order they were asked for, on `fleetIO`'s threads.
    @ObservationIgnored private let registryQueue = DispatchQueue(
        label: "dev.ravine.hosts-json", qos: .utility, target: fleetIO)

    private struct ComputerSyncKey: Equatable {
        let id: UInt64
        let name: String
        let state: ComputerState
    }

    private struct HostObservation {
        var wasLive = false
        var wasRefused = false
        var lastComputers: [ComputerSyncKey]?
        var lastHistory: String?
        var lastProjectionSeq: UInt64?
        var pauseTold: Set<UInt64> = []
    }

    @ObservationIgnored private var hostObs: [HostID: HostObservation] = [:]
    @ObservationIgnored private var seenEndedActions: [HostID: Set<UInt64>] = [:]
    @ObservationIgnored private var seenFailedOps: [HostID: Set<UInt64>] = [:]

    /// Resolves the current user's home directory, falling back to `NSHomeDirectory()` when
    /// `HOME` is absent or empty (e.g. Finder-launched app bundles).
    public nonisolated static func resolvedHomeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
    }

    /// Path of the `ravine` binary inside `Ravine.app` (`Contents/Helpers/ravine`).
    public nonisolated static func defaultAppRavinePath(bundle: Bundle = .main) -> String {
        bundle.bundleURL.appendingPathComponent("Contents/Helpers/ravine").path
    }

    /// Path of the `ravine` binary written into managed SSH ProxyCommand entries.
    public nonisolated static func defaultRavineProgramPath() -> String {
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

    private nonisolated static func makeLocalOp<T: Sendable>(
        _ override: (@Sendable () -> T)?,
        fallback: T,
        arg: String? = "",
        live: @escaping @Sendable (String) throws(RavineError) -> T
    ) -> @Sendable () -> Result<T, RavineError> {
        if let override { return { .success(override()) } }
        guard let arg else { return { .success(fallback) } }
        return {
            do throws(RavineError) { return .success(try live(arg)) }
            catch { return .failure(error) }
        }
    }

    /// `state`, in which a link to the `ravine` of another copy of the app, or of one that is gone, is none of
    /// this app's: absent, with where it leads. A folder on the way may itself be a link, so the files are
    /// compared: it reads the disk.
    private nonisolated static func linkOfThisApp(_ state: LocalCliLinkState, program: String) -> LocalCliLinkState {
        guard state.status == .linked, let target = state.targetPath, target != program, !program.isEmpty else { return state }
        func file(_ path: String) -> String? {
            guard let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        if let here = file(program), here == file(target) { return state }
        return LocalCliLinkState(status: .absent, linkPath: state.linkPath, targetPath: target, dirOnPath: state.dirOnPath)
    }

    private nonisolated static func makeHostSshOp<R: Sendable>(
        _ override: (@Sendable (String) -> R)?,
        dataDir: String?,
        call: @escaping @Sendable (String, String) throws(RavineError) -> R,
        onFailure: @escaping @Sendable (String) -> R
    ) -> (@Sendable (String) -> R)? {
        if let override { return override }
        guard let dataDir else { return nil }
        return { hostName in
            do throws(RavineError) { return try call(dataDir, hostName) }
            catch { return onFailure(error.userMessage) }
        }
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

    /// Designated initializer accepting an already-constructed `PresenterBridge` (live or backed by a
    /// test double), optional `HostRegistry`, and injectable host-setup / SSH closures.
    public init(
        bridge: PresenterBridge,
        registry: HostRegistry? = nil,
        dataDirectory: String? = nil,
        userSshConfig: String? = nil,
        defaults: UserDefaults? = .standard,
        tracer: AppTracer? = nil,
        sshIncludeReader: SshIncludeReader? = nil,
        sshIncludeInstaller: SshIncludeReader? = nil,
        sshIncludeUninstaller: SshIncludeReader? = nil,
        cliLinkReader: CliLinkReader? = nil,
        cliLinkInstaller: CliLinkReader? = nil,
        cliLinkRemover: CliLinkReader? = nil,
        hostSshSyncer: HostSshSyncer? = nil,
        hostSshDropper: HostSshDropper? = nil,
        hostPlatformProber: HostPlatformProber? = nil,
        serverChecker: ServerChecker? = nil,
        serverInstaller: ServerInstaller? = nil,
        serverUninstaller: ServerUninstaller? = nil,
        bundleDirectoryProvider: BundleDirectoryProvider? = nil,
        ravineProgramPath: String? = nil,
        localVersion: String? = nil,
        bridgeFactory: BridgeFactory? = nil,
        usesLiveBridge: Bool = false,
        recheckAfter: Duration = .seconds(60),
        versionProbeRetry: Duration = .milliseconds(50),
        syncAgainAfter: [Duration] = [.seconds(5), .seconds(10), .seconds(20), .seconds(40)],
        nowNs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000_000_000) },
        awakeNs: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    ) {
        self.bridge = bridge
        self.localVersion = Self.resolveLocalVersion(override: localVersion)
        self.registry = registry
        self.defaults = defaults
        self.tracer = tracer
        self.bridgeFactory = bridgeFactory
        self.usesLiveBridge = usesLiveBridge
        let resolvedData = dataDirectory ?? registry?.fileURL.deletingLastPathComponent().path
        let resolvedHome = Self.resolvedHomeDirectory()
        let resolvedUserSshConfig = userSshConfig
            ?? (resolvedHome as NSString).appendingPathComponent(".ssh/config")
        // Found when an entry is written: looking for it reads the disk.
        let ravinePath: @Sendable () -> String = { ravineProgramPath ?? Self.defaultRavineProgramPath() }
        let appRavinePath = ravineProgramPath ?? Self.defaultAppRavinePath()

        let fallbackData = resolvedData ?? ""
        let sshReaderOp = Self.makeLocalOp(sshIncludeReader, fallback: .installed(dataDirectory: fallbackData), arg: dataDirectory) {
            dir throws(RavineError) in try readLocalSshIncludeState(dataDirectory: dir, userSshConfig: resolvedUserSshConfig)
        }
        self.sshIncludeReaderOp = sshReaderOp

        // With no data directory there is no include to read.
        self.isCheckingLocalSsh = sshIncludeReader != nil || dataDirectory != nil
        self.localSshInclude = sshIncludeReader == nil && dataDirectory == nil
            ? .installed(dataDirectory: fallbackData) : .absent(dataDirectory: fallbackData)

        self.sshIncludeInstallerOp = Self.makeLocalOp(sshIncludeInstaller, fallback: .installed(dataDirectory: fallbackData), arg: dataDirectory) {
            dir throws(RavineError) in try installLocalSshInclude(dataDirectory: dir, userSshConfig: resolvedUserSshConfig)
        }
        self.sshIncludeUninstallerOp = Self.makeLocalOp(sshIncludeUninstaller, fallback: .absent(dataDirectory: fallbackData), arg: dataDirectory) {
            dir throws(RavineError) in try uninstallLocalSshInclude(dataDirectory: dir, userSshConfig: resolvedUserSshConfig)
        }

        let fallbackCliState = LocalCliLinkState(
            status: .absent, linkPath: "/opt/homebrew/bin/ravine", targetPath: nil, dirOnPath: false)
        let cliReaderOp = Self.makeLocalOp(cliLinkReader, fallback: fallbackCliState) {
            _ throws(RavineError) in try RavineClient.readCliLinkState(appRavinePath: appRavinePath, homeDir: resolvedHome)
        }
        let ofThisApp: @Sendable (@escaping CliLinkOp) -> CliLinkOp = { op in
            { op().map { Self.linkOfThisApp($0, program: appRavinePath) } }
        }
        self.cliLinkReaderOp = ofThisApp(cliReaderOp)
        self.cliLinkState = fallbackCliState
        self.cliLinkInstallerOp = ofThisApp(Self.makeLocalOp(cliLinkInstaller, fallback: fallbackCliState) {
            _ throws(RavineError) in try RavineClient.installCliLink(appRavinePath: appRavinePath, homeDir: resolvedHome)
        })
        self.cliLinkRemoverOp = ofThisApp(Self.makeLocalOp(cliLinkRemover, fallback: fallbackCliState) {
            _ throws(RavineError) in try RavineClient.removeCliLink(appRavinePath: appRavinePath, homeDir: resolvedHome)
        })

        // Sync spawns SSH to the remote host, so enable the default live syncer only when an
        // explicit dataDirectory was given or a syncer was passed.
        self.hostSshSyncer = Self.makeHostSshOp(
            hostSshSyncer, dataDir: dataDirectory,
            call: { dir, host throws(RavineError) in
                try syncHostSsh(dataDirectory: dir, hostName: host, ravinePath: ravinePath(), userSshConfig: resolvedUserSshConfig)
            },
            onFailure: { HostSshSyncResult(ok: false, error: "sync_failed", message: $0) })
        // Drop is purely local filesystem work, so run it whenever the data directory is known.
        self.hostSshDropper = Self.makeHostSshOp(
            hostSshDropper, dataDir: resolvedData,
            call: { dir, host throws(RavineError) in
                try dropHostSsh(dataDirectory: dir, hostName: host, ravinePath: ravinePath(), userSshConfig: resolvedUserSshConfig)
            },
            onFailure: { HostSshDropResult(ok: false, error: "drop_failed", message: $0) })

        if let hostPlatformProber {
            self.hostPlatformProber = hostPlatformProber
        } else if usesLiveBridge {
            self.hostPlatformProber = { target throws(RavineError) in try probeHostPlatform(sshTarget: target) }
        } else {
            self.hostPlatformProber = nil
        }

        self.hasCustomServerChecker = serverChecker != nil
        self.hasCustomServerInstaller = serverInstaller != nil
        if let serverChecker { self.serverChecker = serverChecker }
        else { self.serverChecker = { t, d, v throws(RavineError) in try checkServer(sshTarget: t, remoteDataDir: d, localVersion: v) } }
        if let serverInstaller { self.serverInstaller = serverInstaller }
        else { self.serverInstaller = { t, d, v, b, p throws(RavineError) in try installServer(sshTarget: t, remoteDataDir: d, version: v, bundleDirectory: b, onProgress: p) } }
        if let serverUninstaller { self.serverUninstaller = serverUninstaller }
        else { self.serverUninstaller = { t, d throws(RavineError) in try uninstallServer(sshTarget: t, remoteDataDir: d) } }
        self.bundleDirectoryProvider = bundleDirectoryProvider ?? { FleetStore.defaultLinuxBundleDirectory() }

        self.nowNs = nowNs
        self.awakeNs = awakeNs
        self.recheckAfter = recheckAfter
        self.versionProbeRetry = versionProbeRetry
        self.syncAgainAfter = syncAgainAfter

        windows[.local] = WindowState(host: .local, defaults: defaults, tracer: tracer)

        // `~/.ssh/config` can be a link to a slow disk, and the CLI link is looked for along `PATH`.
        let sshRead = refreshLocalSshInclude(), cliRead = refreshCliLinkState()
        firstLocalSetupRead = Task {
            await sshRead.value
            await cliRead.value
        }

        if let registry {
            do {
                for entry in try registry.load() { attach(entry) }
                registryLoaded = true
            } catch {
                registryError = error
            }
        }
        for host in bridge.hosts where windows[host] == nil {
            windows[host] = makeWindow(for: host)
        }
        observeBridge()
    }

    /// Production convenience initializer: reads `hosts.json` from `dataDirectory` and opens a live
    /// `PresenterBridge` following this Mac's engine and every registered remote server.
    public convenience init(
        dataDirectory: String,
        registry: HostRegistry? = nil,
        userSshConfig: String? = nil,
        defaults: UserDefaults? = .standard,
        tracer: AppTracer? = nil,
        sshIncludeReader: SshIncludeReader? = nil,
        sshIncludeInstaller: SshIncludeReader? = nil,
        sshIncludeUninstaller: SshIncludeReader? = nil,
        cliLinkReader: CliLinkReader? = nil,
        cliLinkInstaller: CliLinkReader? = nil,
        cliLinkRemover: CliLinkReader? = nil,
        hostSshSyncer: HostSshSyncer? = nil,
        hostSshDropper: HostSshDropper? = nil,
        hostPlatformProber: HostPlatformProber? = nil,
        serverChecker: ServerChecker? = nil,
        serverInstaller: ServerInstaller? = nil,
        serverUninstaller: ServerUninstaller? = nil,
        bundleDirectoryProvider: BundleDirectoryProvider? = nil,
        ravineProgramPath: String? = nil,
        localVersion: String? = nil
    ) throws(RavineError) {
        let resolvedRegistry = registry ?? HostRegistry(dataDirectory: dataDirectory)
        let initialServers = (try? resolvedRegistry.load()) ?? []
        let bridge = try PresenterBridge(dataDirectory: dataDirectory, servers: initialServers)
        self.init(
            bridge: bridge,
            registry: resolvedRegistry,
            dataDirectory: dataDirectory,
            userSshConfig: userSshConfig,
            defaults: defaults,
            tracer: tracer,
            sshIncludeReader: sshIncludeReader,
            sshIncludeInstaller: sshIncludeInstaller,
            sshIncludeUninstaller: sshIncludeUninstaller,
            cliLinkReader: cliLinkReader,
            cliLinkInstaller: cliLinkInstaller,
            cliLinkRemover: cliLinkRemover,
            hostSshSyncer: hostSshSyncer,
            hostSshDropper: hostSshDropper,
            hostPlatformProber: hostPlatformProber,
            serverChecker: serverChecker,
            serverInstaller: serverInstaller,
            serverUninstaller: serverUninstaller,
            bundleDirectoryProvider: bundleDirectoryProvider,
            ravineProgramPath: ravineProgramPath,
            localVersion: localVersion,
            bridgeFactory: { servers throws(RavineError) in try PresenterBridge(dataDirectory: dataDirectory, servers: servers) },
            usesLiveBridge: true)
    }

    // -----------------------------------------------------------------------------------------
    // Hosts & per-host windows
    // -----------------------------------------------------------------------------------------

    /// This Mac, then each registered or followed remote host in sorted order.
    public var hosts: [HostID] {
        var all: Set<HostID> = [.local]
        for entry in remoteHosts { all.insert(entry.id) }
        for host in bridge.hosts { all.insert(host) }
        return all.sorted()
    }

    /// Hosts currently followed by `bridge`, ordered with `.local` first.
    public var followedHosts: [HostID] { bridge.hosts }

    /// The `WindowState` of the currently selected host.
    public var selectedWindow: WindowState { window(for: selectedHost) }

    /// Returns the per-host `WindowState` for `host`, creating it lazily when `host` is known.
    public func window(for host: HostID) -> WindowState {
        if let existing = windows[host] { return existing }
        let created = makeWindow(for: host)
        if isKnownHost(host) { windows[host] = created }
        return created
    }

    /// What `bridge.fleet` currently reports for `host`; nil while not followed or before first read.
    public func hostState(for host: HostID) -> PresenterHost? { bridge.host(host) }

    private func makeWindow(for host: HostID) -> WindowState {
        switch host {
        case .local:
            return WindowState(host: .local, defaults: defaults, tracer: tracer)
        case .remote(let name):
            return WindowState(host: host, defaults: defaults, peerTabOrderKey: "ravine.peerTabOrder.\(name)")
        }
    }

    private func isKnownHost(_ host: HostID) -> Bool {
        if host == .local { return true }
        if remoteHosts.contains(where: { $0.id == host }) { return true }
        return bridge.hosts.contains(host)
    }

    private func hasRemoteHost(_ name: String) -> Bool {
        remoteHosts.contains(where: { $0.name == name })
    }

    /// The notices the window shows: those of the selected server, newest last, and before them
    /// every other server's notice of a computer paused for its disk. Such a notice names its server
    /// and asks for a resume, which nobody would know of until they chose that server.
    public var notices: [FleetNotice] {
        let shown = isKnownHost(selectedHost) ? selectedHost : .local
        let elsewhere = hosts.filter { $0 != shown }.flatMap { host in
            window(for: host).toasts.items.filter { $0.about != nil }.map { FleetNotice(host: host, item: $0) }
        }
        return elsewhere + window(for: shown).toasts.items.map { FleetNotice(host: shown, item: $0) }
    }

    public func entry(for host: HostID) -> HostEntry? {
        guard case .remote(let name) = host else { return nil }
        return remoteHosts.first { $0.name == name }
    }

    public func reachability(of host: HostID) -> HostReachability {
        if case .updating(let from, let to) = serverUpdateState[host] {
            return .updating(from: from, to: to)
        }
        guard isKnownHost(host) else { return .offline(lastSeenNs: nil) }
        let seen = lastSeenNs[host] ?? entry(for: host)?.lastSeenNs
        if presenterErrors[host] != nil { return .offline(lastSeenNs: seen) }
        guard bridge.host(host) != nil else { return .connecting }
        let connState = bridge.connectionState(on: host)
        if case .disconnected(let error) = connState {
            if case .updateFailed(let from, let to, let needs, let why) = serverUpdateState[host], let error, Self.isVersionUnsupportedError(error) {
                return .updateFailed(from: from, to: to, needs: needs, why: why)
            }
            // It is this Mac that is newer: the server is updated at a later try.
            if case .older = serverUpdateState[host], let error, Self.isVersionUnsupportedError(error) { return .connecting }
            if case .otherEngine = serverUpdateState[host], let error, Self.isVersionUnsupportedError(error) {
                return .otherEngine(version: localVersion)
            }
            if case .newer(let remoteVersion) = serverUpdateState[host] {
                let remote = remoteVersion.flatMap { $0 != localVersion ? $0 : nil }
                return .updateMacApp(localVersion: localVersion, remoteVersion: remote)
            }
            if let error, Self.isVersionUnsupportedError(error) { return .noSharedProtocol(localVersion: localVersion) }
        }
        return HostReachability(connState, lastSeenNs: seen)
    }

    /// The badge of `host` in the list of servers: how it is reached, or what became of its update where
    /// that says more.
    public func badge(of host: HostID) -> String {
        let reach = reachability(of: host)
        switch reach {
        case .live:
            guard let failed = failedUpdates[host] else { break }
            return HostReachability.updateFailed(from: failed.from, to: failed.to, needs: failed.needs, why: failed.why).badge()
        case .offline where cutUpdates.contains(host): return "Update cut"
        default: break
        }
        return reach.badge()
    }

    private static func isVersionUnsupportedError(_ error: RavineError) -> Bool {
        switch error {
        case .failed(.versionUnsupported, _), .unsupportedVersion: true
        default: false
        }
    }

    private func isVersionUnsupportedDisconnected(_ host: HostID) -> Bool {
        guard let h = bridge.host(host), case .disconnected(let error?) = h.connectionState else { return false }
        return Self.isVersionUnsupportedError(error)
    }

    /// Whether an action may be sent to `host` now.
    public func canAct(on host: HostID) -> Bool { reachability(of: host).isLive }

    /// The system the host runs, once it was reached (or cached in `hosts.json`).
    public func platform(of host: HostID) -> RemotePlatform? {
        switch host {
        case .local: .mac
        case .remote: observedPlatforms[host] ?? entry(for: host)?.cachedPlatform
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
    /// grow` run on that host over SSH, with a terminal for its questions, once the person put the new size
    /// in place of `SIZE_IN_GIB`. Growing is root's alone; the program and the data folder are named, since
    /// a command over SSH has not `~/.local/bin` in its path, and root's own data folder is another one.
    /// `size` is the new size as the person typed it: it goes into the command only when it is a whole
    /// number of GiB above zero.
    public func storeGrowCommand(for host: HostID, size: String = "") -> String? {
        guard let entry = entry(for: host) else { return nil }
        let ravine = entry.remoteRavinePath ?? "$HOME/.local/bin/ravine"
        let data = entry.remoteDataDir ?? "$HOME/.local/share/ravine"
        let typed = size.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = typed.utf8.allSatisfy { (0x30...0x39).contains($0) }
        let gib = digits ? UInt32(typed).flatMap { $0 > 0 ? String($0) : nil } : nil
        return "ssh -t \(entry.sshTarget) 'sudo \"\(ravine)\" store grow \(gib ?? "SIZE_IN_GIB") --data \"\(data)\"'"
    }

    /// Registers a remote host in `hosts.json` and starts following it through `bridge`, unless the
    /// remote hosts were stopped before it was written.
    public func addHost(_ entry: HostEntry) async throws(HostRegistryError) {
        if hasRemoteHost(entry.name) { throw .duplicate(entry.name) }
        hostChanges.enter()
        defer { hostChanges.leave() }
        // The host that had the name goes first: its last sync and the removal of its SSH entries,
        // which are kept by name, would undo this one's.
        while let ending = removals[entry.name] {
            _ = await ending.value
            if removals[entry.name] == ending { removals[entry.name] = nil }
        }
        if hasRemoteHost(entry.name) { throw .duplicate(entry.name) }
        var stamped = entry
        if let registry {
            let now = nowNs()
            stamped = try await Self.runBlockingIO { () throws(HostRegistryError) in try registry.add(entry, nowNs: now) }
        } else {
            try Self.noServers.checkAdding(entry)
            stamped.addedAtNs = entry.addedAtNs ?? nowNs()
        }
        noteRegistryWritten()
        registryChanges += 1
        // `rereadRegistry` can have found it in the file first.
        guard !remoteHostsStopped, !hasRemoteHost(entry.name) else { return }
        attach(stamped)
        if started { handleBridgeUpdate() }
    }

    /// Stops following a remote host, takes it out of `hosts.json`, and removes its kept SSH
    /// entries from `remote.conf`. Its engine and computers are left as they are. Asked again while
    /// the host is being removed, it waits for that removal and ends as it does.
    public func removeHost(_ name: String) async throws(HostRegistryError) {
        let removal: Task<Result<Void, HostRegistryError>, Never>
        if let underWay = removals[name] {
            removal = underWay
        } else {
            guard entry(for: .remote(name)) != nil else { throw .unknown(name) }
            removal = beginRemoval(of: name)
        }
        let outcome = await removal.value
        if removals[name] == removal { removals[name] = nil }
        try outcome.get()
    }

    private func beginRemoval(of name: String, isInFile: Bool = true) -> Task<Result<Void, HostRegistryError>, Never> {
        let removal: Task<Result<Void, HostRegistryError>, Never> = Task {
            do throws(HostRegistryError) { return .success(try await takeOut(name, isInFile: isInFile)) }
            catch { return .failure(error) }
        }
        removals[name] = removal
        return removal
    }

    /// Reads `hosts.json` again, which `ravine` changes too: a server it added is followed from now on, one
    /// it took out no longer is, and one it gave another address is reached there. A file that cannot be read,
    /// or not whole, takes no server away.
    @discardableResult public func rereadRegistry() -> Task<Void, Never> {
        if let registryReread { return registryReread }
        let task = Task {
            defer { registryReread = nil }
            guard let registry else { return }
            var changes: UInt64
            var found: Result<(hosts: [HostEntry], whole: Bool), HostRegistryError>
            repeat {
                changes = registryChanges
                found = await Self.runBlockingIO(on: registryQueue) {
                    Result { () throws(HostRegistryError) in try registry.read() }
                }
            } while changes != registryChanges
            guard !remoteHostsStopped else { return }
            switch found {
            case .failure(let error): registryError = error
            case .success(let file):
                registryLoaded = true
                if case .unreadable = registryError { registryError = nil }
                await follow(file.hosts, isWhole: file.whole, readAt: changes)
            }
        }
        registryReread = task
        return task
    }

    /// Follows the servers `hosts.json` named when `registryChanges` was `readAt`; it stops at a change this app
    /// makes meanwhile, which the next read has.
    private func follow(_ hosts: [HostEntry], isWhole: Bool, readAt: UInt64) async {
        let named = Dictionary(hosts.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for held in remoteHosts where removals[held.name] == nil {
            guard registryChanges == readAt else { return }
            let now = named[held.name]
            guard now.map({ $0.sshTarget != held.sshTarget || $0.remoteDataDir != held.remoteDataDir }) ?? isWhole else { continue }
            let removal = beginRemoval(of: held.name, isInFile: false)
            _ = await removal.value
            if removals[held.name] == removal { removals[held.name] = nil }
        }
        for entry in hosts where removals[entry.name] == nil && !hasRemoteHost(entry.name) {
            guard !remoteHostsStopped, registryChanges == readAt else { return }
            attach(entry)
            if started { handleBridgeUpdate() }
        }
    }

    /// `isInFile` is false for one that `hosts.json` no longer names, or names at another address.
    private func takeOut(_ name: String, isInFile: Bool) async throws(HostRegistryError) {
        hostChanges.enter()
        defer { hostChanges.leave() }
        if let registry, isInFile {
            do throws(HostRegistryError) {
                try await Self.runBlockingIO { () throws(HostRegistryError) in try registry.remove(name: name) }
            } catch .unknown {
                // `ravine` took it out of the file while the app followed it.
            }
        }
        guard let index = remoteHosts.firstIndex(where: { $0.name == name }) else { throw .unknown(name) }
        if isInFile {
            noteRegistryWritten()
            registryChanges += 1
        }
        let host = HostID.remote(name)
        let inflightSyncs = [syncTasks.removeValue(forKey: name), abandonedSyncs.removeValue(forKey: name)]
        for sync in inflightSyncs { sync?.cancel() }
        syncDirty.remove(name)
        syncsAgain.removeValue(forKey: name)?.next.cancel()
        updateTasks.removeValue(forKey: name)?.cancel()
        attemptedAutoUpdateVersions.removeValue(forKey: name)
        timesReached.removeValue(forKey: name)
        updateEndKnown(name)
        versionProbeTasks.removeValue(forKey: name)?.cancel()
        nextVersionChecks.removeValue(forKey: name)
        platformProbeTasks.removeValue(forKey: name)?.cancel()
        sshSyncErrors[host] = nil
        serversWithNamesTaken.remove(host)
        observedPlatforms[host] = nil
        observedArchs[host] = nil
        remoteVersions[host] = nil
        serverUpdateState[host] = nil
        failedUpdates[host] = nil
        cutUpdates.remove(host)
        cutLooks.removeValue(forKey: name)?.cancel()
        hostObs.removeValue(forKey: host)
        seenEndedActions.removeValue(forKey: host)
        seenFailedOps.removeValue(forKey: host)
        if selectedHost == host { selectedHost = .local }
        remoteHosts.remove(at: index)
        windows.removeValue(forKey: host)
        lastSeenNs[host] = nil
        slept[host] = nil
        presenterErrors[host] = nil
        if !bridge.isClosed {
            do throws(RavineError) { try bridge.unfollow(host) } catch {
                // The fleet has no such host any more, and so nobody to say it to.
            }
        }
        for sync in inflightSyncs { await sync?.value }
        if let dropper = hostSshDropper {
            _ = await Self.runBlockingIO { dropper(name) }
        }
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

    /// Runs synchronously blocking `FleetStore` I/O on `fleetIO`, or a queue that targets it, off
    /// Swift's cooperative thread pool, resuming directly on the main actor.
    private static func runBlockingIO<T: Sendable, E: Error>(
        on queue: DispatchQueue = fleetIO,
        _ work: @escaping @Sendable () throws(E) -> T
    ) async throws(E) -> T {
        let outcome: Result<T, E> = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Result { () throws(E) -> T in try work() })
            }
        }
        return try outcome.get()
    }

    private func attach(_ entry: HostEntry) {
        if windows[entry.id] == nil { windows[entry.id] = makeWindow(for: entry.id) }
        remoteHosts.append(entry)
        remoteHosts.sort { $0.name < $1.name }
        if let seen = entry.lastSeenNs { lastSeenNs[entry.id] = seen }
        if let cached = entry.cachedPlatform { observedPlatforms[entry.id] = cached }
        followInBridge(entry)
    }

    // -----------------------------------------------------------------------------------------
    // Bridge lifecycle & observation
    // -----------------------------------------------------------------------------------------

    /// Reopens `bridge` using `bridgeFactory` when it was closed (for example, after a user chooses
    /// "Stay Open" following a failed "Stop Computers and Quit").
    public func reopenBridge() throws(RavineError) {
        guard bridge.isClosed, let bridgeFactory else { return }
        let fresh = try bridgeFactory(remoteHosts)
        bridge = fresh
        presenterErrors.removeAll()
        hostObs.removeAll()
        seenEndedActions.removeAll()
        seenFailedOps.removeAll()
        isObservingBridge = false
        syncSelectedView()
        observeBridge()
    }

    /// Whether a try to start this Mac's engine is under way.
    var isStartingLocalEngine: Bool { localEngineTry != nil }

    /// Connects to `host` again now, without waiting for the next try. This Mac's engine is started first
    /// where none runs: nothing else would answer.
    public func reconnect(_ host: HostID) {
        guard !bridge.isClosed else { return }
        try? bridge.reconnect(host)
        guard host == .local else { return }
        localEngineWait?.cancel()
        localEngineWait = nil
        startLocalEngine()
    }

    /// Has this Mac's engine started where none answers, and connects to it. While it stays away, another try
    /// follows each time `retryAfter` is over: one that ended, or was slow to answer, is not given up on.
    private func startLocalEngine() {
        guard let starter = localEngineStarter, localEngineTry == nil, localEngineWait == nil, !bridge.isClosed else { return }
        let launched: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.localEngineIsLaunched() }
        }
        localEngineTry = Task { @MainActor [weak self] in
            var failure: RavineError?
            do throws(RavineError) { try await starter.start(launched) } catch { failure = error }
            guard let self, !Task.isCancelled else { return }
            localEngineTry = nil
            guard !bridge.isClosed, !isLocalLive else { return }
            bridge.localStartError = failure
            if failure == nil { try? bridge.reconnect(.local) }
            localEngineWait = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: starter.retryAfter) } catch { return }
                guard let self else { return }
                localEngineWait = nil
                if !isLocalLive { startLocalEngine() }
            }
        }
    }

    /// An engine was launched and is waited for: it is starting, whatever the presenter finds until it answers.
    private func localEngineIsLaunched() {
        if isStartingLocalEngine, !bridge.isClosed, !isLocalLive { bridge.localStartError = .stillStarting }
    }

    private var isLocalLive: Bool { bridge.host(.local)?.phase == .live }

    /// Starts this Mac's engine no more, as while the app quits.
    public func stopStartingLocalEngine() {
        localEngineStarter = nil
        localEngineTry?.cancel()
        localEngineTry = nil
        localEngineWait?.cancel()
        localEngineWait = nil
    }

    /// Has `bridge` follow `entry` by its current `presenterConfig`. Where it cannot, `presenterErrors`
    /// records why.
    private func followInBridge(_ entry: HostEntry) {
        guard !bridge.isClosed else { return }
        do throws(RavineError) {
            try bridge.follow(entry.id, entry.presenterConfig)
            if presenterErrors[entry.id] != nil { presenterErrors[entry.id] = nil }
        } catch {
            presenterErrors[entry.id] = error
        }
    }

    private func syncSelectedView() {
        guard !bridge.isClosed, isKnownHost(selectedHost), bridge.hosts.contains(selectedHost) else { return }
        try? window(for: selectedHost).syncView(to: bridge, host: selectedHost)
    }

    private func reconcileSelectedWindow() {
        guard let shown = bridge.shownHost, shown == selectedHost else { return }
        window(for: shown).reconcile(with: bridge.projection)
    }

    private func observeBridge() {
        guard !isObservingBridge, !bridge.isClosed else { return }
        isObservingBridge = true
        let observed = bridge
        withObservationTracking {
            handleBridgeUpdate()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.bridge === observed else { return }
                self.isObservingBridge = false
                self.observeBridge()
            }
        }
    }

    /// Pulls pending updates from `bridge` synchronously and runs all host state-machine reactions.
    public func sync() {
        bridge.sync()
        handleBridgeUpdate()
    }

    private func handleBridgeUpdate() {
        _ = bridge.fleet
        _ = bridge.projection
        _ = bridge.actions
        _ = bridge.activity
        _ = bridge.isClosed

        if let shown = bridge.shownHost {
            let win = window(for: shown)
            win.reconcile(with: bridge.projection)
            reconcileActionToasts(on: shown, into: win)
            if let seq = bridge.projection?.seq {
                var obs = hostObs[shown] ?? HostObservation()
                if obs.lastProjectionSeq != seq {
                    if slept[shown] != nil { slept[shown]?.heardNs = nowNs() }
                    obs.lastProjectionSeq = seq
                    hostObs[shown] = obs
                }
            }
        }

        for host in hosts {
            guard let h = bridge.host(host) else { continue }
            if host != bridge.shownHost {
                reconcileNonSelectedPauseToasts(host: host, presenterHost: h)
            }
            reconcileHostTransitions(host: host, presenterHost: h)
        }
    }

    private func reconcileNonSelectedPauseToasts(host: HostID, presenterHost h: PresenterHost) {
        var obs = hostObs[host] ?? HostObservation()
        let win = window(for: host)
        if let history = h.history, obs.lastHistory != history {
            obs.lastHistory = history
            obs.pauseTold = []
        }
        let computers = h.computers ?? []
        let pausedById = Dictionary(computers.compactMap { c in c.pauseCause.map { (c.id, (c.name, $0)) } }, uniquingKeysWith: { a, _ in a })
        for item in win.toasts.items {
            if case .paused(let id) = item.about, pausedById[id] == nil {
                win.dismissToast(item.id)
            }
        }
        obs.pauseTold = obs.pauseTold.filter { pausedById[$0] != nil }
        for (id, (name, cause)) in pausedById {
            if obs.pauseTold.insert(id).inserted {
                win.pushToast(.warning, UserText.paused(name, for: cause, on: host), about: .paused(computer: id))
            }
        }
        hostObs[host] = obs
    }

    private func reconcileActionToasts(on host: HostID, into win: WindowState) {
        let activity = bridge.activity
        var seen = seenEndedActions[host] ?? []
        for raw in activity.ended where seen.insert(raw.id).inserted {
            guard let ended = bridge.actions[ActionID(value: raw.id)], case .ended(let finished) = ended else { continue }
            switch finished.end {
            case .done(let accepted):
                if let details = accepted.secretDetails, let placeholder = details.placeholder {
                    win.pushToast(
                        .success, UserText.placeholderReady(name: details.secretName),
                        detail: ToastItem.CopyableDetail(title: "Placeholder", text: placeholder))
                }
            case .refused(let error):
                let notSent = error.code == .handleClosed || error.code == .historyChanged
                win.pushToast(notSent ? .warning : .error, host.placed(bridge.text(of: finished) ?? error.userMessage))
            case .failed(let code):
                let fallback = host.placed(bridge.text(of: finished) ?? UserText.operationFailed(code))
                if (finished.kind == .setUpComputer || finished.kind == .setUpComputerWithCopyIn),
                   code == .driverFailed, host == .local,
                   let diagnostic = bridge.fleet.baseImageStatus?.failureDiagnostic
                {
                    win.pushToast(.error, diagnostic)
                } else {
                    win.pushToast(.error, fallback)
                }
            case .unknown:
                win.pushToast(.warning, UserText.unknownActionOutcome)
            }
        }
        seenEndedActions[host] = seen

        var seenFailed = seenFailedOps[host] ?? []
        for failed in activity.failed where !failed.isWaitedFor && seenFailed.insert(failed.op).inserted {
            if failed.kind == .openLink, failed.code != .outcomeUnknown {
                win.pushToast(.error, UserText.linkNotOpened(in: failed.computer.flatMap { bridge.computerName($0, on: host) }))
            }
        }
        seenFailedOps[host] = seenFailed
    }

    private func reconcileHostTransitions(host: HostID, presenterHost h: PresenterHost) {
        var obs = hostObs[host] ?? HostObservation()
        let state = h.connectionState
        let isLive = state.isLive

        if isLive != obs.wasLive {
            if isLive || obs.wasLive {
                // Found lost a while after this Mac woke: it was last seen as the Mac went to sleep, or as
                // something came from it since.
                if !isLive, let slept = slept[host], mayBeGoneSince(slept) {
                    if let heard = slept.heardNs { noteSeen(host, at: heard) }
                } else {
                    noteSeen(host)
                }
            }
            slept[host] = nil
        }

        if host == .local {
            if isLive, !obs.wasLive {
                onLocalLive?()
                bridge.localStartError = nil
                localEngineWait?.cancel()
                localEngineWait = nil
            } else if h.phase == .disconnected {
                startLocalEngine()
            }
        }

        let updating = if case .remote(let name) = host { updateTasks[name] != nil } else { false }
        if case .disconnected(let error?) = state {
            obs.wasRefused = Self.isVersionUnsupportedError(error)
            if !obs.wasRefused, case .remote(let name) = host { lookForCutInstall(on: name) }
        }
        if !updating, case .disconnected(let error?) = state, Self.isVersionUnsupportedError(error) {
            let asks: Bool
            switch serverUpdateState[host] {
            case .newer: asks = false
            // Someone else may update it since.
            case .older, .updateFailed, .otherEngine: asks = true
            case .unread, .same, .updating, nil:
                remoteVersions[host] = nil
                serverUpdateState[host] = .unread
                asks = true
            }
            if asks, started, case .remote(let name) = host {
                scheduleNewerVersionProbeIfNeeded(for: name)
            }
        }

        if isLive, !obs.wasLive, case .remote(let name) = host {
            timesReached[name, default: 0] += 1
            nextVersionChecks.removeValue(forKey: name)
            versionProbeTasks.removeValue(forKey: name)?.cancel()
            cutLooks.removeValue(forKey: name)?.cancel()
            cutUpdates.remove(host)
            // One that shares a protocol again has another Ravine than the one that was not updated.
            if obs.wasRefused { failedUpdates[host] = nil } else if started { recheckFailedUpdate(of: name) }
            obs.wasRefused = false
            switch serverUpdateState[host] {
            case .newer, .unread, .older, .updateFailed, .otherEngine: serverUpdateState[host] = .same
            case .same, .updating, nil: break
            }
            if let computers = h.computers {
                obs.lastComputers = computers.map { ComputerSyncKey(id: $0.id, name: $0.name, state: $0.state) }
            }
            if started {
                schedulePlatformProbeIfNeeded(for: name)
                scheduleSshSync(for: name)
                scheduleAutoUpdateCheckIfNeeded(for: name)
            }
        }

        if case .remote(let name) = host, let computers = h.computers {
            let current = computers.map { ComputerSyncKey(id: $0.id, name: $0.name, state: $0.state) }
            let changed = obs.lastComputers != nil && obs.lastComputers != current
            if changed, slept[host] != nil { slept[host]?.heardNs = nowNs() }
            if obs.lastComputers != current { obs.lastComputers = current }
            if changed, isLive, started {
                scheduleSshSync(for: name)
            }
        }

        obs.wasLive = isLive
        hostObs[host] = obs
    }

    private func schedulePlatformProbeIfNeeded(for hostName: String) {
        let host = HostID.remote(hostName)
        guard observedPlatforms[host] == nil,
              entry(for: host)?.cachedPlatform == nil,
              platformProbeTasks[hostName] == nil,
              let prober = hostPlatformProber,
              let hostEntry = entry(for: host)
        else { return }
        let target = hostEntry.sshTarget
        platformProbeTasks[hostName] = Task { @MainActor [weak self] in
            defer { self?.platformProbeTasks.removeValue(forKey: hostName) }
            let answer = await Self.runBlockingIO { try? prober(target) }
            guard !Task.isCancelled, let self, self.hasRemoteHost(hostName), let answer else { return }
            if let plat = answer.platform { self.observedPlatforms[host] = plat }
            if let arch = answer.arch { self.observedArchs[host] = arch }
            if self.bridge.connectionState(on: host).isLive {
                self.noteSeen(host)
            }
        }
    }

    /// Runs a coalesced, off-MainActor SSH sync for `hostName` so `remote.conf` and pinned keys
    /// stay up to date as computers start, fork or are dropped.
    public func scheduleSshSync(for hostName: String) {
        syncsAgain.removeValue(forKey: hostName)?.next.cancel()
        syncSsh(for: hostName)
    }

    /// A computer that starts for the first time makes its host key as it boots, after its server said that it
    /// runs: until then the server has no entry to give of it, and no change tells that it has one. Nor does
    /// a change come after a sync that did not reach the server.
    private func syncSshLater(_ hostName: String, after result: HostSshSyncResult) {
        guard result.ok || result.error == "unreachable", canAct(on: .remote(hostName)),
              // One that does not run makes no key, however often its server is asked.
              bridge.host(.remote(hostName))?.computers?.contains(where: {
                  ($0.state == .starting || $0.state == .running) && !(result.ok && result.keyed.contains($0.id))
              }) == true
        else { return }
        let made = syncsAgain[hostName]?.made ?? 0
        guard made < syncAgainAfter.count else { return }
        let wait = syncAgainAfter[made]
        syncsAgain[hostName]?.next.cancel()
        syncsAgain[hostName] = (made + 1, true, Task { [weak self] in
            do { try await Task.sleep(for: wait) } catch { return }
            guard let self else { return }
            syncsAgain[hostName]?.waits = false
            guard canAct(on: .remote(hostName)) else { return }
            syncSsh(for: hostName)
        })
    }

    /// Whether no sync of `hostName` runs, waits for its turn, or is to be asked for again.
    func sshSyncsAreOver(for hostName: String) -> Bool {
        syncTasks[hostName] == nil && syncsAgain[hostName]?.waits != true
    }

    private func syncSsh(for hostName: String) {
        guard let syncer = hostSshSyncer, hasRemoteHost(hostName) else { return }
        if syncTasks[hostName] != nil {
            syncDirty.insert(hostName)
            return
        }
        syncTasks[hostName] = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let result = await Self.runBlockingIO { syncer(hostName) }
            guard let self, !Task.isCancelled else { return }
            if result.ok {
                await self.refreshLocalSshInclude().value
                guard !Task.isCancelled else { return }
            }
            self.syncTasks.removeValue(forKey: hostName)
            guard self.hasRemoteHost(hostName) else {
                self.syncDirty.remove(hostName)
                return
            }
            let host = HostID.remote(hostName)
            if result.error == "alias_collision" { self.serversWithNamesTaken.insert(host) } else if result.ok { self.serversWithNamesTaken.remove(host) }
            if result.ok {
                self.sshSyncErrors[host] = nil
            } else {
                self.sshSyncErrors[host] = result.message ?? result.error ?? "SSH sync failed."
            }
            if self.syncDirty.remove(hostName) != nil, self.canAct(on: host) {
                self.scheduleSshSync(for: hostName)
            } else {
                self.syncSshLater(hostName, after: result)
            }
        }
    }

    private func runSshSyncNow(for hostName: String) async {
        guard hostSshSyncer != nil, hasRemoteHost(hostName) else { return }
        if syncTasks[hostName] != nil {
            syncDirty.insert(hostName)
            while let task = syncTasks[hostName] { await task.value }
            if !canAct(on: .remote(hostName)), hasRemoteHost(hostName) {
                scheduleSshSync(for: hostName)
                while let task = syncTasks[hostName] { await task.value }
            }
            return
        }
        scheduleSshSync(for: hostName)
        while let task = syncTasks[hostName] { await task.value }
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
        return (8...10).contains(installedProtocol)
    }

    private nonisolated static func installFailureCopy(hostName: String, detail: String?) -> (title: String, detail: String) {
        let title = "Install failed on \(hostName)"
        guard let detail, !detail.isEmpty else { return (title, title + ".") }
        // One word is a name of the script's, and no sentence.
        return (title, detail.contains(" ") ? sentence(detail, hostName: hostName) : "\(title) (\(detail)).")
    }

    /// What the library says of "this server", as a sentence of its own that names `hostName`: here
    /// there can be several.
    private nonisolated static func sentence(_ said: String, hostName: String) -> String {
        let named = (said.prefix(1).uppercased() + said.dropFirst()).replacingOccurrences(of: "this server", with: hostName)
        return named.hasSuffix(".") ? named : named + "."
    }

    /// The words for an install that did not do what it was asked. The title of a reason says it alone
    /// when no sentence came with it.
    public nonisolated static func installFailureCopy(hostName: String, result: ServerInstallResult) -> (title: String, detail: String) {
        guard let reason = result.reason else { return installFailureCopy(hostName: hostName, detail: result.detail) }
        let title = switch reason {
        case .newerInstalled: "\(hostName) runs a newer Ravine"
        case .engineUnknown: "Ravine on \(hostName) is left as it is"
        case .changedMeanwhile: "Ravine on \(hostName) changed meanwhile"
        case .busy: "Another install is finishing on \(hostName)"
        case .noFlock: "flock is missing on \(hostName)"
        case .noSystemd: "systemctl --user does not answer on \(hostName)"
        case .wrongFiles: "The server files are not of this release"
        case .fileInWay: "File in the way on \(hostName)"
        case .diskFull: "The disk of \(hostName) is full"
        case .tarFailed: "Could not unpack files on \(hostName)"
        case .badManifest: "The list of files did not reach \(hostName) whole"
        case .missingArgs: "The home folder on \(hostName) is not known"
        case .wentBack, .noneRuns: "Ravine did not start on \(hostName)"
        case .systemdFailed: "systemd did not do as asked on \(hostName)"
        case .stillStarting: "Ravine on \(hostName) is still starting"
        case .unfinished: "The install on \(hostName) may still be finishing"
        case .puttingBack: "Ravine on \(hostName) is being put back"
        }
        guard let said = result.detail, !said.isEmpty else { return (title, title + ".") }
        return (title, sentence(said, hostName: hostName))
    }

    /// The server the Add server form names, with the name offered for it when none is typed.
    private func addCandidate(target: String, name: String?, remoteDataDir: String?) -> Result<HostEntry, HostRegistryError> {
        let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (trimmedName?.isEmpty == false ? trimmedName! : HostRegistry.inferName(from: trimmedTarget))
        let trimmedDir = remoteDataDir?.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = HostEntry(name: resolvedName, sshTarget: trimmedTarget, remoteDataDir: trimmedDir?.isEmpty == false ? trimmedDir : nil)
        if hasRemoteHost(resolvedName) { return .failure(.duplicate(resolvedName)) }
        return .success(candidate)
    }

    /// The list of a fleet that keeps none: macOS keeps this folder empty. A server is held to what every
    /// list takes all the same.
    private static let noServers = HostRegistry(dataDirectory: "/var/empty")

    /// Why `hosts.json` would not take `entry`, as it is now: `ravine` writes it too. Asked before
    /// anything is done on the server; the add itself asks again under the lock.
    private func refusal(of entry: HostEntry) async -> HostRegistryError? {
        let registry = registry ?? Self.noServers
        return await Self.runBlockingIO {
            do throws(HostRegistryError) {
                try registry.checkAdding(entry)
                return nil
            } catch { return error }
        }
    }

    /// Where Add server stops for a server that cannot be reached by the path of its `ravine`, which
    /// each connection starts, and for one that runs an engine whose release nothing tells: neither
    /// an install nor root would change that. One whose `ravine` is this Mac's release is added.
    private func leftAsItIs(_ check: ServerCheckResult, name: String) -> AddServerStage? {
        switch check.outcome {
        case .ready, .olderInstalled, .rootNeeded: break
        case .installed:
            guard let path = check.installedRavinePath, !SSHEndpoint.validRemoteDataDir(path) else { return nil }
            // A link in a home folder of such a name is at a path that cannot be used either.
            var home = check.homeDir
            while home.hasSuffix("/") { home.removeLast() }
            let link = home.isEmpty || SSHEndpoint.validRemoteDataDir(home)
            return .leftAsIs(
                title: "Ravine on \(name) cannot be started from here",
                detail: "Its ravine is at \(path), and " + (link
                    ? "only a path of letters, digits, ., _, - and / can be used. "
                        + "Put a link to it at ~/.local/bin/ravine, then check again."
                    : "the name of the home folder there cannot be used: only a path of letters, digits, ., _, - and / can."))
        case .newerInstalled, .unreachable, .unsupportedPlatform: return nil
        }
        guard check.hidesEngine else { return nil }
        // The one that runs can be newer than this Mac's: an update is asked for only of an older one.
        let next = check.installedVersion.map {
            "The ravine found there is \($0). If that is the release that runs, update Ravine there to \(localVersion). "
                + "If not, put the ravine of the release that runs there in ~/.local/bin. Then check again."
        } ?? "Put the ravine of the release that runs there in ~/.local/bin, then check again."
        return .leftAsIs(
            title: "Ravine on \(name) is left as it is",
            detail: "ravine-engine.service \(check.serviceActive ? "runs" : "is set up") there, and which release it starts could not be read. " + next)
    }

    /// Probes a remote server over SSH without changing anything on it.
    @discardableResult
    public func checkServerForAdd(target: String, name: String?, remoteDataDir: String?) async -> AddServerStage {
        addServerGeneration &+= 1
        let gen = addServerGeneration
        let candidate: HostEntry
        switch addCandidate(target: target, name: name, remoteDataDir: remoteDataDir) {
        case .success(let entry): candidate = entry
        case .failure(let error): addServerError = error.errorDescription; addServerStage = .target; return .target
        }
        if let refused = await refusal(of: candidate) {
            guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
            addServerError = refused.errorDescription; addServerStage = .target; return .target
        }
        guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
        addServerError = nil; addServerStage = .checking(target: candidate.sshTarget)
        let checker = serverChecker, version = localVersion
        let result: ServerCheckResult
        do {
            result = try await Self.runBlockingIO { () throws(RavineError) -> ServerCheckResult in
                try checker(candidate.sshTarget, candidate.remoteDataDir, version)
            }
        } catch {
            guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
            addServerError = error.userMessage; addServerStage = .unreachable(target: candidate.sshTarget); return addServerStage
        }

        guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
        if let left = leftAsItIs(result, name: candidate.name) {
            addServerLastCheck = result
            addServerStage = left
            return left
        }
        let stage: AddServerStage
        switch result.outcome {
        case .ready: addServerLastCheck = result; stage = .planReady(result)
        case .rootNeeded: addServerLastCheck = result; stage = .planRoot(result)
        case .installed: addServerLastCheck = result; stage = result.runsAsAsked ? .planInstalled(result) : .versionMismatch(result)
        case .olderInstalled:
            addServerLastCheck = result
            if result.platform == .mac {
                stage = Self.isProtocolCompatible(result.installedProtocol)
                    ? .planInstalled(result)
                    : .leftAsIs(
                        title: "\(candidate.name) runs Ravine \(result.installedVersion ?? "an older version")",
                        detail: "Update Ravine on \(candidate.name) to \(version), then check again.")
            } else {
                stage = .versionMismatch(result)
            }
        case .newerInstalled: addServerLastCheck = result; stage = .serverNewer(result)
        case .unreachable: stage = .unreachable(target: candidate.sshTarget)
        case .unsupportedPlatform: stage = .unsupportedPlatform(os: result.os, arch: result.arch)
        }
        addServerStage = stage
        return stage
    }

    /// Pushes and verifies the bundled Linux server files if needed, registers the server in
    /// `hosts.json`, and signs this Mac's SSH key with the server's CA.
    @discardableResult
    public func installAndAddServer(
        name: String, target: String, remoteDataDir: String?, check: ServerCheckResult,
        onProgress: @MainActor @escaping (ServerInstallProgress) -> Void = { _ in }
    ) async -> AddServerStage {
        addServerGeneration &+= 1
        let gen = addServerGeneration
        addServerSubmitting = true
        defer { if addServerGeneration == gen { addServerSubmitting = false } }

        let candidate: HostEntry
        switch addCandidate(target: target, name: name, remoteDataDir: remoteDataDir) {
        case .success(let entry): candidate = entry
        case .failure(let error): addServerError = error.errorDescription; addServerStage = .target; return .target
        }
        let resolvedName = candidate.name, trimmedTarget = candidate.sshTarget, resolvedDir = candidate.remoteDataDir
        if let refused = await refusal(of: candidate) {
            guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
            addServerError = refused.errorDescription; addServerStage = .target; return .target
        }
        guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
        addServerLastCheck = check

        if let left = leftAsItIs(check, name: resolvedName) {
            addServerStage = left
            return left
        }
        let skipsLinuxInstall = check.runsAsAsked
            || (check.platform == .mac && check.outcome == .olderInstalled && Self.isProtocolCompatible(check.installedProtocol))
        if skipsLinuxInstall {
            do {
                try await finishAddHost(
                    candidate: candidate, check: check, keptDataDir: check.keptDataDir, remoteRavinePath: check.installedRavinePath,
                    remoteVersion: check.installedVersion, markAutoUpdated: false, generation: gen)
                return addServerStage
            } catch {
                guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
                addServerError = error.errorDescription; addServerStage = .target; return .target
            }
        }
        if check.platform == .mac {
            let detail = "Automatic install supports Linux x86_64 servers. Update Ravine on \(resolvedName), then check again."
            addServerError = detail; addServerStage = .leftAsIs(title: "Update Ravine on \(resolvedName)", detail: detail)
            return addServerStage
        }
        let bundleURL = bundleDirectoryProvider()
        if bundleURL == nil && !hasCustomServerInstaller {
            let detail = "This build of Ravine does not include the Linux x86_64 server bundle."
            addServerError = detail; addServerStage = .failInstall(title: "Linux server files not bundled", detail: detail)
            return addServerStage
        }

        addServerError = nil
        let initial = ServerInstallProgress(phase: .programs, bytesSent: 0, bytesTotal: 0)
        addServerStage = .sending(initial); onProgress(initial)
        // The plan on screen can be old: another Mac can have set the server up since.
        let checker = serverChecker, installer = serverInstaller, version = localVersion, bundlePath = bundleURL?.path ?? ""
        let now = await Self.runBlockingIO { try? checker(trimmedTarget, resolvedDir, version) }
        guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
        guard let now, now.outcome != .unreachable else {
            addServerStage = .unreachable(target: trimmedTarget)
            return addServerStage
        }
        addServerLastCheck = now
        if let left = leftAsItIs(now, name: resolvedName) {
            addServerStage = left
            return left
        }
        switch now.outcome {
        case .newerInstalled:
            addServerStage = .serverNewer(now)
            return addServerStage
        case .installed where now.runsAsAsked:
            do {
                try await finishAddHost(
                    candidate: candidate, check: now, keptDataDir: now.keptDataDir, remoteRavinePath: now.installedRavinePath,
                    remoteVersion: now.installedVersion, markAutoUpdated: false, generation: gen)
            } catch {
                guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
                addServerError = error.errorDescription; addServerStage = .target
            }
            return addServerStage
        case .rootNeeded:
            addServerStage = .planRoot(now)
            return addServerStage
        case .unsupportedPlatform:
            addServerStage = .unsupportedPlatform(os: now.os, arch: now.arch)
            return addServerStage
        case .ready, .installed, .olderInstalled, .unreachable: break
        }
        let reportProgress: @Sendable (ServerInstallProgress) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.addServerGeneration == gen, case .sending = self.addServerStage else { return }
                self.addServerStage = .sending(progress); onProgress(progress)
            }
        }
        let result: ServerInstallResult
        do {
            result = try await Self.runBlockingIO { () throws(RavineError) -> ServerInstallResult in
                try installer(trimmedTarget, resolvedDir, version, bundlePath, reportProgress)
            }
        } catch {
            guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
            addServerError = error.userMessage; addServerStage = .unreachable(target: trimmedTarget); return addServerStage
        }
        guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
        switch result.outcome {
        case .ok:
            do {
                try await finishAddHost(
                    candidate: candidate, check: check, keptDataDir: result.keptDataDir,
                    remoteRavinePath: result.remoteRavinePath ?? check.installedRavinePath,
                    remoteVersion: version, markAutoUpdated: true, generation: gen)
                return addServerStage
            } catch {
                guard !Task.isCancelled, addServerGeneration == gen else { return addServerStage }
                addServerError = error.errorDescription; addServerStage = .target; return .target
            }
        case .hashMismatch: addServerStage = .failHash(file: result.failedFile ?? "unknown")
        case .serviceStartFailed:
            addServerStage = .failStart(
                journalCommand: result.journalCommand ?? "journalctl --user -u ravine-engine -n 50 --no-pager",
                detail: result.reason == nil && result.detail == nil
                    ? nil : Self.installFailureCopy(hostName: resolvedName, result: result).detail)
        case .unreachable: addServerError = result.detail; addServerStage = .unreachable(target: trimmedTarget)
        case .failed:
            let (title, detail) = Self.installFailureCopy(hostName: resolvedName, result: result)
            switch result.reason {
            // Another Mac updated it, or an install that was cut had: this one changed nothing.
            case .newerInstalled:
                let newer = now.newer(result.foundVersion)
                addServerLastCheck = newer; addServerStage = .serverNewer(newer)
            case .engineUnknown: addServerStage = .leftAsIs(title: title, detail: detail)
            case .unfinished, .puttingBack, .stillStarting: addServerStage = .installUnknown(title: title, detail: detail)
            case .busy, .changedMeanwhile, .noFlock, .noSystemd, .wrongFiles, .fileInWay, .diskFull, .tarFailed, .badManifest, .missingArgs,
                 .wentBack, .noneRuns, .systemdFailed, nil:
                addServerError = detail; addServerStage = .failInstall(title: title, detail: detail)
            }
        }
        return addServerStage
    }

    /// Registers a server that already has Ravine installed, skipping binary upload and signing
    /// this Mac's SSH key with the server's CA.
    public func addAlreadyInstalledServer(name: String, target: String, remoteDataDir: String?, check: ServerCheckResult) async throws {
        addServerGeneration &+= 1
        let gen = addServerGeneration
        addServerSubmitting = true
        defer { if addServerGeneration == gen { addServerSubmitting = false } }
        addServerLastCheck = check
        let candidate = try addCandidate(target: target, name: name, remoteDataDir: remoteDataDir).get()
        try await finishAddHost(
            candidate: candidate, check: check, keptDataDir: check.keptDataDir, remoteRavinePath: check.installedRavinePath,
            remoteVersion: check.installedVersion, markAutoUpdated: false, generation: gen)
    }

    private func finishAddHost(
        candidate: HostEntry, check: ServerCheckResult, keptDataDir: String?, remoteRavinePath: String?,
        remoteVersion: String?, markAutoUpdated: Bool, generation gen: UInt64
    ) async throws(HostRegistryError) {
        // With none asked for the service keeps the data folder it has, and is reached by no other.
        let kept = keptDataDir.flatMap { $0.isEmpty ? nil : $0 }
        try await addHost(HostEntry(
            name: candidate.name, sshTarget: candidate.sshTarget, remoteDataDir: candidate.remoteDataDir ?? kept,
            remoteRavinePath: remoteRavinePath, arch: check.arch.isEmpty ? nil : check.arch, os: check.os.isEmpty ? nil : check.os))
        let host = HostID.remote(candidate.name)
        if let remoteVersion { remoteVersions[host] = remoteVersion }
        serverUpdateState[host] = .same
        if markAutoUpdated, let remoteVersion { attemptedAutoUpdateVersions[candidate.name] = remoteVersion }
        await runSshSyncNow(for: candidate.name)
        guard !Task.isCancelled, addServerGeneration == gen else { return }
        addServerStage = .live(serverName: candidate.name)
    }

    /// Whether a server may be updated without a word: it is known to run an older release.
    private static func isUpdatable(_ check: ServerCheckResult) -> Bool {
        check.outcome == .olderInstalled && check.platform == .linux && check.runsOlder
    }

    private var hasServerFiles: Bool { hasCustomServerInstaller || bundleDirectoryProvider() != nil }
    private var canCheckServers: Bool { hasCustomServerChecker || usesLiveBridge }

    private func checkVersionLater(_ hostName: String) {
        nextVersionChecks[hostName] = ContinuousClock.now + recheckAfter
    }

    /// Asks a server again about its update once every `recheckAfter`, whether it is connected or not,
    /// until `updateEndKnown`.
    private func followUpdate(_ hostName: String) {
        guard updateFollowUps[hostName] == nil else { return }
        let wait = recheckAfter
        updateFollowUps[hostName] = Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled, let self else { return }
                await self.updateServer(hostName)
            }
        }
    }

    /// Ends the following of an update, and the count of its installs.
    private func updateEndKnown(_ hostName: String) {
        cutInstalls[hostName] = nil
        updateFollowUps.removeValue(forKey: hostName)?.cancel()
    }

    private func need(of check: ServerCheckResult, _ hostName: String) -> ServerNeed? {
        ServerNeed(check, hostName: hostName, version: localVersion, hasServerFiles: hasServerFiles)
    }

    /// Keeps the failed update of a server only while `check` finds it older.
    private func noteFailedUpdate(of hostName: String, _ check: ServerCheckResult) {
        let host = HostID.remote(hostName)
        if !check.cutInstall { cutUpdates.remove(host) }
        guard failedUpdates[host] != nil else { return }
        if check.runsOlder {
            failedUpdates[host]?.from = check.installedVersion
            failedUpdates[host]?.needs = need(of: check, hostName)
        } else {
            failedUpdates[host] = nil
        }
    }

    /// Asks a server whose update failed, as it connects, whether something else updated it since. It is
    /// not updated again unasked.
    private func recheckFailedUpdate(of hostName: String) {
        guard failedUpdates[.remote(hostName)] != nil, updateTasks[hostName] == nil, let hostEntry = entry(for: .remote(hostName)) else { return }
        let checker = serverChecker, version = localVersion
        Task { @MainActor [weak self] in
            let check = await Self.runBlockingIO { try? checker(hostEntry.sshTarget, hostEntry.remoteDataDir, version) }
            guard let self, self.hasRemoteHost(hostName), self.updateTasks[hostName] == nil,
                  let check, check.outcome != .unreachable else { return }
            self.noteFailedUpdate(of: hostName, check)
        }
    }

    /// A server whose install was cut can have no Ravine that runs, so nothing connects to it and nothing else
    /// says why it is offline.
    private func lookForCutInstall(on hostName: String) {
        let host = HostID.remote(hostName)
        guard started, cutLooks[hostName] == nil, platform(of: host) != .mac, hasServerFiles, canCheckServers else { return }
        let checker = serverChecker, version = localVersion, wait = recheckAfter
        cutLooks[hostName] = Task { @MainActor [weak self] in
            while true {
                do { try await Task.sleep(for: wait) } catch { return }
                // An update under way, or one that is followed up, finds it out itself.
                guard let self, let hostEntry = self.entry(for: host) else { return }
                if self.updateTasks[hostName] != nil || self.updateFollowUps[hostName] != nil { continue }
                let check = await Self.runBlockingIO { try? checker(hostEntry.sshTarget, hostEntry.remoteDataDir, version) }
                guard !Task.isCancelled else { return }
                guard let check, check.outcome != .unreachable else { continue }
                if check.cutInstall { self.cutUpdates.insert(host) }
                return
            }
        }
    }

    /// Shows a server that is not updated, by what `check` said of it.
    private func showUnupdated(_ hostName: String, _ check: ServerCheckResult) {
        updateEndKnown(hostName)
        checkVersionLater(hostName)
        noteFailedUpdate(of: hostName, check)
        let host = HostID.remote(hostName)
        if bridge.connectionState(on: host).isLive {
            remoteVersions[host] = check.installedVersion
            serverUpdateState[host] = .same
        } else if check.outcome == .newerInstalled {
            remoteVersions[host] = check.installedVersion
            serverUpdateState[host] = .newer(remoteVersion: check.installedVersion)
        } else if check.runsOlder {
            remoteVersions[host] = check.installedVersion
            // A later check of a server whose update failed says no more of why it did.
            let why: ServerInstallResult? = if case .updateFailed(_, _, _, let said) = serverUpdateState[host] { said } else { nil }
            serverUpdateState[host] = .updateFailed(
                from: check.installedVersion, to: localVersion,
                needs: need(of: check, hostName), why: why)
        } else if !check.tellsRunningEngine {
            remoteVersions[host] = nil
            serverUpdateState[host] = .unread
        } else if check.outcome == .installed {
            remoteVersions[host] = check.installedVersion
            serverUpdateState[host] = .otherEngine
        }
    }

    private func scheduleNewerVersionProbeIfNeeded(for hostName: String, initialDelay: Duration? = nil) {
        let host = HostID.remote(hostName)
        guard versionProbeTasks[hostName] == nil,
              updateFollowUps[hostName] == nil,
              canCheckServers,
              entry(for: host) != nil
        else { return }
        // Asked no more often when it does not answer either.
        if case .updateFailed = serverUpdateState[host], nextVersionChecks[hostName] == nil {
            checkVersionLater(hostName)
        }
        let checker = serverChecker, version = localVersion
        versionProbeTasks[hostName] = Task { @MainActor [weak self] in
            defer {
                if let self, !Task.isCancelled { self.versionProbeTasks.removeValue(forKey: hostName) }
            }
            if let initialDelay {
                do { try await Task.sleep(for: initialDelay) } catch { return }
            }
            while !Task.isCancelled {
                guard let self, self.hasRemoteHost(hostName) else { return }
                if let next = self.nextVersionChecks[hostName], ContinuousClock.now < next {
                    let delay = next - ContinuousClock.now
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard !Task.isCancelled, self.hasRemoteHost(hostName) else { return }
                }
                guard self.isVersionUnsupportedDisconnected(host), self.updateFollowUps[hostName] == nil else { return }
                switch self.serverUpdateState[host] {
                case .unread, .older, .updateFailed, .otherEngine: break
                case .same, .updating, .newer, nil: return
                }
                if case .updateFailed = self.serverUpdateState[host] { self.checkVersionLater(hostName) }
                guard let hostEntry = self.entry(for: host) else { return }
                let check = await Self.runBlockingIO { try? checker(hostEntry.sshTarget, hostEntry.remoteDataDir, version) }
                guard !Task.isCancelled, self.hasRemoteHost(hostName) else { return }
                guard self.isVersionUnsupportedDisconnected(host) else { return }
                guard let check, check.outcome != .unreachable else {
                    if self.nextVersionChecks[hostName] == nil {
                        do { try await Task.sleep(for: self.versionProbeRetry) } catch { return }
                    }
                    continue
                }
                switch self.serverUpdateState[host] {
                case .unread, .older, .updateFailed, .otherEngine: break
                case .same, .updating, .newer, nil: return
                }
                if Self.isUpdatable(check), self.attemptedAutoUpdateVersions[hostName] != version,
                   self.hasServerFiles {
                    // It is this Mac that is newer: the server is updated as any older one.
                    self.serverUpdateState[host] = .older(remoteVersion: check.installedVersion)
                    self.remoteVersions[host] = check.installedVersion
                    await self.updateServer(hostName)
                    if case .newer = self.serverUpdateState[host] { return }
                    if self.nextVersionChecks[hostName] == nil, self.updateFollowUps[hostName] == nil {
                        do { try await Task.sleep(for: self.versionProbeRetry) } catch { return }
                    }
                } else {
                    self.showUnupdated(hostName, check)
                    if case .newer = self.serverUpdateState[host] { return }
                }
            }
        }
    }

    private func scheduleAutoUpdateCheckIfNeeded(for hostName: String) {
        let host = HostID.remote(hostName)
        let version = localVersion
        guard platform(of: host) != .mac, attemptedAutoUpdateVersions[hostName] != version, updateTasks[hostName] == nil,
              hasCustomServerChecker || bundleDirectoryProvider() != nil,
              let hostEntry = entry(for: host) else { return }
        attemptedAutoUpdateVersions[hostName] = version
        let checker = serverChecker
        updateTasks[hostName] = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self?.updateTasks.removeValue(forKey: hostName) } }
            var answer: ServerCheckResult?
            var askedAt: UInt64?
            repeat {
                // Nothing was learned: the next connection asks again, or this one when it is new.
                if askedAt != nil, askedAt == self?.timesReached[hostName] {
                    self?.attemptedAutoUpdateVersions.removeValue(forKey: hostName)
                    return
                }
                askedAt = self?.timesReached[hostName]
                answer = await Self.runBlockingIO { try? checker(hostEntry.sshTarget, hostEntry.remoteDataDir, version) }
                guard !Task.isCancelled, let self, self.hasRemoteHost(hostName) else { return }
            } while answer == nil || answer?.outcome == .unreachable
            guard let self, let check = answer else { return }
            if let installed = check.installedVersion { self.remoteVersions[host] = installed }
            if Self.isUpdatable(check) {
                await self.performInPlaceUpdate(hostName: hostName, entry: hostEntry, fromVersion: check.installedVersion)
            } else {
                self.updateEndKnown(hostName)
            }
        }
    }

    /// Updates a registered Linux server in place to match `localVersion`.
    public func updateServer(_ name: String) async {
        let host = HostID.remote(name)
        guard let hostEntry = entry(for: host) else { return }
        if let existing = updateTasks[name] { await existing.value; return }
        attemptedAutoUpdateVersions[name] = localVersion
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performInPlaceUpdate(hostName: name, entry: hostEntry, fromVersion: self.remoteVersions[host])
        }
        updateTasks[name] = task
        await task.value
        if !task.isCancelled { updateTasks.removeValue(forKey: name) }
    }

    /// An update began and nothing was learned of how it stands. A server that cannot connect is asked
    /// again at its next try to; one that is connected, or that `mayBeDoneLater`, by `followUpdate`.
    /// `before` is what was known of it.
    private func updateUnanswered(_ hostName: String, fromVersion: String?, before: ServerVersionState?, mayBeDoneLater: Bool = false) {
        let host = HostID.remote(hostName)
        let live = bridge.connectionState(on: host).isLive
        attemptedAutoUpdateVersions[hostName] = nil
        nextVersionChecks[hostName] = nil
        if live || mayBeDoneLater { followUpdate(hostName) }
        if live {
            serverUpdateState[host] = .same
        } else if case .newer = before {
            serverUpdateState[host] = before
        } else {
            serverUpdateState[host] = fromVersion.map { .older(remoteVersion: $0) } ?? .same
        }
    }

    private func performInPlaceUpdate(hostName: String, entry hostEntry: HostEntry, fromVersion: String?) async {
        guard !Task.isCancelled else { return }
        let bundleURL = bundleDirectoryProvider()
        guard bundleURL != nil || hasCustomServerInstaller else { return }
        let host = HostID.remote(hostName), targetVersion = localVersion, before = serverUpdateState[host]
        // Another Mac can have updated it since it was last asked. It is shown as updating only once it
        // is known to be: a connected server takes no action meanwhile.
        let checker = serverChecker
        let check = await Self.runBlockingIO { try? checker(hostEntry.sshTarget, hostEntry.remoteDataDir, targetVersion) }
        guard !Task.isCancelled, hasRemoteHost(hostName) else { return }
        guard let check, check.outcome != .unreachable else {
            updateUnanswered(hostName, fromVersion: fromVersion, before: before)
            return
        }
        guard Self.isUpdatable(check) else {
            serverUpdateState[host] = .same
            // No update was tried: one is once root has done its part.
            if check.outcome == .rootNeeded { attemptedAutoUpdateVersions[hostName] = nil }
            showUnupdated(hostName, check)
            // Another Mac may have updated it to this release: it connects then.
            if check.outcome == .installed || serverUpdateState[host] == .same {
                nextVersionChecks[hostName] = nil
                try? bridge.reconnect(host)
            }
            if started, isVersionUnsupportedDisconnected(host) {
                if case .newer = serverUpdateState[host] {} else {
                    scheduleNewerVersionProbeIfNeeded(
                        for: hostName,
                        initialDelay: nextVersionChecks[hostName] == nil ? versionProbeRetry : nil)
                }
            }
            return
        }
        serverUpdateState[host] = .updating(from: check.installedVersion, to: targetVersion)
        let installer = serverInstaller, bundlePath = bundleURL?.path ?? ""
        let sent = Mutex(false)
        // Nobody asked for the service to be moved: one that has another data folder than the one this Mac
        // knows keeps it.
        let dataDir = check.servesDataDir ? hostEntry.remoteDataDir : nil
        let result = await Self.runBlockingIO {
            try? installer(hostEntry.sshTarget, dataDir, targetVersion, bundlePath) { progress in
                if progress.bytesSent > 0 { sent.withLock { $0 = true } }
            }
        }
        guard !Task.isCancelled, hasRemoteHost(hostName) else { return }
        if result?.outcome == .unreachable {
            // Tried again as a check without an answer is. One cut while the files were on their way
            // has them all to send again, so a server that keeps cutting it is given up on.
            if sent.withLock({ $0 }) { cutInstalls[hostName, default: 0] += 1 }
            if cutInstalls[hostName, default: 0] < Self.cutInstallsMax {
                updateUnanswered(hostName, fromVersion: check.installedVersion, before: before)
                return
            }
        }
        switch result?.reason {
        case .newerInstalled:
            // Another Mac updated it meanwhile, past this one's release: nothing was changed.
            serverUpdateState[host] = .same
            showUnupdated(hostName, check.newer(result?.foundVersion))
            return
        case .unfinished, .puttingBack, .stillStarting, .busy, .changedMeanwhile:
            // It may be done in a while, and the server is asked then. One that never is, is given up on.
            cutInstalls[hostName, default: 0] += 1
            if cutInstalls[hostName, default: 0] < Self.cutInstallsMax {
                updateUnanswered(hostName, fromVersion: check.installedVersion, before: before, mayBeDoneLater: true)
                return
            }
        case .engineUnknown, .noFlock, .noSystemd, .wrongFiles, .fileInWay, .diskFull, .tarFailed, .badManifest, .missingArgs,
             .wentBack, .noneRuns, .systemdFailed, nil: break
        }
        updateEndKnown(hostName)
        if result?.outcome == .ok {
            // Capture reachability before `keepPaths` may re-follow the host onto a fresh presenter connection.
            let wasLive = bridge.connectionState(on: host).isLive
            let wasVersionUnsupported = isVersionUnsupportedDisconnected(host)
            await keepPaths(of: hostEntry, ravinePath: result?.remoteRavinePath, keptDataDir: result?.keptDataDir)
            guard !Task.isCancelled, hasRemoteHost(hostName) else { return }
            remoteVersions[host] = targetVersion
            failedUpdates[host] = nil
            cutUpdates.remove(host)
            // Until it connects, the engine from before the install can be the one that runs.
            let live = wasLive || bridge.connectionState(on: host).isLive
            serverUpdateState[host] = live ? .same : .older(remoteVersion: check.installedVersion)
            nextVersionChecks[hostName] = nil
            try? bridge.reconnect(host)
            scheduleSshSync(for: hostName)
            if started, !live, wasVersionUnsupported || isVersionUnsupportedDisconnected(host) {
                scheduleNewerVersionProbeIfNeeded(for: hostName, initialDelay: versionProbeRetry)
            }
        } else {
            checkVersionLater(hostName)
            serverUpdateState[host] = .updateFailed(from: check.installedVersion, to: targetVersion, why: result)
            failedUpdates[host] = ServerUpdateFailure(from: check.installedVersion, to: targetVersion, needs: nil, why: result)
            cutUpdates.remove(host)
            if started, isVersionUnsupportedDisconnected(host) {
                scheduleNewerVersionProbeIfNeeded(for: hostName)
            }
        }
    }

    /// Reaches `host` from now on by what an install said of it, and writes that in `hosts.json`: where
    /// its `ravine` is, and the data folder its service kept, "" for the default one. A path no command can
    /// be given, which `hosts.json` refuses, is not kept: the server is reached as before.
    private func keepPaths(of host: HostEntry, ravinePath: String?, keptDataDir: String?) async {
        let ravinePath = ravinePath.flatMap { SSHEndpoint.validRemoteDataDir($0) ? $0 : nil }
        let keptDataDir = keptDataDir.flatMap { $0.isEmpty || SSHEndpoint.validRemoteDataDir($0) ? $0 : nil }
        guard ravinePath != nil || keptDataDir != nil, let index = remoteHosts.firstIndex(where: { $0.name == host.name }) else { return }
        var kept = remoteHosts[index]
        if let ravinePath { kept.remoteRavinePath = ravinePath }
        if let keptDataDir { kept.remoteDataDir = keptDataDir.isEmpty ? nil : keptDataDir }
        // A read of `hosts.json` under way has the folder from before, and would take the server for another one.
        if kept.remoteDataDir != remoteHosts[index].remoteDataDir { registryChanges += 1 }
        if kept != remoteHosts[index] { remoteHosts[index] = kept }
        followInBridge(kept)
        guard let registry else { return }
        do throws(HostRegistryError) {
            let written = try await Self.runBlockingIO(on: registryQueue) { () throws(HostRegistryError) in
                try registry.updatePaths(name: host.name, sshTarget: host.sshTarget, ravinePath: ravinePath, keptDataDir: keptDataDir)
            }
            if written { noteRegistryWritten() }
        } catch { registryError = error }
    }

    /// `path` was read or changed: it says how this Mac stands.
    private func noteChecked(_ path: PartialKeyPath<FleetStore>) {
        if path == \FleetStore.localSshInclude, isCheckingLocalSsh { isCheckingLocalSsh = false }
        if path == \FleetStore.cliLinkState, isCheckingCliLink { isCheckingCliLink = false }
    }

    /// Changes a part of this Mac's setup off the main actor, after the changes asked for before
    /// it. The task ends once the state shows how it went, and gives that state. The quit waits for
    /// one under way, and begins none.
    private func changeLocalSetup<T: Sendable & Equatable>(
        _ change: @escaping @Sendable () -> Result<T, RavineError>, into path: ReferenceWritableKeyPath<FleetStore, T>
    ) -> Task<T, Never> {
        let before = lastLocalSetupChange
        let task = Task {
            await before?.value
            guard !remoteHostsStopped else { return self[keyPath: path] }
            hostChanges.enter()
            let outcome = await Self.runBlockingIO(change)
            hostChanges.leave()
            localSetupChanges += 1
            noteChecked(path)
            switch outcome {
            case .success(let next):
                show(next, at: path)
                localSetupError = nil
            case .failure(let error):
                localSetupError = error.userMessage
            }
            refreshRavineConfCacheAsync()
            return self[keyPath: path]
        }
        lastLocalSetupChange = Task { _ = await task.value }
        return task
    }

    /// Reads a part of this Mac's setup off the main actor. A read that a change overtook may
    /// hold what was there before it, so it is read again. Reads can overlap and end in any order:
    /// one that ends after a later read was shown is dropped.
    private func rereadLocalSetup<T: Sendable & Equatable>(
        _ read: @escaping @Sendable () -> Result<T, RavineError>, into path: ReferenceWritableKeyPath<FleetStore, T>
    ) async {
        var changes: UInt64
        var number: UInt64
        var found: Result<T, RavineError>
        repeat {
            changes = localSetupChanges
            localSetupReads += 1
            number = localSetupReads
            found = await Self.runBlockingIO(read)
        } while changes != localSetupChanges
        guard number > localSetupReadShown[path, default: 0] else { return }
        localSetupReadShown[path] = number
        noteChecked(path)
        switch found {
        case .success(let next):
            show(next, at: path)
        case .failure(let error):
            localSetupError = error.userMessage
        }
    }

    private func show<T: Equatable>(_ next: T, at path: ReferenceWritableKeyPath<FleetStore, T>) {
        guard self[keyPath: path] != next else { return }
        self[keyPath: path] = next
        // What the engine says of how each computer is reached rests on what the person's settings include.
        if path == \FleetStore.localSshInclude, !bridge.isClosed { try? bridge.readAgain(.local) }
    }

    @discardableResult public func enableLocalSsh() -> Task<LocalSshIncludeState, Never> {
        changeLocalSetup(sshIncludeInstallerOp, into: \.localSshInclude)
    }
    @discardableResult public func disableLocalSsh() -> Task<LocalSshIncludeState, Never> {
        changeLocalSetup(sshIncludeUninstallerOp, into: \.localSshInclude)
    }
    /// Re-reads the CLI link of this Mac; the task ends once the state shows it.
    @discardableResult public func refreshCliLinkState() -> Task<Void, Never> {
        Task { await rereadLocalSetup(cliLinkReaderOp, into: \.cliLinkState) }
    }
    @discardableResult public func installCliLink() -> Task<LocalCliLinkState, Never> {
        changeLocalSetup(cliLinkInstallerOp, into: \.cliLinkState)
    }
    @discardableResult public func removeCliLink() -> Task<LocalCliLinkState, Never> {
        changeLocalSetup(cliLinkRemoverOp, into: \.cliLinkState)
    }

    /// `hosts.json` was read whole and written: what failed before no longer holds.
    private func noteRegistryWritten() {
        if case .unreadable = registryError, !registryLoaded { return }
        registryError = nil
    }

    /// This Mac is about to sleep: each server connected was last seen now. One that no longer answers once
    /// the Mac is awake is found out only after a while, and was not seen in between.
    public func macWillSleep() {
        for host in remoteHosts.map(\.id) where bridge.connectionState(on: host).isLive {
            noteSeen(host)
            slept[host] = Slept(awakeNs: awakeNs())
        }
    }

    /// How long awake a connection whose server is gone can stay open. The engine's client asks for a sign of
    /// life after 30 s of silence, waits 30 s for one, then tries to connect once more, 30 s at most
    /// (`Follower` in `engine/src/client/client.zig`). One open for longer was answered since.
    private static let silenceMaxNs: UInt64 = 100_000_000_000

    private func mayBeGoneSince(_ slept: Slept) -> Bool { awakeNs() - slept.awakeNs < Self.silenceMaxNs }

    /// Shows when `host` was last reached, now or at `seen`, and queues it for `hosts.json`.
    private func noteSeen(_ host: HostID, at seen: Int64? = nil) {
        let now = seen ?? nowNs()
        lastSeenNs[host] = now
        guard let registry, let entry = entry(for: host) else { return }
        let osWord: String? = switch observedPlatforms[host] { case .linux: "linux"; case .mac: "darwin"; case .other, nil: nil }
        let archWord = observedArchs[host]
        registryQueue.async { [weak self] in
            do throws(HostRegistryError) {
                guard try registry.noteSeen(name: entry.name, sshTarget: entry.sshTarget, nowNs: now, os: osWord, arch: archWord) else { return }
                Task { @MainActor [weak self] in self?.noteRegistryWritten() }
            } catch {
                Task { @MainActor [weak self] in self?.registryError = error }
            }
        }
    }

    /// Returns once every change to `hosts.json` queued before the call is written or has failed.
    func flushRegistry() async {
        await Self.runBlockingIO(on: registryQueue) {}
    }

    private nonisolated static func fileExistsNonDirectory(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) != S_IFDIR
    }

    private func refreshRavineConfCacheAsync() {
        let path = localSshInclude.ravineConfPath
        guard !path.isEmpty else { ravineConfExistsCache = ("", false); return }
        fleetIO.async { [weak self] in
            let exists = Self.fileExistsNonDirectory(path)
            Task { @MainActor [weak self] in
                guard let self, self.localSshInclude.ravineConfPath == path else { return }
                self.ravineConfExistsCache = (path, exists)
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Running
    // -----------------------------------------------------------------------------------------

    /// Begins remote host follow-up tasks (SSH sync, auto-update, version probes) and syncs the
    /// active view to `bridge`.
    public func start() {
        started = true
        remoteHostsStopped = false
        syncSelectedView()
        for entry in remoteHosts {
            let host = entry.id
            if bridge.connectionState(on: host).isLive {
                schedulePlatformProbeIfNeeded(for: entry.name)
                scheduleSshSync(for: entry.name)
                scheduleAutoUpdateCheckIfNeeded(for: entry.name)
            } else if isVersionUnsupportedDisconnected(host) {
                if serverUpdateState[host] == nil || serverUpdateState[host] == .same {
                    serverUpdateState[host] = .unread
                }
                scheduleNewerVersionProbeIfNeeded(for: entry.name)
            }
        }
        handleBridgeUpdate()
        observeBridge()
    }

    /// Re-reads whether this Mac's `~/.ssh/config` includes Ravine's SSH entries files; the task
    /// ends once the state shows it.
    @discardableResult public func refreshLocalSshInclude() -> Task<Void, Never> {
        Task {
            await rereadLocalSetup(sshIncludeReaderOp, into: \.localSshInclude)
            refreshRavineConfCacheAsync()
        }
    }

    /// Stops starting this Mac's engine and the remote-host background tasks (SSH syncs, update checks, version probes), records
    /// `lastSeenNs` for every live server, and waits for the changes queued for `hosts.json`, for
    /// the adds and removals already asked for, and for a change of this Mac's setup under way.
    /// Closing `bridge` itself is left to `QuitWork`.
    public func stopRemoteHosts() async {
        stopStartingLocalEngine()
        started = false
        remoteHostsStopped = true
        for (name, task) in syncTasks {
            task.cancel()
            abandonedSyncs[name] = task
        }
        syncTasks.removeAll()
        syncDirty.removeAll()
        for again in syncsAgain.values { again.next.cancel() }
        syncsAgain.removeAll()
        for (_, task) in updateTasks { task.cancel() }
        updateTasks.removeAll()
        for (_, task) in updateFollowUps { task.cancel() }
        updateFollowUps.removeAll()
        attemptedAutoUpdateVersions.removeAll()
        for (_, task) in versionProbeTasks { task.cancel() }
        versionProbeTasks.removeAll()
        for (_, task) in platformProbeTasks { task.cancel() }
        platformProbeTasks.removeAll()
        for (_, task) in cutLooks { task.cancel() }
        cutLooks.removeAll()
        nextVersionChecks.removeAll()
        for host in remoteHosts.map(\.id) where bridge.connectionState(on: host).isLive {
            noteSeen(host)
        }
        await flushRegistry()
        await withCheckedContinuation { written in
            hostChanges.notify(queue: fleetIO) { @Sendable in written.resume() }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Computers being made from a recipe
    // -----------------------------------------------------------------------------------------

    /// The runs of `ravine` that make a computer from a recipe now. The engine knows nothing of such a
    /// computer until its disk is built, so this is where a quit finds it.
    public private(set) var recipeRuns: [RecipeSetupRun] = []

    /// Starts `run`, and keeps it until it ends whether or not the dialog that shows it stays open: one that
    /// fails with no dialog says so in a notice.
    public func makeFromRecipe(
        _ run: RecipeSetupRun, computer: String, mode: NetworkMode, recipe: String, host: HostID, service: RecipeService
    ) {
        guard !run.isRunning else { return }
        run.start(computer: computer, mode: mode, recipe: recipe, host: host, service: service)
        guard run.isRunning else { return }
        recipeRuns.append(run)
        Task {
            await run.ended()
            recipeRuns.removeAll { $0 === run }
            guard case .failed(let why) = run.phase, !run.isShown else { return }
            window(for: isKnownHost(host) ? host : .local).recipeFailed(computer: computer, recipe: recipe, why)
        }
    }

    /// Ends every run under way and waits until each has, as a quit does: `ravine` takes away what it was
    /// building.
    public func stopRecipeRuns() async {
        let ending = recipeRuns
        for run in ending { run.cancel() }
        for run in ending { await run.ended() }
    }

    // -----------------------------------------------------------------------------------------
    // What the window shows
    // -----------------------------------------------------------------------------------------

    /// Every host with its computers, this Mac first.
    public var groups: [FleetHostGroup] {
        hosts.map { host in
            let reach = reachability(of: host)
            let computers = bridge.host(host)?.computers ?? []
            let rows = computers.map { c in
                FleetComputerRow(
                    ref: FleetComputerRef(host: host, computer: c.id),
                    name: c.name,
                    qualifiedName: host.qualifiedName(c.name),
                    state: c.state,
                    pauseCause: c.pauseCause,
                    waitingAsks: c.waitingAsks,
                    actionsEnabled: reach.isLive)
            }
            return FleetHostGroup(host: host, sshTarget: entry(for: host)?.sshTarget, reachability: reach, computers: rows)
        }
    }

    /// Every held line of every reached host, each tagged with its host: one queue of asks.
    public var pendingAsks: [FleetAsk] {
        hosts.flatMap { host -> [FleetAsk] in
            guard reachability(of: host).isLive, let h = bridge.host(host), !h.heldAsks.isEmpty else { return [] }
            let names = Dictionary((h.computers ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            return h.heldAsks.map { line in
                FleetAsk(host: host, computerName: names[line.computer] ?? "#\(line.computer)", line: line)
            }
        }
    }

    /// The command that reaches a computer from this Mac; nil while that is not known, and for a name no
    /// command can have.
    public func sshCommand(_ ref: FleetComputerRef) -> String? {
        guard isKnownHost(ref.host) else { return nil }
        let info = (try? bridge.kept(.sshInfo(computer: ref.computer), on: ref.host).value) ?? nil
        return sshCommand(ref.host, name: bridge.computerName(ref.computer, on: ref.host), info: info)
    }

    /// The command of a computer once this Mac's SSH includes Ravine's entries: what enabling it gives.
    public func sshCommandOnceEnabled(_ ref: FleetComputerRef) -> String? {
        guard isKnownHost(ref.host) else { return nil }
        let info = (try? bridge.kept(.sshInfo(computer: ref.computer), on: ref.host).value) ?? nil
        if ref.host == .local {
            guard let info else { return nil }
            if info.isSetAside { return info.sshCommand }
        }
        guard let alias = info?.sshAlias ?? bridge.computerName(ref.computer, on: ref.host), SshInfo.validAlias(alias) else { return nil }
        if serversWithNamesTaken.contains(ref.host) { return sshCommandFor(host: ref.host, bareAlias: alias, readsSettings: false) }
        return "ssh \(ref.host.qualifiedName(alias))"
    }

    /// `ssh <name>` reaches a computer of this Mac only while no host in the person's own SSH settings has
    /// its name, and this Mac's engine alone knows that: until it answered there is no command, and its own is
    /// taken wherever the entries included do not reach the computer. A server's engine speaks of its own
    /// machine: no command of it is ever shown or copied here.
    private func sshCommand(_ host: HostID, name: String?, info: SshInfo?) -> String? {
        guard host == .local else {
            // Any of them may be the one: the longer command reads no settings of the person's.
            let taken = serversWithNamesTaken.contains(host)
            return (info?.sshAlias ?? name).flatMap { sshCommandFor(host: host, bareAlias: $0, readsSettings: !taken) }
        }
        guard let info else { return nil }
        return info.configInstalled ? sshCommandFor(host: .local, bareAlias: info.sshAlias) : info.sshCommand
    }

    /// Formats the SSH command for `bareAlias` on `host` using this Mac's include state, as if no host of the
    /// person's own had that name; with `readsSettings` false, as a command that asks none. Nil for a
    /// name the engine writes no ssh entry for: a server names its computers, and the command is
    /// pasted in a shell, so such a name is neither quoted nor changed into one that fits.
    public func sshCommandFor(host: HostID, bareAlias: String, readsSettings: Bool = true) -> String? {
        guard SshInfo.validAlias(bareAlias) else { return nil }
        let qualified = host.qualifiedName(bareAlias)
        if localSshInclude.isEnabled, readsSettings { return "ssh \(qualified)" }
        let ravineConf = localSshInclude.ravineConfPath
        let hasRavineConf: Bool
        if !ravineConf.isEmpty, ravineConfExistsCache.path == ravineConf, ravineConfExistsCache.exists {
            hasRavineConf = true
        } else if Self.fileExistsNonDirectory(ravineConf) {
            ravineConfExistsCache = (ravineConf, true); hasRavineConf = true
        } else {
            hasRavineConf = false
        }
        let confPath = hasRavineConf ? ravineConf : (host.isRemote ? localSshInclude.remoteConfigPath : localSshInclude.localConfigPath)
        return "ssh -F \"\(confPath)\" \(qualified)"
    }

    /// The SSH details shown in the workspace More menu and SSH details popover for a computer.
    public func sshDetails(_ ref: FleetComputerRef, computerName: String, sshInfo: SshInfo?) -> FleetSshDetails {
        let bareAlias = sshInfo?.sshAlias ?? computerName
        // A computer of this Mac that the entries included do not reach is not in them.
        let left = ref.host == .local && sshInfo?.configInstalled == false
        let installed = localSshInclude.isEnabled && !left
        let configText: String = if isCheckingLocalSsh { "checking this Mac…" }
        else if localSshInclude.isEnabled, left { "not installed" }
        else if installed { "installed in ~/.ssh/config" }
        else if let err = localSshInclude.error {
            switch err {
            case "not_regular", "symlink": "~/.ssh/config is a symlink"
            case "not_yours": "~/.ssh/config is owned by another user"
            case "writable_by_others": "~/.ssh/config is writable by others"
            default: "not installed"
            }
        } else if localSshInclude.needsManualEdit { "~/.ssh/config is a symlink" }
        else {
            switch localSshInclude.state {
            case .first: "installed in ~/.ssh/config"
            case .misplaced: "misplaced in ~/.ssh/config"
            case .absent: "not installed"
            }
        }
        return FleetSshDetails(
            alias: ref.host.qualifiedName(bareAlias), user: sshInfo?.user ?? "agent", configText: configText,
            command: sshCommand(ref.host, name: computerName, info: sshInfo), installed: installed,
            nameTaken: ref.host == .local && sshInfo?.isSetAside == true ? FleetSshDetails.nameTaken(bareAlias) : nil)
    }

    public func select(host: HostID) {
        guard isKnownHost(host) else { return }
        selectedHost = host
    }

    /// Switches `selectedHost` to `ref.host`, opens `ref.computer` in that host's `WindowState`,
    /// and syncs the updated view to `bridge`.
    public func open(_ ref: FleetComputerRef) {
        guard isKnownHost(ref.host) else { return }
        if selectedHost != ref.host {
            selectedHost = ref.host
        } else {
            reconcileSelectedWindow()
        }
        let win = window(for: ref.host)
        let projection = (bridge.shownHost == ref.host) ? bridge.projection : nil
        win.openComputer(ref.computer, in: projection)
        syncSelectedView()
    }

    @discardableResult
    public func submit(_ action: UserAction, on host: HostID, history: String? = nil) -> FleetSubmission {
        guard isKnownHost(host) else { action.discard(); return .unknownHost(host) }
        guard canAct(on: host) else { action.discard(); return .hostUnreachable(host) }
        do throws(RavineError) {
            return .submitted(host, try bridge.act(action, on: host, history: history))
        } catch {
            window(for: host).pushToast(.error, host.placed(error.userMessage))
            return .submitted(host, .notStarted(.refused(error)))
        }
    }
}
