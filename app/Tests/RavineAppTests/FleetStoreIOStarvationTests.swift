import Dispatch
import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore

/// Regression tests proving that `FleetStore`'s blocking SSH / C FFI closures (`serverChecker`,
/// `serverInstaller`, `serverUninstaller`, `hostSshSyncer`, and `hostSshDropper`) run on the
/// dedicated `dev.ravine.fleet-io` concurrent `DispatchQueue` rather than Swift's bounded
/// cooperative thread pool (or `CallQueue`'s `dev.ravine.client-io` queue).
@Suite(.serialized)
struct FleetStoreIOStarvationTests {
    private static let expectedQueueLabel = "dev.ravine.fleet-io"

    /// Exceeds `ProcessInfo.processInfo.activeProcessorCount` across the three blocking operation
    /// kinds (`serverChecker`, `serverInstaller`, `hostSshSyncer`) while staying well below
    /// libdispatch's `64 + processorCount` concurrent worker cap.
    private static let blockersPerKind = max(2, (ProcessInfo.processInfo.activeProcessorCount / 3) + 2)

    /// Simultaneously blocking more than `activeProcessorCount` `FleetStore` I/O closures across
    /// `serverChecker`, `serverInstaller`, and `hostSshSyncer` must not starve Swift's cooperative
    /// thread pool or `CallQueue`, and every blocking closure must execute on `dev.ravine.fleet-io`.
    @Test @MainActor func blockingFleetIOOperationsDoNotStarveCooperativePool() async throws {
        let perKind = Self.blockersPerKind
        let totalBlockers = perKind * 3
        let processorCount = ProcessInfo.processInfo.activeProcessorCount
        #expect(totalBlockers > processorCount)

        let gate = BlockingGate()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ravine-fleet-io-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var allFleets: [FleetStore] = []
        var inFlightTasks: [Task<Void, Never>] = []
        var probeTasks: [Task<Void, Never>] = []

        defer {
            gate.releaseAll()
        }

        do {
            let checkerFleets: [FleetStore] = (0..<perKind).map { _ in
                Self.makeFleet(
                    folder: folder,
                    registry: nil,
                    serverChecker: { _, _, _ throws(RavineError) in
                        gate.waitUntilReleased(kind: "serverChecker")
                        return ServerCheckResult(outcome: .unreachable)
                    })
            }
            allFleets.append(contentsOf: checkerFleets)

            let installerFleets: [FleetStore] = (0..<perKind).map { _ in
                Self.makeFleet(
                    folder: folder,
                    registry: nil,
                    serverInstaller: { _, _, _, _, _ throws(RavineError) in
                        gate.waitUntilReleased(kind: "serverInstaller")
                        return ServerInstallResult(outcome: .unreachable)
                    })
            }
            allFleets.append(contentsOf: installerFleets)

            let syncRegistry = HostRegistry(
                dataDirectory: folder.appendingPathComponent("sync-reg").path)
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent("sync-reg"),
                withIntermediateDirectories: true)
            for i in 0..<perKind {
                try syncRegistry.add(HostEntry(name: "sync-\(i)", sshTarget: "me@sync-\(i)"), nowNs: 1)
            }
            let syncFleet = Self.makeFleet(
                folder: folder,
                registry: syncRegistry,
                hostSshSyncer: { _ in
                    gate.waitUntilReleased(kind: "hostSshSyncer")
                    return HostSshSyncResult(ok: true)
                })
            allFleets.append(syncFleet)

            let readyCheck = ServerCheckResult(outcome: .ready, platform: .linux)

            for (index, fleet) in checkerFleets.enumerated() {
                inFlightTasks.append(Task { @MainActor in
                    _ = await fleet.checkServerForAdd(
                        target: "me@check-\(index)",
                        name: "check-\(index)",
                        remoteDataDir: nil)
                })
            }
            for (index, fleet) in installerFleets.enumerated() {
                inFlightTasks.append(Task { @MainActor in
                    _ = await fleet.installAndAddServer(
                        name: "inst-\(index)",
                        target: "me@inst-\(index)",
                        remoteDataDir: nil,
                        check: readyCheck)
                })
            }
            for index in 0..<perKind {
                syncFleet.scheduleSshSync(for: "sync-\(index)")
            }

            // Wait until all `totalBlockers` (> activeProcessorCount) closures are blocked
            // concurrently. On the cooperative pool this stalls at `activeProcessorCount`.
            _ = try await Self.waitUntil(timeout: .seconds(5)) {
                gate.activeCount >= totalBlockers
            }
            #expect(
                gate.activeCount == totalBlockers,
                "expected all \(totalBlockers) FleetStore I/O operations blocked concurrently (> \(processorCount) cores), only \(gate.activeCount) entered")

