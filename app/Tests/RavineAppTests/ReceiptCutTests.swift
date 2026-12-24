import Foundation
@testable import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

extension ReceiptCut {
    /// Where a computer came from, as its record alone says.
    static func origin(record: RecordLog?, of computer: UInt64) -> Origin { record?.origin ?? .unknown }
}

/// The app cuts a receipt from the records it holds as the engine does (`receiptAcross` in
/// `engine/src/loop/server.zig`): by the lines of the checkpoints taken at its ends, across the
/// computers a fork descends from.
@Suite struct ReceiptCutTests {
    static let h = Wire.historyHex(1)

    /// A record built line by line: checkpoints taken or gone back to, and other lines.
    struct Builder {
        let computer: UInt64
        var lines: [RecordLine] = []
        var lastCheckpoint: UInt64?

        init(_ computer: UInt64) {
            self.computer = computer
        }

        private mutating func add(_ kind: String, _ fields: [String: Any]) {
            let seq = UInt64(lines.count + 1)
            var fields = fields
            fields["computer_id"] = computer
            lines.append(Wire.recordLine(
                seq: seq, history: ReceiptCutTests.h, eventSeq: computer * 1000 + seq, computer: computer,
                timeNs: 1_764_000_000_000_000_000 + Int64(seq), kind: kind, fields: fields))
        }

        mutating func added(parentComputer: UInt64? = nil, parentCheckpoint: UInt64? = nil) {
            lastCheckpoint = parentCheckpoint
            add("computer_added", [
                "name": "c\(computer)", "state": "setting_up", "network_mode": "open",
                "parent_computer": Wire.null(parentComputer), "parent_checkpoint": Wire.null(parentCheckpoint), "op": NSNull(),
            ])
        }

        mutating func taken(_ cp: UInt64) {
            add("computer_checkpoint", ["checkpoint": cp, "parent": Wire.null(lastCheckpoint), "taken": true])
            lastCheckpoint = cp
        }

        mutating func wentBack(_ cp: UInt64) {
            add("computer_checkpoint", ["checkpoint": cp, "parent": Wire.null(lastCheckpoint), "taken": false])
            lastCheckpoint = cp
        }

        mutating func addCheckpoint(_ cp: UInt64, parent: UInt64?, taken: Bool) {
            add("computer_checkpoint", ["checkpoint": cp, "parent": Wire.null(parent), "taken": taken])
        }

        /// A line of a helper's source or of the recorder, as a helper's link has them written.
        mutating func outside(_ source: String, _ kind: String, _ fields: [String: Any]) {
            let seq = UInt64(lines.count + 1)
            let inside = ["kernel_ring", "cli_report"].contains(source)
            var line = Wire.recordLine(
                seq: seq, history: ReceiptCutTests.h, eventSeq: 0, computer: computer,
                timeNs: 1_764_000_000_000_000_000 + Int64(seq), kind: kind, is: inside ? "report" : "fact", fields: fields, outside: source)
            // A program inside is named so, in lines of the second version.
            if inside {
                let raw = line.raw.replacingOccurrences(of: "\"outside\"", with: "\"inside\"").replacingOccurrences(of: "\"v\":1", with: "\"v\":2")
                line = try! RecordLine.decode(line: raw)
            }
            lines.append(line)
        }

        /// A count of `source` opens, in a helper of the process `process`.
        mutating func opens(_ source: String, _ count: Int, process: Int, version: Int = 2) {
            let named = ["kernel_ring", "cli_report"].contains(source) ? "inside" : "outside"
            outside("recorder", "mark", ["mark": "count_open", "count": ["id": count, "source": [named: source]], "process": process, "source_version": version])
        }

        /// A helper's count of the disk tap opens: its process names the helper.
        mutating func tapOpens(_ count: Int, process: Int, version: Int = 2) {
            opens("disk_tap", count, process: process, version: version)
        }

        /// The mark of the moment checkpoint `since` was taken.
        mutating func moment(_ since: UInt64, count: Int, n: Int) {
            outside("disk_tap", "control", ["control": "checkpoint_moment", "since": since, "count": ["id": count, "n": n]])
        }

        /// A file changed after checkpoint `since`, or, from an older helper, that names none.
        mutating func file(_ path: String, since: UInt64?, count: Int, n: Int) {
            var fields: [String: Any] = ["op": "create", "path": path, "count": ["id": count, "n": n]]
            fields["since"] = since
            outside("disk_tap", "file_change", fields)
        }

        /// Lines of the count `count` are missing.
        mutating func gap(_ count: Int, first: Int, missing: Int) {
            outside("recorder", "gap", ["count": ["id": count], "first": first, "missing": missing])
        }

        /// The record lost its lines from here to what was its end, a checkpoint's among them, whose line the
        /// engine writes again.
        mutating func lost(_ cp: UInt64) {
            outside("recorder", "gap", ["named": "segment", "first_line": lines.count + 1])
            add("computer_checkpoint", ["checkpoint": cp, "parent": Wire.null(lastCheckpoint), "taken": true, "written_again": true])
            lastCheckpoint = cp
        }

        mutating func state(_ state: String) { add("computer_state", ["state": state]) }

        private static let zeros64 = String(repeating: "0", count: 64)
        private static let computerStateKind = RecordLineKind.event(.computerState)
        /// What the library reads of a `computer_state` line.
        static let state = Wire.recordLine(
            seq: 1, history: ReceiptCutTests.h, eventSeq: 1, computer: 1, timeNs: 1_764_000_000_000_000_000, kind: "computer_state",
            fields: ["computer_id": 1, "state": "running"]).reading

