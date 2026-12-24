import Foundation
@testable import RavineAppCore
@testable import RavineAppUI
import RavineClient
import Testing

@Suite struct RecordBrowseAndFoldTests {
    // MARK: Mechanical burst folding

    @Test func mechanicalDirectoryBucketingAndLongestCommonPrefix() {
        // Bare filenames only fold identical paths.
        #expect(WorkbenchFormat.fileFoldBucket(for: "README.md") == "exact|README.md")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/init") == "exact|/init")
        // 1-level directories bucket by that directory.
        #expect(WorkbenchFormat.fileFoldBucket(for: "/tmp/a.tmp") == "dir1|/tmp")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/tmp/b.tmp") == "dir1|/tmp")
        #expect(WorkbenchFormat.fileFoldBucket(for: "src/a.swift") == "dir1|src")
        // 2+ level system directories bucket by first two components; unrelated subtrees stay separate.
        #expect(WorkbenchFormat.fileFoldBucket(for: "/var/log/syslog") == "dir2|/var/log")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/var/log/journal/abc/sys.journal") == "dir2|/var/log")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/var/cache/apt/pkg.deb") == "dir2|/var/cache")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/var/log/a") != WorkbenchFormat.fileFoldBucket(for: "/var/cache/b"))
        #expect(WorkbenchFormat.fileFoldBucket(for: "/etc/hosts") != WorkbenchFormat.fileFoldBucket(for: "/var/log/syslog"))
        // Under `/home/<user>` or `/Users/<user>`, direct dotfiles stay exact and subfolders bucket per top-level folder.
        #expect(WorkbenchFormat.fileFoldBucket(for: "/home/ubuntu/.bashrc") == "exact|/home/ubuntu/.bashrc")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/home/ubuntu/.gitconfig") == "exact|/home/ubuntu/.gitconfig")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/home/ubuntu/.ssh/authorized_keys") == "dir3|/home/ubuntu/.ssh")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/home/ubuntu/my-app/README.md") == "dir3|/home/ubuntu/my-app")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/home/ubuntu/my-app/node_modules/lodash/a.js") == "dir3|/home/ubuntu/my-app")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/home/ubuntu/.ssh/authorized_keys") != WorkbenchFormat.fileFoldBucket(for: "/home/ubuntu/my-app/README.md"))
        #expect(WorkbenchFormat.fileFoldBucket(for: "/Users/alice/.zshrc") == "exact|/Users/alice/.zshrc")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/Users/alice/repo/src/main.swift") == "dir3|/Users/alice/repo")

        // Common prefix displays the deepest shared folder, or exact path when all match.
        let single = WorkbenchFormat.commonFilePrefix(of: ["/var/log/syslog", "/var/log/syslog"])
        #expect(single?.text == "/var/log/syslog" && single?.isSingleFile == true)

        let deep = WorkbenchFormat.commonFilePrefix(of: [
            "/home/ubuntu/app/node_modules/lodash/a.js",
            "/home/ubuntu/app/node_modules/react/index.js",
            "/home/ubuntu/app/node_modules/zod/core.js",
        ])
        #expect(deep?.text == "/home/ubuntu/app/node_modules/…" && deep?.isSingleFile == false)

        let shallow = WorkbenchFormat.commonFilePrefix(of: ["/var/log/syslog", "/var/log/journal/abc/system.journal"])
        #expect(shallow?.text == "/var/log/…" && shallow?.isSingleFile == false)
    }

