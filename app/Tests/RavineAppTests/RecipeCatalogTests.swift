import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore

/// The recipes the New computer dialog offers, what it shows of the one picked, and the command
/// it runs to make a computer from it. The two files of each recipe are the ones
/// `ravine recipe add` writes, byte for byte.
@Suite struct RecipeCatalogTests {
    // MARK: What `ravine recipe add` stores

    static let devRecipe = """
        system = "ubuntu-26.04"

        [packages]
        codex = "github:openai/codex"
        git = "latest"

        [rules]
        allow = ["api.anthropic.com", "github.com"]

        [secrets]
        require = ["GITHUB_TOKEN"]

        """

    static let devLock = """
        {
          "lock_version": 2,
          "system": "ubuntu-26.04",
          "nix_version": "2.31.3",
          "nixpkgs": [
            {
              "id": "a",
              "branch": "nixpkgs-unstable",
              "rev": "0123456789abcdef01230123456789abcdef0123",
              "nar_hash": "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
            }
          ],
          "packages": [
            {
              "name": "codex",
              "origin": "github",
              "repo": "openai/codex",
              "asks": "latest",
              "version": "0.177.4",
              "bin": "codex",
              "arm64": {
                "url": "https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-aarch64-unknown-linux-musl.tar.gz",
                "sha256": "b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2",
                "hosts": [
                  "github.com",
                  "release-assets.githubusercontent.com"
                ]
              },
              "x86_64": {
                "url": "https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-x86_64-unknown-linux-musl.tar.gz",
                "sha256": "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1",
                "hosts": [
                  "github.com",
                  "release-assets.githubusercontent.com"
                ]
              }
            },
            {
              "name": "git",
              "origin": "nixpkgs",
              "asks": "latest",
              "version": "2.49.0",
              "nixpkgs": "a",
              "licence": "free",
              "arm64": {
                "prebuilt": true
              },
              "x86_64": {
                "prebuilt": true
              }
            }
          ],
          "recipe_sha256": "275fe7564717efdd027ac5927803a284d7e9de720f149a3752904411b3aa5eae",
          "content_hash": "c169f553e60562fa4391b4a0acda2c4ff132051522cd86f55bb016d870eff6ab"
        }

        """

    static let bareRecipe = "system = \"ubuntu-26.04\"\n"

    static let bareLock = """
        {
          "lock_version": 2,
          "system": "ubuntu-26.04",
          "nix_version": "2.31.3",
          "nixpkgs": [
            {
              "id": "a",
              "branch": "nixpkgs-unstable",
              "rev": "0123456789abcdef0123456789abcdef01234567",
              "nar_hash": "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
            }
          ],
          "packages": [],
          "recipe_sha256": "b605ef9898774e6fd38ae38f0623ced8ff676e5d55bbe256d6d8975c1245279f",
          "content_hash": "e48f82e2771046ed1ec8251da61ee9e29fdf382c60d856405e811b84fa3422ba"
        }

        """

    static let legacyV1Lock = """
        {
          "lock_version": 1,
          "system": "ubuntu-26.04",
          "nix_version": "2.31.3",
          "nixpkgs_rev": "b6018f87da91d19d0ab4cf979885689b469cdd41",
          "packages": [],
          "agents": [],
          "recipe_sha256": "b605ef9898774e6fd38ae38f0623ced8ff676e5d55bbe256d6d8975c1245279f",
          "content_hash": "637b2114c4f10e904b610cde40f64167b68b9dfe0899c29cf2346777c2db3c92"
        }

        """

    // MARK: A data directory of a test

    /// A data directory that is removed when its test ends.
    final class DataDirectory {
        let path: String

        init() throws {
            path = (NSTemporaryDirectory() as NSString).appendingPathComponent("ravine-recipes-\(UUID().uuidString)")
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }

        deinit {
            try? FileManager.default.removeItem(atPath: path)
        }

