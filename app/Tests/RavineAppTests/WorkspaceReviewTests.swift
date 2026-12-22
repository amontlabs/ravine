import Foundation
@testable import RavineAppCore
import RavineClient
import SwiftUI
import Testing

@testable import RavineAppUI

/// The checkpoint line, the record's rows and the check of its chain say what the record and
/// the receipt cut hold, no more.
@MainActor
@Suite struct WorkspaceReviewTests {
    // MARK: Checkpoint line

    static func checkpoint(_ id: UInt64, parent: UInt64?) -> CheckpointRow {
        Wire.decode(CheckpointRow.self, [
            "id": id, "created_at_ns": Int64(id) * 1_000, "trigger": "asked", "label": NSNull(), "parent": Wire.null(parent),
        ])
    }

    // MARK: Check of the chain

    static func verify(ok: Bool, lines: UInt64, bad: UInt64? = nil) -> RecordVerify {
        Wire.decode(RecordVerify.self, ["ok": ok, "checked_lines": lines, "first_bad_seq": Wire.null(bad)])
    }

    static func head(_ seq: UInt64) -> RecordHead {
        Wire.decode(RecordHead.self, ["seq": seq, "hash": String(repeating: "ab", count: 32), "time_ns": 1])
    }

    /// A check that failed to answer is said over the older answer its state still holds.
    @Test func aFailedRecheckIsNotShownAsIntact() {
        let error = RavineError.decodingFailed("log_damaged")
        let state = LoadState(answer: .failed(error, kept: Self.verify(ok: true, lines: 12)))
        #expect(RecordVerifyStatus.of(state, head: Self.head(12)) == .unreadable(text: error.userMessage, help: RecordVerifyStatus.unreadableHelp))
    }

    /// A check that gave no answer says the engine's message under the row and keeps its
    /// tooltip to six words, however long that message is.
    @Test func aCheckWithoutAnAnswerKeepsItsTooltipShort() {
        let long = String(repeating: "the engine said something long ", count: 8)
        let unsupported = LoadState<RecordVerify>(answer: .unsupported(reason: long))
        let failed = LoadState<RecordVerify>(answer: .failed(RavineError.decodingFailed(long), kept: nil))
        for state in [unsupported, failed] {
            switch RecordVerifyStatus.of(state, head: nil) {
            case .unsupported(let text, let help)?, .unreadable(let text, let help)?:
                #expect(text.count > help.count, "the full message stays on the line")
                #expect(help.split(separator: " ").count <= 6, "\(help)")
            default:
                Issue.record("no status for \(state)")
            }
        }
    }

