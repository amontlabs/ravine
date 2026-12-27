import AppKit
import Darwin
import Foundation
@testable import RavineAppCore
@testable import RavineClient
import Testing

@testable import RavineAppUI

/// Self-contained protocol-v10 record/JSON helpers shared across the Wave 2C workspace tests.
/// Decodes every `RecordLine` through the real `RecordLine.decode(line:)` parser and wraps rows in
/// exact `PresenterRecordRow` wire JSON for `TestPresenterBackend`.
enum WorkspaceTestWire {
    static let baseNs: Int64 = 1_764_000_000_000_000_000
    static let secondNs: Int64 = 1_000_000_000

    static func decode<T: Decodable>(_ type: T.Type, _ value: JSONValue) -> T {
        try! RavineJSON.decoder().decode(type, from: value.json())
    }

    static func rfc3339(ns: Int64) -> String {
        let secs = ns >= 0 ? ns / 1_000_000_000 : (ns - 999_999_999) / 1_000_000_000
        let frac = ns - secs * 1_000_000_000
        var t = time_t(secs)
        var tm = Darwin.tm()
        gmtime_r(&t, &tm)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%09lldZ",
            tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, frac)
    }

    static func recordLine(
        seq: UInt64,
        history: String = PresenterTestWire.historyHex(1),
        eventSeq: UInt64? = nil,
        computer: UInt64? = 1,
        timeNs: Int64 = baseNs,
        kind: String,
        is isWhat: RecordLineIs = .fact,
        fields: [String: JSONValue] = [:],
        outside: String? = nil,
        inside: String? = nil
    ) -> RecordLine {
        let source: JSONValue
        let version: Int64
        if let inside {
            source = .object(["inside": .string(inside)])
            version = 2
        } else if let outside {
            source = .object(["outside": .string(outside)])
            version = 1
        } else {
            source = .object(["engine_event": .uint(eventSeq ?? seq), "history": .string(history)])
            version = 1
        }
        let scope = computer.map { "c\($0)" } ?? "engine"
        var obj: [String: JSONValue] = fields
        obj["v"] = .int(version)
        obj["seq"] = .uint(seq)
        obj["prev"] = .string(String(repeating: "0", count: 64))
        obj["time"] = .string(rfc3339(ns: timeNs))
        obj["computer"] = .string(scope)
        obj["source"] = source
        obj["is"] = .string(inside != nil ? "report" : isWhat.rawValue)
        obj["kind"] = .string(kind)
        let raw = String(decoding: JSONValue.object(obj).json(), as: UTF8.self)
        return try! RecordLine.decode(line: raw)
    }

    /// Wraps a decoded `RecordLine` into protocol-v10 `PresenterRecordRow` wire JSON for `TestPresenterBackend`,
    /// preserving the real C parser's `shown`, `query`, `hostOutcome`, `isLoss`, and `isMomentMark`.
    static func presenterRow(from line: RecordLine, rowComputer: UInt64? = nil) -> JSONValue {
        let shown: String = switch EpistemicClassifier.classify(recordLine: line) {
        case .report: "report"
        case .gap: "gap"
        case .fact, .opinion, .unreadable: "fact"
        }
        let query: String
        if shown == "report" {
            query = "report"
        } else if shown == "gap" {
            query = "gap"
        } else {
            switch line.kind {
            case .modelCall: query = "model_call"
            case .toolCall: query = "tool_call"
            case .fileChange: query = "file_change"
            case .hostReached: query = "host_reached"
            default: query = "control"
            }
        }
        let outcome: String? = if line.kind == .hostReached {
            switch line.hostOutcome {
            case .reached: nil
            case .refused: "refused"
            case .failed: "failed"
            }
        } else {
            nil
        }
        let writtenBack = line.kind == .diskGap && !line.isLoss
        let readRow = JSONValue.members([
            "seq": .uint(line.seq),
            "time_ns": .int(line.timeNs),
            "shown": .string(shown),
            "query": .string(query),
            "outcome": outcome.map(JSONValue.string),
            "written_back": writtenBack ? .bool(true) : nil,
            "moment": line.isMomentMark ? .bool(true) : nil,
        ])
        let owner: UInt64? = if let rowComputer {
            rowComputer
        } else if case .computer(let c) = line.computer {
            c
        } else {
            nil
        }
        return .members([
            "computer": owner.map(JSONValue.uint),
            "seq": .uint(line.seq),
            "sub": .uint(0),
            "row": readRow,
            "raw": .string(line.raw),
        ])
    }

    static func receiptPage(
        rows: [JSONValue],
        status: PresenterReceiptStatus,
        needsComputer: UInt64? = nil,
        segments: [JSONValue] = [],
        isRead: Bool = true,
        code: RavineErrorCode? = nil,
        mayLackLines: Bool = false,
        hasMore: Bool = false,
        disk: PresenterRecordPage.Disk = .init()
    ) -> JSONValue {
        .members([
            "v": .int(10),
            "rows": .array(rows),
            "has_more": .bool(hasMore),
            "is_read": .bool(isRead),
            "code": code.map { .int(Int64($0.rawCode)) },
            "held": .uint(UInt64(rows.count)),
            "may_lack_lines": .bool(mayLackLines),
            "total_lines": .uint(UInt64(rows.count)),
            "total_reports": .uint(0),
            "disk": .members([
                "is_reading": .bool(disk.isReading),
                "has_older": .bool(disk.hasOlder),
                "reached_start": .bool(disk.reachedStart),
                "searched_all": .bool(disk.searchedAll),
                "is_full": .bool(disk.isFull),
                "is_unavailable": .bool(disk.isUnavailable),
            ]),
            "receipt_status": .string(status.rawValue),
            "needs_computer": needsComputer.map(JSONValue.uint),
            "segments": .array(segments),
        ])
    }

    @MainActor
    static func keyEvent(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }

    /// Stages `lines` (oldest-first) into `backend` (stored newest-first as Zig returns them) and updates `feedMeta`.
    static func stageLines(
        _ lines: [RecordLine],
        unreadable: [JSONValue] = [],
        computer: UInt64,
        in backend: TestPresenterBackend,
        host: UInt32 = 0,
        mayLackLines: Bool = false,
        totalLines: UInt64? = nil,
        totalReports: UInt64? = nil,
        logVersion: UInt64? = nil,
        grainVersion: UInt64? = nil,
        firstNs: Int64? = nil,
        disk: PresenterRecordPage.Disk = .init(),
        code: RavineErrorCode? = nil,
        isRead: Bool = true
    ) {
        let gapTimes = lines.filter { EpistemicClassifier.classify(recordLine: $0) == .gap }.map(\.timeNs)
        let rowsNewestFirst = lines.reversed().map { presenterRow(from: $0, rowComputer: computer) } + unreadable
        let reportCount = lines.count { EpistemicClassifier.classify(recordLine: $0) == .report }
        backend.modifyRecord(host: host, computer: computer) { r in
            let nextLog = logVersion ?? ((r.feedMeta?.logVersion ?? 0) + 1)
            let nextGrain = grainVersion ?? ((r.feedMeta?.grainVersion ?? 0) + 1)
            r.rows = rowsNewestFirst
            r.isRead = isRead
            r.code = code
            r.mayLackLines = mayLackLines
            r.totalLines = totalLines
            r.totalReports = totalReports
            r.disk = disk
            r.grainGaps = gapTimes
            r.feedMeta = PresenterFeedMeta(
                logVersion: nextLog,
                grainVersion: nextGrain,
                lastSeq: lines.last?.seq,
                firstNs: firstNs ?? lines.first?.timeNs,
                badSeq: r.feedMeta?.badSeq,
                lines: rowsNewestFirst.count,
                reports: reportCount,
                pulses: r.feedMeta?.pulses ?? 0,
                pulseStratum: r.feedMeta?.pulseStratum ?? 0,
                denials: r.feedMeta?.denials ?? 0,
                isBad: r.feedMeta?.isBad ?? false,
                isUnchecked: r.feedMeta?.isUnchecked ?? false,
                mayLackLines: mayLackLines)
        }
        backend.bump(.record, notify: false)
    }
}