        mutating func work() {
            let seq = UInt64(lines.count + 1)
            let eventSeq = computer * 1000 + seq
            let timeNs: Int64 = 1_764_000_000_000_000_000 + Int64(seq)
            let timeString = Wire.rfc3339(timeNs)
            let time = Date(timeIntervalSince1970: TimeInterval(timeNs) / 1_000_000_000)
            let raw = "{\"computer\":\"c\(computer)\",\"computer_id\":\(computer),\"is\":\"fact\",\"kind\":\"computer_state\",\"prev\":\"\(Self.zeros64)\",\"seq\":\(seq),\"source\":{\"engine_event\":\(eventSeq),\"history\":\"\(ReceiptCutTests.h)\"},\"state\":\"running\",\"time\":\"\(timeString)\",\"v\":1}"
            lines.append(RecordLine(
                v: 1, seq: seq, prev: Self.zeros64, time: time, timeString: timeString, timeNs: timeNs,
                computer: .computer(computer), source: .engineEvent(seq: eventSeq, history: ReceiptCutTests.h),
                is: .fact, kind: Self.computerStateKind,
                fields: ["computer_id": .int(Int64(computer)), "state": .string("running")],
                raw: raw, reading: Self.state))
        }

        var log: RecordLog { RecordLog(lines: lines) }
        var lastSeq: UInt64 { UInt64(lines.count) }
    }

    /// The files whose lines a receipt of one computer holds, in the order of the record.
    static func files(_ span: ReceiptSpan, _ log: RecordLog) -> [String]? {
        guard case .cut(let cut) = cut(span, of: 1, logs: [1: log], origins: [1: .setUp]) else { return nil }
        return cut.segments.flatMap { log.lines(in: $0) }.filter { $0.kind == .fileChange }.compactMap { $0.fields["path"]?.stringValue }
    }

    /// A file's line comes to the record after the line of the checkpoint that holds the file: it is
    /// in the receipt of the checkpoint it names, and in no other.
    @Test func aFilesLineIsInTheReceiptOfTheCheckpointItNames() {
        var b = Builder(1)
        b.added()
        b.state("running")
        b.tapOpens(7, process: 70)
        b.moment(0, count: 7, n: 1)
        b.file("/a", since: 0, count: 7, n: 2)
        b.taken(1)
        b.file("/late", since: 0, count: 7, n: 3)
        b.moment(1, count: 7, n: 4)
        b.file("/b", since: 1, count: 7, n: 5)
        b.taken(2)
        b.file("/later", since: 1, count: 7, n: 6)
        b.moment(2, count: 7, n: 7)
        b.file("/c", since: 2, count: 7, n: 8)
        b.taken(3)
        #expect(Self.files(.init(endingAt: 1), b.log) == ["/a", "/late"])
        #expect(Self.files(.init(from: 1, to: 2), b.log) == ["/b", "/later"])
        #expect(Self.files(.init(from: 1, to: 3), b.log) == ["/b", "/later", "/c"])
        #expect(Self.files(.init(endingAt: 3), b.log) == ["/c"])
    }

    /// What changed since the last checkpoint is what no receipt holds yet: also a line that comes before
    /// the checkpoint's own is left out by the checkpoint it names, and one gone back to begins again.
    @Test func theFilesSinceTheLastCheckpointAreThoseNoReceiptHolds() {
        func since(_ b: Builder, forkedAt: UInt64? = nil) -> (UInt64, [String])? {
            b.log.sinceCheckpoint(forkedAt: forkedAt).map { ($0.checkpoint, $0.fileChanges.compactMap { $0.fields["path"]?.stringValue }) }
        }
        var b = Builder(1)
        b.added()
        b.state("running")
        b.tapOpens(7, process: 70)
        b.moment(0, count: 7, n: 1)
        b.file("/a", since: 0, count: 7, n: 2)
        #expect(since(b) == nil, "no checkpoint to count from")
        #expect(since(b, forkedAt: 9)! == (9, ["/a"]))
        b.taken(1)
        b.file("/late", since: 0, count: 7, n: 3)
        #expect(since(b)! == (1, []))
        b.moment(1, count: 7, n: 4)
        b.file("/b", since: 1, count: 7, n: 5)
        b.file("/old-helper", since: nil, count: 7, n: 6)
        #expect(since(b)! == (1, ["/b", "/old-helper"]))
        b.taken(2)
        #expect(since(b)! == (2, []))
        b.wentBack(1)
        b.file("/after", since: nil, count: 7, n: 7)
        #expect(since(b)! == (1, ["/after"]))
    }

    /// The lines that say something is missing, by number, that a receipt of one computer holds.
    static func gaps(_ span: ReceiptSpan, _ log: RecordLog) -> [UInt64]? {
        guard case .cut(let cut) = cut(span, of: 1, logs: [1: log], origins: [1: .setUp]) else { return nil }
        return cut.segments.flatMap { log.lines(in: $0) }.filter { $0.kind == .gap }.map(\.seq)
    }

    /// What is missing of a source may be of each checkpoint from the last its helper marked to the next it
    /// marks: the line that says so can come after the line of the checkpoint it is about.
    @Test func aGapIsInTheReceiptsItReachesAndNotWhereItsLineStands() {
        var b = Builder(1)
        b.added()
        b.state("running")
        b.tapOpens(7, process: 70)
        b.moment(0, count: 7, n: 1)
        b.file("/a", since: 0, count: 7, n: 2)
        b.taken(1)
        b.gap(7, first: 3, missing: 2)
        let gap = b.lastSeq
        b.moment(1, count: 7, n: 5)
        b.file("/b", since: 1, count: 7, n: 6)
        #expect(b.log.sinceCheckpoint(forkedAt: nil)?.fileGapCount == 0, "what is missing is from before #1")
        b.taken(2)
        #expect(Self.gaps(.init(endingAt: 1), b.log) == [gap])
        #expect(Self.gaps(.init(from: 1, to: 2), b.log) == [])
        #expect(b.log.fileGaps.map(\.seq) == [gap])
    }

    /// Lines the record itself lost may have been of the checkpoint whose line was among them, and of the
    /// next one, as what ran went on while the engine was gone: each says so, and one receipt of both once.
    @Test func theLinesTheRecordLostAreMissingInEachReceiptTheyReach() {
        var b = Builder(1)
        b.added()
        b.state("running")
        b.tapOpens(7, process: 70)
        b.moment(0, count: 7, n: 1)
        b.taken(1)
        b.lost(2)
        let loss = b.lastSeq - 1
        b.work()
        #expect(b.log.sinceCheckpoint(forkedAt: nil)?.fileGapCount == 1, "a change since #2 may be among them")
        b.taken(3)
        b.work()
        b.taken(4)
        #expect(Self.gaps(.init(endingAt: 1), b.log) == [])
        #expect(Self.gaps(.init(from: 1, to: 2), b.log) == [loss])
        #expect(Self.gaps(.init(from: 2, to: 3), b.log) == [loss])
        #expect(Self.gaps(.init(from: 1, to: 3), b.log) == [loss])
        #expect(Self.gaps(.init(from: 3, to: 4), b.log) == [])
        #expect(b.log.fileGaps.map(\.seq) == [loss])
    }