    @MainActor
    @Test func consecutiveFileChangesInSameSubtreeFoldMechanicallyAndUnfoldInPlace() async throws {
        let baseNs: Int64 = 1_764_000_000_000_000_000
        let lines: [RecordLine] = [
            Wire.recordLine(seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: baseNs + 1,
                            kind: "file_change", fields: ["op": "create", "path": "/home/u/app/node_modules/a/index.js", "size": 100]),
            Wire.recordLine(seq: 2, history: Wire.historyHex(1), eventSeq: 2, computer: 1, timeNs: baseNs + 2,
                            kind: "file_change", fields: ["op": "create", "path": "/home/u/app/node_modules/b/index.js", "size": 200]),
            Wire.recordLine(seq: 3, history: Wire.historyHex(1), eventSeq: 3, computer: 1, timeNs: baseNs + 3,
                            kind: "file_change", fields: ["op": "write", "path": "/home/u/app/node_modules/c/index.js", "size": 300]),
            Wire.recordLine(seq: 4, history: Wire.historyHex(1), eventSeq: 4, computer: 1, timeNs: baseNs + 4,
                            kind: "file_change", fields: ["op": "write", "path": "/etc/hosts", "size": 40]),
        ]
        let model = try #require(await RecorderModel.build(lines: lines, key: WorkspaceReviewTests.key(lines), version: 1))
        // Newest first: [/etc/hosts, folded(node_modules 1..3)]
        #expect(model.entries.count == 2)
        guard case .line(let top, _, _, _) = model.entries[0],
              case .folded(let run) = model.entries[1]
        else {
            Issue.record("expected /etc/hosts separate and 3 node_modules writes folded")
            return
        }
        #expect(top.id.seq == 4)
        #expect(run.count == 3)
        #expect(!run.isUniform)
        #expect(run.summaryText.contains("/home/u/app/node_modules/…"))
        #expect(run.summaryText.contains("2 create"))
        #expect(run.summaryText.contains("1 write"))
        #expect(run.aggregatedMetric == "3 files")
    }

    @MainActor
    @Test func consecutiveInsideReportsFoldSeparatelyFromFactsWithOpCounts() async throws {
        let baseNs: Int64 = 1_764_000_000_000_000_000
        let lines: [RecordLine] = [
            Wire.recordLine(seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: baseNs + 1,
                            kind: "host_reached", fields: ["host": "api.example.com:443"]),
            Wire.recordLine(seq: 2, history: Wire.historyHex(1), eventSeq: 2, computer: 1, timeNs: baseNs + 2,
                            kind: "file", is: "report", fields: ["op": "write", "pid": 10], inside: "kernel_ring"),
            Wire.recordLine(seq: 3, history: Wire.historyHex(1), eventSeq: 3, computer: 1, timeNs: baseNs + 3,
                            kind: "file", is: "report", fields: ["op": "write", "pid": 10], inside: "kernel_ring"),
            Wire.recordLine(seq: 4, history: Wire.historyHex(1), eventSeq: 4, computer: 1, timeNs: baseNs + 4,
                            kind: "process", is: "report", fields: ["op": "exec", "pid": 11], inside: "kernel_ring"),
            Wire.recordLine(seq: 5, history: Wire.historyHex(1), eventSeq: 5, computer: 1, timeNs: baseNs + 5,
                            kind: "host_reached", fields: ["host": "api.example.com:443"]),
        ]
        let model = try #require(await RecorderModel.build(lines: lines, key: WorkspaceReviewTests.key(lines), version: 1))
        // Newest first: [fact 5, folded report run (2..4), fact 1] — reports never merge with adjacent facts.
        #expect(model.entries.count == 3)
        guard case .line(let newest, _, _, _) = model.entries[0],
              case .folded(let run) = model.entries[1],
              case .line(let oldest, _, _, _) = model.entries[2]
        else {
            Issue.record("expected reports folded separately between facts")
            return
        }
        #expect(newest.id.seq == 5 && newest.kind == .fact)
        #expect(oldest.id.seq == 1 && oldest.kind == .fact)
        #expect(run.count == 3 && run.newest.kind == .report)
        #expect(!run.isUniform)
        #expect(run.summaryText == "3 reports · 2 write, 1 exec")
    }

    // MARK: Default Kinds & Disk Filter Mapping

    @Test func defaultKindsExcludeReportsWhileKeepingFactsAndGaps() {
        #expect(!RecordKindFilter.defaultKinds.contains(.report))
        #expect(RecordKindFilter.defaultKinds.contains(.modelCall))
        #expect(RecordKindFilter.defaultKinds.contains(.toolCall))
        #expect(RecordKindFilter.defaultKinds.contains(.fileChange))
        #expect(RecordKindFilter.defaultKinds.contains(.hostReached))
        #expect(RecordKindFilter.defaultKinds.contains(.control))
        #expect(RecordKindFilter.defaultKinds.contains(.gap))
        #expect(RecordKindFilter.defaultKinds.contains(.unreadable))

        let defDisk = RecordKindFilter.diskFilter(for: RecordKindFilter.defaultKinds)
        #expect(defDisk.filter == .facts && defDisk.kinds == nil)

        let allDisk = RecordKindFilter.diskFilter(for: RecordKindFilter.allKinds)
        #expect(allDisk.filter == .all && allDisk.kinds == nil)

        let repDisk = RecordKindFilter.diskFilter(for: [.report])
        #expect(repDisk.filter == .reports && repDisk.kinds == nil)

        let fileDisk = RecordKindFilter.diskFilter(for: [.fileChange])
        #expect(fileDisk.filter == .facts && fileDisk.kinds == [.fileChange])
    }

