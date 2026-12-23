import Darwin
import Dispatch
import Foundation
import RavineClient
import Synchronization

/// Settings that control how `EngineLauncher` locates and starts `ravine-engine` alongside the
/// Mac app (`engine-own-program`: the engine stays its own process).
public struct EngineLaunchConfig: Sendable, Equatable {
    public var dataDirectory: String
    /// Folder that holds the running executable (`Ravine.app/Contents/MacOS` inside a bundle).
    public var executableDirectory: String?
    public var environment: [String: String]
    /// Only for tests, which never touch this Mac's Keychain.
    public var keychainInMemory: Bool
    /// Private file outside `dataDirectory` where the spawned engine's stderr goes, or nil for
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
    /// under `~/Library/Logs/Ravine/engine.log` (never inside `dataDirectory`).
    public static func bundledApp(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableDirectory: String? = Bundle.main.executableURL?.deletingLastPathComponent().path
    ) -> EngineLaunchConfig {
        let dataDir = RavinePaths.defaultDataDirectory(environment: environment)
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        let logDir = (home as NSString).appendingPathComponent("Library/Logs/Ravine")
        let logFile = (logDir as NSString).appendingPathComponent("engine.log")
        // Never write a log inside the engine's own data directory.
        let safeLogPath: String? = isInside(path: logFile, directory: dataDir) ? nil : logFile
        return EngineLaunchConfig(
            dataDirectory: dataDir,
            executableDirectory: executableDirectory,
            environment: environment,
            keychainInMemory: false,
            logPath: safeLogPath
        )
    }

    static func isInside(path: String, directory: String) -> Bool {
        let normPath = (path as NSString).standardizingPath
        let normDir = (directory as NSString).standardizingPath
        if normPath == normDir { return true }
        let prefix = normDir.hasSuffix("/") ? normDir : normDir + "/"
        return normPath.hasPrefix(prefix)
    }
}

/// The exact command `EngineLauncher` would start when no engine listens on `dataDirectory`.
public struct EngineLaunchPlan: Sendable, Equatable {
    public let executablePath: String
    public let arguments: [String]
    public let usesHelperDriver: Bool

