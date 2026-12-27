import Foundation
import Observation
import RavineClient

// A computer made from a recipe is made by `ravine computers setup --recipe`, the command that
// ships in the app: it checks the recipe, keeps its disk, has the engine set the computer up from
// a copy with an identity of its own, allows the recipe's hosts and names the secrets it needs
// (`made-from-a-recipe`). The app runs that command and shows what it says. Nothing of it is done
// a second way here.

/// What a run of `ravine` ended with: its exit code, and everything it printed.
public struct RavineCommandOutput: Equatable, Sendable {
    public let status: Int32
    public let text: String

    public init(status: Int32, text: String) {
        self.status = status
        self.text = text
    }
}

/// The `ravine` program the app runs.
public struct RavineCommand: Sendable, Equatable {
    public let executable: String
    public let environment: [String: String]

    public init(executable: String, environment: [String: String]) {
        self.executable = executable
        self.environment = environment
    }

    /// The `ravine` of the app's bundle, `Contents/Helpers/ravine`, or the one `RAVINE_CLI_BIN`
    /// names; nil when neither is a program. Never one beside the app's own executable: on a
    /// volume that takes `ravine` and `Ravine` for one name, that is the app itself.
    public static func bundled(
        executableDirectory: String? = Bundle.main.executableURL?.deletingLastPathComponent().path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> RavineCommand? {
        var candidates: [String] = []
        if let named = environment["RAVINE_CLI_BIN"], !named.isEmpty { candidates.append(named) }
        if let executableDirectory {
            let contents = (executableDirectory as NSString).deletingLastPathComponent
            candidates.append((contents as NSString).appendingPathComponent("Helpers/ravine"))
        }
        guard let found = candidates.first(where: isExecutable) else { return nil }
        return RavineCommand(executable: found, environment: environment)
    }

    /// Runs it with `arguments`, off the main thread, and gives what it printed on both its
    /// outputs, in the order it printed it. Once the task that asked is cancelled the program is asked to
    /// end (SIGTERM), and what it printed until then is given.
    public func run(_ arguments: [String]) async -> RavineCommandOutput {
        let running = Running()
        let executable = executable
        let environment = environment
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Self.runBlocking(
                        executable: executable, arguments: arguments, environment: environment, running))
                }
            }
        } onCancel: {
            running.end()
        }
    }

    /// The program of one run, once it started, and whether it was asked to end.
    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var ended = false

        /// Starts `next`; false when the run was ended before.
        func start(_ next: Process) throws -> Bool {
            try lock.withLock {
                guard !ended else { return false }
                try next.run()
                process = next
                return true
            }
        }

        func end() {
            lock.withLock {
                ended = true
                if let process, process.isRunning { process.terminate() }
            }
        }
    }

    private static func runBlocking(
        executable: String, arguments: [String], environment: [String: String], _ running: Running
    ) -> RavineCommandOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        // One pipe for both outputs: reading one while the other fills would hold the command.
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            guard try running.start(process) else { return RavineCommandOutput(status: -1, text: "The ravine command was not started.") }
        } catch {
            return RavineCommandOutput(status: -1, text: "The ravine command could not be started.")
        }
        let printed = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return RavineCommandOutput(status: process.terminationStatus, text: String(decoding: printed, as: UTF8.self))
    }
}

/// What the New computer dialog needs to offer recipes: where they are registered, and the
/// command that makes a computer from one.
public struct RecipeService: Sendable {
    public typealias Runner = @Sendable ([String]) async -> RavineCommandOutput

    public let dataDirectory: String
    /// Runs `ravine` with the arguments given; nil when the app has no `ravine` to run.
    public let run: Runner?

    public init(dataDirectory: String, run: Runner?) {
        self.dataDirectory = dataDirectory
        self.run = run
    }

