import Foundation
import Observation
import RavineClient

/// Whether a host's engine is reached, as the app shows it beside the host.
public enum HostReachability: Equatable, Sendable {
    case live
    case connecting
    /// Not reached; `lastSeenNs` is when it last was, if ever.
    case offline(lastSeenNs: Int64?)

    public var isLive: Bool { self == .live }

    /// The host's badge: `Live`, `Connecting` or `Offline · last seen 14:32`.
    public func badge(timeZone: TimeZone = .current) -> String {
        switch self {
        case .live: return "Live"
        case .connecting: return "Connecting"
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
    public typealias HostSshSyncer = @Sendable (_ hostName: String) -> HostSshSyncResult
    public typealias HostSshDropper = @Sendable (_ hostName: String) -> HostSshDropResult

    public let local: RavineStore
    /// The registered remote hosts, by name.
    public private(set) var remoteHosts: [HostEntry] = []
    private var remoteStores: [String: RavineStore] = [:]
    public private(set) var selectedHost: HostID = .local
    /// When each host was last reached, kept in `hosts.json` for remote hosts.
    public private(set) var lastSeenNs: [HostID: Int64] = [:]
    /// Observed remote platforms so views re-render as soon as a host reports its OS.
    public private(set) var observedPlatforms: [HostID: RemotePlatform] = [:]
    /// The last failure to read or write `hosts.json`.
    public private(set) var registryError: HostRegistryError?
    /// Last SSH sync error per remote host (such as AliasCollision or unreadable user SSH config).
    public private(set) var sshSyncErrors: [HostID: String] = [:]
    /// Whether this Mac's `~/.ssh/config` includes Ravine's local and remote SSH entry files.
    public private(set) var localSshInclude: LocalSshIncludeState

    @ObservationIgnored private var transports: [String: any RemoteHostTransport] = [:]
    @ObservationIgnored private let registry: HostRegistry?
    @ObservationIgnored private let transportFactory: TransportFactory
    @ObservationIgnored private let storeFactory: StoreFactory
    @ObservationIgnored private let sshIncludeReader: SshIncludeReader
    @ObservationIgnored private let hostSshSyncer: HostSshSyncer?
    @ObservationIgnored private let hostSshDropper: HostSshDropper?
    @ObservationIgnored private let nowNs: @Sendable () -> Int64
    @ObservationIgnored private var started = false
    @ObservationIgnored private var syncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var syncDirty: Set<String> = []

    /// Path of the `ravine` binary written into managed SSH ProxyCommand entries.
    public static func defaultRavineProgramPath() -> String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ravine").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        let homeBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/ravine").path
        if FileManager.default.isExecutableFile(atPath: homeBin) { return homeBin }
        return "/usr/local/bin/ravine"
    }

    public init(
        local: RavineStore,
        registry: HostRegistry?,
        transportFactory: @escaping TransportFactory,
        storeFactory: @escaping StoreFactory = FleetStore.defaultStore,
        dataDirectory: String? = nil,
        userSshConfig: String? = nil,
        sshIncludeReader: SshIncludeReader? = nil,
        hostSshSyncer: HostSshSyncer? = nil,
        hostSshDropper: HostSshDropper? = nil,
        ravineProgramPath: String? = nil,
        nowNs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000_000_000) }
    ) {
        self.local = local
        self.registry = registry
        self.transportFactory = transportFactory
        self.storeFactory = storeFactory
        let resolvedData = dataDirectory ?? registry?.fileURL.deletingLastPathComponent().path
        let ravinePath = ravineProgramPath ?? Self.defaultRavineProgramPath()
        let reader: SshIncludeReader = sshIncludeReader ?? {
            if let dataDirectory {
                return (try? readLocalSshIncludeState(dataDirectory: dataDirectory, userSshConfig: userSshConfig))
                    ?? .absent(dataDirectory: dataDirectory)
            }
            return .installed(dataDirectory: resolvedData ?? "")
        }
        self.sshIncludeReader = reader
        self.localSshInclude = reader()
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
                        userSshConfig: userSshConfig)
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
                        userSshConfig: userSshConfig)
                } catch let error as RavineError {
                    return HostSshDropResult(ok: false, error: "drop_failed", message: error.userMessage)
                } catch {
                    return HostSshDropResult(ok: false, error: "drop_failed", message: error.localizedDescription)
                }
            }
        } else {
            self.hostSshDropper = nil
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
        guard let store = store(for: host) else { return .offline(lastSeenNs: nil) }
        return HostReachability(store.connectionState, lastSeenNs: lastSeenNs[host] ?? entry(for: host)?.lastSeenNs)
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
        sshSyncErrors[host] = nil
        observedPlatforms[host] = nil
        if selectedHost == host { selectedHost = .local }
        remoteHosts.remove(at: index)
        lastSeenNs[host] = nil
        let store = remoteStores.removeValue(forKey: name)
        let transport = transports.removeValue(forKey: name)
        if let dropper = hostSshDropper {
            _ = await Task.detached(priority: .utility) { dropper(name) }.value
        }
        await store?.stop()
        transport?.shutDown()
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
            if state.isLive, !wasLive, case .remote(let name) = host {
                if let p = store.projection {
                    lastComputers = p.computers.map { ComputerSyncKey(id: $0.id, name: $0.name, state: $0.state) }
                }
                self.scheduleSshSync(for: name)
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
            let result = await Task.detached(priority: .utility) { syncer(hostName) }.value
            guard let self else { return }
            self.syncTasks.removeValue(forKey: hostName)
            guard !Task.isCancelled, self.remoteStores[hostName] != nil else {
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
        local.start()
        for host in remoteHosts { remoteStores[host.name]?.start() }
    }

    /// Re-reads whether this Mac's `~/.ssh/config` includes Ravine's SSH entries files.
    public func refreshLocalSshInclude() {
        localSshInclude = sshIncludeReader()
    }

    /// Stops following the remote hosts and ends their relays. This Mac's store is left to its
    /// owner, which stops it with its own engine.
    public func stopRemoteHosts() async {
        started = false
        for (_, task) in syncTasks { task.cancel() }
        syncTasks.removeAll()
        syncDirty.removeAll()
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
        switch host {
        case .local:
            if localSshInclude.localInstalled { return "ssh \(qualified)" }
            return "ssh -F \"\(localSshInclude.localConfigPath)\" \(qualified)"
        case .remote:
            if localSshInclude.remoteInstalled { return "ssh \(qualified)" }
            return "ssh -F \"\(localSshInclude.remoteConfigPath)\" \(qualified)"
        }
    }

    /// The SSH details shown in the workspace More menu and SSH details popover for a computer.
    /// Both `configText` and `command` always reflect this Mac's `~/.ssh/config` and data folder.
    public func sshDetails(_ ref: FleetComputerRef, computerName: String, sshInfo: SshInfo?) -> FleetSshDetails {
        let bareAlias = sshInfo?.sshAlias ?? computerName
        let qualified = ref.host.qualifiedName(bareAlias)
        let user = sshInfo?.user ?? "agent"
        let state = ref.host.isRemote ? localSshInclude.remote : localSshInclude.local
        let installed = ref.host.isRemote ? localSshInclude.remoteInstalled : localSshInclude.localInstalled
        let configText: String = if let err = localSshInclude.error {
            switch err {
            case "not_regular": "~/.ssh/config is a symlink"
            case "not_yours": "~/.ssh/config is owned by another user"
            case "writable_by_others": "~/.ssh/config is writable by others"
            default: "not installed"
            }
        } else {
            switch state {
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
