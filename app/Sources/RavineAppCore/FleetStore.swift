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

/// Every host the app follows: this Mac and each registered remote host, one independent
/// `RavineStore` and engine connection each (`multi-host-fleet`). Nothing is shared between
/// hosts: no fork, budget or secret crosses from one to another. The fleet only puts their
/// states side by side, tagged with their host, and sends each action to its host's store.
@MainActor
@Observable
public final class FleetStore {
    public typealias TransportFactory = @Sendable (HostEntry) -> any RemoteHostTransport
    public typealias StoreFactory = @MainActor (HostEntry, any RemoteHostTransport) -> RavineStore

    public let local: RavineStore
    /// The registered remote hosts, by name.
    public private(set) var remoteHosts: [HostEntry] = []
    private var remoteStores: [String: RavineStore] = [:]
    public private(set) var selectedHost: HostID = .local
    /// When each host was last reached, kept in `hosts.json` for remote hosts.
    public private(set) var lastSeenNs: [HostID: Int64] = [:]
    /// The last failure to read or write `hosts.json`.
    public private(set) var registryError: HostRegistryError?

    @ObservationIgnored private var transports: [String: any RemoteHostTransport] = [:]
    @ObservationIgnored private let registry: HostRegistry?
    @ObservationIgnored private let transportFactory: TransportFactory
    @ObservationIgnored private let storeFactory: StoreFactory
    @ObservationIgnored private let nowNs: @Sendable () -> Int64
    @ObservationIgnored private var started = false

    public init(
        local: RavineStore,
        registry: HostRegistry?,
        transportFactory: @escaping TransportFactory,
        storeFactory: @escaping StoreFactory = FleetStore.defaultStore,
        nowNs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000_000_000) }
    ) {
        self.local = local
        self.registry = registry
        self.transportFactory = transportFactory
        self.storeFactory = storeFactory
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

    /// The system the host runs, once it was reached.
    public func platform(of host: HostID) -> RemotePlatform? {
        switch host {
        case .local: .mac
        case .remote(let name): transports[name]?.remotePlatform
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

    /// Stops following a remote host and takes it out of `hosts.json`. Its engine and computers
    /// are left as they are.
    public func removeHost(_ name: String) async throws(HostRegistryError) {
        guard let index = remoteHosts.firstIndex(where: { $0.name == name }) else { throw .unknown(name) }
        if let registry { try registry.remove(name: name) }
        registryError = nil
        let host = HostID.remote(name)
        if selectedHost == host { selectedHost = .local }
        remoteHosts.remove(at: index)
        lastSeenNs[host] = nil
        let store = remoteStores.removeValue(forKey: name)
        let transport = transports.removeValue(forKey: name)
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
        observe(store, as: entry.id)
    }

    /// Keeps when `host` was last reached: when its connection goes live and when it leaves live.
    private func observe(_ store: RavineStore, as host: HostID) {
        let previous = store.connectionObserver
        var wasLive = false
        store.connectionObserver = { [weak self] state in
            previous?(state)
            guard let self else { return }
            if state.isLive || wasLive { self.noteSeen(host) }
            wasLive = state.isLive
        }
    }

    private func noteSeen(_ host: HostID) {
        let now = nowNs()
        lastSeenNs[host] = now
        guard case .remote(let name) = host, let registry else { return }
        do {
            try registry.noteSeen(name: name, nowNs: now)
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
        local.start()
        for host in remoteHosts { remoteStores[host.name]?.start() }
    }

    /// Stops following the remote hosts and ends their relays. This Mac's store is left to its
    /// owner, which stops it with its own engine.
    public func stopRemoteHosts() async {
        started = false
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

    /// The command that opens a shell in a computer: `ssh api` here, `ssh api.devbox` on a host.
    public func sshCommand(_ ref: FleetComputerRef) -> String? {
        guard let p = store(for: ref.host)?.projection, let c = p.computer(ref.computer) else { return nil }
        return "ssh \(ref.host.qualifiedName(c.name))"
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
