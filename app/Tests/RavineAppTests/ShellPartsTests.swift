import AppKit
import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// Small rules of the shell's panels: the copy they fill, what they fall back to when what was
// picked is gone, and what they say of a read that failed.

@MainActor
private final class ShellPartsFleetFixture {
    let harness: PresenterHarness
    let folder: URL
    let registry: HostRegistry
    let fleet: FleetStore

    var backend: TestPresenterBackend { harness.backend }
    var bridge: PresenterBridge { harness.bridge }
    var window: WindowState { fleet.selectedWindow }

    init(remotes: [String] = []) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-shellparts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        registry = HostRegistry(dataDirectory: folder.path)
        for name in remotes {
            try registry.add(HostEntry(name: name, sshTarget: name), nowNs: 1)
        }
        harness = try PresenterHarness(hosts: [.local] + remotes.map(HostID.remote))
        let noCliLink: FleetStore.CliLinkReader = {
            LocalCliLinkState(status: .absent, linkPath: "/opt/homebrew/bin/ravine", targetPath: nil, dirOnPath: false)
        }
        fleet = FleetStore(
            bridge: harness.bridge,
            registry: registry,
            userSshConfig: folder.appendingPathComponent("user_ssh_config").path,
            defaults: nil,
            cliLinkReader: noCliLink)
    }

    func model(_ shell: ShellState = ShellState()) -> ShellModel {
        ShellModel(fleet: fleet, shell: shell)
    }

    func stageProjection(
        _ projection: JSONValue,
        on host: HostID = .local,
        phase: PresenterHost.Phase = .live
    ) {
        harness.stageProjection(projection, on: host, phase: phase)
        fleet.sync()
    }

    func cleanUp() async {
        await harness.close()
        try? FileManager.default.removeItem(at: folder)
    }
}

/// The answers of a row, under rows that come and go above it.
@MainActor private final class PushedRow {
    let answer = OpticalButton("Answer"), controls: StandingControls, hosted: HostedView
    private let column = Stack.column(spacing: 0)
    private let above = Pane()

    init(_ press: @escaping @MainActor () -> Void) {
        controls = StandingControls([answer])
        answer.onPress = press
        above.fix(height: 40)
        above.isHidden = true
        column.addArrangedSubview(above)
        column.addArrangedSubview(controls)
        hosted = HostedView(column, width: 120, height: 160, fills: false)
    }

    var isPushed: Bool {
        get { !above.isHidden }
        set {
            above.isHidden = !newValue
            hosted.draw()
        }
    }
    var isDim: Bool { controls.alphaValue < 1 }
}

@Suite(.serialized) @MainActor struct ShellPartsTests {
    let devbox = HostID.remote("devbox")

    @Test func aValueWithAPlaceInItIsWrittenAsItIs() {
        for _ in 0..<50 {
            #expect(CopyTemplate.fill("{a} on {b}", ["a": "{b}", "b": "{a}"]) == "{b} on {a}")
        }
        #expect(CopyTemplate.fill("{port} is {name} ({port})", ["port": "11434", "name": "ollama"]) == "11434 is ollama (11434)")
        #expect(CopyTemplate.fill("{unknown} { {a", ["a": "x"]) == "{unknown} { {a")
        #expect(CopyTemplate.fill("{{a}}", ["a": "x"]) == "{x}")
        #expect(CopyTemplate.fill("", ["a": "x"]) == "")
    }

    /// A link the person moves to is pushed down by a held request that takes its place, and a list
    /// that drops its oldest link moves every row up: neither row takes the click already on its way.
    @Test func aRowThatAppearedOrMovedTakesNoClickUntilItStoodStill() {
        let start = ContinuousClock.now
        func at(_ ms: Int) -> ContinuousClock.Instant { start + .milliseconds(ms) }
        var link = RowStanding(now: start)
        link.drawn(at: 100, now: at(0))
        #expect(!link.takesClicks(now: at(699)) && link.takesClicks(now: at(700)))
        // Drawn again where it is: nothing changed for the person.
        link.drawn(at: 100.2, now: at(900))
        #expect(link.takesClicks(now: at(900)))

        // The held request appears in its place at 1,000 ms, and the link is a row lower.
        var held = RowStanding(now: at(1_000))
        held.drawn(at: 100, now: at(1_000))
        link.drawn(at: 140, now: at(1_000))
        #expect(!held.takesClicks(now: at(1_300)) && !link.takesClicks(now: at(1_300)))
        #expect(held.takesClicks(now: at(1_700)) && link.takesClicks(now: at(1_700)))

        // While it moves without a stop, it takes none.
        for step in 0..<20 { link.drawn(at: step.isMultiple(of: 2) ? 144 : 148, now: at(2_000 + step * 100)) }
        #expect(!link.takesClicks(now: at(3_900 + 699)) && link.takesClicks(now: at(3_900 + 700)))
    }

    /// The answers on screen, as a person sees them: dim while their row is new, or was just pushed
    /// down, and plain once it has stood still. Dim, they let no click through.
    @Test func theAnswersOfARowDimUntilItStoodStill() async throws {
        let row = PushedRow {}
        defer { row.hosted.close() }
        #expect(row.isDim)
        try await waitUntil("plain") { !row.isDim }
        row.isPushed = true
        #expect(row.isDim)
        try await waitUntil("plain again") { !row.isDim }
        // Drawn again where it is: nothing changed for the person.
        row.hosted.draw()
        #expect(!row.isDim)
    }

