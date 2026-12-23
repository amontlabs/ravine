import AppKit
import RavineClient
import SwiftUI
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// Small rules of the shell's panels: the copy they fill, what they fall back to when what was
// picked is gone, and what they say of a read that failed.

/// How many rows stand above the one looked at.
@MainActor @Observable private final class PushedRows {
    var rows = 0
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
        struct Rows: View {
            let push: PushedRows
            var body: some View {
                VStack(spacing: 0) {
                    ForEach(0..<push.rows, id: \.self) { _ in Color.white.frame(height: 40) }
                    Color.black.frame(height: 40).clicksOnceStanding()
                    Spacer(minLength: 0)
                }
                .background(Color.white)
            }
        }
        let push = PushedRows()
        let hosted = HostedView(Rows(push: push), width: 60, height: 160)
        defer { hosted.close() }
        func becomes(_ row: Int, dark: Bool) async throws {
            try await waitUntil("row \(row) \(dark ? "plain" : "dim")") {
                guard let brightness = hosted.brightness(at: Self.middle(ofRow: row)) else { return false }
                return dark ? brightness < 0.1 : Self.dim.contains(brightness)
            }
        }
        try await becomes(0, dark: false)
        try await becomes(0, dark: true)
        push.rows = 1
        try await becomes(1, dark: false)
        try await becomes(1, dark: true)
    }

    /// A click on a row that is new, or was just moved, answers nothing; once it stood still, it answers.
    @Test func aClickOnARowThatMovedAnswersNothingUntilItStoodStill() async throws {
        struct Rows: View {
            let push: PushedRows
            let answer: @MainActor () -> Void
            var body: some View {
                VStack(spacing: 0) {
                    ForEach(0..<push.rows, id: \.self) { _ in Color.white.frame(height: 40) }
                    Button(action: answer) { Color.black.frame(height: 40) }.buttonStyle(.plain).clicksOnceStanding()
                    Spacer(minLength: 0)
                }
                .background(Color.white)
            }
        }
        let push = PushedRows()
        var answers = 0
        let hosted = HostedView(Rows(push: push) { answers += 1 }, width: 60, height: 160)
        defer { hosted.close() }
        func isDim() -> Bool { hosted.brightness(at: Self.middle(ofRow: push.rows)).map(Self.dim.contains) ?? false }
        // On a busy Mac the wait may pass before the click: the row then moves again.
        var clickedWhileDim = false
        for turn in 0..<20 where !clickedWhileDim {
            push.rows = turn % 2
            try await waitUntil("dim") { isDim() }
            answers = 0
            try hosted.click(Self.middle(ofRow: push.rows))
            clickedWhileDim = isDim()
        }
        #expect(clickedWhileDim && answers == 0, "a click while dim answers nothing")
        try await waitUntil("plain") { !isDim() }
        answers = 0
        try hosted.click(Self.middle(ofRow: push.rows))
        #expect(answers == 1)
    }

    /// The rows of the two tests above are 40 points high and 60 wide.
    private static func middle(ofRow row: Int) -> CGPoint { CGPoint(x: 30, y: CGFloat(row) * 40 + 20) }
    /// How bright a black row is while its answers wait, on white.
    private static let dim: ClosedRange<CGFloat> = 0.2...0.9

    /// The hosts of a secret, one of them as long as a bucket's: its chip stays inside the dock, with the
    /// x that takes it out, and a short one is as wide as its host.
    @Test func aLongHostKeepsItsRemoveButtonInTheDock() {
        func width(_ host: String, in room: CGFloat) -> CGFloat {
            NSHostingController(rootView: MachinedHostChip(host: host, onRemove: {}, removeTitle: "Remove"))
                .sizeThatFits(in: CGSize(width: room, height: 40)).width
        }
        let long = "my-company-build-artifacts.s3.dualstack.eu-west-1.amazonaws.com"
        #expect(width(long, in: 1_000) > 300)
        #expect(width(long, in: 230) <= 230)
        #expect(width("api.github.com", in: 230) == width("api.github.com", in: 1_000))
    }

    /// Six servers of like names: each is read whole before one is picked.
    @Test func newComputerNamesEachServerWhole() {
        #expect(NewComputerPanel.fitsSegments([.local, .remote("devbox"), .remote("mini")]))
        #expect(!NewComputerPanel.fitsSegments([.local, .remote("prod-eu-1"), .remote("prod-eu-2"), .remote("prod-us-1")]))
        #expect(!NewComputerPanel.fitsSegments([.local, .remote("production-eu-1"), .remote("production-eu-2")]))
    }

    /// A menu of 45 secrets is no higher than one of twelve, so that every row can be reached.
    @Test func aLongMenuScrolls() {
        func size(_ n: Int, title: String = "secret") -> CGSize {
            let items = (0..<n).map { MachinedMenuPicker<Int>.Item(value: $0, title: "\(title)-\($0)") }
            return NSHostingView(rootView: MachinedMenuList(items: items, selection: nil, onPick: { _ in }, onClose: {})).fittingSize
        }
        #expect(size(3).height < size(12).height && size(45).height == size(12).height)
        #expect(size(3, title: String(repeating: "long", count: 20)).width > 400, "as wide as its longest row")
    }

    /// A recipe that allows ten hosts shows the ten, as the computer made from it allows them all.
    @Test func newComputerShowsEveryHostARecipeAllows() {
        func height(_ hosts: Int) -> CGFloat {
            let names = (0..<hosts).map { "packages-\($0).example.com" }
            let rows = [RecipeSummaryRow(kind: .hosts, title: "Allowed hosts", values: names)]
            return NSHostingView(rootView: RecipeSummaryList(rows: rows).frame(width: 372)).fittingSize.height
        }
        #expect(height(5) < height(10) && height(10) < height(12))
        #expect(height(64) > height(12))
    }

    /// In a panel no higher than three quarters of the window, a form too tall for it scrolls, and what
    /// stands under it stays inside the panel. One that fits is as high as it is.
    @Test func aFormTooTallLeavesItsButtonsInThePanel() async {
        func footer(form: CGFloat) async -> CGRect {
            var place = CGRect.zero
            let panel = HeightCap(cap: 300) {
                VStack(spacing: 0) {
                    ScrollsWhenTall { ScrollView { Color.red.frame(height: form) } }
                    Color.blue.frame(height: 46)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { place = $0 }
                }
            }
            let hosted = HostedView(VStack(spacing: 0) { panel; Spacer(minLength: 0) }, width: 400, height: 620)
            await hosted.settle { place != .zero }
            hosted.close()
            return place
        }
        #expect(await footer(form: 100) == CGRect(x: 0, y: 100, width: 400, height: 46))
        #expect(await footer(form: 1_200) == CGRect(x: 0, y: 254, width: 400, height: 46))
    }

    /// A recipe an earlier Ravine registered is named in New computer with how to get it back, also when it
    /// is the only one. It cannot be picked.
    @Test func aRecipeOfAnEarlierRavineIsShownAndNotOffered() async throws {
        let data = try RecipeCatalogTests.DataDirectory()
        try data.register("dev", recipe: RecipeCatalogTests.bareRecipe, lock: RecipeCatalogTests.legacyV1Lock)
        let h = Harness()
        try await h.start()
        let panel = NewComputerPanel(store: h.store) {}
            .environment(\.recipeService, RecipeService(dataDirectory: data.path, run: nil))
        let hosted = HostedView(panel, width: 640, height: 720)
        let said = await hosted.settle {
            hosted.reads("dev was registered by an earlier Ravine. Its text is kept: run ravine recipe list in Terminal to see how to register it again.")
        }
        #expect(said)
        hosted.close()

        var picked: [String] = []
        let list = HostedView(
            MachinedMenuList(
                items: [.init(value: "dev", title: "dev", isEnabled: false), .init(value: "api", title: "api")], selection: nil,
                onPick: { picked.append($0) }, onClose: {}),
            width: 240, height: 100)
        await list.settle { list.reads("api") }
        _ = list.press("dev")
        #expect(picked.isEmpty)
        #expect(list.press("api") && picked == ["api"])
        list.close()
        await h.stop()
    }

    /// What New computer says of a try, as why it failed, stands between the form and the buttons, in view
    /// however long the recipe is. With nothing to say it takes no room.
    @Test func whatNewComputerSaysStaysInViewUnderALongRecipe() async {
        func places(hosts: Int, says: Bool = true) async -> (said: CGRect, buttons: CGRect) {
            var said = CGRect.zero, buttons = CGRect.zero
            let names = (0..<hosts).map { "packages-\($0).example.com" }
            let panel = HeightCap(cap: 570) {
                PanelForm {
                    VStack(spacing: 0) {
                        RecipeSummaryList(rows: [RecipeSummaryRow(kind: .hosts, title: "Allowed hosts", values: names)])
                        // The name, the picker and the network.
                        Color.gray.frame(height: 250)
                    }
                } said: {
                    if says {
                        Text("The name web is taken.")
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { said = $0 }
                    }
                } footer: {
                    Color.blue.frame(height: 46)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { buttons = $0 }
                }
            }
            let hosted = HostedView(VStack(spacing: 0) { panel; Spacer(minLength: 0) }, width: 400, height: 760)
            await hosted.settle { buttons != .zero && (said != .zero || !says) }
            hosted.close()
            return (said, buttons)
        }
        for hosts in [5, 15, 64] {
            let (said, buttons) = await places(hosts: hosts)
            #expect(said.height > 0 && said.maxY <= buttons.minY && buttons.maxY <= 570, "\(hosts) hosts: \(said), \(buttons)")
        }
        let quiet = await places(hosts: 0, says: false), form = NSHostingView(rootView: RecipeSummaryList(rows: [
            RecipeSummaryRow(kind: .hosts, title: "Allowed hosts", values: []),
        ]).frame(width: 400)).fittingSize.height + 250
        #expect(abs(quiet.buttons.minY - form) <= 1, "\(quiet.buttons) under a form of \(form)")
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

        let hosted = HostedView(JumpToPalette(store: h.store, shell: ShellState()))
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
        func height(_ most: CGFloat) -> CGFloat {
            NSHostingController(rootView: ShellWaitingAsksStrip(store: h.store, narrow: false, maxHeight: most))
                .sizeThatFits(in: CGSize(width: 900, height: 2_000)).height
        }
        let whole = height(1_000), moreRow: CGFloat = 40
        #expect(whole > 120 + moreRow, "three rows and the one that says how many more")
        #expect(height(120) <= 120 + moreRow)
        #expect(ShellWaitingAsksStrip.maxHeight(window: 760) == 253)

        let hosted = HostedView(ShellWaitingAsksStrip(store: h.store, narrow: false, maxHeight: 200), width: 900, height: 700)
        await hosted.settle { hosted.reads("7 more waiting") }
        #expect(hosted.press("7 more waiting"))
        await hosted.settle { hosted.reads("Show fewer") }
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
        let strip = ShellWaitingAsksStrip(store: h.store, narrow: false, maxHeight: 400)
        let hosted = HostedView(VStack(spacing: 0) { strip; Spacer(minLength: 0) }, width: 900, height: 700)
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
        #expect(ComputerStatusMark.pulses(followed: true, reduceMotion: false))
        #expect(!ComputerStatusMark.pulses(followed: false, reduceMotion: false))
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
        #expect(PeerSwitcherLayer.othersWaiting(in: h.store, excluding: shown) == 0)
        _ = h.engine.holdRequest(other, host: "registry.npmjs.org")
        try await h.eventually("the held request") { h.store.heldRequests == [other: 1] }
        #expect(PeerSwitcherLayer.othersWaiting(in: h.store, excluding: shown) == 1)
        #expect(PeerSwitcherLayer.othersWaiting(in: h.store, excluding: other) == 0)
        let peers = h.store.fleetSummary.computers
        #expect(PeerSwitcherLayer.orderedPeers(peers, held: h.store.heldRequests).map(\.name) == ["other", "shown"])
        // One that needs you twice over counts once.
        _ = h.engine.requestLink(other)
        try await h.eventually("the link") { h.store.projection?.links.count == 1 }
        #expect(PeerSwitcherLayer.othersWaiting(in: h.store, excluding: shown) == 1)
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
