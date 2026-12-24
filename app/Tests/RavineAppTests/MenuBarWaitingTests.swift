import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The number beside the mark in the menu bar, and what VoiceOver reads for it.

@Suite(.serialized) @MainActor struct MenuBarWaitingTests {
    let devbox = HostID.remote("devbox")

    /// What the panel under the menu bar item holds while it is open.
    private func hosted(_ fleet: FleetStore) -> HostedView {
        HostedView(Deck(ShellModel(fleet: fleet, shell: ShellState()), showWindow: {}, quit: {}), width: 340, fills: false)
    }

    @Test func theMenuBarCountsHeldRequestsAndLinksOfEveryServer() async throws {
        let h = try FleetHarness()
        let remote = h.remote()
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.settle(devbox, remote, "devbox live")
        #expect(MenuBarWaiting(fleet: h.fleet).badge == nil)
        #expect(MenuBarWaiting(fleet: h.fleet).accessibilityLabel == "Ravine")
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local, h.localEngine)
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox, remote)
        let localId = try #require(h.localEngine.currentState.computers.first?.id)
        let remoteId = try #require(remote.currentState.computers.first?.id)

        // A link alone shows a number.
        _ = try #require(h.localEngine.requestLink(localId))
        try await h.settle(.local, h.localEngine, "the link of this Mac")
        #expect(MenuBarWaiting(fleet: h.fleet).badge == "1")

        _ = try #require(remote.requestLink(remoteId))
        _ = try #require(remote.requestLink(remoteId))
        _ = remote.holdRequest(remoteId, host: "registry.npmjs.org", path: "/left-pad")
        try await h.eventually("the held request of devbox") { h.fleet.pendingAsks.count == 1 }
        try await h.settle(devbox, remote, "the links of devbox")
        #expect(MenuBarWaiting(fleet: h.fleet).badge == "4")
        #expect(MenuBarWaiting(fleet: h.fleet).accessibilityLabel == "Ravine, 4 waiting")
        // The panel lists this Mac's links one by one, and says where the rest waits.
        #expect(MenuBarWaiting(fleet: h.fleet).places == [.init(host: devbox, text: "devbox: 1 held request, 2 links")])
        _ = h.localEngine.holdRequest(localId, host: "api.github.com")
        _ = h.localEngine.holdRequest(localId, host: "example.com", path: "/longer")
        try await h.eventually("the held requests of this Mac") { h.fleet.pendingAsks.count == 3 }
        #expect(MenuBarWaiting(fleet: h.fleet).places.map(\.text) == ["This Mac: 2 held requests", "devbox: 1 held request, 2 links"])
        #expect(MenuBarWaiting(fleet: h.fleet).badge == "6")

        // Nothing of a server not reached can be answered: neither its requests nor its links.
        remote.crash()
        try await h.eventually("devbox offline") { !h.fleet.reachability(of: devbox).isLive }
        #expect(MenuBarWaiting(fleet: h.fleet).badge == "3")
        #expect(MenuBarWaiting(fleet: h.fleet).places.map(\.host) == [.local])
        await h.cleanUp()
    }

    /// The sidebar counts what the menu bar counts: a sign-in link waits as a held request does.
    @Test func theSidebarCountsLinksAsTheMenuBarDoes() async throws {
        let h = try FleetHarness()
        let remote = h.remote()
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.settle(devbox, remote, "devbox live")
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox, remote)
        let id = try #require(remote.currentState.computers.first?.id)
        _ = try #require(remote.requestLink(id))
        try await h.settle(devbox, remote, "the link of devbox")
        let sidebar = HostedView(HostSidebar(ShellModel(fleet: h.fleet, shell: ShellState())), width: HostSidebar.width, height: 500)
        #expect(await sidebar.settle { sidebar.reads("1 waiting") })
        sidebar.close()
        await h.cleanUp()
    }

    /// Ravine opens a link on the machine of the engine, which for a server is not this Mac.
    @Test func aLinkOfAServerIsNotOfferedToOpenHere() async throws {
        let h = try FleetHarness()
        h.fleet.start()
        for (host, engine, opens) in [(HostID.local, h.localEngine, true), (devbox, h.remote(), false)] {
            try await h.settle(host, engine, "\(host) live")
            try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: host, engine)
            let id = try #require(engine.currentState.computers.first?.id)
            _ = try #require(engine.requestLink(id))
            try await h.settle(host, engine, "the link of \(host)")
            h.fleet.select(host: host)
            let strip = HostedView(WaitingStrip(ShellModel(fleet: h.fleet, shell: ShellState())), width: 900, height: 400, fills: false)
            #expect(await strip.settle { strip.middle(ofButton: "Deny") != nil })
            #expect((strip.middle(ofButton: "Open in browser") != nil) == opens)
            #expect(strip.reads("Ravine cannot open a link from devbox on this Mac yet.") == !opens)
            strip.close()
        }
        await h.cleanUp()
    }

    /// The panel lists what the number counts: with this Mac's engine gone, no link or request of
    /// it, though the last state the app read still holds both.
    @Test func nothingOfAnEngineThatIsGoneIsListedAsWaiting() async throws {
        let h = try FleetHarness(remotes: [:])
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local, h.localEngine)
        let id = try #require(h.localEngine.currentState.computers.first?.id)
        let link = try #require(h.localEngine.requestLink(id))
        _ = h.localEngine.holdRequest(id, host: "api.github.com")
        try await h.settle(.local, h.localEngine, "the link")
        try await h.eventually("the held request") { h.fleet.pendingAsks.count == 1 }
        let live = MenuBarWaiting(fleet: h.fleet)
        #expect(live.links.map(\.id) == [link])
        #expect(live.held == [id: 1])
        #expect(live.badge == "2")

        h.localEngine.crash()
        try await h.eventually("the engine gone") { !h.fleet.reachability(of: .local).isLive }
        #expect(h.fleet.local.projection?.links.count == 1)
        let gone = MenuBarWaiting(fleet: h.fleet)
        #expect(gone.badge == nil)
        #expect(gone.links.isEmpty)
        #expect(gone.held.isEmpty)
        #expect(gone.places.isEmpty)
        await h.cleanUp()
    }

    /// The window is closed, or shows a server: the panel reads what This Mac's computers do by
    /// itself, and what it says of the last five minutes goes once they passed.
    @Test func thePanelReadsAndAgesTheRecordsOfThisMac() async throws {
        let h = try FleetHarness(remotes: [:])
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.run(.setUpComputer(name: "web", networkMode: .limited), on: .local, h.localEngine)
        let id = try #require(h.localEngine.currentState.computers.first?.id)
        try await h.run(.start(computer: id), on: .local, h.localEngine)
        try await h.eventually("the start was read") { h.fleet.local.recordsByComputer[id]?.isLoading != true }
        func refused() -> Int? { h.fleet.local.fleetSummary.computers.first { $0.id == id }?.recentRefusedCount }
        #expect(refused() == 0)

        // Refused almost five minutes ago: read now, and too old a moment later.
        let timeNs = GrainBenchClock.nowNs() - StratumProfile.activityWindowNs + 6_000_000_000
        let denied = Wire.recordLine(
            seq: 10_000, history: h.localEngine.currentState.history, eventSeq: 10_000, computer: id, timeNs: timeNs,
            kind: "host_reached", fields: ["host": "pypi.org", "denied": true], outside: "test")
        h.localEngine.locked { h.localEngine.extraRecordLines[id] = [denied] }
        let deck = hosted(h.fleet)
        try await h.eventually("the refusal is read", timeout: .seconds(5)) { refused() == 1 }
        try await h.eventually("it is too old to say") { refused() == 0 }
        deck.close()
        await h.cleanUp()
    }

    /// The longest link a program may ask to open, whose host is not plain, is written whole: what is
    /// under it, its answers among them, stays on a small screen.
    @Test func theLongestLinkLeavesItsAnswersOnScreen() async throws {
        let h = try FleetHarness(remotes: [:])
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.run(.setUpComputer(name: "web", networkMode: .limited), on: .local, h.localEngine)
        let id = try #require(h.localEngine.currentState.computers.first?.id)
        func height() -> CGFloat {
            let deck = Deck(ShellModel(fleet: h.fleet, shell: ShellState()), showWindow: {}, quit: {})
            deck.layoutSubtreeIfNeeded()
            return deck.fittingSize.height
        }
        let without = height()
        let start = "https://example.com/@"
        _ = try #require(h.localEngine.requestLink(id, url: start + String(repeating: "a", count: 3_072 - start.count)))
        try await h.settle(.local, h.localEngine, "the link")
        #expect(height() > without + 120 && height() < without + 300, "\(without) then \(height())")

        // As many as the panel lists, each with a query: the computers and Quit stay under them.
        for n in 0..<4 {
            let start = "https://example.com/@?n=\(n)&q="
            _ = try #require(h.localEngine.requestLink(id, url: start + String(repeating: "a", count: 3_072 - start.count)))
        }
        try await h.settle(.local, h.localEngine, "five links")
        #expect(height() < without + 400, "\(without) then \(height())")
        await h.cleanUp()
    }

    /// The computers of the panel change place as their programs ask for something: a click on the way to the
    /// button of one lands on no other's, which waits until it stood still, as the answers of a link do.
    @Test func aComputersButtonsTakeNoClickUntilTheyStoodStill() async throws {
        let h = try FleetHarness(remotes: [:])
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.run(.setUpComputer(name: "web", networkMode: .limited), on: .local, h.localEngine)
        let id = try #require(h.localEngine.currentState.computers.first?.id)
        try await h.run(.start(computer: id), on: .local, h.localEngine)

        // On a busy Mac the wait may pass before the click: the panel then opens again.
        var tried = false
        for _ in 0..<20 where !tried {
            let opened = ContinuousClock.now
            let deck = hosted(h.fleet)
            defer { deck.close() }
            await deck.settle { deck.middle(ofButton: "Pause web") != nil }
            let pause = try #require(deck.middle(ofButton: "Pause web"))
            try deck.click(pause)
            let underWay = !h.fleet.local.actions.underWay.isEmpty
            tried = opened.duration(to: .now) < RowStanding.wait
            if tried { #expect(!underWay, "a click before the row stood still") }
            guard tried, !underWay else { continue }
            try await h.eventually("a click pauses it") {
                try? deck.click(pause)
                return !h.fleet.local.actions.underWay.isEmpty
            }
        }
        #expect(tried)
        await h.cleanUp()
    }

    /// The question of a Stop stands among rows that move: its Stop is not pressed by a click meant for a row that
    /// was there a moment ago.
    @Test func theQuestionOfAStopTakesNoClickUntilItStoodStill() async throws {
        let h = try FleetHarness(remotes: [:])
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.run(.setUpComputer(name: "web", networkMode: .limited), on: .local, h.localEngine)
        let id = try #require(h.localEngine.currentState.computers.first?.id)
        try await h.run(.start(computer: id), on: .local, h.localEngine)

        // On a busy Mac the wait may pass before the click: it is then asked again.
        var tried = false
        for _ in 0..<20 where !tried {
            let deck = hosted(h.fleet)
            defer { deck.close() }
            await deck.settle { deck.middle(ofButton: "Stop web") != nil }
            let asked = ContinuousClock.now
            #expect(deck.press("Stop web"))
            await deck.settle { deck.middle(ofButton: "Cancel") != nil }
            let cancel = try #require(deck.middle(ofButton: "Cancel"))
            try deck.click(cancel)
            tried = asked.duration(to: .now) < RowStanding.wait
            guard tried else { continue }
            await deck.settle(for: 5)
            #expect(deck.middle(ofButton: "Cancel") != nil, "a click before the question stood still")
            try await h.eventually("a click answers it") {
                try? deck.click(cancel)
                return deck.middle(ofButton: "Cancel") == nil
            }
        }
        #expect(tried)
        await h.cleanUp()
    }

    /// A text shorter than the cap is as high as it is, and one past it scrolls inside the cap.
    @Test func aCappedTextIsAsHighAsItIsUpToItsCap() {
        func height(_ lines: Int) -> CGFloat {
            let text = Array(repeating: "x", count: lines).joined(separator: "\n")
            let words = OpticalLabel(text, lines: 0), hosted = HostedView(OpticalScroll(words, cap: 120), width: 200, fills: false)
            defer { hosted.close() }
            return hosted.views(OpticalScroll.self)[0].frame.height
        }
        #expect(height(1) < 30 && height(3) > height(1) && height(3) < 120)
        #expect(height(200) == 120)
    }
}
