import Darwin
import Dispatch
import Foundation
import RavineClient
import Synchronization

/// Settings that control how `EngineLauncher` locates and starts `ravine-engine` alongside the
/// Mac app (`engine-own-program`: the engine stays its own process). The library finds and starts it
/// (`engine/src/appcore/launch.zig`).
public struct EngineLaunchConfig: Sendable, Equatable {
    public var dataDirectory: String
    /// Folder that holds the running executable (`Ravine.app/Contents/MacOS` inside a bundle).
    public var executableDirectory: String?
    public var environment: [String: String]
    /// Only for tests, which never touch this Mac's Keychain.
    public var keychainInMemory: Bool
    /// Private file where the spawned engine's stderr goes, unless it is in `dataDirectory`; nil for
    /// `/dev/null`.
    public var logPath: String?
    public var startupTimeout: Duration
    public var pollInterval: Duration
    public var restartCooldown: Duration

    public init(
        dataDirectory: String = RavinePaths.defaultDataDirectory(),
        executableDirectory: String? = Bundle.main.executableURL?.deletingLastPathComponent().path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        keychainInMemory: Bool = false,
        logPath: String? = nil,
        startupTimeout: Duration = .seconds(5),
        pollInterval: Duration = .milliseconds(40),
        restartCooldown: Duration = .seconds(5)
    ) {
        self.dataDirectory = dataDirectory
        self.executableDirectory = executableDirectory
        self.environment = environment
        self.keychainInMemory = keychainInMemory
        self.logPath = logPath
        self.startupTimeout = startupTimeout
        self.pollInterval = pollInterval
        self.restartCooldown = restartCooldown
    }

    /// Default configuration for the bundled Mac app, writing engine diagnostics to a private file
    /// under `~/Library/Logs/Ravine/engine.log`.
    public static func bundledApp(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableDirectory: String? = Bundle.main.executableURL?.deletingLastPathComponent().path
    ) -> EngineLaunchConfig {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return EngineLaunchConfig(
            dataDirectory: RavinePaths.defaultDataDirectory(environment: environment), executableDirectory: executableDirectory,
            environment: environment, logPath: home + "/Library/Logs/Ravine/engine.log")
    }

    /// What starts the engine; nil when `RAVINE_NO_AUTOSTART_ENGINE` says not to, or none is there.
    public func plan() -> EngineLaunchPlan? {
        (try? planEngineLaunch(
            dataDirectory: dataDirectory, executableDirectory: executableDirectory, environment: environment,
            keychainInMemory: keychainInMemory, logPath: logPath)) ?? nil
    }
}

/// Handle to one spawned `ravine-engine` process, reaped in the background while the app runs.
/// Because `ravine-engine` is spawned in its own session, it keeps running after the app quits
/// (`processes`).
public final class SpawnedEngine: Sendable {
    public let pid: pid_t

    private struct ExitBox: @unchecked Sendable {
        var status: Int32?
        var source: (any DispatchSourceProcess)?
    }

    private let exitState: Mutex<ExitBox>

    init(pid: pid_t, reapedBySystem: Bool) {
        self.pid = pid
        self.exitState = Mutex(ExitBox(status: nil, source: nil))
        guard reapedBySystem else { return }
        let queue = DispatchQueue.global(qos: .utility)
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        exitState.withLock { $0.source = source }
        let reap: @Sendable () -> Void = { [self] in
            var status: Int32 = 0
            // Reaped with the lock held: until `status` says so the pid is this child's, for `end`.
            let ended = self.exitState.withLock { s -> (any DispatchSourceProcess)? in
                guard s.status == nil else { return nil }
                var rc: pid_t
                repeat { rc = waitpid(pid, &status, WNOHANG) } while rc < 0 && errno == EINTR
                if rc == 0 { return nil }
                s.status = rc > 0 ? status : 0
                let source = s.source
                s.source = nil
                return source
            }
            ended?.cancel()
        }
        source.setEventHandler(handler: reap)
        source.resume()
        // Reap immediately in case the child exited before the kqueue filter attached.
        queue.async(execute: reap)
    }

    /// Test double handle that tracks exit state without owning an OS process.
    public init(syntheticExited: Bool = false) {
        self.pid = 0
        self.exitState = Mutex(ExitBox(status: syntheticExited ? 0 : nil, source: nil))
    }

    public var hasExited: Bool {
        exitState.withLock { $0.status != nil }
    }

