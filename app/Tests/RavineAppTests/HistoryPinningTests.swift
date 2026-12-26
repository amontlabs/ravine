import Foundation
import os
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// A rebuilt engine numbers its computers, secrets, checkpoints, links and ports from 1 again, so
// a number read in one history names another thing in the next. What a view asks for in one
// history is never carried out in another: the store refuses an action that names a number of
// another history, every form and button passes the history it was drawn in, and a pick made in
// one history is no pick in the next.

@MainActor
@Suite struct HistoryPinningTests {
    /// Installs Zig's `NoCrossHistoryMutation` check on `h.backend` and returns the old history,
    /// new history, and computer ID that both histories share.
    func rebuilt(_ h: PresenterHarness) throws -> (before: String, now: String, computer: UInt64) {
        let c: UInt64 = 1
        let before = PresenterTestWire.historyHex(1)
        let now = PresenterTestWire.historyHex(2)
        h.stageProjection(PresenterTestWire.projection(
            history: before,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running)]))
        h.stageProjection(PresenterTestWire.projection(
            history: now,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running)]))
        #expect(h.bridge.projection?.history == now && now != before)
        #expect(h.bridge.projection?.computer(c) != nil, "the new history has no computer \(c)")

        let nextId = OSAllocatedUnfairLock(initialState: UInt64(1))
        h.backend.setActHandler { recorded, _ throws(RavineError) in
            if recorded.kind == "call", let call = recorded.data, let action = UserAction(engineCall: call),
               action.namesByNumber, let seen = recorded.history, seen != now
            {
                throw .failed(.historyChanged, message: "history_changed")
            }
            let id = nextId.withLock { v in defer { v += 1 }; return v }
            return .queued(id)
        }
        return (before, now, c)
    }

    /// What was offered with no history named computers nobody can place: it is refused like one of the history
    /// before. A check and a dismissal of that history are, too, and the reason of any other refusal is kept.
    @Test func nothingIsAskedOfAnotherHistoryOrOfNone() async throws {
        let h = try PresenterHarness()
        let (before, now, c) = try rebuilt(h)
        h.backend.setActHandler(nil)
        h.backend.clearRecordedActions()
        for kind in [UserAction.Kind.stop, .drop] {
            #expect(DestructiveConfirmation(kind: kind, computer: c, history: nil).send(in: h.bridge) == .notStarted(.otherHistory))
        }
        for history in [before, nil] {
            #expect(h.bridge.send(.pause(computer: c), window: h.window, history: history) == .notStarted(.otherHistory))
        }
        #expect(h.window.toasts.items.last?.message == UserText.otherHistory)
        #expect(throws: RavineError.failed(.historyChanged, message: "dismiss_import")) { try h.bridge.dismissImport(computer: c, history: before) }
        #expect(h.backend.recordedActions.isEmpty)
        do throws(RavineError) {
            try h.bridge.verifyRecord(computer: c, history: before)
            Issue.record("a record of the history before was checked")
        } catch { #expect(error.code == .historyChanged) }
        #expect(h.backend.verifiedRecords.isEmpty)

        try h.bridge.dismissImport(computer: c, history: now)
        try h.bridge.verifyRecord(computer: c, history: now)
        #expect(h.backend.recordedActions.filter { $0.kind == "dismiss_import" }.map(\.history) == [now])
        #expect(h.backend.verifiedRecords.map(\.computer) == [c])

        h.backend.setActHandler { _, _ throws(RavineError) in throw .failed(.tableFull, message: "") }
        let refused = DestructiveConfirmation(kind: .stop, computer: c, history: now).send(in: h.bridge)
        #expect(refused == .notStarted(.refused(.failed(.tableFull, message: ""))))
        #expect(NotStarted.refused(.failed(.tableFull, message: "")).text != UserText.otherHistory)
        await h.close()
    }

    @Test func anActionThatNamesANumberIsSentOnlyInTheHistoryItWasAskedIn() async throws {
        let h = try PresenterHarness()
        let (before, now, c) = try rebuilt(h)

        #expect(try h.bridge.act(.drop(computer: c), history: before) == .notStarted(.otherHistory))
        #expect(try h.bridge.act(.allowHost(computer: c, host: "api.example.com"), history: before) == .notStarted(.otherHistory))
        #expect(h.bridge.actions.isEmpty)

        // In the history shown it is sent; one that names no number is sent in any.
        let stop = try h.bridge.act(.stop(computer: c), history: now)
        let setup = try h.bridge.act(.setUpComputer(name: "made-anew", networkMode: .open), history: before)
        if case .started = stop {} else { Issue.record("expected stop to start in current history, got \(stop)") }
        if case .started = setup {} else { Issue.record("expected setUpComputer to start in any history, got \(setup)") }
        await h.close()
    }

    @Test func aRevertOfAnotherHistoryIsNotSent() async throws {
        let h = try PresenterHarness()
        let (before, _, c) = try rebuilt(h)
        let revert = HistoryRevertAction(history: before, call: .setNetworkMode(computer: c, mode: .limited))
        #expect(try h.bridge.submitRevert(revert) == .notStarted(.otherHistory))
        #expect(h.bridge.actions.isEmpty)
        await h.close()
    }

    // -----------------------------------------------------------------------------------------
    // A pick
    // -----------------------------------------------------------------------------------------

    @Test func aPickIsReadOnlyInTheHistoryItWasMadeIn() {
        var pick = HistoryPick<UInt64>()
        #expect(pick.value(in: "a") == nil)
        pick.set(2, in: "a")
        #expect(pick.value(in: "a") == 2)
        // The next history has a computer 2 too: it is not the one picked.
        #expect(pick.value(in: "b") == nil)
        #expect(pick.value(in: nil) == nil)
        // Picked again in the new history, it is that history's.
        pick.set(2, in: "b")
        #expect(pick.value(in: "b") == 2 && pick.value(in: "a") == nil)
        pick.set(nil, in: "b")
        #expect(pick.value(in: "b") == nil)
        // With no history shown, nothing can be picked.
        pick.set(3, in: nil)
        #expect(pick.value(in: nil) == nil && pick.value(in: "b") == nil)
    }

    @Test func aTimelinePickOfTheHistoryBeforeIsNoPick() {
        var anchor = HistoryPick<TimelineNodeKey>()
        anchor.set(TimelineNodeKey(lane: 1, checkpoint: 3), in: "a")
        #expect(anchor.value(in: "a") == TimelineNodeKey(lane: 1, checkpoint: 3))
        #expect(anchor.value(in: "b") == nil)
    }

    // -----------------------------------------------------------------------------------------
    // Every view passes it
    // -----------------------------------------------------------------------------------------

    static let views = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/RavineAppUI")

    /// Every presenter action submission in the views names the history it was asked in. A call spread
    /// over several lines is read to its end.
    @Test func everyViewPassesTheHistoryItWasDrawnIn() throws {
        let files = try #require(FileManager.default.enumerator(at: Self.views, includingPropertiesForKeys: nil))
        var calls = 0
        var missing: [String] = []
        var liveReads: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for call in [
                "bridge.act(", "bridge.send(", "bridge.sendAttach(", "fleet.submit(", "bridge.attach(", "bridge.preview(",
                "bridge.verifyRecord(", "bridge.verifyEngineRecord(", "bridge.dismissImport(",
            ] {
                var from = text.startIndex
                while let r = text.range(of: call, range: from..<text.endIndex) {
                    calls += 1
                    var depth = 1
                    var i = r.upperBound
                    while i < text.endIndex, depth > 0 {
                        if text[i] == "(" { depth += 1 } else if text[i] == ")" { depth -= 1 }
                        i = text.index(after: i)
                    }
                    let slice = String(text[r.lowerBound..<i])
                    let line = text[..<r.lowerBound].filter { $0 == "\n" }.count + 1
                    let compact = slice.replacingOccurrences(of: " ", with: "")
                    if !slice.contains("history:") {
                        missing.append("\(url.lastPathComponent):\(line)")
                    } else if compact.contains("history:bridge.projection?.history")
                        || compact.contains("history:model.bridge.projection?.history")
                    {
                        liveReads.append("\(url.lastPathComponent):\(line)")
                    }
                    from = i
                }
            }
        }
        #expect(calls >= 14, "the views were not found: \(calls) calls")
        #expect(missing == [], "these calls do not name their history")
        #expect(liveReads == [], "these calls read the live history instead of pinning what was drawn")
    }
}
