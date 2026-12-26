import Foundation
import Observation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore

@Suite struct Wave1CoreV3Tests {
    private static let second: Int64 = 1_000_000_000

    private func line(
        _ seq: UInt64, at seconds: Int64, kind: String = "model_call", computer: UInt64 = 1,
        fields: [String: Any] = [:], epistemic: String = "fact"
    ) -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: computer,
            timeNs: seconds * Self.second, kind: kind, is: epistemic, fields: fields, outside: "test")
    }

    private func unreadable(_ seq: UInt64) -> RecordEntry {
        .unreadable(UnreadableRecordLine(seq: seq, after: seq - 1, raw: "?", reason: "bad line"))
    }

    @Test func aNewChunkAddsOnlyItsOwnCounts() {
        let lines = [line(1, at: 1), line(2, at: 2), line(3, at: 3, kind: "tool_call")]
        var grain = GrainSeries()
        grain.append(lines: lines.prefix(2), unreadableTimes: [])
        grain.append(lines: lines.suffix(1), unreadableTimes: [4 * Self.second])
        let columns = grain.project(columnCount: 5, t0: 0, t1: 5 * Self.second)
        #expect(columns.densities[0] == [0, 1, 1, 0, 0])
        #expect(columns.densities[1] == [0, 0, 0, 1, 0])
        #expect(columns.unreadable == [false, false, false, false, true])
    }

    @Test func grainCoalescesAdjacentBinsAndRetainsCountsAndMarks() {
        let lines = [
            line(1, at: 1), line(2, at: 2), line(3, at: 3, kind: "host_reached", fields: ["denied": true]),
            line(4, at: 4, kind: "control"), line(5, at: 5, kind: "gap"), line(6, at: 6, kind: "report"),
        ]
        let width = GrainSeries().binWidthNs
        let cap = GrainSeries.binCapacity
        var grain = GrainSeries()
        grain.append(lines: lines[...], unreadableTimes: (0..<cap).map { Int64($0) * width })
        #expect(grain.binCount <= cap)
        #expect(grain.binWidthNs == width * 2)
        #expect(grain.gapTimes == [5 * Self.second])

        let repeated = Array(repeating: lines[0], count: 25_000)
        grain.append(lines: repeated[...], unreadableTimes: [])
        #expect(grain.binWidthNs == width * 2)
        let columns = grain.project(columnCount: 7, t0: 0, t1: 7 * Self.second)
        #expect(columns.densities[0] == [0, 25_001, 1, 0, 0, 0, 0])
        #expect(columns.densities[3].allSatisfy { $0 == 0 })
        #expect(columns.densities[4][6] == 1)
        #expect(columns.denied[3] && columns.control[4] && columns.gap[5])
        #expect(columns.unreadable[0])

        let fullClock = grain.project(columnCount: 2, t0: .min, t1: .max)
        #expect(fullClock.densities[0] == [0, 25_002])
    }

    @Test func apertureCountsRespectWindowAndIdleBoundariesEvenWhenTimeStepsBack() {
        let log = RecordLog(lines: [
            line(1, at: 100, kind: "model_call"), line(2, at: 340, kind: "control"),
            line(3, at: 220, kind: "file_change"),
        ])
        let start = StratumProfile(log: log, nowNs: 400 * Self.second)
        #expect(start.modelCount == 1 && start.fileCount == 1)
        #expect(!start.isIdle)
        #expect(start.nextChangeNs == 401 * Self.second)

        let afterModel = StratumProfile(log: log, nowNs: 400 * Self.second + 1)
        #expect(afterModel.modelCount == 0 && afterModel.fileCount == 1)
        #expect(afterModel.liveParticles.map(\.seq) == [3, 1])
        #expect(afterModel.nextChangeNs == 461 * Self.second)
        #expect(!StratumProfile(log: log, nowNs: 460 * Self.second).isIdle)
        let afterIdle = StratumProfile(log: log, nowNs: 460 * Self.second + 1)
        #expect(afterIdle.isIdle && afterIdle.nextChangeNs == 521 * Self.second)
        #expect(StratumProfile(log: log, nowNs: 640 * Self.second + 1).nextChangeNs == nil)
    }

    @Test func apertureReservesTwoRefusalsOneGapAndOneUnreadableSlot() throws {
        let denied = ["denied": true]
        var entries: [RecordEntry] = [
            .line(line(1, at: 100, kind: "host_reached", fields: denied)),
            .line(line(2, at: 101, kind: "host_reached", fields: denied)),
            .line(line(3, at: 102, kind: "host_reached", fields: denied)),
            .line(line(4, at: 103, kind: "gap")),
            unreadable(5),
        ]
        entries += (6...19).map { .line(line(UInt64($0), at: 110 + Int64($0), kind: "tool_call")) }
        let log = RecordLog(entries: entries)
        let profile = StratumProfile(log: log, nowNs: 140 * Self.second)
        #expect(profile.refusedCount == 3 && profile.hostCount == 0)
        #expect(profile.gapCount == 1 && profile.unreadableCount == 1 && profile.hasRecentGap)
        #expect(profile.toolCount == 14 && profile.overflowCount == 7)
        #expect(profile.liveParticles.map(\.seq) == [5, 4, 3, 2, 19, 18, 17, 16, 15, 14, 13, 12])
        #expect(profile.liveParticles.first?.computerId == 1)
        let deniedParticle = try #require(profile.liveParticles.first { $0.seq == 3 })
        #expect(abs(deniedParticle.u - 0.29364507408812646) < 1e-14)
        #expect(abs(deniedParticle.v - (-0.14604115555994213)) < 1e-14)

        let aged = StratumProfile(log: log, nowNs: 450 * Self.second)
        #expect(aged.gapCount == 0 && aged.hasRecentGap)
        #expect(aged.liveParticles.allSatisfy { $0.kind == .tool })
        let newer = (20...44).map { RecordEntry.line(line(UInt64($0), at: 450)) }
        #expect(!StratumProfile(log: RecordLog(entries: entries + newer), nowNs: 450 * Self.second).hasRecentGap)
    }

    @Test func aReportCannotCreateAFactOrAGapInTheApertureOrGrain() {
        let lines = [
            line(1, at: 1, kind: "gap", epistemic: "report"),
            line(2, at: 2, kind: "host_reached", fields: ["denied": true], epistemic: "report"),
        ]
        let profile = StratumProfile(log: RecordLog(lines: lines), nowNs: 3 * Self.second)
        #expect(profile.reportCount == 2 && profile.gapCount == 0 && profile.refusedCount == 0)
        #expect(profile.liveParticles.allSatisfy { $0.isReport })
        var grain = GrainSeries()
        grain.append(lines: lines[...], unreadableTimes: [])
        let columns = grain.project(columnCount: 3, t0: 0, t1: 3 * Self.second)
        #expect(columns.densities[4] == [0, 1, 1])
        #expect(!columns.denied.contains(true) && !columns.gap.contains(true))
    }

    @Test func receiptApportionmentAndGrainRespectTheForkCut() throws {
        let parent = RecordLog(lines: [
            line(1, at: 1, kind: "file_change"), line(2, at: 2), line(3, at: 3),
            line(4, at: 4, kind: "host_reached", fields: ["denied": true]),
            line(5, at: 5, kind: "gap"), line(6, at: 6),
        ])
        let child = RecordLog(entries: [
            .line(line(1, at: 7, kind: "tool_call", computer: 2)), unreadable(2),
            .line(line(3, at: 9, kind: "tool_call", computer: 2)),
            .line(line(4, at: 10, kind: "file_change", computer: 2)),
        ])
        let segments = [
            ReceiptCut.Segment(computer: 1, afterSeq: 1, throughSeq: 5),
            ReceiptCut.Segment(computer: 2, afterSeq: nil, throughSeq: 3),
        ]
        let logs = [1: parent, 2: child] as [UInt64: RecordLog]
        let receipt = ReceiptApertureSlots.compute(segments: segments, computerId: 2, toCheckpoint: 9) { logs[$0] }
        let same = ReceiptApertureSlots.compute(segments: segments, computerId: 2, toCheckpoint: 9) { logs[$0] }
        let other = ReceiptApertureSlots.compute(segments: segments, computerId: 2, toCheckpoint: 10) { logs[$0] }
        #expect(receipt == same && receipt != other)
        #expect(receipt.total == 7 && receipt.hasGap && receipt.overflowCount == 0)
        #expect(receipt.slots.map(\.kind) == Array(repeating: .model, count: 5) + Array(repeating: .tool, count: 4)
                + [.denied, .gap, .unreadable])
        let slot = try #require(receipt.slots.first)
        #expect(abs(slot.u - (-0.3828125)) < 1e-14)
        #expect(abs(slot.v - (-0.5458024691358024)) < 1e-14)

        var grain = GrainSeries()
        grain.append(segments: segments) { logs[$0] }
        let result = grain.project(columnCount: 10, t0: 0, t1: 10 * Self.second)
        #expect(result.densities[0] == [0, 0, 1, 1, 0, 0, 0, 0, 0, 0])
        #expect(result.densities[1] == [0, 0, 0, 0, 0, 0, 0, 1, 0, 1])
        #expect(result.densities[2].allSatisfy { $0 == 0 })
        #expect(result.denied[4] && result.gap[5] && result.unreadable[7])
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

    @MainActor
    private func withHarness(_ run: (Harness) async throws -> Void) async throws {
        let harness = Harness()
        do {
            try await harness.start()
            try await run(harness)
        } catch {
            await harness.stop()
            throw error
        }
        await harness.stop()
    }

    @MainActor
    @Test func aRecordArrivalOnlyNotifiesItsFeedUntilFleetAlertsChange() async throws {
        try await withHarness { h in
            let a = try await h.setUpComputer("first")
            let b = try await h.setUpComputer("second")
            #expect(await h.store.loadRecords(computer: a))
            #expect(await h.store.loadRecords(computer: b))
            let feed = h.store.feed(a)
            let changes = Mutex<[String]>([])
            withObservationTracking {
                _ = h.store.feed(a).logVersion
            } onChange: {
                changes.withLock { $0.append("A") }
            }
            withObservationTracking {
                let other = h.store.feed(b)
                _ = (other.logVersion, other.aperture, other.grainVersion, other.lastArrival, other.verifyFailure)
            } onChange: {
                changes.withLock { $0.append("B") }
            }
            withObservationTracking {
                _ = h.store.fleetSummary
            } onChange: {
                changes.withLock { $0.append("fleet") }
            }
            withObservationTracking {
                _ = (feed.grain, feed.log)
            } onChange: {
                changes.withLock { $0.append("storage") }
            }

            let now = Int64(Date().timeIntervalSince1970)
            let model = line(10_000, at: now, computer: a)
            h.engine.locked { h.engine.extraRecordLines[a] = [model] }
            #expect(await h.store.loadRecords(computer: a))
            #expect(changes.withLock { $0 } == ["A"])
            #expect(feed.log.lines.last?.seq == model.seq && feed.aperture.modelCount == 1)
            #expect(feed.lastArrival?.strataMask == 1 && feed.lastArrival?.seqs == [model.seq])
            #expect(feed.grain.project(columnCount: 1, t0: model.timeNs, t1: model.timeNs).densities[0] == [1])

            let denied = line(10_001, at: now, kind: "host_reached", computer: a, fields: ["denied": true])
            h.engine.locked { h.engine.extraRecordLines[a]?.append(denied) }
            #expect(await h.store.loadRecords(computer: a))
            #expect(changes.withLock { $0 } == ["A", "fleet"])
            #expect(h.store.fleetSummary.computers.first { $0.id == a }?.recentRefusedCount == 1)
            let version = feed.logVersion
            let grainVersion = feed.grainVersion
            let arrival = feed.lastArrival
            #expect(await h.store.loadRecords(computer: a))
            #expect(feed.logVersion == version && feed.grainVersion == grainVersion && feed.lastArrival == arrival)

            h.store.refreshApertureClock(computer: a, nowNs: model.timeNs + StratumProfile.activityWindowNs + 1)
            #expect(h.store.fleetSummary.computers.first { $0.id == a }?.recentRefusedCount == 0)
            #expect(feed.aperture.isIdle && feed.aperture.refusedCount == 0)
            #expect(feed.logVersion == version && feed.grainVersion == grainVersion && feed.lastArrival == arrival)
        }
    }

    @MainActor
    @Test func pagesOfAFailedRecordReadDoNotReachTheFeed() async throws {
        try await withHarness { h in
            let c = try await h.setUpComputer()
            #expect(await h.store.loadRecords(computer: c))
            let feed = h.store.feed(c)
            let originalLog = feed.log
            let originalGrain = feed.grain
            let version = feed.logVersion
            let now = Int64(Date().timeIntervalSince1970)
            let extra = [line(10_000, at: now, computer: c), line(10_001, at: now, kind: "gap", computer: c)]
            h.engine.locked {
                h.engine.extraRecordLines[c] = extra
                h.engine.recordPageLines = 1
                h.engine.failRecordAfterPages = 1
            }
            #expect(await h.store.loadRecords(computer: c))
            #expect(h.store.recordsByComputer[c]?.error?.code == .logDamaged)
            #expect(feed.log == originalLog && feed.grain == originalGrain && feed.logVersion == version)
            h.engine.locked { h.engine.failRecordAfterPages = nil }
            #expect(await h.store.loadRecords(computer: c))
            #expect(feed.log.lines.suffix(2).map(\.seq) == extra.map(\.seq))
            #expect(feed.lastArrival?.hadGap == true && feed.lastArrival?.isBurst == true)
            #expect(feed.grain.project(columnCount: 1, t0: extra[0].timeNs, t1: extra[0].timeNs).densities[0] == [1])
        }
    }

    @MainActor
    @Test func aNegativeVerifyResultPinsTheNamedLineAndCheckedCount() {
        let feed = ComputerFeed(id: 1)
        let verdict = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 16, "first_bad_seq": 9] as [String: Any])
        feed.settleVerify(.success(verdict))
        #expect(feed.verifyFailure == VerifyPin(seq: 9, message: "Failed at seq 9", checkedLines: 16))
        feed.settleVerify(.failure(.failed(.logDamaged, message: "log_damaged")))
        #expect(feed.verifyFailure?.seq == 9 && feed.verifyFailure?.checkedLines == 16)
    }

    /// A check that could not run says nothing against the record, and takes nothing back from one that failed.
    @MainActor
    @Test func aCheckThatCouldNotRunIsNoFailure() async throws {
        let feed = ComputerFeed(id: 1)
        let unreachable = RavineError.failed(.engineUnreachable, message: "")
        feed.settleVerify(.failure(unreachable))
        #expect(feed.verifyFailure?.couldNotCheck == true)
        let verdict = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 16, "first_bad_seq": 9] as [String: Any])
        feed.settleVerify(.success(verdict))
        #expect(feed.verifyFailure?.couldNotCheck == false)
        feed.settleVerify(.failure(unreachable))
        #expect(feed.verifyFailure == VerifyPin(seq: 9, message: "Failed at seq 9", checkedLines: 16))

        try await withHarness { h in
            let c = try await h.setUpComputer()
            h.engine.locked { h.engine.failNextRead["verify:\(c)"] = .decodingFailed("cut short") }
            #expect(await h.store.verifyRecord(computer: c))
            #expect(h.store.feed(c).verifyFailure?.couldNotCheck == true)
            #expect(h.store.fleetSummary.computers.first?.hasVerifyFailure == false)
        }
    }

    @MainActor
    @Test func anUnreadableOnlyRecordAgesFromItsFirstRead() {
        let feed = ComputerFeed(id: 1)
        let observedAt = 50 * Self.second
        let entries = [unreadable(1)]
        let log = RecordLog(entries: entries)
        var update = RecordFeedRead(before: nil, base: nil, observedAt: observedAt)
        update.append(entries)
        update.finish(log: log, changed: true)
        feed.settle(log: log, changed: true, update: update, nowNs: observedAt)
        let deadline = observedAt + StratumProfile.activityWindowNs + 1
        #expect(feed.aperture.unreadableCount == 1 && feed.aperture.nextChangeNs == observedAt + StratumProfile.activityWindowNs + StratumProfile.changeStepNs)
        #expect(feed.grain.project(columnCount: 1, t0: observedAt, t1: observedAt).unreadable == [true])
        feed.refreshClock(nowNs: deadline)
        #expect(feed.aperture.unreadableCount == 0 && feed.aperture.nextChangeNs == nil)
    }

    @MainActor
    @Test func verifyErrorSurvivesRecordReadsUntilVerifySucceedsOrComputerDrops() async throws {
        try await withHarness { h in
            let c = try await h.setUpComputer()
            let feed = h.store.feed(c)
            let error = RavineError.failed(.logDamaged, message: "log_damaged")
            h.engine.locked { h.engine.failNextRead["verify:\(c)"] = error }
            #expect(await h.store.verifyRecord(computer: c))
            let pin = try #require(feed.verifyFailure)
            #expect(pin.seq == nil && pin.message == error.userMessage)
            #expect(h.store.fleetSummary.computers.first?.hasVerifyFailure == true)
            #expect(h.store.fleetSummary.otherPeersWaitingCount(excluding: 0) == 1)
            #expect(await h.store.loadRecords(computer: c, full: true))
            #expect(feed.verifyFailure == pin)
            #expect(await h.store.verifyRecord(computer: c))
            #expect(feed.verifyFailure == nil && h.store.fleetSummary.computers.first?.hasVerifyFailure == false)

            h.engine.locked { h.engine.failNextRead["verify:\(c)"] = error }
            #expect(await h.store.verifyRecord(computer: c))
            h.engine.locked { h.engine.autoFinish = true }
            _ = await h.store.submitAnswered(.drop(computer: c))
            try await h.converge("dropped computer")
            #expect(h.store.projection?.computer(c) == nil)
            #expect(feed.verifyFailure == nil && feed.log.lines.isEmpty)
            #expect(h.store.fleetSummary.computers.isEmpty)
        }
    }

    @MainActor
    @Test func historyWipeClearsPinsFromHeldFeedsAndReusedNumbers() async throws {
        try await withHarness { h in
            let c = try await h.setUpComputer()
            h.engine.locked { h.engine.failNextRead["verify:\(c)"] = .failed(.logDamaged, message: "") }
            #expect(await h.store.verifyRecord(computer: c))
            let old = h.store.feed(c)
            #expect(old.verifyFailure != nil)
            h.engine.rebuild()
            try await h.converge("new history")
            #expect(old.verifyFailure == nil && old.log.lines.isEmpty)
            #expect(h.store.feed(c) === old && h.store.feed(c).verifyFailure == nil)
            #expect(h.store.fleetSummary.computers.first?.hasVerifyFailure == false)
        }
    }

    @MainActor
    @Test func fleetPollingTailsRunningComputersAndCanIncludeStoppedComputers() async throws {
        try await withHarness { h in
            let a = try await h.setUpComputer("running")
            let b = try await h.setUpComputer("stopped")
            h.engine.locked { h.engine.autoFinish = true }
            _ = await h.store.submitAnswered(.start(computer: a))
            try await h.converge("running computer")
            #expect(h.store.projection?.computer(a)?.state == .running)
            #expect(await h.store.loadRecords(computer: a))
            #expect(await h.store.loadRecords(computer: b))
            let aCursor = try #require(h.store.feed(a).log.lastSeq)
            let bCursor = try #require(h.store.feed(b).log.lastSeq)
            let bReads = h.engine.reads(of: "records:\(b)").count
            let now = Int64(Date().timeIntervalSince1970)
            let aLine = line(10_000, at: now, computer: a)
            let bLine = line(10_000, at: now, computer: b)
            h.engine.locked { h.engine.extraRecordLines = [a: [aLine], b: [bLine]] }
            await h.store.pollFleetRecords()
            #expect(h.store.feed(a).log.lastSeq == aLine.seq)
            #expect(h.engine.reads(of: "records:\(a)").last?.afterSeq == .some(.some(aCursor)))
            #expect(h.engine.reads(of: "records:\(b)").count == bReads)
            await h.store.pollFleetRecords(activeOnly: false)
            #expect(h.store.feed(b).log.lastSeq == bLine.seq)
            #expect(h.engine.reads(of: "records:\(b)").last?.afterSeq == .some(.some(bCursor)))
            #expect(h.store.fleetSummary.recorderState == .running && h.store.fleetSummary.recorderLag == 0)
            h.store.movePeerTab(id: b, before: a)
            #expect(h.store.fleetSummary.computers.map(\.id) == [b, a])
        }
    }

    @MainActor
    @Test func submittedGhostIntentsHoldMetadataAndLeaveTheProjectionAlone() async throws {
        try await withHarness { h in
            let c = try await h.setUpComputer()
            let projection = h.store.projection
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
            h.engine.locked { h.engine.holdActions = true }
            for (action, expected) in actions {
                guard case .started(let id) = h.store.submit(action) else {
                    Issue.record("action did not start: \(action.kind)")
                    continue
                }
                let pending = try #require(h.store.actions[action.key])
                #expect(pending.id == id && pending.intent == expected)
            }
            #expect(h.store.actions.underWay.count == actions.count)
            #expect(h.store.projection == projection)
            var description = ""
            dump(h.store.actions.underWay, to: &description)
            #expect(!description.contains(secretFixture) && !description.contains("SecretBytes"))
        }
    }

    @MainActor
    @Test func computerFeedTokensAreMonotonicAcrossDenialAndBenignArrivals() {
        let feed = ComputerFeed(id: 1)
        #expect(feed.pulseToken == 0 && feed.pulseStratum == nil && feed.denialToken == 0)

        var initialized = false
        func push(_ lines: [RecordLine], into existing: inout RecordLog, nowNs: Int64) {
            let before: RecordLog? = initialized ? existing : nil
            var next = existing
            var update = RecordFeedRead(before: before, base: before, observedAt: nowNs)
            let entries = lines.map(RecordEntry.line)
            let changed = next.merge(entries: entries)
            update.append(entries)
            update.finish(log: next, changed: changed)
            feed.settle(log: next, changed: changed, update: update, nowNs: nowNs)
            existing = next
            initialized = true
        }

        var log = RecordLog()
        // Initial read with historical model call and refused host does not fire startup pulse/flash.
        push([
            line(1, at: 5, kind: "model_call"),
            line(2, at: 6, kind: "host_reached", fields: ["host": "old.example", "denied": true]),
        ], into: &log, nowNs: 6 * Self.second)
        #expect(feed.lastArrival != nil)
        #expect(feed.pulseToken == 0 && feed.pulseStratum == nil && feed.denialToken == 0)

        // Denied host increments denialToken only; pulseToken stays 0.
        push([line(3, at: 10, kind: "host_reached", fields: ["host": "evil.example", "denied": true])], into: &log, nowNs: 10 * Self.second)
        #expect(feed.denialToken == 1)
        #expect(feed.pulseToken == 0 && feed.pulseStratum == nil)

        // Benign tool arrival increments pulseToken and sets stratum 1; denialToken stays 1 (neither increments nor resets).
        push([line(4, at: 11, kind: "tool_call")], into: &log, nowNs: 11 * Self.second)
        #expect(feed.pulseToken == 1 && feed.pulseStratum == 1)
        #expect(feed.denialToken == 1)

        // Model + file arrival picks lowest set stratum bit (0) and increments pulseToken; denialToken stays 1.
        push([line(5, at: 12, kind: "file_change"), line(6, at: 13, kind: "model_call")], into: &log, nowNs: 13 * Self.second)
        #expect(feed.pulseToken == 2 && feed.pulseStratum == 0)
        #expect(feed.denialToken == 1)

        // Subsequent denial increments denialToken to 2; pulseToken stays 2.
        push([line(7, at: 14, kind: "host_reached", fields: ["host": "bad.example", "denied": true])], into: &log, nowNs: 14 * Self.second)
        #expect(feed.denialToken == 2 && feed.pulseToken == 2)

        // clearRecord clears pulseStratum without resetting monotonic tokens to 0.
        feed.clearRecord()
        #expect(feed.pulseStratum == nil && feed.pulseToken == 2 && feed.denialToken == 2)
    }

    @Test func grainSeriesCapsGapTimesAtBinCapacity() {
        var grain = GrainSeries()
        let count = GrainSeries.binCapacity + 50
        let gaps = (1...count).map { line(UInt64($0), at: Int64($0), kind: "gap") }
        grain.append(lines: gaps[...], unreadableTimes: [])
        #expect(grain.gapTimes.count == GrainSeries.binCapacity)
        #expect(grain.gapTimes.first == Int64(51) * Self.second)
        #expect(grain.gapTimes.last == Int64(count) * Self.second)
    }

    @MainActor
    @Test func fleetSummaryTracksSecretCountAndIdleRecordPollDoesNotChurnHistory() async throws {
        try await withHarness { h in
            let c = try await h.setUpComputer("worker")
            #expect(await h.store.loadRecords(computer: c))
            #expect(await h.store.loadEngineRecord())
            #expect(!h.store.historyIsPartial)
            #expect(h.store.fleetSummary.secretCount == 0)

            h.engine.locked { h.engine.autoFinish = true }
            _ = await h.store.submitAnswered(
                .addSecret(name: "tok", allowedHosts: ["api.example.com"], value: SecretBytes(copying: [1, 2, 3])))
            try await h.converge("secret added")
            #expect(h.store.fleetSummary.secretCount == 1)
            #expect(await h.store.loadEngineRecord())
            #expect(!h.store.historyIsPartial)

            let historyChanges = Mutex(0)
            withObservationTracking {
                _ = h.store.historyEntries
            } onChange: {
                historyChanges.withLock { $0 += 1 }
            }
            #expect(await h.store.loadRecords(computer: c))
            #expect(historyChanges.withLock { $0 } == 0)
        }
    }

    @MainActor
    @Test func healthyReadsNeverTriggerRecordVerifyAndLogDamagedAutoPinpointsOnce() async throws {
        try await withHarness { h in
            let c = try await h.setUpComputer("worker")
            #expect(await h.store.loadRecords(computer: c))
            #expect(h.engine.reads(of: "verify:\(c)").isEmpty)
            #expect(h.store.feed(c).verifyFailure == nil)

            let broken = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 18, "first_bad_seq": 19] as [String: Any])
            h.engine.locked {
                h.engine.verifyReplyByComputer[c] = broken
                h.engine.failNextRead["records:\(c)"] = .failed(.logDamaged, message: "log_damaged")
            }
            #expect(await h.store.loadRecords(computer: c))
            // Pinned immediately even before the auto-locate verify completes.
            #expect(h.store.feed(c).verifyFailure != nil)
            #expect(h.store.fleetSummary.computers.first?.hasVerifyFailure == true)

            try await h.eventually("auto-locate pins exact bad line") {
                h.store.feed(c).verifyFailure?.seq == 19
            }
            #expect(h.engine.reads(of: "verify:\(c)").count == 1)

            // Repeated failing reads during the same damage episode do not re-trigger record.verify.
            h.engine.locked { h.engine.failNextRead["records:\(c)"] = .failed(.logDamaged, message: "log_damaged") }
            #expect(await h.store.loadRecords(computer: c))
            #expect(h.engine.reads(of: "verify:\(c)").count == 1)
            #expect(h.store.feed(c).verifyFailure?.seq == 19)
        }
    }

    @MainActor
    @Test func browseRecordDamageAndOpinionsIsolation() async throws {
        try await withHarness { h in
            let c = try await h.setUpComputer("worker")
            // Opinions live apart from the hash-chained record: an opinions failure must not trigger record verify.
            h.engine.locked { h.engine.failNextRead["opinions:\(c)"] = .failed(.logDamaged, message: "log_damaged") }
            #expect(await h.store.loadOpinions(computer: c))
            #expect(h.store.feed(c).verifyFailure == nil)
            #expect(h.engine.reads(of: "verify:\(c)").isEmpty)

            // Disk browse hitting log_damaged immediately surfaces failure and auto-locates firstBadSeq.
            let broken = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 4, "first_bad_seq": 5] as [String: Any])
            h.engine.locked {
                h.engine.verifyReplyByComputer[c] = broken
                h.engine.failNextRead["records:\(c)"] = .failed(.logDamaged, message: "log_damaged")
            }
            let result = await h.store.browseRecord(RecordBrowseQuery(computer: c, limit: 10))
            if case .failure(let err) = result { #expect(err.code == .logDamaged) } else { Issue.record("expected logDamaged") }
            try await h.eventually("browse log_damaged auto-locates line 5") {
                h.store.feed(c).verifyFailure?.seq == 5
            }
            #expect(h.engine.reads(of: "verify:\(c)").count == 1)
        }
    }

    @MainActor
    @Test func intactRecordNeverFlashesDamageAndDoesNotRescanOnRepeatedIndirectFailures() async throws {
        try await withHarness { h in
            let c = try await h.setUpComputer("worker")
            h.engine.locked {
                h.engine.failNextRead["diff:\(c)"] = .failed(.logDamaged, message: "log_damaged")
                h.engine.gateReads = true
            }
            let diffTask = Task { await h.store.loadDiff(DiffKey(computer: c, from: 1, to: 1)) }
            try await h.eventually("diff gated") {
                h.engine.locked { h.engine.gatedReads.contains { $0.key == "diff:\(c)" } }
            }
            let diffGateId = try #require(h.engine.locked { h.engine.gatedReads.first { $0.key == "diff:\(c)" }?.id })
            h.engine.releaseRead(diffGateId)
            #expect(await diffTask.value)

            try await h.eventually("silent probe gated") {
                h.engine.locked { h.engine.gatedReads.contains { $0.key == "verify:\(c)" } }
            }
            // Indirect read failure must NEVER flash a red "Record damaged" pin while verify is in flight.
            #expect(h.store.feed(c).verifyFailure == nil)
            #expect(h.store.fleetSummary.computers.first?.hasVerifyFailure == false)

            let verifyGateId = try #require(h.engine.locked { h.engine.gatedReads.first { $0.key == "verify:\(c)" }?.id })
            h.engine.locked { h.engine.gateReads = false }
            h.engine.releaseRead(verifyGateId)
            try await h.eventually("silent probe settled ok") {
                h.store.recordVerifyByComputer[c]?.value?.ok == true
            }
            #expect(h.store.feed(c).verifyFailure == nil)
            #expect(h.engine.reads(of: "verify:\(c)").count == 1)

            // Subsequent indirect failures on the same intact chain must neither flash nor rescan.
            h.engine.locked { h.engine.failNextRead["diff:\(c)"] = .failed(.logDamaged, message: "log_damaged") }
            #expect(await h.store.loadDiff(DiffKey(computer: c, from: 1, to: 2)))
            h.engine.locked { h.engine.failNextRead["checkpoints:\(c)"] = .failed(.logDamaged, message: "log_damaged") }
            #expect(await h.store.loadCheckpoints(computer: c))
            #expect(h.store.feed(c).verifyFailure == nil)
            #expect(h.engine.reads(of: "verify:\(c)").count == 1)

            // A later direct chain read failure still pins immediately and locates once.
            let broken = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 10, "first_bad_seq": 11] as [String: Any])
            h.engine.locked {
                h.engine.verifyReplyByComputer[c] = broken
                h.engine.failNextRead["records:\(c)"] = .failed(.logDamaged, message: "log_damaged")
            }
            #expect(await h.store.loadRecords(computer: c))
            #expect(h.store.feed(c).verifyFailure != nil)
            try await h.eventually("direct chain failure locates line 11") {
                h.store.feed(c).verifyFailure?.seq == 11
            }
            #expect(h.engine.reads(of: "verify:\(c)").count == 2)
        }
    }

    @MainActor
    @Test func crossForkDiffDamageWalksToDamagedAncestor() async throws {
        try await withHarness { h in
            let parent = try await h.setUpComputer("parent")
            h.engine.locked { h.engine.autoFinish = true }
            _ = await h.store.submitAnswered(.start(computer: parent))
            try await h.converge("parent running")
            _ = await h.store.submitAnswered(.createCheckpoint(computer: parent, name: "base"))
            try await h.converge("parent checkpoint")
            #expect(await h.store.loadCheckpoints(computer: parent))
            let cp = try #require(h.store.checkpointsByComputer[parent]?.value?.last?.id)
            _ = await h.store.submitAnswered(.fork(computer: parent, checkpoint: cp, name: "child"))
            try await h.converge("child forked")
            let child = try #require(h.store.projection?.computers.first { $0.name == "child" }?.id)

            let brokenParent = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 6, "first_bad_seq": 7] as [String: Any])
            h.engine.locked {
                h.engine.verifyReplyByComputer[parent] = brokenParent
                h.engine.failNextRead["diff:\(child)"] = .failed(.logDamaged, message: "log_damaged")
            }
            #expect(await h.store.loadDiff(DiffKey(computer: child, from: cp, to: cp)))
            try await h.eventually("child stays intact and ancestor pins line 7") {
                h.store.feed(child).verifyFailure == nil
                    && h.store.feed(parent).verifyFailure?.seq == 7
                    && h.store.damagedAncestor(of: child)?.computer == parent
            }
            #expect(h.store.damagedAncestor(of: child)?.pin.seq == 7)
            #expect(h.engine.reads(of: "verify:\(child)").count == 1)
            #expect(h.engine.reads(of: "verify:\(parent)").count == 1)
        }
    }

    @MainActor
    @Test func droppedParentAndDroppedMiddleAncestorDamageAreDetectedAndKept() async throws {
        // Part 1: direct dropped parent damaged, detected via child diff AND direct ancestor record read.
        try await withHarness { h in
            let parent = try await h.setUpComputer("parent")
            h.engine.locked { h.engine.autoFinish = true }
            _ = await h.store.submitAnswered(.start(computer: parent))
            try await h.converge("parent running")
            _ = await h.store.submitAnswered(.createCheckpoint(computer: parent, name: "cp1"))
            try await h.converge("parent checkpoint")
            #expect(await h.store.loadCheckpoints(computer: parent))
            let cp = try #require(h.store.checkpointsByComputer[parent]?.value?.last?.id)
            _ = await h.store.submitAnswered(.fork(computer: parent, checkpoint: cp, name: "child"))
            try await h.converge("child forked")
            let child = try #require(h.store.projection?.computers.first { $0.name == "child" }?.id)
            _ = await h.store.submitAnswered(.stop(computer: parent))
            try await h.converge("parent stopped")
            _ = await h.store.submitAnswered(.drop(computer: parent))
            try await h.converge("parent dropped")
            #expect(h.store.projection?.computer(parent) == nil)

            let brokenParent = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 6, "first_bad_seq": 7] as [String: Any])
            h.engine.locked {
                h.engine.verifyReplyByComputer[parent] = brokenParent
                h.engine.failNextRead["diff:\(child)"] = .failed(.logDamaged, message: "log_damaged")
            }
            #expect(await h.store.loadDiff(DiffKey(computer: child, from: cp, to: cp)))
            try await h.eventually("dropped parent damage surfaced on child") {
                h.store.damagedAncestor(of: child)?.computer == parent
                    && h.store.damagedAncestor(of: child)?.pin.seq == 7
            }
            // Dropped ancestor has no tab of its own, so its present child reflects the alert in fleet summary.
            #expect(h.store.fleetSummary.computers.first { $0.id == child }?.hasVerifyFailure == true)

            // Direct read of a dropped ancestor's record also surfaces damage instead of being discarded.
            h.engine.locked {
                h.engine.verifyReplyByComputer[parent] = Wire.decode(RecordVerify.self, ["ok": true, "checked_lines": 1, "first_bad_seq": NSNull()] as [String: Any])
            }
            #expect(await h.store.verifyRecord(computer: parent))
            #expect(h.store.damagedAncestor(of: child) == nil)
            h.engine.locked {
                h.engine.verifyReplyByComputer[parent] = brokenParent
                h.engine.failNextRead["records:\(parent)"] = .failed(.logDamaged, message: "log_damaged")
            }
            #expect(await h.store.loadRecords(computer: parent))
            try await h.eventually("direct dropped ancestor record read pins line 7") {
                h.store.damagedAncestor(of: child)?.computer == parent
                    && h.store.damagedAncestor(of: child)?.pin.seq == 7
            }
        }

        // Part 2: dropped middle ancestor (G -> P -> C, P dropped before app starts so its record is unloaded), G damaged.
        let sharedEngine = FakeEngine()
        var grand: UInt64 = 0
        var mid: UInt64 = 0
        var leaf: UInt64 = 0
        var cpG: UInt64 = 0
        var cpM: UInt64 = 0
        let setup = Harness(engine: sharedEngine)
        do {
            try await setup.start()
            grand = try await setup.setUpComputer("grand")
            sharedEngine.locked { sharedEngine.autoFinish = true }
            _ = await setup.store.submitAnswered(.start(computer: grand))
            try await setup.converge("grand running")
            _ = await setup.store.submitAnswered(.createCheckpoint(computer: grand, name: "cpG"))
            try await setup.converge("grand checkpoint")
            #expect(await setup.store.loadCheckpoints(computer: grand))
            cpG = try #require(setup.store.checkpointsByComputer[grand]?.value?.last?.id)

            _ = await setup.store.submitAnswered(.fork(computer: grand, checkpoint: cpG, name: "mid"))
            try await setup.converge("mid forked")
            mid = try #require(setup.store.projection?.computers.first { $0.name == "mid" }?.id)
            _ = await setup.store.submitAnswered(.start(computer: mid))
            try await setup.converge("mid running")
            _ = await setup.store.submitAnswered(.createCheckpoint(computer: mid, name: "cpM"))
            try await setup.converge("mid checkpoint")
            #expect(await setup.store.loadCheckpoints(computer: mid))
            cpM = try #require(setup.store.checkpointsByComputer[mid]?.value?.last?.id)

            _ = await setup.store.submitAnswered(.fork(computer: mid, checkpoint: cpM, name: "leaf"))
            try await setup.converge("leaf forked")
            leaf = try #require(setup.store.projection?.computers.first { $0.name == "leaf" }?.id)
            _ = await setup.store.submitAnswered(.stop(computer: mid))
            try await setup.converge("mid stopped")
            _ = await setup.store.submitAnswered(.drop(computer: mid))
            try await setup.converge("mid dropped")
            #expect(setup.store.projection?.computer(mid) == nil)
        } catch {
            await setup.stop()
            throw error
        }
        await setup.stop()

        // Connect a fresh store AFTER mid is already dropped so recordsByComputer[mid] is nil;
        // the cross-fork walk must load mid's origin automatically and reach damaged grand.
        let fresh = Harness(engine: sharedEngine)
        do {
            try await fresh.start()
            #expect(fresh.store.projection?.computer(mid) == nil)
            #expect(fresh.store.recordsByComputer[mid]?.value == nil)

            let brokenGrand = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 3, "first_bad_seq": 4] as [String: Any])
            sharedEngine.locked {
                sharedEngine.verifyReplyByComputer[grand] = brokenGrand
                sharedEngine.failNextRead["diff:\(leaf)"] = .failed(.logDamaged, message: "log_damaged")
            }
            #expect(await fresh.store.loadDiff(DiffKey(computer: leaf, from: cpG, to: cpM)))
            try await fresh.eventually("walk traverses dropped mid and pins damaged grand") {
                fresh.store.feed(leaf).verifyFailure == nil
                    && fresh.store.feed(mid).verifyFailure == nil
                    && fresh.store.damagedAncestor(of: leaf)?.computer == grand
                    && fresh.store.damagedAncestor(of: leaf)?.pin.seq == 4
            }
        } catch {
            await fresh.stop()
            throw error
        }
        await fresh.stop()
    }

    @MainActor
    @Test func reconnectMidCrossForkWalkResumesAndLocatesDamagedAncestor() async throws {
        try await withHarness { h in
            let parent = try await h.setUpComputer("parent")
            h.engine.locked { h.engine.autoFinish = true }
            _ = await h.store.submitAnswered(.start(computer: parent))
            try await h.converge("parent running")
            _ = await h.store.submitAnswered(.createCheckpoint(computer: parent, name: "base"))
            try await h.converge("parent checkpoint")
            #expect(await h.store.loadCheckpoints(computer: parent))
            let cp = try #require(h.store.checkpointsByComputer[parent]?.value?.last?.id)
            _ = await h.store.submitAnswered(.fork(computer: parent, checkpoint: cp, name: "child"))
            try await h.converge("child forked")
            let child = try #require(h.store.projection?.computers.first { $0.name == "child" }?.id)

            let brokenParent = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 12, "first_bad_seq": 13] as [String: Any])
            h.engine.locked {
                h.engine.verifyReplyByComputer[parent] = brokenParent
                h.engine.failNextRead["diff:\(child)"] = .failed(.logDamaged, message: "log_damaged")
                h.engine.gateReads = true
            }
            let diffTask = Task { await h.store.loadDiff(DiffKey(computer: child, from: cp, to: cp)) }
            try await h.eventually("diff gated") {
                h.engine.locked { h.engine.gatedReads.contains { $0.key == "diff:\(child)" } }
            }
            let diffGate = try #require(h.engine.locked { h.engine.gatedReads.first { $0.key == "diff:\(child)" }?.id })
            h.engine.releaseRead(diffGate)
            #expect(await diffTask.value)

            try await h.eventually("child verify in flight") {
                h.engine.locked { h.engine.gatedReads.contains { $0.key == "verify:\(child)" } }
            }

            // Force an immediate connection drop mid-verify, then let reconnect run freely.
            let oldConn = h.store.session.activeConnectionId
            h.engine.locked { h.engine.gateReads = false }
            h.engine.evictSessions()
            try await h.eventually("reconnected") { h.store.isLiveOn(newerThan: oldConn) }
            try await h.eventually("walk resumed after reconnect and pinned parent") {
                h.store.feed(child).verifyFailure == nil
                    && h.store.damagedAncestor(of: child)?.computer == parent
                    && h.store.damagedAncestor(of: child)?.pin.seq == 13
            }
        }
    }

    @MainActor
    @Test func inFlightParentVerifyContinuesWalkToDamagedGrandparent() async throws {
        try await withHarness { h in
            let grand = try await h.setUpComputer("grand")
            h.engine.locked { h.engine.autoFinish = true }
            _ = await h.store.submitAnswered(.start(computer: grand))
            try await h.converge("grand running")
            _ = await h.store.submitAnswered(.createCheckpoint(computer: grand, name: "cpG"))
            try await h.converge("grand checkpoint")
            #expect(await h.store.loadCheckpoints(computer: grand))
            let cpG = try #require(h.store.checkpointsByComputer[grand]?.value?.last?.id)

            _ = await h.store.submitAnswered(.fork(computer: grand, checkpoint: cpG, name: "parent"))
            try await h.converge("parent forked")
            let parent = try #require(h.store.projection?.computers.first { $0.name == "parent" }?.id)
            _ = await h.store.submitAnswered(.start(computer: parent))
            try await h.converge("parent running")
            _ = await h.store.submitAnswered(.createCheckpoint(computer: parent, name: "cpP"))
            try await h.converge("parent checkpoint")
            #expect(await h.store.loadCheckpoints(computer: parent))
            let cpP = try #require(h.store.checkpointsByComputer[parent]?.value?.last?.id)

            _ = await h.store.submitAnswered(.fork(computer: parent, checkpoint: cpP, name: "child"))
            try await h.converge("child forked")
            let child = try #require(h.store.projection?.computers.first { $0.name == "child" }?.id)

            let brokenGrand = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 20, "first_bad_seq": 21] as [String: Any])
            h.engine.locked {
                h.engine.verifyReplyByComputer[grand] = brokenGrand
                h.engine.failNextRead["diff:\(child)"] = .failed(.logDamaged, message: "log_damaged")
                h.engine.gateReads = true
            }
            let diffTask = Task { await h.store.loadDiff(DiffKey(computer: child, from: cpG, to: cpP)) }
            try await h.eventually("child diff gated") {
                h.engine.locked { h.engine.gatedReads.contains { $0.key == "diff:\(child)" } }
            }
            let diffGate = try #require(h.engine.locked { h.engine.gatedReads.first { $0.key == "diff:\(child)" }?.id })
            h.engine.releaseRead(diffGate)
            #expect(await diffTask.value)

            try await h.eventually("child verify gated") {
                h.engine.locked { h.engine.gatedReads.contains { $0.key == "verify:\(child)" } }
            }
            let childVerifyGate = try #require(h.engine.locked { h.engine.gatedReads.first { $0.key == "verify:\(child)" }?.id })

            // Queue parent verify while child verify is still gated so recordVerifyByComputer[parent]?.isLoading
            // is true at the exact moment child verify settles ok and walks up to parent.
            let parentVerifyTask = Task { await h.store.verifyRecord(computer: parent) }
            try await h.eventually("parent verify isLoading") {
                h.store.recordVerifyByComputer[parent]?.isLoading == true
            }

            h.engine.locked { h.engine.gateReads = false }
            h.engine.releaseRead(childVerifyGate)
            #expect(await parentVerifyTask.value)

            try await h.eventually("grand pinned after in-flight parent passed") {
                h.store.damagedAncestor(of: child)?.computer == grand
                    && h.store.damagedAncestor(of: child)?.pin.seq == 21
            }
        }
    }

    @MainActor
    @Test func exportLogDamagedProbesAndWalksWithoutMisblamingEngineOnUnknownReceipt() async throws {
        try await withHarness { h in
            let parent = try await h.setUpComputer("parent")
            h.engine.locked { h.engine.autoFinish = true }
            _ = await h.store.submitAnswered(.start(computer: parent))
            try await h.converge("parent running")
            _ = await h.store.submitAnswered(.createCheckpoint(computer: parent, name: "base"))
            try await h.converge("parent checkpoint")
            #expect(await h.store.loadCheckpoints(computer: parent))
            let cp = try #require(h.store.checkpointsByComputer[parent]?.value?.last?.id)
            _ = await h.store.submitAnswered(.fork(computer: parent, checkpoint: cp, name: "child"))
            try await h.converge("child forked")
            let child = try #require(h.store.projection?.computers.first { $0.name == "child" }?.id)

            // Unknown receipt id failing with log_damaged must not blame the engine's record.
            h.engine.locked { h.engine.failNextRead["export:999"] = .failed(.logDamaged, message: "log_damaged") }
            let unknownResult = await h.store.exportReceipt(999, format: .markdown)
            if case .failure(.engine(let err)) = unknownResult { #expect(err.code == .logDamaged) } else { Issue.record("expected logDamaged") }
            #expect(h.store.engineIntegrityFailure == nil)
            #expect(h.engine.reads(of: "verify:0").isEmpty)

            // Cross-fork export failure silently probes child and walks to damaged parent.
            let brokenParent = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 14, "first_bad_seq": 15] as [String: Any])
            h.engine.locked {
                h.engine.verifyReplyByComputer[parent] = brokenParent
                h.engine.failNextRead["export:\(cp)-\(cp)"] = .failed(.logDamaged, message: "log_damaged")
            }
            let exportResult = await h.store.exportReceiptBetween(computer: child, from: cp, to: cp, format: .markdown)
            if case .failure(.engine(let err)) = exportResult { #expect(err.code == .logDamaged) } else { Issue.record("expected logDamaged") }
            try await h.eventually("export failure walks to damaged parent") {
                h.store.feed(child).verifyFailure == nil
                    && h.store.damagedAncestor(of: child)?.computer == parent
                    && h.store.damagedAncestor(of: child)?.pin.seq == 15
            }
        }
    }

    @MainActor
    @Test func engineRecordDamagePinsLocatesAndSurfacesRefusedLocateWithoutStuckState() async throws {
        try await withHarness { h in
            _ = try await h.setUpComputer("worker")
            // Direct engine record log_damaged pins immediately; if auto-locate is refused, pin stays
            // with seq == nil (so the UI offers Recheck rather than getting stuck).
            h.engine.locked {
                h.engine.failNextRead["engineRecord"] = .failed(.logDamaged, message: "log_damaged")
                h.engine.failNextRead["verify:0"] = .failed(.notAllowed, message: "not_allowed")
            }
            #expect(await h.store.loadEngineRecord())
            try await h.eventually("engine auto-locate settled refused") {
                !h.store.engineRecordVerify.isLoading && h.engine.reads(of: "verify:0").count == 1
            }
            #expect(h.store.engineIntegrityFailure != nil)
            #expect(h.store.engineIntegrityFailure?.couldNotCheck == false)
            #expect(h.store.engineIntegrityFailure?.seq == nil)

            // Manual recheck locates exact line 33.
            let broken = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 32, "first_bad_seq": 33] as [String: Any])
            h.engine.locked { h.engine.verifyReplyByComputer[0] = broken }
            #expect(await h.store.verifyEngineRecord())
            #expect(h.store.engineIntegrityFailure?.seq == 33)

            // Reconnect after mending clears engineIntegrityFailure automatically.
            h.engine.locked { _ = h.engine.verifyReplyByComputer.removeValue(forKey: 0) }
            let oldConn = h.store.session.activeConnectionId
            h.engine.locked { h.engine.failNextRead["status"] = .failed(.engineUnreachable, message: "") }
            _ = await h.store.loadEngineStatus()
            try await h.eventually("reconnected") { h.store.isLiveOn(newerThan: oldConn) }
            try await h.eventually("engine damage cleared after reconnect") {
                h.store.engineIntegrityFailure == nil
            }
        }
    }

    @MainActor
    @Test func reconnectAutoReverifiesPreviouslyDamagedComputerAndClearsWhenMended() async throws {
        try await withHarness { h in
            let damaged = try await h.setUpComputer("damaged")
            let healthy = try await h.setUpComputer("healthy")
            let broken = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 2, "first_bad_seq": 3] as [String: Any])
            h.engine.locked {
                h.engine.verifyReplyByComputer[damaged] = broken
                h.engine.failNextRead["records:\(damaged)"] = .failed(.logDamaged, message: "log_damaged")
            }
            #expect(await h.store.loadRecords(computer: damaged))
            try await h.eventually("damaged pinned at line 3") {
                h.store.feed(damaged).verifyFailure?.seq == 3
            }

            // Simulate engine restart mending the record on the same history.
            h.engine.locked { _ = h.engine.verifyReplyByComputer.removeValue(forKey: damaged) }
            let oldConn = h.store.session.activeConnectionId
            h.engine.locked { h.engine.failNextRead["head:\(damaged)"] = .failed(.engineUnreachable, message: "") }
            _ = await h.store.loadRecordHead(computer: damaged)
            try await h.eventually("reconnected") { h.store.isLiveOn(newerThan: oldConn) }
            try await h.eventually("damaged cleared after reconnect verify") {
                h.store.feed(damaged).verifyFailure == nil
            }
            #expect(h.engine.reads(of: "verify:\(healthy)").isEmpty, "healthy computer never scanned on reconnect")
        }
    }
}
