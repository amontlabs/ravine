import Darwin
import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore

@Suite("EngineLauncher")
struct EngineLauncherTests {
    /// A plan for a launcher whose engine is a double.
    static let someEngine = EngineLaunchPlan(executable: "/app/MacOS/ravine-engine", arguments: [], usesHelper: false)
    static let noCliLink: @Sendable () -> LocalCliLinkState = {
        LocalCliLinkState(status: .absent, linkPath: "/opt/homebrew/bin/ravine", targetPath: nil, dirOnPath: false)
    }

    /// What the app launches from a bundle on this disk, as `engine/src/appcore/launch.zig` finds it.
    @Test func theEngineOfTheBundleIsPlannedWithItsHelperAndItsLog() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let contents = folder.path + "/Ravine.app/Contents", data = folder.path + "/data"
        for file in ["MacOS/ravine-engine", "MacOS/ravine-helper", "MacOS/gvproxy", "Frameworks/libkrun.dylib", "Resources/Image"] {
            let url = URL(fileURLWithPath: contents).appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        func plan(_ environment: [String: String] = [:], log: String? = nil) -> EngineLaunchPlan? {
            EngineLaunchConfig(
                dataDirectory: data, executableDirectory: contents + "/MacOS", environment: environment, logPath: log).plan()
        }
        let found = try #require(plan(log: folder.path + "/engine.log"))
        #expect(found == EngineLaunchPlan(
            executable: contents + "/MacOS/ravine-engine",
            arguments: [
                "--data", data, "--managed-by-app", "--driver", "helper", "--helper", contents + "/MacOS/ravine-helper",
                "--base-disk", data + "/base/disk.raw", "--kernel", contents + "/Resources/Image",
                "--libkrun", contents + "/Frameworks/libkrun.dylib", "--gvproxy", contents + "/MacOS/gvproxy",
            ],
            usesHelper: true, logPath: folder.path + "/engine.log"))
        #expect(plan(log: data + "/engine.log")?.logPath == nil, "a log is never in the data directory")
        #expect(plan(["RAVINE_NO_AUTOSTART_ENGINE": "1"]) == nil)
        #expect(plan(["RAVINE_ENGINE_BIN": "/bin/sh"])?.executable == "/bin/sh")
        try FileManager.default.removeItem(atPath: contents + "/MacOS/ravine-engine")
        #expect(plan() == nil)
    }

    @Test func baseImageStatusReadsOfflineDiagnosticAndIgnoresReadyState() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ravine-status-\(UUID().uuidString)")
        let baseDir = dir.appendingPathComponent("base")
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let statusFile = baseDir.appendingPathComponent("status.json")
        try """
        {"state":"offline","downloaded_bytes":0,"total_bytes":943232000,"image":"Ubuntu 26.04 LTS arm64","message":"No internet connection. Ravine needs to download Ubuntu 26.04 LTS arm64 (~943 MB) before creating the first Linux computer."}
        """.write(to: statusFile, atomically: true, encoding: .utf8)

        let offline = try #require(BaseImageStatus.read(dataDirectory: dir.path))
        #expect(offline.state == .offline)
        #expect(offline.totalBytes == 943_232_000)
        #expect(offline.failureDiagnostic?.contains("943 MB") == true)

        try """
        {"state":"ready","downloaded_bytes":943232000,"total_bytes":943232000,"image":"Ubuntu 26.04 LTS arm64","message":"Base Linux image is ready."}
        """.write(to: statusFile, atomically: true, encoding: .utf8)

        let ready = try #require(BaseImageStatus.read(dataDirectory: dir.path))
        #expect(ready.state == .ready)
        #expect(ready.failureDiagnostic == nil)
        #expect(!ready.isActive)
        #expect(ready.compactSubtitle == nil)

        // What was said since then, however far from now.
        for early in [Date.distantPast, Date(timeIntervalSince1970: -.infinity), Date(timeIntervalSinceNow: -3600)] {
            #expect(BaseImageStatus.read(dataDirectory: dir.path, since: early) == ready)
        }
        for late in [Date.distantFuture, Date(timeIntervalSince1970: .infinity), Date(timeIntervalSinceNow: 3600)] {
            #expect(BaseImageStatus.read(dataDirectory: dir.path, since: late) == nil)
        }
    }

    @Test func baseImageStatusFormatsDownloadConversionAndPrepStages() {
        let downloading = BaseImageStatus(
            state: .downloading,
            downloadedBytes: 412_000_000,
            totalBytes: 928_380_928,
            image: "Ubuntu 26.04 LTS arm64 cloud image",
            message: "Downloading Ubuntu 26.04 arm64 cloud image."
        )
        #expect(downloading.isActive)
        #expect(downloading.shortImageName == "Ubuntu 26.04")
        #expect(downloading.phaseTitle == "Downloading Ubuntu 26.04")
        #expect(downloading.percent == 44)
        #expect(downloading.detailText == "412 / 928 MB · 44%")
        #expect(downloading.captionText == "One-time setup for Linux computers.")
        #expect(downloading.compactSubtitle == "Downloading · 44%")

        let converting = BaseImageStatus(
            state: .converting,
            downloadedBytes: 1_200_000_000,
            totalBytes: 2_684_354_560,
            image: "Ubuntu 26.04 LTS arm64",
            message: "Converting Ubuntu image to whole-disk ext4."
        )
        #expect(converting.isActive)
        #expect(converting.phaseTitle == "Converting disk image")
        #expect(converting.percent == 45)
        #expect(converting.detailText == "1.2 / 2.7 GB · 45%")
        #expect(converting.compactSubtitle == "Converting · 45%")

        let convertingStart = BaseImageStatus(
            state: .converting,
            downloadedBytes: 0,
            totalBytes: 0,
            image: "Ubuntu 26.04 LTS arm64",
            message: "Converting Ubuntu image to whole-disk ext4."
        )
        #expect(convertingStart.isActive)
        #expect(convertingStart.fraction == nil)
        #expect(convertingStart.detailText == "Starting…")
        #expect(convertingStart.compactSubtitle == "Converting…")

        let preparing = BaseImageStatus(
            state: .preparing,
            downloadedBytes: 1,
            totalBytes: 3,
            image: "Ubuntu 26.04 LTS arm64",
            message: "Shutting down offline setup VM."
        )
        #expect(preparing.isActive)
        #expect(preparing.fraction == nil)
        #expect(preparing.phaseTitle == "Preparing Linux image")
        #expect(preparing.detailText == "Step 2 of 3")
        #expect(preparing.captionText == "Shutting down offline setup VM.")
        #expect(preparing.compactSubtitle == "Preparing · 2/3")
    }

    @Test func theBundledAppKeepsItsEnginesLogWithTheOthers() {
        let config = EngineLaunchConfig.bundledApp(
            environment: ["HOME": "/Users/test"], executableDirectory: "/Applications/Ravine.app/Contents/MacOS")
        #expect(config.logPath == "/Users/test/Library/Logs/Ravine/engine.log")
        #expect(config.dataDirectory == "/Users/test/Library/Application Support/Ravine")
    }

    /// The engine is told where the person's home is, when the app's own environment does not say.
    @Test func anEngineAlwaysKnowsTheHomeFolder() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-env-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        let engine = try EngineLauncher.spawnDetached(
            plan: EngineLaunchPlan(executable: "/bin/sh", arguments: ["-c", "echo $HOME >&2"], usesHelper: false, logPath: log.path),
            config: EngineLaunchConfig(dataDirectory: "/tmp/d", environment: [:]))
        try await waitUntil("the engine ended") { engine.hasExited }
        #expect(try String(contentsOf: log, encoding: .utf8) == NSHomeDirectory() + "\n")
    }

    @Test func probeLocalSocketConnectsToListeningSocketAndRejectsMissingOrLongPaths() throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("rp-\(UUID().uuidString.prefix(8))")
        let runDir = dir.appendingPathComponent("run")
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(throws: RavineError.failed(.engineUnreachable, message: "engine_unreachable")) {
            try EngineLauncher.probeLocalSocket(dataDirectory: dir.path)
        }

        let tooLong = "/" + String(repeating: "a", count: 120)
        #expect(throws: RavineError.failed(.socketPathTooLong, message: "socket_path_too_long")) {
            try EngineLauncher.probeLocalSocket(dataDirectory: tooLong)
        }

        let sockPath = runDir.appendingPathComponent("engine.sock").path
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in sockPath.utf8.enumerated() { buf[i] = b }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(Darwin.listen(fd, 4) == 0)

        #expect(throws: Never.self) {
            try EngineLauncher.probeLocalSocket(dataDirectory: dir.path)
        }
    }

    @Test func connectsWithoutSpawningWhenEngineAlreadyListening() throws {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:]
        )
        let launcher = EngineLauncher(
            config: cfg,
            probeEngine: { _ throws(RavineError) in },
            spawnProcess: { _, _ in Issue.record("must not spawn when already listening"); return SpawnedEngine() },
            resolvePlan: { _ in Self.someEngine }
        )
        try launcher.ensureStarted()
        #expect(launcher.launchCount == 0)
    }

    @Test func spawnsOnceOnUnreachableAndConnectsOnceReady() throws {
        let attempts = Mutex(0)
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:],
            startupTimeout: .seconds(10),
            pollInterval: .milliseconds(5),
            restartCooldown: .seconds(5)
        )
        let launcher = EngineLauncher(
            config: cfg,
            probeEngine: { _ throws(RavineError) in
                let n = attempts.withLock { v -> Int in v += 1; return v }
                if n < 3 { throw .failed(.engineUnreachable, message: "not up yet") }
            },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: false) },
            resolvePlan: { _ in Self.someEngine }
        )
        try launcher.ensureStarted()
        #expect(launcher.launchCount == 1)
        #expect(attempts.withLock { $0 } == 3)
    }

    /// The first start after an update can take longer than the app waits: the engine runs then, and
    /// "not running, start it" would be false.
    @Test func anEngineThatRunsAndDoesNotAnswerYetIsStartingAndNotStartedTwice() {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:],
            startupTimeout: .milliseconds(30),
            pollInterval: .milliseconds(5),
            restartCooldown: .zero
        )
        let launcher = EngineLauncher(
            config: cfg,
            probeEngine: { _ throws(RavineError) in throw .failed(.engineUnreachable, message: "not up yet") },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: false) },
            resolvePlan: { _ in Self.someEngine }
        )
        for _ in 0..<2 {
            #expect(throws: RavineError.stillStarting) { try launcher.ensureStarted() }
            #expect(launcher.launchCount == 1)
        }
        #expect(RavineError.stillStarting.code == .engineUnreachable)
    }

    @Test func stopsWaitingOnEarlyExitAndEnforcesCooldown() {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:],
            startupTimeout: .seconds(5),
            pollInterval: .milliseconds(5),
            restartCooldown: .seconds(30)
        )
        let launcher = EngineLauncher(
            config: cfg,
            probeEngine: { _ throws(RavineError) in throw .failed(.engineUnreachable, message: "still down") },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: true) },
            resolvePlan: { _ in Self.someEngine }
        )

        #expect(throws: RavineError.self) { try launcher.ensureStarted() }
        #expect(launcher.launchCount == 1)

        // Second attempt inside cooldown must not spawn again.
        #expect(throws: RavineError.self) { try launcher.ensureStarted() }
        #expect(launcher.launchCount == 1)
    }

    @Test func connectsToWinnerWhenChildExitsDueToLockRace() throws {
        let attempts = Mutex(0)
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:],
            startupTimeout: .seconds(10),
            pollInterval: .milliseconds(5),
            restartCooldown: .seconds(5)
        )
        let launcher = EngineLauncher(
            config: cfg,
            probeEngine: { _ throws(RavineError) in
                let n = attempts.withLock { v -> Int in v += 1; return v }
                // Attempt 1 fails (triggers spawn), child exits immediately (lost flock race),
                // attempt 2 sees the winning engine listening.
                if n == 1 { throw .failed(.engineUnreachable, message: "racing") }
            },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: true) },
            resolvePlan: { _ in Self.someEngine }
        )
        try launcher.ensureStarted()
        #expect(launcher.launchCount == 1)
    }

    @Test func suppressAutoStartPreventsRespawnDuringQuit() {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:],
            startupTimeout: .seconds(1),
            pollInterval: .milliseconds(5),
            restartCooldown: .seconds(5)
        )
        let launcher = EngineLauncher(
            config: cfg,
            probeEngine: { _ throws(RavineError) in
                throw .failed(.engineUnreachable, message: "stopped")
            },
            spawnProcess: { _, _ in SpawnedEngine() },
            resolvePlan: { _ in Self.someEngine }
        )
        launcher.suppressAutoStart()
        #expect(throws: RavineError.self) {
            try launcher.ensureStarted()
        }
        #expect(launcher.launchCount == 0)
    }

    /// A launcher whose engine listens once `up` is set, its child exiting once the engine
    /// is stopped, and a presenter bridge + fleet that use it.
    @MainActor
    private final class Starting {
        let backend: TestPresenterBackend
        let bridge: PresenterBridge
        let fleet: FleetStore
        let child: SpawnedEngine
        let launcher: EngineLauncher
        let sim = SimState()

        final class SimState: Sendable {
            private struct Box {
                var isUp = false
                var managedByApp = true
                var hasActiveComputer = false
                var engineStopped = false
            }
            private let box = Mutex(Box())
            var isUp: Bool { box.withLock { $0.isUp } }
            var engineStopped: Bool { box.withLock { $0.engineStopped } }
            func setUp(_ v: Bool) { box.withLock { $0.isUp = v } }
            func setManaged(_ v: Bool) { box.withLock { $0.managedByApp = v } }
            func setActiveComputer(_ v: Bool) { box.withLock { $0.hasActiveComputer = v } }
            func tryStopIdle() throws(RavineError) -> Bool {
                try box.withLock { b throws(RavineError) in
                    guard b.isUp, !b.engineStopped else { throw .failed(.engineUnreachable, message: "down") }
                    guard b.managedByApp, !b.hasActiveComputer else { return false }
                    b.engineStopped = true
                    return true
                }
            }
        }

        init(onSpawn: @escaping @Sendable () -> Void = {}, spawns: Bool = true, readyOnSpawn: Bool = false) throws {
            var pid: pid_t = 0
            var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("300"), nil]
            defer { for argument in arguments { free(argument) } }
            try #require(posix_spawn(&pid, "/bin/sleep", nil, nil, &arguments, nil) == 0)
            child = SpawnedEngine(pid: pid, reapedBySystem: true)
            let child = child
            let sim = sim
            launcher = EngineLauncher(
                config: EngineLaunchConfig(
                    dataDirectory: "/nonexistent/ravine-quit", executableDirectory: "/app/MacOS", environment: [:],
                    startupTimeout: .seconds(30), pollInterval: .milliseconds(5), restartCooldown: .seconds(5)),
                probeEngine: { _ throws(RavineError) in
                    guard sim.isUp, !sim.engineStopped else { throw .failed(.engineUnreachable, message: "starting") }
                },
                stopIdle: { _, _ throws(RavineError) in
                    try sim.tryStopIdle()
                },
                spawnProcess: { _, _ in
                    onSpawn()
                    if readyOnSpawn { sim.setUp(true) }
                    return child
                },
                resolvePlan: { _ in spawns ? EngineLauncherTests.someEngine : nil })
            backend = TestPresenterBackend(hostNames: [nil])
            backend.modifyHost(0) { $0.phase = .connecting }
            bridge = try PresenterBridge(client: backend, hosts: [.local])
            fleet = FleetStore(bridge: bridge, registry: nil, cliLinkReader: EngineLauncherTests.noCliLink)
        }

        deinit { if !child.hasExited { kill(child.pid, SIGKILL) } }

        func beginLaunchInBackground() -> Task<Void, any Error> {
            let launcher = launcher
            return Task { try await launcher.ensureStartedAsync() }
        }

        /// Quits as the app does when it is not connected.
        func quit(within limit: Duration = .seconds(10)) async {
            launcher.suppressAutoStart()
            let exits = Task {
                while !sim.engineStopped, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
                if sim.engineStopped { kill(child.pid, SIGTERM) }
            }
            await QuitWork.stopUnconnectedEngine(fleet: fleet, launcher: launcher, within: limit)
            exits.cancel()
        }
    }

    /// Quitting right after the app opened ends the engine it is starting, however long that one
    /// takes to be ready: nothing is left running in the background.
    @MainActor @Test func quittingWhileTheEngineStartsStopsIt() async throws {
        let s = try Starting()
        let launching = s.beginLaunchInBackground()
        try await waitUntil("the engine is spawned") { s.launcher.launchCount == 1 }
        #expect(!s.bridge.connectionState.isLive)
        await s.quit()
        await #expect(throws: RavineError.self) { try await launching.value }
        #expect(s.child.hasExited && !s.sim.engineStopped)
    }

    /// An engine the app started that takes clients is asked: one in use goes on, also when it does
    /// not answer at the moment of the quit.
    @MainActor @Test(arguments: [true, false])
    func quittingNeverEndsAnEngineThatWasReady(answers: Bool) async throws {
        let s = try Starting(readyOnSpawn: true)
        s.sim.setActiveComputer(true)
        try await s.beginLaunchInBackground().value
        #expect(s.launcher.launchCount == 1)
        if !answers { s.sim.setUp(false) }
        await s.quit()
        #expect(!s.child.hasExited && !s.sim.engineStopped)
    }

    /// The same when the quit comes as the engine is being spawned.
    @MainActor @Test func quittingWhileTheEngineIsSpawnedStopsIt() async throws {
        let spawning = DispatchSemaphore(value: 0)
        let spawned = DispatchSemaphore(value: 0)
        let s = try Starting(onSpawn: {
            spawning.signal()
            spawned.wait()
        })
        let launching = s.beginLaunchInBackground()
        try await waitUntil("the engine is being spawned") { spawning.wait(timeout: .now()) == .success }
        let quitting = Task { await s.quit() }
        try await Task.sleep(for: .milliseconds(20))
        spawned.signal()
        await quitting.value
        await #expect(throws: RavineError.self) { try await launching.value }
        #expect(s.child.hasExited)
    }

    /// An engine that is not idle, or that this app does not manage, is left running.
    @MainActor @Test(arguments: [true, false])
    func quittingBeforeTheAppConnectsLeavesAnEngineInUse(managed: Bool) async throws {
        let s = try Starting(spawns: false)
        s.sim.setManaged(managed)
        if managed { s.sim.setActiveComputer(true) }
        s.sim.setUp(true)
        await s.quit()
        #expect(!s.sim.engineStopped)
    }

    /// With no engine and none starting, the quit waits for nothing.
    @MainActor @Test(.timeLimit(.minutes(2))) func quittingWithNoEngineEndsAtOnce() async throws {
        let s = try Starting(spawns: false)
        // Ends long before this limit only when it does not wait it out.
        await s.quit(within: .seconds(3600))
        #expect(!s.sim.engineStopped)
    }
}
