import AppKit
@testable import RavineAppCore
import Testing

@testable import RavineAppUI
@testable import RavineClient

// The Files, Network and Traffic lenses and the Boundary dock say only what the engine and the
// record hold: a total over a span that may lack lines is a lower bound, a file shows only what
// its `DiffRow` holds, traffic reads newest first, and a change sent shows as a ghost of what was
// asked without touching what the engine holds.

@MainActor
private struct Wave3Workspace {
    let h: PresenterHarness
    let computer: UInt64
    let view: WorkspaceView
    let hosted: HostedView

    init(_ lens: ComputerLens = .record, _ lines: [(String, [String: JSONValue])], scope: ComputerScope = .live) throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let history = PresenterTestWire.historyHex(1)
        h.stageProjection(PresenterTestWire.projection(
            history: history,
            computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .running, networkMode: .limited)]),
            sync: false)
        let rowsOldestFirst = lines.enumerated().map { at, item in
            PresenterTestWire.recordRow(
                seq: UInt64(1001 + at),
                computer: c,
                rowComputer: c,
                timeNs: 1_764_000_000_000_000_000 + Int64(at) * 1_000_000,
                kind: item.0,
                is: item.0 == "report" ? .report : .fact,
                fields: item.1,
                outside: item.0 == "computer_checkpoint" ? nil : "boundary",
                eventSeq: 1,
                history: history)
        }
        h.backend.modifyRecord(host: 0, computer: c) { r in
            r.rows = rowsOldestFirst.reversed()
            r.isRead = true
            r.totalLines = UInt64(rowsOldestFirst.count)
            r.mayLackLines = lines.contains { $0.0 == "gap" }
        }
        h.backend.bump(.record)
        h.sync()
        self.init(lens, h, c, scope: scope)
    }

    init(_ lens: ComputerLens, _ h: PresenterHarness, _ computer: UInt64, scope: ComputerScope = .live) {
        h.window.openComputer(computer)
        h.window.selectLens(lens, computer: computer)
        if case .receipt(let span) = scope { h.window.openReceipt(computer: computer, span: span) }
        try? h.window.syncView(to: h.bridge)
        view = WorkspaceView(bridge: h.bridge, window: h.window, shell: ShellState(), computer: computer)
        hosted = HostedView(view, width: 1_000, height: 420)
        (self.h, self.computer) = (h, computer)
    }

    var table: RowTable { view.lensView.table! }
    var rows: [RowContent] { (0..<table.page.count).map(table.page.row(at:)) }

    func inspect(_ words: String) async throws -> [InspectorBlock] {
        let row = try #require(rows.firstIndex { !$0.isSection && $0.copied.contains(words) }, "no \(words)")
        table.table.selectRowIndexes([row], byExtendingSelection: false)
        if !view.showsInspector { view.toggleInspector() }
        await hosted.settle(for: 4)
        return hosted.views(Inspector.self).first?.blocks ?? []
    }

    func close() async {
        hosted.close()
        await h.close()
    }
}

@MainActor
@Suite struct Wave3LensesBoundaryV3Tests {
    private static let second: Int64 = 1_000_000_000

    private func line(
        _ seq: UInt64, at seconds: Int64, kind: String, computer: UInt64 = 1,
        is isWhat: RecordLineIs = .fact, fields: [String: JSONValue] = [:]
    ) -> RecordLine {
        let row = PresenterTestWire.recordRow(
            seq: seq, computer: computer, timeNs: seconds * Self.second, kind: kind,
            is: isWhat, fields: fields, outside: "test", eventSeq: seq, history: PresenterTestWire.historyHex(1))
        return try! RecordLine.decode(line: row["raw"]!.stringValue!)
    }

    private func reached(_ seq: UInt64, _ host: String, out: UInt64 = 0, in bytesIn: UInt64 = 0, denied: Bool = false) -> RecordLine {
        var fields: [String: JSONValue] = ["host": .string(host), "bytes_out": .uint(out), "bytes_in": .uint(bytesIn)]
        if denied { fields["denied"] = .bool(true) }
        return line(seq, at: Int64(seq), kind: "host_reached", fields: fields)
    }