    /// Asks the process to end (`SIGTERM`). Does nothing once it has: its pid can be another's then.
    func end() {
        exitState.withLock { if $0.status == nil, pid > 0 { kill(pid, SIGTERM) } }
    }
}

/// Connects to `ravine-engine`, starting the bundled engine alongside the app when none is
/// listening yet.
///
/// The engine remains a separate process (`engine-own-program`) detached in its own session, so
/// quitting the app never tears down running computers (`processes`), and `ravine-engine`'s
/// data-directory `flock` ensures at most one engine runs per data folder.
public final class EngineLauncher: Sendable {
    public typealias ClientOpener = @Sendable (String) throws(RavineError) -> any RavineClientProtocol
    public typealias ProcessSpawner = @Sendable (EngineLaunchPlan, EngineLaunchConfig) throws -> SpawnedEngine

    public let config: EngineLaunchConfig
    private let openClient: ClientOpener
    private let spawnProcess: ProcessSpawner
    private let resolvePlan: @Sendable (EngineLaunchConfig) -> EngineLaunchPlan?

    private struct State {
        var activeChild: SpawnedEngine?
        var lastLaunchAttempt: ContinuousClock.Instant?
        var launchCount: Int = 0
        var autoStartSuppressed: Bool = false
        /// `open` was let start an engine and has not said yet how that went.
        var spawning: Bool = false
        /// Whether the engine's socket took a client since `activeChild` was spawned.
        var childAnswered: Bool = false
    }

    private let state = Mutex(State())

    public init(
        config: EngineLaunchConfig = .bundledApp(),
        openClient: @escaping ClientOpener = { dataDir throws(RavineError) in
            try LiveRavineClient.open(dataDirectory: dataDir)
        },
        spawnProcess: @escaping ProcessSpawner = EngineLauncher.spawnDetached,
        resolvePlan: @escaping @Sendable (EngineLaunchConfig) -> EngineLaunchPlan? = { $0.plan() }
    ) {
        self.config = config
        self.openClient = openClient
        self.spawnProcess = spawnProcess
        self.resolvePlan = resolvePlan
    }

    /// How many times this launcher has spawned `ravine-engine`.
    public var launchCount: Int {
        state.withLock { $0.launchCount }
    }

    /// PID of the last spawned child still running (or nil if none was spawned or it has exited).
    public var runningChildPid: pid_t? {
        state.withLock { s in
            guard let child = s.activeChild, !child.hasExited, child.pid > 0 else { return nil }
            return child.pid
        }
    }

    /// Prevents any future `open()` call from auto-starting `ravine-engine`.
    ///
    /// Called right before quitting `Ravine.app` (and before sending an idle `engine.stop`) so a
    /// racing reconnect attempt from the store cannot respawn the engine that is shutting down.
    public func suppressAutoStart() {
        state.withLock { $0.autoStartSuppressed = true }
    }

    private static let launcherIO = DispatchQueue(label: "dev.ravine.launcher-io", qos: .utility)