    // MARK: Separate Facts vs Reports Eviction Tracking

    @Test func bootReportFloodMarksReportsLeftOutWithoutMarkingFactsLeftOut() {
        let factSeqs: Set<UInt64> = [1, 500, 12_000]
        let all = (1...UInt64(14_000)).map {
            RecordLogBoundsTests.line($0, is: factSeqs.contains($0) ? .fact : .report)
        }
        let log = RecordLog(lines: all)
        #expect(log.isTruncated)
        #expect(log.factsLeftOut == nil, "all facts stayed in memory")
        #expect(log.reportsLeftOut != nil, "older reports were evicted")
        #expect(log.heldReportCount == RecordLog.capacity - factSeqs.count)
    }

    // MARK: On-Disk Paging & Full-Record Search via RecordDiskBrowser

    @MainActor
    @Test func diskBrowserPagesOlderLinesAndSearchesFullRecordPastMemoryWindow() async throws {
        let h = Harness()
        try await h.start()
        defer { Task { await h.stop() } }
        let c = try await h.setUpComputer()

        // Seed 60 lines in FakeEngine: mix of facts and reports, with a unique needle at seq 10_005.
        var seeded: [RecordLine] = []
        for i in 1...60 {
            let seq = UInt64(10_000 + i)
            let isReport = i % 3 != 0
            let line = Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: c,
                timeNs: Int64(seq) * 1_000_000,
                kind: isReport ? "file" : "host_reached",
                is: isReport ? "report" : "fact",
                fields: isReport
                    ? ["op": "write", "name": i == 5 ? "early-needle.txt" : "f-\(i)"]
                    : ["host": i == 6 ? "early-fact.example:443" : "h-\(i).example:443"],
                outside: isReport ? nil : "boundary",
                inside: isReport ? "kernel_ring" : nil)
            seeded.append(line)
        }
        h.engine.locked { h.engine.extraRecordLines[c] = seeded }

        // Stats call (limit 0) returns exact on-disk totals.
        await h.store.loadRecordStats(computer: c)
        let stats = try #require(h.store.recordStatsByComputer[c])
        #expect(stats.reportCount == 40)
        #expect(stats.totalLines >= 60)

        // Page older facts backward in chunks of 5 starting below seq 10_050.
        let browser = RecordDiskBrowser()
        let ctx = RecordDiskBrowser.Context(
            computerId: c, history: h.store.projection?.history,
            afterSeq: nil, throughSeq: nil, sinceNs: nil, untilNs: nil,
            filter: .facts, kinds: nil, search: "")
        browser.sync(context: ctx, hasMissing: true, initialBeforeSeq: 10_050, store: h.store, debounceMs: 0)
        #expect(browser.canLoadMore)
        browser.loadOlder(using: h.store, pageSize: 5)
        for _ in 0..<50 where browser.isLoadingOlder { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.extraLines.count == 5)
        #expect(browser.extraLines.allSatisfy { $0.is == .fact && $0.seq < 10_050 })
        #expect(browser.canLoadMore)

        // Full-record case-insensitive search finds the early fact even when older than memory.
        let searchCtx = RecordDiskBrowser.Context(
            computerId: c, history: h.store.projection?.history,
            afterSeq: nil, throughSeq: nil, sinceNs: nil, untilNs: nil,
            filter: .facts, kinds: nil, search: "EARLY-FACT")
        browser.sync(context: searchCtx, hasMissing: true, initialBeforeSeq: 10_050, store: h.store, debounceMs: 0)
        for _ in 0..<50 where browser.isSearchingDisk || browser.extraLines.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(browser.extraLines.contains { $0.seq == 10_006 })
        #expect(browser.searchedFullDisk)
        browser.cancel()