    /// So is a line of any source of the helper's: a host reached and a program started just before a
    /// checkpoint are of that checkpoint's receipt, though their lines come after its own.
    @Test func aLineOfEachSourceIsInTheReceiptOfTheCheckpointItNames() {
        var b = Builder(1)
        b.added()
        b.state("running")
        let sources = [("boundary", "request", 7), ("kernel_ring", "exec", 8), ("cli_report", "program_account", 9)]
        for (source, _, count) in sources {
            b.opens(source, count, process: 70)
            b.outside(source, "control", ["control": "checkpoint_moment", "since": 0, "count": ["id": count, "n": 1]])
        }
        b.taken(1)
        for (source, kind, count) in sources {
            b.outside(source, kind, ["what": "late", "since": 0, "count": ["id": count, "n": 2]])
            b.outside(source, "control", ["control": "checkpoint_moment", "since": 1, "count": ["id": count, "n": 3]])
            b.outside(source, kind, ["what": "next", "since": 1, "count": ["id": count, "n": 4]])
            // Lost and sent again: the record holds it.
            b.opens(source, count + 10, process: 70)
            b.outside(source, kind, ["what": "late", "since": 0, "count": ["id": count + 10, "n": 1]])
        }
        b.taken(2)
        let log = b.log
        func held(_ span: ReceiptSpan) -> [String] {
            guard case .cut(let cut) = Self.cut(span, of: 1, logs: [1: log], origins: [1: .setUp]) else { return ["not cut"] }
            return ReceiptCut.lines(of: cut.segments) { _ in log }.compactMap { line in
                line.fields["what"]?.stringValue.map { "\(line.kind.rawValue) \($0)" }
            }
        }
        #expect(held(.init(endingAt: 1)) == ["request late", "exec late", "program_account late"])
        #expect(held(.init(from: 1, to: 2)) == ["request next", "exec next", "program_account next"])
    }

    /// Lines an older helper wrote name no checkpoint, and are placed by where they are.
    @Test func aFilesLineThatNamesNoCheckpointIsPlacedByWhereItIs() {
        var b = Builder(1)
        b.added()
        b.tapOpens(7, process: 70, version: 1)
        b.file("/a", since: nil, count: 7, n: 1)
        b.taken(1)
        b.file("/late", since: nil, count: 7, n: 2)
        b.taken(2)
        #expect(Self.files(.init(endingAt: 1), b.log) == ["/a"])
        #expect(Self.files(.init(from: 1, to: 2), b.log) == ["/late"])
    }

    /// A count lost has its lines sent again in another: one the record held is listed once. And what
    /// a helper wrote after the save a restore took was put away with its disk.
    @Test func aFileSentAgainOrPutAwayIsInNoReceipt() {
        var b = Builder(1)
        b.added()
        b.state("running")
        b.tapOpens(7, process: 70)
        b.moment(0, count: 7, n: 1)
        b.file("/a", since: 0, count: 7, n: 2)
        b.taken(1)
        b.moment(1, count: 7, n: 3)
        b.file("/b", since: 1, count: 7, n: 4)
        // The same helper, in another count, with what was not acknowledged.
        b.tapOpens(8, process: 70)
        b.file("/a", since: 0, count: 8, n: 1)
        b.moment(1, count: 8, n: 2)
        b.file("/b2", since: 1, count: 8, n: 3)
        // A restore to 1: the save is checkpoint 2, and the files after it go with the disk.
        b.outside("recorder", "note", [:])
        b.taken(2)
        b.moment(2, count: 8, n: 4)
        b.file("/gone", since: 2, count: 8, n: 5)
        b.wentBack(1)
        b.tapOpens(9, process: 71)
        b.moment(2, count: 9, n: 1)
        b.file("/new", since: 2, count: 9, n: 2)
        b.taken(3)
        #expect(Self.files(.init(endingAt: 1), b.log) == ["/a"])
        #expect(Self.files(.init(from: 1, to: 2), b.log) == ["/b", "/b2"])
        #expect(Self.files(.init(from: 1, to: 3), b.log) == ["/new"])
        // Read page by page, and with older lines let go, the lines held are placed the same.
        var paged = RecordLog()
        for line in b.lines { paged.merge([line]) }
        #expect(Self.files(.init(from: 1, to: 3), paged) == ["/new"])
    }

    /// A mark that says some reports from before it may still come leaves what comes after it at its word,
    /// in the next count too. What comes again before that mark does is listed once.
    @Test func aReportReadAfterItsMarkIsInItsReceiptThoughItsCountWasLost() {
        var b = Builder(1)
        b.added()
        b.state("running")
        func moment(_ since: Int, _ count: Int, _ n: Int, unread: Bool = false) {
            var fields: [String: Any] = ["control": "checkpoint_moment", "since": since, "count": ["id": count, "n": n]]
            if unread {
                fields["late"] = true
                fields["unread"] = true
            }
            b.outside("kernel_ring", "control", fields)
        }
        func started(_ pid: Int, since: Int, _ count: Int, _ n: Int) {
            b.outside("kernel_ring", "process", ["pid": pid, "since": since, "count": ["id": count, "n": n]])
        }
        func programs(_ span: ReceiptSpan) -> [Int64] {
            let log = b.log
            guard case .cut(let cut) = Self.cut(span, of: 1, logs: [1: log], origins: [1: .setUp]) else { return [] }
            return ReceiptCut.lines(of: cut.segments) { _ in log }.compactMap { $0.fields["pid"]?.int64Value }
        }
        b.opens("kernel_ring", 7, process: 70)
        moment(0, 7, 1)
        started(10, since: 0, 7, 2)
        moment(1, 7, 4, unread: true)
        b.taken(1)
        // The same helper, in another count, with what was not acknowledged: the first program and the mark.
        b.opens("kernel_ring", 8, process: 70)
        started(10, since: 0, 8, 1)
        moment(1, 8, 3, unread: true)
        started(11, since: 0, 8, 4)
        started(12, since: 1, 8, 5)
        moment(2, 8, 6)
        b.taken(2)
        // And in a third with what it said after that, all of it held.
        b.opens("kernel_ring", 9, process: 70)
        started(11, since: 0, 9, 1)
        started(12, since: 1, 9, 2)
        #expect(programs(.init(endingAt: 1)) == [10, 11])
        #expect(programs(.init(from: 1, to: 2)) == [12])
    }