    @Test func theHeadIsNamedOnlyWhenTheCheckEndedAtIt() {
        let intact = LoadState(value: Self.verify(ok: true, lines: 12))
        guard case .intact(let text, let help)? = RecordVerifyStatus.of(intact, head: Self.head(12)) else {
            Issue.record("not intact")
            return
        }
        #expect(text == "Intact · 12 lines")
        #expect(help.contains("abababab"))
        guard case .intact(_, let other)? = RecordVerifyStatus.of(intact, head: Self.head(13)) else {
            Issue.record("not intact")
            return
        }
        #expect(!other.contains("abab"), "a head read apart from the check is not its head")
        for status in [RecordVerifyStatus.of(intact, head: Self.head(12)), RecordVerifyStatus.of(intact, head: nil)] {
            if case .intact(_, let help)? = status { #expect(help.split(separator: " ").count <= 6, "\(help)") }
        }
    }

    @Test func aFailedCheckIsWordedOneWay() {
        let atSeven = LoadState(value: Self.verify(ok: false, lines: 12, bad: 7))
        #expect(RecordVerifyStatus.of(atSeven, head: nil) == .failed(text: "Failed at seq 7", help: "Chain of hashes broken"))
        #expect(RecordVerifyStatus.of(nil, head: nil) == nil)
        var loading = LoadState<RecordVerify>()
        _ = loading.ask(full: false) { ReadNumber(value: 1) }
        #expect(RecordVerifyStatus.of(loading, head: nil) == nil)
    }

    // MARK: Record rows

    static func recordLine(_ seq: UInt64, timeNs: Int64 = 1_764_000_000_123_000_000, text: String = "a") -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: timeNs, kind: "host_reached",
            fields: ["host": "\(text).example.com"])
    }

    static func key(_ lines: [RecordLine], search: String = "", pill: RecordPill = .all, version: UInt64 = 1) -> RecorderKey {
        RecorderKey(
            count: lines.count, firstSeq: lines.first?.seq, lastSeq: lines.last?.seq, shown: lines.count,
            versions: [version], epoch: 1, window: .live,
            pill: pill, search: search)
    }

    /// The clock is cut from the nanoseconds in whole numbers, as the record writes the time.
    @Test func theClockKeepsEveryMillisecond() {
        for (ns, ms) in [
            (Int64(1_764_000_000_123_000_000), ".123"), (1_764_000_000_999_999_999, ".999"), (1_764_000_000_000_000_000, ".000"),
            (1_764_000_000_290_000_000, ".290"), (1_764_000_000_001_000_000, ".001"),
        ] {
            let text = RecorderModel.clock(ns: ns)
            #expect(text.hasSuffix(ms), "\(ns) gave \(text)")
            #expect(text.count == 12)
        }
    }

    /// A line read again with other content at the same number changes the key through the
    /// record's version, not through the lines.
    @Test func theKeyFollowsTheRecordsVersion() {
        let lines = [Self.recordLine(1), Self.recordLine(2, text: "b")]
        #expect(Self.key(lines, version: 1) != Self.key(lines, version: 2))
        #expect(Self.key(lines, version: 3) == Self.key(lines, version: 3))
    }

    /// Texts that differ only in how an accent is written are equal as `String`s but are other
    /// bytes, and a row of one is never reused for the other.
    @Test func rowsAreReusedOnlyForTheSameBytes() async throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        #expect(composed == decomposed, "Swift's String equality is canonical")
        #expect(!RecorderModel.sameBytes(composed, decomposed))
        #expect(RecorderModel.sameBytes(composed, "caf\u{E9}"))

        let first = [Self.recordLine(1, text: composed)]
        let second = [Self.recordLine(1, text: decomposed), Self.recordLine(2)]
        try #require(!RecorderModel.sameBytes(first[0].raw, second[0].raw), "the line was read again with other bytes")
        let one = try #require(await RecorderModel.build(lines: first, key: Self.key(first), version: 1))
        let two = try #require(await RecorderModel.build(lines: second, key: Self.key(second, version: 2), version: 2, reusing: one))
        #expect(RecorderModel.sameBytes(two.rows[0].line.raw, second[0].raw), "the row shows the bytes read last")
        #expect(two.revision.generation != one.revision.generation, "a row with other bytes is not an append")
    }

    /// A build keeps the rows of lines that did not change and works out the rest again.
    @Test func aBuildReusesRowsOfUnchangedLines() async throws {
        let first = [Self.recordLine(1), Self.recordLine(2, text: "b")]
        let one = try #require(await RecorderModel.build(lines: first, key: Self.key(first), version: 1))
        #expect(one.built.count == 2)

        let more = first + [Self.recordLine(3, text: "c")]
        let two = try #require(await RecorderModel.build(lines: more, key: Self.key(more), version: 2, reusing: one))
        #expect(two.rows.map(\.summary) == more.map { WorkspaceRecordText.summary($0) })
        #expect(two.revision.generation == one.revision.generation && two.revision.end == 3)

        let changed = [Self.recordLine(1), Self.recordLine(2, text: "z"), Self.recordLine(3, text: "c")]
        let three = try #require(await RecorderModel.build(lines: changed, key: Self.key(changed), version: 3, reusing: two))
        #expect(three.rows[1].summary == WorkspaceRecordText.summary(changed[1]), "a changed line is worked out again")
        #expect(three.revision.generation != two.revision.generation, "a changed row is not an append")

        // Lines a search hides keep their rows for the next build.
        let searched = try #require(await RecorderModel.build(lines: changed, key: Self.key(changed, search: "z.example"), version: 4, reusing: three))
        #expect(searched.rows.count == 1)
        #expect(searched.built.count == 3)
    }

    @Test func onlyRowsAddedAtTheEndAreAnAppend() async throws {
        let lines = (1...4).map { Self.recordLine($0, text: "h\($0)") }
        func revision(after held: [RecordLine]) async throws -> (before: LatestFirstRevision, after: LatestFirstRevision) {
            let before = try #require(await RecorderModel.build(lines: held, key: Self.key(held), version: 1))
            let after = try #require(await RecorderModel.build(lines: lines, key: Self.key(lines), version: 2, reusing: before))
            return (before.revision, after.revision)
        }
        let appended = try await revision(after: Array(lines.prefix(2)))
        #expect(appended.after.generation == appended.before.generation && appended.after.end == 4)
        let moved = try await revision(after: [lines[0], lines[2]])
        #expect(moved.after.generation != moved.before.generation, "a row in the middle moved")
        let fromNothing = try await revision(after: [])
        #expect(fromNothing.after.generation != fromNothing.before.generation)
        let same = try await revision(after: lines)
        #expect(same.after.generation == same.before.generation && same.after.end == same.before.end, "nothing was added")
    }

    /// The inspector is as wide as its widest line, wherever that line is.
    @Test func theInspectorIsAsWideAsItsWidestLine() {
        let lines = ["{", "  \"text\": \"" + String(repeating: "x", count: 200) + "\"", "}"]
        #expect(WorkspaceRecordText.width(of: lines, advance: 7) >= 7 * 212)
        #expect(WorkspaceRecordText.width(of: ["中文"], advance: 7) >= 28)
    }

    /// Builds the two 64 MiB truncated logs off the main actor, which every other test shares.
    @concurrent nonisolated private static func buildCutLogs() async -> (empty: RecordLog, unreadableOnly: RecordLog) {
        var log = RecordLog()
        log.merge([RecordLogBoundsTests.line(1, bytes: RecordLog.byteCapacity + 1)])
        var unreadable = RecordLog()
        unreadable.merge(entries: [.line(RecordLogBoundsTests.line(1, bytes: RecordLog.byteCapacity - 10)),
                                   .unreadable(RecordLogBoundsTests.unreadable(2))])
        unreadable.merge(entries: [.unreadable(RecordLogBoundsTests.unreadable(3))])
        return (log, unreadable)
    }

    /// A record cut to its bounds that holds no line read, as when one line past 64 MiB took
    /// the place of all, still says lines may be missing, in every lens.
    @Test func aRecordCutToNoLineStillSaysItIsCut() async {
        let (log, unreadable) = await Self.buildCutLogs()
        #expect(log.isTruncated && log.lines.isEmpty)
        #expect(WorkspaceScoping.isCut(own: log, window: .live, ancestors: []))
        #expect(WorkspaceScoping.isCut(own: log, window: .seq(after: 5, through: 9), ancestors: []))
        // Not while the window is not known.
        #expect(!WorkspaceScoping.isCut(own: log, window: .unresolved, ancestors: []))
        // Nor for a record that holds every line.
        #expect(!WorkspaceScoping.isCut(own: RecordLog(), window: .live, ancestors: []))
        // A computer on the way whose record holds no line read.
        let segment = ReceiptCut.Segment(computer: 2, afterSeq: 3, throughSeq: 8)
        #expect(WorkspaceScoping.isCut(own: RecordLog(), window: .seq(after: nil, through: 4), ancestors: [(segment, log)]))
        // Only unreadable lines left after the cut: still cut.
        #expect(unreadable.isTruncated && unreadable.lines.isEmpty && !unreadable.unreadable.isEmpty)
        #expect(WorkspaceScoping.isCut(own: unreadable, window: .live, ancestors: []))
    }

    /// A receipt bounded by time holds the lines of its own record, whatever the record of another
    /// host's computer with the same number, line count and last line looked like.
    @Test func aTimeWindowReadsTheTimesOfItsOwnRecord() {
        func log(seconds: [Int64]) -> RecordLog {
            RecordLog(lines: seconds.enumerated().map { index, second in
                Wave2OverviewSpineV3Tests.line(UInt64(index + 1), at: second, kind: "model_call")
            })
        }
        let window = WorkspaceWindow.time(from: 12_000_000_000, to: 40_000_000_000)
        #expect(WorkspaceScoping.slice(log(seconds: [10, 20, 30, 40, 50]), window: window).map(\.seq) == [2, 3, 4])
        // The clock went back after line 2.
        #expect(WorkspaceScoping.slice(log(seconds: [10, 30, 11, 50, 12]), window: window).map(\.seq) == [2])
    }
}