            // While all `totalBlockers` FleetStore closures remain blocked on `gate`, Swift's
            // cooperative pool must make immediate forward progress across priorities.
            let probeBox = ProbeBox()
            let priorities: [TaskPriority] = [.utility, .medium, .userInitiated]
            for (idx, priority) in priorities.enumerated() {
                probeTasks.append(Task.detached(priority: priority) {
                    probeBox.record(id: idx, label: currentQueueLabel())
                })
            }

            _ = try await Self.waitUntil(timeout: .seconds(5)) {
                probeBox.completedCount >= priorities.count
            }
            #expect(
                probeBox.completedCount == priorities.count,
                "Swift cooperative pool starved while \(gate.activeCount) FleetStore I/O calls were blocked (completed \(probeBox.completedCount)/\(priorities.count))")

            // `CallQueue` (`dev.ravine.client-io`) must also remain completely unstarved.
            let callQueue = CallQueue()
            let callBox = CallResultBox()
            probeTasks.append(Task {
                let res = await callQueue.submit(.read) { () throws(RavineError) -> String in
                    currentQueueLabel()
                }
                callBox.set(res)
            })
            _ = try await Self.waitUntil(timeout: .seconds(5)) {
                callBox.get() != nil
            }
            let callResult = try #require(
                callBox.get(),
                "CallQueue.submit(.read) starved while \(gate.activeCount) FleetStore I/O calls were blocked")
            let callQueueLabel = try callResult.get()
            #expect(callQueueLabel == "dev.ravine.client-io")

            // All FleetStore calls must still be blocked on the gate after every probe completed.
            #expect(
                gate.activeCount == totalBlockers,
                "expected all \(totalBlockers) FleetStore calls to remain blocked throughout probes, saw \(gate.activeCount)")

            // Every FleetStore blocking closure must have executed on `dev.ravine.fleet-io`.
            let labels = gate.recordedLabels()
            for kind in ["serverChecker", "serverInstaller", "hostSshSyncer"] {
                let recorded = labels[kind] ?? []
                #expect(recorded.count == perKind, "expected \(perKind) \(kind) calls, saw \(recorded.count)")
                for label in recorded {
                    #expect(
                        label == Self.expectedQueueLabel,
                        "\(kind) ran on queue '\(label)' instead of '\(Self.expectedQueueLabel)'")
                    #expect(
                        label.lowercased().contains("cooperative") == false,
                        "\(kind) ran on Swift cooperative pool queue '\(label)'")
                }
            }

            await Self.tearDown(
                gate: gate,
                inFlightTasks: inFlightTasks,
                probeTasks: probeTasks,
                allFleets: allFleets)
        } catch {
            await Self.tearDown(
                gate: gate,
                inFlightTasks: inFlightTasks,
                probeTasks: probeTasks,
                allFleets: allFleets)
            throw error
        }
    }

    /// Every `FleetStore` blocking I/O site (`hostSshDropper`, `serverUninstaller`,
    /// `serverChecker` for add/newer-version/auto-update, `serverInstaller` for add/in-place
    /// update, and `hostSshSyncer`) executes on `dev.ravine.fleet-io`, never on Swift's
    /// cooperative thread pool.
    @Test @MainActor func allSixFleetStoreBlockingSitesRunOnFleetIOQueue() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ravine-fleet-sites-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let recorder = SiteLabelRecorder()
        let autoEngine = FakeEngine()
        let registry = HostRegistry(dataDirectory: folder.path)
        try registry.add(HostEntry(name: "autobox", sshTarget: "me@autobox"), nowNs: 1)
        try registry.add(HostEntry(name: "newerbox", sshTarget: "me@newerbox"), nowNs: 2)
        try registry.add(HostEntry(name: "dropbox", sshTarget: "me@dropbox"), nowNs: 3)

        let fleet = FleetStore(
            local: RavineStore(
                clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try FakeEngine().connect() },
                followTimeoutMs: 25,
                reconnectBackoff: ReconnectPolicy(initial: .milliseconds(2), maximum: .milliseconds(20))),
            registry: registry,
            transportFactory: { entry in
                if entry.name == "newerbox" {
                    return VersionUnsupportedTransport(endpoint: entry.endpoint)
                }
                return StubRemoteTransport(
                    endpoint: entry.endpoint,
                    engine: entry.name == "autobox" ? autoEngine : FakeEngine(),
                    platform: .linux)
            },
            storeFactory: { _, transport in
                RavineStore(
                    clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try transport.open() },
                    followTimeoutMs: 25,
                    reconnectBackoff: ReconnectPolicy(initial: .milliseconds(2), maximum: .milliseconds(20)))
            },
            userSshConfig: folder.appendingPathComponent("user_ssh_config").path,
            cliLinkReader: {
                LocalCliLinkState(
                    status: .absent,
                    linkPath: "/opt/homebrew/bin/ravine",
                    targetPath: nil,
                    dirOnPath: false)
            },
            hostSshSyncer: { hostName in
                recorder.record(site: "syncHostSsh:\(hostName)", label: currentQueueLabel())
                return HostSshSyncResult(ok: true)
            },
            hostSshDropper: { hostName in
                recorder.record(site: "dropHostSsh:\(hostName)", label: currentQueueLabel())
                return HostSshDropResult(ok: true)
            },
            serverChecker: { target, _, _ throws(RavineError) in
                recorder.record(site: "checkServer:\(target)", label: currentQueueLabel())
                if target == "me@newerbox" {
                    return ServerCheckResult(
                        outcome: .newerInstalled,
                        platform: .linux,
                        installedVersion: "9.9.9",
                        installedProtocol: 99)
                }
                if target == "me@autobox" {
                    return ServerCheckResult(
                        outcome: .olderInstalled,
                        platform: .linux,
                        installedVersion: "0.1.0",
                        installedProtocol: 8)
                }
                return ServerCheckResult(outcome: .ready, platform: .linux)
            },
            serverInstaller: { target, _, _, _, _ throws(RavineError) in
                recorder.record(site: "installServer:\(target)", label: currentQueueLabel())
                return ServerInstallResult(outcome: .ok, remoteRavinePath: "/home/me/.local/bin/ravine")
            },
            serverUninstaller: { target, _ throws(RavineError) in
                recorder.record(site: "uninstallServer:\(target)", label: currentQueueLabel())
                return ServerUninstallResult(outcome: .ok, keptDataDir: "/home/me/.local/share/ravine")
            },
            localVersion: "0.2.0")

        do {
            fleet.start()

            // Wait for:
            // - Site 3 (`scheduleSshSync`) + Site 5 (`scheduleAutoUpdateCheckIfNeeded`) +
            //   Site 6 (`performInPlaceUpdate`) on `autobox`
            // - Site 4 (`scheduleNewerVersionProbeIfNeeded`) on `newerbox`
            _ = try await Self.waitUntil(timeout: .seconds(5)) {
                let autoUpdated = fleet.remoteVersions[.remote("autobox")] == "0.2.0"
                    && fleet.serverUpdateState[.remote("autobox")] == .same
                let newerProbed = fleet.serverUpdateState[.remote("newerbox")] == .newer(remoteVersion: "9.9.9")
                let synced = recorder.hasSite("syncHostSsh:autobox")
                return autoUpdated && newerProbed && synced
            }
            #expect(fleet.remoteVersions[.remote("autobox")] == "0.2.0")
            #expect(fleet.serverUpdateState[.remote("autobox")] == .same)
            #expect(fleet.serverUpdateState[.remote("newerbox")] == .newer(remoteVersion: "9.9.9"))

            // Site 2b (`checkServerForAdd` via `runBlockingIO`)
            let checkStage = await fleet.checkServerForAdd(target: "me@addbox", name: "addbox", remoteDataDir: nil)
            guard case .planReady(let ready) = checkStage else {
                Issue.record("expected .planReady for addbox, got \(checkStage)")
                throw TestFailure()
            }

            // Site 2c (`installAndAddServer` via `runBlockingIO`)
            let installStage = await fleet.installAndAddServer(
                name: "addbox",
                target: "me@addbox",
                remoteDataDir: nil,
                check: ready)
            #expect(installStage == .live(serverName: "addbox"))

            // Site 2a (`uninstallAndRemoveHost`) + Site 1 (`removeHost` -> `hostSshDropper`)
            let uninstallResult = try await fleet.uninstallAndRemoveHost("dropbox")
            #expect(uninstallResult.outcome == .ok)

            let expectedSites = [
                "dropHostSsh:dropbox",
                "uninstallServer:me@dropbox",
                "checkServer:me@addbox",
                "installServer:me@addbox",
                "syncHostSsh:autobox",
                "checkServer:me@newerbox",
                "checkServer:me@autobox",
                "installServer:me@autobox",
            ]
            let recorded = recorder.snapshot()
            for site in expectedSites {
                let labels = recorded[site] ?? []
                #expect(!labels.isEmpty, "expected blocking site '\(site)' to be exercised")
                for label in labels {
                    #expect(
                        label == Self.expectedQueueLabel,
                        "site '\(site)' ran on queue '\(label)' instead of '\(Self.expectedQueueLabel)'")
                    #expect(
                        label.lowercased().contains("cooperative") == false,
                        "site '\(site)' ran on Swift cooperative pool queue '\(label)'")
                }
            }

            await fleet.stopRemoteHosts()
            await fleet.local.stop()
        } catch {
            await fleet.stopRemoteHosts()
            await fleet.local.stop()
            throw error
        }
    }

    @MainActor
    private static func waitUntil(
        timeout: Duration = .seconds(5),
        wallLimit: Duration = .seconds(45),
        _ ready: @MainActor () -> Bool
    ) async throws -> Bool {
        let step = Duration.milliseconds(5)
        let stallCap = Duration.milliseconds(250)
        let start = ContinuousClock.now
        let hardDeadline = start + wallLimit
        var active = Duration.zero
        while true {
            await Task.yield()
            if ready() { return true }
            if active >= timeout || ContinuousClock.now >= hardDeadline { return false }
            let turnStart = ContinuousClock.now
            try await Task.sleep(for: step)
            let elapsed = ContinuousClock.now - turnStart
            active += elapsed > stallCap ? step : elapsed
        }
    }

    @MainActor
    private static func tearDown(
        gate: BlockingGate,
        inFlightTasks: [Task<Void, Never>],
        probeTasks: [Task<Void, Never>],
        allFleets: [FleetStore]
    ) async {
        gate.releaseAll()
        for task in inFlightTasks { await task.value }
        for task in probeTasks { await task.value }
        let drainDeadline = ContinuousClock.now + .seconds(15)
        while gate.activeCount > 0, ContinuousClock.now < drainDeadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        for fleet in allFleets {
            await fleet.stopRemoteHosts()
            await fleet.local.stop()
        }
    }

    @MainActor
    private static func makeFleet(
        folder: URL,
        registry: HostRegistry?,
        hostSshSyncer: FleetStore.HostSshSyncer? = nil,
        serverChecker: FleetStore.ServerChecker? = nil,
        serverInstaller: FleetStore.ServerInstaller? = nil
    ) -> FleetStore {
        let localEngine = FakeEngine()
        return FleetStore(
            local: RavineStore(
                clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try localEngine.connect() },
                followTimeoutMs: 25,
                reconnectBackoff: ReconnectPolicy(initial: .milliseconds(2), maximum: .milliseconds(20))),
            registry: registry,
            transportFactory: { entry in
                StubRemoteTransport(endpoint: entry.endpoint, engine: FakeEngine(), platform: .linux)
            },
            storeFactory: { _, transport in
                RavineStore(
                    clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try transport.open() },
                    followTimeoutMs: 25,
                    reconnectBackoff: ReconnectPolicy(initial: .milliseconds(2), maximum: .milliseconds(20)))
            },
            userSshConfig: folder.appendingPathComponent("user_ssh_config").path,
            cliLinkReader: {
                LocalCliLinkState(
                    status: .absent,
                    linkPath: "/opt/homebrew/bin/ravine",
                    targetPath: nil,
                    dirOnPath: false)
            },
            hostSshSyncer: hostSshSyncer,
            serverChecker: serverChecker,
            serverInstaller: serverInstaller,
            localVersion: "0.2.0")
    }
}