    private func call(_ seq: UInt64, conversation: String?) -> PresentedRecordLine {
        var fields: [String: JSONValue] = ["model": .string("m"), "request": .uint(seq)]
        if let conversation { fields["conversation_id"] = .string(conversation) }
        return PresentedRecordLine(line(seq, at: Int64(seq), kind: "model_call", fields: fields))
    }

    // MARK: Totals over a span

    /// Every way a span can lack lines: a gap, a cut, a line the app cannot read, facts the
    /// receipt read left out.
    static let lacking: [SpanWholeness] = [
        SpanWholeness(gapCount: 1),
        SpanWholeness(isCut: true),
        SpanWholeness(unreadableCount: 2),
        SpanWholeness(receiptLeftOut: 4),
    ]

    @Test func aTotalOverASpanThatMayLackLinesIsALowerBound() {
        for whole in Self.lacking {
            #expect(whole.mayLackLines)
            #expect(whole.count(3) == "≥3")
            #expect(whole.bytes(1200) == "≥1.2 KB")
            #expect(whole.count(3, one: "call", many: "calls") == "≥3 calls")
            // Nothing is less than zero: a zero stays a plain zero.
            #expect(whole.count(0) == "0")
            #expect(whole.bytes(0) == "0 B")
        }
        let whole = SpanWholeness()
        #expect(!whole.mayLackLines)
        #expect(whole.count(3) == "3")
        #expect(whole.bytes(1200) == "1.2 KB")
        #expect(whole.count(1, one: "call", many: "calls") == "1 call")
    }

    @Test func spanWholenessBadgeDistinguishesRecordedGapsFromPartialSpans() {
        #expect(SpanWholenessBadge.of(SpanWholeness()) == nil)
        #expect(SpanWholenessBadge.help(for: SpanWholeness()) == nil)

        // Recorded gap takes precedence and shows amber "gap".
        let gap = SpanWholeness(gapCount: 1, isCut: true)
        #expect(SpanWholenessBadge.of(gap) == .gap)
        #expect(SpanWholenessBadge.of(gap)?.text == "gap")
        #expect(SpanWholenessBadge.help(for: gap)?.contains("missed") == true)

        // Cut, unreadable lines, or omitted receipt facts without a recorded gap show "partial", never "gap".
        let cut = SpanWholeness(isCut: true)
        #expect(SpanWholenessBadge.of(cut) == .partial)
        #expect(SpanWholenessBadge.of(cut)?.text == "partial")
        #expect(SpanWholenessBadge.help(for: cut)?.contains("older lines") == true)

        let unreadable = SpanWholeness(unreadableCount: 2)
        #expect(SpanWholenessBadge.of(unreadable) == .partial)
        #expect(SpanWholenessBadge.help(for: unreadable)?.contains("unreadable") == true)

        let omitted = SpanWholeness(receiptLeftOut: 3)
        #expect(SpanWholenessBadge.of(omitted) == .partial)
        #expect(SpanWholenessBadge.help(for: omitted)?.contains("receipt facts") == true)
    }

    @Test func bytesAreWrittenInStepsOfAThousand() {
        #expect(ByteText.of(0) == "0 B")
        #expect(ByteText.of(420) == "420 B")
        #expect(ByteText.of(1000) == "1 KB")
        #expect(ByteText.of(1234) == "1.2 KB")
        #expect(ByteText.of(48_000) == "48 KB")
        #expect(ByteText.of(3_400_000) == "3.4 MB")
        #expect(ByteText.of(999_999) == "1 MB")
    }

