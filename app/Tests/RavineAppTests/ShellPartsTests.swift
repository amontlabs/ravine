import RavineClient
import SwiftUI
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// Small rules of the shell's panels: the copy they fill, what they fall back to when what was
// picked is gone, and what they say of a read that failed.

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
