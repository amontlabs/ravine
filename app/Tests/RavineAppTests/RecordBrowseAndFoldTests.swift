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
        // 2+ level directories bucket by first two components; unrelated subtrees stay separate.
        #expect(WorkbenchFormat.fileFoldBucket(for: "/var/log/syslog") == "dir2|/var/log")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/var/log/journal/abc/sys.journal") == "dir2|/var/log")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/var/cache/apt/pkg.deb") == "dir2|/var/cache")
        #expect(WorkbenchFormat.fileFoldBucket(for: "/var/log/a") != WorkbenchFormat.fileFoldBucket(for: "/var/cache/b"))
        #expect(WorkbenchFormat.fileFoldBucket(for: "/etc/hosts") != WorkbenchFormat.fileFoldBucket(for: "/var/log/syslog"))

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
}