    @Test func networkColumnsCountReachesAndRefusalsApartAndBoundEachTotal() {
        let lines = [
            reached(1, "api.example.com", out: 1000, in: 2000),
            reached(2, "api.example.com", out: 200, in: 0),
            reached(3, "api.example.com", denied: true),
            reached(4, "pypi.org", out: 10, in: 20),
            reached(5, "evil.example", out: 999, denied: true),
            // A report naming a host is not a fact of the record.
            line(6, at: 6, kind: "host_reached", is: .report, fields: ["host": .string("x.example")]),
        ]
        let entries = NetworkHostTally.of(lines)
        #expect(entries.map(\.host) == ["api.example.com", "pypi.org", "evil.example"])
        let api = entries[0]
        #expect(api.reaches == 2 && api.refused == 1)
        #expect(api.bytesOut == 1200 && api.bytesIn == 2000)
        // A refused reach sent nothing: its bytes are not added.
        #expect(entries[2].bytesOut == 0)

        let complete = NetworkColumns(api, whole: SpanWholeness())
        #expect(complete == NetworkColumns(
            reaches: "2", bytesOut: "1.2 KB", bytesIn: "2 KB", refused: "1"))
        for whole in Self.lacking {
            let bounded = NetworkColumns(api, whole: whole)
            #expect(bounded == NetworkColumns(reaches: "≥2", bytesOut: "≥1.2 KB", bytesIn: "≥2 KB", refused: "≥1"))
        }
        // No refusal reads `—`, gap or none.
        #expect(NetworkColumns(entries[1], whole: SpanWholeness(gapCount: 1)).refused == "—")
        #expect(NetworkHostTally.filter(entries, query: "PYPI").map(\.host) == ["pypi.org"])
    }

    @Test func trafficCountsAreBoundedOverASpanThatMayLackLines() {
        let calls = TrafficConversation.build([call(1, conversation: "a"), call(2, conversation: "a")].map(\.line))
        for whole in Self.lacking {
            #expect(whole.count(calls[0].requests.count, one: "call", many: "calls") == "≥2 calls")
        }
        #expect(SpanWholeness().count(calls[0].requests.count, one: "call", many: "calls") == "2 calls")
    }

    @Test func theTextAReceiptCopiesIsTheEnginesOwn() throws {
        var copy = ReceiptCopy()
        let key = ReceiptKey.receipt(4)
        let started = copy.begin(key, format: .markdown)
        let round = try #require(started)
        var written: String?
        let text = "hosts reached: ≥2 (gap 10:01–10:02)"
        #expect(copy.deliver(text, key: key, round: round, cancelled: false) { written = $0 })
        #expect(written == text)
    }

    // MARK: DiffRow

    @Test func aFileShowsOnlyWhatItsDiffRowHolds() {
        #expect(DiffRowText.letter(.added) == "A")
        #expect(DiffRowText.letter(.changed) == "M")
        #expect(DiffRowText.letter(.removed) == "D")

        #expect(DiffRowText.size(DiffRow(path: "a", kind: .added, sizeBefore: nil, sizeAfter: 1234)) == "+1.2 KB")
        #expect(DiffRowText.size(DiffRow(path: "a", kind: .removed, sizeBefore: 420, sizeAfter: nil)) == "−420 B")
        #expect(DiffRowText.size(DiffRow(path: "a", kind: .changed, sizeBefore: 1000, sizeAfter: 2200)) == "+1.2 KB")
        #expect(DiffRowText.size(DiffRow(path: "a", kind: .changed, sizeBefore: 1000, sizeAfter: 580)) == "−420 B")
        #expect(DiffRowText.size(DiffRow(path: "a", kind: .changed, sizeBefore: 7, sizeAfter: 7)) == "0 B")
        // A size the row does not hold is not made up.
        #expect(DiffRowText.size(DiffRow(path: "a", kind: .changed, sizeBefore: nil, sizeAfter: 7)) == "–")
        #expect(DiffRowText.size(DiffRow(path: "a", kind: .changed, sizeBefore: 7, sizeAfter: nil)) == "–")
        #expect(DiffRowText.size(DiffRow(path: "a", kind: .added, sizeBefore: nil, sizeAfter: nil)) == "–")
        #expect(DiffRowText.size(DiffRow(path: "a", kind: .removed, sizeBefore: nil, sizeAfter: nil)) == "–")

        let rows = [
            DiffRow(path: "src/Main.swift", kind: .changed, sizeBefore: 1, sizeAfter: 2),
            DiffRow(path: "README.md", kind: .added, sizeBefore: nil, sizeAfter: 2),
        ]
        #expect(DiffRowText.filter(rows, query: "main").map(\.path) == ["src/Main.swift"])
        #expect(DiffRowText.filter(rows, query: "  ").count == 2)
    }

    /// Diff has no `+N/-M` line counts and no file contents: `DiffRow` has neither.
    @Test func noLineCountOrPreviewIsShownForAFile() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let file = DiffRow(path: "/src/main.swift", kind: .changed, sizeBefore: 1000, sizeAfter: 2200)
        h.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(1),
            computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .running, networkMode: .limited, lastCheckpoint: 2)]),
            sync: false)
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: 1_764_000_000_000_000_001, parent: nil),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: 1_764_000_000_000_000_002, parent: 1),
        ], computer: c)
        h.backend.stageDiff(
            PresenterTestWire.checkpointDiff(rows: [
                PresenterTestWire.diffRow(path: "/src/main.swift", kind: .changed, sizeBefore: 1000, sizeAfter: 2200),
            ], gaps: []),
            computer: c, from: 1, to: 2)
        h.backend.modifyRecord(host: 0, computer: c) { $0.isRead = true }
        h.sync()

        let shown = Wave3Workspace(.diff, h, c)
        await shown.hosted.settle { shown.rows.contains { $0.copied.contains("main.swift") } }
        let row = try #require(shown.rows.first { $0.copied.contains("main.swift") })
        #expect(row.metrics.map(\.shown) == [DiffRowText.size(file)] && row.glyph?.letter == "M")
        #expect(row.copied == "/src/main.swift", "\(row.copied)")
        let blocks = try await shown.inspect("main.swift")
        #expect(!blocks.isEmpty && !blocks.contains { if case .code = $0 { true } else { false } })
        await shown.close()
    }

    @Test func theGapsOfASpanAreRowsNewestFirst() {
        let lines = [
            line(1, at: 1, kind: "gap", fields: ["from_ns": .int(1), "to_ns": .int(2)]),
            line(2, at: 2, kind: "file_change", fields: ["path": .string("a")]),
            line(3, at: 3, kind: "gap", fields: ["from_ns": .int(3), "to_ns": .int(4)]),
        ]
        let gaps = DiffGapItem.of(
            lines: lines, receiptGaps: [], computer: 1, pin: VerifyPin(seq: 3, message: "bad", checkedLines: nil))
        #expect(gaps.map(\.seq) == [3, 1])
        // From the line a failed verification names on, the rail is drawn tampered.
        #expect(gaps.map(\.tampered) == [true, false])
    }

    // MARK: Traffic newest first

    @Test func trafficReadsNewestFirstAndOpensOnTheNewestCall() {
        let calls = [
            call(1, conversation: "a"), call(2, conversation: "b"), call(3, conversation: "a"),
            call(4, conversation: nil), call(5, conversation: "b"),
        ]
        func shown(_ calls: [PresentedRecordLine]) -> [(conversation: String?, seqs: [UInt64])] {
            TrafficConversation.build(calls.map(\.line)).map { ($0.conversation, $0.requests.compactMap { $0.lines.first?.line.seq }) }
        }
        // The conversation whose newest call is the newest comes first.
        #expect(shown(calls).map(\.conversation) == ["b", "—", "a"])
        #expect(shown(calls).map(\.seqs) == [[5, 2], [4], [3, 1]])
        // A new call puts its conversation on top, and is the newest.
        #expect(shown(calls + [call(6, conversation: "a")]).map(\.conversation) == ["a", "b", "—"])
        #expect(shown(calls + [call(6, conversation: "a")])[0].seqs == [6, 3, 1])
        #expect(shown([]).isEmpty)
    }

    // MARK: Boundary ghosts

    private func action(_ id: UInt64, _ call: UserAction, closingGuestPort: UInt16? = nil, unknown: Bool = false) -> ActionUnderWay {
        ActionUnderWay(
            id: ActionID(value: id), key: call.key, kind: call.kind, connectionId: 1,
            phase: unknown ? .unknownOutcome(lostAfter: 1) : .sending,
            intent: call.ghostIntent(closingGuestPort: closingGuestPort))
    }

    private func port(_ id: UInt64, computer: UInt64, guest: UInt16) -> PortRow {
        PortRow(id: id, computer: computer, guestPort: guest, hostPort: guest + 10000, kind: .forward, state: .open, grantedBy: .you)
    }

    @Test func everyBoundaryChangeUnderWayIsAGhostOfWhatWasAsked() {
        let ports = [port(7, computer: 1, guest: 8080), port(8, computer: 2, guest: 9090)]
        let actions = [
            action(1, .setNetworkMode(computer: 1, mode: .limited)),
            action(2, .allowHost(computer: 1, host: "api.example.com")),
            action(3, .revokeHost(computer: 1, host: "old.example.com")),
            action(4, .openPort(computer: 1, guestPort: 3000, kind: .forward)),
            action(5, .openPort(computer: 1, guestPort: 4000, kind: .oneshotCallback)),
            action(6, .closePort(port: 7), closingGuestPort: 8080),
            action(7, .attachSecret(secret: 11, computer: 1, envVar: "GITHUB_TOKEN")),
            action(8, .detachSecret(secret: 12, computer: 1)),
            // Another computer's changes are not this one's.
            action(9, .allowHost(computer: 2, host: "other.example")),
            action(10, .closePort(port: 8), closingGuestPort: 9090),
            action(11, .detachSecret(secret: 12, computer: 2)),
            // Changes that are not of a boundary.
            action(12, .addSecret(name: "gh", allowedHosts: ["api.github.com"], value: SecretBytes(copying: Array("s3cr3t-value".utf8)))),
            action(13, .start(computer: 1)),
        ]
        let ghosts = BoundaryGhosts(actions: actions, computer: 1, ports: ports)
        #expect(ghosts.mode == .limited)
        #expect(!ghosts.modeIsUnknown)
        #expect(ghosts.allowing == ["api.example.com"])
        #expect(ghosts.revoking == ["old.example.com"])
        #expect(ghosts.opening == [.init(guestPort: 3000, kind: .forward), .init(guestPort: 4000, kind: .oneshotCallback)])
        #expect(ghosts.closing == [8080])
        #expect(ghosts.attaching == [.init(secretId: 11, envVar: "GITHUB_TOKEN")])
        #expect(ghosts.detaching == [12])
        // A ghost holds what was asked by name and number: never a secret's value.
        #expect(!String(describing: ghosts).contains("s3cr3t"))

        #expect(BoundaryGhosts(actions: [], computer: 1, ports: ports) == BoundaryGhosts())
        let unknown = BoundaryGhosts(
            actions: [action(1, .setNetworkMode(computer: 1, mode: .open), unknown: true)], computer: 1, ports: [])
        #expect(unknown.mode == .open && unknown.modeIsUnknown)
    }

    @Test func aGhostChangesNothingTheEngineHolds() {
        let ports = [port(7, computer: 1, guest: 8080)]
        let ghosts = BoundaryGhosts(actions: [action(1, .closePort(port: 7), closingGuestPort: 8080)], computer: 1, ports: ports)
        #expect(ghosts.closing == [8080])
        #expect(ports == [port(7, computer: 1, guest: 8080)])
    }

    @Test func seenHostsLeaveOutWhatIsAllowedAndCountRefusals() {
        let lists = HostLists(allowed: ["api.example.com"], read: [], seen: ["cdn.example", "api.example.com"], denied: ["evil.example"])
        let lines = [
            reached(1, "api.example.com:443", out: 1),
            reached(2, "pypi.org:443", out: 1),
            reached(3, "evil.example", denied: true),
            reached(4, "evil.example", denied: true),
            reached(5, "pypi.org", out: 1),
        ]
        let seen = BoundarySeenHost.build(lists: lists, lines: lines, allowed: ["api.example.com"])
        #expect(seen.map(\.host) == ["evil.example", "pypi.org", "cdn.example"])
        #expect(seen.map(\.summary) == ["refused 2×", "reached 2×", "seen"])
        #expect(seen[0].isRefused && !seen[1].isRefused)
        #expect(seen[0].firstSeenNs == 3 * Self.second)
        #expect(BoundarySeenHost.bare("api.example.com:443") == "api.example.com")
        #expect(BoundarySeenHost.bare("::1") == "::1")
        #expect(BoundarySeenHost(host: "x", listedRefused: true).summary == "refused")
    }

    @Test func hostsPastThoseListedAreCounted() {
        func said(_ seen: UInt32, _ denied: UInt32, _ lines: [RecordLine] = []) -> String? {
            var lists = HostLists(allowed: [], read: [], seen: ["cdn.example"], denied: ["evil.example"])
            lists.seenLeftOut = seen
            lists.deniedLeftOut = denied
            return BoundarySeenHost.leftOut(lists: lists, lines: lines)
        }
        #expect(said(0, 0) == nil && BoundarySeenHost.leftOut(lists: nil, lines: []) == nil)
        #expect(said(210, 0) == "and 210 more reached, in the record")
        #expect(said(0, 3) == "and 3 more refused, in the record")
        #expect(said(210, 3) == "and 210 more reached, 3 more refused, in the record")
        let lines = [reached(1, "cdn.example:443", out: 1), reached(2, "pypi.org:443", out: 1), reached(3, "ads.example", denied: true)]
        #expect(said(210, 3, lines) == "and 209 more reached, 2 more refused, in the record")
        #expect(said(1, 1, lines) == nil)
    }

    /// Boundary and the Network lens count the connections of one record alike: a connection Ravine
    /// opened has a line when it begins and one when it ends, and one refused before it named a host
    /// has an address, which no list takes.
    @Test func boundaryCountsConnectionsAsTheNetworkLensDoes() {
        let lines = [
            line(1, at: 1, kind: "host_reached", fields: ["host": .string("api.example.com"), "address": .string("192.0.2.1:443"), "id": .uint(1), "way": .string("ended")]),
            line(2, at: 2, kind: "host_reached", fields: ["host": .string("api.example.com"), "address": .string("192.0.2.1:443"), "id": .uint(1), "way": .string("closed"), "bytes_out": .uint(10), "bytes_in": .uint(20)]),
            line(3, at: 3, kind: "host_reached", fields: ["host": .string(""), "address": .string("203.0.113.5:22"), "id": .uint(2), "way": .string("refused"), "why": .string("outbound-denied"), "denied": .bool(true)]),
        ]
        let seen = BoundarySeenHost.build(lists: nil, lines: lines, allowed: [])
        #expect(seen.map(\.host) == ["api.example.com"])
        #expect(seen.map(\.summary) == ["reached 1×"])
        #expect(seen.first?.firstSeenNs == lines[0].timeNs)
        #expect(NetworkHostTally.of(lines).map(\.reaches) == [1, 0])
    }

    /// Everything the dock opens is drawn in the window: no sheet, no menu and no picker of AppKit's own.
    @Test func theBoundaryDockPresentsNoSheetAndNoNativePicker() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(1),
            computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .running, networkMode: .limited)]))
        let dock = HostedView(BoundaryDock(bridge: h.bridge, window: h.window, shell: ShellState(), computer: c), width: DesignTokens.Layout.dockWidth, height: 1_600)
        await dock.settle(for: 4)
        let pickers = dock.views(OpticalPicker.self).filter(\.takesPresses)
        for picker in pickers {
            #expect(picker.accessibilityPerformPress())
            dock.draw()
            #expect(picker.opened?.window === dock.window)
            #expect(dock.window.sheets.isEmpty && dock.window.childWindows?.isEmpty != false)
            picker.opened?.close()
        }
        #expect(!dock.views(DockTitle.self).isEmpty)
        #expect(dock.seen.allSatisfy { $0.menu == nil && !($0 is NSPopUpButton) })
        dock.close()
        await h.close()
    }

    // MARK: Reports and gaps

    /// What a program reports leans by its font wherever a lens shows it: Plex is bundled with no italic face.
    @Test func aReportLeansInTheRowsAndInTheInspector() async throws {
        func lean(_ font: NSFont?) throws -> CGFloat { CTFontGetMatrix(try #require(font) as CTFont).c }
        let shown = try Wave3Workspace(.record, [
            ("report", ["text": .string("the build passed"), "source": .string("make")]),
            ("host_reached", ["host": .string("a.example"), "way": .string("ended")]),
        ])
        shown.view.filter.kinds.insert(.report)
        await shown.hosted.settle { shown.rows.contains { $0.kind == .report } }
        let blocks = try await shown.inspect("the build passed")
        let words = try #require(blocks.lazy.compactMap { if case .standing(.report, _, let words) = $0 { words } else { nil } }.first)
        let label = try #require(shown.hosted.views(OpticalLabel.self).first { $0.text == words })
        #expect(try lean(label.font) == RavineFonts.obliqueness)
        #expect(EpistemicVisualSpec.of(.report).usesItalicText && !EpistemicVisualSpec.of(.fact).usesItalicText && !EpistemicVisualSpec.of(.gap).usesItalicText)
        let fact = try await shown.inspect("a.example")
        #expect(!fact.contains { if case .standing(.report, _, _) = $0 { true } else { false } })
        await shown.close()
    }

    /// A gap in the span is said over the rows of the lenses that count its lines.
    @Test func theLensesThatCountLinesSayThatTheirSpanHoldsAGap() async throws {
        let shown = try Wave3Workspace(.record, [
            ("host_reached", ["host": .string("a.example"), "way": .string("ended")]),
            ("gap", ["count": .uint(3), "source": .string("boundary")]),
            ("model_call", ["side": .string("request"), "request": .uint(1), "conversation": .string("c"), "model": .string("m")]),
        ])
        for lens in ComputerLens.allCases where lens != .diff {
            shown.h.window.selectLens(lens, computer: shown.computer)
            #expect(await shown.hosted.settle {
                shown.view.lens.kind == lens && shown.view.remarks.contains { $0.accessibilityIdentifier() == "ravine.workspace.remark.gap" }
            }, "\(lens)")
        }
        await shown.close()
    }

    /// A host or a request with hundreds of lines: the inspector lists the newest, and says of how many.
    @Test func theListsOfTheInspectorAreCutToTheNewestAndSayIt() async throws {
        func listed(_ shown: Wave3Workspace, _ row: String, _ name: String) async throws -> (leads: [String], says: String) {
            _ = try await shown.inspect(row)
            let inspector = try #require(shown.hosted.views(Inspector.self).first)
            let rows = shown.hosted.views(RowButton.self).filter { $0.isDescendant(of: inspector) }
            let header = try #require(rows.first { $0.accessibilityLabel() == name })
            let words = shown.hosted.views(OpticalLabel.self).filter { $0.isDescendant(of: header) }.map(\.text).joined(separator: " ")
            let leads = rows.compactMap { row in
                row.accessibilityLabel()?.replacingOccurrences(of: "\u{202F}", with: "").split(separator: " ").first.map(String.init)
            }
            return (leads.filter { UInt64($0) != nil }, words)
        }
        let hosts = (1...250).map { _ in
            ("host_reached", ["host": .string("api.example.com"), "way": .string("ended"), "bytes_out": .uint(10)] as [String: JSONValue])
        }
        let network = try Wave3Workspace(.network, hosts)
        await network.hosted.settle { !network.rows.isEmpty }
        let lines = try await listed(network, "api.example.com", "Lines")
        #expect(lines.leads.count == Inspector.listed && Inspector.listed == 60)
        #expect(lines.leads.first == "1250" && lines.leads.last == "1191" && lines.says.contains("newest 60 of 250"))
        await network.close()

        let few = try Wave3Workspace(.network, Array(hosts.prefix(25)))
        await few.hosted.settle { !few.rows.isEmpty }
        let all = try await listed(few, "api.example.com", "Lines")
        #expect(all.leads.count == 25 && all.leads.first == "1025" && all.leads.last == "1001" && !all.says.contains("newest"))
        await few.close()

        let own: [String: JSONValue] = ["request": .uint(1), "conversation": .string("c")]
        let tools = (1...250).map { _ in ("tool_call", own.merging(["side": .string("request"), "tool": .string("bash")]) { $1 }) }
        let traffic = try Wave3Workspace(.traffic, [("model_call", own.merging(["side": .string("request"), "model": .string("m")]) { $1 })] + tools)
        await traffic.hosted.settle { !traffic.rows.isEmpty }
        let calls = try await listed(traffic, "250 tool calls", "Tool calls")
        #expect(calls.leads.count == 60 && calls.leads.first == "1251" && calls.says.contains("newest 60 of 250"))
        await traffic.close()
    }

    @Test func networkToBoundaryHighlightNormalizesHostAndClearsOnDockClose() {
        let shell = ShellState()
        shell.openBoundary(for: 7, highlightingHost: "api.anthropic.com:443")
        #expect(shell.dock(for: .computer(7)) == .boundary)
        #expect(shell.highlightedBoundaryHost(for: 7) == "api.anthropic.com")

        shell.highlightBoundaryHost("registry.npmjs.org:443", for: 7)
        #expect(shell.highlightedBoundaryHost(for: 7) == "registry.npmjs.org")

        shell.closeDock(for: .computer(7))
        #expect(shell.dock(for: .computer(7)) == nil)
        #expect(shell.highlightedBoundaryHost(for: 7) == nil)
    }

    @Test func trafficConversationsPairRequestsWithRepliesAndToolsNewestFirst() throws {
        let rows: [PresentedRecordLine] = [
            PresentedRecordLine(line(1, at: 10, kind: "model_call", fields: [
                "conversation_id": .string("conv-a"), "request": .uint(1), "side": .string("request"),
                "provider": .string("anthropic"), "model": .string("claude-sonnet-4-6"), "bytes_out": .uint(4_200),
            ])),
            PresentedRecordLine(line(2, at: 12, kind: "model_call", fields: [
                "conversation_id": .string("conv-a"), "request": .uint(1), "side": .string("reply"),
                "status": .uint(200), "tokens_in": .uint(12_000), "tokens_out": .uint(800), "ms": .uint(3_200),
            ])),
            PresentedRecordLine(line(3, at: 13, kind: "tool_call", fields: [
                "conversation_id": .string("conv-a"), "request": .uint(1), "side": .string("request"),
                "tool": .string("edit"), "path": .string("src/main.rs"),
            ])),
            PresentedRecordLine(line(4, at: 14, kind: "tool_call", fields: [
                "conversation_id": .string("conv-a"), "request": .uint(1), "side": .string("reply"),
                "tool": .string("edit"), "path": .string("src/main.rs"), "exit": .uint(0), "ms": .uint(90),
            ])),
            PresentedRecordLine(line(5, at: 20, kind: "model_call", fields: [
                "conversation_id": .string("conv-a"), "request": .uint(2), "side": .string("request"),
                "provider": .string("anthropic"), "model": .string("claude-sonnet-4-6"),
            ])),
        ]
        let conversations = TrafficConversation.build(rows.map(\.line))
        #expect(conversations.count == 1)
        let conv = try #require(conversations.first)
        #expect(conv.conversation == "conv-a")
        #expect(conv.provider == "anthropic")
        #expect(conv.modelAsked == "claude-sonnet-4-6")
        #expect(conv.requests.map(\.requestText) == ["2", "1"])

        let req1 = conv.requests[1]
        #expect(req1.reqLine?.line.seq == 1)
        #expect(req1.repLine?.line.seq == 2)
        #expect(req1.toolLines.map(\.line.seq) == [3, 4])
        #expect(req1.toolRequestCount == 1)

        #expect(TrafficConversation.filter(conversations, query: "main.rs").first?.requests.map(\.requestText) == ["1"])
        #expect(TrafficConversation.filter(conversations, query: "request 2").first?.requests.map(\.requestText) == ["2"])
        #expect(TrafficConversation.filter(conversations, query: "sonnet").first?.requests.count == 2)
        #expect(TrafficConversation.filter(conversations, query: "nonexistent").isEmpty)
    }
}