private struct TestFailure: Error {}

private func currentQueueLabel() -> String {
    String(cString: __dispatch_queue_get_label(nil))
}

private final class BlockingGate: @unchecked Sendable {
    private let cond = NSCondition()
    private var released = false
    private var active = 0
    private var labels: [String: [String]] = [:]

    var activeCount: Int {
        cond.lock()
        defer { cond.unlock() }
        return active
    }

    func recordedLabels() -> [String: [String]] {
        cond.lock()
        defer { cond.unlock() }
        return labels
    }

    func waitUntilReleased(kind: String) {
        let label = currentQueueLabel()
        cond.lock()
        labels[kind, default: []].append(label)
        active += 1
        while !released { cond.wait() }
        active -= 1
        cond.unlock()
    }

    func releaseAll() {
        cond.lock()
        released = true
        cond.broadcast()
        cond.unlock()
    }
}

private final class ProbeBox: Sendable {
    private let completed = Mutex<[Int: String]>([:])

    var completedCount: Int { completed.withLock { $0.count } }

    func record(id: Int, label: String) {
        completed.withLock { $0[id] = label }
    }
}

private final class CallResultBox: Sendable {
    private let value = Mutex<Result<String, RavineError>?>(nil)
    func get() -> Result<String, RavineError>? { value.withLock { $0 } }
    func set(_ result: Result<String, RavineError>) { value.withLock { $0 = result } }
}

