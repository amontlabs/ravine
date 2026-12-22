import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// What the workspace says of a span it does not hold whole.
@MainActor
@Suite struct WorkspaceStateTests {
    // MARK: Importing

    /// The engine of a server would read a path of this Mac on its own disk.
    @Test func filesOfThisMacAreNotOfferedToAServersComputer() {
        func open(_ host: HostID, _ state: ComputerState = .running, live: Bool = true, held: Bool = false) -> Bool {
            SpineImportOffer.isOpen(on: host, state: state, isLive: live, held: held)
        }
        #expect(open(.local))
        #expect(!open(.remote("devbox")))
        #expect(!open(.local, .stopped) && !open(.local, live: false) && !open(.local, held: true))
    }

    // MARK: Files

    /// A program inside can report a change of any file: the Diff lens lists only those Ravine saw.
    @Test func aReportedChangeIsNotListedAsSeen() {
        func change(_ seq: UInt64, is epistemic: String) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq), kind: "file_change",
                is: epistemic, fields: ["op": "write", "path": "/work/a"], outside: epistemic == "fact" ? "disk_tap" : "agent")
        }
        #expect(DiffPaneView.changesSeen(in: [change(1, is: "fact"), change(2, is: "report")]).map(\.line.seq) == [1])
    }

    // MARK: Gaps

    /// A receipt names the gaps of its own span: those whose lines the app holds are listed once,
    /// and one whose line is past what the app holds is still listed.
    @Test func aGapOfAReceiptIsListedOnce() {
        func gap(_ seq: UInt64) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq) * 1_000_000_000,
                kind: "gap", fields: ["count": ["id": 5], "first": 3, "missing": Int(seq)], outside: "recorder")
        }
        func fact(_ text: String) -> PresentedFact { PresentedFact(kind: .gap, factKind: .gap, text: text) }
        let both = DiffGapItem.of(lines: [gap(4), gap(9)], receiptGaps: [fact("a"), fact("b")], computer: 1, pin: nil)
        #expect(both.map(\.seq) == [9, 4])
        let cut = DiffGapItem.of(lines: [gap(9)], receiptGaps: [fact("a"), fact("b")], computer: 1, pin: nil)
        #expect(cut.map(\.seq) == [9, nil])
        #expect(cut.last?.text == "a", "the older one, whose line is no longer held")
        // A gap a program inside reports is not one Ravine found.
        let said = Wire.recordLine(
            seq: 5, history: Wire.historyHex(1), eventSeq: 5, computer: 1, timeNs: 5, kind: "gap", is: "report",
            fields: ["missing": 3], outside: "agent")
        #expect(DiffGapItem.of(lines: [said], receiptGaps: [], computer: 1, pin: nil).isEmpty)
        #expect(DiffGapItem.of(lines: [], receiptGaps: [fact("a")], computer: 1, pin: nil).map(\.text) == ["a"])
    }
}