/// The checkpoint line, the record's rows and the check of its chain say what the record and
/// the receipt cut hold, no more.
@MainActor
@Suite struct WorkspaceReviewTests {
    // MARK: Checkpoint line

    static func checkpoint(_ id: UInt64, parent: UInt64?) -> CheckpointRow {
        WorkspaceTestWire.decode(
            CheckpointRow.self,
            PresenterTestWire.checkpointRow(id: id, createdAtNs: Int64(id) * 1_000, trigger: .asked, label: nil, parent: parent))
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
        WorkspaceTestWire.recordLine(
            seq: seq, eventSeq: seq, computer: 1, timeNs: timeNs, kind: "host_reached",
            fields: ["host": .string("\(text).example.com")], outside: "boundary")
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

    /// A span whose presenter segment says lines were left out is cut, while a whole segment is not.
    @Test func aSpanWithReportsLeftOutIsCutThoughAnOlderFactIsHeld() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        h.stageProjection(PresenterTestWire.projection(computers: [
            PresenterTestWire.computerRow(id: 1, name: "web"),
            PresenterTestWire.computerRow(id: 2, name: "parent"),
        ]))
        let line1 = Self.recordLine(1)
        WorkspaceTestWire.stageLines([line1], computer: 1, in: h.backend, mayLackLines: true)
        h.backend.modifyRecord(computer: 1) { r in
            r.receiptPages[.init(from: 1, to: 2)] = WorkspaceTestWire.receiptPage(
                rows: [WorkspaceTestWire.presenterRow(from: line1, rowComputer: 1)],
                status: .cut,
                segments: [PresenterTestWire.receiptSegment(computer: 1, name: "web", after: 0, through: 9_000, isCut: true)])
            r.receiptPages[.init(from: 2, to: 3)] = WorkspaceTestWire.receiptPage(
                rows: [WorkspaceTestWire.presenterRow(from: line1, rowComputer: 1)],
                status: .cut,
                segments: [PresenterTestWire.receiptSegment(computer: 1, name: "web", after: 1, through: 2, isCut: false)])
            r.receiptPages[.init(from: 1, to: 4)] = WorkspaceTestWire.receiptPage(
                rows: [WorkspaceTestWire.presenterRow(from: line1, rowComputer: 1)],
                status: .cut,
                segments: [
                    PresenterTestWire.receiptSegment(computer: 2, name: "parent", after: 1, through: 9_000, isCut: true),
                    PresenterTestWire.receiptSegment(computer: 1, name: "web", after: 0, through: 4, isCut: false),
                ])
        }
        h.sync()

        #expect(WorkspaceScoping.span(bridge: h.bridge, computer: 1, scope: .live).isCut)
        #expect(WorkspaceScoping.span(bridge: h.bridge, computer: 1, scope: .receipt(ReceiptSpan(from: 1, to: 2))).isCut)
        #expect(!WorkspaceScoping.span(bridge: h.bridge, computer: 1, scope: .receipt(ReceiptSpan(from: 2, to: 3))).isCut)
        #expect(WorkspaceScoping.span(bridge: h.bridge, computer: 1, scope: .receipt(ReceiptSpan(from: 1, to: 4))).isCut)
    }

