import AppKit
import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The number beside the mark in the menu bar, and what VoiceOver reads for it.

@MainActor
private final class MenuBarFleetFixture {
    let harness: PresenterHarness
    let folder: URL
    let registry: HostRegistry
    let fleet: FleetStore

    var backend: TestPresenterBackend { harness.backend }
    var bridge: PresenterBridge { harness.bridge }

    init(remotes: [String] = ["devbox"]) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-menubar-\(UUID().uuidString)")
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

@Suite(.serialized) @MainActor struct MenuBarWaitingTests {
    let devbox = HostID.remote("devbox")

    /// What the panel under the menu bar item holds while it is open.
    private func hosted(_ fleet: FleetStore) -> HostedView {
        HostedView(Deck(ShellModel(fleet: fleet, shell: ShellState()), showWindow: {}, quit: {}), width: 340, fills: false)
    }

    @Test func theMenuBarCountsHeldRequestsAndLinksOfEveryServer() async throws {
        let f = try MenuBarFleetFixture()
        f.stageProjection(PresenterTestWire.projection(), on: .local)
        f.stageProjection(PresenterTestWire.projection(history: PresenterTestWire.historyHex(2)), on: devbox)
        #expect(MenuBarWaiting(fleet: f.fleet).badge == nil)
        #expect(MenuBarWaiting(fleet: f.fleet).accessibilityLabel == "Ravine")

        let localComp = PresenterTestWire.computerRow(id: 1, name: "api", networkMode: .limited)
        let remoteComp = PresenterTestWire.computerRow(id: 1, name: "api", networkMode: .limited)

        // A link alone shows a number.
        f.stageProjection(PresenterTestWire.projection(
            computers: [localComp],
            links: [PresenterTestWire.linkRow(id: 10, computer: 1)]
        ), on: .local)
        #expect(MenuBarWaiting(fleet: f.fleet).badge == "1")

        let remoteLinks = [
            PresenterTestWire.linkRow(id: 20, computer: 1),
            PresenterTestWire.linkRow(id: 21, computer: 1),
        ]
        let remoteAsks = [
            PresenterTestWire.askLine(computer: 1, line: 1, host: "registry.npmjs.org", path: "/left-pad"),
        ]
        f.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(2),
            computers: [remoteComp],
            links: remoteLinks,
            askLines: remoteAsks
        ), on: devbox)
        #expect(MenuBarWaiting(fleet: f.fleet).badge == "4")
        #expect(MenuBarWaiting(fleet: f.fleet).accessibilityLabel == "Ravine, 4 waiting")
        // The panel lists this Mac's links one by one, and says where the rest waits.
        #expect(MenuBarWaiting(fleet: f.fleet).places == [.init(host: devbox, text: "devbox: 1 held request, 2 links")])

        f.stageProjection(PresenterTestWire.projection(
            computers: [localComp],
            links: [PresenterTestWire.linkRow(id: 10, computer: 1)],
            askLines: [
                PresenterTestWire.askLine(computer: 1, line: 1, host: "api.github.com"),
                PresenterTestWire.askLine(computer: 1, line: 2, host: "example.com", path: "/longer"),
            ]
        ), on: .local)
        #expect(MenuBarWaiting(fleet: f.fleet).places.map(\.text) == ["This Mac: 2 held requests", "devbox: 1 held request, 2 links"])
        #expect(MenuBarWaiting(fleet: f.fleet).badge == "6")