private final class SiteLabelRecorder: Sendable {
    private let labels = Mutex<[String: [String]]>([:])

    func record(site: String, label: String) {
        labels.withLock { $0[site, default: []].append(label) }
    }

    func hasSite(_ site: String) -> Bool {
        labels.withLock { !($0[site]?.isEmpty ?? true) }
    }

    func snapshot() -> [String: [String]] {
        labels.withLock { $0 }
    }
}

private final class StubRemoteTransport: RemoteHostTransport, @unchecked Sendable {
    let endpoint: SSHEndpoint
    let engine: FakeEngine
    let remotePlatform: RemotePlatform?

    init(endpoint: SSHEndpoint, engine: FakeEngine, platform: RemotePlatform?) {
        self.endpoint = endpoint
        self.engine = engine
        self.remotePlatform = platform
    }

    func open() throws(RavineError) -> any RavineClientProtocol { try engine.connect() }
    func shutDown() {}
}

private final class VersionUnsupportedTransport: RemoteHostTransport, @unchecked Sendable {
    let endpoint: SSHEndpoint
    let remotePlatform: RemotePlatform? = .linux

    init(endpoint: SSHEndpoint) {
        self.endpoint = endpoint
    }

    func open() throws(RavineError) -> any RavineClientProtocol {
        throw .failed(.versionUnsupported, message: "server speaks a newer protocol")
    }

    func shutDown() {}
}