    /// Stops the engine of this launcher's data directory if the app manages it and it is idle, and
    /// waits for its exit, for a quit with no connection to ask on. An engine this app started and
    /// that takes no client yet cannot be asked: its process is ended, as a crash would end it, and
    /// computers that ran before it go on. No other engine's process is ever ended. Call
    /// `suppressAutoStart` first.
    public func stopIdleEngine(within limit: Duration) async {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            let asked: Result<Void, RavineError> = await withCheckedContinuation { continuation in
                Self.launcherIO.async { [self] in
                    continuation.resume(returning: Result { () throws(RavineError) in
                        let client = try openClient(config.dataDirectory)
                        noteAnswer()
                        defer { client.close() }
                        try client.engineStop(force: false, appManagedOnly: true)
                    })
                }
            }
            switch asked {
            case .success:
                await waitForEngineExit(timeout: deadline - ContinuousClock.now)
                return
            case .failure(let error):
                guard error.code == .engineUnreachable else { return }
            }
            let (spawning, starting) = state.withLock { s in
                (s.spawning, s.childAnswered ? nil : s.activeChild.flatMap { $0.hasExited ? nil : $0 })
            }
            if let starting {
                starting.end()
                await waitForEngineExit(timeout: deadline - ContinuousClock.now)
                return
            }
            guard spawning else { return }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
        }
    }

    private func noteAnswer() {
        state.withLock { $0.childAnswered = true }
    }

    /// Waits off the main actor until the engine for this launcher's data directory has exited and
    /// released its directory `flock`, or until `timeout` elapses. Works both when this app
    /// instance spawned the engine and when it reconnected to an engine from an earlier launch.
    @discardableResult
    public func waitForEngineExit(timeout: Duration = .milliseconds(1500)) async -> Bool {
        let child = state.withLock { $0.activeChild }
        let dataDir = config.dataDirectory
        let deadline = ContinuousClock.now + timeout
        while true {
            let childStillAlive = child.map { !$0.hasExited } ?? false
            if !childStillAlive {
                let free = await withCheckedContinuation { continuation in
                    Self.launcherIO.async {
                        continuation.resume(returning: isEngineLockFree(dataDirectory: dataDir))
                    }
                }
                if free { return true }
            }
            if ContinuousClock.now >= deadline { return false }
            do {
                try await Task.sleep(for: .milliseconds(15))
            } catch {
                return false
            }
        }
    }

    /// Starts the engine of `plan`, which always knows the person's home folder.
    public static func spawnDetached(plan: EngineLaunchPlan, config: EngineLaunchConfig) throws -> SpawnedEngine {
        var environment = config.environment
        if environment["HOME"]?.isEmpty != false { environment["HOME"] = NSHomeDirectory() }
        return SpawnedEngine(pid: try spawnEngine(plan, environment: environment), reapedBySystem: true)
    }

    /// Opens a client to `ravine-engine`. If no engine listens yet and auto-start is enabled,
    /// launches the bundled `ravine-engine` detached and polls until its socket accepts clients.
    public func open() throws(RavineError) -> any RavineClientProtocol {
        do {
            let client = try openClient(config.dataDirectory)
            noteAnswer()
            state.withLock { $0.lastLaunchAttempt = nil }
            return client
        } catch let initialError {
            guard initialError.code == .engineUnreachable else { throw initialError }
            guard !state.withLock({ $0.autoStartSuppressed }) else { throw initialError }
            guard let plan = resolvePlan(config) else { throw initialError }

            let childToWaitOn = try claimOrReuseLaunch(plan: plan, fallbackError: initialError)
            return try waitForEngineReady(child: childToWaitOn, initialError: initialError)
        }
    }

    private func claimOrReuseLaunch(
        plan: EngineLaunchPlan, fallbackError: RavineError
    ) throws(RavineError) -> SpawnedEngine {
        let now = ContinuousClock.now
        let decision: (existing: SpawnedEngine?, allowed: Bool) = state.withLock { s in
            if s.autoStartSuppressed { return (nil, false) }
            if let existing = s.activeChild, !existing.hasExited {
                return (existing, false)
            }
            s.activeChild = nil
            if let last = s.lastLaunchAttempt, now - last < config.restartCooldown {
                return (nil, false)
            }
            s.lastLaunchAttempt = now
            s.spawning = true
            return (nil, true)
        }

        if let existing = decision.existing {
            return existing
        }
        guard decision.allowed else {
            throw fallbackError
        }

        let spawned: SpawnedEngine
        do {
            spawned = try spawnProcess(plan, config)
        } catch {
            state.withLock { $0.spawning = false }
            throw fallbackError
        }

        state.withLock { s in
            s.spawning = false
            s.activeChild = spawned
            s.childAnswered = false
            s.launchCount += 1
        }
        return spawned
    }

    private func waitForEngineReady(
        child: SpawnedEngine, initialError: RavineError
    ) throws(RavineError) -> any RavineClientProtocol {
        let deadline = ContinuousClock.now + config.startupTimeout
        let sleepSeconds = max(0.005, config.pollInterval / .seconds(1))
        var lastError = initialError

        while true {
            let exited = child.hasExited
            do {
                let client = try openClient(config.dataDirectory)
                noteAnswer()
                state.withLock { $0.lastLaunchAttempt = nil }
                return client
            } catch let error {
                guard error.code == .engineUnreachable else { throw error }
                lastError = error
            }

            if exited {
                // If another engine won the data-directory lock, our child exited with
                // `engine_already_running`; the single attempt above already tried connecting to
                // the winner. Stop waiting immediately on real startup failures.
                state.withLock { s in
                    if s.activeChild === child { s.activeChild = nil }
                }
                throw lastError
            }

            if ContinuousClock.now >= deadline {
                throw .stillStarting
            }
            Thread.sleep(forTimeInterval: sleepSeconds)
        }
    }
}
