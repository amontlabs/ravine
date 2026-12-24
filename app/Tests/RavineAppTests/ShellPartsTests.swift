import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// Small rules of the shell's panels: the copy they fill, what they fall back to when what was
// picked is gone, and what they say of a read that failed.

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
        let h = try FleetHarness(remotes: Dictionary(uniqueKeysWithValues: names.map { ($0, RemotePlatform.linux) }))
        h.fleet.start()
        for name in names { try await h.settle(.remote(name), h.remote(name), "\(name) live") }
        let (panel, hosted) = newComputer(ShellModel(fleet: h.fleet, shell: ShellState()), RecipeCatalog(recipes: [], earlierRavine: []))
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
        await h.cleanUp()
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
        let h = Harness()
        try await h.start()
        let limit: CGFloat = 570
        for hosts in [5, 15, 64] {
            let (panel, hosted) = newComputer(h.model(), RecipeCatalog(recipes: [recipe(hosts: hosts)], earlierRavine: []), height: limit)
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
        let shell = ShellState(), model = h.model(shell), window = NSWindow(), size = NSSize(width: 960, height: 620)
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
        let (panel, hosted) = newComputer(h.model(), RecipeCatalog(recipes: [], earlierRavine: []), height: 2_000)
        await hosted.settle(for: 2)
        let form = try #require(hosted.views(OpticalScroll.self).first)
        #expect(form.frame.height == form.documentView?.frame.height && panel.frame.height < 600)
        hosted.close()
        await h.stop()
    }

    /// A recipe an earlier Ravine registered is named in New computer with how to get it back, also when it
    /// is the only one. It cannot be picked.
    @Test func aRecipeOfAnEarlierRavineIsShownAndNotOffered() async throws {
        let data = try RecipeCatalogTests.DataDirectory()
        try data.register("dev", recipe: RecipeCatalogTests.bareRecipe, lock: RecipeCatalogTests.legacyV1Lock)
        let h = Harness()
        try await h.start()
        let panel = NewComputerPanel(h.model(), recipes: RecipeService(dataDirectory: data.path, run: nil))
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
        await h.stop()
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
        let h = Harness()
        try await h.start()
        let id = try await h.setUpComputer("worker")
        h.engine.locked { h.engine.failNextRead["checkpoints:\(id)"] = .failed(.recordBehind, message: "") }
        await h.store.loadCheckpoints(computer: id)
        #expect(h.store.checkpointsByComputer[id]?.error != nil)
        #expect(JumpToPalette.noOwner(of: 9, in: h.store) == "checkpoints could not be read")

        let hosted = HostedView(JumpToPanel(h.model()), width: JumpToPanel.width)
        // Opening Jump to reads again what could not be read.
        #expect(await hosted.settle {
            let state = h.store.checkpointsByComputer[id]
            return state?.value != nil && state?.error == nil && state?.isLoading == false
        })
        hosted.close()
        #expect(JumpToPalette.noOwner(of: 9, in: h.store) == "no checkpoint #9")
        await h.stop()
    }

    /// Programs choose how many requests wait: their strip takes no more of the window than its share, and
    /// what was unfolded can be folded back.
    @Test func theStripOfWhatWaitsLeavesTheScreenUnderIt() async throws {
        let h = Harness()
        try await h.start()
        for name in ["web", "api"] {
            let c = try await h.setUpComputer(name, mode: .limited)
            h.engine.autoFinish = true
            await h.store.submitAnswered(.start(computer: c))
            try await h.converge("running")
            for n in 1...5 { _ = h.engine.holdRequest(c, host: String(repeating: "h", count: n) + ".example") }
        }
        try await h.converge("held")
        #expect(h.store.projection?.askLines.count == 10)
        let strip = WaitingStrip(h.model()), hosted = HostedView(strip, width: 900, height: 2_000, fills: false)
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
        await h.stop()
    }

    /// A program whose held requests come and go moves no sign-in link: the link of another computer stands
    /// where it was, and its answers take a click meanwhile.
    @Test func heldRequestsThatComeAndGoLeaveALinkWhereItIs() async throws {
        let h = Harness()
        try await h.start()
        let web = try await h.setUpComputer("web", mode: .limited)
        let api = try await h.setUpComputer("api", mode: .limited)
        _ = try #require(h.engine.requestLink(web))
        try await h.converge("the link")
        let strip = WaitingStrip(h.model())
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
            let line = try #require(h.engine.holdRequest(api, host: "example.com", path: "/" + String(repeating: "a", count: n)))
            try await h.converge("held")
            await hosted.settle { hosted.reads("GET /" + String(repeating: "a", count: n)) }
            #expect(hosted.reads("GET /" + String(repeating: "a", count: n)), "the request is listed beside the link")
            if let y = hosted.middle(ofButton: "Open in browser")?.y, abs(y - place.y) >= 0.5 { moved.append(y - place.y) }
            h.engine.endHold(api, line: line)
            let ended = try #require(h.engine.currentState.askLines.first { $0.line == line })
            await h.store.submitAnswered(.dismissAsk(computer: api, fingerprint: ended.fingerprint, line: line))
            try await h.converge("gone")
            await hosted.settle(for: 5)
        }
        #expect(moved.isEmpty, "the link moved by \(moved)")

        // One more has just come: the answers of the link take a click at once.
        _ = h.engine.holdRequest(api, host: "example.com", path: "/last")
        try await h.converge("held")
        await hosted.settle { hosted.reads("GET /last") }
        try hosted.click(try #require(hosted.middle(ofButton: "Open in browser")))
        #expect(h.store.actions.underWay.contains { $0.kind == .approveLink } || h.store.projection?.links.isEmpty == true)
        await h.stop()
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

    /// `#1 #7` in Jump to: `last` was forked from `mid`, which took no checkpoint of its own, at the one
    /// `mid` was forked at. Only `first` lists that one.
    @Test func jumpToOpensAReceiptThroughAForkOfAFork() async throws {
        let h = Harness()
        try await h.start()
        let first = try await h.setUpComputer("first")
        h.engine.autoFinish = true
        func run(_ action: UserAction) async throws {
            await h.store.submitAnswered(action)
            try await h.converge("\(action.kind)")
        }
        func checkpoints(_ c: UInt64) async -> [UInt64] {
            await h.store.loadCheckpoints(computer: c)
            return (h.store.checkpointsByComputer[c]?.value ?? []).map(\.id)
        }
        try await run(.createCheckpoint(computer: first))
        try await run(.createCheckpoint(computer: first))
        let taken = await checkpoints(first)
        try await run(.fork(computer: first, checkpoint: taken[1], name: "mid"))
        let mid = try #require(h.store.projection?.computers.first { $0.name == "mid" }?.id)
        try await run(.fork(computer: mid, checkpoint: taken[1], name: "last"))
        let last = try #require(h.store.projection?.computers.first { $0.name == "last" }?.id)
        try await run(.createCheckpoint(computer: last))
        try await run(.createCheckpoint(computer: first))
        let own = await checkpoints(last), later = await checkpoints(first)[2]
        #expect(await checkpoints(mid).isEmpty)

        guard case .receipt(let owner, let span)? = JumpToPalette.namedReceipt("#\(taken[0]) #\(own[0])", in: h.store) else {
            Issue.record("\(String(describing: JumpToPalette.namedReceipt("#\(taken[0]) #\(own[0])", in: h.store)))")
            return
        }
        #expect(owner.id == last && span == ReceiptSpan(from: taken[0], to: own[0]))
        // The computer it came from went on without it.
        guard case .unmade(_, let why)? = JumpToPalette.namedReceipt("#\(own[0]) #\(later)", in: h.store) else {
            Issue.record("a receipt off the way")
            return
        }
        #expect(why == "#\(own[0]) is not on the way to #\(later)")
        await h.stop()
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
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer(mode: .limited)
        func summary() throws -> FleetComputerSummary { try #require(h.store.fleetSummary.computers.first { $0.id == c }) }
        #expect(try !ShellAperture.model(summary(), waiting: nil, in: h.store).isWaiting)
        _ = h.engine.holdRequest(c, host: "api.github.com")
        try await h.converge("held")
        let row = try #require(h.store.projection?.computer(c))
        #expect(try ShellAperture.model(summary(), waiting: nil, in: h.store).isWaiting)
        #expect(SpineAperture.model(store: h.store, computer: row, scope: .live).isWaiting)
        #expect(try !ShellAperture.model(summary(), waiting: 0, in: h.store).isWaiting, "the engine is gone")
        #expect(h.store.waitingByComputer == [c: 1])
        await h.stop()
    }

    /// A server goes out of reach while one of its computers starts: the last state read stays shown,
    /// and no ring turns for work nobody follows. It turns again once the server answers.
    @Test func aRingTurnsOnlyWhileTheAppFollowsItsComputer() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer()
        await h.store.submitAnswered(.start(computer: c))
        try await h.eventually("starting") { h.store.projection?.computer(c)?.state == .starting }
        func rings() throws -> [Bool] {
            let summary = try #require(h.store.fleetSummary.computers.first { $0.id == c })
            let row = try #require(h.store.projection?.computer(c))
            return [
                ShellAperture.model(summary, waiting: nil, in: h.store).turns,
                SpineAperture.model(store: h.store, computer: row, scope: .live).turns,
            ]
        }
        #expect(try rings() == [true, true])
        h.engine.crash()
        try await h.eventually("out of reach") { h.disconnected }
        #expect(h.store.projection?.computer(c)?.state == .starting)
        #expect(try rings() == [false, false])
        // Nor does its mark in the list of servers.
        #expect(StatusDot.Mark(.starting, isFollowed: true) == .changing(isFollowed: true))
        let dot = StatusDot(.init(.starting, isFollowed: false), label: "Starting")
        #expect(dot.layer?.sublayers?.contains { $0.animationKeys()?.isEmpty == false } == false)
        await h.stop()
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
        let h = try FleetHarness(remotes: ["devbox": .linux, "mini": .mac])
        h.fleet.select(host: devbox)
        #expect(NewComputerPanel.shownHost(picked: devbox, in: h.fleet) == devbox)
        try await h.fleet.removeHost("devbox")
        #expect(NewComputerPanel.shownHost(picked: devbox, in: h.fleet) == h.fleet.selectedHost)
        #expect(NewComputerPanel.shownHost(picked: .local, in: nil) == .local)
        await h.cleanUp()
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
        let h = Harness()
        try await h.start()
        let shown = try await h.setUpComputer("shown", mode: .limited)
        let other = try await h.setUpComputer("other", mode: .limited)
        #expect(Switcher.othersWaiting(in: h.store, excluding: shown) == 0)
        _ = h.engine.holdRequest(other, host: "registry.npmjs.org")
        try await h.eventually("the held request") { h.store.heldRequests == [other: 1] }
        #expect(Switcher.othersWaiting(in: h.store, excluding: shown) == 1)
        #expect(Switcher.othersWaiting(in: h.store, excluding: other) == 0)
        let peers = h.store.fleetSummary.computers
        #expect(Switcher.orderedPeers(peers, held: h.store.heldRequests).map(\.name) == ["other", "shown"])
        // One that needs you twice over counts once.
        _ = h.engine.requestLink(other)
        try await h.eventually("the link") { h.store.projection?.links.count == 1 }
        #expect(Switcher.othersWaiting(in: h.store, excluding: shown) == 1)
        await h.stop()
    }

    /// The row cuts a long path to the width it has: the whole request is there to read before it
    /// is allowed.
    @Test func aHeldRequestCanBeReadWhole() async throws {
        let h = Harness()
        try await h.start()
        let id = try await h.setUpComputer("api", mode: .limited)
        let path = "/v1/" + String(repeating: "a", count: 400) + "?delete=all"
        _ = h.engine.holdRequest(id, host: "api.example.com", method: "DELETE", path: path)
        _ = h.engine.holdRequest(id, host: "db.example.com", method: "", path: "", port: 5432)
        try await h.eventually("two held") { h.store.heldRequests == [id: 2] }
        let rows = try #require(h.store.projection?.askLines)
        #expect(rows.map { AskAnswers.whole($0, from: $0.host) } == ["DELETE api.example.com\(path)", "db.example.com, connection :5432"])
        await h.stop()
    }
}