    /// Why a record could not be read comes with its computer: another reason is said as it comes, though the
    /// record has not moved on.
    @Test func whyARecordCannotBeReadIsTheLatestReason() async throws {
        let h = try PresenterHarness()
        h.stageProjection(PresenterTestWire.projection(computers: [PresenterTestWire.computerRow(id: 1, name: "web")]))
        let cache = WorkspaceSpanCache()
        func reason(_ code: RavineErrorCode) -> RavineErrorCode? {
            h.backend.modifyHost(0) { host in
                host.records = [:]
                host.computers = host.computers?.map { c in
                    PresenterComputer(
                        id: c.id, name: c.name, state: c.state, networkMode: c.networkMode, pauseCause: c.pauseCause,
                        askRevision: c.askRevision, recordCode: code.rawCode)
                }
            }
            h.backend.bump(.fleet, notify: false)
            h.bridge.sync()
            return cache.resolve(bridge: h.bridge, computerId: 1, scope: .live).recordError?.code
        }
        let versions = h.bridge.recordVersion
        #expect(reason(.driverFailed) == .driverFailed)
        #expect(reason(.tableFull) == .tableFull)
        #expect(h.bridge.recordVersion == versions)
        await h.close()
    }

    /// A record cut to its bounds that holds no readable line (empty or unreadable-only) still says
    /// lines may be missing, while an unresolved receipt or a whole empty record does not.
    @Test func aRecordCutToNoLineStillSaysItIsCut() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        h.stageProjection(PresenterTestWire.projection(computers: [
            PresenterTestWire.computerRow(id: 1, name: "cut"),
            PresenterTestWire.computerRow(id: 2, name: "whole"),
            PresenterTestWire.computerRow(id: 3, name: "unread"),
        ]))
        WorkspaceTestWire.stageLines([], computer: 1, in: h.backend, mayLackLines: true)
        WorkspaceTestWire.stageLines([], computer: 2, in: h.backend, mayLackLines: false)
        WorkspaceTestWire.stageLines(
            [], unreadable: [PresenterTestWire.unreadableRow(seq: 3, computer: 3, text: "bad", raw: "bad")],
            computer: 3, in: h.backend, mayLackLines: true)
        h.sync()

        let cutLive = WorkspaceScoping.span(bridge: h.bridge, computer: 1, scope: .live)
        #expect(cutLive.lines.isEmpty && cutLive.isCut && SpanWholeness(cutLive).mayLackLines)

        let unresolved = WorkspaceScoping.span(bridge: h.bridge, computer: 1, scope: .receipt(ReceiptSpan(from: 5, to: 9)))
        #expect(!unresolved.window.isResolved && !unresolved.isCut)

        let whole = WorkspaceScoping.span(bridge: h.bridge, computer: 2, scope: .live)
        #expect(!whole.isCut && !SpanWholeness(whole).mayLackLines)

        let unreadCut = WorkspaceScoping.span(bridge: h.bridge, computer: 3, scope: .live)
        #expect(unreadCut.lines.isEmpty && !unreadCut.unreadable.isEmpty && unreadCut.isCut)
    }

    /// A receipt bounded by time holds the lines of its own record, including when the wall clock steps back.
    @Test func aTimeWindowReadsTheTimesOfItsOwnRecord() {
        func lines(seconds: [Int64]) -> [RecordLine] {
            seconds.enumerated().map { index, second in
                WorkspaceTestWire.recordLine(
                    seq: UInt64(index + 1), computer: 1, timeNs: second * 1_000_000_000, kind: "model_call", outside: "boundary")
            }
        }
        let window = WorkspaceWindow.time(from: 12_000_000_000, to: 40_000_000_000)
        #expect(WorkspaceScoping.slice(lines(seconds: [10, 20, 30, 40, 50]), window: window).map(\.seq) == [2, 3, 4])
        // The clock went back after line 2.
        #expect(WorkspaceScoping.slice(lines(seconds: [10, 30, 11, 50, 12]), window: window).map(\.seq) == [2])
    }
}
