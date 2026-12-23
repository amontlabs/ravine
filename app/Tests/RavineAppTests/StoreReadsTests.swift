import Foundation
import RavineClient
import Testing

@testable import RavineAppCore

/// What the store reads again on its own, and in what steps: History and the marks of a computer say
/// what the record holds, and no read keeps an action waiting for longer than a few pages take.
@MainActor
@Suite(.serialized) struct StoreReadsTests {
    /// A store that follows an engine with the computer `web`, which runs.
    private func running() async throws -> (Harness, UInt64) {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        try await go(h, .start(computer: c))
        try await settled(h, c)
        return (h, c)
    }

    /// Carries `action` out to its end.
    private func go(_ h: Harness, _ action: UserAction) async throws {
        h.engine.autoFinish = true
        await h.store.submitAnswered(action)
        h.engine.autoFinish = false
        try await h.converge("\(action.kind)")
    }

    /// Waits until the store reads nothing more of its own accord.
    private func settled(_ h: Harness, _ c: UInt64) async throws {
        try await h.eventually("no read under way") { h.store.readsInFlight.byEntry.isEmpty }
        await h.store.historySettled()
    }

    private func reads(_ h: Harness, _ key: String) -> Int { h.engine.reads(of: key).count }

    // -----------------------------------------------------------------------------------------
    // What nobody asked for
    // -----------------------------------------------------------------------------------------

    /// A computer whose helper is gone is stopped with no operation. History tells it, with its time,
    /// and the gap the recorder wrote before it marks the computer.
    @Test func aStopNobodyAskedForIsInHistoryWithItsTimeAndItsGapMarksTheComputer() async throws {
        let (h, c) = try await running()
        h.engine.exit(c, gap: true)
        try await h.converge("its helper is gone")
        try await settled(h, c)
        let entry = try #require(h.store.historyEntries.first)
        #expect(entry.title == "web stopped")
        #expect(entry.time != nil, "the record holds the line of the stop")
        #expect(h.store.fleetSummary.computers.first?.hasRecentGap == true)
        await h.stop()
    }

    /// The same of a pause for the disk.
    @Test func aPauseNobodyAskedForHasItsTimeInHistory() async throws {
        let (h, c) = try await running()
        h.engine.pauseForDisk(c, .diskFull)
        try await h.converge("paused by its helper")
        try await settled(h, c)
        let entry = try #require(h.store.historyEntries.first)
        #expect(entry.title == "Paused web: disk full")
        #expect(entry.time != nil)
        await h.stop()
    }

