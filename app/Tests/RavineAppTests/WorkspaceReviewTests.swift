import AppKit
@testable import RavineAppCore
import RavineClient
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

    /// A damage pin with no located line still explains why the record could not be read.
    @Test func aDamagePinWithoutALineSaysWhy() {
        let error = RavineError.failed(.logDamaged, message: "log_damaged")
        let pin = VerifyPin(seq: nil, message: error.userMessage, checkedLines: nil)
        let strip = HealthStrip.verifyText(pin)
        #expect(strip.lead == "Record damaged." && strip.why == error.userMessage)
        let engineStrip = HealthStrip.engineVerifyText(pin)
        #expect(engineStrip.lead == "Engine record damaged." && engineStrip.why == error.userMessage)
        let ancestorStrip = HealthStrip.ancestorVerifyText(name: "parent", pin: pin)
        #expect(ancestorStrip.lead == "The record of parent, which this was forked from, is damaged." && ancestorStrip.why == error.userMessage)
        let locatedPin = VerifyPin(seq: 12, message: "Failed at seq 12", checkedLines: 20)
        let ancestorLocated = HealthStrip.ancestorVerifyText(name: "parent", pin: locatedPin)
        #expect(ancestorLocated.lead == "The record of parent, which this was forked from, is damaged at line 12" && ancestorLocated.why == nil)
    }

    @Test func aCheckThatCouldNotRunSaysSoAndNotThatItFailed() {
        let pin = VerifyPin(seq: nil, message: "The engine did not answer.", checkedLines: nil, couldNotCheck: true)
        let strip = HealthStrip.verifyText(pin)
        #expect(strip.lead == "Could not check the record." && strip.why == "The engine did not answer.")
        let engineStrip = HealthStrip.engineVerifyText(pin)
        #expect(engineStrip.lead == "Could not check the engine record." && engineStrip.why == "The engine did not answer.")
    }

    @Test func aFailedCheckNamesItsLine() {
        let pin = VerifyPin(seq: 1_007, message: "", checkedLines: 1_200)
        let strip = HealthStrip.verifyText(pin)
        #expect(strip.lead == "Record damaged at line \(WorkbenchFormat.number(1_007))" && strip.why == nil)
        let engineStrip = HealthStrip.engineVerifyText(pin)
        #expect(engineStrip.lead == "Engine record damaged at line \(WorkbenchFormat.number(1_007))" && engineStrip.why == nil)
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
            versions: [version], window: .live,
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
        func words(_ line: RecordLine) -> String { RecorderModel.DisplayRow(PresentedRecordLine(line)).plainText }
        #expect(two.rows.map(\.plainText) == more.map(words))
        #expect(two.revision.generation == one.revision.generation && two.revision.end == 3)

        let changed = [Self.recordLine(1), Self.recordLine(2, text: "z"), Self.recordLine(3, text: "c")]
        let three = try #require(await RecorderModel.build(lines: changed, key: Self.key(changed), version: 3, reusing: two))
        #expect(three.rows[1].plainText == words(changed[1]), "a changed line is worked out again")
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

    /// The inspector shows the whole of a recorded line, on as many lines as it takes, wherever the long one is.
    @MainActor @Test func theInspectorShowsALongLineWhole() throws {
        let inspector = Inspector(), hosted = HostedView(inspector, width: Inspector.width, height: 700)
        defer { hosted.close() }
        func text(_ code: String) throws -> NSTextView {
            inspector.show([.head("Line"), .code(code)], empty: "")
            hosted.draw()
            return try #require(hosted.views(NSTextView.self).first { $0.string == code })
        }
        let short = try text("{}").frame.height
        for code in ["{\n  \"text\": \"" + String(repeating: "x", count: 200) + "\"\n}", String(repeating: "中文", count: 60)] {
            let view = try text(code), layout = try #require(view.layoutManager), container = try #require(view.textContainer)
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container)
            #expect(used.maxX <= view.frame.width + 1 && used.height <= view.frame.height + 1, "nothing of it is cut")
            #expect(view.frame.height > 3 * short)
            #expect(view.convert(view.bounds, to: inspector).maxX <= Inspector.width)
        }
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

    /// Reports left out of a span are said even when an older fact is still held before them,
    /// and a span no line was left out of is whole.
    @Test func aSpanWithReportsLeftOutIsCutThoughAnOlderFactIsHeld() {
        // Facts 1, 2 and 9,000 among 17,400 lines, a nanosecond apart.
        let log = RecordLog(lines: (1...UInt64(17_400)).map {
            RecordLogBoundsTests.line($0, is: [1, 2, 9_000].contains($0) ? .fact : .report, timeNs: Int64($0))
        })
        #expect(log.lines.first?.seq == 1 && log.isTruncated)
        let firstReport = log.lines.first { $0.is == .report }!.seq
        func cut(_ window: WorkspaceWindow) -> Bool { WorkspaceScoping.isCut(own: log, window: window, ancestors: []) }
        #expect(cut(.live))
        #expect(cut(.seq(after: nil, through: 17_400)))
        #expect(cut(.seq(after: 1, through: 9_000)))
        #expect(cut(.seq(after: firstReport - 2, through: 17_400)))
        #expect(!cut(.seq(after: firstReport - 1, through: 17_400)))
        #expect(!cut(.seq(after: nil, through: 2)))
        #expect(cut(.time(from: nil, to: 17_400)))
        #expect(cut(.time(from: 1, to: 9_000)))
        #expect(cut(.time(from: Int64(firstReport) - 2, to: 17_400)))
        #expect(!cut(.time(from: Int64(firstReport) - 1, to: 17_400)))
        #expect(!cut(.time(from: nil, to: 2)))
        let above = ReceiptCut.Segment(computer: 2, afterSeq: 1, throughSeq: 9_000)
        let whole = ReceiptCut.Segment(computer: 2, afterSeq: nil, throughSeq: 2)
        let own = WorkspaceWindow.seq(after: nil, through: 4)
        #expect(WorkspaceScoping.isCut(own: RecordLog(), window: own, ancestors: [(above, log)]))
        #expect(!WorkspaceScoping.isCut(own: RecordLog(), window: own, ancestors: [(whole, log)]))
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
