import Darwin
import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// `multi-host-fleet`: this Mac and registered remote hosts side by side, multiplexed through one
// `PresenterBridge` and paired with per-host `WindowState`. Checked on the real `FleetStore`,
// `PresenterBridge`, and `WindowState` against an in-memory multi-host `TestPresenterBackend`.

/// Runs `body` and always awaits full fleet teardown before returning or rethrowing, avoiding
/// fire-and-forget `defer { Task { ... } }` leaks that race folder cleanup or sibling tests.
@MainActor
private func withFleet(
    _ fleet: FleetStore,
    beforeStop: (@MainActor () -> Void)? = nil,
    _ body: @MainActor () async throws -> Void
) async throws {
    do {
        try await body()
    } catch {
        beforeStop?()
        await fleet.stopRemoteHosts()
        try? await fleet.bridge.close()
        throw error
    }
    beforeStop?()
    await fleet.stopRemoteHosts()
    try? await fleet.bridge.close()
}

/// The lock of `hosts.json`, held as `ravine` holds it until `release`. Taking it waits for the
/// fleet's own short writes, such as when a host was last seen.
private final class HostsLock {
    private var fd: Int32

    init(folder: URL) throws {
        fd = open(folder.appendingPathComponent(".hosts.json.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(fd >= 0 && flock(fd, LOCK_EX) == 0)
    }

    func release() {
        if fd >= 0 { close(fd) }
        fd = -1
    }

    deinit { release() }
}

/// Lightweight per-host in-memory simulation driving `TestPresenterBackend` for multi-host fleet tests.
final class FleetSim: @unchecked Sendable {
    struct SimComputer: Equatable, Sendable {
        var id: UInt64
        var name: String
        var state: ComputerState
        var networkMode: NetworkMode
        var lastCheckpoint: UInt64?
        var parentComputer: UInt64?
        var parentCheckpoint: UInt64?
        var services: [ServiceGrant] = []
        var pauseCause: PauseCause?
    }

    struct HostSim: Sendable {
        let host: HostID
        let index: UInt32
        var history: String
        var seq: UInt64 = 1
        var nextComputerId: UInt64 = 1
        var nextCheckpointId: UInt64 = 1
        var nextPortId: UInt64 = 1
        var nextActionId: UInt64 = 1
        var phase: PresenterHost.Phase = .live
        var code: Int32 = 0
        var computers: [SimComputer] = []
        var askLines: [JSONValue] = []
        var links: [JSONValue] = []
        var ports: [JSONValue] = []
        var rules: [JSONValue] = []
        var endedActions: [JSONValue] = []
        var historyRows: [JSONValue] = []
        var nextFailCode: RavineErrorCode?
        var lastActionError: RavineErrorCode?
    }

    private let lock = NSLock()
    let backend: TestPresenterBackend
    private var hostsByIndex: [UInt32: HostSim] = [:]
    private var indexByHost: [HostID: UInt32] = [:]
    private var nextIndex: UInt32 = 0
    private var unfollowCounts: [String: Int] = [:]
    private var followCounts: [String: Int] = [:]
    private var reconnectHandler: (@Sendable (String, FleetSim) -> Void)?
    private var readAgainHandler: (@Sendable (HostID, FleetSim) -> Void)?
    private var initialOfflineHosts: Set<String>

    init(initialHosts: [HostID] = [.local], initialOffline: Set<String> = []) {
        self.initialOfflineHosts = initialOffline
        let names: [String?] = initialHosts.map { host in
            if case .remote(let name) = host { return name }
            return nil
        }
        self.backend = TestPresenterBackend(hostNames: names)
        for (i, host) in initialHosts.enumerated() {
            let idx = UInt32(i)
            var sim = HostSim(host: host, index: idx, history: PresenterTestWire.historyHex(UInt64(idx + 1)))
            if case .remote(let name) = host, initialOffline.contains(name) {
                sim.phase = .disconnected
                sim.code = RavineErrorCode.engineUnreachable.rawCode
            }
            hostsByIndex[idx] = sim
            indexByHost[host] = idx
            nextIndex = max(nextIndex, idx + 1)
            stageLocked(sim, notify: false)
        }
        backend.setActHandler { [weak self] recorded, backend throws(RavineError) in
            guard let self else { throw .failed(.handleClosed, message: "closed") }
            return try self.handleAct(recorded, backend: backend)
        }
    }

    func setReconnectHandler(_ handler: (@Sendable (String, FleetSim) -> Void)?) {
        lock.withLock { reconnectHandler = handler }
    }

    func setReadAgainHandler(_ handler: (@Sendable (HostID, FleetSim) -> Void)?) {
        lock.withLock { readAgainHandler = handler }
    }

    func index(of host: HostID) -> UInt32? { lock.withLock { indexByHost[host] } }
    func unfollowCount(of name: String) -> Int { lock.withLock { unfollowCounts[name, default: 0] } }
    func followCount(of name: String) -> Int { lock.withLock { followCounts[name, default: 0] } }
    func computers(on host: HostID) -> [SimComputer] {
        lock.withLock {
            guard let idx = indexByHost[host] else { return [] }
            return hostsByIndex[idx]?.computers ?? []
        }
    }

    func setNextFailCode(_ code: RavineErrorCode?, on host: HostID) {
        lock.withLock {
            guard let idx = indexByHost[host] else { return }
            hostsByIndex[idx]?.nextFailCode = code
        }
    }

    func crash(_ host: HostID, code: RavineErrorCode = .engineUnreachable, notify: Bool = true) {
        lock.withLock {
            guard let idx = indexByHost[host], var sim = hostsByIndex[idx] else { return }
            sim.phase = .disconnected
            sim.code = code.rawCode
            hostsByIndex[idx] = sim
            backend.modifyHost(idx) {
                $0.phase = .disconnected
                $0.code = code.rawCode
            }
        }
        backend.bump(.fleet, notify: notify)
    }

    func restart(_ host: HostID, notify: Bool = true) {
        lock.withLock {
            guard let idx = indexByHost[host], var sim = hostsByIndex[idx] else { return }
            sim.phase = .live
            sim.code = 0
            hostsByIndex[idx] = sim
            stageLocked(sim, notify: notify)
        }
    }

    func setComputer(_ computer: SimComputer, on host: HostID, notify: Bool = true) {
        lock.withLock {
            guard let idx = indexByHost[host], var sim = hostsByIndex[idx] else { return }
            if let existing = sim.computers.firstIndex(where: { $0.id == computer.id }) {
                sim.computers[existing] = computer
            } else {
                sim.computers.append(computer)
            }
            sim.nextComputerId = max(sim.nextComputerId, computer.id + 1)
            sim.seq += 1
            hostsByIndex[idx] = sim
            stageLocked(sim, notify: notify)
        }
    }

    func holdRequest(_ computerId: UInt64, on host: HostID, targetHost: String, path: String = "/", notify: Bool = true) {
        lock.withLock {
            guard let idx = indexByHost[host], var sim = hostsByIndex[idx] else { return }
            let lineNum = UInt32(sim.askLines.count + 1)
            sim.askLines.append(PresenterTestWire.askLine(
                computer: computerId, line: lineNum, host: targetHost, path: path, status: .held))
            sim.seq += 1
            hostsByIndex[idx] = sim
            stageLocked(sim, notify: notify)
        }
    }

    func stageSshInfo(_ info: JSONValue, computer: UInt64, on host: HostID, notify: Bool = true) {
        guard let idx = index(of: host) else { return }
        backend.stageAux(.sshInfo(computer: computer), host: idx, value: info, notify: notify)
    }

    private func handleAct(_ recorded: TestPresenterBackend.RecordedAction, backend: TestPresenterBackend) throws(RavineError) -> PresenterActed {
        switch recorded.kind {
        case "follow_host":
            return lock.withLock {
                let idx = nextIndex
                nextIndex += 1
                let name = recorded.data?["name"]?.stringValue
                let host: HostID = name.map { .remote($0) } ?? .local
                if let name { followCounts[name, default: 0] += 1 }
                let previous = indexByHost[host].flatMap { hostsByIndex[$0] }
                var sim = HostSim(host: host, index: idx, history: previous?.history ?? PresenterTestWire.historyHex(UInt64(idx + 1)))
                if let previous {
                    sim.seq = previous.seq
                    sim.nextComputerId = previous.nextComputerId
                    sim.nextCheckpointId = previous.nextCheckpointId
                    sim.nextPortId = previous.nextPortId
                    sim.nextActionId = previous.nextActionId
                    sim.phase = previous.phase
                    sim.code = previous.code
                    sim.computers = previous.computers
                    sim.askLines = previous.askLines
                    sim.links = previous.links
                    sim.ports = previous.ports
                    sim.rules = previous.rules
                    sim.endedActions = previous.endedActions
                    sim.historyRows = previous.historyRows
                } else if let name, initialOfflineHosts.contains(name) {
                    sim.phase = .disconnected
                    sim.code = RavineErrorCode.engineUnreachable.rawCode
                }
                hostsByIndex[idx] = sim
                indexByHost[host] = idx
                backend.modifyHost(idx) {
                    $0.name = name
                    $0.isFollowed = true
                    $0.phase = sim.phase
                    $0.code = sim.code
                }
                stageLocked(sim, notify: true)
                return .queued(UInt64(idx))
            }
        case "unfollow_host":
            lock.withLock {
                if let sim = hostsByIndex[recorded.host], case .remote(let name) = sim.host {
                    unfollowCounts[name, default: 0] += 1
                    if indexByHost[sim.host] == recorded.host {
                        indexByHost.removeValue(forKey: sim.host)
                    }
                }
                backend.modifyHost(recorded.host) { $0.isFollowed = false }
            }
            backend.bump(.fleet, notify: true)
            return .queued(0)
        case "reconnect":
            let (name, handler) = lock.withLock { () -> (String?, (@Sendable (String, FleetSim) -> Void)?) in
                guard let sim = hostsByIndex[recorded.host], case .remote(let n) = sim.host else { return (nil, nil) }
                return (n, reconnectHandler)
            }
            if let name, let handler { handler(name, self) }
            return .queued(0)
        case "read_again":
            let (host, handler) = lock.withLock { () -> (HostID?, (@Sendable (HostID, FleetSim) -> Void)?) in
                (hostsByIndex[recorded.host]?.host, readAgainHandler)
            }
            if let host, let handler { handler(host, self) }
            backend.bump(.aux, notify: true)
            return .queued(0)
        case "call":
            return try applyCall(recorded)
        default:
            return .queued(0)
        }
    }

    private func applyCall(_ recorded: TestPresenterBackend.RecordedAction) throws(RavineError) -> PresenterActed {
        lock.lock()
        defer { lock.unlock() }
        guard var sim = hostsByIndex[recorded.host] else {
            throw .failed(.invalidArgument, message: "unknown host")
        }
        guard sim.phase == .live else {
            throw .failed(.engineUnreachable, message: "engine_unreachable")
        }
        if let seen = recorded.history, seen != sim.history {
            throw .failed(.historyChanged, message: "history_changed")
        }
        let actionId = sim.nextActionId
        sim.nextActionId += 1
        guard let call = recorded.data else {
            hostsByIndex[recorded.host] = sim
            return .queued(actionId)
        }
        if let failCode = sim.nextFailCode {
            sim.nextFailCode = nil
            sim.endedActions.append(.members([
                "id": .uint(actionId),
                "call": call,
                "phase": .string("accepted"),
                "end": .string("failed"),
                "code": .int(Int64(failCode.rawCode)),
                "is_past": .bool(false),
            ]))
            hostsByIndex[recorded.host] = sim
            stageLocked(sim, notify: true)
            return .queued(actionId)
        }
        executeCallLocked(call, on: &sim)
        sim.endedActions.append(.members([
            "id": .uint(actionId),
            "call": call,
            "phase": .string("accepted"),
            "end": .string("done"),
            "is_past": .bool(false),
        ]))
        sim.seq += 1
        hostsByIndex[recorded.host] = sim
        stageLocked(sim, notify: true)
        return .queued(actionId)
    }

    private func executeCallLocked(_ call: JSONValue, on sim: inout HostSim) {
        let place = sim.host == .local ? "this Mac" : sim.host.displayName
        switch UserAction(engineCall: call) {
        case .setUpComputer(let name, let mode), .setUpComputerWithCopyIn(let name, let mode, _):
            let id = sim.nextComputerId
            sim.nextComputerId += 1
            sim.computers.append(SimComputer(id: id, name: name, state: .stopped, networkMode: mode))
        case .start(let id):
            if let i = sim.computers.firstIndex(where: { $0.id == id }) { sim.computers[i].state = .running }
        case .stop(let id):
            if let i = sim.computers.firstIndex(where: { $0.id == id }) { sim.computers[i].state = .stopped }
        case .pause(let id):
            if let i = sim.computers.firstIndex(where: { $0.id == id }) { sim.computers[i].state = .paused }
        case .resume(let id):
            if let i = sim.computers.firstIndex(where: { $0.id == id }) { sim.computers[i].state = .running }
        case .fork(let sourceId, let cp, let name):
            let id = sim.nextComputerId
            sim.nextComputerId += 1
            let mode = sim.computers.first(where: { $0.id == sourceId })?.networkMode ?? .limited
            sim.computers.append(SimComputer(
                id: id, name: name, state: .stopped, networkMode: mode == .closed ? .closed : .limited,
                lastCheckpoint: cp, parentComputer: sourceId, parentCheckpoint: cp))
        case .createCheckpoint(let id, _):
            let cp = sim.nextCheckpointId
            sim.nextCheckpointId += 1
            if let i = sim.computers.firstIndex(where: { $0.id == id }) { sim.computers[i].lastCheckpoint = cp }
        case .grantService(let id, let port, let name):
            let compName = sim.computers.first(where: { $0.id == id })?.name ?? "#\(id)"
            if let i = sim.computers.firstIndex(where: { $0.id == id }) {
                sim.computers[i].services.append(ServiceGrant(port: port, name: name, grant: 1))
            }
            sim.historyRows.append(PresenterTestWire.historyRow(
                seq: UInt64(sim.historyRows.count + 1), history: sim.history, computer: id, category: .boundary,
                title: "Let \(compName) reach port \(port) on \(place), as \(name)"))
        case .addServiceRule(let id, let rule):
            let compName = sim.computers.first(where: { $0.id == id })?.name ?? "#\(id)"
            let port = rule.service
            sim.historyRows.append(PresenterTestWire.historyRow(
                seq: UInt64(sim.historyRows.count + 1), history: sim.history, computer: id, category: .boundary,
                title: "Added a rule that allows all calls of port \(port) on \(place) for \(compName)"))
        case .revokeService(let id, let port):
            let compName = sim.computers.first(where: { $0.id == id })?.name ?? "#\(id)"
            if let i = sim.computers.firstIndex(where: { $0.id == id }) {
                sim.computers[i].services.removeAll { $0.port == port }
            }
            sim.historyRows.append(PresenterTestWire.historyRow(
                seq: UInt64(sim.historyRows.count + 1), history: sim.history, computer: id, category: .boundary,
                title: "Took back port \(port) of \(place) from \(compName)"))
        default:
            break
        }
    }

    private func stageLocked(_ sim: HostSim, notify: Bool) {
        let proj = PresenterTestWire.projection(
            history: sim.history,
            seq: sim.seq,
            computers: sim.computers.map {
                PresenterTestWire.computerRow(
                    id: $0.id, name: $0.name, state: $0.state, networkMode: $0.networkMode,
                    lastCheckpoint: $0.lastCheckpoint, parentComputer: $0.parentComputer,
                    parentCheckpoint: $0.parentCheckpoint, services: $0.services, pauseCause: $0.pauseCause)
            },
            links: sim.links,
            ports: sim.ports,
            rules: sim.rules,
            askLines: sim.askLines)
        backend.stageProjection(proj, host: sim.index, phase: sim.phase, code: sim.code, bump: [.fleet, .projection], notify: notify)
        backend.stageActions(.members([
            "v": .int(10), "under_way": .array([]), "ended": .array(sim.endedActions),
            "sequences": .array([]), "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]), host: sim.index, notify: notify)
        let names = Dictionary(uniqueKeysWithValues: sim.computers.map { ($0.id, $0.name) })
        backend.stageHistory(rows: sim.historyRows, computerNames: names, host: sim.index, notify: notify)
    }
}

/// This Mac's engine and one simulated engine per remote host behind one `PresenterBridge` and
/// `FleetStore`, with `hosts.json` in a folder of its own.
@MainActor
final class FleetHarness {
    let sim: FleetSim
    var backend: TestPresenterBackend { sim.backend }
    let bridge: PresenterBridge
    let folder: URL
    let registry: HostRegistry
    let fleet: FleetStore

    /// A Mac with no `ravine` link, read without looking at this one.
    static let noCliLink: @Sendable () -> LocalCliLinkState = {
        LocalCliLinkState(status: .absent, linkPath: "/opt/homebrew/bin/ravine", targetPath: nil, dirOnPath: false)
    }

    init(
        remotes: [String: RemotePlatform?] = ["devbox": .linux],
        registered: [String]? = nil,
        offline: Set<String> = [],
        hostSshSyncer: FleetStore.HostSshSyncer? = nil,
        hostSshDropper: FleetStore.HostSshDropper? = nil,
        serverChecker: FleetStore.ServerChecker? = nil,
        serverInstaller: FleetStore.ServerInstaller? = nil,
        serverUninstaller: FleetStore.ServerUninstaller? = nil,
        localVersion: String = "0.2.0",
        recheckAfter: Duration = .seconds(60),
        versionProbeRetry: Duration = .milliseconds(10),
        nowNs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000_000_000) },
        awakeNs: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) },
        syncAgainAfter: [Duration] = []
    ) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-fleet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        registry = HostRegistry(dataDirectory: folder.path)
        let regNames = (registered ?? remotes.keys.sorted()).sorted()
        var entries: [HostEntry] = []
        for name in regNames {
            let osWord: String? = switch remotes[name] ?? nil {
            case .linux: "linux"
            case .mac: "darwin"
            case .other, nil: nil
            }
            let entry = HostEntry(name: name, sshTarget: "me@\(name)", os: osWord)
            try registry.add(entry, nowNs: 1)
            entries.append(entry)
        }
        let initialHosts: [HostID] = [.local] + entries.map(\.id)
        sim = FleetSim(initialHosts: initialHosts, initialOffline: offline)
        let hostConfigs: [(id: HostID, config: PresenterHostConfig)] =
            [(.local, .local(dataDirectory: folder.path))] + entries.map { ($0.id, $0.presenterConfig) }
        bridge = try PresenterBridge(client: sim.backend, hosts: hostConfigs)
        bridge.sync()
        let platforms = remotes
        fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            userSshConfig: folder.appendingPathComponent("user_ssh_config").path,
            cliLinkReader: FleetHarness.noCliLink,
            hostSshSyncer: hostSshSyncer,
            hostSshDropper: hostSshDropper,
            hostPlatformProber: { target throws(RavineError) in
                let name = target.split(separator: "@").last.map(String.init) ?? target
                let osWord: String? = switch platforms[name] ?? nil {
                case .linux: "linux"
                case .mac: "darwin"
                case .other, nil: nil
                }
                return HostPlatformProbeResult(ok: osWord != nil, os: osWord, arch: osWord == "linux" ? "x86_64" : "arm64")
            },
            serverChecker: serverChecker,
            serverInstaller: serverInstaller,
            serverUninstaller: serverUninstaller,
            localVersion: localVersion,
            recheckAfter: recheckAfter,
            versionProbeRetry: versionProbeRetry,
            syncAgainAfter: syncAgainAfter,
            nowNs: nowNs,
            awakeNs: awakeNs)
        fleet.sync()
    }

    func sync() { fleet.sync() }

    func cleanUp() async {
        await fleet.stopRemoteHosts()
        try? await fleet.bridge.close()
        try? FileManager.default.removeItem(at: folder)
    }

    func eventually(_ what: String, timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
        try await waitUntil(what, timeout: timeout, step: .milliseconds(2), condition)
    }

    /// Sends `action` to `host` through `fleet.submit` and pulls the updated state synchronously.
    func run(_ action: UserAction, on host: HostID) async throws {
        let sent = fleet.submit(action, on: host)
        guard case .submitted(host, .started) = sent else {
            Issue.record("\(action.kind) on \(host): \(sent)")
            return
        }
        fleet.sync()
    }
}

/// Wrapper around `TestPresenterBackend` that blocks `close` until a semaphore is signalled, so quit
/// tests can verify `FleetStore.stopRemoteHosts()` finishes in parallel with an unanswered engine close.
private final class HoldingCloseClient: PresenterClient, @unchecked Sendable {
    private let inner: TestPresenterBackend
    let closing = DispatchSemaphore(value: 0)
    let releaseClose = DispatchSemaphore(value: 0)

    init(_ inner: TestPresenterBackend) { self.inner = inner }
    var isClosed: Bool { inner.isClosed }
    func watch(on queue: DispatchQueue, _ onWake: @escaping @Sendable (PresenterVersions) -> Void) throws(RavineError) {
        try inner.watch(on: queue, onWake)
    }
    func show(viewJSON: Data) throws(RavineError) { try inner.show(viewJSON: viewJSON) }
    func act(actionJSON: Data, secret: SecretBytes?) throws(RavineError) -> PresenterActed {
        try inner.act(actionJSON: actionJSON, secret: secret)
    }
    func read<T>(queryJSON: Data, _ body: (UnsafeRawBufferPointer) throws(RavineError) -> T) throws(RavineError) -> T {
        try inner.read(queryJSON: queryJSON, body)
    }
    func grainProject(request: PresenterGrainRequest, capacity: Int) throws(RavineError) -> [PresenterGrainColumn] {
        try inner.grainProject(request: request, capacity: capacity)
    }
    func stratumCounts(host: UInt32, computer: UInt64, nowNs: Int64) throws(RavineError) -> (counts: PresenterStratumCounts, particles: [PresenterParticle]) {
        try inner.stratumCounts(host: host, computer: computer, nowNs: nowNs)
    }
    func receiptAperture(host: UInt32, computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> (counts: PresenterStratumCounts, slots: [PresenterReceiptSlot]) {
        try inner.receiptAperture(host: host, computer: computer, from: from, to: to)
    }
    func feedMeta(host: UInt32, computer: UInt64) throws(RavineError) -> PresenterFeedMeta {
        try inner.feedMeta(host: host, computer: computer)
    }
    func beginClose(quitMode: PresenterQuitMode, timeoutMs: UInt32) { inner.beginClose(quitMode: quitMode, timeoutMs: timeoutMs) }
    func close(quitMode: PresenterQuitMode, timeoutMs: UInt32) async throws(RavineError) {
        closing.signal()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async { [releaseClose] in
                releaseClose.wait()
                cont.resume()
            }
        }
        try await inner.close(quitMode: quitMode, timeoutMs: timeoutMs)
    }
    func pollVersions() throws(RavineError) -> PresenterVersions { try inner.pollVersions() }
}

