import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// Where a receipt can begin and end, as the engine makes it.
@Suite struct ReceiptWayTests {
    static func rows(_ parents: KeyValuePairs<UInt64, UInt64?>) -> [CheckpointRow] {
        parents.map {
            Wire.decode(CheckpointRow.self, [
                "id": $0.key, "created_at_ns": Int64($0.key) * 1_000, "trigger": "asked", "label": NSNull(), "parent": Wire.null($0.value),
            ])
        }
    }

    /// #1, #2, #3, then a restore to #1 and #4 taken, then #5.
    static let restored = ReceiptWay(
        .init(id: 1, forkedAt: nil, checkpoints: rows([1: nil, 2: 1, 3: 2, 4: 1, 5: 4])), ancestors: [])

    /// Computer 2, forked at #2 of computer 1, which went on to #3; its own are #4 and #5.
    static let forked = ReceiptWay(
        .init(id: 2, forkedAt: 2, checkpoints: rows([4: 2, 5: 4])),
        ancestors: [.init(id: 1, forkedAt: nil, checkpoints: rows([1: nil, 2: 1, 3: 2]))])

    @Test func aReceiptAfterARestoreBeginsAtTheCheckpointRestored() {
        #expect(Self.restored.start(of: 4) == 1)
        #expect(Self.restored.start(of: 3) == 2)
        #expect(Self.restored.start(of: 1) == nil)
        #expect(Self.forked.start(of: 4) == 2)
        #expect(Self.restored.start(of: 99) == nil)
    }

    @Test func onlyWhatTheDiskWentThroughIsOnTheWay() {
        #expect(Self.restored.way(to: 5) == [4, 1])
        #expect(Self.restored.way(to: 3) == [2, 1])
        #expect(Self.forked.way(to: 5) == [4, 2, 1])
        #expect(Self.restored.ends(from: 1) == [2, 3, 4, 5])
        #expect(Self.restored.ends(from: 2) == [3])
        #expect(Self.forked.ends(from: 2) == [4, 5])
        #expect(Self.forked.ends(from: 3) == [])
    }

    /// The spine opens a checkpoint from the one drawn before it, #3 before #4: the engine makes no
    /// such receipt.
    @Test func aStartOffTheWayMovesBackToOneOnIt() {
        #expect(Self.restored.opened(ReceiptSpan(from: 3, to: 4)) == ReceiptSpan(from: 1, to: 4))
        #expect(Self.restored.opened(ReceiptSpan(from: 1, to: 4)) == ReceiptSpan(from: 1, to: 4))
        #expect(Self.forked.opened(ReceiptSpan(from: 3, to: 5)) == ReceiptSpan(from: 2, to: 5))
        #expect(Self.restored.opened(ReceiptSpan(endingAt: 4)) == ReceiptSpan(endingAt: 4))
    }

    @Test func theKeysMoveAReceiptAlongItsWay() {
        let way = Self.restored
        #expect(way.nudged(ReceiptSpan(endingAt: 5), .start, by: -1) == ReceiptSpan(from: 1, to: 5))
        #expect(way.nudged(ReceiptSpan(from: 1, to: 5), .start, by: 1) == ReceiptSpan(from: 4, to: 5))
        #expect(way.nudged(ReceiptSpan(from: 1, to: 5), .start, by: -1) == nil, "no wider receipt: never the shortest one")
        #expect(way.nudged(ReceiptSpan(from: 4, to: 5), .start, by: 1) == nil)
        #expect(way.nudged(ReceiptSpan(from: 1, to: 3), .end, by: 1) == ReceiptSpan(from: 1, to: 4))
        #expect(way.nudged(ReceiptSpan(from: 2, to: 3), .end, by: 1) == nil, "#4 does not come from #2")
        #expect(way.nudged(ReceiptSpan(from: 1, to: 4), .end, by: -1) == ReceiptSpan(from: 1, to: 3))
        #expect(way.nudged(ReceiptSpan(endingAt: 4), .both, by: 1) == ReceiptSpan(from: 4, to: 5))
        #expect(way.nudged(ReceiptSpan(endingAt: 4), .both, by: -1) == ReceiptSpan(from: 2, to: 3))
        #expect(way.nudged(ReceiptSpan(endingAt: 1), .end, by: 1) == ReceiptSpan(endingAt: 2))
        #expect(Self.forked.nudged(ReceiptSpan(endingAt: 4), .start, by: -1) == ReceiptSpan(from: 1, to: 4))
    }