    public init(executablePath: String, arguments: [String], usesHelperDriver: Bool) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.usesHelperDriver = usesHelperDriver
    }

    /// True when `RAVINE_NO_AUTOSTART_ENGINE` explicitly disables automatic engine launch.
    public static func isAutoStartDisabled(environment: [String: String]) -> Bool {
        guard let raw = environment["RAVINE_NO_AUTOSTART_ENGINE"] else { return false }
        return isTruthy(raw)
    }

    /// Resolves the bundled (or overridden) `ravine-engine` and its arguments. Returns `nil` when
    /// auto-start is disabled, when `dataDirectory` starts with `--`, or when no executable
    /// `ravine-engine` exists.
    public static func resolve(
        config: EngineLaunchConfig,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> EngineLaunchPlan? {
        guard !isAutoStartDisabled(environment: config.environment) else { return nil }
        guard !config.dataDirectory.isEmpty, !config.dataDirectory.hasPrefix("--") else { return nil }

        let appContentsDir = config.executableDirectory.map {
            ($0 as NSString).deletingLastPathComponent
        }
        guard let enginePath = firstPath(
            candidates: [
                envPath(config.environment, "RAVINE_ENGINE_BIN"),
                appContentsDir.map {
                    ($0 as NSString).appendingPathComponent("Helpers/RavineEngine.app/Contents/MacOS/ravine-engine")
                },
                config.executableDirectory.map { ($0 as NSString).appendingPathComponent("ravine-engine") },
            ],
            matching: isExecutable
        ) else {
            return nil
        }

        var args = ["--data", config.dataDirectory, "--managed-by-app"]
        if config.keychainInMemory {
            args.append("--keychain-in-memory")
        }

        let engineDir = (enginePath as NSString).deletingLastPathComponent
        let nestedEngineSuffix = "/Contents/Helpers/RavineEngine.app/Contents/MacOS"
        let contentsDir: String
        let macOSDir: String
        if engineDir.hasSuffix(nestedEngineSuffix) {
            let appRoot = String(engineDir.dropLast(nestedEngineSuffix.count))
            contentsDir = "\(appRoot)/Contents"
            macOSDir = "\(contentsDir)/MacOS"
        } else {
            contentsDir = (engineDir as NSString).deletingLastPathComponent
            macOSDir = engineDir
        }
        let dataBaseDir = (config.dataDirectory as NSString).appendingPathComponent("base")

        let helperPath = firstPath(
            candidates: [
                envPath(config.environment, "RAVINE_HELPER_BIN"),
                (macOSDir as NSString).appendingPathComponent("ravine-helper"),
            ],
            matching: isExecutable
        )
        // Prefer explicit developer env overrides, then signed app-bundle assets, and fall back to
        // `<data>/base/` only when an asset is absent from the bundle.
        let kernel = firstPath(
            candidates: [
                envPath(config.environment, "RAVINE_KERNEL"),
                (contentsDir as NSString).appendingPathComponent("Resources/Image"),
                (dataBaseDir as NSString).appendingPathComponent("Image"),
            ],
            matching: fileExists
        )
        let libkrun = firstPath(
            candidates: [
                envPath(config.environment, "RAVINE_LIBKRUN"),
                (contentsDir as NSString).appendingPathComponent("Frameworks/libkrun.dylib"),
                (dataBaseDir as NSString).appendingPathComponent("libkrun.dylib"),
            ],
            matching: fileExists
        )
        let gvproxy = firstPath(
            candidates: [
                envPath(config.environment, "RAVINE_GVPROXY"),
                (macOSDir as NSString).appendingPathComponent("gvproxy"),
                (dataBaseDir as NSString).appendingPathComponent("gvproxy"),
            ],
            matching: isExecutable
        )
        let existingBaseDisk = firstPath(
            candidates: [
                envPath(config.environment, "RAVINE_BASE_DISK"),
                (dataBaseDir as NSString).appendingPathComponent("disk.raw"),
                (contentsDir as NSString).appendingPathComponent("Resources/disk.raw"),
            ],
            matching: fileExists
        )

        // Start the helper driver when `ravine-helper` is present and either a base disk already
        // exists or all three VM runtime assets are present (in which case `ravine-engine` acquires
        // and prepares `<data>/base/disk.raw` on first Linux computer creation).
        let baseDiskPath: String?
        if let existingBaseDisk {
            baseDiskPath = existingBaseDisk
        } else if kernel != nil, libkrun != nil, gvproxy != nil {
            let candidate = envPath(config.environment, "RAVINE_BASE_DISK")
                ?? (dataBaseDir as NSString).appendingPathComponent("disk.raw")
            baseDiskPath = (!candidate.isEmpty && !candidate.hasPrefix("--")) ? candidate : nil
        } else {
            baseDiskPath = nil
        }

        guard let helperPath, let baseDiskPath else {
            return EngineLaunchPlan(executablePath: enginePath, arguments: args, usesHelperDriver: false)
        }

        args += ["--driver", "helper", "--helper", helperPath, "--base-disk", baseDiskPath]

        if let kernel {
            args += ["--kernel", kernel]
        }

        if let libkrun {
            args += ["--libkrun", libkrun]
        }

        if let gvproxy {
            args += ["--gvproxy", gvproxy]
        }

        if let launchd = config.environment["RAVINE_ENGINE_LAUNCHD"], isTruthy(launchd) {
            args.append("--launchd")
        }

        return EngineLaunchPlan(executablePath: enginePath, arguments: args, usesHelperDriver: true)
    }

    private static func isTruthy(_ raw: String) -> Bool {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": true
        default: false
        }
    }

    private static func envPath(_ environment: [String: String], _ key: String) -> String? {
        guard let value = environment[key], !value.isEmpty else { return nil }
        return value
    }

    private static func firstPath(candidates: [String?], matching predicate: (String) -> Bool) -> String? {
        for candidate in candidates {
            guard let path = candidate, !path.isEmpty, !path.hasPrefix("--"), predicate(path) else { continue }
            return path
        }
        return nil
    }
}

/// Handle to one spawned `ravine-engine` process, reaped in the background while the app runs.
/// Because `ravine-engine` is spawned in its own session (`POSIX_SPAWN_SETSID`), it keeps running
/// after the app quits (`processes`).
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
/// The engine remains a separate process (`engine-own-program`) detached in its own session
/// (`POSIX_SPAWN_SETSID`), so quitting the app never tears down running computers (`processes`),
/// and `ravine-engine`'s data-directory `flock` ensures at most one engine runs per data folder.
public final class EngineLauncher: Sendable {
    public typealias ClientOpener = @Sendable (String) throws(RavineError) -> any RavineClientProtocol
    public typealias ProcessSpawner = @Sendable (EngineLaunchPlan, EngineLaunchConfig) throws -> SpawnedEngine