        // Nothing of a server not reached can be answered: neither its requests nor its links.
        f.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(2),
            computers: [remoteComp],
            links: remoteLinks,
            askLines: remoteAsks
        ), on: devbox, phase: .disconnected)
        #expect(MenuBarWaiting(fleet: f.fleet).badge == "3")
        #expect(MenuBarWaiting(fleet: f.fleet).places.map(\.host) == [.local])
        await f.cleanUp()
    }

    /// The sidebar counts what the menu bar counts: a sign-in link waits as a held request does.
    @Test func theSidebarCountsLinksAsTheMenuBarDoes() async throws {
        let f = try MenuBarFleetFixture()
        f.stageProjection(PresenterTestWire.projection(), on: .local)
        f.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(2),
            computers: [PresenterTestWire.computerRow(id: 1, name: "api", networkMode: .limited)],
            links: [PresenterTestWire.linkRow(id: 1, computer: 1)]
        ), on: devbox)
        let sidebar = HostedView(HostSidebar(ShellModel(fleet: f.fleet, shell: ShellState())), width: HostSidebar.width, height: 500)
        #expect(await sidebar.settle { sidebar.reads("1 waiting") })
        sidebar.close()
        await f.cleanUp()
    }

    /// Ravine opens a link on the machine of the engine, which for a server is not this Mac.
    @Test func aLinkOfAServerIsNotOfferedToOpenHere() async throws {
        let f = try MenuBarFleetFixture()
        f.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "api", networkMode: .limited)],
            links: [PresenterTestWire.linkRow(id: 1, computer: 1)]
        ), on: .local)
        f.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(2),
            computers: [PresenterTestWire.computerRow(id: 1, name: "api", networkMode: .limited)],
            links: [PresenterTestWire.linkRow(id: 1, computer: 1)]
        ), on: devbox)
        for (host, opens) in [(HostID.local, true), (devbox, false)] {
            f.fleet.select(host: host)
            f.harness.sync()
            let strip = HostedView(WaitingStrip(ShellModel(fleet: f.fleet, shell: ShellState())), width: 900, height: 400, fills: false)
            #expect(await strip.settle { strip.middle(ofButton: "Deny") != nil })
            #expect((strip.middle(ofButton: "Open in browser") != nil) == opens)
            #expect(strip.reads("Ravine cannot open a link from devbox on this Mac yet.") == !opens)
            strip.close()
        }
        await f.cleanUp()
    }

    /// The panel lists what the number counts: with this Mac's engine gone, no link or request of
    /// it, though the last state the app read still holds both.
    @Test func nothingOfAnEngineThatIsGoneIsListedAsWaiting() async throws {
        let f = try MenuBarFleetFixture(remotes: [])
        let proj = PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "api", networkMode: .limited)],
            links: [PresenterTestWire.linkRow(id: 7, computer: 1)],
            askLines: [PresenterTestWire.askLine(computer: 1, line: 1, host: "api.github.com")]
        )
        f.stageProjection(proj, on: .local)
        let live = MenuBarWaiting(fleet: f.fleet)
        #expect(live.links.map(\.id) == [7])
        #expect(live.held == [1: 1])
        #expect(live.badge == "2")

        f.stageProjection(proj, on: .local, phase: .disconnected)
        #expect(f.bridge.projection?.links.count == 1)
        let gone = MenuBarWaiting(fleet: f.fleet)
        #expect(gone.badge == nil)
        #expect(gone.links.isEmpty)
        #expect(gone.held.isEmpty)
        #expect(gone.places.isEmpty)
        await f.cleanUp()
    }

    /// The window is closed, or shows a server: the panel enables fleet polling and advances the
    /// aperture clock when the next stratum change time passes.
    @Test func thePanelReadsAndAgesTheRecordsOfThisMac() async throws {
        let f = try MenuBarFleetFixture(remotes: [])
        f.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "web", state: .running, networkMode: .limited)]
        ), on: .local)
        let nextNs = GrainBenchClock.nowNs() + 120_000_000
        f.backend.modifyRecord(computer: 1) { record in
            record.stratum = (
                PresenterStratumCounts(ofKind: [0, 0, 0, 0, 1, 0, 0, 0], total: 1, overflow: 0, nextChangeNs: nextNs, isIdle: false, hasGap: false),
                [PresenterParticle(seq: 10_000, computer: 1, u: 0.34, v: 0, kind: UInt32(ApertureKind.denied.rawValue), summary: "pypi.org")]
            )
        }
        let tickBefore = FleetFollow.clock.tick
        let deck = hosted(f.fleet)
        try await waitUntil("deck enables fleet polling", timeout: .seconds(2)) { f.bridge.view.pollsFleet }
        try await waitUntil("aperture clock advances past nextChangeNs", timeout: .seconds(2)) {
            FleetFollow.clock.tick > tickBefore
        }
        deck.close()
        await f.cleanUp()
    }

    /// The panel closes while the window reads the records of a server, and the window after it: nothing reads
    /// them on, whichever server is shown next.
    @Test func nothingReadsTheRecordsOnceThePanelAndTheWindowClosed() async throws {
        let f = try MenuBarFleetFixture()
        f.stageProjection(PresenterTestWire.projection(computers: [PresenterTestWire.computerRow(id: 1, name: "web")]), on: .local)
        f.stageProjection(PresenterTestWire.projection(history: PresenterTestWire.historyHex(2)), on: devbox)
        f.fleet.select(host: devbox)
        f.fleet.sync()
        let reads = ShellModel(fleet: f.fleet, shell: ShellState())
        let ofTheWindow = followRecords(
            bridge: { reads.bridge }, host: { reads.host }, isShown: { true })
        try await waitUntil("the window reads", timeout: .seconds(2)) { f.bridge.view.pollsFleet }
        let deck = hosted(f.fleet)
        for _ in 0..<20 { await Task.yield() }
        deck.close()
        for _ in 0..<20 { await Task.yield() }
        #expect(f.bridge.view.pollsFleet, "the window still reads")

        for task in ofTheWindow { task.cancel() }
        try await waitUntil("nothing reads", timeout: .seconds(2)) { !f.bridge.view.pollsFleet }
        for host in [HostID.local, devbox] {
            f.fleet.select(host: host)
            try f.fleet.window(for: host).syncView(to: f.bridge, host: host)
            #expect(f.bridge.shownHost == host && !f.bridge.view.pollsFleet, "\(host)")
        }
        await f.cleanUp()
    }

    /// The panel is about this Mac whatever server the window shows: its links keep their answers, and a row says
    /// what its computer or link is at, and why the last thing asked of it was not done.
    @Test func thePanelIsAboutThisMacWhileAServerIsShown() async throws {
        let f = try MenuBarFleetFixture()
        let web = PresenterTestWire.computerRow(id: 1, name: "web", state: .running, networkMode: .limited)
        f.stageProjection(PresenterTestWire.projection(computers: [web], links: [PresenterTestWire.linkRow(id: 7, computer: 1)]), on: .local)
        f.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(2), computers: [PresenterTestWire.computerRow(id: 1, name: "far", state: .running)],
            links: [PresenterTestWire.linkRow(id: 7, computer: 1)]), on: devbox)
        f.fleet.select(host: devbox)
        f.fleet.sync()
        #expect(f.bridge.shownHost == devbox)
        let asked = MenuBarWaiting(fleet: f.fleet)
        #expect(asked.links.map(\.id) == [7] && asked.badge == "2")
        #expect(asked.places == [.init(host: devbox, text: "devbox: 1 link")])

        let deck = hosted(f.fleet)
        #expect(await deck.settle { deck.button("Deny") != nil && deck.button("Open in browser") != nil && deck.button("Pause web") != nil })
        #expect(deck.button("Deny")?.isEnabled == true)
        #expect(deck.press("Deny"))
        let sent = f.backend.recordedActions.last
        #expect(sent?.host == f.harness.hostIndex(of: .local) && sent?.history == PresenterTestWire.historyHex(1))
        #expect(sent?.data.flatMap(UserAction.init(engineCall:))?.kind == .denyLink)

        func stage(underWay: [JSONValue] = [], ended: [JSONValue] = [], on host: HostID) {
            f.backend.stageActions(.members([
                "v": .int(10), "under_way": .array(underWay), "ended": .array(ended), "sequences": .array([]), "imports": .array([]),
                "failed": .array([]), "jobs": .array([]),
            ]), host: f.harness.hostIndex(of: host))
            f.fleet.sync()
        }
        func action(_ id: UInt64, _ of: UserAction, end code: Int64? = nil) -> JSONValue {
            .members(["id": .uint(id), "call": of.engineCall, "phase": .string("sending")].merging(
                code.map { ["end": .string("refused"), "code": .int($0), "is_past": .bool(false)] } ?? [:]) { $1 })
        }
        // What the server shown is at says nothing of this Mac, which numbers its own alike.
        stage(underWay: [action(1, .denyLink(link: 7)), action(2, .pause(computer: 1))], on: devbox)
        await deck.settle(for: 5)
        #expect(deck.button("Deny")?.isEnabled == true && deck.button("Pause web") != nil)

        stage(underWay: [action(3, .denyLink(link: 7)), action(4, .pause(computer: 1))], on: .local)
        #expect(await deck.settle { deck.button("Deny")?.isEnabled == false && deck.button("Pause web") == nil })

        let why = Int64(RavineErrorCode.operationUnderWay.rawCode)
        stage(ended: [action(3, .denyLink(link: 7), end: why), action(4, .pause(computer: 1), end: why)], on: .local)
        #expect(await deck.settle { deck.button("Deny")?.isEnabled == true && deck.button("Pause web") != nil })
        let link = try #require(f.bridge.lastProblem(.link(7), on: .local)), computer = try #require(f.bridge.lastProblem(.computer(1), on: .local))
        #expect(deck.reads(link) && deck.reads(computer))
        deck.close()
        await f.cleanUp()
    }

    /// The longest link a program may ask to open, whose host is not plain, is written whole: what is
    /// under it, its answers among them, stays on a small screen.
    @Test func theLongestLinkLeavesItsAnswersOnScreen() async throws {
        let f = try MenuBarFleetFixture(remotes: [])
        let web = PresenterTestWire.computerRow(id: 1, name: "web", networkMode: .limited)
        f.stageProjection(PresenterTestWire.projection(computers: [web]), on: .local)
        func height() -> CGFloat {
            let deck = Deck(ShellModel(fleet: f.fleet, shell: ShellState()), showWindow: {}, quit: {})
            deck.layoutSubtreeIfNeeded()
            return deck.fittingSize.height
        }
        let without = height()
        let start = "https://example.com/@"
        let first = PresenterTestWire.linkRow(id: 1, computer: 1, url: start + String(repeating: "a", count: 3_072 - start.count))
        f.stageProjection(PresenterTestWire.projection(computers: [web], links: [first]), on: .local)
        #expect(height() > without + 120 && height() < without + 300, "\(without) then \(height())")

        // As many as the panel lists, each with a query: the computers and Quit stay under them.
        var links = [first]
        for n in 0..<4 {
            let prefix = "https://example.com/@?n=\(n)&q="
            links.append(PresenterTestWire.linkRow(id: UInt64(2 + n), computer: 1, url: prefix + String(repeating: "a", count: 3_072 - prefix.count)))
        }
        f.stageProjection(PresenterTestWire.projection(computers: [web], links: links), on: .local)
        #expect(height() < without + 400, "\(without) then \(height())")
        await f.cleanUp()
    }

    /// The computers of the panel change place as their programs ask for something: a click on the way to the
    /// button of one lands on no other's, which waits until it stood still, as the answers of a link do.
    @Test func aComputersButtonsTakeNoClickUntilTheyStoodStill() async throws {
        let f = try MenuBarFleetFixture(remotes: [])
        f.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "web", state: .running, networkMode: .limited)]
        ), on: .local)

        // On a busy Mac the wait may pass before the click: the panel then opens again.
        var tried = false
        for _ in 0..<20 where !tried {
            f.backend.clearRecordedActions()
            let opened = ContinuousClock.now
            let deck = hosted(f.fleet)
            defer { deck.close() }
            await deck.settle { deck.middle(ofButton: "Pause web") != nil }
            let pause = try #require(deck.middle(ofButton: "Pause web"))
            try deck.click(pause)
            let sentPause = f.backend.recordedActions.contains { $0.kind == "call" }
            tried = opened.duration(to: .now) < RowStanding.wait
            if tried { #expect(!sentPause, "a click before the row stood still") }
            guard tried, !sentPause else { continue }
            try await waitUntil("a click pauses it") {
                try? deck.click(pause)
                return f.backend.recordedActions.contains { $0.kind == "call" }
            }
        }
        #expect(tried)
        await f.cleanUp()
    }

    /// The question of a Stop stands among rows that move: its Stop is not pressed by a click meant for a row that
    /// was there a moment ago.
    @Test func theQuestionOfAStopTakesNoClickUntilItStoodStill() async throws {
        let f = try MenuBarFleetFixture(remotes: [])
        f.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "web", state: .running, networkMode: .limited)]
        ), on: .local)

        // On a busy Mac the wait may pass before the click: it is then asked again.
        var tried = false
        for _ in 0..<20 where !tried {
            let deck = hosted(f.fleet)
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
            try await waitUntil("a click answers it") {
                try? deck.click(cancel)
                return deck.middle(ofButton: "Cancel") == nil
            }
        }
        #expect(tried)
        await f.cleanUp()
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