// Serialized so tests that synchronously block a thread inside `FleetStore`'s closures
// cannot contend across tests on low-vCPU runners.
@Suite(.serialized) @MainActor struct MultiHostFleetTests {
    let devbox = HostID.remote("devbox")

    // -----------------------------------------------------------------------------------------
    // hosts.json
    // -----------------------------------------------------------------------------------------

    @Test func theRegistryKeepsHostsAcrossReadsAndWritesWholeFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-hosts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        #expect(try registry.load() == [])

        try registry.add(HostEntry(name: "devbox", sshTarget: "me@devbox"), nowNs: 10)
        try registry.add(HostEntry(name: "mini", sshTarget: "mini.tail", remoteDataDir: "/srv/ravine"), nowNs: 20)
        try registry.noteSeen(name: "devbox", sshTarget: "me@devbox", nowNs: 30)

        let again = HostRegistry(dataDirectory: folder.path)
        #expect(try again.load() == [
            HostEntry(name: "devbox", sshTarget: "me@devbox", addedAtNs: 10, lastSeenNs: 30),
            HostEntry(name: "mini", sshTarget: "mini.tail", remoteDataDir: "/srv/ravine", addedAtNs: 20),
        ])
        let text = try String(contentsOf: registry.fileURL, encoding: .utf8)
        for key in ["\"v\"", "\"hosts\"", "\"name\"", "\"ssh_target\"", "\"remote_data_dir\"", "\"added_at_ns\"", "\"last_seen_ns\""] {
            #expect(text.contains(key), "\(key)")
        }
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["hosts.json", ".hosts.json.lock"])
        let mode = try FileManager.default.attributesOfItem(atPath: registry.fileURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        #expect(throws: HostRegistryError.duplicate("devbox")) {
            try registry.add(HostEntry(name: "devbox", sshTarget: "other"), nowNs: 40)
        }
        try registry.remove(name: "devbox")
        #expect(try registry.load().map(\.name) == ["mini"])
        #expect(throws: HostRegistryError.unknown("devbox")) { try registry.remove(name: "devbox") }

        try Data("not json".utf8).write(to: registry.fileURL)
        #expect(throws: HostRegistryError.self) { try registry.load() }
    }

    private func withRegistry(_ body: (HostRegistry) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-hosts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(HostRegistry(dataDirectory: folder.path))
    }

    /// A `hosts.json` that names a server Ravine does not take, as a typo makes one, is left as it
    /// is, as `ravine` leaves it: reaching another server never deletes what was typed.
    @Test func aHostsFileWithAServerNotTakenIsLeftAsItIs() throws {
        let good = #"{"name":"devbox","ssh_target":"me@devbox","added_at_ns":1}"#
        let bad = [
            #"{"name":"My Box","ssh_target":"me@mybox","added_at_ns":1}"#,
            #"{"name":"mini","ssh_target":"me@mini:22","added_at_ns":1}"#,
            #"{"name":"devbox","ssh_target":"me@other","added_at_ns":1}"#,
        ]
        for entry in bad {
            try withRegistry { registry in
                let text = Data(#"{"v":1,"hosts":[\#(good),\#(entry)]}"#.utf8)
                try text.write(to: registry.fileURL)
                #expect(try registry.load().map(\.sshTarget) == ["me@devbox"])
                #expect(throws: HostRegistryError.self) { try registry.noteSeen(name: "devbox", sshTarget: "me@devbox", nowNs: 9) }
                #expect(throws: HostRegistryError.self) { try registry.updatePaths(name: "devbox", sshTarget: "me@devbox", ravinePath: "/r", keptDataDir: nil) }
                #expect(throws: HostRegistryError.self) { try registry.remove(name: "devbox") }
                #expect(throws: HostRegistryError.self) { try registry.add(HostEntry(name: "new", sshTarget: "h"), nowNs: 9) }
                #expect(try Data(contentsOf: registry.fileURL) == text, "\(entry)")
            }
        }
    }

    /// What a server says it is goes into `hosts.json` only as a word `ravine` reads there: any
    /// other would make it refuse the whole file.
    @Test func aWordAServerSaysOfItselfIsKeptOnlyWhenRavineReadsIt() throws {
        for word in ["x86;64", "", "a b", "é", String(repeating: "a", count: 33)] {
            try withRegistry { registry in
                try registry.add(HostEntry(name: "devbox", sshTarget: "h", arch: word, os: word), nowNs: 1)
                try registry.noteSeen(name: "devbox", sshTarget: "h", nowNs: 2, os: word, arch: word)
                let kept = try #require(try registry.load().first)
                #expect(kept.lastSeenNs == 2 && kept.arch == nil && kept.os == nil, "\(word)")
                try registry.noteSeen(name: "devbox", sshTarget: "h", nowNs: 3, os: "linux", arch: "x86_64")
                try registry.noteSeen(name: "devbox", sshTarget: "h", nowNs: 4, os: word, arch: word)
                #expect(try registry.load().first?.arch == "x86_64" && registry.load().first?.os == "linux")
            }
        }
    }

    /// `ravine` reads at most 64 servers of `hosts.json`: the app adds no 65th.
    @Test func noServerIsAddedPastTheMostRavineReads() throws {
        try withRegistry { registry in
            for i in 0..<64 { try registry.add(HostEntry(name: "h\(i)", sshTarget: "h"), nowNs: 1) }
            #expect(throws: HostRegistryError.self) { try registry.add(HostEntry(name: "one-more", sshTarget: "h"), nowNs: 1) }
            #expect(try registry.load().count == 64)
        }
    }

    @Test func aServerIsRefusedForWhatOfItRavineDoesNotTake() throws {
        try withRegistry { registry in
            func refusal(_ entry: HostEntry) -> HostRegistryError? {
                do throws(HostRegistryError) { try registry.checkAdding(entry); return nil } catch { return error }
            }
            for ok in ["devbox", "a", "box-2", "x-", "apps", String(repeating: "a", count: 32)] {
                #expect(refusal(HostEntry(name: ok, sshTarget: "devbox")) == nil, "\(ok)")
            }
            for bad in ["", "dev.box", "dev box", "*", "dev*", "a?", "!a", "-x", "1box", "Devbox", "dévbox", "a/b", "a:b",
                        String(repeating: "a", count: 33)] {
                #expect(refusal(HostEntry(name: bad, sshTarget: "devbox")) == .invalidName(bad), "\(bad)")
            }
            for reserved in ["local", "localhost"] {
                #expect(refusal(HostEntry(name: reserved, sshTarget: "devbox")) == .reservedName(reserved))
            }
            for target in ["-oProxyCommand=x", "me@dev box"] {
                #expect(refusal(HostEntry(name: "devbox", sshTarget: target)) == .invalidSSHTarget(target))
            }
            for path in ["srv/ravine", "/srv/a:b", "/srv/my data", "/srv/-flag", "/-leading"] {
                #expect(refusal(HostEntry(name: "devbox", sshTarget: "h", remoteDataDir: path)) == .invalidRemoteDataDir(path))
                #expect(refusal(HostEntry(name: "devbox", sshTarget: "h", remoteRavinePath: path)) == .invalidRemoteDataDir(path))
            }

            let ssh = registry.fileURL.deletingLastPathComponent().appendingPathComponent("ssh")
            try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
            try Data("Host web\n".utf8).write(to: ssh.appendingPathComponent("config"))
            #expect(refusal(HostEntry(name: "dev", sshTarget: "h")) == .domainEnding("dev"))
            #expect(refusal(HostEntry(name: "box", sshTarget: "me@web")) == .computerHere("web"))
            #expect(try registry.load().isEmpty)
        }
    }

    @Test func aRemotePathIsHeldToWhatRavineTakes() {
        #expect(SSHEndpoint.validRemoteDataDir("/home/me/.local/share/ravine"))
        #expect(SSHEndpoint.validRemoteDataDir("/srv/a_b-1.2"))
        #expect(SSHEndpoint.validRemoteDataDir("/a"))
        #expect(!SSHEndpoint.validRemoteDataDir(""))
        #expect(!SSHEndpoint.validRemoteDataDir("/"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv//ravine"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/./ravine"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/../ravine"))
        #expect(!SSHEndpoint.validRemoteDataDir("/Users/me/Application Support/Ravine"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/-opt"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/café"))
        #expect(!SSHEndpoint.validRemoteDataDir("/" + String(repeating: "a", count: 512)))
        #expect(SSHEndpoint.validRemoteDataDir("/" + String(repeating: "a", count: 511)))
    }

    @Test func computersAreBareHereAndNameDotHostOnAHost() {
        #expect(HostID.local.displayName == "This Mac")
        #expect(devbox.displayName == "devbox")
        #expect(HostID.local.qualifiedName("api") == "api")
        #expect(devbox.qualifiedName("api") == "api.devbox")
        #expect([HostID.remote("zeta"), devbox, .local].sorted() == [.local, devbox, .remote("zeta")])
    }

    // -----------------------------------------------------------------------------------------
    // SSH target & platform probe validation
    // -----------------------------------------------------------------------------------------

    @Test func aRelayRefusesATargetSshWouldReadAsAnOption() throws {
        #expect(!SSHEndpoint.validTarget("-oProxyCommand=touch /tmp/x"))
        #expect(SSHEndpoint.validTarget("user@devbox.tail1234.ts.net"))
        #expect(!SSHEndpoint.validTarget("fe80::1"))
        #expect(!SSHEndpoint.validTarget("a b") && !SSHEndpoint.validTarget("") && !SSHEndpoint.validTarget("a\nb"))
        try withRegistry { registry in
            #expect(throws: HostRegistryError.invalidSSHTarget("-oProxyCommand=touch /tmp/x")) {
                try registry.checkAdding(HostEntry(name: "devbox", sshTarget: "-oProxyCommand=touch /tmp/x"))
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // fleet-multiplexes-local-and-remote-hosts-by-name-dot-host (MANDATORY plan/ BINDING #1)
    // -----------------------------------------------------------------------------------------

    @Test func eachActionGoesToTheEngineOfItsHost() async throws {
        let h = try FleetHarness()
        h.fleet.start()

        // One computer `api` on each host: the same name, and, from two engines, the same number.
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local)
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox)
        let localId = try #require(h.sim.computers(on: .local).first?.id)
        let remoteId = try #require(h.sim.computers(on: devbox).first?.id)
        #expect(localId == remoteId, "the host, not the number, tells the computers apart")

        let groups = h.fleet.groups
        #expect(groups.map(\.host) == [.local, devbox])
        #expect(groups.map(\.displayName) == ["This Mac", "devbox"])
        #expect(groups[0].computers.map(\.name) == ["api"] && groups[1].computers.map(\.name) == ["api"])
        #expect(groups[0].computers.map(\.qualifiedName) == ["api"])
        #expect(groups[1].computers.map(\.qualifiedName) == ["api.devbox"])
        h.sim.stageSshInfo(Self.sshInfoJSON("api"), computer: localId, on: .local)
        h.sync()
        #expect(h.fleet.sshCommand(FleetComputerRef(host: .local, computer: localId)) == "ssh api")
        #expect(h.fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == "ssh api.devbox")

        // Start, checkpoint, fork and stop on devbox: devbox's engine changes, this Mac's does not.
        try await h.run(.start(computer: remoteId), on: devbox)
        try await h.run(.createCheckpoint(computer: remoteId), on: devbox)
        let checkpoint = try #require(h.sim.computers(on: devbox).first { $0.id == remoteId }?.lastCheckpoint)
        try await h.run(.fork(computer: remoteId, checkpoint: checkpoint, name: "api-two"), on: devbox)
        try await h.run(.stop(computer: remoteId), on: devbox)

        #expect(h.sim.computers(on: devbox).map(\.name).sorted() == ["api", "api-two"])
        #expect(h.sim.computers(on: .local).map(\.name) == ["api"])
        let localApi = try #require(h.sim.computers(on: .local).first)
        #expect(localApi.state == .stopped && localApi.lastCheckpoint == nil)
        #expect(h.fleet.groups[1].computers.map(\.qualifiedName).sorted() == ["api-two.devbox", "api.devbox"])

        // Opening a computer of devbox switches selectedHost and devbox's WindowState without touching This Mac.
        h.fleet.open(FleetComputerRef(host: devbox, computer: remoteId))
        #expect(h.fleet.selectedHost == devbox)
        #expect(h.fleet.selectedWindow === h.fleet.window(for: devbox))
        #expect(h.fleet.window(for: devbox).activeComputerId == remoteId)
        #expect(h.fleet.window(for: .local).activeComputerId == nil)

        // A new computer may be set up on either host, and its secrets are worded by host.
        #expect(h.fleet.newComputerHosts == [.local, devbox])
        #expect(!h.fleet.secretsReadableByHostRoot(.local))
        #expect(h.fleet.secretsReadableByHostRoot(devbox))
        #expect(h.fleet.storeGrowCommand(for: devbox)
            == #"ssh -t me@devbox 'sudo "$HOME/.local/bin/ravine" store grow SIZE_IN_GIB --data "$HOME/.local/share/ravine"'"#)
        #expect(h.fleet.storeGrowCommand(for: .local) == nil)
        await h.cleanUp()
    }

    /// The size typed above the command that grows a store is in the command, ready to copy.
    @Test func theSizeTypedIsInTheCommandThatGrowsAStore() async throws {
        let h = try FleetHarness()
        h.fleet.start()
        try await h.eventually("devbox live") { h.fleet.canAct(on: devbox) }
        let shell = ShellState()
        shell.openServers(.server("devbox"))
        let panel = ServersPanel(ShellModel(fleet: h.fleet, shell: shell))
        let hosted = HostedView(panel, width: ServersPanel.width, height: 700)
        await hosted.settle(for: 5)
        panel.asks.growing = "devbox"
        let asked = await hosted.settle { hosted.field() != nil }
        #expect(asked)
        #expect(hosted.reads("store grow SIZE_IN_GIB"))
        let field = try #require(hosted.field())
        let editor = try #require(hosted.edit(field))
        editor.insertText("500", replacementRange: NSRange(location: 0, length: 0))
        let filled = await hosted.settle { hosted.reads("store grow 500 ") }
        #expect(filled)
        hosted.close()
        await h.cleanUp()
    }

    /// The command that grows a server's store names the server's own `ravine`, which a command over ssh
    /// has not in its path, and the folder the server keeps its data in: root's own is another one.
    @Test func theCommandThatGrowsAStoreNamesTheServersRavineAndFolder() async throws {
        let h = try FleetHarness(remotes: ["devbox": .linux, "custom": .linux], registered: ["devbox"])
        try await h.fleet.addHost(HostEntry(
            name: "custom", sshTarget: "me@custom", remoteDataDir: "/srv/ravine", remoteRavinePath: "/opt/ravine/bin/ravine"))
        let plain = #"ssh -t me@custom 'sudo "/opt/ravine/bin/ravine" store grow SIZE_IN_GIB --data "/srv/ravine"'"#
        #expect(h.fleet.storeGrowCommand(for: .remote("custom")) == plain)
        #expect(h.fleet.storeGrowCommand(for: .remote("custom"), size: " 200 ")
            == #"ssh -t me@custom 'sudo "/opt/ravine/bin/ravine" store grow 200 --data "/srv/ravine"'"#)
        for no in ["", "0", "-5", "+5", "20GB", "1.5", "2 00", "99999999999", "1; reboot", "\u{0665}"] {
            #expect(h.fleet.storeGrowCommand(for: .remote("custom"), size: no) == plain, "\(no)")
        }
        #expect(h.fleet.storeGrowCommand(for: .local) == nil)
        await h.cleanUp()
    }

    /// A link to the `ravine` of another copy of the app, or of one that is gone, is not this app's: it is
    /// offered to be made anew, which repairs it. A folder on the way that is itself a link is no other copy.
    @Test func aLinkToAnotherCopyOfTheAppIsNotShownAsLinked() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-cli-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let helpers = folder.appendingPathComponent("Ravine.app/Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try Data().write(to: helpers.appendingPathComponent("ravine"))
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("Apps"), withDestinationURL: folder)
        let mine = helpers.appendingPathComponent("ravine").path
        func status(of target: String?) async throws -> CliLinkStatus {
            let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
            let fleet = FleetStore(
                bridge: bridge, registry: nil,
                cliLinkReader: {
                    LocalCliLinkState(status: .linked, linkPath: "/opt/homebrew/bin/ravine", targetPath: target, dirOnPath: true)
                },
                ravineProgramPath: mine)
            await fleet.firstLocalSetupRead.value
            try? await bridge.close()
            return fleet.cliLinkState.status
        }
        #expect(try await status(of: mine) == .linked)
        #expect(try await status(of: folder.appendingPathComponent("Apps/Ravine.app/Contents/Helpers/ravine").path) == .linked)
        #expect(try await status(of: "/Volumes/Ravine/Ravine.app/Contents/Helpers/ravine") != .linked)
    }

    @Test func oneQueueHoldsTheAsksOfEveryReachedHostTaggedWithItsHost() async throws {
        let h = try FleetHarness()
        h.fleet.start()
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local)
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox)
        let localId = try #require(h.sim.computers(on: .local).first?.id)
        let remoteId = try #require(h.sim.computers(on: devbox).first?.id)

        h.sim.holdRequest(localId, on: .local, targetHost: "api.github.com")
        h.sim.holdRequest(remoteId, on: devbox, targetHost: "registry.npmjs.org", path: "/left-pad")
        h.sync()
        let asks = h.fleet.pendingAsks
        #expect(asks.count == 2)
        #expect(asks.map(\.host) == [.local, devbox])
        #expect(asks.map(\.qualifiedComputerName) == ["api", "api.devbox"])
        #expect(asks.map(\.line.host) == ["api.github.com", "registry.npmjs.org"])
        #expect(h.fleet.groups.map { $0.computers.first?.waitingAsks } == [1, 1])

        // A host not reached has no ask answerable: its lines leave the queue.
        h.sim.crash(devbox)
        h.sync()
        #expect(!h.fleet.reachability(of: devbox).isLive)
        #expect(h.fleet.pendingAsks.map(\.host) == [.local])
        await h.cleanUp()
    }

    @Test func addingAndRemovingAHostChangesHostsJsonAndUnfollowsInBridge() async throws {
        let h = try FleetHarness(remotes: ["devbox": .linux, "mini": .mac], registered: ["devbox"])
        h.fleet.start()
        #expect(h.fleet.hosts == [.local, devbox])

        try await h.fleet.addHost(HostEntry(name: "mini", sshTarget: "me@mini", os: "darwin"))
        h.sync()
        #expect(h.fleet.hosts == [.local, devbox, .remote("mini")])
        #expect(h.fleet.followedHosts == [.local, devbox, .remote("mini")])
        #expect(try h.registry.load().map(\.name) == ["devbox", "mini"])
        #expect(h.fleet.reachability(of: .remote("mini")).isLive)
        #expect(!h.fleet.secretsReadableByHostRoot(.remote("mini")), "a remote Mac keeps secrets in its Keychain")
        await #expect(throws: HostRegistryError.duplicate("mini")) { try await h.fleet.addHost(HostEntry(name: "mini", sshTarget: "x")) }
        await #expect(throws: HostRegistryError.reservedName("local")) { try await h.fleet.addHost(HostEntry(name: "local", sshTarget: "x")) }

        h.fleet.select(host: .remote("mini"))
        try await h.fleet.removeHost("mini")
        h.sync()
        #expect(h.fleet.hosts == [.local, devbox])
        #expect(h.fleet.followedHosts == [.local, devbox])
        #expect(h.fleet.selectedHost == .local)
        #expect(try h.registry.load().map(\.name) == ["devbox"])
        #expect(h.sim.unfollowCount(of: "mini") == 1)
        await h.cleanUp()
    }

    /// `ravine` may hold the lock of `hosts.json`: adding or removing a host waits for it while the
    /// main actor goes on.
    @Test func theMainActorGoesOnWhileHostsJsonIsLocked() async throws {
        let h = try FleetHarness(remotes: ["devbox": .linux, "mini": .mac], registered: ["devbox"])
        let lockPath = h.folder.appendingPathComponent(".hosts.json.lock").path
        func whileLocked(_ change: @escaping @MainActor () async throws -> Void) async throws {
            let locked = DispatchSemaphore(value: 0)
            let wentOn = DispatchSemaphore(value: 0)
            let holder = Task.detached {
                await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                    Thread.detachNewThread {
                        let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
                        let held = flock(fd, LOCK_EX) == 0
                        locked.signal()
                        let went = wentOn.wait(timeout: .now() + 2) == .success
                        close(fd)
                        done.resume(returning: held && went)
                    }
                }
            }
            try await waitUntil("the lock is held") { locked.wait(timeout: .now()) == .success }
            let changing = Task { try await change() }
            await Task.yield()
            wentOn.signal()
            #expect(await holder.value)
            try await changing.value
        }
        try await whileLocked { try await h.fleet.addHost(HostEntry(name: "mini", sshTarget: "me@mini")) }
        #expect(try h.registry.load().map(\.name) == ["devbox", "mini"] && h.fleet.hosts.count == 3)
        try await whileLocked { try await h.fleet.removeHost("mini") }
        #expect(try h.registry.load().map(\.name) == ["devbox"] && h.fleet.hosts == [.local, devbox])
        await h.cleanUp()
    }

    /// Asking twice to remove a host removes it once, and both are told how it went. The same
    /// name can be added and removed again.
    @Test func removingAHostAgainWhileHostsJsonIsLockedIsTheSameRemoval() async throws {
        let h = try FleetHarness(remotes: ["devbox": .linux])
        for _ in 0..<2 {
            let lock = try HostsLock(folder: h.folder)
            var asked = 0
            let removals = (0..<2).map { _ in
                Task {
                    asked += 1
                    try await h.fleet.removeHost("devbox")
                }
            }
            try await waitUntil("both removals are asked for") { asked == 2 }
            lock.release()
            for removal in removals {
                await #expect(throws: Never.self) { try await removal.value }
            }
            #expect(try h.registry.load().isEmpty && h.fleet.hosts == [.local])
            try await h.fleet.addHost(HostEntry(name: "devbox", sshTarget: "me@devbox"))
        }
        await h.cleanUp()
    }

    /// A host `ravine server remove` took out of `hosts.json` while the app runs is removed from the
    /// app as any other.
    @Test func aHostTheCommandRemovedCanStillBeRemovedFromTheApp() async throws {
        let h = try FleetHarness()
        try h.registry.remove(name: "devbox")
        try await h.fleet.removeHost("devbox")
        #expect(h.fleet.hosts == [.local] && h.sim.unfollowCount(of: "devbox") == 1)
        await #expect(throws: HostRegistryError.unknown("devbox")) { try await h.fleet.removeHost("devbox") }
        await h.cleanUp()
    }

    /// A name given again while the host that had it is still being let go of is added after: the
    /// old host's last sync and the removal of its SSH entries never touch the new one's.
    @Test func aNameIsGivenAgainOnlyOnceItsRemovalHasEnded() async throws {
        let syncing = DispatchSemaphore(value: 0)
        let synced = DispatchSemaphore(value: 0)
        let order = Mutex<[String]>([])
        let syncs = Mutex(0)
        let h = try FleetHarness(
            hostSshSyncer: { _ in
                if syncs.withLock({ $0 += 1; return $0 }) == 1 {
                    syncing.signal()
                    synced.wait()
                    order.withLock { $0.append("old synced") }
                } else {
                    order.withLock { $0.append("new synced") }
                }
                return HostSshSyncResult(ok: true)
            },
            hostSshDropper: { _ in
                order.withLock { $0.append("dropped") }
                return HostSshDropResult(ok: true)
            })
        h.fleet.scheduleSshSync(for: "devbox")
        try await waitUntil("devbox syncs") { syncing.wait(timeout: .now()) == .success }
        let removing = Task { try await h.fleet.removeHost("devbox") }
        try await waitUntil("devbox is taken out") { h.fleet.hosts == [.local] }
        let adding = Task {
            try await h.fleet.addHost(HostEntry(name: "devbox", sshTarget: "you@devbox"))
            h.fleet.scheduleSshSync(for: "devbox")
        }
        _ = try await poll(timeout: .milliseconds(50), step: .milliseconds(2)) { h.fleet.hosts.count == 2 }
        synced.signal()
        try await adding.value
        try await removing.value
        try await waitUntil("the new devbox synced") { order.withLock { $0.contains("new synced") } }
        #expect(order.withLock { $0 } == ["old synced", "dropped", "new synced"])
        #expect(h.fleet.remoteHosts.map(\.sshTarget) == ["you@devbox"])
        #expect(try h.registry.load().map(\.sshTarget) == ["you@devbox"])
        await h.cleanUp()
    }

    /// Quitting waits for the add and the removal already asked for: both reach `hosts.json`,
    /// and the server added then is not followed.
    @Test func stoppingTheRemoteHostsWaitsForChangesOfHostsJsonAndFollowsNoNewHost() async throws {
        let h = try FleetHarness(remotes: ["devbox": .linux, "mini": .mac], registered: ["devbox"])
        h.fleet.start()
        let lock = try HostsLock(folder: h.folder)
        var asked = 0
        let adding = Task {
            asked += 1
            try await h.fleet.addHost(HostEntry(name: "mini", sshTarget: "me@mini"))
        }
        let removing = Task {
            asked += 1
            try await h.fleet.removeHost("devbox")
        }
        try await waitUntil("the add and the removal are asked for") { asked == 2 }
        var stopped = false
        let stopping = Task {
            await h.fleet.stopRemoteHosts()
            stopped = true
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!stopped)
        lock.release()
        await stopping.value
        #expect(try h.registry.load().map(\.name) == ["mini"])
        try await adding.value
        try await removing.value
        #expect(h.fleet.hosts == [.local] && h.sim.followCount(of: "mini") == 0)
        await h.cleanUp()
    }

    /// A server connected until the app quits was last seen then: the next opening says so when it
    /// is out of reach.
    @Test func quittingWritesWhenEachServerWasLastSeen() async throws {
        let h = try FleetHarness()
        h.fleet.start()
        let lock = try HostsLock(folder: h.folder)
        var stopped = false
        let stopping = Task {
            await h.fleet.stopRemoteHosts()
            stopped = true
        }
        #expect(try await !poll(timeout: .milliseconds(50), step: .milliseconds(2)) { stopped })
        lock.release()
        await stopping.value
        let seen = try #require(h.fleet.lastSeenNs[devbox])
        #expect(try h.registry.load().first?.lastSeenNs == seen)
        await h.cleanUp()
    }

    /// A server that does not answer takes nothing from the others as the app quits: each live
    /// server was last seen then.
    @Test func quittingWritesWhenAServerWasLastSeenWhileAnotherDoesNotAnswer() async throws {
        let now = Mutex<Int64>(100)
        let h = try FleetHarness(
            remotes: ["alpha": .linux, "beta": .linux],
            offline: ["alpha"],
            nowNs: { now.withLock { $0 } })
        let beta = HostID.remote("beta")
        h.fleet.start()
        try await waitUntil("beta seen") { (try? h.registry.load())?.last?.lastSeenNs != nil }
        let before = try #require(h.fleet.lastSeenNs[beta])
        now.withLock { $0 = 500 }
        await h.fleet.stopRemoteHosts()
        let seen = try #require(h.fleet.lastSeenNs[beta])
        #expect(seen > before)
        #expect(try h.registry.load().last?.lastSeenNs == seen)
        await h.cleanUp()
    }

    /// A server that went away while this Mac slept was last seen as it went to sleep, or as something came
    /// from it after: not when the Mac, awake again, finds its connection gone.
    @Test func aServerLostWhileThisMacSleptWasLastSeenBeforeIt() async throws {
        let now = Mutex<Int64>(1_000), awake = Mutex<UInt64>(1)
        let second: UInt64 = 1_000_000_000
        let h = try FleetHarness(nowNs: { now.withLock { $0 } }, awakeNs: { awake.withLock { $0 } })
        func lost() async throws {
            h.sim.crash(devbox)
            h.sync()
            #expect(!h.fleet.canAct(on: devbox))
        }
        func live() async throws {
            h.sim.restart(devbox)
            h.sync()
            #expect(h.fleet.canAct(on: devbox))
        }
        h.fleet.start()

        // Asleep at 2,000 and awake at 50,000. The connection is found gone 40 s later.
        now.withLock { $0 = 2_000 }
        h.fleet.macWillSleep()
        now.withLock { $0 = 50_000 }
        awake.withLock { $0 += 40 * second }
        try await lost()
        #expect(h.fleet.lastSeenNs[devbox] == 2_000)
        try await waitUntil("it is written") { (try? h.registry.load())?.first?.lastSeenNs == 2_000 }

        // Behind a connection the person's ssh settings share, it is found gone after a minute of silence and
        // a last try to connect.
        now.withLock { $0 = 51_000 }
        try await live()
        now.withLock { $0 = 52_000 }
        h.fleet.macWillSleep()
        now.withLock { $0 = 55_000 }
        awake.withLock { $0 += 91 * second }
        try await lost()
        #expect(h.fleet.lastSeenNs[devbox] == 52_000)

        // Something came from it after the Mac woke: it was there then.
        now.withLock { $0 = 60_000 }
        try await live()
        h.fleet.macWillSleep()
        now.withLock { $0 = 70_000 }
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox)
        now.withLock { $0 = 90_000 }
        awake.withLock { $0 += 40 * second }
        try await lost()
        #expect(h.fleet.lastSeenNs[devbox] == 70_000)

        // Still connected long after: it answered `ssh` all the while.
        now.withLock { $0 = 100_000 }
        try await live()
        h.fleet.macWillSleep()
        now.withLock { $0 = 200_000 }
        awake.withLock { $0 += 3_600 * second }
        try await lost()
        #expect(h.fleet.lastSeenNs[devbox] == 200_000)

        // Without a sleep nothing changes.
        now.withLock { $0 = 300_000 }
        try await live()
        now.withLock { $0 = 310_000 }
        try await lost()
        #expect(h.fleet.lastSeenNs[devbox] == 310_000)
        await h.cleanUp()
    }

    /// Quitting waits for the engine it stopped to exit even while `ravine` holds the lock of
    /// `hosts.json` and an add waits for it.
    @Test func aQuitWaitsForTheEngineToExitWhileAnAddWaitsForHostsJson() async throws {
        let h = try FleetHarness(remotes: ["devbox": .linux, "mini": .mac], registered: ["devbox"])
        h.fleet.start()
        let lock = try HostsLock(folder: h.folder)
        var asked = false
        let adding = Task {
            asked = true
            try await h.fleet.addHost(HostEntry(name: "mini", sshTarget: "me@mini"))
        }
        try await waitUntil("the add is asked for") { asked }
        var waitedForExit = false
        var quit = false
        let quitting = Task {
            await QuitWork.stopEngine(fleet: h.fleet) { waitedForExit = true }
            quit = true
        }
        try await h.eventually("the engine's exit is waited for", timeout: .seconds(2)) { waitedForExit }
        #expect(h.backend.closeCalls.last?.quitMode == .stopIdle && !quit)
        lock.release()
        await quitting.value
        try await adding.value
        #expect(try h.registry.load().map(\.name) == ["devbox", "mini"])
        await h.cleanUp()
    }

    /// Quitting while this Mac's engine close is still waiting still flushes remote host state
    /// (`hosts.json`) in parallel.
    @Test func aQuitClosesTheRemoteHostsWhileThisMacsEngineDoesNotAnswer() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-quit-hold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        let entry = HostEntry(name: "devbox", sshTarget: "me@devbox", os: "linux")
        try registry.add(entry, nowNs: 1)
        let inner = TestPresenterBackend(hostNames: [nil, "devbox"])
        inner.stageProjection(PresenterTestWire.projection(history: PresenterTestWire.historyHex(1)), host: 0, phase: .live)
        inner.stageProjection(PresenterTestWire.projection(history: PresenterTestWire.historyHex(2)), host: 1, phase: .live)
        let holding = HoldingCloseClient(inner)
        let bridge = try PresenterBridge(
            client: holding,
            hosts: [(.local, .local(dataDirectory: folder.path)), (entry.id, entry.presenterConfig)])
        let fleet = FleetStore(
            bridge: bridge, registry: registry,
            cliLinkReader: FleetHarness.noCliLink,
            nowNs: { 9_999 })
        fleet.sync()
        fleet.start()

        let quitting = Task { await QuitWork.leaveEngine(fleet: fleet) }
        try await waitUntil("bridge close started") { holding.closing.wait(timeout: .now()) == .success }
        try await waitUntil("devbox lastSeenNs persisted while close is held") {
            (try? registry.load().first?.lastSeenNs) == 9_999
        }
        holding.releaseClose.signal()
        await quitting.value
        #expect(bridge.isClosed)
    }

    /// Quitting waits for the SSH entries of a host taken out to go, not only for `hosts.json`.
    @Test func stoppingTheRemoteHostsWaitsForARemovedHostsSshEntriesToGo() async throws {
        let dropping = DispatchSemaphore(value: 0)
        let dropped = DispatchSemaphore(value: 0)
        let h = try FleetHarness(hostSshDropper: { _ in
            dropping.signal()
            dropped.wait()
            return HostSshDropResult(ok: true)
        })
        let removing = Task { try await h.fleet.removeHost("devbox") }
        try await waitUntil("the entries are being dropped") { dropping.wait(timeout: .now()) == .success }
        var stopped = false
        let stopping = Task {
            await h.fleet.stopRemoteHosts()
            stopped = true
        }
        #expect(try await !poll(timeout: .milliseconds(50), step: .milliseconds(2)) { stopped })
        dropped.signal()
        await stopping.value
        try await removing.value
        await h.cleanUp()
    }

    /// The entries of a host taken out go after a sync of it still running has written its own,
    /// though quitting has let go of that sync meanwhile.
    @Test func aRemovalDropsTheSshEntriesAfterASyncTheQuitLetGoOf() async throws {
        let syncing = DispatchSemaphore(value: 0)
        let synced = DispatchSemaphore(value: 0)
        let order = Mutex<[String]>([])
        let h = try FleetHarness(
            hostSshSyncer: { _ in
                syncing.signal()
                synced.wait()
                order.withLock { $0.append("synced") }
                return HostSshSyncResult(ok: true)
            },
            hostSshDropper: { _ in
                order.withLock { $0.append("dropped") }
                return HostSshDropResult(ok: true)
            })
        h.fleet.scheduleSshSync(for: "devbox")
        try await waitUntil("devbox syncs") { syncing.wait(timeout: .now()) == .success }
        let lock = try HostsLock(folder: h.folder)
        var asked = false
        let removing = Task {
            asked = true
            try await h.fleet.removeHost("devbox")
        }
        try await waitUntil("the removal is asked for") { asked }
        let stopping = Task { await h.fleet.stopRemoteHosts() }
        lock.release()
        try await waitUntil("devbox is taken out") { h.fleet.hosts == [.local] }
        #expect(try await !poll(timeout: .milliseconds(50), step: .milliseconds(2)) { order.withLock { !$0.isEmpty } })
        synced.signal()
        try await removing.value
        await stopping.value
        #expect(order.withLock { $0 } == ["synced", "dropped"])
        await h.cleanUp()
    }

    // -----------------------------------------------------------------------------------------
    // fleet-reports-unreachable-host-without-failing-local-host (MANDATORY plan/ BINDING #2)
    // -----------------------------------------------------------------------------------------

    @Test func anUnreachableHostIsListedOfflineWithActionsOffWhileThisMacWorks() async throws {
        let h = try FleetHarness(offline: ["devbox"])
        h.fleet.start()
        h.sync()

        // Listed, named, offline, never seen, nothing to act on.
        let offline = try #require(h.fleet.groups.first { $0.host == devbox })
        #expect(offline.reachability == .offline(lastSeenNs: nil))
        #expect(offline.reachability.badge() == "Offline")
        #expect(!offline.actionsEnabled)
        #expect(!h.fleet.canAct(on: devbox))
        #expect(h.fleet.submit(.setUpComputer(name: "api", networkMode: .limited), on: devbox) == .hostUnreachable(devbox))
        #expect(h.sim.computers(on: devbox).isEmpty)

        // This Mac is fully usable meanwhile.
        #expect(h.fleet.canAct(on: .local))
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local)
        #expect(h.fleet.groups[0].computers.map(\.actionsEnabled) == [true])

        // Contrast: devbox comes back, and its computers are live and actionable beside this Mac's.
        h.sim.restart(devbox)
        h.sync()
        #expect(h.fleet.reachability(of: devbox) == .live)
        #expect(h.fleet.canAct(on: devbox))
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox)
        let back = try #require(h.fleet.groups.first { $0.host == devbox })
        #expect(back.computers.map(\.qualifiedName) == ["api.devbox"])
        #expect(back.computers.map(\.actionsEnabled) == [true])
        await h.fleet.flushRegistry()
        let seen = try #require(h.fleet.lastSeenNs[devbox])
        try await h.eventually("kept in hosts.json for ravine") { (try? h.registry.load().first?.lastSeenNs) == seen }

        // Gone again after it was seen: still listed with the computers last seen, actions off,
        // and when it was last seen.
        h.sim.crash(devbox)
        h.sync()
        let gone = try #require(h.fleet.groups.first { $0.host == devbox })
        guard case .offline(let lastSeen?) = gone.reachability else {
            Issue.record("no last seen: \(gone.reachability)")
            await h.cleanUp()
            return
        }
        #expect(lastSeen >= seen)
        #expect(gone.reachability.badge().hasPrefix("Offline · last seen "))
        #expect(gone.computers.map(\.qualifiedName) == ["api.devbox"])
        #expect(gone.computers.map(\.actionsEnabled) == [false])
        let remoteId = try #require(h.sim.computers(on: devbox).first?.id)
        #expect(h.fleet.submit(.start(computer: remoteId), on: devbox) == .hostUnreachable(devbox))
        #expect(h.fleet.canAct(on: .local))
        await h.cleanUp()
    }

    @Test func theOfflineBadgeSaysWhenTheHostWasLastSeen() {
        let ns: Int64 = 1_796_913_125 * 1_000_000_000
        let utc = TimeZone(identifier: "UTC")!
        func badge(daysAfter days: Double, in zone: TimeZone = utc) -> String {
            HostReachability.offline(lastSeenNs: ns).badge(timeZone: zone, now: Date(timeIntervalSince1970: 1_796_913_125 + days * 86_400))
        }
        #expect(badge(daysAfter: 0) == "Offline · last seen 14:32")
        #expect(badge(daysAfter: 1) == "Offline · last seen 10 Dec")
        #expect(badge(daysAfter: 7) == "Offline · last seen 10 Dec")
        #expect(badge(daysAfter: 365) == "Offline · last seen Dec 2026")
        #expect(badge(daysAfter: 10 / 24, in: TimeZone(identifier: "America/New_York")!) == "Offline · last seen 09:32")
        #expect(badge(daysAfter: 10 / 24) == "Offline · last seen 10 Dec")
        #expect(HostReachability.offline(lastSeenNs: nil).badge() == "Offline")
        #expect(HostReachability.live.badge() == "Live")
        #expect(HostReachability.connecting.badge() == "Connecting")
    }

    /// The `multi-host-fleet` scenario of `Fixtures/scenarios.json` words each host, badge and
    /// command as the app does.
    @Test func theFleetScenarioWordsHostsAsTheAppDoes() async throws {
        let url = try #require(Bundle.module.url(forResource: "scenarios", withExtension: "json", subdirectory: "Fixtures"))
        let all = try JSONDecoder().decode(FleetScenarios.self, from: Data(contentsOf: url)).scenarios
        let scenario = try #require(all.first { $0.id == "multi-host-fleet" })
        let remote = try #require(scenario.remote)
        let host = HostID.remote(remote.name)

        #expect(HostID.local.displayName == scenario.localName)
        let utc = TimeZone(identifier: "UTC")!
        for r in scenario.reachability ?? [] {
            let reach: HostReachability = switch r.state {
            case "live": .live
            case "connecting": .connecting
            default: .offline(lastSeenNs: r.lastSeenNs)
            }
            let sameDay = Date(timeIntervalSince1970: TimeInterval(r.lastSeenNs ?? 0) / 1_000_000_000)
            #expect(reach.badge(timeZone: utc, now: sameDay) == r.badge, "\(r.id)")
        }
        let ssh = try #require(scenario.sshCopy)
        #expect("ssh \(host.qualifiedName(ssh.computer))" == ssh.command)

        let h = try FleetHarness()
        #expect(h.fleet.remoteHosts.map(\.sshTarget) == [remote.sshTarget])
        #expect(h.fleet.storeGrowCommand(for: host) == scenario.growStore)
        #expect(h.fleet.secretsReadableByHostRoot(host) == (scenario.rootDisclosure != nil))
        #expect(!h.fleet.secretsReadableByHostRoot(.local))
        await h.cleanUp()
    }

    /// What a computer of a server reaches, and what is copied into it, is of that server: History
    /// and the notices name it, and this Mac only for this Mac's computers.
    @Test func aServersHistoryAndNoticesNameTheServerNeverThisMac() async throws {
        let h = try FleetHarness()
        h.fleet.start()
        for (host, place) in [(HostID.local, "this Mac"), (devbox, "devbox")] {
            h.fleet.select(host: host)
            h.sync()
            try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: host)
            let id = try #require(h.sim.computers(on: host).first?.id)
            try await h.run(.grantService(computer: id, port: 11434, name: "ollama"), on: host)
            try await h.run(.addServiceRule(computer: id, rule: ServiceRuleText.allCallsRule(port: 11434)), on: host)
            try await h.run(.revokeService(computer: id, port: 11434), on: host)
            let page = try h.bridge.historyRows(count: 20, on: host)
            let titles = page.rows.map(\.title)
            #expect(titles.contains("Let api reach port 11434 on \(place), as ollama"))
            #expect(titles.contains("Added a rule that allows all calls of port 11434 on \(place) for api"))
            #expect(titles.contains("Took back port 11434 of \(place) from api"))

            h.sim.setNextFailCode(.portBusy, on: host)
            _ = h.fleet.submit(.openPort(computer: id, guestPort: 3000, kind: .forward), on: host)
            h.sync()
            let win = h.fleet.window(for: host)
            #expect(win.toasts.items.last?.message
                == "This port is already in use on \(host == .local ? "your Mac" : "devbox"). Choose another port.")
        }
        await h.cleanUp()
    }

    @Test func remoteWorkspaceCopiesAndDisplaysThisMacsSshCommandNeverTheRemoteHosts() async throws {
        let h = try FleetHarness()
        h.fleet.start()
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox)
        let remoteId = try #require(h.sim.computers(on: devbox).first?.id)
        try await h.run(.start(computer: remoteId), on: devbox)

        // The remote Linux host reports its own local fallback command (with a Linux path and no `.devbox`).
        h.sim.stageSshInfo(.members([
            "ssh_alias": .string("api"),
            "user": .string("ravine"),
            "config_installed": .bool(false),
            "ssh_command": .string(#"ssh -F "/home/u/.local/share/ravine/ssh/config" api"#),
        ]), computer: remoteId, on: devbox)
        h.fleet.select(host: devbox)
        h.sync()
        let row = try #require(h.bridge.projection?.computer(remoteId))

        let presented = SpineSshPresentation.resolve(
            bridge: h.bridge, computer: row, fleet: h.fleet, host: devbox)
        #expect(presented.alias == "api.devbox")
        #expect(presented.copyCommand == "ssh api.devbox")
        #expect(presented.command == "ssh api.devbox")
        #expect(presented.configText == "installed in ~/.ssh/config")
        #expect(!presented.command.contains("/home/u/"))
        #expect(presented.user == "ravine")
        #expect(h.fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == "ssh api.devbox")
        await h.cleanUp()
    }

    nonisolated static func sshInfoJSON(_ name: String, by command: String? = nil) -> JSONValue {
        .members([
            "ssh_alias": .string(name),
            "user": .string("agent"),
            "config_installed": .bool(command == nil),
            "ssh_command": .string(command ?? "ssh \(name)"),
        ])
    }

    static func sshInfo(_ name: String, by command: String? = nil) -> SshInfo {
        Wire.decode(SshInfo.self, [
            "ssh_alias": name, "user": "agent", "config_installed": command == nil, "ssh_command": command ?? "ssh \(name)",
        ])
    }

    /// `ssh prod` is the person's own host when their SSH settings have one of that name. This Mac's engine
    /// alone knows, so the command of a computer is the one it gives, and there is none before it answered.
    @Test func aComputerNamedAsAHostOfThePersonsIsReachedByTheEnginesCommand() async throws {
        let h = try FleetHarness()
        h.fleet.start()
        try await h.run(.setUpComputer(name: "prod", networkMode: .limited), on: .local)
        let c = try #require(h.sim.computers(on: .local).first?.id)
        let ref = FleetComputerRef(host: .local, computer: c)
        #expect(h.fleet.localSshInclude.isEnabled)
        func shown() throws -> SpineSshPresentation {
            SpineSshPresentation.resolve(
                bridge: h.bridge, computer: try #require(h.bridge.projection?.computer(c)), fleet: h.fleet, host: .local)
        }

        #expect(h.fleet.sshCommand(ref) == nil && h.fleet.sshCommandOnceEnabled(ref) == nil)
        #expect(try shown().copyCommand == nil && shown().command == "reading…")

        h.sim.stageSshInfo(Self.sshInfoJSON("prod"), computer: c, on: .local)
        h.sync()
        #expect(h.fleet.sshCommand(ref) == "ssh prod")
        #expect(try shown().copyCommand == "ssh prod" && shown().configText == "installed in ~/.ssh/config")
        #expect(try shown().note == nil)

        // The person gives a host that name; engine updates ssh_info to aside.conf.
        let aside = #"ssh -F "/Users/me/Library/Application Support/Ravine/ssh/aside.conf" prod"#
        h.sim.stageSshInfo(Self.sshInfoJSON("prod", by: aside), computer: c, on: .local)
        h.sync()
        #expect(h.fleet.sshCommand(ref) == aside)
        #expect(h.fleet.sshCommandOnceEnabled(ref) == aside)
        #expect(try shown().copyCommand == aside && shown().command == aside)
        #expect(try shown().configText == "not installed", "its entry is not in what the settings include")
        #expect(try shown().note == "Your SSH settings have a host named prod. Rename one of the two to use ssh prod.")

        // Free again after reconnect.
        h.sim.crash(.local)
        h.sync()
        #expect(!h.fleet.canAct(on: .local))
        h.sim.stageSshInfo(Self.sshInfoJSON("prod"), computer: c, on: .local)
        h.sim.restart(.local)
        h.sync()
        #expect(h.fleet.sshCommand(ref) == "ssh prod")
        await h.cleanUp()
    }

    /// What the engine says rests on what the settings include, so it is asked again once that changes here.
    @Test func turningSshOnAsksAgainHowAComputerIsReached() async throws {
        let sim = FleetSim(initialHosts: [.local])
        let bridge = try PresenterBridge(client: sim.backend, hosts: [.local])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-ssh-on-\(UUID().uuidString)").path
        let on = Mutex(false)
        let state: @Sendable () -> LocalSshIncludeState = {
            on.withLock { $0 } ? .installed(dataDirectory: folder) : .absent(dataDirectory: folder)
        }
        let fleet = FleetStore(
            bridge: bridge, registry: nil,
            sshIncludeReader: state, sshIncludeInstaller: { on.withLock { $0 = true }; return state() },
            cliLinkReader: FleetHarness.noCliLink)
        try await withFleet(fleet) {
            await fleet.firstLocalSetupRead.value
            fleet.sync()
            fleet.start()
            _ = fleet.submit(.setUpComputer(name: "web", networkMode: .limited), on: .local)
            fleet.sync()
            let c = try #require(sim.computers(on: .local).first?.id)
            let ref = FleetComputerRef(host: .local, computer: c)
            let long = #"ssh -F "/data/ssh/ravine.conf" web"#
            sim.stageSshInfo(Self.sshInfoJSON("web", by: long), computer: c, on: .local)
            fleet.sync()
            #expect(fleet.sshCommand(ref) == long)
            #expect(fleet.sshCommandOnceEnabled(ref) == "ssh web")
            sim.setReadAgainHandler { host, s in
                if host == .local {
                    s.stageSshInfo(Self.sshInfoJSON("web"), computer: c, on: .local)
                }
            }
            _ = await fleet.enableLocalSsh().value
            fleet.sync()
            #expect(fleet.sshCommand(ref) == "ssh web")
        }
    }

    /// A server names its computers, and the command the app copies is pasted in a shell: only a name
    /// every shell reads as itself goes into it. For any other nothing is copied, no name is changed
    /// into one that fits, and the app says why.
    @Test func aNameAServerGivesNeverRunsInTheSshCommandCopied() async throws {
        let h = try FleetHarness()
        let refused = [
            "api; evil", "-oProxyCommand=evil", "$(evil)", "a\nb", "", "api.other", "localhost", "Api",
            #"a\'; evil #"#, "a'$(evil)'", "ap\u{1b}i", String(repeating: "a", count: 33),
        ]
        for name in refused {
            #expect(throws: (any Error).self, "\(name)") {
                try Wire.decoder().decode(SshInfo.self, from: JSONSerialization.data(withJSONObject: [
                    "ssh_alias": name, "user": "ravine", "config_installed": true, "ssh_command": "ssh api",
                ] as [String: Any]))
            }
            for host in [HostID.local, devbox] {
                #expect(h.fleet.sshCommandFor(host: host, bareAlias: name) == nil, "\(name)")
            }
            #expect(h.fleet.sshDetails(
                FleetComputerRef(host: devbox, computer: 1), computerName: name, sshInfo: nil).command == nil, "\(name)")
        }
        let longest = String(repeating: "a", count: 32)
        #expect(h.fleet.sshCommandFor(host: devbox, bareAlias: longest) == "ssh \(longest).devbox")

        h.fleet.start()
        try await h.run(.setUpComputer(name: "api; evil", networkMode: .limited), on: devbox)
        h.fleet.select(host: devbox)
        h.sync()
        let row = try #require(h.bridge.projection?.computers.first)
        for fleet in [h.fleet, nil] {
            let shown = SpineSshPresentation.resolve(bridge: h.bridge, computer: row, fleet: fleet, host: devbox)
            #expect(shown.copyCommand == nil)
            #expect(shown.command == "this computer's name cannot be used with ssh")
        }
        await h.cleanUp()
    }

    @Test func sshCommandReflectsThisMacsIncludeStateViaLibRavineClient() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-sshinc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let dataDir = folder.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let realData = dataDir.path
        let userCfg = folder.appendingPathComponent("ssh_config")

        let registry = HostRegistry(dataDirectory: dataDir.path)
        let entry = HostEntry(name: "devbox", sshTarget: "me@devbox", os: "linux")
        try registry.add(entry, nowNs: 1)

        let sim = FleetSim(initialHosts: [.local, devbox])
        let bridge = try PresenterBridge(
            client: sim.backend,
            hosts: [(.local, .local(dataDirectory: dataDir.path)), (entry.id, entry.presenterConfig)])
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            dataDirectory: dataDir.path,
            userSshConfig: userCfg.path,
            sshIncludeReader: {
                (try? readLocalSshIncludeState(dataDirectory: dataDir.path, userSshConfig: userCfg.path))
                    ?? .absent(dataDirectory: dataDir.path)
            },
            cliLinkReader: FleetHarness.noCliLink,
            hostSshSyncer: { _ in HostSshSyncResult(ok: true) })
        fleet.sync()
        fleet.start()
        try await withFleet(fleet) {
            _ = fleet.submit(.setUpComputer(name: "api", networkMode: .limited), on: .local)
            _ = fleet.submit(.setUpComputer(name: "api", networkMode: .limited), on: devbox)
            fleet.sync()
            let localId = try #require(sim.computers(on: .local).first?.id)
            let remoteId = try #require(sim.computers(on: devbox).first?.id)
            sim.stageSshInfo(.members([
                "ssh_alias": .string("api"),
                "user": .string("ravine"),
                "config_installed": .bool(true),
                "ssh_command": .string(#"ssh -F "/home/polarzero/.local/share/ravine/ssh/config" api"#),
            ]), computer: remoteId, on: devbox)
            sim.stageSshInfo(Self.sshInfoJSON("api"), computer: localId, on: .local)
            fleet.select(host: devbox)
            fleet.sync()
            let remoteRow = try #require(bridge.projection?.computer(remoteId))

            await fleet.firstLocalSetupRead.value
            let wantRemoteLegacyFallback = #"ssh -F "\#(realData)/ssh/remote.conf" api.devbox"#
            let wantLocalLegacyFallback = #"ssh -F "\#(realData)/ssh/config" api"#
            #expect(fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == wantRemoteLegacyFallback)
            #expect(fleet.sshCommand(FleetComputerRef(host: .local, computer: localId)) == wantLocalLegacyFallback)
            let absentPresented = SpineSshPresentation.resolve(
                bridge: bridge, computer: remoteRow, fleet: fleet, host: devbox)
            #expect(absentPresented.alias == "api.devbox")
            #expect(absentPresented.configText == "not installed")
            #expect(absentPresented.command == wantRemoteLegacyFallback)
            #expect(absentPresented.copyCommand == wantRemoteLegacyFallback)
            #expect(!absentPresented.command.contains("/home/polarzero/"))

            let sshDir = dataDir.appendingPathComponent("ssh")
            try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
            try Data("# Managed by Ravine.\n".utf8).write(to: sshDir.appendingPathComponent("ravine.conf"))
            let wantRemoteFallback = #"ssh -F "\#(realData)/ssh/ravine.conf" api.devbox"#
            let wantLocalFallback = #"ssh -F "\#(realData)/ssh/ravine.conf" api"#
            #expect(fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == wantRemoteFallback)
            #expect(fleet.sshCommand(FleetComputerRef(host: .local, computer: localId)) == wantLocalFallback)

            let installedText = """
                Include "\(realData)/ssh/config"
                Include "\(realData)/ssh/remote.conf"
                Host prod
                  User me
                """
            try Data(installedText.utf8).write(to: userCfg)
            await fleet.refreshLocalSshInclude().value
            #expect(fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == "ssh api.devbox")
            #expect(fleet.sshCommand(FleetComputerRef(host: .local, computer: localId)) == "ssh api")
            let installedPresented = SpineSshPresentation.resolve(
                bridge: bridge, computer: remoteRow, fleet: fleet, host: devbox)
            #expect(installedPresented.configText == "installed in ~/.ssh/config")
            #expect(installedPresented.command == "ssh api.devbox")
            #expect(installedPresented.copyCommand == "ssh api.devbox")

            let misplacedText = """
                Include "\(realData)/ssh/config"
                Host prod
                  Include "\(realData)/ssh/remote.conf"
                """
            try Data(misplacedText.utf8).write(to: userCfg)
            await fleet.refreshLocalSshInclude().value
            #expect(fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == wantRemoteFallback)
            let misplacedPresented = SpineSshPresentation.resolve(
                bridge: bridge, computer: remoteRow, fleet: fleet, host: devbox)
            #expect(misplacedPresented.configText == "misplaced in ~/.ssh/config")
            #expect(misplacedPresented.command == wantRemoteFallback)
            let localMisplaced = fleet.sshDetails(FleetComputerRef(host: .local, computer: localId), computerName: "api", sshInfo: Self.sshInfo("api"))
            #expect(!localMisplaced.installed)
            #expect(localMisplaced.configText == "misplaced in ~/.ssh/config")
            #expect(localMisplaced.command == wantLocalFallback)
        }
    }

    @Test func removingAHostDropsItsBlocksFromRemoteConf() async throws {
        let h = try FleetHarness()
        let sshDir = h.folder.appendingPathComponent("ssh")
        let keptDir = sshDir.appendingPathComponent("remote/devbox")
        try FileManager.default.createDirectory(at: keptDir, withIntermediateDirectories: true)
        let remoteConf = sshDir.appendingPathComponent("remote.conf")
        try Data("ravine-ssh-entries 1\n3 api ravine AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n".utf8)
            .write(to: keptDir.appendingPathComponent("entries"))
        try Data("# Written by Ravine.\n\nHost api.devbox\n  User ravine\n".utf8).write(to: remoteConf)

        try await h.fleet.removeHost("devbox")

        let after = try String(contentsOf: remoteConf, encoding: .utf8)
        #expect(!after.contains("Host api.devbox"))
        #expect(!FileManager.default.fileExists(atPath: keptDir.path))
        await h.cleanUp()
    }

    @Test func nativePlatformProbeLearnsRemoteMacPlatform() throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-plat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fakeSsh = folder.appendingPathComponent("fake-ssh")
        try Data("#!/bin/sh\necho 'Darwin arm64'\n".utf8).write(to: fakeSsh)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeSsh.path)

        let probed = try probeHostPlatform(sshTarget: "me@mini", sshPath: fakeSsh.path)
        #expect(probed.platform == RemotePlatform.mac)
    }

    @Test func sshTargetValidationMatchesEngineHostsRuleWithoutColons() {
        #expect(SSHEndpoint.validTarget("devbox"))
        #expect(SSHEndpoint.validTarget("me@devbox.tail1234.ts.net"))
        #expect(!SSHEndpoint.validTarget("fe80::1"))
        #expect(!SSHEndpoint.validTarget("devbox:22"))
        #expect(!SSHEndpoint.validTarget("ssh://me@host:22"))
        #expect(!SSHEndpoint.validTarget(".hidden"))
        #expect(!SSHEndpoint.validTarget("me@.hidden"))
        #expect(!SSHEndpoint.validTarget("a@b@c"))
        #expect(!SSHEndpoint.validTarget("me@"))
        #expect(!SSHEndpoint.validTarget("@host"))
    }

    @Test func fleetAutoSyncsOnLiveAndComputerChangeAndSurfacesAliasCollision() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-autosync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let registry = HostRegistry(dataDirectory: folder.path)
        let entry = HostEntry(name: "devbox", sshTarget: "me@devbox", remoteRavinePath: "/home/u/.local/bin/ravine", os: "linux")
        try registry.add(entry, nowNs: 1)
        let loaded = try registry.load()
        #expect(loaded.first?.remoteRavinePath == "/home/u/.local/bin/ravine")

        final class SyncCounter: @unchecked Sendable {
            private let lock = NSLock()
            var calls: [String] = []
            var nextResult = HostSshSyncResult(ok: true, computers: 1, pinned: 1, entries: 1)
            func record(_ host: String) -> HostSshSyncResult {
                lock.withLock {
                    calls.append(host)
                    return nextResult
                }
            }
            func setResult(_ r: HostSshSyncResult) { lock.withLock { nextResult = r } }
            var count: Int { lock.withLock { calls.count } }
        }
        let counter = SyncCounter()
        let sim = FleetSim(initialHosts: [.local, devbox])
        let bridge = try PresenterBridge(
            client: sim.backend,
            hosts: [(.local, .local(dataDirectory: folder.path)), (entry.id, entry.presenterConfig)])
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            cliLinkReader: FleetHarness.noCliLink,
            hostSshSyncer: { host in counter.record(host) },
            hostSshDropper: { _ in HostSshDropResult(ok: true, entries: 0) })
        fleet.sync()
        fleet.start()
        try await withFleet(fleet) {
            try await waitUntil("devbox live and initial SSH sync ran") {
                fleet.reachability(of: devbox).isLive && counter.count >= 1
            }
            #expect(counter.count >= 1)
            #expect(fleet.sshSyncErrors[devbox] == nil)

            let before = counter.count
            counter.setResult(HostSshSyncResult(
                ok: false, error: "alias_collision",
                message: "A Host line of your SSH settings names one of these computers: the entries were not written."))
            _ = fleet.submit(.setUpComputer(name: "api", networkMode: .limited), on: devbox)
            fleet.sync()
            try await waitUntil("computer change triggers sync and surfaces alias collision") {
                counter.count > before && fleet.sshSyncErrors[devbox] != nil
            }
            #expect(counter.count > before)
            #expect(fleet.sshSyncErrors[devbox]?.contains("Host line") == true)

            let api = try #require(sim.computers(on: devbox).first?.id), ref = FleetComputerRef(host: devbox, computer: api)
            let long = #"ssh -F "\#(folder.path)/ssh/remote.conf" api.devbox"#
            #expect(fleet.localSshInclude.isEnabled)
            #expect(fleet.sshCommand(ref) == long && fleet.sshCommandOnceEnabled(ref) == long)
            counter.setResult(HostSshSyncResult(ok: true, computers: 1, pinned: 1, entries: 1))
            fleet.scheduleSshSync(for: "devbox")
            try await waitUntil("synced again") { fleet.sshSyncErrors[devbox] == nil }
            #expect(fleet.sshCommand(ref) == "ssh api.devbox")
        }
    }

    /// A computer started for the first time has no host key yet as its server says that it runs, and nothing
    /// tells when it has: its entry is asked for again a few times, and no longer than that.
    @Test func aComputerWithoutItsHostKeyYetIsSyncedAgain() async throws {
        let calls = Mutex(0), keyed = Mutex<Set<UInt64>>([])
        let h = try FleetHarness(
            hostSshSyncer: { _ in
                calls.withLock { $0 += 1 }
                let keyed = keyed.withLock { $0 }
                return HostSshSyncResult(ok: true, computers: 2, pinned: keyed.count, entries: keyed.count, keyed: keyed)
            },
            syncAgainAfter: [.milliseconds(20), .milliseconds(30), .milliseconds(40)])
        func quiet() async throws -> Int {
            try await waitUntil("no sync left to make") { h.fleet.sshSyncsAreOver(for: "devbox") }
            return calls.withLock { $0 }
        }
        h.fleet.start()
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox)
        let c = try #require(h.sim.computers(on: devbox).first?.id)
        let stopped = try await quiet()
        #expect(try await quiet() == stopped)

        try await h.run(.start(computer: c), on: devbox)
        let running = try await quiet()
        // Initial sync + 3 retries because `c` is running without a host key.
        #expect((4...8).contains(running - stopped), "\(running - stopped)")
        _ = keyed.withLock { $0.insert(c) }
        try await h.run(.pause(computer: c), on: devbox)
        let last = try await quiet()
        #expect((1...3).contains(last - running), "\(last - running)")

        try await h.run(.setUpComputer(name: "try-1", networkMode: .limited), on: devbox)
        let made = try await quiet()
        try await h.run(.resume(computer: c), on: devbox)
        let resumed = try await quiet()
        #expect((1...2).contains(resumed - made), "\(resumed - made)")
        let other = try #require(h.sim.computers(on: devbox).first { $0.name == "try-1" }?.id)
        try await h.run(.start(computer: other), on: devbox)
        let both = try await quiet()
        #expect((4...8).contains(both - resumed), "\(both - resumed)")
        await h.cleanUp()
    }

    @Test func hostRegistryFileLockSerializesConcurrentWriters() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<12 {
                group.addTask {
                    try registry.add(HostEntry(name: "host-\(i)", sshTarget: "me@host-\(i)"), nowNs: Int64(i + 1))
                }
            }
            try await group.waitForAll()
        }
        let entries = try registry.load()
        #expect(entries.count == 12)
    }

    /// Hosts are noted as reached, added, removed and read at once: no change overwrites another,
    /// and no read sees half a file or misses a host that was there throughout.
    @Test func hostsJsonKeepsEveryChangeMadeAtOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-hosts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        let kept = ["kept-a", "kept-b"], rounds = 6
        for name in kept { try registry.add(HostEntry(name: name, sshTarget: "me@\(name)"), nowNs: 1) }
        for i in 0..<rounds { try registry.add(HostEntry(name: "old-\(i)", sshTarget: "me@old"), nowNs: 1) }

        let failures = Mutex<[String]>([])
        DispatchQueue.concurrentPerform(iterations: 5) { worker in
            for i in 0..<rounds {
                do {
                    switch worker {
                    case 0, 1: try registry.noteSeen(name: kept[worker], sshTarget: "me@\(kept[worker])", nowNs: Int64(i + 1), os: "linux")
                    case 2: try registry.add(HostEntry(name: "new-\(i)", sshTarget: "me@new"), nowNs: 1)
                    case 3: try registry.remove(name: "old-\(i)")
                    default:
                        let names = Set(try registry.load().map(\.name))
                        if !names.isSuperset(of: kept) { failures.withLock { $0.append("read \(i) missed a host") } }
                    }
                } catch {
                    failures.withLock { $0.append("worker \(worker), round \(i): \(error)") }
                }
            }
        }

        #expect(failures.withLock { $0 } == [])
        let hosts = try registry.load()
        #expect(Set(hosts.map(\.name)) == Set(kept + (0..<rounds).map { "new-\($0)" }))
        for host in hosts where kept.contains(host.name) {
            #expect(host.lastSeenNs == Int64(rounds) && host.os == "linux", "\(host.name)")
        }
    }

    /// What was seen of a host that was removed is not written on another host added under its name.
    @Test func whatWasSeenOfARemovedHostIsNotKeptForAnotherOfItsName() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-hosts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        try registry.add(HostEntry(name: "devbox", sshTarget: "me@old"), nowNs: 10)
        try registry.remove(name: "devbox")
        try registry.add(HostEntry(name: "devbox", sshTarget: "me@new"), nowNs: 20)

        try registry.noteSeen(name: "devbox", sshTarget: "me@old", nowNs: 15, os: "linux", arch: "x86_64")
        try registry.updatePaths(name: "devbox", sshTarget: "me@old", ravinePath: "/home/old/ravine", keptDataDir: "/srv/old")
        #expect(try registry.load() == [HostEntry(name: "devbox", sshTarget: "me@new", addedAtNs: 20)])
    }

    /// Stopping, as quitting the app does, returns once `hosts.json` holds every change queued for
    /// it: when each host was last reached, and where an update put `ravine` on it.
    @Test func stoppingWaitsForTheChangesQueuedForHostsJson() async throws {
        let ravinePath = "/home/me/.local/bin/ravine"
        let answers = Mutex(false)
        let h = try FleetHarness(
            serverChecker: { _, _, _ throws(RavineError) in
                guard answers.withLock({ $0 }) else { return ServerCheckResult(outcome: .unreachable) }
                return ServerCheckResult(outcome: .olderInstalled, platform: .linux, installedVersion: "0.1.4", installedProtocol: 8)
            },
            serverInstaller: { _, _, _, _, _ throws(RavineError) in
                ServerInstallResult(outcome: .ok, remoteRavinePath: ravinePath)
            })
        h.fleet.start()

        let held = try HostsLock(folder: h.folder)
        answers.withLock { $0 = true }
        let update = Task { await h.fleet.updateServer("devbox") }
        try await h.eventually("devbox updated") { h.fleet.entry(for: devbox)?.remoteRavinePath == ravinePath }
        let stop = Task { () throws -> HostEntry? in
            await h.fleet.stopRemoteHosts()
            return try h.registry.load().first
        }
        held.release()

        let kept = try #require(try await stop.value)
        let seen = try #require(h.fleet.lastSeenNs[devbox])
        #expect(kept.lastSeenNs == seen)
        #expect(kept.remoteRavinePath == ravinePath)
        await update.value
        await h.cleanUp()
    }

    // -----------------------------------------------------------------------------------------
    // word-server, Add server, in-place update, uninstall, Enable SSH & Install CLI
    // -----------------------------------------------------------------------------------------

    @Test func wordServerErrorsAndInferredNames() {
        #expect(
            HostRegistryError.invalidName("Bad").errorDescription
                == "A server name is lowercase letters, digits and -, starting with a letter.")
        #expect(HostRegistryError.duplicate("devbox").errorDescription == "devbox is already added.")
        #expect(HostRegistryError.unknown("devbox").errorDescription == "No server devbox.")

        #expect(HostRegistry.inferName(from: "me@gpu-box.tail1234.ts.net") == "gpu-box")
        #expect(HostRegistry.inferName(from: "devbox") == "devbox")
        #expect(HostRegistry.inferName(from: "123box.local") == "box")
        #expect(HostRegistry.inferName(from: "--My_Host.example") == "my-host")
        #expect(HostRegistry.inferName(from: "me@dev.example.com") == "dev-box")
        #expect(HostRegistry.inferName(from: "me@localhost") == "localhost-box")
        #expect(HostRegistry.inferName(from: "999") == "")
        #expect(HostRegistry.inferName(from: "me@") == "")
        #expect(HostRegistry.inferName(from: "") == "")
        #expect(HostRegistry.inferName(from: String(repeating: "a", count: 40)).count == 32)
    }

    @Test func addServerCheckMapsOutcomesAndRefusesInvalidOrRootMissingServers() async throws {
        let h = try FleetHarness(remotes: [:], registered: [])
        defer { try? FileManager.default.removeItem(at: h.folder) }

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var next: Result<ServerCheckResult, RavineError> = .success(ServerCheckResult(outcome: .ready))
            var calls = 0
            func run() throws(RavineError) -> ServerCheckResult {
                let current = lock.withLock {
                    calls += 1
                    return next
                }
                switch current {
                case .success(let r): return r
                case .failure(let e): throw e
                }
            }
            func set(_ r: Result<ServerCheckResult, RavineError>) { lock.withLock { next = r } }
            var callCount: Int { lock.withLock { calls } }
        }
        let box = Box()
        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge,
            registry: h.registry,
            cliLinkReader: FleetHarness.noCliLink,
            serverChecker: { _, _, _ throws(RavineError) in try box.run() },
            localVersion: "0.2.0")

        try await withFleet(fleet) {
            let bad = await fleet.checkServerForAdd(target: "bad target", name: nil, remoteDataDir: nil)
            #expect(bad == .target)
            #expect(fleet.addServerError != nil)
            #expect(box.callCount == 0)

            let ready = ServerCheckResult(outcome: .ready, platform: .linux, distro: "Ubuntu 26.04")
            box.set(.success(ready))
            #expect(await fleet.checkServerForAdd(target: "me@gpu-box.tail.ts.net", name: nil, remoteDataDir: nil) == .planReady(ready))
            #expect(fleet.addServerError == nil)

            let rootCheck = ServerCheckResult(
                outcome: .rootNeeded,
                kvmOk: false,
                lingerOk: false,
                rootCommand: "ssh -t me@gpu-box 'sudo usermod -aG kvm $USER && sudo loginctl enable-linger $USER'")
            box.set(.success(rootCheck))
            let rootStage = await fleet.checkServerForAdd(target: "me@gpu-box", name: "gpu-box", remoteDataDir: nil)
            #expect(rootStage == .planRoot(rootCheck))
            #expect(fleet.remoteHosts.isEmpty, "rootNeeded installs and adds nothing")

            let installed = ServerCheckResult(
                outcome: .installed,
                installedVersion: "0.2.0",
                installedProtocol: 9,
                installedRavinePath: "/home/me/.local/bin/ravine")
            box.set(.success(installed))
            #expect(await fleet.checkServerForAdd(target: "me@gpu-box", name: nil, remoteDataDir: nil) == .planInstalled(installed))

            let elsewhere = ServerCheckResult(outcome: .installed, dataDir: "/srv/b", installedVersion: "0.2.0", servesDataDir: false)
            box.set(.success(elsewhere))
            #expect(await fleet.checkServerForAdd(target: "me@gpu-box", name: nil, remoteDataDir: "/srv/b") == .versionMismatch(elsewhere))

            let older = ServerCheckResult(
                outcome: .olderInstalled,
                installedVersion: "0.1.4",
                installedProtocol: 8,
                installedRavinePath: "/home/me/.local/bin/ravine")
            box.set(.success(older))
            #expect(await fleet.checkServerForAdd(target: "me@gpu-box", name: nil, remoteDataDir: nil) == .versionMismatch(older))

            let newer = ServerCheckResult(
                outcome: .newerInstalled,
                installedVersion: "0.3.0",
                installedProtocol: 10)
            box.set(.success(newer))
            #expect(await fleet.checkServerForAdd(target: "me@gpu-box", name: nil, remoteDataDir: nil) == .serverNewer(newer))

            box.set(.success(ServerCheckResult(outcome: .unreachable)))
            #expect(await fleet.checkServerForAdd(target: "me@gpu-box", name: nil, remoteDataDir: nil) == .unreachable(target: "me@gpu-box"))

            box.set(.success(ServerCheckResult(outcome: .unsupportedPlatform, platform: .other, os: "Linux", arch: "aarch64")))
            #expect(
                await fleet.checkServerForAdd(target: "me@arm-box", name: nil, remoteDataDir: nil)
                    == .unsupportedPlatform(os: "Linux", arch: "aarch64"))

            let olderMac = ServerCheckResult(
                outcome: .olderInstalled,
                platform: .mac,
                os: "Darwin",
                arch: "arm64",
                installedVersion: "0.1.9",
                installedProtocol: 8,
                installedRavinePath: "/opt/homebrew/bin/ravine")
            box.set(.success(olderMac))
            #expect(await fleet.checkServerForAdd(target: "me@mini", name: "mini", remoteDataDir: nil) == .planInstalled(olderMac))

            let ancientMac = ServerCheckResult(
                outcome: .olderInstalled,
                platform: .mac,
                os: "Darwin",
                arch: "arm64",
                installedVersion: "0.0.1",
                installedProtocol: 3)
            box.set(.success(ancientMac))
            let ancientStage = await fleet.checkServerForAdd(target: "me@mini", name: "mini", remoteDataDir: nil)
            guard case .leftAsIs(let ancientTitle, _) = ancientStage else {
                Issue.record("expected .leftAsIs for incompatible Mac protocol, got \(ancientStage)")
                return
            }
            #expect(ancientTitle.contains("mini"))
        }
        await h.cleanUp()
    }

    // -----------------------------------------------------------------------------------------
    // server-set-up-from-add-server (MANDATORY plan/ BINDING #3)
    // -----------------------------------------------------------------------------------------

    @Test func addAlreadyInstalledServerSkipsInstallAndSignsCaKey() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-installed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let registry = HostRegistry(dataDirectory: folder.path)

        final class Tracker: @unchecked Sendable {
            let lock = NSLock()
            var installCalls = 0
            var syncedHosts: [String] = []
        }
        let tracker = Tracker()

        let sim = FleetSim(initialHosts: [.local])
        let bridge = try PresenterBridge(client: sim.backend, hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            cliLinkReader: FleetHarness.noCliLink,
            hostSshSyncer: { hostName in
                tracker.lock.withLock { tracker.syncedHosts.append(hostName) }
                return HostSshSyncResult(ok: true, computers: 2, pinned: 1, entries: 2, certSigned: true)
            },
            serverInstaller: { _, _, _, _, _ throws(RavineError) in
                tracker.lock.withLock { tracker.installCalls += 1 }
                return ServerInstallResult(outcome: .ok)
            },
            localVersion: "0.2.0")
        fleet.sync()
        fleet.start()
        try await withFleet(fleet) {
            let check = ServerCheckResult(
                outcome: .installed,
                platform: .linux,
                os: "Linux",
                arch: "x86_64",
                installedVersion: "0.2.0",
                installedProtocol: 9,
                installedRavinePath: "/home/me/.local/bin/ravine")
            try await fleet.addAlreadyInstalledServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: check)
            fleet.sync()

            #expect(tracker.lock.withLock { tracker.installCalls } == 0)
            #expect(tracker.lock.withLock { tracker.syncedHosts.contains("gpu-box") })
            let saved = try #require(try registry.load().first { $0.name == "gpu-box" })
            #expect(saved.remoteRavinePath == "/home/me/.local/bin/ravine")
            #expect(saved.os?.lowercased() == "linux")
            #expect(saved.arch == "x86_64")
            #expect(fleet.addServerStage == .live(serverName: "gpu-box"))
            #expect(fleet.remoteVersions[.remote("gpu-box")] == "0.2.0")
            #expect(fleet.followedHosts.contains(.remote("gpu-box")))
        }
    }

    @Test func installAndAddServerReportsProgressHandlesFailuresAndRegistersLiveServer() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-installadd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let registry = HostRegistry(dataDirectory: folder.path)

        final class InstallStub: @unchecked Sendable {
            let lock = NSLock()
            var nextResult = ServerInstallResult(outcome: .hashMismatch, failedFile: "gvproxy")
            var synced: [String] = []
        }
        let stub = InstallStub()

        let sim = FleetSim(initialHosts: [.local])
        let bridge = try PresenterBridge(client: sim.backend, hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            cliLinkReader: FleetHarness.noCliLink,
            hostSshSyncer: { hostName in
                stub.lock.withLock { stub.synced.append(hostName) }
                return HostSshSyncResult(ok: true, computers: 0, pinned: 0, entries: 0, certSigned: true)
            },
            serverChecker: { _, _, _ throws(RavineError) in ServerCheckResult(outcome: .ready, os: "Linux", arch: "x86_64") },
            serverInstaller: { _, _, _, _, onProgress throws(RavineError) in
                onProgress(ServerInstallProgress(phase: .programs, bytesSent: 100, bytesTotal: 200))
                onProgress(ServerInstallProgress(phase: .runtime, bytesSent: 400, bytesTotal: 400))
                onProgress(ServerInstallProgress(phase: .service, bytesSent: 0, bytesTotal: 1))
                return stub.lock.withLock { stub.nextResult }
            },
            localVersion: "0.2.0")
        fleet.sync()
        fleet.start()
        try await withFleet(fleet) {
            let ready = ServerCheckResult(outcome: .ready, platform: .linux, os: "Linux", arch: "x86_64")

            let hashStage = await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: ready)
            #expect(hashStage == .failHash(file: "gvproxy"))
            #expect(try registry.load().isEmpty)

            stub.lock.withLock {
                stub.nextResult = ServerInstallResult(
                    outcome: .serviceStartFailed,
                    journalCommand: "ssh me@gpu-box journalctl --user -u ravine-engine -n 40")
            }
            let startStage = await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: ready)
            #expect(startStage == .failStart(journalCommand: "ssh me@gpu-box journalctl --user -u ravine-engine -n 40"))
            #expect(try registry.load().isEmpty)

            stub.lock.withLock {
                stub.nextResult = ServerInstallResult(
                    outcome: .failed, detail: "A file is at ~/.local/bin/ravine on this server.", reason: .fileInWay)
            }
            let failInstallStage = await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: ready)
            guard case .failInstall(let failTitle, let failDetail) = failInstallStage else {
                Issue.record("expected .failInstall for file_in_way, got \(failInstallStage)")
                return
            }
            #expect(failTitle == "File in the way on gpu-box" && failDetail == "A file is at ~/.local/bin/ravine on gpu-box.")
            #expect(try registry.load().isEmpty)

            let noBundleBridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
            let noBundleFleet = FleetStore(
                bridge: noBundleBridge,
                registry: nil,
                cliLinkReader: FleetHarness.noCliLink,
                bundleDirectoryProvider: { nil },
                localVersion: "0.2.0")
            let noBundleStage = await noBundleFleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: ready)
            try? await noBundleBridge.close()
            guard case .failInstall(let nbTitle, _) = noBundleStage else {
                Issue.record("expected .failInstall for missing bundle, got \(noBundleStage)")
                return
            }
            #expect(nbTitle.contains("not bundled"))

            stub.lock.withLock {
                stub.nextResult = ServerInstallResult(
                    outcome: .ok,
                    remoteRavinePath: "/home/me/.local/bin/ravine",
                    remoteDataDir: "/home/me/.local/share/ravine")
            }
            var seenPhases: [ServerInstallPhase] = []
            let okStage = await fleet.installAndAddServer(
                name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: ready
            ) { progress in
                seenPhases.append(progress.phase)
            }
            #expect(okStage == .live(serverName: "gpu-box"))
            #expect(seenPhases.contains(.programs))
            #expect(seenPhases.contains(.runtime))
            #expect(seenPhases.contains(.service))
            let saved = try #require(try registry.load().first { $0.name == "gpu-box" })
            #expect(saved.remoteRavinePath == "/home/me/.local/bin/ravine")
            #expect(stub.lock.withLock { stub.synced.contains("gpu-box") })

            fleet.sync()
            #expect(fleet.reachability(of: .remote("gpu-box")) == .live)
        }
    }

    // -----------------------------------------------------------------------------------------
    // server-updated-and-uninstalled (MANDATORY plan/ BINDING #4)
    // -----------------------------------------------------------------------------------------

    @Test func inPlaceUpdateKeepsComputersUpAndBreakingVersionPromptsMacUpdate() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let registry = HostRegistry(dataDirectory: folder.path)
        let entry = HostEntry(name: "devbox", sshTarget: "me@devbox", arch: "x86_64", os: "Linux")
        try registry.add(entry, nowNs: 1)

        final class UpdateControl: @unchecked Sendable {
            let lock = NSLock()
            var didEnterUpdate = false
            private var released = false
            let releaseUpdate = DispatchSemaphore(value: 0)
            var checkCount = 0
            var installCount = 0
            var syncCount = 0
            var nextCheck = ServerCheckResult(
                outcome: .olderInstalled,
                platform: .linux,
                installedVersion: "0.1.4",
                installedProtocol: 8)
            func releaseOnce() {
                let shouldSignal = lock.withLock { () -> Bool in
                    guard !released else { return false }
                    released = true
                    return true
                }
                if shouldSignal { releaseUpdate.signal() }
            }
        }
        let ctrl = UpdateControl()

        let sim = FleetSim(initialHosts: [.local, devbox])
        let bridge = try PresenterBridge(
            client: sim.backend,
            hosts: [(.local, .local(dataDirectory: folder.path)), (entry.id, entry.presenterConfig)])
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            dataDirectory: folder.path,
            userSshConfig: folder.appendingPathComponent("user_ssh_config").path,
            cliLinkReader: FleetHarness.noCliLink,
            hostSshSyncer: { _ in
                ctrl.lock.withLock { ctrl.syncCount += 1 }
                return HostSshSyncResult(ok: true, certSigned: true)
            },
            serverChecker: { _, _, _ throws(RavineError) in
                ctrl.lock.withLock {
                    ctrl.checkCount += 1
                    return ctrl.nextCheck
                }
            },
            serverInstaller: { _, _, _, _, _ throws(RavineError) in
                ctrl.lock.withLock {
                    ctrl.installCount += 1
                    ctrl.didEnterUpdate = true
                }
                ctrl.releaseUpdate.wait()
                return ServerInstallResult(outcome: .ok, remoteRavinePath: "/home/me/.local/bin/ravine")
            },
            localVersion: "0.2.0",
            versionProbeRetry: .milliseconds(5))
        fleet.sync()
        fleet.start()
        try await withFleet(fleet, beforeStop: { ctrl.releaseOnce() }) {
            try await waitUntil("auto-update enters installer") {
                ctrl.lock.withLock { ctrl.didEnterUpdate }
            }
            #expect(ctrl.lock.withLock { ctrl.didEnterUpdate })
            try await waitUntil("devbox shows Updating…") {
                fleet.reachability(of: devbox).badge() == "Updating…"
            }
            #expect(fleet.reachability(of: devbox) == .updating(from: "0.1.4", to: "0.2.0"))
            #expect(fleet.reachability(of: devbox).badge() == "Updating…")
            #expect(!fleet.canAct(on: devbox))

            let syncsBeforeRelease = ctrl.lock.withLock { ctrl.syncCount }
            ctrl.releaseOnce()

            try await waitUntil("devbox live at 0.2.0 after update") {
                fleet.reachability(of: devbox) == .live && fleet.remoteVersions[devbox] == "0.2.0"
            }
            #expect(fleet.reachability(of: devbox) == .live)
            #expect(fleet.remoteVersions[devbox] == "0.2.0")
            #expect(try registry.load().first?.remoteRavinePath == "/home/me/.local/bin/ravine")
            try await waitUntil("post-update SSH sync ran") {
                ctrl.lock.withLock { ctrl.syncCount } > syncsBeforeRelease
            }
            #expect(ctrl.lock.withLock { ctrl.syncCount } > syncsBeforeRelease)

            // Case A: breaking protocol bump on server, probe cannot read remote version.
            let installsBeforeBreak = ctrl.lock.withLock { ctrl.installCount }
            let checksBeforeBreak = ctrl.lock.withLock { ctrl.checkCount }
            ctrl.lock.withLock {
                ctrl.nextCheck = ServerCheckResult(outcome: .unreachable)
            }
            sim.crash(devbox, code: .versionUnsupported)
            fleet.sync()
            try await waitUntil("devbox shares no protocol, its release unknown") {
                fleet.reachability(of: devbox) == .noSharedProtocol(localVersion: "0.2.0")
            }
            #expect(fleet.reachability(of: devbox).badge() == "Different version")
            #expect(
                OnboardingCopy.noSharedProtocolNote(hostName: "devbox", localVersion: "0.2.0")
                    == "The Ravine on devbox and the one on this Mac (0.2.0) share no protocol, "
                    + "and which release runs there could not be read. ssh still works.")
            #expect(!fleet.canAct(on: devbox))
            #expect(ctrl.lock.withLock { ctrl.installCount } == installsBeforeBreak, "never downgrades server")
            #expect(fleet.sshCommandFor(host: devbox, bareAlias: "api")?.contains("api.devbox") == true)
            try await waitUntil("the server is asked again") {
                ctrl.lock.withLock { ctrl.checkCount } >= checksBeforeBreak + 3
            }
            #expect(ctrl.lock.withLock { ctrl.installCount } == installsBeforeBreak, "never downgrades server")

            // Case B: reconnect live briefly, then hit breaking version where probe discovers "0.3.0".
            sim.restart(devbox)
            fleet.sync()
            try await waitUntil("devbox back live") {
                fleet.reachability(of: devbox) == .live
            }
            ctrl.lock.withLock {
                ctrl.nextCheck = ServerCheckResult(
                    outcome: .newerInstalled,
                    platform: .linux,
                    installedVersion: "0.3.0",
                    installedProtocol: 10)
            }
            sim.crash(devbox, code: .versionUnsupported)
            fleet.sync()
            try await waitUntil("devbox prompts Update Mac app with probed 0.3.0") {
                fleet.reachability(of: devbox) == .updateMacApp(localVersion: "0.2.0", remoteVersion: "0.3.0")
            }
            #expect(fleet.reachability(of: devbox) == .updateMacApp(localVersion: "0.2.0", remoteVersion: "0.3.0"))
            #expect(fleet.remoteVersions[devbox] == "0.3.0")
            #expect(
                OnboardingCopy.updateMacAppNote(hostName: "devbox", localVersion: "0.2.0", remoteVersion: "0.3.0")
                    == "Update Ravine on this Mac (0.2.0 → 0.3.0). ssh still works.")
            let checksOnceKnown = ctrl.lock.withLock { ctrl.checkCount }
            try await Task.sleep(for: .milliseconds(60))
            #expect(ctrl.lock.withLock { ctrl.checkCount } == checksOnceKnown, "a server that answered is not asked again")
            #expect(ctrl.lock.withLock { ctrl.installCount } == installsBeforeBreak, "still never downgrades server")
        }
    }

    /// Helper for update state-machine tests over `FleetSim` + `PresenterBridge` + `FleetStore`.
    private func updating(
        _ checks: [ServerCheckResult?], unsupported: Bool = false, ends: [ServerInstallOutcome] = [.ok], sending: Bool = false, stays: Bool = false,
        detail: String? = nil, reason: ServerInstallReason? = nil, foundVersion: String? = nil,
        recheckAfter: Duration = .milliseconds(10), onReconnect: @escaping @Sendable () -> Void = {},
        registered: String? = nil, keeps: String? = nil, onInstall: @escaping @Sendable (_ dataDir: String?) -> Void = { _ in },
        _ body: @MainActor (FleetStore, FleetSim, _ checks: @Sendable () -> Int, _ installs: @Sendable () -> Int) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-older-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        let entry = HostEntry(name: "devbox", sshTarget: "me@devbox", remoteDataDir: registered, arch: "x86_64", os: "Linux")
        try registry.add(entry, nowNs: 1)
        let count = Mutex((checks: 0, installs: 0, installed: false))
        let sim = FleetSim(initialHosts: [.local, devbox])
        if unsupported {
            sim.crash(devbox, code: .versionUnsupported, notify: false)
        }
        sim.setReconnectHandler { name, s in
            guard name == "devbox" else { return }
            onReconnect()
            if !unsupported || count.withLock({ $0.installed }) {
                s.restart(.remote("devbox"))
            }
        }
        let bridge = try PresenterBridge(
            client: sim.backend,
            hosts: [(.local, .local(dataDirectory: folder.path)), (entry.id, entry.presenterConfig)])
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            cliLinkReader: FleetHarness.noCliLink,
            serverChecker: { _, _, _ throws(RavineError) in
                let n = count.withLock { c in
                    c.checks += 1
                    return c.checks
                }
                guard let check = checks[min(n, checks.count) - 1] else { throw .failed(.engineUnreachable, message: "") }
                return check
            },
            serverInstaller: { _, dataDir, _, _, onProgress throws(RavineError) in
                onInstall(dataDir)
                onProgress(ServerInstallProgress(phase: .programs, bytesSent: sending ? 1 : 0, bytesTotal: 9))
                let end = count.withLock { c in
                    c.installs += 1
                    let end = ends[min(c.installs, ends.count) - 1]
                    if end == .ok, !stays { c.installed = true }
                    return end
                }
                return ServerInstallResult(
                    outcome: end, remoteRavinePath: end == .ok ? "/home/me/.local/bin/ravine" : nil, detail: end == .ok ? nil : detail,
                    reason: end == .ok ? nil : reason, foundVersion: end == .ok ? nil : foundVersion, keptDataDir: keeps)
            },
            localVersion: "0.2.0",
            recheckAfter: recheckAfter,
            versionProbeRetry: .milliseconds(5))
        fleet.sync()
        fleet.start()
        try await withFleet(fleet) {
            try await body(fleet, sim, { count.withLock { $0.checks } }, { count.withLock { $0.installs } })
        }
    }

    /// A server that could not be asked for its version as it connected is asked at its next
    /// connection, and updated then.
    @Test(arguments: [ServerCheckResult(outcome: .unreachable), nil])
    func aVersionCheckThatDidNotReachTheServerIsMadeAgain(first: ServerCheckResult?) async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.4", installedProtocol: 8)
        try await updating([first, older], recheckAfter: .seconds(3600)) { fleet, sim, checks, installs in
            try await waitUntil("the first check failed") { checks() == 1 && fleet.reachability(of: devbox) == .live }
            sim.crash(devbox)
            fleet.sync()
            try await waitUntil("devbox offline") { !fleet.reachability(of: devbox).isLive }
            sim.restart(devbox)
            fleet.sync()
            try await waitUntil("devbox updated") { installs() == 1 && fleet.reachability(of: devbox) == .live }
            #expect(checks() == 3)
        }
    }

    /// A server is never set back to an older release: it is asked again just before an install, when
    /// another Mac may have updated it since, and left alone when nothing tells which engine it runs.
    @Test func aServerAnotherMacUpdatedMeanwhileIsNotSetBack() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.4", installedProtocol: 8)
        let newer = ServerCheckResult(outcome: .newerInstalled, installedVersion: "0.3.0", installedProtocol: 10)
        for unsupported in [false, true] {
            try await updating([older, newer], unsupported: unsupported) { fleet, _, checks, installs in
                try await waitUntil("devbox is known newer") { fleet.remoteVersions[devbox] == "0.3.0" }
                #expect(checks() == 2 && installs() == 0)
                #expect(fleet.reachability(of: devbox)
                    == (unsupported ? .updateMacApp(localVersion: "0.2.0", remoteVersion: "0.3.0") : .live))
                await fleet.updateServer("devbox")
                #expect(installs() == 0)
            }
            let untold = ServerCheckResult(
                outcome: .olderInstalled, installedVersion: "0.1.4", installedProtocol: 8, tellsRunningEngine: false)
            try await updating([untold], unsupported: unsupported) { fleet, _, checks, installs in
                try await waitUntil("devbox was asked") { checks() >= 1 }
                await fleet.updateServer("devbox")
                #expect(installs() == 0)
            }
        }

        for unsupported in [false, true] {
            try await updating(
                [older], unsupported: unsupported, ends: [.failed], detail: "the server runs a newer Ravine", reason: .newerInstalled,
                foundVersion: "0.3.0", recheckAfter: .seconds(60)
            ) { fleet, _, _, installs in
                try await waitUntil("devbox is known newer") {
                    fleet.remoteVersions[devbox] == "0.3.0" && fleet.reachability(of: devbox)
                        == (unsupported ? .updateMacApp(localVersion: "0.2.0", remoteVersion: "0.3.0") : .live)
                }
                #expect(installs() == 1)
                let stage = await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: older)
                guard case .serverNewer(let shown) = stage else { Issue.record("\(stage)"); return }
                #expect(shown.installedVersion == "0.3.0" && fleet.remoteHosts.map(\.name) == ["devbox"])
            }
        }

        for outcome in [ServerCheckOutcome.ready, .olderInstalled, .rootNeeded] {
            let found = outcome == .ready ? nil : "0.1.4"
            let hidden = ServerCheckResult(outcome: outcome, installedVersion: found, serviceActive: true, tellsRunningEngine: false)
            try await updating([hidden]) { fleet, _, _, installs in
                let stage = await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: hidden)
                guard case .leftAsIs(let title, let detail) = stage else { Issue.record("\(outcome): \(stage)"); return }
                #expect(AddServerView.step(of: stage) == AddServerView.step(of: .serverNewer(hidden)))
                #expect(title == "Ravine on gpu-box is left as it is" && detail.contains("ravine-engine.service"))
                #expect(detail.hasSuffix(found == nil
                    ? "Put the ravine of the release that runs there in ~/.local/bin, then check again."
                    : "The ravine found there is 0.1.4. If that is the release that runs, update Ravine there to 0.2.0. "
                        + "If not, put the ravine of the release that runs there in ~/.local/bin. Then check again."))
                #expect(await fleet.checkServerForAdd(target: "me@gpu-box", name: nil, remoteDataDir: nil) == stage)
                #expect(installs() == 0 && fleet.remoteHosts.map(\.name) == ["devbox"])
            }
        }

        let elsewhere = ServerCheckResult(
            outcome: .installed, dataDir: "/srv/b", installedVersion: "0.2.0", serviceActive: true, servesDataDir: false,
            leftDataDir: "/srv/ravine", relation: .same)
        try await updating([elsewhere], ends: [.ok]) { fleet, _, _, installs in
            let before = installs()
            let stage = await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: "/srv/b", check: elsewhere)
            #expect(stage == .live(serverName: "gpu-box") && installs() == before + 1)
        }
        #expect(OnboardingCopy.updatePlan(elsewhere, hostName: "gpu-box", version: "0.2.0") == [
            "The engine on gpu-box uses /srv/ravine. After this it uses /srv/b, "
                + "and the computers in /srv/ravine stay on disk but are no longer listed."
        ])
        #expect(OnboardingCopy.updatePlan(older, hostName: "gpu-box", version: "0.2.0") == [
            "Updates gpu-box to 0.2.0 in place. Running computers stay up."
        ])

        let spaced = ServerCheckResult(
            outcome: .installed, installedVersion: "0.2.0", installedProtocol: 9,
            installedRavinePath: "/opt/my ravine/ravine", serviceActive: true)
        try await updating([spaced]) { fleet, _, _, installs in
            let stage = await fleet.checkServerForAdd(target: "me@gpu-box", name: nil, remoteDataDir: nil)
            guard case .leftAsIs(_, let detail) = stage else { Issue.record("\(stage)"); return }
            #expect(detail.contains("/opt/my ravine/ravine") && detail.contains("~/.local/bin/ravine"))
            for check in [spaced, ServerCheckResult(outcome: .ready)] {
                #expect(await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: check) == stage)
            }
            #expect(installs() == 0 && fleet.remoteHosts.map(\.name) == ["devbox"])
        }

        let homed = ServerCheckResult(
            outcome: .installed, homeDir: "/home/me@corp.com", installedVersion: "0.2.0", installedProtocol: 9,
            installedRavinePath: "/home/me@corp.com/.local/bin/ravine", serviceActive: true)
        try await updating([homed]) { fleet, _, _, _ in
            let stage = await fleet.checkServerForAdd(target: "me@gpu-box", name: nil, remoteDataDir: nil)
            guard case .leftAsIs(_, let detail) = stage else { Issue.record("\(stage)"); return }
            #expect(detail == "Its ravine is at /home/me@corp.com/.local/bin/ravine, and the name of the home folder there "
                + "cannot be used: only a path of letters, digits, ., _, - and / can.")
        }

        try await updating([newer]) { fleet, _, _, installs in
            #expect(await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: older)
                == .serverNewer(newer))
            #expect(installs() == 0 && fleet.remoteHosts.map(\.name) == ["devbox"])
        }
    }

    /// A server whose engine has a data folder of its own keeps it unless another is asked for: it is
    /// installed for, registered and said.
    @Test func aServerKeepsTheDataFolderItsServiceHas() async throws {
        let asked = Mutex<[String?]>([])
        let note: @Sendable (String?) -> Void = { dir in asked.withLock { $0.append(dir) } }
        func folder(of name: String, in fleet: FleetStore) -> String? { fleet.remoteHosts.first { $0.name == name }?.remoteDataDir }
        let older = ServerCheckResult(
            outcome: .olderInstalled, dataDir: "/srv/ravine", installedVersion: "0.1.4", serviceActive: true, keptDataDir: "/srv/ravine", relation: .older)
        let same = ServerCheckResult(
            outcome: .installed, dataDir: "/srv/ravine", installedVersion: "0.2.0", serviceActive: true, keptDataDir: "/srv/ravine", relation: .same)

        try await updating([same], keeps: "/srv/ravine", onInstall: note) { fleet, _, _, installs in
            #expect(await fleet.checkServerForAdd(target: "me@gpu-box", name: nil, remoteDataDir: nil) == .planInstalled(same))
            #expect(await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: same) == .live(serverName: "gpu-box"))
            #expect(await fleet.installAndAddServer(name: "gpu-two", target: "me@gpu-two", remoteDataDir: nil, check: older) == .live(serverName: "gpu-two"))
            try await fleet.addAlreadyInstalledServer(name: "gpu-three", target: "me@gpu-three", remoteDataDir: nil, check: same)
            for name in ["gpu-box", "gpu-two", "gpu-three"] { #expect(folder(of: name, in: fleet) == "/srv/ravine", "\(name)") }
            #expect(installs() == 0)
        }
        for (kept, registered) in [("/srv/ravine", "/srv/ravine"), ("", nil)] as [(String, String?)] {
            asked.withLock { $0 = [] }
            try await updating([older], recheckAfter: .seconds(60), keeps: kept, onInstall: note) { fleet, _, _, _ in
                let stage = await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: older)
                #expect(stage == .live(serverName: "gpu-box") && folder(of: "gpu-box", in: fleet) == registered)
            }
            #expect(asked.withLock { !$0.isEmpty && $0.allSatisfy { $0 == nil } })
        }
        #expect(OnboardingCopy.dataFolder(same, hostName: "gpu-box") == "Its data is in /srv/ravine, as before.")
        #expect(OnboardingCopy.updatePlan(older, hostName: "gpu-box", version: "0.2.0").last == "Its data is in /srv/ravine, as before.")

        for (serves, given) in [(false, nil), (true, "/srv/old")] as [(Bool, String?)] {
            asked.withLock { $0 = [] }
            let found = ServerCheckResult(
                outcome: .olderInstalled, dataDir: "/srv/old", installedVersion: "0.1.4", serviceActive: true, servesDataDir: serves,
                leftDataDir: serves ? nil : "/srv/ravine", relation: .older)
            try await updating([found], registered: "/srv/old", onInstall: note) { fleet, _, _, installs in
                try await waitUntil("devbox is updated") { installs() == 1 && fleet.serverUpdateState[devbox] == .same }
            }
            #expect(asked.withLock { $0 } == [given])
        }
    }

    /// An update leaves the service the data folder it has: the server is registered and reached with
    /// that one from then on, also after the app opens again.
    @Test func anUpdateRegistersTheDataFolderTheServiceKept() async throws {
        let ravinePath = "/home/me/.local/bin/ravine"
        let said = Mutex(ravinePath), kept = Mutex("/srv/ravine")
        let h = try FleetHarness(
            serverChecker: { _, _, _ throws(RavineError) in
                ServerCheckResult(outcome: .olderInstalled, platform: .linux, installedVersion: "0.1.4", servesDataDir: false, relation: .older)
            },
            serverInstaller: { _, _, _, _, _ throws(RavineError) in
                ServerInstallResult(outcome: .ok, remoteRavinePath: said.withLock { $0 }, keptDataDir: kept.withLock { $0 })
            })
        for (path, folder, registered) in [
            (ravinePath, "/srv/ravine", "/srv/ravine"),
            ("/home/my user/ravine", "/srv/my data", "/srv/ravine"), ("ravine", "relative", "/srv/ravine"), ("", "/-flag", "/srv/ravine"),
            (ravinePath, "", nil),
        ] as [(String, String, String?)] {
            said.withLock { $0 = path }
            kept.withLock { $0 = folder }
            await h.fleet.updateServer("devbox")
            let reached = SSHEndpoint(sshTarget: "me@devbox", remoteDataDir: registered, remoteRavinePath: ravinePath)
            #expect(try h.registry.load().first?.endpoint == reached)
            #expect(h.fleet.entry(for: devbox)?.endpoint == reached)
            #expect(h.fleet.registryError == nil)
        }
        await h.cleanUp()
    }

    /// A fleet that keeps no list holds a server to what every list takes, before anything is asked of it.
    @Test func aServerIsHeldToWhatEveryListTakesWithNoList() async throws {
        let ready = ServerCheckResult(outcome: .ready, platform: .linux)
        let checks = Mutex(0)
        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge, registry: nil,
            cliLinkReader: FleetHarness.noCliLink,
            serverChecker: { _, _, _ throws(RavineError) in
                checks.withLock { $0 += 1 }
                return ready
            },
            localVersion: "0.2.0")
        for (target, name, folder, why) in [
            ("me@gpu box", nil, nil, .invalidSSHTarget("me@gpu box")), ("me@gpu", "dev", nil, .domainEnding("dev")),
            ("me@gpu", "My Box", nil, .invalidName("My Box")), ("me@gpu", nil, "srv/ravine", .invalidRemoteDataDir("srv/ravine")),
        ] as [(String, String?, String?, HostRegistryError)] {
            #expect(await fleet.checkServerForAdd(target: target, name: name, remoteDataDir: folder) == .target)
            #expect(fleet.addServerError == why.errorDescription)
            #expect(await fleet.installAndAddServer(name: name ?? "gpu", target: target, remoteDataDir: folder, check: ready) == .target)
            await #expect(throws: why) {
                try await fleet.addAlreadyInstalledServer(name: name ?? "gpu", target: target, remoteDataDir: folder, check: ready)
            }
        }
        #expect(fleet.remoteHosts.isEmpty && checks.withLock { $0 } == 0)
        #expect(await fleet.checkServerForAdd(target: "me@dev.example.com", name: nil, remoteDataDir: nil) == .planReady(ready))
        await fleet.stopRemoteHosts()
        try? await bridge.close()
    }

    /// An older server that speaks no version of the protocol this Mac does is updated in place, as
    /// any older one: it is never taken for a newer one that asks for this Mac's app to be updated.
    @Test func anOlderServerPastABreakingVersionIsUpdatedInPlace() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.0", installedProtocol: 7)
        try await updating([older], unsupported: true) { fleet, _, _, installs in
            try await waitUntil("devbox updated and live") {
                installs() == 1 && fleet.reachability(of: devbox) == .live && fleet.serverUpdateState[devbox] == .same
            }
            #expect(fleet.remoteVersions[devbox] == "0.2.0")
        }
        // Unreadable hosts.json surfaces registryError.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-unread-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        for text in ["not json", #"{"servers":[]}"#] {
            try Data(text.utf8).write(to: registry.fileURL)
            let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
            let unread = FleetStore(
                bridge: bridge, registry: registry,
                cliLinkReader: FleetHarness.noCliLink)
            #expect(unread.registryError?.errorDescription
                == "hosts.json is unreadable: it is not a list of servers Ravine can read")
            try FileManager.default.removeItem(at: registry.fileURL)
            try await unread.addHost(HostEntry(name: "mini", sshTarget: "me@mini"))
            #expect(unread.registryError != nil)
            await unread.stopRemoteHosts()
            try? await bridge.close()
        }
    }

    /// A server the list has no room for, or no other place for, is refused before anything is asked
    /// of it or installed on it, also when `ravine` filled the list since the app read it.
    @Test func aServerTheListCannotTakeIsNeverInstalledOn() async throws {
        let ready = ServerCheckResult(outcome: .ready, os: "Linux", arch: "x86_64")
        try await updating([ServerCheckResult(outcome: .installed, installedVersion: "0.2.0", installedProtocol: 9), ready]) {
            fleet, _, checks, installs in
            try await waitUntil("devbox was asked") { checks() == 1 }
            let registry = try #require(fleet.registry)
            try registry.add(HostEntry(name: "mini", sshTarget: "me@mini"), nowNs: 1)
            #expect(await fleet.installAndAddServer(name: "mini", target: "me@other", remoteDataDir: nil, check: ready) == .target)
            #expect(fleet.addServerError == "mini is already added.")
            for i in 0..<62 { try registry.add(HostEntry(name: "h\(i)", sshTarget: "h"), nowNs: 1) }
            #expect(await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: ready) == .target)
            #expect(fleet.addServerError == "Ravine keeps at most 64 servers. Remove one, then try again.")
            #expect(await fleet.checkServerForAdd(target: "me@gpu-box", name: nil, remoteDataDir: nil) == .target)
            #expect(checks() == 1 && installs() == 0)
            #expect(try registry.load().count == 64)
        }
    }

    /// A server that cannot connect and answered, or failed its update, is not asked for its version at
    /// every moment: once in a while (`recheckAfter`) is enough to follow what is done there.
    @Test func aServerThatStaysUnableToConnectIsSeldomAskedAgain() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.0", installedProtocol: 7)
        let rootless = ServerCheckResult(outcome: .rootNeeded, lingerOk: false, installedVersion: "0.1.0", installedProtocol: 7, relation: .older)
        let untold = ServerCheckResult(outcome: .ready, tellsRunningEngine: false)
        for (first, asked, installed) in [(older, 2, 1), (rootless, 1, 0), (untold, 1, 0)] {
            try await updating(
                [first, first, nil], unsupported: true, ends: [.failed], recheckAfter: .seconds(3600)
            ) { _, _, checks, installs in
                try await waitUntil("it was asked") { checks() == asked && installs() == installed }
                try await Task.sleep(for: .milliseconds(60))
                #expect(checks() == asked && installs() == installed)
            }
        }
        try await updating([rootless, nil], unsupported: true, recheckAfter: .milliseconds(200)) { _, _, checks, _ in
            try await waitUntil("it was asked again") { checks() == 2 }
            try await Task.sleep(for: .milliseconds(50))
            #expect(checks() == 2)
        }
    }

    /// "Update Mac app" is said of a server known to be newer, and of no other, at no moment: what a
    /// row reads is taken at every change of the fleet.
    @Test func onlyAServerKnownNewerAsksForThisMacsUpdate() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.0", installedProtocol: 7)
        let untold = ServerCheckResult(outcome: .installed, installedVersion: "0.2.0", installedProtocol: 9, tellsRunningEngine: false)
        let same = ServerCheckResult(outcome: .installed, installedVersion: "0.2.0", installedProtocol: 9)
        @MainActor final class Badges {
            var seen: [String] = []
            func follow(_ fleet: FleetStore, _ host: HostID) {
                let badge = withObservationTracking { fleet.reachability(of: host).badge() } onChange: {
                    Task { @MainActor in self.follow(fleet, host) }
                }
                if seen.last != badge { seen.append(badge) }
            }
        }
        for (checks, ends, last) in [
            ([untold], [ServerInstallOutcome.ok], "Different version"), ([older], [.ok], "Update failed"),
            ([same], [.ok], "Other engine"), ([older, older, same], [.ok], "Other engine"),
        ] {
            try await updating(checks, unsupported: true, ends: ends, stays: true) { fleet, _, _, _ in
                let badges = Badges()
                badges.follow(fleet, devbox)
                try await waitUntil("the row reads \(last)") { badges.seen.last == last }
                #expect(!badges.seen.contains("Update Mac app"), "\(badges.seen)")
                #expect(badges.seen.count { $0 == "Different version" } <= 1, "\(badges.seen)")
                if last == "Other engine" {
                    #expect(OnboardingCopy.otherEngineNote(hostName: "devbox", version: "0.2.0")
                        == "Ravine on devbox is of this Mac's release (0.2.0), but another engine answers there. "
                        + "This Mac connects once the one of 0.2.0 runs in its place. ssh still works.")
                }
            }
        }
    }

    /// Such a server cannot connect, so it is asked for its version until one check is
    /// answered, the one just before the install too.
    @Test(arguments: [ServerCheckResult(outcome: .unreachable), nil])
    func aServerThatCannotConnectIsAskedForItsVersionUntilItAnswers(silence: ServerCheckResult?) async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.0", installedProtocol: 7)
        try await updating([silence, silence, older, silence, older], unsupported: true) { fleet, _, checks, installs in
            try await waitUntil("devbox updated and live") { installs() == 1 && fleet.reachability(of: devbox) == .live }
            #expect(checks() >= 6)
        }
        try await updating([older, silence], unsupported: true) { fleet, _, checks, installs in
            try await waitUntil("devbox is known older, and silent") { checks() >= 3 }
            let asked = checks()
            var shown: Set<String> = []
            try await waitUntil("it is asked again") {
                shown.insert(fleet.reachability(of: devbox).badge())
                return checks() >= asked + 3
            }
            #expect(shown == ["Connecting"] && fleet.remoteVersions[devbox] == "0.1.0" && installs() == 0)
        }
    }

    /// An install that did not reach the server is no failed update: it is made again as the server
    /// answers. One cut on its way is too, a few times, as it has every file to send again.
    @Test func anInstallThatDidNotReachTheServerIsMadeAgain() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.0", installedProtocol: 7)
        for (sending, lost) in [(false, 5), (true, 2)] {
            try await updating(
                [older], unsupported: true, ends: Array(repeating: .unreachable, count: lost) + [.ok], sending: sending
            ) { fleet, _, _, installs in
                try await waitUntil("devbox updated and live") {
                    #expect(fleet.reachability(of: devbox).badge() != "Update failed")
                    return fleet.reachability(of: devbox) == .live
                }
                #expect(installs() == lost + 1)
            }
        }
        try await updating([older], unsupported: true, ends: [.unreachable], sending: true) { fleet, _, checks, installs in
            try await waitUntil("the failure is said") {
                fleet.reachability(of: devbox)
                    == .updateFailed(from: "0.1.0", to: "0.2.0", why: ServerInstallResult(outcome: .unreachable))
            }
            let asked = checks()
            try await waitUntil("it is asked again") { checks() >= asked + 3 }
            #expect(installs() == 3)
        }
    }

    /// An install that may still be finishing, or whose engine is still starting, is no failed update
    /// either: the server is asked again, a few times, and then the reason is said.
    @Test func anInstallWhoseEndIsNotKnownIsAskedAboutAgain() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.0", installedProtocol: 7)
        for reason in [ServerInstallReason.unfinished, .stillStarting, .busy, .changedMeanwhile] {
            try await updating([older], unsupported: true, ends: [.failed, .failed, .ok], detail: "x", reason: reason) { fleet, _, _, installs in
                try await waitUntil("devbox updated and live, after \(reason)") {
                    #expect(fleet.reachability(of: devbox).badge() != "Update failed")
                    return fleet.reachability(of: devbox) == .live
                }
                #expect(installs() == 3)
            }
        }
        let said = "Ravine 0.2.0 is on this server and its engine started, but it does not answer yet. Check again in a few minutes."
        try await updating([older], unsupported: true, ends: [.failed], detail: said, reason: .stillStarting) { fleet, _, checks, installs in
            let why = ServerInstallResult(outcome: .failed, detail: said, reason: .stillStarting)
            try await waitUntil("the reason is said") {
                fleet.reachability(of: devbox) == .updateFailed(from: "0.1.0", to: "0.2.0", why: why)
            }
            let asked = checks()
            try await waitUntil("it is asked again") { checks() >= asked + 3 }
            #expect(installs() == 3)
            #expect(OnboardingCopy.updateFailedNote(hostName: "devbox", from: "0.1.0", to: "0.2.0", why: why)
                == "Ravine on devbox could not be updated (0.1.0 → 0.2.0). Ravine 0.2.0 is on devbox and its engine started, "
                + "but it does not answer yet. Check again in a few minutes. It is tried again when you open Ravine again. ssh still works.")
            let stage = await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: older)
            #expect(stage == .installUnknown(
                title: "Ravine on gpu-box is still starting",
                detail: said.replacingOccurrences(of: "this server", with: "gpu-box")))
            #expect(AddServerView.step(of: stage) == 2)
        }
        let unfinished = FleetStore.installFailureCopy(hostName: "devbox", result: ServerInstallResult(
            outcome: .failed, detail: "the server stopped answering", reason: .unfinished))
        #expect(unfinished.title == "The install on devbox may still be finishing" && unfinished.detail == "The server stopped answering.")
        #expect(OnboardingCopy.installFailure(ServerInstallResult(
            outcome: .serviceStartFailed, detail: "Ravine 0.2.0 did not start on this server, so 0.1.4 runs there again.", reason: .wentBack), hostName: "devbox")
            == "Ravine 0.2.0 did not start on devbox, so 0.1.4 runs there again.")
    }

    /// A reason this Mac knows is said though the sentence that came with it was lost, and a sentence
    /// is said though this Mac does not know its reason: in Add server and in the Servers panel.
    @Test func aReasonAndItsSentenceAreEachSaidWithoutTheOther() async throws {
        let reasons: [(ServerInstallReason, String)] = [
            (.newerInstalled, "devbox runs a newer Ravine."), (.engineUnknown, "Ravine on devbox is left as it is."),
            (.changedMeanwhile, "Ravine on devbox changed meanwhile."), (.busy, "Another install is finishing on devbox."),
            (.noFlock, "flock is missing on devbox."), (.noSystemd, "systemctl --user does not answer on devbox."),
            (.wrongFiles, "The server files are not of this release."), (.wentBack, "Ravine did not start on devbox."),
            (.noneRuns, "Ravine did not start on devbox."), (.systemdFailed, "systemd did not do as asked on devbox."),
            (.stillStarting, "Ravine on devbox is still starting."),
            (.fileInWay, "File in the way on devbox."), (.diskFull, "The disk of devbox is full."), (.tarFailed, "Could not unpack files on devbox."),
            (.badManifest, "The list of files did not reach devbox whole."), (.missingArgs, "The home folder on devbox is not known."),
            (.unfinished, "The install on devbox may still be finishing."), (.puttingBack, "Ravine on devbox is being put back."),
        ]
        for (reason, said) in reasons {
            for outcome in [ServerInstallOutcome.failed, .serviceStartFailed] {
                let cut = ServerInstallResult(outcome: outcome, reason: reason)
                let copy = FleetStore.installFailureCopy(hostName: "devbox", result: cut)
                #expect(copy.title + "." == said && copy.detail == said)
                #expect(OnboardingCopy.installFailure(cut, hostName: "devbox") == said)
            }
        }
        #expect(OnboardingCopy.installFailure(ServerInstallResult(outcome: .failed, detail: "of_later"), hostName: "devbox")
            == "Install failed on devbox (of_later).")
        let later = try JSONDecoder().decode(ServerInstallResult.self, from: Data(
            #"{"outcome":"service_start_failed","detail":"it is Monday on this server","reason":"of_later"}"#.utf8))
        #expect(later.reason == nil && OnboardingCopy.installFailure(later, hostName: "devbox") == "It is Monday on devbox.")
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.4", installedProtocol: 8)
        for (end, reason, detail, stage) in [
            (.serviceStartFailed, nil, "it is Monday on this server",
             .failStart(journalCommand: "journalctl --user -u ravine-engine -n 50 --no-pager", detail: "It is Monday on gpu-box.")),
            (.failed, .stillStarting, nil,
             .installUnknown(title: "Ravine on gpu-box is still starting", detail: "Ravine on gpu-box is still starting.")),
            (.failed, .puttingBack, "What ran on this server is being put back.",
             .installUnknown(title: "Ravine on gpu-box is being put back", detail: "What ran on gpu-box is being put back.")),
        ] as [(ServerInstallOutcome, ServerInstallReason?, String?, AddServerStage)] {
            try await updating([older], ends: [end], detail: detail, reason: reason, recheckAfter: .seconds(3600)) { fleet, _, _, _ in
                #expect(await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: older) == stage)
            }
        }
    }

    /// An update whose end is not known is asked about again without a new connection and without a
    /// refused one: once after each wait, and with three installs at most.
    @Test func anUpdateWhoseEndIsNotKnownIsFollowedUpOnAServerThatStaysConnected() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.4", installedProtocol: 8)
        let newer = ServerCheckResult(outcome: .newerInstalled, installedVersion: "0.3.0", installedProtocol: 9)
        typealias Case = (
            what: String, checks: [ServerCheckResult?], ends: [ServerInstallOutcome], reason: ServerInstallReason?,
            asked: Int, installed: Int, version: String?)
        let reasons: [Case] = [ServerInstallReason.unfinished, .puttingBack, .stillStarting, .busy, .changedMeanwhile].map { reason in
            ("\(String(describing: reason)), then done", [older], [.failed, .failed, .ok], reason, 4, 3, "0.2.0")
        }
        let others: [Case] = [
            ("never known", [older], [.failed], .busy, 4, 3, "0.1.4"),
            ("another Mac updated it", [older, older, newer], [.failed], .busy, 3, 1, "0.3.0"),
            ("silent for a while", [older, older, nil, ServerCheckResult(outcome: .unreachable), older], [.failed, .ok], .busy, 5, 2, "0.2.0"),
            ("silent just before the first install", [older, nil, older], [.ok], nil, 3, 1, "0.2.0"),
            ("not reached by the install", [older], [.unreachable, .ok], nil, 3, 2, "0.2.0"),
        ]
        for c in reasons + others {
            try await updating(c.checks, ends: c.ends, reason: c.reason) { fleet, _, checks, installs in
                try await waitUntil("it is followed up: \(c.what)") {
                    checks() == c.asked && installs() == c.installed && fleet.remoteVersions[devbox] == c.version
                        && fleet.reachability(of: devbox) == .live
                }
                try await Task.sleep(for: .milliseconds(60))
                #expect(checks() == c.asked && installs() == c.installed, "not asked again: \(c.what)")
            }
        }
        try await updating([older], ends: [.failed], reason: .busy, recheckAfter: .seconds(3600)) { _, _, checks, installs in
            try await waitUntil("the first install") { installs() == 1 }
            try await Task.sleep(for: .milliseconds(60))
            #expect(checks() == 2 && installs() == 1)
        }
    }

    /// The same of a server that went away meanwhile. Nothing is asked once it is removed, or the
    /// servers are followed no more.
    @Test func followingUpAnUpdateNeedsNoConnectionAndEndsWithTheServer() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.4", installedProtocol: 8)
        try await updating([older], ends: [.failed], reason: .busy, recheckAfter: .milliseconds(200)) { fleet, sim, _, installs in
            try await waitUntil("the first install") { installs() == 1 }
            sim.crash(devbox)
            fleet.sync()
            try await waitUntil("it is asked again while it is offline") { installs() == 2 }
            #expect(!fleet.reachability(of: devbox).isLive)
        }
        for removes in [true, false] {
            try await updating([older], ends: [.failed], reason: .busy, recheckAfter: .milliseconds(100)) { fleet, _, checks, installs in
                try await waitUntil("the first install") { installs() == 1 }
                if removes { try await fleet.removeHost("devbox") } else { await fleet.stopRemoteHosts() }
                let asked = checks()
                try await Task.sleep(for: .milliseconds(250))
                #expect(checks() == asked && installs() == 1, "removed: \(removes)")
            }
        }
    }

    /// An older server that could not be updated says that, at every later try too: updating this
    /// Mac's app would not help it.
    @Test func anOlderServerThatCouldNotBeUpdatedSaysSo() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.0", installedProtocol: 7)
        try await updating([older], unsupported: true, ends: [.failed]) { fleet, _, checks, installs in
            let failed = HostReachability.updateFailed(from: "0.1.0", to: "0.2.0", why: ServerInstallResult(outcome: .failed))
            try await waitUntil("the failure is said") { fleet.reachability(of: devbox) == failed }
            #expect(fleet.reachability(of: devbox).badge() == "Update failed" && !fleet.canAct(on: devbox))
            let asked = checks()
            try await waitUntil("it is asked again") {
                #expect(fleet.reachability(of: devbox) == failed)
                return checks() >= asked + 5
            }
            #expect(installs() == 1)
        }
        let inWay = "A file is in the way on this server. Move or remove it, then run this again."
        try await updating([older], unsupported: true, ends: [.failed], detail: inWay, reason: .fileInWay) { fleet, _, checks, _ in
            try await waitUntil("it is asked again since it failed") { checks() >= 6 }
            guard case .updateFailed(let from, let to, nil, let why) = fleet.reachability(of: devbox) else {
                Issue.record("\(fleet.reachability(of: devbox))")
                return
            }
            #expect(OnboardingCopy.updateFailedNote(hostName: "devbox", from: from, to: to, why: why)
                == "Ravine on devbox could not be updated (0.1.0 → 0.2.0). A file is in the way on devbox. "
                + "Move or remove it, then run this again. "
                + "It is tried again when you open Ravine again. ssh still works.")
        }
        #expect(OnboardingCopy.installFailure(ServerInstallResult(outcome: .failed, detail: "no space left"), hostName: "devbox")
            == "No space left.")
        let newer = ServerCheckResult(outcome: .newerInstalled, installedVersion: "0.3.0", installedProtocol: 10)
        try await updating([older, older, older, newer], unsupported: true, ends: [.failed]) { fleet, _, checks, installs in
            try await waitUntil("this Mac is the older one") {
                fleet.reachability(of: devbox) == .updateMacApp(localVersion: "0.2.0", remoteVersion: "0.3.0")
            }
            #expect(installs() == 1 && checks() == 4)
        }
    }

    /// An older server that needs something done there first says what, with the command that does it
    /// when there is one, and promises no retry that cannot help. It is updated once that is done.
    @Test func anOlderServerSaysWhatItNeedsBeforeItIsUpdated() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.0", installedProtocol: 7)
        func rootless(kvm: String?, cow: String? = nil, command: String?) -> ServerCheckResult {
            ServerCheckResult(
                outcome: .rootNeeded, kvmOk: kvm == nil, kvmDetail: kvm ?? "kvm group", cowOk: cow == nil, cowDetail: cow ?? "XFS",
                lingerOk: false, lingerDetail: "User linger off",
                installedVersion: "0.1.0", installedProtocol: 7, rootCommand: command, relation: .older)
        }
        let command = "ssh -t me@devbox 'sudo loginctl enable-linger $USER'"
        let denied = rootless(kvm: "/dev/kvm permission denied", command: command)
        let missing = rootless(kvm: "/dev/kvm not found", command: command)
        let ext4 = rootless(
            kvm: nil, cow: "ext4 (no reflink); mount an XFS/Btrfs store or run linux-setup-xfs-store.sh init",
            command: "ssh -t me@devbox 'sudo loginctl enable-linger $USER && sudo linux-setup-xfs-store.sh init /d 64G'")
        let noReflink = rootless(kvm: nil, cow: "XFS without reflink; mount an XFS/Btrfs store or run linux-setup-xfs-store.sh init", command: nil)
        let lingering = "Ravine would stop there as you log out: lingering is off for your user."
        let promised = "Your user there may not use /dev/kvm. \(lingering) Run this in a terminal, and Ravine updates it."
        let mac = ServerCheckResult(
            outcome: .olderInstalled, platform: .mac, os: "Darwin", arch: "arm64", installedVersion: "0.1.0", installedProtocol: 7)
        let begins = "Ravine on devbox needs an update (0.1.0 → 0.2.0). "
        for (checked, note, shownCommand) in [
            ([denied], promised, command), ([older, denied], promised, command),
            ([missing], "Virtualization must be turned on for this server: it has no /dev/kvm. \(lingering)", nil),
            ([ext4], "The data directory must be on an XFS or Btrfs disk. The script that makes one is "
                + "engine/scripts/linux-setup-xfs-store.sh, at github.com/amontlabs/ravine. \(lingering)", nil),
            ([noReflink], "The XFS disk of the data directory was made without a feature Ravine needs (reflink), and must be "
                + "made again, which erases it. The script that makes one is engine/scripts/linux-setup-xfs-store.sh, "
                + "at github.com/amontlabs/ravine. \(lingering)", nil),
            ([mac], "Update Ravine on devbox: this Mac cannot do it over ssh.", nil),
        ] as [([ServerCheckResult], String, String?)] {
            try await updating(checked, unsupported: true) { fleet, _, _, installs in
                var needs: ServerNeed?
                try await waitUntil("what it needs is said") {
                    guard case .updateFailed("0.1.0", "0.2.0", let said?, _) = fleet.reachability(of: devbox) else { return false }
                    needs = said
                    return true
                }
                #expect(fleet.reachability(of: devbox).badge() == "Needs an update" && installs() == 0)
                #expect(needs?.command == shownCommand)
                #expect(OnboardingCopy.updateFailedNote(hostName: "devbox", from: "0.1.0", to: "0.2.0", needs: needs)
                    == begins + note + " ssh still works.")
            }
        }
        #expect(ServerNeed(denied, hostName: "devbox", version: "0.2.0", hasServerFiles: false)?.command == nil)
        try await updating([older, denied, denied, older], unsupported: true) { fleet, _, _, installs in
            try await waitUntil("devbox updated once root did its part") { fleet.reachability(of: devbox) == .live }
            #expect(installs() == 1)
        }
    }

    private func servers(_ fleet: FleetStore) -> HostedView {
        HostedView(ServersPanel(ShellModel(fleet: fleet, shell: ShellState())), width: ServersPanel.width, height: 400)
    }

    private func detail(_ fleet: FleetStore) throws -> HostedView {
        let shell = ShellState()
        shell.openServers(.server(try #require(fleet.entry(for: devbox)).name))
        return HostedView(ServersPanel(ShellModel(fleet: fleet, shell: shell)), width: ServersPanel.width, height: 600)
    }

    /// A server whose update failed goes on with the Ravine it has: it can be used, its row says that the
    /// update failed, and Try again makes it once more.
    @Test func aConnectedServerSaysThatItsUpdateFailedAndTriesAgain() async throws {
        let older = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.1.4", installedProtocol: 8)
        try await updating([older], ends: [.failed, .ok], detail: "no space left", recheckAfter: .seconds(3600)) { fleet, _, _, installs in
            try await waitUntil("the failure is known") { fleet.failedUpdates[devbox] != nil }
            #expect(fleet.canAct(on: devbox) && fleet.badge(of: devbox) == "Update failed")
            let list = servers(fleet)
            let panel = try detail(fleet)
            let badged = await list.settle { list.reads("devbox, Update failed") }
            let said = await panel.settle {
                panel.reads("Ravine on devbox could not be updated (0.1.4 → 0.2.0). No space left. It is tried again when you open Ravine again.")
            }
            let pressed = panel.press("Try again: update Ravine on devbox")
            #expect(badged && said && pressed)
            try await waitUntil("updated") { installs() == 2 && fleet.failedUpdates[devbox] == nil && fleet.badge(of: devbox) == "Live" }
            await list.settle { list.reads("devbox, Live") }
            let offered = list.middle(ofButton: "Try again: update Ravine on devbox")
            #expect(list.reads("devbox, Live") && offered == nil)
            list.close()
            panel.close()
        }
        let same = ServerCheckResult(outcome: .installed, installedVersion: "0.2.0", installedProtocol: 9)
        try await updating([older, older, same], ends: [.failed], recheckAfter: .seconds(3600)) { fleet, sim, _, installs in
            try await waitUntil("the failure is known") { fleet.failedUpdates[devbox] != nil }
            sim.crash(devbox)
            fleet.sync()
            try await waitUntil("offline") { !fleet.reachability(of: devbox).isLive }
            sim.restart(devbox)
            fleet.sync()
            try await waitUntil("it is no longer said") { fleet.badge(of: devbox) == "Live" && fleet.failedUpdates[devbox] == nil }
            #expect(installs() == 1)
        }
    }

    /// Nothing runs on a server whose update was cut, so it is offline: the app looks once why, says it, and
    /// Finish ends the update.
    @Test func anOfflineServerSaysThatItsUpdateWasCutAndFinishesIt() async throws {
        let same = ServerCheckResult(outcome: .installed, installedVersion: "0.2.0", installedProtocol: 9)
        let cut = ServerCheckResult(outcome: .olderInstalled, installedVersion: "0.2.0", installedProtocol: 9, cutInstall: true)
        try await updating([same, nil, cut], recheckAfter: .milliseconds(30)) { fleet, sim, _, installs in
            try await waitUntil("live") { fleet.reachability(of: devbox).isLive }
            sim.crash(devbox)
            fleet.sync()
            try await waitUntil("the cut is known") { fleet.cutUpdates.contains(devbox) }
            #expect(fleet.badge(of: devbox) == "Update cut" && installs() == 0)
            let panel = try detail(fleet)
            let said = await panel.settle { panel.reads("An update was cut on devbox. Finish it to run Ravine there again.") }
            #expect(said)
            let pressed = panel.press("Finish: update Ravine on devbox")
            #expect(pressed)
            try await waitUntil("the update is made again") { installs() == 1 && fleet.cutUpdates.isEmpty }
            sim.restart(devbox)
            fleet.sync()
            try await waitUntil("live again") { fleet.badge(of: devbox) == "Live" && fleet.cutUpdates.isEmpty }
            panel.close()
        }
        try await updating([same], recheckAfter: .milliseconds(20)) { fleet, sim, checks, _ in
            try await waitUntil("live") { fleet.reachability(of: devbox).isLive && checks() == 1 }
            sim.crash(devbox)
            fleet.sync()
            try await waitUntil("it is looked at") { checks() == 2 }
            try await Task.sleep(for: .milliseconds(100))
            #expect(checks() == 2 && fleet.cutUpdates.isEmpty, "one answer is enough")
        }
    }

    /// `ravine server` changes the list while the app is open: read again, a server added is followed, one
    /// removed is not, and one at another address is reached there.
    @Test func theServersAreReadAgain() async throws {
        let h = try FleetHarness(remotes: ["devbox": .linux, "gpu": .linux], registered: ["devbox"])
        h.fleet.start()
        let keptWindow = h.fleet.window(for: devbox)
        try h.registry.add(HostEntry(name: "gpu", sshTarget: "me@gpu"), nowNs: 2)
        await h.fleet.rereadRegistry().value
        h.sync()
        #expect(h.fleet.remoteHosts.map(\.name) == ["devbox", "gpu"])
        #expect(h.fleet.window(for: devbox) === keptWindow, "one that did not change keeps its window state")
        #expect(h.fleet.reachability(of: .remote("gpu")).isLive)

        try h.registry.remove(name: "gpu")
        try h.registry.remove(name: "devbox")
        try h.registry.add(HostEntry(name: "devbox", sshTarget: "me@elsewhere"), nowNs: 3)
        await h.fleet.rereadRegistry().value
        #expect(h.fleet.remoteHosts.map(\.sshTarget) == ["me@elsewhere"])
        #expect(try h.registry.load().map(\.sshTarget) == ["me@elsewhere"])

        try Data("{".utf8).write(to: h.registry.fileURL)
        await h.fleet.rereadRegistry().value
        #expect(h.fleet.remoteHosts.count == 1)
        guard case .unreadable? = h.fleet.registryError else {
            Issue.record("the file cannot be read")
            return
        }
        await h.cleanUp()
    }

    @Test func disconnectReconnectAfterAutoUpdateDoesNotTriggerSecondAutoUpdateLoop() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-autolatch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let registry = HostRegistry(dataDirectory: folder.path)
        let okEntry = HostEntry(name: "okbox", sshTarget: "me@okbox", arch: "x86_64", os: "Linux")
        let failEntry = HostEntry(name: "failbox", sshTarget: "me@failbox", arch: "x86_64", os: "Linux")
        try registry.add(okEntry, nowNs: 1)
        try registry.add(failEntry, nowNs: 2)

        final class LatchStub: @unchecked Sendable {
            let lock = NSLock()
            var checkCounts: [String: Int] = [:]
            var installCounts: [String: Int] = [:]
            var failboxOutcome: ServerInstallOutcome = .failed
        }
        let stub = LatchStub()

        let sim = FleetSim(initialHosts: [.local, okEntry.id, failEntry.id])
        let bridge = try PresenterBridge(
            client: sim.backend,
            hosts: [
                (.local, .local(dataDirectory: folder.path)),
                (okEntry.id, okEntry.presenterConfig),
                (failEntry.id, failEntry.presenterConfig),
            ])
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            cliLinkReader: FleetHarness.noCliLink,
            serverChecker: { target, _, _ throws(RavineError) in
                stub.lock.withLock { stub.checkCounts[target, default: 0] += 1 }
                return ServerCheckResult(outcome: .olderInstalled, platform: .linux, installedVersion: "0.1.4", installedProtocol: 8)
            },
            serverInstaller: { target, _, _, _, _ throws(RavineError) in
                let outcome: ServerInstallOutcome = stub.lock.withLock {
                    stub.installCounts[target, default: 0] += 1
                    return target == "me@okbox" ? .ok : stub.failboxOutcome
                }
                return ServerInstallResult(
                    outcome: outcome,
                    remoteRavinePath: outcome == .ok ? "/home/me/.local/bin/ravine" : nil)
            },
            localVersion: "0.2.0")
        fleet.sync()
        fleet.start()
        try await withFleet(fleet) {
            try await waitUntil("initial auto-update completes for okbox and failbox") {
                stub.lock.withLock({ stub.installCounts["me@okbox"] == 1 && stub.installCounts["me@failbox"] == 1 })
                    && fleet.reachability(of: .remote("okbox")) == .live
                    && fleet.reachability(of: .remote("failbox")) == .live
            }
            #expect(stub.lock.withLock { stub.installCounts["me@okbox"] } == 1)
            #expect(stub.lock.withLock { stub.installCounts["me@failbox"] } == 1)
            #expect(try registry.load().first { $0.name == "okbox" }?.remoteRavinePath == "/home/me/.local/bin/ravine")

            for _ in 0..<2 {
                sim.crash(.remote("okbox"))
                sim.crash(.remote("failbox"))
                fleet.sync()
                try await waitUntil("okbox and failbox offline") {
                    !fleet.reachability(of: .remote("okbox")).isLive && !fleet.reachability(of: .remote("failbox")).isLive
                }
                sim.restart(.remote("okbox"))
                sim.restart(.remote("failbox"))
                fleet.sync()
                try await waitUntil("okbox and failbox live again") {
                    fleet.reachability(of: .remote("okbox")) == .live && fleet.reachability(of: .remote("failbox")) == .live
                }
                try await Task.sleep(for: .milliseconds(40))
            }
            #expect(stub.lock.withLock { stub.checkCounts["me@okbox"] } == 2)
            #expect(stub.lock.withLock { stub.installCounts["me@okbox"] } == 1)
            #expect(stub.lock.withLock { stub.checkCounts["me@failbox"] } == 4)
            #expect(stub.lock.withLock { stub.installCounts["me@failbox"] } == 1)

            stub.lock.withLock { stub.failboxOutcome = .ok }
            await fleet.updateServer("failbox")
            #expect(stub.lock.withLock { stub.installCounts["me@failbox"] } == 2)
            #expect(try registry.load().first { $0.name == "failbox" }?.remoteRavinePath == "/home/me/.local/bin/ravine")
        }
    }

    @Test func cancellingOrResettingDuringInstallPreventsRegistrationAndLateProgressClobber() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-c2-gen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let registry = HostRegistry(dataDirectory: folder.path)

        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var didEnter = false
            private var released = false
            let release = DispatchSemaphore(value: 0)
            var syncCalls = 0
            var savedProgress: (@Sendable (ServerInstallProgress) -> Void)?
            func releaseOnce() {
                let shouldSignal = lock.withLock { () -> Bool in
                    guard !released else { return false }
                    released = true
                    return true
                }
                if shouldSignal { release.signal() }
            }
        }
        let gate = Gate()

        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            cliLinkReader: FleetHarness.noCliLink,
            hostSshSyncer: { _ in
                gate.lock.withLock { gate.syncCalls += 1 }
                return HostSshSyncResult(ok: true)
            },
            serverChecker: { _, _, _ throws(RavineError) in ServerCheckResult(outcome: .ready, os: "Linux", arch: "x86_64") },
            serverInstaller: { _, _, _, _, onProgress throws(RavineError) in
                gate.lock.withLock {
                    gate.savedProgress = onProgress
                    gate.didEnter = true
                }
                onProgress(ServerInstallProgress(phase: .programs, bytesSent: 50, bytesTotal: 100))
                gate.release.wait()
                onProgress(ServerInstallProgress(phase: .runtime, bytesSent: 90, bytesTotal: 100))
                return ServerInstallResult(outcome: .ok, remoteRavinePath: "/home/me/.local/bin/ravine")
            },
            localVersion: "0.2.0")
        try await withFleet(fleet, beforeStop: { gate.releaseOnce() }) {
            let ready = ServerCheckResult(outcome: .ready, platform: .linux, os: "Linux", arch: "x86_64")
            let installTask = Task { @MainActor in
                await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: ready)
            }

            try await waitUntil("installer entered background thread") {
                gate.lock.withLock { gate.didEnter }
            }
            let didEnter = gate.lock.withLock { gate.didEnter }
            #expect(didEnter)
            guard case .sending = fleet.addServerStage else {
                Issue.record("expected .sending while installer is blocked, got \(fleet.addServerStage)")
                gate.releaseOnce()
                _ = await installTask.value
                return
            }

            fleet.resetAddServer()
            installTask.cancel()
            #expect(fleet.addServerStage == .target)

            gate.releaseOnce()
            _ = await installTask.value
            gate.lock.withLock { gate.savedProgress }?(ServerInstallProgress(phase: .service, bytesSent: 1, bytesTotal: 1))
            try await Task.sleep(for: .milliseconds(30))
            await Task.yield()

            #expect(fleet.addServerStage == .target, "late progress or completion must never clobber .target")
            #expect(fleet.remoteHosts.isEmpty, "cancelled install must not register host in memory")
            #expect(try registry.load().isEmpty, "cancelled install must not mutate hosts.json")
            #expect(gate.lock.withLock { gate.syncCalls } == 0, "cancelled install must not run SSH sync")
        }
    }

    /// An add cancelled while it waits for the lock of `hosts.json` may still fail. The next add
    /// shows nothing of it.
    @Test func anAddCancelledWhileHostsJsonIsLockedLeavesTheNextOneAlone() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-addlock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        let ready = ServerCheckResult(outcome: .ready, platform: .linux, os: "Linux", arch: "x86_64")
        let asksForTheWrite = DispatchSemaphore(value: 0)
        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            cliLinkReader: { LocalCliLinkState(status: .absent, linkPath: "/l", targetPath: nil, dirOnPath: false) },
            serverChecker: { _, _, _ throws(RavineError) in ready },
            serverInstaller: { _, _, _, _, _ throws(RavineError) in ServerInstallResult(outcome: .ok) },
            localVersion: "0.2.0",
            nowNs: {
                asksForTheWrite.signal()
                return 1
            })
        let lock = try HostsLock(folder: folder)
        let adding = Task {
            await fleet.installAndAddServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: ready)
        }
        try await waitUntil("the add waits for the lock") { asksForTheWrite.wait(timeout: .now()) == .success }
        adding.cancel()
        fleet.resetAddServer()
        await fleet.checkServerForAdd(target: "me@mini", name: "mini", remoteDataDir: nil)
        try Data(#"{"v":1,"hosts":[{"name":"gpu-box","ssh_target":"me@gpu-box"}]}"#.utf8).write(to: registry.fileURL)
        lock.release()
        _ = await adding.value
        #expect(fleet.addServerError == nil)
        #expect(fleet.addServerStage == .planReady(ready))
        await fleet.stopRemoteHosts()
        try? await bridge.close()
    }

    @Test func runSshSyncNowCoalescesWithInFlightSyncTask() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-synccoal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        final class SyncGate: @unchecked Sendable {
            let lock = NSLock()
            var inFlight = 0
            var maxConcurrent = 0
            var totalCalls = 0
            let firstMayEnd = DispatchSemaphore(value: 0)
        }
        let gate = SyncGate()

        let sim = FleetSim(initialHosts: [.local])
        let bridge = try PresenterBridge(client: sim.backend, hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge,
            registry: HostRegistry(dataDirectory: folder.path),
            cliLinkReader: FleetHarness.noCliLink,
            hostSshSyncer: { _ in
                let first = gate.lock.withLock {
                    gate.totalCalls += 1
                    gate.inFlight += 1
                    gate.maxConcurrent = max(gate.maxConcurrent, gate.inFlight)
                    return gate.totalCalls == 1
                }
                if first { _ = gate.firstMayEnd.wait(timeout: .now() + 10) }
                gate.lock.withLock { gate.inFlight -= 1 }
                return HostSshSyncResult(ok: true, certSigned: true)
            },
            localVersion: "0.2.0")
        fleet.sync()
        fleet.start()
        try await withFleet(fleet) {
            let check = ServerCheckResult(outcome: .installed, platform: .linux, installedVersion: "0.2.0", installedProtocol: 9)
            let adding = Task {
                try await fleet.addAlreadyInstalledServer(name: "gpu-box", target: "me@gpu-box", remoteDataDir: nil, check: check)
            }
            try await waitUntil("gpu-box live during its first sync") {
                fleet.sync()
                return fleet.reachability(of: .remote("gpu-box")) == .live && gate.lock.withLock { gate.inFlight == 1 }
            }
            try await Task.sleep(for: .milliseconds(20))
            #expect(gate.lock.withLock { gate.totalCalls } == 1, "a second sync started beside the first")
            gate.firstMayEnd.signal()
            try await adding.value
            #expect(gate.lock.withLock { gate.totalCalls } >= 2, "the sync asked for while one ran was lost")
            #expect(gate.lock.withLock { gate.maxConcurrent } == 1, "runSshSyncNow must never overlap with scheduleSshSync")
        }
    }

    private final class Setup: Sendable {
        let state = Mutex((reads: 0, onMain: 0, enabled: true, holdNext: false))
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        func read() -> Bool {
            let (enabled, held) = state.withLock { s in
                s.reads += 1
                if Thread.isMainThread { s.onMain += 1 }
                defer { s.holdNext = false }
                return (s.enabled, s.holdNext)
            }
            if held {
                entered.signal()
                _ = release.wait(timeout: .now() + 2)
            }
            return enabled
        }
    }

    /// Reading and changing `~/.ssh/config` and the CLI link can block, so neither the fleet being
    /// made, a view's refresh, a sync nor a click does it on the main thread; and a read that a
    /// change overtook never puts back what was there before the change.
    @Test func thisMacsSetupIsReadOffTheMainThreadAndNeverUndoesAChange() async throws {
        let ssh = Setup()
        let cli = Setup()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-setup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        try registry.add(HostEntry(name: "devbox", sshTarget: "me@devbox"), nowNs: 1)
        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            sshIncludeReader: { ssh.read() ? .installed(dataDirectory: "/d") : .absent(dataDirectory: "/d") },
            sshIncludeUninstaller: {
                ssh.state.withLock {
                    $0.enabled = false
                    if Thread.isMainThread { $0.onMain += 1 }
                }
                return .absent(dataDirectory: "/d")
            },
            cliLinkReader: {
                LocalCliLinkState(status: cli.read() ? .linked : .absent, linkPath: "/l", targetPath: nil, dirOnPath: true)
            },
            hostSshSyncer: { _ in HostSshSyncResult(ok: true) })
        await fleet.refreshLocalSshInclude().value
        #expect(ssh.state.withLock { $0.onMain } == 0 && cli.state.withLock { $0.onMain } == 0)
        ssh.state.withLock { $0 = (0, 0, true, false) }
        cli.state.withLock { $0 = (0, 0, false, false) }

        await fleet.refreshCliLinkState().value
        #expect(fleet.cliLinkState.status == .absent)
        fleet.scheduleSshSync(for: "devbox")
        try await waitUntil("the sync read the include again") { ssh.state.withLock { $0.reads } == 1 }

        ssh.state.withLock { $0.holdNext = true }
        let overtaken = fleet.refreshLocalSshInclude()
        try await waitUntil("the read is under way") { ssh.entered.wait(timeout: .now()) == .success }
        _ = await fleet.disableLocalSsh().value
        ssh.release.signal()
        await overtaken.value
        #expect(!fleet.localSshInclude.isEnabled)
        #expect(ssh.state.withLock { $0.onMain } == 0 && cli.state.withLock { $0.onMain } == 0)
        await fleet.stopRemoteHosts()
        try? await bridge.close()
    }

    /// Changes of this Mac's setup are made one at a time, in the order asked: turning SSH off right
    /// after turning it on leaves it off, however long turning it on takes.
    @Test func thisMacsSetupIsChangedInTheOrderAsked() async throws {
        let turningOn = DispatchSemaphore(value: 0)
        let turnedOn = DispatchSemaphore(value: 0)
        let order = Mutex<[String]>([])
        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge,
            registry: nil,
            sshIncludeReader: { .absent(dataDirectory: "/d") },
            sshIncludeInstaller: {
                turningOn.signal()
                turnedOn.wait()
                order.withLock { $0.append("on") }
                return .installed(dataDirectory: "/d")
            },
            sshIncludeUninstaller: {
                order.withLock { $0.append("off") }
                return .absent(dataDirectory: "/d")
            },
            cliLinkReader: FleetHarness.noCliLink)
        let on = fleet.enableLocalSsh()
        try await waitUntil("SSH is being turned on") { turningOn.wait(timeout: .now()) == .success }
        let off = fleet.disableLocalSsh()
        turnedOn.signal()
        #expect(await on.value.isEnabled)
        #expect(await !off.value.isEnabled)
        #expect(!fleet.localSshInclude.isEnabled && order.withLock { $0 } == ["on", "off"])
        await fleet.stopRemoteHosts()
        try? await bridge.close()
    }

    /// Until this Mac's setup is read for the first time, however long that takes, nothing is said to
    /// be off or missing: it is being checked, and nothing is offered.
    @Test func thisMacsSetupIsSaidToBeCheckedUntilItIsRead() async throws {
        let ssh = Setup(), cli = Setup()
        ssh.state.withLock { $0.holdNext = true }
        cli.state.withLock { $0.holdNext = true }
        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge, registry: nil,
            sshIncludeReader: { ssh.read() ? .installed(dataDirectory: "/d") : .absent(dataDirectory: "/d") },
            cliLinkReader: {
                LocalCliLinkState(status: cli.read() ? .linked : .absent, linkPath: "/l", targetPath: nil, dirOnPath: true)
            })
        let offers = { JumpToPalette.serverGoToSpecs(fleet: fleet).map(\.id).filter { $0.contains("ssh") || $0.contains("cli") } }
        #expect(fleet.isCheckingLocalSsh && fleet.isCheckingCliLink && offers().isEmpty)
        #expect(OnboardingCopy.checkingThisMac == "Checking this Mac…")
        func config() -> String {
            fleet.sshDetails(FleetComputerRef(host: .local, computer: 1), computerName: "api", sshInfo: nil).configText
        }
        #expect(config() == "checking this Mac…")
        ssh.release.signal()
        cli.release.signal()
        await fleet.firstLocalSetupRead.value
        #expect(config() == "installed in ~/.ssh/config")
        #expect(!fleet.isCheckingLocalSsh && !fleet.isCheckingCliLink && offers().isEmpty)
        #expect(fleet.localSshInclude.isEnabled && fleet.cliLinkState.status == .linked)
        await fleet.stopRemoteHosts()
        try? await bridge.close()
    }

    /// The quit waits for a change of this Mac's setup that is being made, and does not begin the
    /// one asked for after it.
    @Test func aQuitWaitsForAChangeOfThisMacsSetupUnderWay() async throws {
        let removing = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let done = Mutex<[String]>([])
        let absent = LocalCliLinkState(status: .absent, linkPath: "/l", targetPath: nil, dirOnPath: true)
        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge, registry: nil,
            sshIncludeInstaller: {
                done.withLock { $0.append("ssh") }
                return .installed(dataDirectory: "/d")
            },
            cliLinkReader: { absent },
            cliLinkRemover: {
                removing.signal()
                release.wait()
                done.withLock { $0.append("cli") }
                return absent
            })
        fleet.removeCliLink()
        try await waitUntil("the link is being removed") { removing.wait(timeout: .now()) == .success }
        let next = fleet.enableLocalSsh()
        let quit = Mutex(false)
        let quitting = Task {
            await QuitWork.leaveEngine(fleet: fleet)
            quit.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(!quit.withLock { $0 })
        release.signal()
        await quitting.value
        #expect(done.withLock { $0 } == ["cli"])
        _ = await next.value
        #expect(done.withLock { $0 } == ["cli"])
    }

    /// Of two reads that overlap, the one asked for last is what the state keeps, whichever ends last.
    @Test func aReadThatEndsLateNeverReplacesALaterOne() async throws {
        let ssh = Setup()
        let cli = Setup()
        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge,
            registry: nil,
            sshIncludeReader: { ssh.read() ? .installed(dataDirectory: "/d") : .absent(dataDirectory: "/d") },
            cliLinkReader: {
                LocalCliLinkState(status: cli.read() ? .linked : .absent, linkPath: "/l", targetPath: nil, dirOnPath: true)
            })
        for (setup, refresh) in [(ssh, fleet.refreshLocalSshInclude), (cli, fleet.refreshCliLinkState)] {
            setup.state.withLock { $0.holdNext = true }
            let older = refresh()
            try await waitUntil("the older read is under way") { setup.entered.wait(timeout: .now()) == .success }
            setup.state.withLock { $0.enabled = false }
            await refresh().value
            setup.release.signal()
            await older.value
        }
        #expect(!fleet.localSshInclude.isEnabled)
        #expect(fleet.cliLinkState.status == .absent)
        await fleet.stopRemoteHosts()
        try? await bridge.close()
    }

    // -----------------------------------------------------------------------------------------
    // server-updated-and-uninstalled (MANDATORY plan/ BINDING #5)
    // -----------------------------------------------------------------------------------------

    @Test func uninstallAndRemoveHostDropsRegistryAndReturnsKeptDataDir() async throws {
        let h = try FleetHarness()
        defer { try? FileManager.default.removeItem(at: h.folder) }

        let sshDir = h.folder.appendingPathComponent("ssh")
        try FileManager.default.createDirectory(at: sshDir.appendingPathComponent("remote/devbox"), withIntermediateDirectories: true)
        let remoteConf = sshDir.appendingPathComponent("remote.conf")
        try Data("# Written by Ravine.\n\nHost api.devbox\n  User ravine\n".utf8).write(to: remoteConf)

        final class UninstStub: @unchecked Sendable {
            let lock = NSLock()
            var next = ServerUninstallResult(outcome: .unreachable)
            var calledTargets: [String] = []
        }
        let stub = UninstStub()
        let sim = FleetSim(initialHosts: [.local, devbox])
        let entry = try #require(try h.registry.load().first)
        let bridge = try PresenterBridge(
            client: sim.backend,
            hosts: [(.local, .local(dataDirectory: h.folder.path)), (entry.id, entry.presenterConfig)])
        let fleet = FleetStore(
            bridge: bridge,
            registry: h.registry,
            dataDirectory: h.folder.path,
            userSshConfig: h.folder.appendingPathComponent("user_ssh_config").path,
            cliLinkReader: FleetHarness.noCliLink,
            serverUninstaller: { target, _ throws(RavineError) in
                stub.lock.withLock {
                    stub.calledTargets.append(target)
                    return stub.next
                }
            })
        fleet.sync()

        try await withFleet(fleet) {
            // Failure contrast: unreachable uninstall keeps devbox registered.
            let failed = try await fleet.uninstallAndRemoveHost("devbox")
            #expect(failed.outcome == .unreachable)
            #expect(try h.registry.load().map(\.name) == ["devbox"])

            stub.lock.withLock {
                stub.next = ServerUninstallResult(
                    outcome: .ok,
                    keptDataDir: "/home/me/.local/share/ravine",
                    removedService: true,
                    removedBin: true,
                    removedLib: true)
            }
            let removed = try await fleet.uninstallAndRemoveHost("devbox")
            #expect(removed.outcome == .ok)
            #expect(removed.keptDataDir == "/home/me/.local/share/ravine")
            #expect(stub.lock.withLock { stub.calledTargets == ["me@devbox", "me@devbox"] })
            #expect(try h.registry.load().isEmpty)
            #expect(fleet.remoteHosts.isEmpty)
            #expect(fleet.followedHosts == [.local])
            let afterConf = try String(contentsOf: remoteConf, encoding: .utf8)
            #expect(!afterConf.contains("Host api.devbox"))
        }
        await h.cleanUp()
    }

    @Test func enableDisableLocalSshAndCliLinkWorkThroughFleetStore() async throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-thismac-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("data")
        let binDir = root.appendingPathComponent("bin")
        let homeDir = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)

        let userCfg = root.appendingPathComponent("ssh_config")
        try Data("Host personal\n  User me\n".utf8).write(to: userCfg)

        let appRavine = root.appendingPathComponent("Ravine.app/Contents/Helpers/ravine")
        try FileManager.default.createDirectory(at: appRavine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: appRavine)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appRavine.path)

        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge,
            registry: nil,
            dataDirectory: dataDir.path,
            userSshConfig: userCfg.path,
            cliLinkReader: {
                (try? readCliLinkState(appRavinePath: appRavine.path, pathEnv: binDir.path, homeDir: homeDir.path, includeMacosStandardDirs: false))
                    ?? LocalCliLinkState(status: .absent, linkPath: binDir.appendingPathComponent("ravine").path, targetPath: nil, dirOnPath: true)
            },
            cliLinkInstaller: {
                (try? installCliLink(appRavinePath: appRavine.path, pathEnv: binDir.path, homeDir: homeDir.path, includeMacosStandardDirs: false))
                    ?? LocalCliLinkState(status: .absent, linkPath: binDir.appendingPathComponent("ravine").path, targetPath: nil, dirOnPath: true)
            },
            cliLinkRemover: {
                (try? removeCliLink(appRavinePath: appRavine.path, pathEnv: binDir.path, homeDir: homeDir.path, includeMacosStandardDirs: false))
                    ?? LocalCliLinkState(status: .absent, linkPath: binDir.appendingPathComponent("ravine").path, targetPath: nil, dirOnPath: true)
            },
            ravineProgramPath: appRavine.path)

        await fleet.firstLocalSetupRead.value
        #expect(!fleet.localSshInclude.isEnabled)
        #expect(fleet.sshCommandFor(host: .local, bareAlias: "api")?.contains("ssh/config") == true)
        #expect(fleet.sshCommandFor(host: devbox, bareAlias: "api")?.contains("ssh/remote.conf") == true)

        let enabled = await fleet.enableLocalSsh().value
        #expect(enabled.isEnabled)
        #expect(fleet.localSshInclude.isEnabled)
        #expect(fleet.sshCommandFor(host: .local, bareAlias: "api") == "ssh api")
        #expect(fleet.sshCommandFor(host: devbox, bareAlias: "api") == "ssh api.devbox")

        let disabled = await fleet.disableLocalSsh().value
        #expect(!disabled.isEnabled)
        #expect(!fleet.localSshInclude.isEnabled)
        #expect(fleet.sshCommandFor(host: .local, bareAlias: "api")?.contains("ravine.conf") == true)
        #expect(fleet.sshCommandFor(host: devbox, bareAlias: "api")?.contains("ravine.conf") == true)

        let dotfile = root.appendingPathComponent("dotfiles_config")
        try Data("Host work\n  User alice\n".utf8).write(to: dotfile)
        let symCfg = root.appendingPathComponent("sym_config")
        try FileManager.default.createSymbolicLink(atPath: symCfg.path, withDestinationPath: dotfile.path)
        let symBridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let symFleet = FleetStore(
            bridge: symBridge,
            registry: nil,
            dataDirectory: dataDir.path,
            userSshConfig: symCfg.path,
            cliLinkReader: { LocalCliLinkState(status: .absent, linkPath: binDir.appendingPathComponent("ravine").path, targetPath: nil, dirOnPath: true) })
        let symEnable = await symFleet.enableLocalSsh().value
        #expect(symEnable.isSymlink)
        #expect(symEnable.needsManualEdit)
        let symDetails = symFleet.sshDetails(FleetComputerRef(host: devbox, computer: 1), computerName: "api", sshInfo: nil)
        #expect(symDetails.configText == "~/.ssh/config is a symlink")
        #expect(symDetails.command?.contains("ravine.conf") == true)

        #expect(fleet.cliLinkState.status == .absent)
        let linked = await fleet.installCliLink().value
        #expect(linked.status == .linked)
        #expect(fleet.cliLinkState.targetPath == appRavine.path)
        let removedCli = await fleet.removeCliLink().value
        #expect(removedCli.status == .absent)

        let existing = binDir.appendingPathComponent("ravine")
        try Data("existing-cli".utf8).write(to: existing)
        let blocked = await fleet.installCliLink().value
        #expect(blocked.status == .fileInWay)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "existing-cli")

        let bundleDir = root.appendingPathComponent("linux_x86_64")
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        #expect(FleetStore.defaultLinuxBundleDirectory(environment: ["RAVINE_LINUX_BUNDLE_DIR": bundleDir.path]) == nil)
        for name in ["ravine", "ravine-engine", "ravine-helper", "libkrun.so", "gvproxy", "vmlinux"] {
            try Data("x".utf8).write(to: bundleDir.appendingPathComponent(name))
        }
        #expect(FleetStore.defaultLinuxBundleDirectory(environment: ["RAVINE_LINUX_BUNDLE_DIR": bundleDir.path])?.path == bundleDir.path)

        let existingCli = LocalCliLinkState(
            status: .linked,
            linkPath: "/usr/local/bin/ravine",
            targetPath: appRavine.path,
            dirOnPath: true)
        let throwingBridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let throwingFleet = FleetStore(
            bridge: throwingBridge,
            registry: nil,
            dataDirectory: dataDir.path,
            userSshConfig: userCfg.path,
            cliLinkReader: { existingCli },
            ravineProgramPath: "")
        await throwingFleet.firstLocalSetupRead.value
        #expect(throwingFleet.cliLinkState == existingCli)
        let afterFailedInstall = await throwingFleet.installCliLink().value
        #expect(afterFailedInstall == existingCli)
        #expect(throwingFleet.cliLinkState == existingCli)
        #expect(throwingFleet.localSetupError != nil)

        #expect(FleetStore.resolvedHomeDirectory(environment: [:]) == NSHomeDirectory())
        #expect(FleetStore.resolvedHomeDirectory(environment: ["HOME": ""]) == NSHomeDirectory())
        #expect(FleetStore.resolvedHomeDirectory(environment: ["HOME": "/Users/custom"]) == "/Users/custom")

        await fleet.stopRemoteHosts()
        await symFleet.stopRemoteHosts()
        await throwingFleet.stopRemoteHosts()
        try? await bridge.close()
        try? await symBridge.close()
        try? await throwingBridge.close()
    }

    struct FleetScenarios: Decodable {
        struct Scenario: Decodable {
            struct Remote: Decodable {
                let name: String
                let sshTarget: String
            }
            struct Reach: Decodable {
                let id: String
                let state: String
                let lastSeenNs: Int64?
                let badge: String
            }
            struct SSHCopy: Decodable {
                let computer: String
                let command: String
            }
            let id: String
            let localName: String?
            let remote: Remote?
            let reachability: [Reach]?
            let sshCopy: SSHCopy?
            let growStore: String?
            let rootDisclosure: String?
        }
        let scenarios: [Scenario]
    }
}