    /// The recipes of the data directory the app's engine runs on, and the bundle's `ravine`.
    public static func bundled(environment: [String: String] = ProcessInfo.processInfo.environment) -> RecipeService {
        var run: Runner?
        if let command = RavineCommand.bundled(environment: environment) {
            run = { (arguments: [String]) async -> RavineCommandOutput in await command.run(arguments) }
        }
        return RecipeService(dataDirectory: RavinePaths.defaultDataDirectory(environment: environment), run: run)
    }

    /// The recipes to offer, read from the disk.
    public func catalog() -> RecipeCatalog { .read(dataDirectory: dataDirectory) }

    /// The arguments that make the computer `computer` from `recipe`, on this Mac or on a
    /// registered host: every flag first, then `--`, so that no name is read as a flag.
    public static func setupArguments(
        computer: String, mode: NetworkMode, recipe: String, dataDirectory: String, host: HostID
    ) -> [String] {
        var arguments = ["computers", "setup", "--recipe", recipe, "--data", dataDirectory]
        if case .remote(let name) = host { arguments += ["--host", name] }
        return arguments + ["--", computer, mode.rawValue]
    }

    /// What the dialog says of a run that failed: the lines the command printed, without the
    /// program's name before each, the last of them when there are many.
    public static func failureText(_ output: RavineCommandOutput) -> String {
        let lines = output.text.split(whereSeparator: \.isNewline).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("ravine: ") ? String(trimmed.dropFirst("ravine: ".count)) : trimmed
        }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { return "The computer was not made (ravine exited with \(output.status))." }
        return lines.suffix(failureLines).joined(separator: "\n")
    }

    static let failureLines = 6
}

/// One making of a computer from a recipe, as the dialog follows it. `FleetStore` keeps it while it runs.
@MainActor
@Observable
public final class RecipeSetupRun {
    public enum Phase: Equatable, Sendable {
        case idle
        case running
        /// The command failed: what it said.
        case failed(String)
        /// The command made the computer of this name.
        case made(String)
    }

    /// What a run makes.
    public struct Making: Equatable, Sendable {
        public let computer: String
        public let recipe: String

        public init(computer: String, recipe: String) {
            self.computer = computer
            self.recipe = recipe
        }
    }

    public private(set) var phase: Phase = .idle
    /// What the last run started makes.
    public private(set) var making: Making?
    /// Whether a dialog shows how it goes.
    @ObservationIgnored public var isShown = false
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    public init() {}

    public var isRunning: Bool { phase == .running }

    /// What the dialog says while it runs. A recipe's first computer waits for its disk to be
    /// built, which takes minutes; the next ones copy it.
    public static let progressText = "Making it from the recipe. A recipe's first computer takes minutes."

    /// What the dialog says when the app has no `ravine` to run.
    public static let unavailableText = "This build of the app has no ravine command to make a computer from a recipe."

    /// Forgets a run that ended, so that the dialog shows a changed form with no old failure.
    public func reset() {
        if phase != .running { phase = .idle }
    }

    /// Makes `computer` from `recipe` with `service`. One run at a time: a second start while
    /// one runs is not taken.
    public func start(computer: String, mode: NetworkMode, recipe: String, host: HostID, service: RecipeService) {
        guard phase != .running else { return }
        guard let runner = service.run else {
            phase = .failed(Self.unavailableText)
            return
        }
        let arguments = RecipeService.setupArguments(
            computer: computer, mode: mode, recipe: recipe, dataDirectory: service.dataDirectory, host: host)
        phase = .running
        making = Making(computer: computer, recipe: recipe)
        run += 1
        let mine = run
        task = Task { @MainActor [weak self] in
            let output = await runner(arguments)
            guard let self, self.run == mine else { return }
            self.phase = output.status == 0 ? .made(computer) : .failed(RecipeService.failureText(output))
        }
    }

    /// Waits until the run under way has ended.
    public func ended() async { await task?.value }

    /// Asks the command under way to end.
    public func cancel() { task?.cancel() }
}
