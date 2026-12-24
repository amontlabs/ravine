import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// A computer its helper paused for the disk under it: where the app says so, and how often.
@MainActor
@Suite(.serialized) struct PausedForDiskTests {
    /// A store that follows an engine with one computer that runs.
    private func running(_ name: String = "work") async throws -> (Harness, UInt64) {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer(name)
        try await go(h, .start(computer: c))
        return (h, c)
    }

    /// Carries `action` out to its end.
    private func go(_ h: Harness, _ action: UserAction) async throws {
        h.engine.autoFinish = true
        await h.store.submitAnswered(action)
        h.engine.autoFinish = false
        try await h.converge("\(action.kind)")
    }

    private func pause(_ h: Harness, _ c: UInt64, _ cause: PauseCause = .diskFull) async throws {
        h.engine.pauseForDisk(c, cause)
        try await h.converge("paused by its helper")
    }

    private func notices(_ h: Harness) -> [ToastItem] { h.store.toasts.items.filter { $0.about != nil } }

    @Test func aPauseNobodyAskedForGivesOneNoticeThatGoesOnceItIsResumed() async throws {
        let (h, c) = try await running()
        #expect(notices(h).isEmpty)
        try await pause(h, c)
        let notice = try #require(notices(h).first)
        #expect(notices(h).count == 1)
        #expect(notice.kind == .warning)
        #expect(notice.about == .paused(computer: c))
        #expect(notice.message == "work was paused: this Mac's disk was full. Resume it once there is room.")
        #expect(h.store.projection?.computer(c)?.stateWord == "Paused: disk full")
        #expect(h.store.fleetSummary.computers.first?.stateWord == "Paused: disk full")

        // What else happens tells it no second time, and a pause of yours tells none.
        let other = try await h.setUpComputer("other")
        try await go(h, .start(computer: other))
        try await go(h, .pause(computer: other))
        #expect(notices(h).map(\.id) == [notice.id])
        #expect(h.store.projection?.computer(other)?.stateWord == "Paused")

        try await go(h, .resume(computer: c))
        #expect(notices(h).isEmpty)
        #expect(h.store.projection?.computer(c)?.stateWord == "Running")

        // Its disk full again is a pause of its own.
        try await pause(h, c)
        #expect(notices(h).count == 1 && notices(h).first?.id != notice.id)
        await h.stop()
    }

    @Test func anEngineReachedAgainTellsNoPauseTwice() async throws {
        let (h, c) = try await running()
        try await pause(h, c)
        let notice = try #require(notices(h).first)
        h.engine.crash()
        try await h.eventually("disconnected") { h.disconnected }
        h.engine.restart()
        try await h.converge("reached again")
        #expect(notices(h).map(\.id) == [notice.id])

        // Nor once it was closed.
        h.store.dismissToast(notice.id)
        h.engine.crash()
        try await h.eventually("disconnected") { h.disconnected }
        h.engine.restart()
        try await h.converge("reached again")
        #expect(notices(h).isEmpty)
        await h.stop()
    }

