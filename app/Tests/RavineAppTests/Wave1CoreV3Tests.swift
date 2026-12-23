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
        #expect(start.nextChangeNs == 400 * Self.second + 1)

        let afterModel = StratumProfile(log: log, nowNs: 400 * Self.second + 1)
        #expect(afterModel.modelCount == 0 && afterModel.fileCount == 1)
        #expect(afterModel.liveParticles.map(\.seq) == [3, 1])
        #expect(afterModel.nextChangeNs == 460 * Self.second + 1)
        #expect(!StratumProfile(log: log, nowNs: 460 * Self.second).isIdle)
        let afterIdle = StratumProfile(log: log, nowNs: 460 * Self.second + 1)
        #expect(afterIdle.isIdle && afterIdle.nextChangeNs == 520 * Self.second + 1)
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
        #expect(feed.aperture.unreadableCount == 1 && feed.aperture.nextChangeNs == deadline)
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
}
