import Foundation
import RavineClient
import Testing

@testable import RavineAppCore

/// An entry of History as the views list it, from a row of the presenter: what it says, which line it is
/// of, and what takes it back.
@Suite struct HistoryTests {
    static let h = PresenterTestWire.historyHex(5)

    static func entry(_ row: PresenterHistoryRow, in history: String? = h) -> HistoryEntry? { row.historyEntry(in: history) }

    /// Every call that takes an entry back.
    static let calls: [HistoryRevertAction.Call] = [
        .restoreCheckpoint(computer: 1, checkpoint: 2), .revokeHost(computer: 1, host: "a.example"),
        .readHost(computer: 1, host: "a.example"), .unreadHost(computer: 1, host: "a.example"),
        .setNetworkMode(computer: 1, mode: .open), .detachSecret(secret: 4, computer: 1), .revokeService(computer: 1, port: 11434),
    ]

    @Test func everyCategoryHasItsOwnWord() {
        let titles = HistoryCategory.allCases.map(\.title)
        #expect(titles == ["Checkpoints", "Forks", "Restores", "Network and secrets", "Lifecycle"])
        for category in HistoryCategory.allCases {
            #expect(PresenterHistoryRow(seq: 1, category: category.rawValue, title: "x").historyCategory == category)
        }
    }

    /// Each revert is one real call of the engine, comes back from the presenter's row as the same one,
    /// and says what it does.
    @Test func aRevertIsTheCallItsRowNames() throws {
        let titles = ["Restore #2", "Revoke", "Turn reading on", "Turn reading off", "Set back to open", "Detach", "Revoke"]
        let kinds: [UserAction.Kind] = [.restoreCheckpoint, .revokeHost, .readHost, .unreadHost, .setNetworkMode, .detachSecret, .revokeService]
        for ((call, title), kind) in zip(zip(Self.calls, titles), kinds) {
            let revert = HistoryRevertAction(history: Self.h, call: call)
            #expect(revert.title == title)
            #expect(revert.action.kind == kind)
            let row = PresenterHistoryRow(seq: 3, history: Self.h, computer: 1, category: "boundary", title: "x", revert: revert.action.engineCall)
            #expect(row.revertAction(in: Self.h) == revert)
            #expect(Self.entry(row)?.revert == revert)
        }
        // A call that takes nothing back is no revert, whatever the row says.
        let drop = PresenterHistoryRow(seq: 3, history: Self.h, category: "lifecycle", title: "x", revert: UserAction.drop(computer: 1).engineCall)
        #expect(drop.revertAction(in: Self.h) == nil && Self.entry(drop)?.revert == nil)
    }

    /// A record of an earlier history, or of the first version with no history, makes entries that offer
    /// nothing to do: their numbers name other things now.
    @Test func anEarlierHistoryOffersNoRevert() throws {
        let revert = UserAction.revokeHost(computer: 1, host: "a.example").engineCall
        for history in [PresenterTestWire.historyHex(4), nil] {
            let row = PresenterHistoryRow(seq: 9, history: history, lineSeq: 1, recordOf: 1, computer: 1, category: "boundary", title: "Allowed a.example", revert: revert)
            let entry = try #require(Self.entry(row))
            #expect(entry.revert == nil)
        }
        // Nor is anything offered before a state is shown.
        let mine = PresenterHistoryRow(seq: 9, history: Self.h, computer: 1, category: "boundary", title: "Allowed a.example", revert: revert)
        #expect(Self.entry(mine)?.revert != nil && Self.entry(mine, in: nil)?.revert == nil)
    }

    /// Lines of the first version, which name no history, are told apart by the record they are in: two
    /// computers' records number their lines alike.
    @Test func firstVersionLinesOfTwoComputersAreToldApart() throws {
        func id(of computer: UInt64?) throws -> String {
            try #require(Self.entry(PresenterHistoryRow(seq: 3, lineSeq: 1, recordOf: computer, computer: computer, category: "boundary", title: "x"))).id
        }
        #expect(try Set([id(of: 1), id(of: 2), id(of: nil)]).count == 3)
    }

    /// An entry has the time its line was written at, and none while no line read yet holds it.
    @Test func anEntryHasItsTimeOnceALineHoldsIt() throws {
        let live = try #require(Self.entry(PresenterHistoryRow(seq: 7, history: Self.h, computer: 1, category: "lifecycle", title: "Started web")))
        #expect(live.time == nil && live.source == .liveEvent)
        let read = try #require(Self.entry(PresenterHistoryRow(
            seq: 7, history: Self.h, timeNs: 1_764_000_000_500_000_000, lineSeq: 19, recordOf: 1, computer: 1, category: "lifecycle", title: "Started web")))
        #expect(read.time == Date(timeIntervalSince1970: 1_764_000_000.5) && read.source == .record(lineSeq: 19, of: 1))
        // It is the same entry: a list that shows it keeps its place.
        #expect(read.id == live.id && read.eventSeq == 7)
    }

    /// A category this build does not know makes no entry: it is never listed as another.
    @Test func aCategoryThisBuildDoesNotKnowMakesNoEntry() {
        #expect(Self.entry(PresenterHistoryRow(seq: 1, history: Self.h, category: "later", title: "x")) == nil)
    }
}
