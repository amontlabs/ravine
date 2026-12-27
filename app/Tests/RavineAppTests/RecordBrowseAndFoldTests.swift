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

    /// The mark written at the moment of a checkpoint is Ravine's own: no list of the record shows it.
    @MainActor
    @Test func checkpointMomentReportsAreNoLineAPersonIsShown() {
        let moment = Wire.recordLine(
            seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: 100,
            kind: "control", is: "report", fields: ["control": "checkpoint_moment"], inside: "kernel_ring")
        let real = Wire.recordLine(
            seq: 2, history: Wire.historyHex(1), eventSeq: 2, computer: 1, timeNs: 200,
            kind: "file", is: "report", fields: ["op": "write"], inside: "kernel_ring")
        #expect(moment.isMomentMark && !real.isMomentMark)
        #expect(WorkspaceScoping.withoutMarks([moment, real]).map(\.seq) == [2])
    }
}
