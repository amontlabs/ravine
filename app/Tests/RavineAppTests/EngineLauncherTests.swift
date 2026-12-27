import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore

@Suite("EngineLauncher")
struct EngineLauncherTests {
    /// A plan for a launcher whose engine is a double.
    static let someEngine = EngineLaunchPlan(executable: "/app/MacOS/ravine-engine", arguments: [], usesHelper: false)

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

    @Test func connectsWithoutSpawningWhenEngineAlreadyListening() throws {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:]
        )
        let launcher = EngineLauncher(
            config: cfg,
            openClient: { _ throws(RavineError) in try FakeEngine().connect() },
            spawnProcess: { _, _ in Issue.record("must not spawn when already listening"); return SpawnedEngine() },
            resolvePlan: { _ in Self.someEngine }
        )
        _ = try launcher.open()
        #expect(launcher.launchCount == 0)
    }

    @Test func spawnsOnceOnUnreachableAndConnectsOnceReady() throws {
        let attempts = Mutex(0)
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
            openClient: { _ throws(RavineError) in
                let n = attempts.withLock { v -> Int in v += 1; return v }
                if n < 3 { throw .failed(.engineUnreachable, message: "not up yet") }
                return try FakeEngine().connect()
            },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: false) },
            resolvePlan: { _ in Self.someEngine }
        )
        _ = try launcher.open()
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
            openClient: { _ throws(RavineError) in throw .failed(.engineUnreachable, message: "not up yet") },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: false) },
            resolvePlan: { _ in Self.someEngine }
        )
        for _ in 0..<2 {
            #expect(throws: RavineError.stillStarting) { _ = try launcher.open() }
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
            openClient: { _ throws(RavineError) in throw .failed(.engineUnreachable, message: "still down") },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: true) },
            resolvePlan: { _ in Self.someEngine }
        )

        #expect(throws: RavineError.self) { _ = try launcher.open() }
        #expect(launcher.launchCount == 1)

        // Second attempt inside cooldown must not spawn again.
        #expect(throws: RavineError.self) { _ = try launcher.open() }
        #expect(launcher.launchCount == 1)
    }

    @Test func connectsToWinnerWhenChildExitsDueToLockRace() throws {
        let attempts = Mutex(0)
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
            openClient: { _ throws(RavineError) in
                let n = attempts.withLock { v -> Int in v += 1; return v }
                // Attempt 1 fails (triggers spawn), child exits immediately (lost flock race),
                // attempt 2 connects to the winning engine.
                if n == 1 { throw .failed(.engineUnreachable, message: "racing") }
                return try FakeEngine().connect()
            },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: true) },
            resolvePlan: { _ in Self.someEngine }
        )
        _ = try launcher.open()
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
            openClient: { _ throws(RavineError) in
                throw .failed(.engineUnreachable, message: "stopped")
            },
            spawnProcess: { _, _ in SpawnedEngine() },
            resolvePlan: { _ in Self.someEngine }
        )
        launcher.suppressAutoStart()
        #expect(throws: RavineError.self) {
            _ = try launcher.open()
        }
        #expect(launcher.launchCount == 0)
    }

    /// A launcher whose engine listens once `listening` is set, its child exiting once the engine
    /// is stopped, and a store and fleet that use it.
    @MainActor
    private final class Starting {
        let engine = FakeEngine()
        /// A process of its own, so that its exit is seen as an engine's.
        let child: SpawnedEngine
        let launcher: EngineLauncher
        let store: RavineStore
        let fleet: FleetStore

        init(onSpawn: @escaping @Sendable () -> Void = {}, spawns: Bool = true) throws {
            var pid: pid_t = 0
            var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("60"), nil]
            defer { for argument in arguments { free(argument) } }
            try #require(posix_spawn(&pid, "/bin/sleep", nil, nil, &arguments, nil) == 0)
            child = SpawnedEngine(pid: pid, reapedBySystem: true)
            let engine = engine, child = child
            let up = Listening()
            self.up = up
            let launcher = EngineLauncher(
                config: EngineLaunchConfig(
                    dataDirectory: "/nonexistent/ravine-quit", executableDirectory: "/app/MacOS", environment: [:],
                    startupTimeout: .seconds(5), pollInterval: .milliseconds(5), restartCooldown: .seconds(5)),
                openClient: { _ throws(RavineError) in
                    guard up.isUp, !engine.engineStopped else { throw .failed(.engineUnreachable, message: "starting") }
                    return try engine.connect()
                },
                spawnProcess: { _, _ in
                    onSpawn()
                    return child
                },
                resolvePlan: { _ in spawns ? EngineLauncherTests.someEngine : nil })
            self.launcher = launcher
            store = RavineStore(clientFactory: { () throws(RavineError) in try launcher.open() }, followTimeoutMs: 25)
            fleet = FleetStore(
                local: store, registry: nil,
                transportFactory: { SSHRelayTransport(endpoint: $0.endpoint) }, cliLinkReader: FleetHarness.noCliLink)
        }

        deinit { if !child.hasExited { kill(child.pid, SIGKILL) } }

        let up: Listening
        final class Listening: Sendable {
            private let state = Mutex(false)
            var isUp: Bool { state.withLock { $0 } }
            func start() { state.withLock { $0 = true } }
            func stop() { state.withLock { $0 = false } }
        }

        /// Quits as the app does when it is not connected.
        func quit(within limit: Duration = .seconds(2)) async {
            launcher.suppressAutoStart()
            let exits = Task {
                while !engine.engineStopped, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
                if engine.engineStopped { kill(child.pid, SIGTERM) }
            }
            await QuitWork.stopUnconnectedEngine(store: store, fleet: fleet, launcher: launcher, within: limit)
            exits.cancel()
        }
    }

    /// Quitting right after the app opened ends the engine it is starting, however long that one
    /// takes to be ready: nothing is left running in the background.
    @MainActor @Test func quittingWhileTheEngineStartsStopsIt() async throws {
        let s = try Starting()
        s.store.start()
        try await waitUntil("the engine is spawned") { s.launcher.launchCount == 1 }
        #expect(!s.store.connectionState.isLive)
        await s.quit()
        #expect(s.child.hasExited && !s.engine.engineStopped)
    }

    /// An engine the app started that takes clients is asked: one in use goes on, also when it does
    /// not answer at the moment of the quit.
    @MainActor @Test(arguments: [true, false])
    func quittingNeverEndsAnEngineThatWasReady(answers: Bool) async throws {
        let s = try Starting()
        s.store.start()
        try await waitUntil("the engine is spawned") { s.launcher.launchCount == 1 }
        let client = try s.engine.connect()
        _ = try client.computersSetup(name: "api", networkMode: .limited)
        client.close()
        s.up.start()
        try await waitUntil("the app is connected") { s.store.connectionState.isLive }
        if !answers { s.up.stop() }
        await s.quit()
        #expect(!s.child.hasExited && !s.engine.engineStopped)
    }

    /// The same when the quit comes as the engine is being spawned.
    @MainActor @Test func quittingWhileTheEngineIsSpawnedStopsIt() async throws {
        let spawning = DispatchSemaphore(value: 0)
        let spawned = DispatchSemaphore(value: 0)
        let s = try Starting(onSpawn: {
            spawning.signal()
            spawned.wait()
        })
        s.store.start()
        try await waitUntil("the engine is being spawned") { spawning.wait(timeout: .now()) == .success }
        let quitting = Task { await s.quit() }
        try await Task.sleep(for: .milliseconds(20))
        spawned.signal()
        await quitting.value
        #expect(s.child.hasExited)
    }

    /// An engine that is not idle, or that this app does not manage, is left running.
    @MainActor @Test(arguments: [true, false])
    func quittingBeforeTheAppConnectsLeavesAnEngineInUse(managed: Bool) async throws {
        let s = try Starting(spawns: false)
        s.engine.locked { s.engine.managedByApp = managed }
        if managed {
            let client = try s.engine.connect()
            _ = try client.computersSetup(name: "api", networkMode: .limited)
            client.close()
        }
        s.up.start()
        await s.quit()
        #expect(!s.engine.engineStopped)
    }

    /// With no engine and none starting, the quit waits for nothing.
    @MainActor @Test(.timeLimit(.minutes(2))) func quittingWithNoEngineEndsAtOnce() async throws {
        let s = try Starting(spawns: false)
        // Ends long before this limit only when it does not wait it out.
        await s.quit(within: .seconds(3600))
        #expect(!s.engine.engineStopped)
    }
}