        // Reaching start of disk with 0 matches marks `reachedStart` and does not re-arm on resync.
        let emptyCtx = RecordDiskBrowser.Context(
            computerId: c, history: h.store.projection?.history,
            afterSeq: nil, throughSeq: nil, sinceNs: nil, untilNs: nil,
            filter: .facts, kinds: [.toolCall], search: "")
        browser.sync(context: emptyCtx, hasMissing: true, initialBeforeSeq: 10_050, store: h.store, debounceMs: 0)
        #expect(browser.canLoadMore)
        browser.loadOlder(using: h.store, pageSize: 5)
        for _ in 0..<50 where browser.isLoadingOlder { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.extraLines.isEmpty)
        #expect(browser.reachedStart)
        #expect(!browser.canLoadMore)
        // Re-syncing the same context with `hasMissing: true` must not re-arm `canLoadMore`.
        browser.sync(context: emptyCtx, hasMissing: true, initialBeforeSeq: 10_050, store: h.store, debounceMs: 0)
        #expect(!browser.canLoadMore)
        browser.cancel()
    }

    // MARK: Regression tests for Opus review findings (M1, M5, M6, S2, S8, S11)

    @MainActor
    @Test func singleFileWithDifferentOpsShowsOpBreakdownAndIsNotUniform() async throws {
        let baseNs: Int64 = 1_764_000_000_000_000_000
        let lines: [RecordLine] = [
            Wire.recordLine(seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: baseNs + 1,
                            kind: "file_change", fields: ["op": "create", "path": "/tmp/x", "size": 10]),
            Wire.recordLine(seq: 2, history: Wire.historyHex(1), eventSeq: 2, computer: 1, timeNs: baseNs + 2,
                            kind: "file_change", fields: ["op": "write", "path": "/tmp/x", "size": 20]),
            Wire.recordLine(seq: 3, history: Wire.historyHex(1), eventSeq: 3, computer: 1, timeNs: baseNs + 3,
                            kind: "file_change", fields: ["op": "delete", "path": "/tmp/x"]),
        ]
        let model = try #require(await RecorderModel.build(lines: lines, key: WorkspaceReviewTests.key(lines), version: 1))
        #expect(model.entries.count == 1)
        guard case .folded(let run) = model.entries[0] else {
            Issue.record("expected folded run for 3 ops on /tmp/x")
            return
        }
        #expect(!run.isUniform, "create/write/delete on the same path must never be marked uniform")
        #expect(run.summaryText.contains("/tmp/x"))
        #expect(run.summaryText.contains("1 create"))
        #expect(run.summaryText.contains("1 write"))
        #expect(run.summaryText.contains("1 delete"))
    }

    @MainActor
    @Test func unfoldedRunStaysUnfoldedWhenOlderDiskLinesExtendIt() async throws {
        let baseNs: Int64 = 1_764_000_000_000_000_000
        let initial: [RecordLine] = (10...12).map { seq in
            Wire.recordLine(seq: UInt64(seq), history: Wire.historyHex(1), eventSeq: UInt64(seq), computer: 1,
                            timeNs: baseNs + Int64(seq), kind: "file_change",
                            fields: ["op": "write", "path": "/tmp/a.log", "size": 5])
        }
        let key1 = RecorderKey(
            count: initial.count, firstSeq: initial.first?.seq, lastSeq: initial.last?.seq, shown: initial.count,
            versions: [1], window: .live, pill: .all, search: "", unfoldedKeys: ["c1:10"])
        let m1 = try #require(await RecorderModel.build(lines: initial, key: key1, version: 1))
        #expect(m1.entries.count == 3)

        // Older page adds seqs 7..9 to the same run: oldest seq changes from 10 to 7, but run stays unfolded.
        let extended: [RecordLine] = (7...12).map { seq in
            Wire.recordLine(seq: UInt64(seq), history: Wire.historyHex(1), eventSeq: UInt64(seq), computer: 1,
                            timeNs: baseNs + Int64(seq), kind: "file_change",
                            fields: ["op": "write", "path": "/tmp/a.log", "size": 5])
        }
        let key2 = RecorderKey(
            count: extended.count, firstSeq: extended.first?.seq, lastSeq: extended.last?.seq, shown: extended.count,
            versions: [2], window: .live, pill: .all, search: "", unfoldedKeys: ["c1:10"])
        let m2 = try #require(await RecorderModel.build(lines: extended, key: key2, version: 2))
        #expect(m2.entries.count == 6, "unfolded run must stay unfolded when older lines extend it")
    }

    @Test func diskFilterPreservesKindsWhenUnreadableIsChecked() {
        let withoutFiles = RecordKindFilter.defaultKinds.subtracting([.fileChange])
        #expect(withoutFiles.contains(.unreadable))
        let mapped = RecordKindFilter.diskFilter(for: withoutFiles)
        #expect(mapped.filter == .facts)
        #expect(mapped.kinds != nil)
        #expect(mapped.kinds?.contains(.fileChange) == false)
        #expect(mapped.kinds?.contains(.hostReached) == true)

        // Unreadable alone leaves kinds nil so disk scans every kind for unreadable lines.
        let unreadableOnly = RecordKindFilter.diskFilter(for: [.unreadable])
        #expect(unreadableOnly.kinds == nil)
    }

    @Test func checkpointMomentReportsDoNotInflateVisibleReportCount() {
        let moment = Wire.recordLine(
            seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: 100,
            kind: "control", is: "report", fields: ["control": "checkpoint_moment"], inside: "kernel_ring")
        let real = Wire.recordLine(
            seq: 2, history: Wire.historyHex(1), eventSeq: 2, computer: 1, timeNs: 200,
            kind: "file", is: "report", fields: ["op": "write"], inside: "kernel_ring")
        let log = RecordLog(lines: [moment, real])
        #expect(moment.isMomentMark)
        #expect(log.visibleReportCount == 1)
    }

    @MainActor
    @Test func diskBrowserTracksAdvancingEvictionGapsAndClearsOnContextChangeOffline() async throws {
        let h = Harness()
        try await h.start()
        defer { Task { await h.stop() } }
        let c = try await h.setUpComputer()

        var seeded: [RecordLine] = []
        for i in 1...40 {
            let seq = UInt64(10_000 + i)
            let timeNs = Int64(seq) * 1_000_000
            seeded.append(Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq,
                computer: c, timeNs: timeNs,
                kind: "host_reached", is: "fact", fields: ["host": "h-\(i).example:443"], outside: "boundary"))
        }
        h.engine.locked {
            h.engine.extraRecordLines[c] = seeded
            h.engine.unreadableRecordLineAt = 10_005
        }

        let browser = RecordDiskBrowser()
        let liveCtx = RecordDiskBrowser.Context(
            computerId: c, history: h.store.projection?.history,
            afterSeq: nil, throughSeq: nil, sinceNs: nil, untilNs: nil,
            filter: .facts, kinds: nil, search: "")

        // First eviction at seq 10_010, then eviction advances to 10_020 BEFORE paging starts.
        browser.sync(context: liveCtx, hasMissing: true, initialBeforeSeq: 10_011, store: h.store, debounceMs: 0)
        browser.sync(context: liveCtx, hasMissing: true, initialBeforeSeq: 10_021, store: h.store, debounceMs: 0)
        #expect(browser.nextBeforeSeq == 10_021)

        // Page all the way down to start (loads 19 readable + 1 unreadable across 10_001..10_020, plus setup lines).
        browser.loadOlder(using: h.store, pageSize: 50)
        for _ in 0..<50 where browser.isLoadingOlder { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.extraLines.filter { $0.seq > 10_000 }.count == 19)
        #expect(browser.extraLines.allSatisfy { $0.seq < 10_021 })
        #expect(browser.extraUnreadable.count == 1)
        #expect(browser.extraUnreadable.first?.seq == 10_005)
        #expect(browser.reachedStart)
        #expect(!browser.canLoadMore)

        // Live eviction advances further to 10_030 AFTER reaching start: must open a pending gap for 10_021..10_030!
        browser.sync(context: liveCtx, hasMissing: true, initialBeforeSeq: 10_031, store: h.store, debounceMs: 0)
        #expect(browser.pendingGap != nil)
        #expect(browser.canLoadMore)
        browser.loadOlder(using: h.store, pageSize: 50)
        for _ in 0..<50 where browser.isLoadingOlder { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.pendingGap == nil)
        #expect(browser.extraLines.contains { $0.seq == 10_025 })
        #expect(browser.extraLines.contains { $0.seq == 10_030 })

        // Switching scope offline clears stale Live lines immediately (M6).
        let receiptCtx = RecordDiskBrowser.Context(
            computerId: c, history: h.store.projection?.history,
            afterSeq: 10_030, throughSeq: 10_040, sinceNs: nil, untilNs: nil,
            filter: .facts, kinds: nil, search: "")
        browser.clearIfContextChanged(receiptCtx)
        #expect(browser.extraLines.isEmpty)
        #expect(browser.context == receiptCtx)
    }
}
