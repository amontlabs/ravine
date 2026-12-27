import Foundation
import RavineAppCore
import RavineClient
import Testing

@testable import RavineAppUI

/// History's filters belong to `WindowState`: they stay while a computer is open, and they can name a
/// computer dropped before the app started.
@MainActor
@Suite struct HistoryFilterTests {
    @Test func filtersStayWhileAComputerIsOpenAndGoWithTheirHistory() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(1),
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running)]))
        h.window.overviewMode = .history
        h.window.historyDisplayKinds = [.secret]
        h.window.historySearch = "github"
        h.window.historyComputers = [c]

        h.window.openComputer(c, in: h.bridge.projection)
        #expect(h.window.activeView == .computer(c))
        h.window.showOverview()
        #expect(h.window.historyDisplayKinds == [.secret] && h.window.historySearch == "github")
        #expect(h.window.historyComputers == [c])

        // Ids belong to one history; kinds are not tied to one.
        h.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(2),
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running)]))
        #expect(h.window.historyComputers.isEmpty)
        #expect(h.window.historyDisplayKinds == [.secret] && h.window.historySearch == "github")
        await h.close()
    }

    @Test func aComputerDroppedBeforeTheAppStartedCanBePicked() async throws {
        let h = try PresenterHarness()
        let gone: UInt64 = 1
        let kept: UInt64 = 2
        let history = PresenterTestWire.historyHex(1)
        // The app starts again: only `kept` is live in the projection; `gone` lives only in History.
        h.stageProjection(PresenterTestWire.projection(
            history: history,
            computers: [PresenterTestWire.computerRow(id: kept, name: "dev-box", state: .running)]))
        h.backend.stageHistory(
            rows: [
                PresenterTestWire.historyRow(
                    seq: 2, history: history, computer: gone, category: .lifecycle, title: "Dropped old-box"),
                PresenterTestWire.historyRow(
                    seq: 1, history: history, computer: kept, category: .lifecycle, title: "Created dev-box"),
            ],
            computerNames: [gone: "old-box", kept: "dev-box"])
        h.sync()

        #expect(h.bridge.computerName(gone) == nil)
        let page = try h.bridge.historyRows(count: 50)
        #expect(page.rows.contains { $0.computer == gone } && page.computerNames[gone] == "old-box")
        let choices = h.bridge.historyFilterComputers(window: h.window, page: page)
        #expect(choices.map(\.id).contains(kept))
        #expect(choices.first { $0.id == gone } == HistoryFilterComputer(id: gone, name: "old-box", state: nil))
        #expect(Set(choices.map(\.id)).count == choices.count, "each computer once")
        // The record, the spine and the notices call it as History does.
        #expect(h.bridge.computerName(gone, historyNames: page.computerNames) == "old-box")
        #expect(h.bridge.recordName(.computer(gone), historyNames: page.computerNames) == "old-box")
        #expect(h.bridge.recordName(.computer(99), historyNames: page.computerNames) == "computer #99")
        await h.close()
    }
}
