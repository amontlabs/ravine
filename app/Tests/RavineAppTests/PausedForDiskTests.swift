import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// A computer its helper paused for the disk under it: where the app says so, and how often.
@MainActor
@Suite(.serialized) struct PausedForDiskTests {
    private static let history = PresenterTestWire.historyHex(1)

    /// A harness with one computer `work` running.
    private func running(_ name: String = "work") throws -> (PresenterHarness, UInt64) {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, seq: 1,
            computers: [PresenterTestWire.computerRow(id: c, name: name, state: .running, networkMode: .limited)]))
        return (h, c)
    }

    private func stageState(
        _ h: PresenterHarness, _ c: UInt64, name: String = "work", state: ComputerState, cause: PauseCause? = nil,
        seq: UInt64, extra: [JSONValue] = [], phase: PresenterHost.Phase = .live
    ) {
        let main = PresenterTestWire.computerRow(id: c, name: name, state: state, networkMode: .limited, pauseCause: cause)
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, seq: seq, computers: [main] + extra), phase: phase)
    }

    private func notices(_ h: PresenterHarness) -> [ToastItem] { h.window.toasts.items.filter { $0.about != nil } }

    @Test func aPauseNobodyAskedForGivesOneNoticeThatGoesOnceItIsResumed() async throws {
        let (h, c) = try running()
        #expect(notices(h).isEmpty)
        stageState(h, c, state: .paused, cause: .diskFull, seq: 2)
        let notice = try #require(notices(h).first)
        #expect(notices(h).count == 1)
        #expect(notice.kind == .warning)
        #expect(notice.about == .paused(computer: c))
        #expect(notice.message == "work was paused: this Mac's disk was full. Resume it once there is room.")
        #expect(h.bridge.projection?.computer(c)?.stateWord == "Paused: disk full")
        #expect(h.bridge.fleetSummary.computers.first?.stateWord == "Paused: disk full")

        // What else happens tells it no second time, and a pause of yours tells none.
        let other = PresenterTestWire.computerRow(id: 2, name: "other", state: .paused, networkMode: .limited, pauseCause: nil)
        stageState(h, c, state: .paused, cause: .diskFull, seq: 3, extra: [other])
        #expect(notices(h).map(\.id) == [notice.id])
        #expect(h.bridge.projection?.computer(2)?.stateWord == "Paused")

        stageState(h, c, state: .running, cause: nil, seq: 4, extra: [other])
        #expect(notices(h).isEmpty)
        #expect(h.bridge.projection?.computer(c)?.stateWord == "Running")

        // Its disk full again is a pause of its own.
        stageState(h, c, state: .paused, cause: .diskFull, seq: 5, extra: [other])
        #expect(notices(h).count == 1 && notices(h).first?.id != notice.id)
        await h.close()
    }

    @Test func anEngineReachedAgainTellsNoPauseTwice() async throws {
        let (h, c) = try running()
        stageState(h, c, state: .paused, cause: .diskFull, seq: 2)
        let notice = try #require(notices(h).first)
        stageState(h, c, state: .paused, cause: .diskFull, seq: 2, phase: .disconnected)
        stageState(h, c, state: .paused, cause: .diskFull, seq: 2, phase: .live)
        #expect(notices(h).map(\.id) == [notice.id])

        // Nor once it was closed.
        h.window.dismissToast(notice.id)
        stageState(h, c, state: .paused, cause: .diskFull, seq: 2, phase: .disconnected)
        stageState(h, c, state: .paused, cause: .diskFull, seq: 2, phase: .live)
        #expect(notices(h).isEmpty)
        await h.close()
    }

    /// A pause after a resume or with a new cause is told again even after the first notice was closed.
    @Test func aSecondPauseIsToldThoughTheFirstNoticeWasClosed() async throws {
        let (h, c) = try running()
        stageState(h, c, state: .paused, cause: .diskFull, seq: 2)
        h.window.dismissToast(try #require(notices(h).first).id)
        #expect(notices(h).isEmpty)

        // Resumed and paused again: a new notice appears.
        stageState(h, c, state: .running, cause: nil, seq: 3)
        stageState(h, c, state: .paused, cause: .diskFull, seq: 4)
        #expect(notices(h).count == 1)
        #expect(h.bridge.projection?.computer(c)?.stateWord == "Paused: disk full")

        // Dismissed and reconnected without change: not told anew.
        h.window.dismissToast(try #require(notices(h).first).id)
        stageState(h, c, state: .paused, cause: .diskFull, seq: 4, phase: .disconnected)
        stageState(h, c, state: .paused, cause: .diskFull, seq: 4, phase: .live)
        #expect(notices(h).isEmpty)

        // A new cause in one batch: told with the new cause's words.
        stageState(h, c, state: .paused, cause: .diskFailed, seq: 5)
        #expect(notices(h).map(\.message) == ["work was paused: this Mac's disk gave an error. Resume it to try again."])
        await h.close()
    }

    @Test func aPauseFromBeforeTheAppOpenedIsTold() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        stageState(h, c, state: .paused, cause: .diskFailed, seq: 2)
        #expect(notices(h).map(\.message) == ["work was paused: this Mac's disk gave an error. Resume it to try again."])
        #expect(h.bridge.projection?.computer(c)?.stateWord == "Paused: disk error")
        await h.close()
    }

    @Test func aResumeThatFailsLeavesTheNoticeAndTheReason() async throws {
        let (h, c) = try running()
        stageState(h, c, state: .paused, cause: .diskFull, seq: 2)
        let notice = try #require(notices(h).first)
        // Resume fails: computer remains paused with `.diskFull`.
        h.backend.stageActions(.members([
            "v": .int(10), "under_way": .array([]),
            "ended": .array([.members([
                "id": .uint(1), "call": UserAction.resume(computer: c).engineCall, "phase": .string("accepted"),
                "end": .string("failed"), "code": .int(Int64(RavineErrorCode.driverFailed.rawCode)), "is_past": .bool(false),
            ])]),
            "sequences": .array([]), "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]))
        stageState(h, c, state: .paused, cause: .diskFull, seq: 3)
        #expect(h.bridge.projection?.computer(c)?.stateWord == "Paused: disk full")
        #expect(notices(h).map(\.id) == [notice.id])
        await h.close()
    }

    @Test func aComputerStoppedOrDroppedLeavesNoNotice() async throws {
        let (h, c) = try running()
        stageState(h, c, state: .paused, cause: .diskFull, seq: 2)
        #expect(notices(h).count == 1)
        stageState(h, c, state: .stopped, cause: nil, seq: 3)
        #expect(notices(h).isEmpty)
        await h.close()
    }

    /// A pause on a server is told whichever server the window shows, and resumed from there.
    @Test func aPauseOnAServerThatIsNotSelectedIsTold() async throws {
        let h = try FleetHarness()
        let devbox = HostID.remote("devbox")
        let devIdx = try #require(h.sim.index(of: devbox))
        let devHistory = PresenterTestWire.historyHex(UInt64(devIdx + 1))
        let c: UInt64 = 1
        h.sim.setComputer(.init(id: c, name: "build", state: .running, networkMode: .limited), on: devbox, notify: false)
        h.sync()
        #expect(h.fleet.selectedHost == .local)

        h.sim.setComputer(.init(id: c, name: "build", state: .paused, networkMode: .limited, pauseCause: .diskFull), on: devbox, notify: false)
        h.sync()

        let notice = try #require(h.fleet.notices.first)
        #expect(h.fleet.notices.count == 1)
        #expect(notice.host == devbox)
        #expect(notice.item.message == "build was paused: the disk of devbox was full. Resume it once there is room.")
        let row = try #require(h.fleet.groups.flatMap(\.computers).first { $0.ref.host == devbox })
        #expect(row.spokenLabel == "build.devbox, Paused: disk full")

        // Its server selected, it is told once all the same. What else that server's window says is
        // told only there.
        h.fleet.select(host: devbox)
        h.sync()
        #expect(h.fleet.notices.count == 1 && h.fleet.notices.first?.host == devbox && h.fleet.notices.first?.item.message == notice.item.message)
        h.sim.setNextFailCode(.unknownComputer, on: devbox)
        _ = h.bridge.send(.resume(computer: 999_999), on: devbox, window: h.fleet.window(for: devbox), history: devHistory)
        h.sync()
        #expect(h.fleet.notices.count == 2)
        h.fleet.select(host: .local)
        h.sync()
        #expect(h.fleet.notices.count == 1 && h.fleet.notices.first?.host == devbox && h.fleet.notices.first?.item.message == notice.item.message)

        h.sim.setComputer(.init(id: c, name: "build", state: .running, networkMode: .limited, pauseCause: nil), on: devbox, notify: false)
        h.sync()
        #expect(h.fleet.notices.isEmpty)
        await h.cleanUp()
    }

    /// The panel lists eight computers: one that needs you is never among "1 more in Overview".
    @Test func theMenuBarsPanelListsFirstTheComputersThatNeedYou() async throws {
        let h = try PresenterHarness()
        let ids: [UInt64] = Array(1...10)
        let computers = ids.map { id -> JSONValue in
            if id == 9 {
                return PresenterTestWire.computerRow(id: id, name: "c\(id)", state: .running, networkMode: .limited)
            }
            if id == 10 {
                return PresenterTestWire.computerRow(id: id, name: "c\(id)", state: .paused, networkMode: .limited, pauseCause: .diskFull)
            }
            return PresenterTestWire.computerRow(id: id, name: "c\(id)", state: .stopped, networkMode: .limited)
        }
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, seq: 2, computers: computers,
            links: [PresenterTestWire.linkRow(id: 1, computer: 9)]))
        let peers = h.bridge.fleetSummary.computers
        #expect(peers.map(\.id) == ids)
        #expect(Deck.ordered(peers, held: [:]).map(\.id) == [ids[8], ids[9]] + ids[0..<8])
        #expect(Deck.ordered(peers, held: [ids[3]: 1]).map(\.id).prefix(3) == [ids[3], ids[8], ids[9]])
        await h.close()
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
            let (h, c) = try running()
            stageState(h, c, state: .paused, cause: cause, seq: 2)
            let words = ComputerState.paused.wordBesideMark(cause)
            for width in [Metrics.narrowBreakpoint - 1, 1_260] {
                let spine = SpineView(h.bridge, h.window, ShellState(), c)
                let hosted = HostedView(spine, width: width, height: DesignTokens.Layout.spineHeight)
                #expect(await hosted.settle { spine.word.text == words })
                #expect(spine.word.frame.width >= spine.word.intrinsicContentSize.width, "\(words) is cut at \(width)")
                #expect(!spine.word.isHiddenOrHasHiddenAncestor && spine.word.toolTip == ComputerState.paused.workbenchWord(cause))
                hosted.close()
            }
            await h.close()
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