    /// The Diff lens compares the ends of the receipt shown, and live the newest checkpoint with the
    /// one it came from: after a restore, not with the branch left behind.
    @Test func theDiffComparesACheckpointWithTheOneItCameFrom() throws {
        func compared(_ way: ReceiptWay, _ scope: ComputerScope) -> [UInt64]? { way.compared(scope).map { [$0.from, $0.to] } }
        let after = ReceiptWay(.init(id: 1, forkedAt: nil, checkpoints: Self.rows([1: nil, 2: 1, 3: 2, 4: 1])), ancestors: [])
        #expect(compared(after, .live) == [1, 4])
        #expect(compared(after, .receipt(ReceiptSpan(endingAt: 4))) == [1, 4])
        #expect(compared(after, .receipt(ReceiptSpan(from: 1, to: 3))) == [1, 3])
        #expect(compared(after, .receipt(ReceiptSpan(endingAt: 1))) == nil)
        #expect(compared(ReceiptWay(.init(id: 1, forkedAt: nil, checkpoints: []), ancestors: []), .live) == nil)
        let fork = ReceiptWay(.init(id: 2, forkedAt: 2, checkpoints: Self.rows([4: 2])), ancestors: [])
        #expect(compared(fork, .live) == [2, 4])
    }

    /// A restore saves the disk first, as #3, which is on the branch left behind: until the next
    /// checkpoint the computer is at the one restored, and nothing comes after it.
    @Test func rightAfterARestoreThereIsNothingToCompare() {
        func way(at: UInt64?, _ parents: KeyValuePairs<UInt64, UInt64?>, forkedAt: UInt64? = nil) -> ReceiptWay {
            ReceiptWay(.init(id: 1, forkedAt: forkedAt, checkpoints: Self.rows(parents), at: at), ancestors: [])
        }
        let restored = way(at: 1, [1: nil, 2: 1, 3: 2])
        #expect(restored.compared(.live) == nil)
        #expect(restored.nothingSince == 1)
        #expect(restored.compared(.receipt(ReceiptSpan(endingAt: 3))).map { [$0.from, $0.to] } == [2, 3], "a receipt picked stays")
        let saved = way(at: 4, [1: nil, 2: 1, 3: 2, 4: 1])
        #expect(saved.compared(.live).map { [$0.from, $0.to] } == [1, 4])
        #expect(saved.nothingSince == nil)
        let forked = way(at: 2, [:], forkedAt: 2)
        #expect(forked.compared(.live) == nil && forked.nothingSince == 2)
        // The engine gives a new fork no last checkpoint of its own.
        let new = way(at: nil, [:], forkedAt: 2)
        #expect(new.compared(.live) == nil && new.nothingSince == 2)
        #expect(way(at: nil, [4: 2, 5: 4], forkedAt: 2).nothingSince == nil)
        let first = way(at: 1, [1: nil])
        #expect(first.compared(.live) == nil && first.nothingSince == nil, "its first checkpoint: there is none before it")
        #expect(way(at: 5, [1: nil, 2: 1]).nothingSince == nil, "saved, and not in the list read yet")
        #expect(way(at: nil, [1: nil, 2: 1]).compared(.live).map { [$0.from, $0.to] } == [1, 2])
    }

    /// The Mac's clock went back before #3 was saved: #3 is still the newest, and came from #2.
    @Test func theNewestCheckpointIsTheLastNumbered() {
        let rows = [(1, 5_000, nil), (2, 6_000, 1), (3, 1_000, 2)].map { (id: Int, ns: Int, parent: Int?) in
            Wire.decode(CheckpointRow.self, [
                "id": id, "created_at_ns": ns, "trigger": "asked", "label": NSNull(), "parent": parent.map { $0 as Any } ?? NSNull(),
            ])
        }
        let way = ReceiptWay(.init(id: 1, forkedAt: nil, checkpoints: rows, at: 3), ancestors: [])
        #expect(way.compared(.live).map { [$0.from, $0.to] } == [2, 3])
    }

    /// Parents that go round, as a damaged list can hold, end the walk.
    @Test func parentsThatGoRoundEndTheWalk() {
        let round = ReceiptWay(.init(id: 1, forkedAt: nil, checkpoints: Self.rows([1: 2, 2: 1])), ancestors: [])
        #expect(round.way(to: 1) == [2])
        #expect(round.ends(from: 1) == [2])
    }
}
