import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore

@Suite("EngineLauncher")
struct EngineLauncherTests {
    private static let dataDirectory = "/Users/test/Library/Application Support/Ravine"
    private static let contents = "/Applications/Ravine.app/Contents"

    /// What the app bundle holds that runs.
    private static let programs: Set<String> = [
        "\(contents)/MacOS/ravine-engine", "\(contents)/MacOS/ravine-helper", "\(contents)/MacOS/gvproxy",
    ]
    /// The programs and the two files a computer boots from.
    private static let runtime = programs.union(["\(contents)/Frameworks/libkrun.dylib", "\(contents)/Resources/Image"])

    /// What the app launches from its bundle on a disk that holds `files`, of which `executables` run.
    private static func plan(
        files: Set<String>, executables: Set<String>, environment: [String: String] = [:]
    ) throws -> EngineLaunchPlan {
        try #require(EngineLaunchPlan.resolve(
            config: EngineLaunchConfig(
                dataDirectory: dataDirectory, executableDirectory: "\(contents)/MacOS", environment: environment),
            fileExists: { files.contains($0) },
            isExecutable: { executables.contains($0) }))
    }

    /// The arguments of an engine that runs computers through the bundle's helper.
    private static let helperArguments = [
        "--data", dataDirectory,
        "--managed-by-app",
        "--driver", "helper",
        "--helper", "\(contents)/MacOS/ravine-helper",
        "--base-disk", "\(dataDirectory)/base/disk.raw",
        "--kernel", "\(contents)/Resources/Image",
        "--libkrun", "\(contents)/Frameworks/libkrun.dylib",
        "--gvproxy", "\(contents)/MacOS/gvproxy",
    ]

    @Test func resolvesNestedRavineEngineHelperBundleAndOuterAssets() throws {
        let nested = "\(Self.contents)/Helpers/RavineEngine.app/Contents/MacOS/ravine-engine"
        let plan = try Self.plan(files: Self.runtime.union([nested]), executables: Self.programs.union([nested]))
        #expect(plan.executablePath == nested)
        #expect(plan.usesHelperDriver)
        #expect(plan.arguments == Self.helperArguments)
    }

    @Test func resolvesBundledLocalEngineWhenBaseDiskAbsent() throws {
        let executables = Self.programs.subtracting(["\(Self.contents)/MacOS/gvproxy"])
        let plan = try Self.plan(files: executables, executables: executables)
        #expect(plan.executablePath == "\(Self.contents)/MacOS/ravine-engine")
        #expect(plan.arguments == ["--data", Self.dataDirectory, "--managed-by-app"])
        #expect(!plan.usesHelperDriver)
    }

    @Test func resolvesHelperDriverWhenHelperAndBaseDiskPresent() throws {
        let plan = try Self.plan(
            files: Self.runtime.union(["\(Self.dataDirectory)/base/disk.raw"]), executables: Self.programs,
            environment: ["RAVINE_ENGINE_LAUNCHD": "1"])
        #expect(plan.usesHelperDriver)
        #expect(plan.arguments == Self.helperArguments + ["--launchd"])
    }

    @Test func resolvesHelperDriverBeforeFirstBaseDiskWhenBundledRuntimePresent() throws {
        let plan = try Self.plan(files: Self.runtime, executables: Self.programs)
        #expect(plan.usesHelperDriver)
        #expect(plan.arguments == Self.helperArguments)
    }

    @Test func signedBundleRuntimeBeatsDataBaseCopiesUnlessEnvOverrides() throws {
        let base = "\(Self.dataDirectory)/base"
        let files = Self.runtime.union([
            "\(base)/disk.raw", "\(base)/Image", "\(base)/libkrun.dylib", "\(base)/gvproxy", "/opt/dev/Image",
        ])
        let executables = Self.programs.union(["\(base)/gvproxy"])
        let bundleFirst = try Self.plan(files: files, executables: executables)
        #expect(bundleFirst.arguments.contains("\(Self.contents)/Resources/Image"))
        #expect(bundleFirst.arguments.contains("\(Self.contents)/Frameworks/libkrun.dylib"))
        #expect(bundleFirst.arguments.contains("\(Self.contents)/MacOS/gvproxy"))
        #expect(!bundleFirst.arguments.contains("\(base)/Image"))
        #expect(!bundleFirst.arguments.contains("\(base)/libkrun.dylib"))
        #expect(!bundleFirst.arguments.contains("\(base)/gvproxy"))

        let envOverride = try Self.plan(files: files, executables: executables, environment: ["RAVINE_KERNEL": "/opt/dev/Image"])
        #expect(envOverride.arguments.contains("/opt/dev/Image"))
        #expect(envOverride.arguments.contains("\(Self.contents)/Frameworks/libkrun.dylib"))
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

    @Test func respectsOptOutAndRejectsMissingOrFlagLikePaths() {
        let disabled = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: ["RAVINE_NO_AUTOSTART_ENGINE": "1"]
        )
        #expect(EngineLaunchPlan.resolve(config: disabled, fileExists: { _ in true }, isExecutable: { _ in true }) == nil)

        let flagData = EngineLaunchConfig(
            dataDirectory: "--keychain-in-memory",
            executableDirectory: "/app/MacOS",
            environment: [:]
        )
        #expect(EngineLaunchPlan.resolve(config: flagData, fileExists: { _ in true }, isExecutable: { _ in true }) == nil)

        let missingBin = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:]
        )
        #expect(EngineLaunchPlan.resolve(config: missingBin, fileExists: { _ in false }, isExecutable: { _ in false }) == nil)
    }

    @Test func bundledConfigNeverPlacesLogInsideDataDirectory() {
        let inside = EngineLaunchConfig.bundledApp(
            environment: ["HOME": "/Users/test", "RAVINE_DATA": "/Users/test/Library/Logs/Ravine"],
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS"
        )
        #expect(inside.logPath == nil)

        let separate = EngineLaunchConfig.bundledApp(
            environment: ["HOME": "/Users/test"],
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS"
        )
        #expect(separate.logPath == "/Users/test/Library/Logs/Ravine/engine.log")
    }

    @Test func childEnvironmentStripsRavineDataAndTracingVars() {
        let env = EngineLauncher.childEnvironment(from: [
            "HOME": "/Users/test",
            "PATH": "/usr/bin:/bin",
            "XDG_CONFIG_HOME": "/Users/test/.xdg",
            "RAVINE_DATA": "/tmp/other",
            "RAVINE_TRACE": "full",
            "RAVINE_TRACE_FILE": "/tmp/trace.jsonl",
            "RAVINE_KERNEL": "/opt/Image",
            "RAVINE_BASE_IMAGE_URL": "https://example.test/ubuntu.img",
            "RAVINE_BASE_IMAGE_SHA256": "0123456789abcdef",
        ])
        #expect(env.contains("HOME=/Users/test"))
        #expect(env.contains("PATH=/usr/bin:/bin"))
        // Where the person's own Git ignore file is, which an import reads.
        #expect(env.contains("XDG_CONFIG_HOME=/Users/test/.xdg"))
        #expect(env.contains("RAVINE_KERNEL=/opt/Image"))
        #expect(env.contains("RAVINE_BASE_IMAGE_URL=https://example.test/ubuntu.img"))
        #expect(env.contains("RAVINE_BASE_IMAGE_SHA256=0123456789abcdef"))
        #expect(!env.contains { $0.hasPrefix("RAVINE_DATA=") })
        #expect(!env.contains { $0.hasPrefix("RAVINE_TRACE") })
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
            fileExists: { _ in true },
            isExecutable: { _ in true }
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
            fileExists: { _ in true },
            isExecutable: { _ in true }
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
            fileExists: { _ in true },
            isExecutable: { _ in true }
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
            fileExists: { _ in true },
            isExecutable: { _ in true }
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
            fileExists: { _ in true },
            isExecutable: { _ in true }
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
            fileExists: { _ in true },
            isExecutable: { _ in true }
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
                fileExists: { _ in spawns }, isExecutable: { _ in spawns })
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