    /// A click on a row that is new, or was just moved, answers nothing; once it stood still, it answers.
    @Test func aClickOnARowThatMovedAnswersNothingUntilItStoodStill() async throws {
        var answers = 0
        let row = PushedRow { answers += 1 }
        defer { row.hosted.close() }
        // On a busy Mac the wait may pass before the click: the row then moves again.
        var clickedWhileDim = false
        for turn in 0..<20 where !clickedWhileDim {
            row.isPushed = turn.isMultiple(of: 2)
            #expect(row.isDim)
            answers = 0
            try row.hosted.click(try #require(row.hosted.middle(ofButton: "Answer")))
            clickedWhileDim = row.isDim
        }
        #expect(clickedWhileDim && answers == 0, "a click while dim answers nothing")
        try await waitUntil("plain") { !row.isDim }
        answers = 0
        try row.hosted.click(try #require(row.hosted.middle(ofButton: "Answer")))
        #expect(answers == 1)
    }

    /// The hosts of a secret, one of them as long as a bucket's: its chip stays inside the dock, with the
    /// x that takes it out, and a short one is as wide as its host.
    @Test func aLongHostKeepsItsRemoveButtonInTheDock() throws {
        func pill(_ host: String, in room: CGFloat) throws -> (width: CGFloat, remove: CGRect) {
            let pill = OpticalPill(host, removeLabel: "Remove") {}
            let hosted = HostedView(Stack.row([pill]), width: room, height: 40, fills: false)
            defer { hosted.close() }
            return (pill.frame.width, try #require(hosted.frame(ofButton: "Remove")))
        }
        let long = "my-company-build-artifacts.s3.dualstack.eu-west-1.amazonaws.com"
        #expect(try pill(long, in: 1_000).width > 300)
        let cut = try pill(long, in: 230)
        #expect(cut.width <= 230 && cut.remove.maxX <= 230 && cut.remove.width == 14)
        #expect(try pill("api.github.com", in: 230).width == pill("api.github.com", in: 1_000).width)
    }

    /// The dialog that sets a computer up, over an engine and what is registered on this Mac.
    private func newComputer(_ model: ShellModel, _ catalog: RecipeCatalog, height: CGFloat = 720) -> (panel: NewComputerPanel, hosted: HostedView) {
        let panel = NewComputerPanel(model, recipes: RecipeService(dataDirectory: "/nowhere", run: nil), catalog: catalog)
        return (panel, HostedView(panel, width: NewComputerPanel.width, height: height, fills: false))
    }

    private func recipe(hosts: Int) -> RecipeEntry {
        RecipeEntry(
            name: "dev", system: "ubuntu-24.04", packages: [], allowedHosts: (0..<hosts).map { "packages-\($0).example.com" }, requiredSecrets: [])
    }

    /// Servers of like names: each is read whole before one is picked.
    @Test func newComputerNamesEachServerWhole() async throws {
        let names = ["prod-eu-1", "prod-eu-2", "prod-us-1", "production-eu-west-1-blue", "production-eu-west-1-green"]
        let f = try ShellPartsFleetFixture(remotes: names)
        f.stageProjection(PresenterTestWire.projection(), on: .local)
        for (i, name) in names.enumerated() {
            f.stageProjection(PresenterTestWire.projection(history: PresenterTestWire.historyHex(UInt64(i + 2))), on: .remote(name))
        }
        let (panel, hosted) = newComputer(f.model(), RecipeCatalog(recipes: [], earlierRavine: []))
        #expect(await hosted.settle { panel.hosts.superview != nil })
        #expect(hosted.press("Server"))
        let menu = try #require(panel.hosts.opened)
        #expect(menu.items.map(\.title) == ["This Mac"] + names)
        let shown = hosted.views(OpticalLabel.self).filter { $0.isDescendant(of: menu) }
        for name in names {
            let label = try #require(shown.first { $0.text == name })
            #expect(label.frame.width >= label.intrinsicContentSize.width, "\(name) is cut")
        }
        hosted.close()
        await f.cleanUp()
    }

    /// A menu of 45 secrets is no higher than one of twelve, so that every row can be reached, and as wide as
    /// its longest row.
    @Test func aLongMenuScrolls() throws {
        func size(_ n: Int, title: String = "secret") throws -> CGSize {
            let anchor = OpticalButton("Secrets"), hosted = HostedView(anchor, width: 900, height: 900, fills: false)
            defer { hosted.close() }
            let menu = try #require(MenuSurface.open(
                (0..<n).map { .init(id: "\($0)", title: "\(title)-\($0)") }, from: anchor, label: "Secrets"))
            hosted.draw()
            let scroll = try #require(hosted.views(NSScrollView.self).first { $0.isDescendant(of: menu) })
            return try #require(scroll.superview).frame.size
        }
        let twelve = try size(12)
        #expect(try size(3).height < twelve.height && size(45).height == twelve.height)
        #expect(try size(3, title: String(repeating: "long", count: 20)).width > 400)
    }

    /// A recipe shows every host it allows, as the computer made from it allows them all. However long that
    /// is, what the dialog says of a try and its buttons stay in view under the form, which scrolls.
    @Test func aLongRecipeIsReadWholeAndLeavesTheButtonsInView() async throws {
        let f = try ShellPartsFleetFixture()
        f.stageProjection(PresenterTestWire.projection(), on: .local)
        let limit: CGFloat = 570
        for hosts in [5, 15, 64] {
            let (panel, hosted) = newComputer(f.model(), RecipeCatalog(recipes: [recipe(hosts: hosts)], earlierRavine: []), height: limit)
            panel.draft.source = .recipe("dev")
            panel.draft.name = "web"
            #expect(await hosted.settle { hosted.reads("packages-0.example.com") && panel.create.isEnabled })
            for host in 0..<hosts { #expect(hosted.reads("packages-\(host).example.com"), "host \(host) of \(hosts)") }
            let form = try #require(hosted.views(OpticalScroll.self).first)
            func isReachable() -> Bool {
                let whole = form.documentView?.frame.height ?? 0
                return form.frame.height == whole || form.frame.height < whole && form.frame.height > 100
            }
            #expect(isReachable() && (hosts < 64 || form.frame.height < (form.documentView?.frame.height ?? 0)), "\(hosts) hosts")
            let quiet = try #require(hosted.frame(ofButton: "Set up"))
            #expect(quiet.maxY <= limit)

            // This build of the test has no `ravine` to run: the dialog says so.
            #expect(hosted.press("Set up"))
            #expect(await hosted.settle { hosted.reads(RecipeSetupRun.unavailableText) })
            let said = try #require(hosted.views(OpticalLabel.self).first { $0.text == RecipeSetupRun.unavailableText })
            let words = said.convert(said.bounds, to: panel), buttons = try #require(hosted.frame(ofButton: "Set up"))
            #expect(words.height > 0 && words.minY >= form.frame.maxY && words.maxY <= buttons.minY && buttons.maxY <= limit, "\(hosts) hosts")
            #expect(isReachable())
            hosted.close()
        }
        // In the window of the app too, which it does not make larger.
        let shell = ShellState(), model = f.model(shell), window = NSWindow(), size = NSSize(width: 960, height: 620)
        let controller = MainWindowController(model, slots: ShellSlots(
            overview: { NSView() }, workspace: { _ in NSView() }, dock: { _, _ in nil },
            panel: { _ in
                let panel = NewComputerPanel(
                    model, recipes: RecipeService(dataDirectory: "/nowhere", run: nil),
                    catalog: RecipeCatalog(recipes: [self.recipe(hosts: 64)], earlierRavine: []))
                panel.draft.source = .recipe("dev")
                return OverlayPanel(view: panel, title: "New computer", id: "new", width: NewComputerPanel.width)
            }, receipt: { _, _ in false }), window: window, autosaveName: nil)
        window.setFrame(NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size), display: false)
        controller.fill(window)
        shell.open(.newComputer)
        try await waitUntil("the dialog") {
            window.layoutIfNeeded()
            return controller.root?.overlay.plate != nil
        }
        for _ in 0..<5 { window.layoutIfNeeded() }
        let plate = try #require(controller.root?.overlay.plate)
        #expect(window.frame.size == size && plate.frame.height <= 0.75 * size.height, "\(window.frame), \(plate.frame)")
        window.close()
        // One that fits is as high as it is, with its buttons right under the form.
        let (panel, hosted) = newComputer(f.model(), RecipeCatalog(recipes: [], earlierRavine: []), height: 2_000)
        await hosted.settle(for: 2)
        let form = try #require(hosted.views(OpticalScroll.self).first)
        #expect(form.frame.height == form.documentView?.frame.height && panel.frame.height < 600)
        hosted.close()
        await f.cleanUp()
    }

    /// A recipe an earlier Ravine registered is named in New computer with how to get it back, also when it
    /// is the only one. It cannot be picked.
    @Test func aRecipeOfAnEarlierRavineIsShownAndNotOffered() async throws {
        let data = try RecipeCatalogTests.DataDirectory()
        try data.register("dev", recipe: RecipeCatalogTests.bareRecipe, lock: RecipeCatalogTests.legacyV1Lock)
        let f = try ShellPartsFleetFixture()
        f.stageProjection(PresenterTestWire.projection(), on: .local)
        let panel = NewComputerPanel(f.model(), recipes: RecipeService(dataDirectory: data.path, run: nil))
        let hosted = HostedView(panel, width: NewComputerPanel.width, height: 720, fills: false)
        #expect(await hosted.settle {
            hosted.reads("dev was registered by an earlier Ravine. Its text is kept: run ravine recipe list in Terminal to see how to register it again.")
        })
        #expect(hosted.press("Starts from"))
        let menu = try #require(panel.source.opened)
        #expect(menu.items.map(\.title) == [ComputerSource.blankTitle, "dev"] && menu.items.map(\.isEnabled) == [true, false])
        // Neither a press nor the keyboard picks it.
        let row = try #require(hosted.views(Pressable.self).first { $0.isDescendant(of: menu) && $0.accessibilityLabel()?.hasPrefix("dev") == true })
        #expect(!row.accessibilityPerformPress() && panel.draft.source == .blank)
        hosted.close()
        await f.cleanUp()
    }

    /// The name and the mode were sent with the setup: neither can be changed while a recipe is built or
    /// a folder copied in, when the computer that opens would not have them.
    @Test func newComputerKeepsWhatItSentUntilItIsMade() {
        #expect(!NewComputerPanel.isTaken(sending: false, copyingIn: false, fromRecipe: false))
        #expect(NewComputerPanel.isTaken(sending: true, copyingIn: false, fromRecipe: false))
        #expect(NewComputerPanel.isTaken(sending: false, copyingIn: true, fromRecipe: false))
        #expect(NewComputerPanel.isTaken(sending: false, copyingIn: false, fromRecipe: true))
    }

    /// A double click on the x of a host: the first click takes its row away, the next row moves up
    /// under the pointer, and the second click takes nothing from it.
    @Test func theSecondClickOfADoubleClickGoesToNoOtherButton() {
        let first = UUID(), next = UUID()
        var series = ClickSeries()
        func click(_ owner: UUID, _ count: Int, at time: TimeInterval) -> Bool {
            series.takes(count: count, at: time, interval: 1, by: owner)
        }
        #expect(click(first, 1, at: 10) && !click(next, 2, at: 10.2))
        #expect(!click(next, 3, at: 10.4), "a third click of the same series")
        // The person then clicks it on purpose.
        #expect(click(next, 1, at: 11.5))
        // One button takes every click of a series on itself.
        #expect(click(first, 1, at: 20) && click(first, 2, at: 20.2) && click(first, 3, at: 20.4))
        // Two buttons one after the other, each with a click of its own.
        #expect(click(first, 1, at: 30) && click(next, 1, at: 30.3))
        // A series whose first click no button took, as the one that brought the window forward.
        #expect(click(first, 1, at: 40) && click(next, 2, at: 45))
        // The same event looked at again, as when VoiceOver presses a button after a click.
        #expect(click(first, 2, at: 50) && click(next, 2, at: 50))
    }

    @Test func theHostHighlightedInTheBoundaryIsTheOneItLists() {
        let shell = ShellState()
        for host in ["api.example.com:443", "api.example.com", "2001:db8::1", "::1", "x:", ""] {
            shell.openBoundary(for: 7, highlightingHost: host)
            #expect(shell.highlightedBoundaryHost(for: 7) == BoundarySeenHost.bare(host), "\(host)")
        }
    }

    @Test func jumpToSaysWhenCheckpointsCouldNotBeRead() async throws {
        let f = try ShellPartsFleetFixture()
        f.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "worker")]
        ), on: .local)
        f.backend.stageCheckpoints([], computer: 1, isShown: true, code: .recordBehind)
        f.harness.sync()
        #expect((try? f.bridge.kept(.checkpoints(computer: 1)).error) != nil)
        #expect(JumpToPalette.noOwner(of: 9, in: f.bridge) == "checkpoints could not be read")

        f.backend.stageCheckpoints([PresenterTestWire.checkpointRow(id: 1)], computer: 1, isShown: true)
        f.harness.sync()
        #expect((try? f.bridge.kept(.checkpoints(computer: 1)).value?.count) == 1)
        #expect(JumpToPalette.noOwner(of: 9, in: f.bridge) == "no checkpoint #9")
        await f.cleanUp()
    }

    /// Programs choose how many requests wait: their strip takes no more of the window than its share, and
    /// what was unfolded can be folded back.
    @Test func theStripOfWhatWaitsLeavesTheScreenUnderIt() async throws {
        let f = try ShellPartsFleetFixture()
        var asks: [JSONValue] = []
        for c: UInt64 in [1, 2] {
            for n in 1...5 {
                asks.append(PresenterTestWire.askLine(
                    computer: c, line: UInt32(n), host: String(repeating: "h", count: n) + ".example"))
            }
        }
        f.stageProjection(PresenterTestWire.projection(
            computers: [
                PresenterTestWire.computerRow(id: 1, name: "web", state: .running, networkMode: .limited),
                PresenterTestWire.computerRow(id: 2, name: "api", state: .running, networkMode: .limited),
            ],
            askLines: asks
        ), on: .local)
        #expect(f.bridge.projection?.askLines.count == 10)
        let strip = WaitingStrip(f.model()), hosted = HostedView(strip, width: 900, height: 2_000, fills: false)
        await hosted.settle { hosted.reads("7 more waiting") }
        func height(inAWindowOf window: CGFloat) -> CGFloat {
            strip.windowHeight = window
            hosted.draw()
            return strip.frame.height
        }
        let whole = height(inAWindowOf: 3_000), moreRow: CGFloat = 40
        #expect(whole > 120 + moreRow, "three rows and the one that says how many more")
        #expect(height(inAWindowOf: 360) <= 120 + moreRow)
        #expect(hosted.press("7 more waiting"))
        await hosted.settle { hosted.reads("Show fewer") }
        #expect(height(inAWindowOf: 760) <= 253 + moreRow, "all ten, in a third of the window")
        #expect(hosted.press("Show fewer"))
        await hosted.settle { hosted.reads("7 more waiting") }
        #expect(hosted.reads("7 more waiting"))
        hosted.close()
        await f.cleanUp()
    }

    /// A program whose held requests come and go moves no sign-in link: the link of another computer stands
    /// where it was, and its answers take a click meanwhile.
    @Test func heldRequestsThatComeAndGoLeaveALinkWhereItIs() async throws {
        let f = try ShellPartsFleetFixture()
        let computers = [
            PresenterTestWire.computerRow(id: 1, name: "web", state: .running, networkMode: .limited),
            PresenterTestWire.computerRow(id: 2, name: "api", state: .running, networkMode: .limited),
        ]
        let link = PresenterTestWire.linkRow(id: 10, computer: 1)
        f.stageProjection(PresenterTestWire.projection(computers: computers, links: [link]), on: .local)
        let strip = WaitingStrip(f.model())
        strip.windowHeight = 1_200
        let hosted = HostedView(strip, width: 900, height: 700, fills: false)
        defer { hosted.close() }
        await hosted.settle { hosted.middle(ofButton: "Open in browser") != nil }
        let place = try #require(hosted.middle(ofButton: "Open in browser"))

        // Each request is a new one, gone a moment later: for longer than a row waits to take clicks.
        var moved: [CGFloat] = []
        let began = ContinuousClock.now
        var n = 0
        while n < 6 || began.duration(to: .now) < RowStanding.wait * 3 {
            n += 1
            let path = "/" + String(repeating: "a", count: n)
            f.stageProjection(PresenterTestWire.projection(
                seq: UInt64(n * 2),
                computers: computers,
                links: [link],
                askLines: [PresenterTestWire.askLine(computer: 2, line: UInt32(n), host: "example.com", path: path)]
            ), on: .local)
            await hosted.settle { hosted.reads("GET \(path)") }
            #expect(hosted.reads("GET \(path)"), "the request is listed beside the link")
            if let y = hosted.middle(ofButton: "Open in browser")?.y, abs(y - place.y) >= 0.5 { moved.append(y - place.y) }
            f.stageProjection(PresenterTestWire.projection(
                seq: UInt64(n * 2 + 1),
                computers: computers,
                links: [link]
            ), on: .local)
            await hosted.settle(for: 5)
        }
        #expect(moved.isEmpty, "the link moved by \(moved)")

        // One more has just come: the answers of the link take a click at once.
        f.backend.clearRecordedActions()
        f.stageProjection(PresenterTestWire.projection(
            seq: 999,
            computers: computers,
            links: [link],
            askLines: [PresenterTestWire.askLine(computer: 2, line: 99, host: "example.com", path: "/last")]
        ), on: .local)
        await hosted.settle { hosted.reads("GET /last") }
        try hosted.click(try #require(hosted.middle(ofButton: "Open in browser")))
        #expect(f.backend.recordedActions.contains { $0.kind == "call" })
        await f.cleanUp()
    }

    /// A server that is off is named, and nobody is told to start this Mac's engine for it.
    @Test func aServerOutOfReachIsNamed() {
        let unreachable = RavineError.failed(.engineUnreachable, message: "")
        for error in [nil, unreachable] {
            #expect(EngineWait.of(error, on: .remote("devbox")) == .outOfReach("devbox"))
            #expect(EngineWait.of(error, on: .local) == .notRunning)
        }
        #expect(EngineWait.of(.stillStarting, on: .local) == .starting)
        let other = RavineError.failed(.logDamaged, message: "")
        #expect(EngineWait.of(other, on: .remote("devbox")) == .failed(other.userMessage))
    }

    /// What Jump to lists and picks for what is typed in the live workspace of `web`.
    @Test func jumpToPicksWhatIsTyped() {
        func row(_ title: String, _ section: JumpItem.Section, _ detail: String? = nil) -> JumpItem {
            JumpItem(id: title, title: title, section: section, detail: detail) {}
        }
        let names = ["web", "api", "test", "cli", "repo", "ci", "dev", "server", "new-box"]
        let rows = ["Overview", "Diff", "Network", "Traffic", "Receipt of the latest checkpoint", "Servers", "Add server"].map { row($0, .goTo) }
            + names.map { row($0, .computers, "running · limited") }
            + [("#12", "web · 14:02"), ("#7 · test suite green", "web · 13:40"), ("#3 · init", "web · 12:00")].map { row($0.0, .checkpoints, $0.1) }
            + ["Take checkpoint", "Pause", "New computer"].map { row($0, .actions) }
        func listed(_ query: String, receipt: JumpItem? = nil) -> [String] {
            JumpToPalette.matching(JumpToPalette.needle(query), in: rows, receipt: receipt).map(\.id)
        }
        func opens(_ query: String, among rows: [JumpItem]) -> String? {
            JumpToPalette.picked(
                in: JumpToPalette.matching(JumpToPalette.needle(query), in: rows, receipt: nil), id: nil, query: query)
        }
        for name in names { #expect(opens(name, among: rows) == name) }
        #expect(opens("API ", among: rows) == "api")
        // Checkpoints are listed beside what else matches, and one named so is opened.
        #expect(listed("web") == ["web", "#12", "#7 · test suite green", "#3 · init"])
        #expect(opens("init", among: rows) == "#3 · init")
        #expect(opens("test", among: rows.filter { $0.id != "test" }) == "#7 · test suite green")
        // Letters in order find a row when no row has the words.
        #expect(listed("chkpt").contains("Receipt of the latest checkpoint"))
        #expect(listed("new") == ["new-box", "New computer"])
        // Return does nothing by itself while a place matches.
        #expect(opens("check", among: rows) == "Receipt of the latest checkpoint")
        #expect(opens("pause", among: rows) == "Pause")
        // Two checkpoints named are one receipt, and stand in for the list of them.
        let receipt = row("#3 → #12", .receipt)
        #expect(listed("#3 #12", receipt: receipt) == ["#3 → #12"])
    }

    /// `#1 #3` in Jump to: `last` was forked from `mid`, which took no checkpoint of its own, at the one
    /// `mid` was forked at. Only `first` lists that one.
    @Test func jumpToOpensAReceiptThroughAForkOfAFork() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        h.stageProjection(PresenterTestWire.projection(computers: [
            PresenterTestWire.computerRow(id: 1, name: "first", lastCheckpoint: 4),
            PresenterTestWire.computerRow(id: 2, name: "mid", parentComputer: 1, parentCheckpoint: 2),
            PresenterTestWire.computerRow(id: 3, name: "last", lastCheckpoint: 3, parentComputer: 2, parentCheckpoint: 2),
        ]))
        let base: Int64 = 1_764_000_000_000_000_000
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: base + 10_000_000_000, parent: nil),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: base + 20_000_000_000, parent: 1),
            PresenterTestWire.checkpointRow(id: 4, createdAtNs: base + 40_000_000_000, parent: 2),
        ], computer: 1)
        h.backend.stageCheckpoints([], computer: 2)
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 3, createdAtNs: base + 30_000_000_000, parent: 2),
        ], computer: 3)
        h.sync()

        guard case .receipt(let owner, let span)? = JumpToPalette.namedReceipt("#1 #3", in: h.bridge, window: h.window) else {
            Issue.record("\(String(describing: JumpToPalette.namedReceipt("#1 #3", in: h.bridge, window: h.window)))")
            return
        }
        #expect(owner.id == 3 && span == ReceiptSpan(from: 1, to: 3))
        // The computer it came from went on without it.
        guard case .unmade(_, let why)? = JumpToPalette.namedReceipt("#3 #4", in: h.bridge, window: h.window) else {
            Issue.record("a receipt off the way")
            return
        }
        #expect(why == "#3 is not on the way to #4")
        await h.close()
    }

    /// A checkpoint of last week and one of today both read `14:02` without their day.
    @Test func jumpToSaysTheDayOfACheckpoint() {
        let row = ReceiptWayTests.rows([1: nil])[0]
        let days: Int64 = 86_400_000_000_000
        #expect(JumpToPalette.checkpointDetail(row, of: "web", nowNs: row.createdAtNs) == "web · \(WorkbenchFormat.hourMinute(ns: row.createdAtNs))")
        #expect(JumpToPalette.checkpointDetail(row, of: "web", nowNs: row.createdAtNs + 7 * days)
            == "web · \(WorkbenchFormat.date(ns: row.createdAtNs, nowNs: row.createdAtNs)) \(WorkbenchFormat.hourMinute(ns: row.createdAtNs))")
    }

    /// The title bar, the switcher and Jump to show that a computer holds a request, as its lane and
    /// its spine do; the menu bar panel, only what can be answered now.
    @Test func everyApertureShowsAHeldRequest() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let comp = PresenterTestWire.computerRow(id: 1, name: "web", state: .running, networkMode: .limited)
        h.stageProjection(PresenterTestWire.projection(computers: [comp]))
        func summary() throws -> FleetComputerSummary { try #require(h.bridge.fleetSummary.computers.first { $0.id == 1 }) }
        #expect(try !ShellAperture.model(summary(), waiting: nil, in: h.bridge).isWaiting)

        h.stageProjection(PresenterTestWire.projection(
            seq: 2,
            computers: [comp],
            askLines: [PresenterTestWire.askLine(computer: 1, line: 1, host: "api.github.com")]
        ))
        let row = try #require(h.bridge.projection?.computer(1))
        #expect(try ShellAperture.model(summary(), waiting: nil, in: h.bridge).isWaiting)
        #expect(SpineAperture.model(bridge: h.bridge, computer: row, scope: .live).isWaiting)
        #expect(try !ShellAperture.model(summary(), waiting: 0, in: h.bridge).isWaiting, "the engine is gone")
        #expect(h.bridge.waitingByComputer == [1: 1])
        await h.close()
    }

    /// A server goes out of reach while one of its computers starts: the last state read stays shown,
    /// and no ring turns for work nobody follows. It turns again once the server answers.
    @Test func aRingTurnsOnlyWhileTheAppFollowsItsComputer() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let proj = PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "web", state: .starting, networkMode: .limited)]
        )
        h.stageProjection(proj, phase: .live)
        func rings() throws -> [Bool] {
            let summary = try #require(h.bridge.fleetSummary.computers.first { $0.id == 1 })
            let row = try #require(h.bridge.projection?.computer(1))
            return [
                ShellAperture.model(summary, waiting: nil, in: h.bridge).turns,
                SpineAperture.model(bridge: h.bridge, computer: row, scope: .live).turns,
            ]
        }
        #expect(try rings() == [true, true])
        h.stageProjection(proj, phase: .disconnected)
        #expect(h.bridge.projection?.computer(1)?.state == .starting)
        #expect(try rings() == [false, false])
        // Nor does its mark in the list of servers.
        #expect(StatusDot.Mark(.starting, isFollowed: true) == .changing(isFollowed: true))
        let dot = StatusDot(.init(.starting, isFollowed: false), label: "Starting")
        #expect(dot.layer?.sublayers?.contains { $0.animationKeys()?.isEmpty == false } == false)
        await h.close()
    }

    /// Every place that offers a checkpoint offers it in the same states: the engine takes none of a
    /// computer it lost sight of.
    @Test func aCheckpointIsOfferedOnlyWhereOneCanBeTaken() {
        #expect(ComputerState.allCases.filter(\.canCheckpoint) == [.running, .paused])
        #expect(ComputerState.allCases.filter(\.isTransitional) == [.settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring])
        for state in ComputerState.allCases {
            let offers = SpineLiveOffer(state: state, isLive: true, held: false)
            #expect(offers.checkpoint == state.canCheckpoint && offers.pause == (state == .running), "\(state)")
        }
        #expect(!SpineLiveOffer(state: .running, isLive: true, held: true).pause)
        #expect(!SpineLiveOffer(state: .running, isLive: false, held: false).checkpoint)
    }

    @Test func aNewComputerGoesToTheServerShownOnceTheOnePickedIsGone() async throws {
        let f = try ShellPartsFleetFixture(remotes: ["devbox", "mini"])
        f.fleet.select(host: devbox)
        #expect(NewComputerPanel.shownHost(picked: devbox, in: f.fleet) == devbox)
        try await f.fleet.removeHost("devbox")
        #expect(NewComputerPanel.shownHost(picked: devbox, in: f.fleet) == f.fleet.selectedHost)
        #expect(NewComputerPanel.shownHost(picked: .local, in: nil) == .local)
        await f.cleanUp()
    }

    @Test func theExtensionListMarksTheOneShownOnceTheOnePickedIsRemoved() {
        #expect(ExtensionsPanel.shownRow(selected: "b", rows: ["a", "b"]) == "b")
        #expect(ExtensionsPanel.shownRow(selected: "b", rows: ["a"]) == "a")
        #expect(ExtensionsPanel.shownRow(selected: nil, rows: ["a"]) == "a")
        #expect(ExtensionsPanel.shownRow(selected: "b", rows: []) == nil)
    }

    /// A request held by a computer that is not shown says so in the title bar and the switcher: it
    /// waits only for a time.
    @Test func aRequestHeldByAnotherComputerNeedsYou() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let computers = [
            PresenterTestWire.computerRow(id: 1, name: "shown", state: .running, networkMode: .limited),
            PresenterTestWire.computerRow(id: 2, name: "other", state: .running, networkMode: .limited),
        ]
        h.stageProjection(PresenterTestWire.projection(computers: computers))
        #expect(Switcher.othersWaiting(in: h.bridge, excluding: 1) == 0)

        h.stageProjection(PresenterTestWire.projection(
            seq: 2,
            computers: computers,
            askLines: [PresenterTestWire.askLine(computer: 2, line: 1, host: "registry.npmjs.org")]
        ))
        #expect(h.bridge.heldRequests == [2: 1])
        #expect(Switcher.othersWaiting(in: h.bridge, excluding: 1) == 1)
        #expect(Switcher.othersWaiting(in: h.bridge, excluding: 2) == 0)
        let peers = h.bridge.fleetSummary.computers
        #expect(Switcher.orderedPeers(peers, held: h.bridge.heldRequests).map(\.name) == ["other", "shown"])

        // One that needs you twice over counts once.
        h.stageProjection(PresenterTestWire.projection(
            seq: 3,
            computers: computers,
            links: [PresenterTestWire.linkRow(id: 1, computer: 2)],
            askLines: [PresenterTestWire.askLine(computer: 2, line: 1, host: "registry.npmjs.org")]
        ))
        #expect(Switcher.othersWaiting(in: h.bridge, excluding: 1) == 1)
        await h.close()
    }

    /// The row cuts a long path to the width it has: the whole request is there to read before it
    /// is allowed.
    @Test func aHeldRequestCanBeReadWhole() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let path = "/v1/" + String(repeating: "a", count: 400) + "?delete=all"
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "api", state: .running, networkMode: .limited)],
            askLines: [
                PresenterTestWire.askLine(computer: 1, line: 1, host: "api.example.com", method: "DELETE", path: path),
                PresenterTestWire.askLine(computer: 1, line: 2, host: "db.example.com", port: 5432, method: "", path: ""),
            ]
        ))
        #expect(h.bridge.heldRequests == [1: 2])
        let rows = try #require(h.bridge.projection?.askLines)
        #expect(rows.map { AskAnswers.whole($0, from: $0.host) } == ["DELETE api.example.com\(path)", "db.example.com, connection :5432"])
        await h.close()
    }

    /// Wave 1B seam: `FilePath` compares raw UTF-8 bytes and `DiffSince` decodes `PresenterSinceCheckpoint`
    /// with `otherCounts`-backed `mayHideFiles`.
    @Test func diffSinceAndFilePathSameUTF8BytesUsePresenterSinceCheckpoint() async throws {
        // NFC vs NFD compare equal in Swift String but distinct as FilePath bytes.
        let nfc = "\u{00E9}"
        let nfd = "e\u{0301}"
        #expect(nfc == nfd)
        #expect(!FilePath.sameUTF8Bytes(nfc, nfd))
        #expect(FilePath(nfc) != FilePath(nfd))

        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        h.backend.stageSinceCheckpoint(.members([
            "v": .int(10),
            "checkpoint": .uint(4),
            "file_changes": .array([
                PresenterTestWire.recordRow(seq: 10, computer: 1, kind: "file_change", fields: ["path": .string("/tmp/a.txt")], outside: "disk_tap"),
                PresenterTestWire.recordRow(seq: 11, computer: 1, kind: "file_change", fields: ["path": .string("/tmp/b.txt")], outside: "disk_tap"),
                PresenterTestWire.recordRow(seq: 12, computer: 1, kind: "file_change", fields: ["path": .string("/tmp/a.txt")], outside: "disk_tap"),
            ]),
            "file_gaps": .array([
                PresenterTestWire.recordRow(seq: 13, computer: 1, kind: "gap", fields: ["source": .object(["outside": .string("disk_tap")]), "count": .uint(2)], outside: "disk_tap"),
            ]),
            "file_gap_count": .int(1),
            "unreadable_count": .int(0),
            "is_cut": .bool(false),
            "other_counts": .array([.uint(99)]),
        ]), computer: 1)
        h.sync()

        let since = try #require(DiffSince(bridge: h.bridge, computer: 1))
        #expect(since.checkpoint == 4)
        #expect(since.files.map(\.seq) == [12, 11])
        #expect(since.fileGaps.map(\.seq) == [13])
        #expect(since.whole.gapCount == 1)
        #expect(!since.mayHideFiles(["count": .object(["id": .uint(99)])]))
        #expect(since.mayHideFiles(["count": .object(["id": .uint(42)])]))
        #expect(since.shown("b.txt").map(\.seq) == [11])
        await h.close()
    }

    /// Wave 1B seam: `ShellState`, `OverviewHistory`, `SpineImportOffer`, `PeerMarks`, and `recordName`
    /// operate cleanly over `PresenterBridge` + `WindowState`.
    @Test func shellStateUnwindAndOverviewHistoryUsePresenterBridgeAndWindowState() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let comp = PresenterTestWire.computerRow(id: 1, name: "web", state: .running, networkMode: .limited)
        h.stageProjection(PresenterTestWire.projection(computers: [comp]))

        // ShellState unwindEscape returns a receipt scope to live via WindowState + PresenterBridge.
        let shell = ShellState()
        _ = h.window.openReceipt(computer: 1, span: ReceiptSpan(endingAt: 5), in: h.bridge.projection)
        #expect(shell.currentDockHost(for: h.window) == .computer(1))
        shell.setInspectorOpen(false, computer: 1, lens: .record)
        shell.unwindEscape(bridge: h.bridge, window: h.window, host: .local)
        #expect(h.window.scope(of: 1).isLive)

        // OverviewHistory display kinds, dropped computer names, and HistoryRowOpen.
        h.window.historyDisplayKinds = [.secret, .link]
        #expect(h.window.historyDisplayKinds == [.secret, .link])
        h.backend.stageHistory(
            rows: [
                PresenterTestWire.historyRow(
                    seq: 8, lineSeq: 42, recordOf: 1, computer: 1, category: .boundary, title: "Allowed api.github.com"),
                PresenterTestWire.historyRow(
                    seq: 2, lineSeq: 5, recordOf: 9, computer: 9, category: .lifecycle, title: "Dropped old-box"),
            ],
            computerNames: [1: "web", 9: "old-box"]
        )
        h.sync()
        let page = try h.bridge.historyRows(count: 10)
        let filterComputers = h.bridge.historyFilterComputers(window: h.window, page: page)
        #expect(filterComputers.map(\.name) == ["web", "old-box"])
        #expect(filterComputers.last?.state == nil)
        #expect(h.bridge.recordName(.computer(9), historyNames: page.computerNames) == "old-box")
        #expect(h.bridge.recordName(.engine) == "engine")

        let row = try #require(page.rows.first)
        HistoryRowOpen.open(row, bridge: h.bridge, window: h.window, shell: shell)
        #expect(h.window.activeComputerId == 1)
        #expect(shell.consumeRecordNavigation(for: 1)?.action == .jump(42))

        // SpineImportOffer and PeerMarks.
        let computerRow = try #require(h.bridge.projection?.computer(1))
        #expect(SpineImportOffer.isOpen(for: computerRow, in: h.bridge, on: .local))
        #expect(!SpineImportOffer.isOpen(for: computerRow, in: h.bridge, on: devbox))
        let marks = PeerMarks()
        let summary = try #require(h.bridge.fleetSummary.computers.first)
        #expect(marks.show(summary, in: h.bridge).isEmpty)
        await h.close()
    }
}