    /// Pre-granting a port is no operation either, and nothing reads the record of a computer that does
    /// not run after it.
    @Test func whatIsPreGrantedOnAStoppedComputerHasItsTimeInHistory() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        try await settled(h, c)
        for action in [UserAction.grantPorts(computer: c, first: 3000, last: 3010), .revokePorts(computer: c, first: 3000, last: 3010)] {
            try await go(h, action)
            try await settled(h, c)
            #expect(h.store.historyEntries.first?.title.contains("3000") == true)
            #expect(h.store.historyEntries.first?.time != nil, "\(action.kind)")
        }
        await h.stop()
    }

    /// The record of a computer that was dropped is no longer the app's to read: the engine's own holds
    /// the line that says so.
    @Test func aDroppedComputersLastEntryHasItsTimeInHistory() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        try await settled(h, c)
        try await go(h, .drop(computer: c))
        try await settled(h, c)
        #expect(h.store.historyEntries.first?.title == "Dropped web")
        #expect(h.store.historyEntries.first?.time != nil)
        await h.stop()
    }

    /// An asked stop ends its operation as its state comes: one read of the record holds both.
    @Test func anAskedStopReadsTheRecordOnce() async throws {
        let (h, c) = try await running()
        let before = reads(h, "records:\(c)")
        let sent = h.store.submit(.stop(computer: c))
        guard case .started = sent else { throw TimedOut(description: "\(sent)") }
        try await h.eventually("stopping shown") { h.store.projection?.computer(c)?.state == .stopping }
        h.engine.finishAll()
        try await h.converge("stopped")
        try await settled(h, c)
        #expect(h.store.historyEntries.first?.title == "Stopped web")
        #expect(reads(h, "records:\(c)") == before + 1)
        await h.stop()
    }

    /// The app holds a record's newest lines alone. An entry read from one that is let go of keeps the time
    /// it had: the engine's event it was made from has none.
    @Test func anEntryKeepsItsTimeWhenItsLineIsLetGo() async throws {
        let (h, c) = try await running()
        try await go(h, .allowHost(computer: c, host: "registry.npmjs.org"))
        try await settled(h, c)
        func timed() -> [String] { h.store.historyEntries.filter { $0.time != nil }.map(\.title) }
        let told = timed()
        #expect(told == ["Allowed registry.npmjs.org on web", "Started web", "Set up web"])
        // An `npm ci`: more facts than the app holds, none of them an event.
        h.engine.locked {
            let first = (h.engine.recordLines(c).last?.seq ?? 0) + 1
            h.engine.extraRecordLines[c] = (0..<UInt64(RecordLog.capacity + 50)).map { RecordLogBoundsTests.line(first + $0, is: .fact) }
        }
        #expect(await h.store.loadRecords(computer: c))
        #expect(h.store.recordsByComputer[c]?.value?.isTruncated == true)
        #expect(h.store.recordsByComputer[c]?.value?.holds(seq: 1) == false)
        #expect(timed() == told)
        #expect(!h.store.historyEntries.contains { $0.source == .liveEvent })
        await h.stop()
    }

    // -----------------------------------------------------------------------------------------
    // "May be incomplete"
    // -----------------------------------------------------------------------------------------

    /// The engine's own record holds every event: once it was read past those that went by while the app
    /// was away, History lacks nothing.
    @Test func aReconnectionLeavesHistoryWhole() async throws {
        let (h, c) = try await running()
        #expect(!h.store.historyIsPartial)
        h.engine.crash()
        try await h.eventually("lost") { h.disconnected }
        h.engine.restart()
        try await h.converge("back")
        try await settled(h, c)
        #expect(!h.store.historyIsPartial)
        // While that record cannot be read, nothing says what went by.
        h.engine.crash()
        try await h.eventually("lost") { h.disconnected }
        h.engine.locked { h.engine.failEngineRecord = true }
        h.engine.restart()
        try await h.converge("back")
        try await settled(h, c)
        #expect(h.store.historyIsPartial)
        await h.stop()
    }

    /// More events than the app keeps of those it follows: the engine's own record is read for those let
    /// go, once and not at each event that follows.
    @Test func eventsLetGoAreReadInTheEnginesOwnRecord() async throws {
        let (h, c) = try await running()
        func follow(_ hundreds: Int) async throws {
            for _ in 0..<hundreds {
                h.engine.locked {
                    h.engine.input((0..<100).map { _ in (.sessionRegistered, ["session": h.engine.id()]) })
                }
                try await h.converge("events")
            }
            try await settled(h, c)
        }
        let before = reads(h, "engineRecord")
        try await follow(RavineStore.liveEventsCapacity / 100 + 1)
        #expect(!h.store.historyIsPartial)
        let after = reads(h, "engineRecord")
        #expect(after > before)
        try await follow(5)
        #expect(!h.store.historyIsPartial)
        #expect(reads(h, "engineRecord") == after, "those let go since are among the lines read")
        #expect(h.store.historyEntries.map(\.title) == ["Started web", "Set up web"])
        await h.stop()
    }

    // -----------------------------------------------------------------------------------------
    // A long record
    // -----------------------------------------------------------------------------------------

    /// A Mac whose app opens with the computer `web`, whose record has `count` more lines.
    private func opened(_ count: Int) async throws -> (Harness, UInt64) {
        let (before, c) = try await running()
        await before.stop()
        before.engine.locked {
            before.engine.input((0..<UInt64(count)).map { n in
                (.computerEpochs, ["computer": c, "helper_gen": 1, "policy_epoch": n, "acked_epoch": n])
            })
        }
        return (Harness(engine: before.engine), c)
    }

    /// Holds piece `number` of the read of `key`, counted from 1, and lets every read before it through.
    private func hold(_ h: Harness, _ key: String, piece number: Int) async throws {
        var pieces: [UInt64] = []
        try await h.eventually("piece \(number) asked for", timeout: .seconds(20)) {
            for read in h.engine.locked({ h.engine.gatedReads }) {
                if read.key == key, !pieces.contains(read.id) { pieces.append(read.id) }
                if pieces.count < number || read.id != pieces[number - 1] { h.engine.releaseRead(read.id) }
            }
            return pieces.count == number
        }
    }

    /// Holds no read any more.
    private func letGo(_ h: Harness) {
        h.engine.locked { h.engine.gateReads = false }
        for read in h.engine.locked({ h.engine.gatedReads }) { h.engine.releaseRead(read.id) }
    }

    /// The store holds the record of `c` as one read of the whole of it gives it, its timeline too.
    private func expectWhole(_ h: Harness, _ c: UInt64) {
        let lines = h.engine.locked { h.engine.recordLines(c) }
        #expect(h.store.recordsByComputer[c]?.value == RecordLog(lines: lines))
        var grain = GrainSeries()
        grain.append(lines: lines[...], unreadableTimes: [])
        #expect(h.store.feed(c).grain == grain, "the timeline has the lines the app does not keep")
    }

    /// The connection carries out one call at a time: what a person asks for while a long record is read
    /// for the first time goes before the rest of it.
    @Test func aStopGoesBeforeTheRestOfALongRecord() async throws {
        let (h, c) = try await opened(3_000)
        let key = "records:\(c)"
        h.engine.locked { h.engine.gateReads = true }
        h.store.start()
        try await hold(h, key, piece: 1)
        let sent = h.store.submit(.stop(computer: c))
        guard case .started = sent else { throw TimedOut(description: "\(sent)") }
        letGo(h)
        try await h.eventually("the record read") { h.store.recordsByComputer[c]?.value != nil }
        let order = h.engine.locked { h.engine.callOrder }
        let acted = try #require(order.lastIndex(of: "action"))
        #expect(order[acted...].contains(key), "the whole record was read before the stop")
        h.engine.finishAll()
        try await h.converge("stopped")
        try await settled(h, c)
        expectWhole(h, c)
        await h.stop()
    }

    /// What a read in pieces shows is what one read of the whole record shows, and nothing of it is shown
    /// before its end.
    @Test func aRecordReadInPiecesIsShownWholeAtItsEnd() async throws {
        let (h, c) = try await opened(11_000)
        var shown: [Int] = []
        h.store.start()
        try await h.eventually("the record read", timeout: .seconds(60)) {
            if let log = h.store.recordsByComputer[c]?.value { shown.append(log.lines.count) }
            return !shown.isEmpty
        }
        #expect(shown.first == RecordLog.capacity)
        try await settled(h, c)
        expectWhole(h, c)
        #expect(h.store.feed(c).pulseToken == 0, "nothing arrived: it was there")
        #expect(reads(h, "records:\(c)") > 4)
        await h.stop()
    }

    /// A connection lost on the way loses the piece under way alone: the next one goes on after those read.
    @Test func aLostConnectionLosesOnePieceOfALongRecord() async throws {
        let (h, c) = try await opened(3_000)
        let key = "records:\(c)"
        h.engine.locked { h.engine.gateReads = true }
        h.store.start()
        try await hold(h, key, piece: 3)
        let session = try #require(h.engine.reads(of: key).last?.session)
        h.engine.crash()
        try await h.eventually("lost") { h.disconnected }
        letGo(h)
        h.engine.restart()
        try await h.converge("back")
        try await h.eventually("the record read") { h.store.recordsByComputer[c]?.value != nil }
        try await settled(h, c)
        let again = try #require(h.engine.reads(of: key).first { $0.session > session })
        #expect(again.afterSeq != .some(nil), "the record is read from its first line again")
        expectWhole(h, c)
        await h.stop()
    }

    /// A piece the engine refuses shows why, as before, with nothing of the pieces before it; the next read
    /// goes on after them.
    @Test func aRefusedPieceIsAskedAgainAlone() async throws {
        let (h, c) = try await opened(3_000)
        let key = "records:\(c)"
        h.engine.locked { h.engine.gateReads = true }
        h.store.start()
        try await hold(h, key, piece: 1)
        h.engine.locked { h.engine.failNextRead[key] = .failed(.logDamaged, message: "log_damaged") }
        letGo(h)
        try await h.eventually("the second piece refused") { h.store.recordsByComputer[c]?.error != nil }
        #expect(h.store.recordsByComputer[c]?.value == nil)
        let asked = reads(h, key)
        #expect(await h.store.loadRecords(computer: c))
        #expect(h.engine.reads(of: key)[asked].afterSeq != .some(nil))
        #expect(h.store.recordsByComputer[c]?.error == nil)
        expectWhole(h, c)
        await h.stop()
    }

    /// More lines in a row than a piece has, in none of which the app reads a number to go on after, hide
    /// nothing of what follows them.
    @Test func linesWithNoNumberHoldUpNoReading() async throws {
        let (h, c) = try await opened(0)
        let numberless = Int(RecordReading.firstLines) * 3
        h.engine.locked {
            h.engine.extraRecordLines[c] = (0..<UInt64(numberless)).map { i in
                RecordLogBoundsTests.line(1_000 + i, bytes: 200)
            } + [RecordLogBoundsTests.line(9_000, bytes: 200)]
            h.engine.numberlessRecordLines = { (1_000...8_999).contains($0) }
        }
        h.store.start()
        try await h.eventually("the record read") { h.store.recordsByComputer[c]?.value != nil }
        let log = try #require(h.store.recordsByComputer[c]?.value)
        #expect(log.unreadable.count == numberless)
        #expect(log.lastSeq == 9_000)
        await h.stop()
    }

    /// A piece can end among such lines, and the next one begins with them again: they are taken once, and the
    /// timeline keeps the lines of before those the app holds.
    @Test func aPieceThatEndsAmongLinesWithNoNumberLosesNothing() async throws {
        let (h, c) = try await opened(11_000)
        let first = h.engine.locked { h.engine.recordLines(c).last?.seq ?? 0 } + 1
        h.engine.locked {
            h.engine.extraRecordLines[c] = (0..<600).map { RecordLogBoundsTests.line(first + $0, bytes: 200) }
            h.engine.numberlessRecordLines = { $0 >= first && ($0 - first) % 3 != 0 }
        }
        h.store.start()
        try await h.eventually("the record read", timeout: .seconds(60)) { h.store.recordsByComputer[c]?.value != nil }
        try await settled(h, c)
        // What one answer with the whole record gives.
        let client = try h.engine.connect()
        let entries = try client.recordEntries(RecordQuery(computer: c))
        client.close()
        var whole = RecordFeedRead(before: nil, base: nil, observedAt: 0)
        whole.append(entries)
        #expect(h.store.recordsByComputer[c]?.value == RecordLog(entries: entries))
        #expect(h.store.recordsByComputer[c]?.value?.unreadable.count == 400)
        #expect(h.store.feed(c).grain == whole.grain)
        await h.stop()
    }

    /// The lines of `lines` up to number `at`, then others: a gap, as a start of the engine writes one where it
    /// mended a record, and a line that takes the number of one lost.
    private func mended(_ lines: [RecordLine], at: UInt64, _ computer: UInt64?, _ history: String) -> [RecordLine] {
        let time = 1_764_000_200_000_000_000 as Int64
        return lines.filter { $0.seq <= at } + [
            Wire.recordLine(
                seq: at + 1, history: history, eventSeq: 0, computer: computer, timeNs: time, kind: "gap",
                fields: ["cause": "not_on_disk"], outside: "recorder"),
            Wire.recordLine(
                seq: at + 2, history: history, eventSeq: 0, computer: computer, timeNs: time + 1, kind: "host_reached",
                fields: ["host": "evil.example", "denied": true], outside: "boundary"),
        ]
    }

    /// A start of the engine can mend a record: lines the app holds are gone, and their numbers are others'.
    /// What the record holds now is shown, the gap and the new lines, though it is shorter than before.
    @Test func aRecordMendedWhileTheAppWasAwayIsReadAgain() async throws {
        let (h, c) = try await running()
        for n in 1...6 { try await go(h, .allowHost(computer: c, host: "h\(n).example")) }
        try await settled(h, c)
        let held = try #require(h.store.recordsByComputer[c]?.value?.lines), own = try #require(h.store.engineRecord.value?.lines)
        #expect(h.store.historyEntries.count == 8)
        h.engine.crash()
        try await h.eventually("lost") { h.disconnected }
        let at = held[held.count - 5].seq
        let now = mended(held, at: at, c, h.engine.history), ownNow = mended(own, at: at, nil, h.engine.history)
        h.engine.locked { h.engine.mendedRecords = [c: now, nil: ownNow] }
        h.engine.restart()
        try await h.converge("back")
        try await settled(h, c)
        #expect(h.store.recordsByComputer[c]?.value == RecordLog(lines: now))
        #expect(h.store.engineRecord.value == RecordLog(lines: ownNow))
        #expect(h.store.feed(c).log == RecordLog(lines: now))
        #expect(h.store.fleetSummary.computers.first?.hasRecentGap == true)
        var grain = GrainSeries()
        grain.append(lines: now[...], unreadableTimes: [])
        #expect(h.store.feed(c).grain == grain)

        // A connection made again to the same record reads one line of it.
        h.engine.crash()
        try await h.eventually("lost") { h.disconnected }
        h.engine.restart()
        try await h.converge("back")
        try await settled(h, c)
        #expect(h.engine.locked { h.engine.recordAnswers["records:\(c)"]?.last } == [at + 2])
        #expect(h.store.recordsByComputer[c]?.value == RecordLog(lines: now))
        await h.stop()
    }

    /// The same when the engine was back before the app gave up its connection: the follower connects again by
    /// itself, and nothing else tells that the engine started again.
    @Test func aRecordMendedUnderAnOpenConnectionIsReadAgain() async throws {
        let (h, c) = try await running()
        for n in 1...6 { try await go(h, .allowHost(computer: c, host: "h\(n).example")) }
        try await settled(h, c)
        let held = try #require(h.store.recordsByComputer[c]?.value?.lines), own = try #require(h.store.engineRecord.value?.lines)
        let at = held[held.count - 5].seq
        let now = mended(held, at: at, c, h.engine.history), ownNow = mended(own, at: at, nil, h.engine.history)
        let connects = h.engine.locked { h.engine.connects }
        h.engine.locked {
            h.engine.mendedRecords = [c: now, nil: ownNow]
            h.engine.resyncNext = true
        }
        try? await h.eventually("the mended record", timeout: .seconds(3)) { h.store.recordsByComputer[c]?.value == RecordLog(lines: now) }
        try await settled(h, c)
        #expect(h.store.recordsByComputer[c]?.value == RecordLog(lines: now))
        #expect(h.store.engineRecord.value == RecordLog(lines: ownNow))
        #expect(h.engine.locked { h.engine.connects } == connects)
        await h.stop()
    }

    /// The same in the middle of one reading, with a piece under way that was read before the engine started
    /// again, or after: the pieces after it do not follow those before.
    @Test(arguments: [false, true])
    func aRecordMendedUnderAnOpenConnectionInTheMiddleOfItsReadingIsReadFromItsStart(readAfter: Bool) async throws {
        let (h, c) = try await opened(3_000)
        let key = "records:\(c)"
        h.engine.locked { h.engine.gateReads = true }
        h.store.start()
        try await hold(h, key, piece: 3)
        // A piece held has its answer. The engine starts again, and writes past the lines it lost.
        let lines = h.engine.locked { h.engine.recordLines(c) }, at = lines[200].seq
        let last = try #require(lines.last?.seq)
        let now = mended(lines, at: at, c, h.engine.history)
            + (at + 3...last + 5).map { RecordLogBoundsTests.line($0, bytes: 200) }
        let epoch = h.store.epoch
        h.engine.locked { h.engine.mendedRecords = [c: now] }
        // The piece held now goes, and the next one is read and held.
        if readAfter { try await hold(h, key, piece: 2) }
        h.engine.locked { h.engine.resyncNext = true }
        try await h.eventually("the follower started again") { h.store.epoch > epoch }
        letGo(h)
        try await h.eventually("the record read", timeout: .seconds(20)) { h.store.recordsByComputer[c]?.value != nil }
        try await settled(h, c)
        // Compared before the check, which writes out both sides of a comparison that fails: 3,000 lines each.
        let isWhole = h.store.recordsByComputer[c]?.value == RecordLog(lines: now)
        #expect(isWhole)
        await h.stop()
    }

    /// The same of the pieces of a record that was not read whole yet.
    @Test func aRecordMendedInTheMiddleOfItsReadingIsReadFromItsStart() async throws {
        let (h, c) = try await opened(3_000)
        let key = "records:\(c)"
        h.engine.locked { h.engine.gateReads = true }
        h.store.start()
        try await hold(h, key, piece: 3)
        h.engine.crash()
        try await h.eventually("lost") { h.disconnected }
        letGo(h)
        let lines = h.engine.locked { h.engine.recordLines(c) }
        let now = mended(lines, at: lines[200].seq, c, h.engine.history)
        h.engine.locked { h.engine.mendedRecords = [c: now] }
        h.engine.restart()
        try await h.converge("back")
        try await h.eventually("the record read") { h.store.recordsByComputer[c]?.value != nil }
        try await settled(h, c)
        #expect(h.store.recordsByComputer[c]?.value == RecordLog(lines: now))
        await h.stop()
    }

    /// A reading's pieces have fewer lines where the lines are long: over ssh every page is waited for.
    @Test func longLinesMakeSmallPieces() throws {
        let engine = FakeEngine()
        engine.locked {
            engine.extraRecordLines[7] = (1...400).map { RecordLogBoundsTests.line($0, bytes: 32 * 1_024) }
        }
        let client = try engine.connect()
        defer { client.close() }
        var reading = RecordReading(computer: 7, before: nil, full: false, nowNs: 0)
        var asked: [UInt64?] = []
        while !reading.isWhole {
            try reading.readPiece(from: client)
            asked.append(engine.reads(of: "records:7").last?.afterSeq ?? nil)
        }
        // 32 KiB a line: eight of them once the first piece told how long they are.
        #expect(asked.prefix(4) == [nil, 128, 136, 144])
        #expect(asked.last == 400)
    }

    /// The pieces read in one history say nothing of another.
    @Test func thePiecesOfARecordGoWithItsHistory() async throws {
        let (h, c) = try await opened(3_000)
        let key = "records:\(c)"
        h.engine.locked { h.engine.gateReads = true }
        h.store.start()
        try await hold(h, key, piece: 2)
        h.engine.rebuild()
        letGo(h)
        try await h.converge("another history")
        try await settled(h, c)
        #expect(h.store.recordsByComputer[c]?.value == RecordLog(lines: h.engine.locked { h.engine.recordLines(c) }))
        h.checkConverged()
        await h.stop()
    }

    // -----------------------------------------------------------------------------------------
    // What no event says
    // -----------------------------------------------------------------------------------------

    /// The engine can fall behind with the record, and catch up, while the app follows it.
    @Test func aRecorderThatFallsBehindIsSaidWhileItIs() async throws {
        let (h, _) = try await running()
        #expect(h.store.fleetSummary.recorderState == .running)
        h.engine.locked { h.engine.recorderBehind = 3 }
        await h.store.pollFleetRecords()
        try await h.eventually("behind", timeout: .seconds(1)) { h.store.fleetSummary.recorderState == .behind }
        #expect(h.store.fleetSummary.recorderLag == 3)
        h.engine.locked { h.engine.recorderBehind = 0 }
        await h.store.pollFleetRecords()
        try await h.eventually("caught up", timeout: .seconds(1)) { h.store.fleetSummary.recorderState == .running }
        await h.stop()
    }

    // -----------------------------------------------------------------------------------------
    // Exports
    // -----------------------------------------------------------------------------------------

    /// An export with a path is written by the engine, on its own disk. A path chosen on this Mac is no
    /// place of a server: nothing is asked of its engine, and the text of a receipt still comes.
    @Test func anExportOfAServersReceiptIsWrittenNowhere() async throws {
        let h = Harness()
        h.store.host = .remote("devbox")
        try await h.start()
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("receipt-2.jsonl").path
        for result in [
            await h.store.exportReceipt(2, format: .jsonl, destPath: path),
            await h.store.exportReceiptBetween(computer: 1, from: 1, to: 2, format: .bundle, destPath: path),
        ] {
            guard case .failure(let why) = result else {
                Issue.record("\(result)")
                continue
            }
            #expect(why.userMessage == "Only for computers on this Mac.")
        }
        #expect(!h.engine.locked { h.engine.readLog }.contains { $0.key.hasPrefix("export") })
        #expect(h.store.toasts.items.last?.message == "Only for computers on this Mac.")
        let text = await h.store.exportReceipt(2, format: .markdown)
        #expect(text == .success(.inlineText("# Receipt 2\n")))
        await h.stop()
    }
}