    public let config: EngineLaunchConfig
    private let openClient: ClientOpener
    private let spawnProcess: ProcessSpawner
    private let fileExists: @Sendable (String) -> Bool
    private let isExecutable: @Sendable (String) -> Bool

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
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) {
        self.config = config
        self.openClient = openClient
        self.spawnProcess = spawnProcess
        self.fileExists = fileExists
        self.isExecutable = isExecutable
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
                        continuation.resume(returning: Self.isDataDirectoryLockFree(dataDir))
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

    /// Returns `true` when no engine holds the exclusive `flock` on `dataDirectory` (or when
    /// `dataDirectory` does not exist).
    public static func isDataDirectoryLockFree(_ dataDirectory: String) -> Bool {
        let fd = Darwin.open(dataDirectory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT
        }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return true
        }
        return false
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
            guard let plan = EngineLaunchPlan.resolve(
                config: config, fileExists: fileExists, isExecutable: isExecutable
            ) else {
                throw initialError
            }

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

    // -----------------------------------------------------------------------------------------
    // Detached posix_spawn
    // -----------------------------------------------------------------------------------------

    enum SpawnFailure: Error {
        case posixError(Int32)
    }

    /// Starts `ravine-engine` in its own session (`POSIX_SPAWN_SETSID`), closing every descriptor
    /// other than stdin/stdout/stderr (`POSIX_SPAWN_CLOEXEC_DEFAULT`) and resetting signals.
    public static func spawnDetached(plan: EngineLaunchPlan, config: EngineLaunchConfig) throws -> SpawnedEngine {
        var attr: posix_spawnattr_t?
        let initAttr = posix_spawnattr_init(&attr)
        guard initAttr == 0 else { throw SpawnFailure.posixError(initAttr) }
        defer { posix_spawnattr_destroy(&attr) }

        let flags: Int16 = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        let setFlags = posix_spawnattr_setflags(&attr, flags)
        guard setFlags == 0 else { throw SpawnFailure.posixError(setFlags) }

        var defaultSigs = sigset_t()
        sigfillset(&defaultSigs)
        let setSigDef = posix_spawnattr_setsigdefault(&attr, &defaultSigs)
        guard setSigDef == 0 else { throw SpawnFailure.posixError(setSigDef) }

        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        let setSigMask = posix_spawnattr_setsigmask(&attr, &emptyMask)
        guard setSigMask == 0 else { throw SpawnFailure.posixError(setSigMask) }

        var actions: posix_spawn_file_actions_t?
        let initActions = posix_spawn_file_actions_init(&actions)
        guard initActions == 0 else { throw SpawnFailure.posixError(initActions) }
        defer { posix_spawn_file_actions_destroy(&actions) }

        let openIn = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        guard openIn == 0 else { throw SpawnFailure.posixError(openIn) }
        let openOut = posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        guard openOut == 0 else { throw SpawnFailure.posixError(openOut) }

        let stderrTarget = preparePrivateLogFile(at: config.logPath) ?? "/dev/null"
        let openErr: Int32
        if stderrTarget == "/dev/null" {
            openErr = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        } else {
            openErr = posix_spawn_file_actions_addopen(
                &actions, STDERR_FILENO, stderrTarget, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600
            )
        }
        guard openErr == 0 else { throw SpawnFailure.posixError(openErr) }

        let argvStrings = [plan.executablePath] + plan.arguments
        let envStrings = childEnvironment(from: config.environment)

        var argvC = argvStrings.map { strdup($0) } + [nil]
        defer { for ptr in argvC { free(ptr) } }
        var envC = envStrings.map { strdup($0) } + [nil]
        defer { for ptr in envC { free(ptr) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, plan.executablePath, &actions, &attr, &argvC, &envC)
        guard rc == 0 else { throw SpawnFailure.posixError(rc) }
        return SpawnedEngine(pid: pid, reapedBySystem: true)
    }

    /// Passes through standard user environment variables plus VM path overrides, stripping
    /// `RAVINE_DATA` (always passed explicitly via `--data`) and app-only tracing variables.
    static func childEnvironment(from parent: [String: String]) -> [String] {
        let allowed = [
            "HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "TZ",
            // Where Git's own ignore file and settings are, which an import reads as Git does.
            "XDG_CONFIG_HOME",
            "RAVINE_LIBKRUN", "RAVINE_GVPROXY", "RAVINE_KERNEL", "RAVINE_BASE_DISK",
            "RAVINE_HELPER_BIN", "RAVINE_ENGINE_LAUNCHD",
            "RAVINE_BASE_IMAGE_URL", "RAVINE_BASE_IMAGE_MIRROR_URL",
            "RAVINE_BASE_IMAGE_SHA256", "RAVINE_BASE_IMAGE_SIZE",
        ]
        var pairs: [String] = []
        pairs.reserveCapacity(allowed.count)
        for key in allowed {
            if let value = parent[key], !value.isEmpty {
                pairs.append("\(key)=\(value)")
            }
        }
        if parent["HOME"]?.isEmpty != false {
            pairs.append("HOME=\(NSHomeDirectory())")
        }
        return pairs
    }

    /// Creates the log file's parent directory with mode `0700` and checks the target is not a
    /// symbolic link; returns `nil` on any failure so spawning falls back cleanly to `/dev/null`.
    private static func preparePrivateLogFile(at path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        guard !parent.isEmpty else { return nil }
        do {
            try FileManager.default.createDirectory(
                atPath: parent,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return nil
        }
        var info = stat()
        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid() else { return nil }
        }
        return path
    }
}