    /// Resumed and paused again by another client while the app is away: the two states the app sees
    /// are the same, and the record says that it is another pause.
    @Test func aSecondPauseWhileTheAppIsAwayIsToldThoughTheFirstNoticeWasClosed() async throws {
        let (h, c) = try await running()
        try await pause(h, c)
        h.store.dismissToast(try #require(notices(h).first).id)
        h.engine.crash()
        try await h.eventually("disconnected") { h.disconnected }
        h.engine.resumedByAnother(c, thenPaused: .diskFull)
        h.engine.restart()
        try await h.converge("reached again")
        try await h.eventually("the second pause told") { notices(h).count == 1 }
        #expect(h.store.projection?.computer(c)?.stateWord == "Paused: disk full")

        // Told once: neither the record read again nor another connection tells it anew.
        h.store.dismissToast(try #require(notices(h).first).id)
        h.engine.crash()
        try await h.eventually("disconnected") { h.disconnected }
        h.engine.restart()
        try await h.converge("reached again")
        try await h.eventually("its record read again") { h.store.recordsByComputer[c]?.isLoading == false }
        #expect(notices(h).isEmpty)

        // Both in one batch of events, while the app follows: it is another pause too.
        h.engine.resumedByAnother(c, thenPaused: .diskFailed)
        try await h.converge("resumed and paused at once")
        #expect(notices(h).map(\.message) == ["work was paused: this Mac's disk gave an error. Resume it to try again."])
        await h.stop()
    }

    @Test func aPauseFromBeforeTheAppOpenedIsTold() async throws {
        let (h, c) = try await running()
        await h.stop()
        h.engine.pauseForDisk(c, .diskFailed)
        let opened = Harness(engine: h.engine)
        try await opened.start()
        #expect(notices(opened).map(\.message) == ["work was paused: this Mac's disk gave an error. Resume it to try again."])
        #expect(opened.store.projection?.computer(c)?.stateWord == "Paused: disk error")
        await opened.stop()
    }

    @Test func aResumeThatFailsLeavesTheNoticeAndTheReason() async throws {
        let (h, c) = try await running()
        try await pause(h, c)
        let notice = try #require(notices(h).first)
        h.engine.locked { h.engine.autoOutcome = .failed(.driverFailed) }
        try await go(h, .resume(computer: c))
        #expect(h.store.projection?.computer(c)?.stateWord == "Paused: disk full")
        #expect(notices(h).map(\.id) == [notice.id])
        await h.stop()
    }

    @Test func aComputerStoppedOrDroppedLeavesNoNotice() async throws {
        let (h, c) = try await running()
        try await pause(h, c)
        try await go(h, .stop(computer: c))
        #expect(notices(h).isEmpty)
        await h.stop()
    }

    /// A pause on a server is told whichever server the window shows, and resumed from there.
    @Test func aPauseOnAServerThatIsNotSelectedIsTold() async throws {
        let h = try FleetHarness()
        let devbox = HostID.remote("devbox")
        let remote = h.remote()
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.settle(devbox, remote, "devbox live")
        try await h.run(.setUpComputer(name: "build", networkMode: .limited), on: devbox, remote)
        let c = try #require(remote.currentState.computers.first?.id)
        try await h.run(.start(computer: c), on: devbox, remote)
        #expect(h.fleet.selectedHost == .local)
        remote.pauseForDisk(c, .diskFull)
        try await h.settle(devbox, remote, "build paused")
        let notice = try #require(h.fleet.notices.first)
        #expect(h.fleet.notices.count == 1)
        #expect(notice.host == devbox)
        #expect(notice.item.message == "build was paused: the disk of devbox was full. Resume it once there is room.")
        let row = try #require(h.fleet.groups.flatMap(\.computers).first { $0.ref.host == devbox })
        #expect(row.spokenLabel == "build.devbox, Paused: disk full")

        // Its server selected, it is told once all the same. What else that server's store says is
        // told only there.
        h.fleet.select(host: devbox)
        #expect(h.fleet.notices == [notice])
        await h.fleet.selectedStore.submitAnswered(.resume(computer: 999_999))
        #expect(h.fleet.notices.count == 2)
        h.fleet.select(host: .local)
        #expect(h.fleet.notices == [notice])
        try await h.run(.resume(computer: c), on: devbox, remote)
        #expect(h.fleet.notices.isEmpty)
        await h.cleanUp()
    }

    /// The panel lists eight computers: one that needs you is never among "1 more in Overview".
    @Test func theMenuBarsPanelListsFirstTheComputersThatNeedYou() async throws {
        let h = Harness()
        try await h.start()
        var ids: [UInt64] = []
        for n in 1...10 { ids.append(try await h.setUpComputer("c\(n)")) }
        for c in [ids[8], ids[9]] { try await go(h, .start(computer: c)) }
        try await pause(h, ids[9])
        _ = try #require(h.engine.requestLink(ids[8]))
        try await h.converge("a link asked")
        let peers = h.store.fleetSummary.computers
        #expect(peers.map(\.id) == ids)
        #expect(Deck.ordered(peers, held: [:]).map(\.id) == [ids[8], ids[9]] + ids[0..<8])
        #expect(Deck.ordered(peers, held: [ids[3]: 1]).map(\.id).prefix(3) == [ids[3], ids[8], ids[9]])
        await h.stop()
    }

    @Test func aServersPauseNamesTheServer() {
        #expect(UserText.paused("work", for: .diskFull, on: .remote("mini"))
            == "work was paused: the disk of mini was full. Resume it once there is room.")
    }

    @Test func aNewerNoticeOfOneComputerTakesTheOlderOnesPlace() {
        var queue = ToastQueue()
        queue.push(.warning, "a", about: .paused(computer: 1))
        queue.push(.info, "b")
        queue.push(.warning, "c", about: .paused(computer: 2))
        queue.push(.warning, "d", about: .paused(computer: 1))
        #expect(queue.items.map(\.message) == ["b", "c", "d"])
        queue.keep { $0 == .paused(computer: 1) }
        #expect(queue.items.map(\.message) == ["b", "d"])
    }

    /// The notice of a pause asks for something, and stays while there is another to take away.
    @Test func noticesThatOnlySayWhatHappenedGoFirst() {
        var queue = ToastQueue()
        queue.push(.warning, "work", about: .paused(computer: 1))
        for i in 0..<9 { queue.push(.info, "notice \(i)") }
        #expect(queue.items.map(\.message) == ["work", "notice 5", "notice 6", "notice 7", "notice 8"])
        for c in UInt64(2)...6 { queue.push(.warning, "computer \(c)", about: .paused(computer: c)) }
        #expect(queue.items.map(\.message) == (2...6).map { "computer \($0)" })
        queue.push(.error, "failed")
        #expect(queue.items.map(\.message) == (3...6).map { "computer \($0)" } + ["failed"])
    }

    /// Beside its mark, the cause is read whole in the narrowest cap the workspace has.
    @Test func theCauseFitsBesideItsMarkInTheWorkspace() async throws {
        for cause in PauseCause.allCases {
            let (h, c) = try await running()
            try await pause(h, c, cause)
            let words = ComputerState.paused.wordBesideMark(cause)
            for width in [Metrics.narrowBreakpoint - 1, 1_260] {
                let spine = SpineView(h.store, ShellState(), c)
                let hosted = HostedView(spine, width: width, height: DesignTokens.Layout.spineHeight)
                #expect(await hosted.settle { spine.word.text == words })
                #expect(spine.word.frame.width >= spine.word.intrinsicContentSize.width, "\(words) is cut at \(width)")
                #expect(!spine.word.isHiddenOrHasHiddenAncestor && spine.word.toolTip == ComputerState.paused.workbenchWord(cause))
                hosted.close()
            }
            await h.stop()
        }
        // The mark says nothing of why: with no cause the word is the state's own.
        #expect(ComputerState.paused.wordBesideMark(nil) == DesignCopy.StateWord.paused)
        for state in ComputerState.allCases where state != .paused {
            #expect(state.wordBesideMark(.diskFull) == state.workbenchWord(.diskFull))
        }
    }

    /// The state's own words are made with the words History and the notices use.
    @Test func theWordsOfAPauseAreTheSameEverywhere() {
        for cause in PauseCause.allCases {
            #expect(DesignCopy.StateWord.paused(cause) == "\(DesignCopy.StateWord.paused): \(UserText.why(cause))")
            #expect(ComputerState.paused.title(cause) == ComputerState.paused.workbenchWord(cause))
            #expect(ComputerState.paused.wordBesideMark(cause).lowercased() == UserText.why(cause))
            // An operation on it is what its state says, whatever paused it.
            #expect(ComputerState.stopping.workbenchWord(cause) == ComputerState.stopping.workbenchWord(nil))
        }
        #expect(DesignCopy.StateWord.paused(nil) == DesignCopy.StateWord.paused)
    }
}