    /// Rows are found by their line numbers: a computer's lines stay in the order of its record though
    /// one of a stretch before a restore came after lines of the stretch behind it.
    @Test func theLinesOfAReceiptAcrossARestoreStayInOrder() {
        var b = Builder(1)
        b.added()
        b.state("running")
        b.tapOpens(7, process: 70)
        b.moment(0, count: 7, n: 1)
        b.taken(1)
        b.moment(1, count: 7, n: 2)
        b.taken(2)
        b.taken(3)
        b.wentBack(2)
        b.file("/late", since: 1, count: 7, n: 3)
        b.work()
        b.taken(4)
        let log = b.log
        guard case .cut(let cut) = Self.cut(.init(from: 1, to: 4), of: 1, logs: [1: log], origins: [1: .setUp]) else {
            Issue.record("not cut")
            return
        }
        #expect(cut.segments.count == 2)
        let seqs = ReceiptCut.lines(of: cut.segments) { _ in log }.map(\.seq)
        #expect(seqs == seqs.sorted() && Set(seqs).count == seqs.count)
        #expect(Self.files(.init(from: 1, to: 4), log) == ["/late"])
    }

    /// A receipt can hold every checkpoint of a long record: each file is in it once.
    @Test func aReceiptOverManyCheckpointsHoldsEachOfTheirFiles() {
        var b = Builder(1)
        b.added()
        b.state("running")
        b.tapOpens(1, process: 7)
        b.moment(0, count: 1, n: 1)
        for cp in 1...300 as ClosedRange<UInt64> {
            for file in 0..<30 { b.file("/\(cp)/\(file)", since: cp - 1, count: 1, n: Int(cp) * 40 + file) }
            b.taken(cp)
            b.moment(cp, count: 1, n: Int(cp) * 40 + 35)
        }
        let log = b.log
        guard case .cut(let cut) = Self.cut(.init(from: 1, to: 300), of: 1, logs: [1: log], origins: [1: .setUp]) else {
            Issue.record("not cut")
            return
        }
        let held = ReceiptCut.lines(of: cut.segments) { _ in log }
        #expect(held.count { $0.kind == .fileChange } == 299 * 30)
    }

    static func cut(
        _ span: ReceiptSpan, of computer: UInt64, logs: [UInt64: RecordLog], origins: [UInt64: ReceiptCut.Origin]
    ) -> ReceiptCut.Outcome {
        ReceiptCut.of(span: span, computer: computer, log: { logs[$0] }, origin: { origins[$0] ?? .unknown })
    }

    @Test func aReceiptEndingAtACheckpointStartsAtTheOneTakenBefore() {
        var a = Builder(1)
        a.added()
        a.work()
        a.taken(10)
        a.work()
        a.wentBack(10)
        a.work()
        a.taken(11)
        let logs = [UInt64(1): a.log]
        let origins: [UInt64: ReceiptCut.Origin] = [1: .setUp]
        // The first receipt runs from the record's first line; after wentBack(10) at seq 5,
        // the rolled-back seq 4 is excluded so receipt 11 begins at seq 5 (afterSeq 4), matching
        // `server.zig`'s `causalPieces`.
        #expect(Self.cut(ReceiptSpan(endingAt: 10), of: 1, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: nil, throughSeq: 3)])))
        #expect(Self.cut(ReceiptSpan(endingAt: 11), of: 1, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 4, throughSeq: 7)])))
        #expect(Self.cut(ReceiptSpan(from: 10, to: 11), of: 1, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 4, throughSeq: 7)])))
        // Backwards, or of a checkpoint not taken here.
        #expect(Self.cut(ReceiptSpan(from: 11, to: 10), of: 1, logs: logs, origins: origins) == .notOnTheWay)
        #expect(Self.cut(ReceiptSpan(endingAt: 99), of: 1, logs: logs, origins: origins) == .unknown)
        #expect(Self.cut(ReceiptSpan(endingAt: 10), of: 2, logs: logs, origins: origins) == .needsRecord(2))
    }

    /// A line the app cannot read may be a checkpoint it took: only one between the mark before
    /// and the receipt's last can move where the receipt starts.
    @Test func anUnreadableLineMattersOnlyBetweenTheMarksAroundTheStart() {
        var a = Builder(1)
        a.added()
        while a.lastSeq < 99 { a.work() }
        a.taken(10)
        while a.lastSeq < 199 { a.work() }
        a.taken(11)
        #expect(a.lines[99].seq == 100 && a.lines[199].seq == 200)
        func log(unreadableAt bad: UInt64) -> RecordLog {
            RecordLog(entries: a.lines.map { line in
                line.seq == bad
                    ? .unreadable(UnreadableRecordLine(seq: bad, after: nil, raw: "{}", reason: "RecordLine: no prev"))
                    : .line(line)
            })
        }
        let origins: [UInt64: ReceiptCut.Origin] = [1: .setUp]
        let early = [UInt64(1): log(unreadableAt: 3)]
        // Before #10's line: the receipt that ends at #11 still starts at #10.
        #expect(Self.cut(ReceiptSpan(endingAt: 11), of: 1, logs: early, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 100, throughSeq: 200)])))
        // It may be a checkpoint before #10, where the receipt that ends at #10 would start.
        #expect(Self.cut(ReceiptSpan(endingAt: 10), of: 1, logs: early, origins: origins) == .unknown)
        // Between #10 and #11: the receipt that ends at #11 may start at it.
        #expect(Self.cut(ReceiptSpan(endingAt: 11), of: 1, logs: [1: log(unreadableAt: 150)], origins: origins) == .unknown)
        // After #11: it changes neither.
        a.work()
        let late = [UInt64(1): log(unreadableAt: 201)]
        #expect(Self.cut(ReceiptSpan(endingAt: 11), of: 1, logs: late, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 100, throughSeq: 200)])))
    }

