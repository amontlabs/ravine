import Foundation
import RavineAppCore
import RavineClient
import Testing

@testable import RavineAppUI

/// History's filters are the store's: they stay while a computer is open, and they can name a
/// computer dropped before the app started.
@MainActor
@Suite struct HistoryFilterTests {
    @Test func filtersStayWhileAComputerIsOpenAndGoWithTheirHistory() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box")
        h.store.overviewMode = .history
        h.store.historyDisplayKinds = [.secret]
        h.store.historySearch = "github"
        h.store.historyComputers = [c]

        h.store.openComputer(c)
        #expect(h.store.activeView == .computer(c))
        h.store.showOverview()
        #expect(h.store.historyDisplayKinds == [.secret] && h.store.historySearch == "github")
        #expect(h.store.historyComputers == [c])

        // Ids belong to one history; kinds are not tied to one.
        h.engine.rebuild()
        try await h.eventually("another history") { h.store.historyComputers.isEmpty }
        #expect(h.store.historyDisplayKinds == [.secret] && h.store.historySearch == "github")
        await h.stop()
    }

    @Test func aComputerDroppedBeforeTheAppStartedCanBePicked() async throws {
        let first = Harness()
        try await first.start()
        let gone = try await first.setUpComputer("old-box")
        let kept = try await first.setUpComputer("dev-box")
        first.engine.autoFinish = true
        await first.store.submitAnswered(.drop(computer: gone))
        try await first.eventually("dropped") { first.store.projection?.computer(gone) == nil }
        await first.stop()

        // The app starts again: the dropped computer is only in the records.
        let h = Harness(engine: first.engine)
        try await h.start()
        #expect(h.store.observedComputerNames[gone] == nil)
        try await h.eventually("History names the dropped computer") {
            h.store.historyEntries.contains { $0.computer == gone } && h.store.historyComputerNames[gone] != nil
        }
        let choices = h.store.historyFilterComputers
        #expect(choices.map(\.id).contains(kept))
        #expect(choices.first { $0.id == gone } == HistoryFilterComputer(id: gone, name: "old-box", state: nil))
        #expect(Set(choices.map(\.id)).count == choices.count, "each computer once")
        // The record, the spine and the notices call it as History does.
        #expect(h.store.computerName(gone) == "old-box" && h.store.recordName(.computer(gone)) == "old-box")
        #expect(h.store.recordName(.computer(99)) == "computer #99")
        await h.stop()
    }
}
