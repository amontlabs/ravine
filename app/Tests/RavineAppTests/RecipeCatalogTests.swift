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
        claude-code = "latest"
        codex = "github:openai/codex"
        git = "latest"
        nodejs_26 = "latest"
        ripgrep = "latest"

        [computer]
        cpus = 4
        memory = "8192M"
        disk = "20480M"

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
              "rev": "0123456789abcdef0123456789abcdef01234567",
              "nar_hash": "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
            }
          ],
          "packages": [
            {
              "name": "claude-code",
              "origin": "nixpkgs",
              "asks": "latest",
              "version": "2.1.337",
              "nixpkgs": "a",
              "licence": "unfree",
              "arm64": {
                "prebuilt": false,
                "downloads": ["https://downloads.claude.ai/claude-code-releases/2.1.337/linux-arm64/claude.zst"]
              },
              "x86_64": {
                "prebuilt": false,
                "downloads": ["https://downloads.claude.ai/claude-code-releases/2.1.337/linux-x64/claude.zst"]
              }
            },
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
                "hosts": ["github.com", "release-assets.githubusercontent.com"]
              },
              "x86_64": {
                "url": "https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-x86_64-unknown-linux-musl.tar.gz",
                "sha256": "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1",
                "hosts": ["github.com", "release-assets.githubusercontent.com"]
              }
            },
            {
              "name": "git",
              "origin": "nixpkgs",
              "asks": "latest",
              "version": "2.49.0",
              "nixpkgs": "a",
              "licence": "free",
              "arm64": { "prebuilt": true },
              "x86_64": { "prebuilt": true }
            },
            {
              "name": "nodejs_26",
              "origin": "nixpkgs",
              "asks": "latest",
              "version": "26.14.0",
              "nixpkgs": "a",
              "licence": "free",
              "arm64": { "prebuilt": true },
              "x86_64": { "prebuilt": true }
            },
            {
              "name": "ripgrep",
              "origin": "nixpkgs",
              "asks": "latest",
              "version": "14.1.1",
              "nixpkgs": "a",
              "licence": "free",
              "arm64": { "prebuilt": true },
              "x86_64": { "prebuilt": true }
            }
          ],
          "recipe_sha256": "b958f07e52fbc5e66f622b70bc20723dfb77ae2911ee0f7e92ab5d8b60a1d2e5",
          "content_hash": "235d8066d217469b8a2b294279eefd1d1537bf1c4672f36f1b9c7d149d19d315"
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
          "content_hash": "637b2114c4f10e904b610cde40f64167b68b9dfe0899c29cf2346777c2db3c92"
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

        /// Writes the folder `name` of the registry, with whichever of its two files are given.
        func register(_ name: String, recipe: String?, lock: String?) throws {
            let folder = (path as NSString).appendingPathComponent("recipes/definitions/\(name)")
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            if let recipe { try recipe.write(toFile: (folder as NSString).appendingPathComponent("recipe.toml"), atomically: true, encoding: .utf8) }
            if let lock { try lock.write(toFile: (folder as NSString).appendingPathComponent("lock.json"), atomically: true, encoding: .utf8) }
        }
    }

    // MARK: Loading

    @Test func theCatalogListsTheRecipesRavineRegisteredByNameWithWhatTheirFilesSay() throws {
        let data = try DataDirectory()
        try data.register("dev", recipe: Self.devRecipe, lock: Self.devLock)
        try data.register("bare", recipe: Self.bareRecipe, lock: Self.bareLock)
        let catalog = RecipeCatalog(dataDirectory: data.path)

        let recipes = catalog.recipes()
        #expect(recipes.map(\.name) == ["bare", "dev"])
        let dev = try #require(recipes.last)
        #expect(dev.system == "ubuntu-26.04")
        #expect(dev.packages == [
            RecipeItem(name: "claude-code", version: "2.1.337", origin: "nixpkgs", isUnfree: true),
            RecipeItem(name: "codex", version: "0.177.4", origin: "github", isUnfree: false),
            RecipeItem(name: "git", version: "2.49.0", origin: "nixpkgs", isUnfree: false),
            RecipeItem(name: "nodejs_26", version: "26.14.0", origin: "nixpkgs", isUnfree: false),
            RecipeItem(name: "ripgrep", version: "14.1.1", origin: "nixpkgs", isUnfree: false),
        ])
        #expect(dev.allowedHosts == ["api.anthropic.com", "github.com"])
        #expect(dev.requiredSecrets == ["GITHUB_TOKEN"])
        #expect(dev.contentHash == "235d8066d217469b8a2b294279eefd1d1537bf1c4672f36f1b9c7d149d19d315")
        #expect(dev.nixVersion == "2.31.3")
        #expect(dev.nixpkgsRev == "0123456789abcdef0123456789abcdef01234567")

        // The recipe that adds nothing is a recipe too, with nothing to allow or attach.
        let bare = try #require(recipes.first)
        #expect(bare.packages.isEmpty && bare.allowedHosts.isEmpty && bare.requiredSecrets.isEmpty)
        #expect(catalog.entry(named: "dev") == dev)
        #expect(catalog.entry(named: "missing") == nil)
    }

    @Test func aDataDirectoryWithNoRecipeGivesNoneAndWhatIsNoRecipeIsLeftOut() throws {
        let data = try DataDirectory()
        // Nothing was ever registered: no folder at all.
        #expect(RecipeCatalog(dataDirectory: data.path).recipes().isEmpty)

        try data.register("dev", recipe: Self.devRecipe, lock: Self.devLock)
        // What `ravine` leaves beside the recipes: its lock, and a folder it is still writing.
        let definitions = (data.path as NSString).appendingPathComponent("recipes/definitions")
        #expect(FileManager.default.createFile(atPath: (definitions as NSString).appendingPathComponent(".lock"), contents: Data()))
        try data.register(".new-4f2a", recipe: Self.devRecipe, lock: Self.devLock)
        // A name no recipe is registered under, a recipe with no lock, a lock with no recipe,
        // a lock that is no JSON, and a recipe whose list of hosts is no list.
        try data.register("Dev_Box", recipe: Self.devRecipe, lock: Self.devLock)
        try data.register("no-lock", recipe: Self.devRecipe, lock: nil)
        try data.register("no-recipe", recipe: nil, lock: Self.devLock)
        try data.register("bad-lock", recipe: Self.devRecipe, lock: "{ not json")
        try data.register("old-v1", recipe: Self.bareRecipe, lock: Self.legacyV1Lock)
        try data.register("bad-list", recipe: "system = \"ubuntu-26.04\"\n\n[rules]\nallow = \"github.com\"\n", lock: Self.bareLock)

        #expect(RecipeCatalog(dataDirectory: data.path).recipes().map(\.name) == ["dev"])
        #expect(RecipeCatalog(dataDirectory: data.path).entry(named: "../definitions/dev") == nil)
        // Of those, the one an earlier Ravine registered is no damaged one.
        #expect(RecipeCatalog(dataDirectory: data.path).recipesOfEarlierRavine() == ["old-v1"])
        try data.register("newer", recipe: Self.bareRecipe, lock: #"{"lock_version": 3}"#)
        #expect(RecipeCatalog(dataDirectory: data.path).recipesOfEarlierRavine() == ["old-v1"])
    }

    @Test func aNameIsARecipesOnlyAsRavineRegistersOne() {
        for name in ["dev", "a", "node-22", "0day", String(repeating: "a", count: 63)] {
            #expect(RecipeCatalog.validName(name), "\(name)")
        }
        for name in ["", "-dev", "Dev", "dev_box", "dev.toml", ".lock", "a/b", "..", "dév", String(repeating: "a", count: 64)] {
            #expect(!RecipeCatalog.validName(name), "\(name)")
        }
    }

    // MARK: What the dialog shows of the recipe picked

    @Test func aRecipePickedShowsItsSystemPackagesAllowedHostsAndSecretsALineEach() throws {
        let dev = try #require(RecipeCatalog.entry(name: "dev", recipe: Self.devRecipe, lock: Data(Self.devLock.utf8)))
        #expect(dev.summary.map(\.kind) == RecipeSummaryRow.Kind.allCases)
        #expect(dev.summary.map(\.title) == ["System", "Packages", "Allowed hosts", "Secrets needed"])
        #expect(dev.summary.map(\.text) == [
            "ubuntu-26.04",
            "claude-code 2.1.337, codex 0.177.4, git 2.49.0, nodejs_26 26.14.0, ripgrep 14.1.1",
            "api.anthropic.com, github.com",
            "GITHUB_TOKEN",
        ])

        // What a recipe leaves out is said, never left blank.
        let bare = try #require(RecipeCatalog.entry(name: "bare", recipe: Self.bareRecipe, lock: Data(Self.bareLock.utf8)))
        #expect(bare.summary.map(\.text) == ["ubuntu-26.04", "None", "None", "None"])
    }

    @Test func aComputerStartsBlankOrFromARecipe() {
        #expect(ComputerSource.blankTitle == "Blank Ubuntu")
        #expect(ComputerSource.blank.recipeName == nil)
        #expect(ComputerSource.recipe("dev").recipeName == "dev")
        #expect(ComputerSource.recipe("dev") != ComputerSource.recipe("bare"))
    }

    @Test func theListsOfARecipeAreReadAsRavineWritesThemAndAsAPersonMay() {
        // As `ravine` writes them.
        #expect(RecipeText.strings(in: Self.devRecipe, section: "rules", key: "allow") == ["api.anthropic.com", "github.com"])
        #expect(RecipeText.strings(in: Self.devRecipe, section: "secrets", key: "require") == ["GITHUB_TOKEN"])
        // No such list: none, which is not a failure.
        #expect(RecipeText.strings(in: Self.bareRecipe, section: "rules", key: "allow") == [])
        #expect(RecipeText.strings(in: Self.devRecipe, section: "rules", key: "deny") == [])

        // As a person may write one: over several lines, with comments, either quote, a quoted
        // key and a comma after the last.
        let written = """
            system = "ubuntu-26.04"   # the base

            [rules]   # what it may reach
            "allow" = [
              "api.anthropic.com",  # the model
              'github.com',
              "example.com#frag",
            ]

            [secrets]
            require=['A','B']
            """
        #expect(RecipeText.strings(in: written, section: "rules", key: "allow") == ["api.anthropic.com", "github.com", "example.com#frag"])
        #expect(RecipeText.strings(in: written, section: "secrets", key: "require") == ["A", "B"])
        #expect(RecipeText.strings(in: "[rules]\nallow = []\n", section: "rules", key: "allow") == [])

        // A key of that name in another section is another key.
        let elsewhere = "system = \"ubuntu-26.04\"\n\n[packages]\nallow = \"latest\"\n\n[secrets]\nallow = [\"NOT_A_HOST\"]\n"
        #expect(RecipeText.strings(in: elsewhere, section: "rules", key: "allow") == [])

        // What is no list of strings is not read as one.
        for bad in [
            "[rules]\nallow = \"github.com\"\n",
            "[rules]\nallow = [\"github.com\"\n",
            "[rules]\nallow = [github.com]\n",
            "[rules]\nallow = [\"a\" \"b\"]\n",
            "[rules]\nallow = [,\"a\"]\n",
            "[rules]\nallow = [\"a]\n",
            "[rules\nallow = [\"a\"]\n",
        ] {
            #expect(RecipeText.strings(in: bad, section: "rules", key: "allow") == nil, "\(bad)")
        }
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

    /// `ravine` takes a recipe whose lines end in CRLF: what it allows and needs is shown all the same. Nor is
    /// a comment read as the recipe, whatever follows its `#`.
    @Test func aRecipeOfAnyLineEndShowsWhatItAllowsAndNeeds() throws {
        func hosts(_ recipe: String) -> [String]? {
            RecipeCatalog.entry(name: "dev", recipe: recipe, lock: Data(Self.devLock.utf8))?.allowedHosts
        }
        let plain = try #require(RecipeCatalog.entry(name: "dev", recipe: Self.devRecipe, lock: Data(Self.devLock.utf8)))
        #expect(!plain.allowedHosts.isEmpty && !plain.requiredSecrets.isEmpty)
        let crlf = Self.devRecipe.replacingOccurrences(of: "\n", with: "\r\n")
        #expect(RecipeCatalog.entry(name: "dev", recipe: crlf, lock: Data(Self.devLock.utf8)) == plain)
        #expect(hosts("[rules]\nallow = [ #\u{301} \"none.example\"]\n  \"a.example\",\n]\n") == ["a.example"])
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