    /// Base takes #10 and #11, then #12 after the fork; the fork, made at #11, takes #20. A
    /// grandchild made at the fork's #20 takes #30.
    static func lineage() -> (logs: [UInt64: RecordLog], origins: [UInt64: ReceiptCut.Origin], seqs: [String: UInt64]) {
        var base = Builder(1)
        base.added()
        base.taken(10)
        base.work()
        base.taken(11)
        let fork11 = base.lastSeq
        base.work()
        base.taken(12)
        var fork = Builder(2)
        fork.added(parentComputer: 1, parentCheckpoint: 11)
        fork.work()
        fork.taken(20)
        var grand = Builder(3)
        grand.added(parentComputer: 2, parentCheckpoint: 20)
        grand.work()
        grand.taken(30)
        return (
            [1: base.log, 2: fork.log, 3: grand.log],
            [1: .setUp, 2: .fork(computer: 1, checkpoint: 11), 3: .fork(computer: 2, checkpoint: 20)],
            ["base10": 2, "base11": fork11, "fork20": fork.lastSeq, "grand30": grand.lastSeq])
    }

    @Test func aSpanFromAnAncestorHoldsTheLinesOfEveryComputerOnTheWay() {
        let (logs, origins, seqs) = Self.lineage()
        // From base's #10 to the fork's #20: base after #10 up to #11, then the fork up to #20.
        #expect(Self.cut(ReceiptSpan(from: 10, to: 20), of: 2, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [
                .init(computer: 1, afterSeq: seqs["base10"], throughSeq: seqs["base11"]!),
                .init(computer: 2, afterSeq: nil, throughSeq: seqs["fork20"]!),
            ])))
        // From the fork point itself: only the fork's lines.
        #expect(Self.cut(ReceiptSpan(from: 11, to: 20), of: 2, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 2, afterSeq: nil, throughSeq: seqs["fork20"]!)])))
        // Two forks down.
        #expect(Self.cut(ReceiptSpan(from: 10, to: 30), of: 3, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [
                .init(computer: 1, afterSeq: seqs["base10"], throughSeq: seqs["base11"]!),
                .init(computer: 2, afterSeq: nil, throughSeq: seqs["fork20"]!),
                .init(computer: 3, afterSeq: nil, throughSeq: seqs["grand30"]!),
            ])))
    }

    @Test func aCheckpointOffTheWayIsRefusedAsTheEngineRefusesIt() {
        var (logs, origins, _) = Self.lineage()
        // Taken of the ancestor after the fork.
        #expect(Self.cut(ReceiptSpan(from: 12, to: 20), of: 2, logs: logs, origins: origins) == .notOnTheWay)
        // Of a peer set up on its own.
        var peer = Builder(4)
        peer.added()
        peer.taken(40)
        logs[4] = peer.log
        origins[4] = .setUp
        #expect(Self.cut(ReceiptSpan(from: 40, to: 20), of: 2, logs: logs, origins: origins) == .notOnTheWay)
        // Of a sibling fork of the same base.
        var sibling = Builder(5)
        sibling.added(parentComputer: 1, parentCheckpoint: 11)
        sibling.taken(50)
        logs[5] = sibling.log
        origins[5] = .fork(computer: 1, checkpoint: 11)
        #expect(Self.cut(ReceiptSpan(from: 50, to: 20), of: 2, logs: logs, origins: origins) == .notOnTheWay)
    }

    @Test func whatTheRecordsHeldDoNotSayIsNeverGuessed() {
        let (logs, origins, _) = Self.lineage()
        // The ancestor's record is not read yet.
        var noBase = logs
        noBase[1] = nil
        #expect(Self.cut(ReceiptSpan(from: 10, to: 20), of: 2, logs: noBase, origins: origins) == .needsRecord(1))
        // Where the fork came from is not known.
        var unknown = origins
        unknown[2] = .unknown
        #expect(Self.cut(ReceiptSpan(from: 10, to: 20), of: 2, logs: logs, origins: unknown) == .unknown)
        // A record cut short may have lost the line of a checkpoint.
        var long = Builder(6)
        long.added()
        for _ in 0..<RecordLog.capacity { long.work() }
        long.taken(60)
        let truncated = long.log
        #expect(truncated.isTruncated)
        #expect(Self.cut(ReceiptSpan(endingAt: 60), of: 6, logs: [6: truncated], origins: [6: .setUp]) == .unknown)
        #expect(Self.cut(ReceiptSpan(from: 1, to: 60), of: 6, logs: [6: truncated], origins: [6: .setUp]) == .unknown)
    }

    /// A fork made at a checkpoint its source inherited and never took: the walk goes on up to
    /// the computer that took it, as long as each fork on the way was made at that checkpoint.
    @Test func aForkAtAnInheritedCheckpointIsCutThroughItsSource() {
        var base = Builder(1)
        base.added()
        base.taken(10)
        base.work()
        base.taken(11)
        var middle = Builder(2)
        middle.added(parentComputer: 1, parentCheckpoint: 11)
        middle.work()
        var last = Builder(3)
        last.added(parentComputer: 2, parentCheckpoint: 11)
        last.work()
        last.taken(30)
        let logs: [UInt64: RecordLog] = [1: base.log, 2: middle.log, 3: last.log]
        let origins: [UInt64: ReceiptCut.Origin] = [1: .setUp, 2: .fork(computer: 1, checkpoint: 11), 3: .fork(computer: 2, checkpoint: 11)]
        // The middle computer holds none of the lines on the way.
        #expect(Self.cut(ReceiptSpan(from: 10, to: 30), of: 3, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [
                .init(computer: 1, afterSeq: 2, throughSeq: 4),
                .init(computer: 3, afterSeq: nil, throughSeq: last.lastSeq),
            ])))
        // A middle computer forked at another checkpoint than the one passed down: no such way.
        var other = origins
        other[2] = .fork(computer: 1, checkpoint: 10)
        #expect(Self.cut(ReceiptSpan(from: 10, to: 30), of: 3, logs: logs, origins: other) == .notOnTheWay)
    }

    /// A fork made at a checkpoint its source holds from its own source, older than the one its
    /// source was forked at: the engine cuts it through the computer that took the checkpoint
    /// (`receiptAcross`, the `inherit` computer of `engine/src/loop/server.zig`'s tests).
    @Test func aForkAtAnOlderInheritedCheckpointIsCutAsTheEngineCutsIt() {
        var base = Builder(1)
        base.added()
        base.taken(10)
        base.work()
        base.taken(11)
        let base11 = base.lastSeq
        base.work()
        base.taken(12)
        var middle = Builder(2)
        middle.added(parentComputer: 1, parentCheckpoint: 12)
        middle.work()
        var last = Builder(3)
        last.added(parentComputer: 2, parentCheckpoint: 11)
        last.work()
        last.taken(30)
        let logs: [UInt64: RecordLog] = [1: base.log, 2: middle.log, 3: last.log]
        let origins: [UInt64: ReceiptCut.Origin] = [1: .setUp, 2: .fork(computer: 1, checkpoint: 12), 3: .fork(computer: 2, checkpoint: 11)]
        #expect(Self.cut(ReceiptSpan(from: 10, to: 30), of: 3, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [
                .init(computer: 1, afterSeq: 2, throughSeq: base11),
                .init(computer: 3, afterSeq: nil, throughSeq: last.lastSeq),
            ])))
        // From the checkpoint itself: only the last computer's lines.
        #expect(Self.cut(ReceiptSpan(from: 11, to: 30), of: 3, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 3, afterSeq: nil, throughSeq: last.lastSeq)])))
        // Taken of the base after 11, the checkpoint the way down leaves it at.
        #expect(Self.cut(ReceiptSpan(from: 12, to: 30), of: 3, logs: logs, origins: origins) == .notOnTheWay)
    }

    @Test func aComputersOriginIsReadFromItsStateOrItsRecord() {
        #expect(ReceiptCut.origin(parentComputer: nil, parentCheckpoint: nil) == .setUp)
        #expect(ReceiptCut.origin(parentComputer: 1, parentCheckpoint: 11) == .fork(computer: 1, checkpoint: 11))
        #expect(ReceiptCut.origin(parentComputer: 1, parentCheckpoint: nil) == .unknown)

        var forked = Builder(2)
        forked.added(parentComputer: 1, parentCheckpoint: 11)
        #expect(ReceiptCut.origin(record: forked.log, of: 2) == .fork(computer: 1, checkpoint: 11))
        var setUp = Builder(3)
        setUp.added()
        #expect(ReceiptCut.origin(record: setUp.log, of: 3) == .setUp)
        // A record of protocol v1 names the checkpoint and a role, never the parent computer.
        let legacy = Wire.recordLine(
            seq: 1, history: Self.h, eventSeq: 1, computer: 4, timeNs: 1_764_000_000_000_000_000, kind: "computer_added",
            fields: ["computer_id": 4, "name": "old", "role": "fork", "state": "setting_up", "network_mode": "open",
                     "parent_checkpoint": 11, "op": NSNull()])
        #expect(ReceiptCut.origin(record: RecordLog(lines: [legacy]), of: 4) == .unknown)
        #expect(ReceiptCut.origin(record: nil, of: 4) == .unknown)
        #expect(ReceiptCut.origin(record: RecordLog(), of: 4) == .unknown)
    }

    /// A record longer than the app holds still names where its computer came from: its first line
    /// is read once, as it comes, and never looked for again among the lines held.
    @Test func aRecordCutShortStillNamesWhereItsComputerCameFrom() {
        var long = Builder(2)
        long.added(parentComputer: 1, parentCheckpoint: 11)
        for _ in 0..<RecordLog.capacity { long.work() }
        #expect(long.log.isTruncated)
        #expect(ReceiptCut.origin(record: long.log, of: 2) == .fork(computer: 1, checkpoint: 11))
        // The same read a page at a time, the first page last.
        var paged = RecordLog(lines: Array(long.lines.dropFirst(50)))
        #expect(ReceiptCut.origin(record: paged, of: 2) == .unknown)
        paged.merge(Array(long.lines.prefix(50)))
        #expect(ReceiptCut.origin(record: paged, of: 2) == .fork(computer: 1, checkpoint: 11))
    }

    /// A line read again in place of the one that named the origin takes it away, read or not; the
    /// origin is then what the lines left say, whatever the order they came in.
    @Test func anOriginFollowsTheLinesAReplacementLeaves() {
        func added(_ computer: UInt64, seq: UInt64, from parent: UInt64) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Self.h, eventSeq: seq, computer: computer, timeNs: 1_764_000_000_000_000_000 + Int64(seq),
                kind: "computer_added", fields: [
                    "computer_id": computer, "name": "c", "state": "setting_up", "network_mode": "open",
                    "parent_computer": parent, "parent_checkpoint": 11, "op": NSNull()])
        }
        var plain = Builder(2)
        for _ in 0..<4 { plain.work() }
        let first = added(2, seq: 1, from: 1), again = added(2, seq: 3, from: 5)
        let unread = RecordEntry.unreadable(UnreadableRecordLine(seq: 1, after: nil, raw: "{", reason: "cut"))
        let taking: [([RecordEntry], ReceiptCut.Origin)] = [
            ([.line(plain.lines[0])], .unknown),
            ([unread], .unknown),
            ([.line(first), .line(plain.lines[0])], .unknown),
            ([.line(plain.lines[0]), .line(first)], .fork(computer: 1, checkpoint: 11)),
            ([.line(plain.lines[0]), .line(again)], .fork(computer: 5, checkpoint: 11)),
        ]
        for (index, (new, origin)) in taking.enumerated() {
            var log = RecordLog(lines: [first] + plain.lines.dropFirst())
            #expect(ReceiptCut.origin(record: log, of: 2) == .fork(computer: 1, checkpoint: 11))
            log.merge(entries: new)
            #expect(ReceiptCut.origin(record: log, of: 2) == origin, "\(index)")
        }
        // One left behind it, held already.
        var two = RecordLog(lines: [first, plain.lines[1], again])
        two.merge([plain.lines[0]])
        #expect(ReceiptCut.origin(record: two, of: 2) == .fork(computer: 5, checkpoint: 11))
    }

    /// The record's `computer_added` line is read by its two parent fields alone, as the
    /// engine's `originOf` reads it (`engine/src/loop/server.zig`).
    @Test func aComputersOriginIsReadFromItsRecordAsTheEngineReadsIt() {
        func origin(_ fields: [String: Any], of computer: UInt64 = 4) -> ReceiptCut.Origin {
            var fields = fields
            fields["computer_id"] = computer
            let line = Wire.recordLine(
                seq: 1, history: Self.h, eventSeq: 1, computer: computer, timeNs: 1_764_000_000_000_000_000,
                kind: "computer_added", fields: fields)
            return ReceiptCut.origin(record: RecordLog(lines: [line]), of: computer)
        }
        let rest: [String: Any] = ["name": "c", "state": "setting_up", "network_mode": "open", "op": NSNull()]
        func with(_ parents: [String: Any]) -> [String: Any] { rest.merging(parents) { $1 } }
        // Neither field: the engine falls back on its state, which the app does not hold here.
        #expect(origin(rest) == .unknown)
        // A field this build does not know the value of says nothing of where it came from.
        let future = with(["parent_computer": NSNull(), "parent_checkpoint": NSNull(), "state": "hibernating"])
        #expect(origin(future) == .setUp)
        // A setup of protocol v1 names a null checkpoint and no parent computer.
        #expect(origin(with(["role": "setup", "parent_checkpoint": NSNull()])) == .setUp)
        // A parent named in part, one that is the computer itself, or one that is not a number
        // is damage.
        #expect(origin(with(["parent_computer": 1])) == .unknown)
        #expect(origin(with(["parent_computer": 1, "parent_checkpoint": NSNull()])) == .unknown)
        #expect(origin(with(["parent_computer": NSNull(), "parent_checkpoint": 11])) == .unknown)
        #expect(origin(with(["parent_computer": 4, "parent_checkpoint": 11])) == .unknown)
        #expect(origin(with(["parent_computer": "1", "parent_checkpoint": 11])) == .unknown)
        #expect(origin(with(["parent_computer": 0, "parent_checkpoint": 11])) == .unknown)
        #expect(origin(with(["parent_computer": 1, "parent_checkpoint": 11])) == .fork(computer: 1, checkpoint: 11))
    }

    /// The line of a receipt's start is older than those held: the lines held say how far back each
    /// stretch goes, and what a restore left is in none. What is missing before them is a stretch of
    /// its own, with no line.
    @Test func aRecordCutShortIsCutAtTheRestoresItHolds() {
        var a = Builder(1)
        a.added()
        a.taken(1)
        a.taken(2)
        while a.lines.count < RecordLog.capacity { a.work() }
        a.taken(3)
        a.wentBack(2)
        let restored = a.lastSeq
        a.work()
        a.taken(4)
        let to = a.lastSeq
        a.work()
        a.taken(5)
        let log = a.log, first = log.lines[0].seq
        #expect(log.isTruncated && first > 3)
        func cut(_ span: ReceiptSpan) -> ReceiptCut.Outcome { Self.cut(span, of: 1, logs: [1: log], origins: [1: .setUp]) }
        let own = ReceiptCut.Segment(computer: 1, afterSeq: restored - 1, throughSeq: to)
        let next = ReceiptCut.Segment(computer: 1, afterSeq: to, throughSeq: a.lastSeq)
        let older = ReceiptCut.Segment(computer: 1, afterSeq: nil, throughSeq: first - 1)
        #expect(log.lines(in: older).isEmpty)
        #expect(cut(ReceiptSpan(from: 2, to: 4)) == .cut(ReceiptCut(segments: [own])))
        #expect(cut(ReceiptSpan(endingAt: 4)) == .cut(ReceiptCut(segments: [own])))
        #expect(cut(ReceiptSpan(from: 2, to: 5)) == .cut(ReceiptCut(segments: [own, next])))
        #expect(cut(ReceiptSpan(from: 1, to: 4)) == .cut(ReceiptCut(segments: [older, own])))
        // No restore on the way: the lines after #2, whose own is told by the lines read before.
        #expect(cut(ReceiptSpan(from: 2, to: 3)) == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 3, throughSeq: restored - 1)])))
        // A line the app cannot read may be another restore.
        let unread = RecordLog(entries: a.lines.map { line in
            line.seq == restored + 1
                ? .unreadable(UnreadableRecordLine(seq: line.seq, after: nil, raw: "{}", reason: "RecordLine: no prev")) : .line(line)
        })
        #expect(Self.cut(ReceiptSpan(from: 2, to: 4), of: 1, logs: [1: unread], origins: [1: .setUp]) == .unknown)
        #expect(Self.cut(ReceiptSpan(from: 2, to: 3), of: 1, logs: [1: unread], origins: [1: .setUp]) != .unknown)
    }

    /// A report held can be older than the facts let go of: the stretch that stands for them is among
    /// those left out, so the receipt still says that lines are missing.
    @MainActor @Test func aReceiptWhoseStartWasLetGoIsCutThoughAnOlderReportIsHeld() throws {
        var a = Builder(1)
        a.lines.append(RecordLogBoundsTests.line(1))
        a.added()
        a.taken(1)
        a.taken(2)
        while a.lines.count < RecordLog.capacity { a.work() }
        a.taken(3)
        a.wentBack(2)
        a.work()
        a.taken(4)
        let log = a.log
        #expect(log.lines.first?.seq == 1 && !log.holds(seq: 3))
        guard case .cut(let cut) = Self.cut(ReceiptSpan(from: 1, to: 4), of: 1, logs: [1: log], origins: [1: .setUp]) else {
            Issue.record("not cut")
            return
        }
        let older = try #require(cut.segments.first)
        #expect(cut.segments.count == 2 && log.lines(in: older).isEmpty)
        #expect(WorkspaceScoping.isCut(own: nil, window: .seq(after: nil, through: 1), ancestors: [(older, log)]))
        #expect(log.sinceCheckpoint(forkedAt: nil)?.isCut == false, "every line since #4 is held")
    }

    /// A report let go of takes no fact held before it from those a receipt is cut from.
    @Test func aReportLetGoOfTakesNoFactHeldBeforeItFromAReceipt() throws {
        var a = Builder(1)
        a.added()
        a.taken(1)
        a.taken(2)
        a.outside("kernel_ring", "control", ["control": "checkpoint_moment", "since": 2])
        let moment = a.lastSeq
        a.lines += (moment + 1...moment + UInt64(RecordLog.capacity)).map { RecordLogBoundsTests.line($0) }
        let log = a.log
        #expect(log.holds(seq: 2) && !log.holds(seq: moment))
        #expect(Self.cut(ReceiptSpan(from: 1, to: 2), of: 1, logs: [1: log], origins: [1: .setUp])
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 2, throughSeq: 3)])))
    }

    /// The first line of all may be numbered 0.
    @Test func aStretchHoldsALineOfItsPlaceNumbered0() throws {
        let place = LinePlace(source: "disk_tap", count: 7, since: 1)
        var a = Builder(1)
        a.outside("disk_tap", "file_change", ["op": "create", "path": "/a", "since": 1, "count": ["id": 7, "n": 1]])
        let log = RecordLog(lines: [try RecordLine.decode(line: a.lines[0].raw.replacingOccurrences(of: "\"seq\":1,", with: "\"seq\":0,"))])
        #expect(log.places.span(of: place) == 0...0)
        let segment = ReceiptCut.Segment(computer: 1, afterSeq: 3, throughSeq: 4, kept: .init(places: [place: 0], with: [], without: []))
        #expect(log.lines(in: segment).map(\.seq) == [0])
    }

    /// The same across a fork: neither the lines held of the computer above nor those that are not are
    /// left out in silence.
    @Test func aReceiptAcrossAForkOfALongRecordHoldsWhatIsHeldOfIt() {
        var base = Builder(1)
        base.added()
        base.taken(1)
        base.taken(2)
        while base.lines.count < RecordLog.capacity { base.work() }
        base.taken(3)
        base.wentBack(2)
        let restored = base.lastSeq
        base.work()
        base.taken(4)
        var fork = Builder(2)
        fork.added(parentComputer: 1, parentCheckpoint: 4)
        fork.work()
        fork.taken(20)
        let origins: [UInt64: ReceiptCut.Origin] = [1: .setUp, 2: .fork(computer: 1, checkpoint: 4)]
        let logs: [UInt64: RecordLog] = [1: base.log, 2: fork.log]
        let first = base.log.lines[0].seq
        let own = ReceiptCut.Segment(computer: 2, afterSeq: nil, throughSeq: fork.lastSeq)
        let above = ReceiptCut.Segment(computer: 1, afterSeq: restored - 1, throughSeq: base.lastSeq)
        let older = ReceiptCut.Segment(computer: 1, afterSeq: nil, throughSeq: first - 1)
        #expect(Self.cut(ReceiptSpan(from: 2, to: 20), of: 2, logs: logs, origins: origins) == .cut(ReceiptCut(segments: [above, own])))
        #expect(Self.cut(ReceiptSpan(from: 1, to: 20), of: 2, logs: logs, origins: origins) == .cut(ReceiptCut(segments: [older, above, own])))
        // The fork's own record is the long one.
        var long = Builder(3)
        long.added(parentComputer: 1, parentCheckpoint: 4)
        while long.lines.count < RecordLog.capacity { long.work() }
        long.taken(30)
        #expect(long.log.isTruncated)
        let longOwn = ReceiptCut.Segment(computer: 3, afterSeq: nil, throughSeq: long.lastSeq)
        let both: [UInt64: RecordLog] = [1: base.log, 3: long.log]
        let of3: [UInt64: ReceiptCut.Origin] = [1: .setUp, 3: .fork(computer: 1, checkpoint: 4)]
        #expect(Self.cut(ReceiptSpan(from: 2, to: 30), of: 3, logs: both, origins: of3) == .cut(ReceiptCut(segments: [above, longOwn])))
        #expect(Self.cut(ReceiptSpan(from: 4, to: 30), of: 3, logs: both, origins: of3) == .cut(ReceiptCut(segments: [longOwn])))
        #expect(Self.cut(ReceiptSpan(from: 2, to: 30), of: 3, logs: [3: long.log], origins: of3) == .needsRecord(1))
        // The line of the checkpoint it was forked at is older than those held.
        for _ in 0..<RecordLog.capacity { base.work() }
        let later = base.log
        #expect(Self.cut(ReceiptSpan(from: 2, to: 20), of: 2, logs: [1: later, 2: fork.log], origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: nil, throughSeq: later.lines[0].seq - 1), own])))
    }

    @Test func b17c_receiptCutFollowsParentAndExcludesRolledBackStretchesAfterRestore() {
        var a = Builder(1)
        a.added() // seq 1
        a.work() // seq 2
        a.addCheckpoint(10, parent: nil, taken: true) // seq 3
        a.work() // seq 4 (rolled back later)
        a.addCheckpoint(11, parent: 10, taken: true) // seq 5 (branch A)
        a.work() // seq 6 (rolled back later)
        a.addCheckpoint(10, parent: 11, taken: false) // seq 7 (restore to 10)
        a.work() // seq 8 (branch B)
        a.addCheckpoint(12, parent: 10, taken: true) // seq 9 (branch B, parent = 10)
        let logs = [UInt64(1): a.log]
        let origins: [UInt64: ReceiptCut.Origin] = [1: .setUp]

        // Receipt ending at #12 has parent #10 and starts at the restore line (seq 7, i.e. afterSeq 6),
        // excluding rolled-back work on branch A (#11) — matching server.zig causalPieces.
        #expect(Self.cut(ReceiptSpan(endingAt: 12), of: 1, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 6, throughSeq: 9)])))
        // #11 is on the rolled-back sibling branch, not on the causal path to #12.
        #expect(Self.cut(ReceiptSpan(from: 11, to: 12), of: 1, logs: logs, origins: origins) == .notOnTheWay)
    }
}
