import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore

@Suite struct Wave1CoreV3Tests {
    private func line(_ seq: UInt64, at seconds: Int64) -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: seconds * 1_000_000_000,
            kind: "model_call", fields: [:], outside: "test")
    }

    @Test func latestFirstAddressesRetainedRowsAndDetectsPrefixEviction() {
        let original = ContiguousArray((1...5).map { line(UInt64($0), at: Int64($0)) })
        #expect(LatestFirstIndex.displayIndex(forStorageIndex: 2, count: original.count, base: 2) == 2)
        #expect(LatestFirstIndex.storageIndex(forDisplayRow: 0, count: original.count, base: 2) == 4)
        #expect(LatestFirstIndex.binarySearchDisplayRow(seq: 3, in: original, base: 2) == 2)
        #expect(LatestFirstIndex.binarySearchDisplayRow(seq: 2, in: original, base: 2) == nil)
        #expect(LatestFirstIndex.binarySearchDisplayRow(seq: 5, in: original.suffix(3)) == 0)
        #expect(LatestFirstIndex.prependDelta(oldFirstSeq: 1, oldLastSeq: 5, newLines: original) == .none)
        let next = original.suffix(3) + [line(6, at: 6), line(7, at: 7)]
        #expect(LatestFirstIndex.prependDelta(oldFirstSeq: 1, oldLastSeq: 5, newLines: next)
                == .prepend(newCount: 2, evictedFromEnd: 2))
        #expect(LatestFirstIndex.prependDelta(oldFirstSeq: 1, oldLastSeq: 5, newLines: [original[0], original[4]])
                == .fullReload)
    }

    private final class IndexedLines: RandomAccessCollection {
        let endIndex: Int
        let startIndex = 0
        let accesses: Mutex<Int> = Mutex(0)

        init(endIndex: Int) { self.endIndex = endIndex }

        subscript(index: Int) -> RecordLine {
            accesses.withLock { $0 += 1 }
            return Wave1CoreV3Tests().line(UInt64(index) + 10, at: 1)
        }
    }

    @Test func latestFirstOnlyReadsBoundariesOrBinarySearchProbes() {
        let records = IndexedLines(endIndex: 10_000)
        let delta = LatestFirstIndex.prependDelta(oldFirstSeq: 1, oldLastSeq: 10_000, newLines: records)
        #expect(delta == .prepend(newCount: 9, evictedFromEnd: 9))
        #expect(records.accesses.withLock { $0 } == 3)
        records.accesses.withLock { $0 = 0 }
        #expect(LatestFirstIndex.binarySearchDisplayRow(seq: 7_000, in: records) == 3_009)
        #expect(records.accesses.withLock { $0 } <= 14)
    }

    /// The pin of a check that failed names the line and how many were checked; one that could not run says
    /// why, and nothing against the record.
    @Test func aCheckIsPinnedByWhatItFound() {
        #expect(VerifyPin(PresenterCheck(isUnchecked: false, badSeq: 9, checkedLines: 16))
            == VerifyPin(seq: 9, message: "Failed at seq 9", checkedLines: 16))
        #expect(VerifyPin(PresenterCheck(isUnchecked: false, checkedLines: 16))
            == VerifyPin(seq: nil, message: "Record failed verification", checkedLines: 16))
        let unreachable = VerifyPin(PresenterCheck(isUnchecked: true, failure: "engine_unreachable"))
        #expect(unreachable.couldNotCheck && unreachable.seq == nil)
        #expect(unreachable.message == RavineErrorCode.engineUnreachable.userMessage)
    }

    /// What is shown of an action while it is under way is what was asked for, never a change of the state
    /// shown, and never a secret's value.
    @MainActor
    @Test func submittedGhostIntentsHoldMetadataAndLeaveTheProjectionAlone() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(1), computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running)]))
        let projection = try #require(h.bridge.projection)
        let secretFixture = "wave-one-submitted-secret-fixture"
        let actions: [(UserAction, GhostIntent)] = [
            (.setNetworkMode(computer: c, mode: .limited), .setNetworkMode(.limited)),
            (.allowHost(computer: c, host: "example.com"), .allowHost("example.com")),
            (.openPort(computer: c, guestPort: 8080, kind: .forward), .openPort(guestPort: 8080, kind: .forward)),
            (.attachSecret(secret: 2, computer: c, envVar: "TOKEN"), .attachSecret(secretId: 2, envVar: "TOKEN")),
            (.addSecret(name: "key", allowedHosts: ["example.com"], value: SecretBytes(copying: Array(secretFixture.utf8))),
             .addSecret(name: "key", allowedHosts: ["example.com"])),
            (.fork(computer: c, checkpoint: 3, name: "child"), .forkComputer(sourceComputer: c, checkpoint: 3, name: "child")),
        ]
        var underWay: [JSONValue] = [], ids: [ActionID] = []
        for (action, _) in actions {
            guard case .started(let id) = try h.bridge.act(action) else {
                Issue.record("action did not start: \(action.kind)")
                continue
            }
            ids.append(id)
            underWay.append(.members(["id": .uint(id.value), "call": action.engineCall, "phase": .string("sending")]))
        }
        h.backend.stageActions(.members(["ended": .array([]), "under_way": .array(underWay)]))
        h.sync()
        #expect(ids.count == actions.count && h.bridge.actions.underWay.map(\.id) == ids)
        for ((action, expected), id) in zip(actions, ids) {
            let pending = try #require(h.bridge.actions[action.key])
            #expect(pending.id == id && pending.intent == expected)
        }
        #expect(h.bridge.projection == projection)
        var description = ""
        dump(h.bridge.actions.underWay, to: &description)
        #expect(!description.contains(secretFixture) && !description.contains("SecretBytes"))
        await h.close()
    }
}