        /// Writes the folder `name` of the registry, with its two files.
        func register(_ name: String, recipe: String, lock: String) throws {
            let folder = (path as NSString).appendingPathComponent("recipes/definitions/\(name)")
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try recipe.write(toFile: (folder as NSString).appendingPathComponent("recipe.toml"), atomically: true, encoding: .utf8)
            try lock.write(toFile: (folder as NSString).appendingPathComponent("lock.json"), atomically: true, encoding: .utf8)
        }
    }

    // MARK: Loading

    @Test func theCatalogListsTheRecipesRavineRegisteredByNameWithWhatTheDialogShowsOfEach() throws {
        let data = try DataDirectory()
        let service = RecipeService(dataDirectory: data.path, run: nil)
        // Nothing was ever registered: no folder at all.
        #expect(service.catalog() == RecipeCatalog())

        try data.register("dev", recipe: Self.devRecipe, lock: Self.devLock)
        try data.register("bare", recipe: Self.bareRecipe, lock: Self.bareLock)
        // One an earlier Ravine registered is no damaged one, as a lock of no form is.
        try data.register("old-v1", recipe: Self.bareRecipe, lock: Self.legacyV1Lock)
        try data.register("bad-lock", recipe: Self.devRecipe, lock: "{ not json")

        let catalog = service.catalog()
        #expect(catalog.earlierRavine == ["old-v1"])
        #expect(catalog.recipes.map(\.name) == ["bare", "dev"])
        let dev = try #require(catalog.recipes.last)
        #expect(dev.summary.map(\.kind) == RecipeSummaryRow.Kind.allCases)
        #expect(dev.summary.map(\.title) == ["System", "Packages", "Allowed hosts", "Secrets needed"])
        #expect(dev.summary.map(\.text) == [
            "ubuntu-26.04", "codex 0.177.4, git 2.49.0", "api.anthropic.com, github.com", "GITHUB_TOKEN",
        ])
        // What a recipe leaves out is said, never left blank.
        #expect(catalog.recipes.first?.summary.map(\.text) == ["ubuntu-26.04", "None", "None", "None"])
    }

    @Test func aComputerStartsBlankOrFromARecipe() {
        #expect(ComputerSource.blankTitle == "Blank Ubuntu")
        #expect(ComputerSource.blank.recipeName == nil)
        #expect(ComputerSource.recipe("dev").recipeName == "dev")
        #expect(ComputerSource.recipe("dev") != ComputerSource.recipe("bare"))
    }

    // MARK: The command that makes the computer

    @Test func theCommandNamesTheRecipeTheDataDirectoryAndTheHostBeforeTheComputersNameAndMode() {
        #expect(
            RecipeService.setupArguments(computer: "web", mode: .limited, recipe: "dev", dataDirectory: "/data/Ravine", host: .local)
                == ["computers", "setup", "--recipe", "dev", "--data", "/data/Ravine", "--", "web", "limited"])
        #expect(
            RecipeService.setupArguments(computer: "api", mode: .open, recipe: "dev", dataDirectory: "/data/Ravine", host: .remote("devbox"))
                == ["computers", "setup", "--recipe", "dev", "--data", "/data/Ravine", "--host", "devbox", "--", "api", "open"])
        // A name that would read as a flag comes after `--`, where every word is an argument.
        let odd = RecipeService.setupArguments(computer: "--json", mode: .closed, recipe: "dev", dataDirectory: "/d", host: .local)
        #expect(odd.suffix(3) == ["--", "--json", "closed"])
    }

    @Test func theCommandIsTheOneOfTheBundlesHelpersOrTheOneNamedAndNeverTheAppItself() {
        let inBundle = "/Applications/Ravine.app/Contents/Helpers/ravine"
        let found = RavineCommand.bundled(
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS", environment: ["HOME": "/Users/me"],
            isExecutable: { $0 == inBundle })
        #expect(found?.executable == inBundle)
        #expect(found?.environment == ["HOME": "/Users/me"])

        // A developer's own build is the one named.
        let named = RavineCommand.bundled(
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS", environment: ["RAVINE_CLI_BIN": "/src/zig-out/bin/ravine"],
            isExecutable: { _ in true })
        #expect(named?.executable == "/src/zig-out/bin/ravine")

        // `Contents/MacOS/ravine` is the app's own program on a volume that takes the two names
        // for one: it is never looked for there.
        var asked: [String] = []
        let none = RavineCommand.bundled(
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS", environment: [:],
            isExecutable: {
                asked.append($0)
                return false
            })
        #expect(none == nil)
        #expect(asked == [inBundle])
        #expect(RavineCommand.bundled(executableDirectory: nil, environment: [:], isExecutable: { _ in true }) == nil)
    }

    @Test func whatTheDialogSaysOfAFailedRunIsWhatRavineSaid() {
        let refused = RavineCommandOutput(
            status: 1,
            text: "No computer is made from this recipe:\n  line 9: claude-code has no checksum for arm64\nravine: The recipe failed preflight.\n")
        #expect(
            RecipeService.failureText(refused)
                == "No computer is made from this recipe:\nline 9: claude-code has no checksum for arm64\nThe recipe failed preflight.")
        // Only the end of a long answer is kept, and a silent failure is still said.
        let long = RavineCommandOutput(status: 2, text: (1...20).map { "line \($0)" }.joined(separator: "\n"))
        #expect(RecipeService.failureText(long) == (15...20).map { "line \($0)" }.joined(separator: "\n"))
        #expect(RecipeService.failureText(RavineCommandOutput(status: 3, text: " \n")) == "The computer was not made (ravine exited with 3).")
    }

    // MARK: A run, as the dialog follows it

    /// Holds a run of the command until the test lets it end, and keeps what it was run with.
    actor Held {
        private(set) var arguments: [[String]] = []
        private var waiting: CheckedContinuation<RavineCommandOutput, Never>?

        func run(_ arguments: [String]) async -> RavineCommandOutput {
            self.arguments.append(arguments)
            return await withCheckedContinuation { waiting = $0 }
        }

        func end(_ output: RavineCommandOutput) {
            waiting?.resume(returning: output)
            waiting = nil
        }

        var isWaiting: Bool { waiting != nil }
    }

    @MainActor static func settled(_ run: RecipeSetupRun) async {
        for _ in 0..<2000 where run.isRunning {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @MainActor static func started(_ held: Held) async {
        for _ in 0..<2000 {
            if await held.isWaiting { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test @MainActor func aRunMakesOneComputerAtATimeAndEndsWithItsNameOrWithWhatRavineSaid() async {
        let held = Held()
        let service = RecipeService(dataDirectory: "/data/Ravine", run: { await held.run($0) })
        let run = RecipeSetupRun()
        #expect(run.phase == .idle)

        run.start(computer: "web", mode: .limited, recipe: "dev", host: .local, service: service)
        #expect(run.phase == .running)
        await Self.started(held)
        // A second press while it runs starts nothing.
        run.start(computer: "other", mode: .open, recipe: "dev", host: .local, service: service)
        run.reset()
        #expect(run.phase == .running)
        #expect(await held.arguments == [["computers", "setup", "--recipe", "dev", "--data", "/data/Ravine", "--", "web", "limited"]])

        await held.end(RavineCommandOutput(status: 0, text: "Computer 1 is made from recipe dev.\n"))
        await Self.settled(run)
        #expect(run.phase == .made("web"))

        // A run the command refused says why, and a changed form forgets it.
        run.start(computer: "web", mode: .limited, recipe: "dev", host: .remote("devbox"), service: service)
        await Self.started(held)
        #expect(await held.arguments.last == ["computers", "setup", "--recipe", "dev", "--data", "/data/Ravine", "--host", "devbox", "--", "web", "limited"])
        await held.end(RavineCommandOutput(status: 1, text: "ravine: The host refused to make the computer from the recipe.\n"))
        await Self.settled(run)
        #expect(run.phase == .failed("The host refused to make the computer from the recipe."))
        run.reset()
        #expect(run.phase == .idle)
    }

    /// A dialog that closes takes nothing away: the fleet keeps the run, and says in a notice why it failed.
    /// While a dialog shows it, the dialog says so alone.
    @Test @MainActor func aRunWhoseDialogClosedIsKeptAndSaysWhyItFailed() async throws {
        for (shown, host) in [(false, HostID.local), (true, .local), (false, .remote("devbox"))] {
            let h = try FleetHarness()
            let held = Held()
            let service = RecipeService(dataDirectory: "/data/Ravine", run: { await held.run($0) })
            var run: RecipeSetupRun? = RecipeSetupRun()
            run?.isShown = true
            h.fleet.makeFromRecipe(run!, computer: "web", mode: .limited, recipe: "dev", host: host, service: service)
            #expect(h.fleet.recipeRuns.map(\.making) == [.init(computer: "web", recipe: "dev")])
            await Self.started(held)
            run?.isShown = shown
            run = nil
            await held.end(RavineCommandOutput(status: 1, text: "ravine: The recipe's disk was not built.\n"))
            try await h.eventually("the run ended") { h.fleet.recipeRuns.isEmpty }
            let told = h.fleet.store(for: host)?.toasts.items.map(\.message)
            #expect(told == (shown ? [] : ["Making web from dev failed. The recipe's disk was not built."]))
            await h.cleanUp()
        }
    }

    /// Quitting ends the run and waits for it: nothing is left to hear it.
    @Test @MainActor func aQuitEndsTheRunsUnderWay() async throws {
        let h = try FleetHarness()
        let ended = Mutex(false)
        let service = RecipeService(dataDirectory: "/data/Ravine", run: { _ in
            try? await Task.sleep(for: .seconds(60))
            ended.withLock { $0 = Task.isCancelled }
            return RavineCommandOutput(status: 15, text: "")
        })
        h.fleet.makeFromRecipe(RecipeSetupRun(), computer: "web", mode: .limited, recipe: "dev", host: .local, service: service)
        await QuitWork.leaveEngine(store: h.fleet.local, fleet: h.fleet)
        #expect(ended.withLock { $0 })
        await h.cleanUp()
    }

    /// A run that is cancelled asks the program to end, and gives what it printed until then.
    @Test func aCancelledRunEndsTheProgram() async throws {
        let command = RavineCommand(executable: "/bin/sh", environment: [:])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let going = folder.appendingPathComponent("going").path
        // Its own `sleep` ends with it: the pipe would stay open for as long as that has it.
        let script = "trap 'echo cleaned up; kill $!; exit 7' TERM; echo building; sleep 60 & : > '\(going)'; wait"
        let run = Task { await command.run(["-c", script]) }
        for _ in 0..<5_000 where !FileManager.default.fileExists(atPath: going) { try await Task.sleep(for: .milliseconds(1)) }
        run.cancel()
        #expect(await run.value == RavineCommandOutput(status: 7, text: "building\ncleaned up\n"))
        // One cancelled before it began starts nothing.
        let never = Task { () -> RavineCommandOutput in
            while !Task.isCancelled { await Task.yield() }
            return await command.run(["-c", "echo ran"])
        }
        never.cancel()
        #expect(await never.value.status == -1)
    }

    @Test @MainActor func withNoRavineToRunNothingIsStartedAndTheDialogSaysSo() {
        let run = RecipeSetupRun()
        run.start(computer: "web", mode: .limited, recipe: "dev", host: .local, service: RecipeService(dataDirectory: "/d", run: nil))
        #expect(run.phase == .failed(RecipeSetupRun.unavailableText))
        #expect(!run.isRunning)
    }

    @Test func theCommandRunsOffTheMainThreadAndGivesBothOutputsAndTheExitCode() async {
        let command = RavineCommand(executable: "/bin/sh", environment: ["PATH": "/usr/bin:/bin", "RAVINE_TEST_WORD": "kept"])
        let output = await command.run(["-c", "echo out; echo \"err $RAVINE_TEST_WORD\" >&2; exit 7"])
        #expect(output.status == 7)
        #expect(output.text.contains("out\n"))
        #expect(output.text.contains("err kept\n"))
        let missing = await RavineCommand(executable: "/nonexistent/ravine", environment: [:]).run([])
        #expect(missing.status == -1)
        #expect(missing.text == "The ravine command could not be started.")
    }
}
