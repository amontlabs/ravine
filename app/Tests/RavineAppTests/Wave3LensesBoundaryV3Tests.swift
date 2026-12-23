import Foundation
@testable import RavineAppCore
import Testing

@testable import RavineAppUI
@testable import RavineClient

// The Files, Network and Traffic lenses and the Boundary dock say only what the engine and the
// record hold: a total over a span that may lack lines is a lower bound, a file shows only what
// its `DiffRow` holds, traffic reads newest first, and a change sent shows as a ghost of what was
// asked without touching what the engine holds.

@MainActor
@Suite struct Wave3LensesBoundaryV3Tests {
    private static let second: Int64 = 1_000_000_000

    private func line(
        _ seq: UInt64, at seconds: Int64, kind: String, computer: UInt64 = 1, fields: [String: Any] = [:]
    ) -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: computer,
            timeNs: seconds * Self.second, kind: kind, fields: fields, outside: "test")
    }

    private func reached(_ seq: UInt64, _ host: String, out: UInt64 = 0, in bytesIn: UInt64 = 0, denied: Bool = false) -> RecordLine {
        var fields: [String: Any] = ["host": host, "bytes_out": out, "bytes_in": bytesIn]
        if denied { fields["denied"] = true }
        return line(seq, at: Int64(seq), kind: "host_reached", fields: fields)
    }

    private func call(_ seq: UInt64, conversation: String?) -> PresentedRecordLine {
        var fields: [String: Any] = ["model": "m"]
        if let conversation { fields["conversation_id"] = conversation }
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
            Wire.recordLine(
                seq: 6, history: Wire.historyHex(1), eventSeq: 6, computer: 1, timeNs: 6 * Self.second,
                kind: "host_reached", is: "report", fields: ["host": "x.example"], outside: "test"),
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
        let groups = TrafficGroup.build([call(1, conversation: "a"), call(2, conversation: "a")])
        for whole in Self.lacking {
            #expect(whole.count(groups[0].rows.count, one: "call", many: "calls") == "≥2 calls")
        }
        #expect(SpanWholeness().count(groups[0].rows.count, one: "call", many: "calls") == "2 calls")
    }

    @Test func theTextAReceiptCopiesIsTheEnginesOwn() throws {
        // The copy writes what the engine exported, byte for byte: no count is rewritten.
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

    @Test func noLineCountOrPreviewIsShownForAFile() throws {
        // The Files lens has no `+N/-M` line counts and no file contents: `DiffRow` has neither.
        let text = try Self.source("Workspace/DiffPaneView.swift")
        #expect(!text.contains("linesAdded") && !text.contains("linesRemoved") && !text.contains("preview"))
        #expect(text.contains("DiffRowText.size(row)"))
    }

    @Test func theGapsOfASpanAreRowsNewestFirst() {
        let lines = [
            line(1, at: 1, kind: "gap", fields: ["from_ns": 1, "to_ns": 2]),
            line(2, at: 2, kind: "file_change", fields: ["path": "a"]),
            line(3, at: 3, kind: "gap", fields: ["from_ns": 3, "to_ns": 4]),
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
        let groups = TrafficGroup.build(calls)
        // The conversation whose newest call is the newest comes first.
        #expect(groups.map(\.conversation) == ["b", nil, "a"])
        #expect(groups[0].rows.map(\.line.seq) == [5, 2])
        #expect(groups[2].rows.map(\.line.seq) == [3, 1])
        #expect(TrafficGroup.newest(groups)?.line.seq == 5)

        // A new call puts its group on top, and is the newest.
        let more = TrafficGroup.build(calls + [call(6, conversation: "a")])
        #expect(more.map(\.conversation) == ["a", "b", nil])
        #expect(more[0].rows.map(\.line.seq) == [6, 3, 1])
        #expect(TrafficGroup.newest(more)?.line.seq == 6)
        #expect(TrafficGroup.newest([]) == nil)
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
        // The ghosts are read from the actions under way alone: the ports passed are not changed,
        // and a port being closed still shows as open until the engine closes it.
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

    /// The engine lists a computer's first hosts only and says how many more its record holds. Those a line
    /// held here shows are above that count, so they are not in it.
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
        func line(_ seq: UInt64, _ fields: [String: Any]) -> RecordLine {
            RecorderNavigationTests.line(seq, fields)
        }
        let lines = [
            line(1, ["host": "api.example.com", "address": "192.0.2.1:443", "id": 1, "way": "ended"]),
            line(2, ["host": "api.example.com", "address": "192.0.2.1:443", "id": 1, "way": "closed", "bytes_out": 10, "bytes_in": 20]),
            line(3, ["host": "", "address": "203.0.113.5:22", "id": 2, "way": "refused", "why": "outbound-denied", "denied": true]),
        ]
        let seen = BoundarySeenHost.build(lists: nil, lines: lines, allowed: [])
        #expect(seen.map(\.host) == ["api.example.com"])
        #expect(seen.map(\.summary) == ["reached 1×"])
        #expect(seen.first?.firstSeenNs == lines[0].timeNs)
        #expect(NetworkHostTally.of(lines).map(\.reaches) == [1, 0])
    }

    @Test func theBoundaryDockPresentsNoSheetAndNoNativePicker() throws {
        let text = try Self.code("Shell/BoundaryDockContent.swift")
        #expect(!text.contains("ComputerSettingsSheet"))
        #expect(!text.contains(".sheet("))
        for file in Self.files {
            let code = try Self.code(file)
            #expect(!code.replacingOccurrences(of: "MachinedMenuPicker(", with: "").contains("Picker("), "\(file) uses a native picker")
            #expect(!code.contains("Menu {") && !code.contains("Menu("), "\(file) uses a native menu")
        }
    }

    // MARK: Fonts

    static let files = [
        "Workspace/DiffPaneView.swift", "Workspace/NetworkLensView.swift", "Workspace/TrafficLensView.swift",
        "Workspace/ReceiptCopy.swift", "Shell/BoundaryDockContent.swift",
    ]

    static func source(_ file: String) throws -> String {
        try String(
            contentsOf: TerminologyTests.repository.appendingPathComponent("app/Sources/RavineAppUI/\(file)"), encoding: .utf8)
    }

    /// The file without its comment lines.
    static func code(_ file: String) throws -> String {
        try source(file).split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    @Test func noItalicCallIsLeftInTheLensesOrTheDock() throws {
        // `.italic()` cannot slant Plex, bundled with no italic face: the font is asked instead.
        for file in Self.files {
            #expect(!(try Self.code(file)).contains(".italic("), "\(file) calls .italic(")
        }
    }

    @Test func trafficInspectorSlantsUnverifiedReportJSONAndDrawsSublistRails() throws {
        #expect(TrafficInspectorStyle.recordedJSONUsesItalic(.of(.report)))
        #expect(!TrafficInspectorStyle.recordedJSONUsesItalic(.of(.fact)))
        #expect(!TrafficInspectorStyle.recordedJSONUsesItalic(.of(.gap)))

        let traffic = try Self.code("Workspace/TrafficLensView.swift")
        #expect(traffic.contains("WorkspaceRecordedJSON(line: row.line, font: TrafficInspectorStyle.recordedJSONFont(spec))"))
        #expect(traffic.contains("EpistemicRail(kind: other.kind, alert: alert, tampered: isTampered(other))"))
        #expect(traffic.contains("WorkspaceSpanNotices(store: store, span: span, failure: pin, computerId: computerId)"))

        let network = try Self.code("Workspace/NetworkLensView.swift")
        #expect(network.contains("WorkspaceSpanNotices(store: store, span: span, failure: store.feed(computerId).verifyFailure, computerId: computerId)"))
        #expect(!network.contains("id: \\.seq"))

        let diff = try Self.code("Workspace/DiffPaneView.swift")
        #expect(diff.contains("WorkspaceSpanNotices(store: store, span: span, failure: pin, computerId: computerId)"))
        #expect(diff.contains("Text(\"Diff\")"))
    }

    @Test func inspectorSublistsCapAtNewestItemsAndUseLazyVStack() throws {
        let hostLines = (1...250).map { reached(UInt64($0), "api.example.com", out: 10) }
        let cappedHost = NetworkHostTally.recentLines(hostLines)
        #expect(cappedHost.count == NetworkHostTally.inspectorLineLimit)
        #expect(NetworkHostTally.inspectorLineLimit == 60)
        #expect(cappedHost.first?.line.seq == 250)
        #expect(cappedHost.last?.line.seq == 191)
        let smallHost = NetworkHostTally.recentLines(Array(hostLines.prefix(25)))
        #expect(smallHost.count == 25)
        #expect(smallHost.first?.line.seq == 25)
        #expect(smallHost.last?.line.seq == 1)

        let trafficCalls = (1...250).map { call(UInt64($0), conversation: "conv-1") }
        let group = try #require(TrafficGroup.build(trafficCalls).first)
        let cappedTraffic = TrafficGroup.recentRows(group.rows)
        #expect(cappedTraffic.count == 200)
        #expect(cappedTraffic.first?.line.seq == 250)
        #expect(cappedTraffic.last?.line.seq == 51)
        let smallTraffic = TrafficGroup.recentRows(Array(group.rows.prefix(30)))
        #expect(smallTraffic.count == 30)
        #expect(smallTraffic.first?.line.seq == 250)
        #expect(smallTraffic.last?.line.seq == 221)

        let network = try Self.code("Workspace/NetworkLensView.swift")
        #expect(network.contains("LazyVStack(alignment: .leading, spacing: 0)"))
        #expect(network.contains("· last \\(NetworkHostTally.inspectorLineLimit)"))

        let traffic = try Self.code("Workspace/TrafficLensView.swift")
        #expect(traffic.contains("LazyVStack(alignment: .leading, spacing: 0)"))
        #expect(traffic.contains("Showing newest \\(TrafficGroup.inspectorRowLimit) of \\(totalCalls)"))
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
                "conversation_id": "conv-a", "request": 1, "side": "request",
                "provider": "anthropic", "model": "claude-sonnet-4-6", "bytes_out": 4_200,
            ])),
            PresentedRecordLine(line(2, at: 12, kind: "model_call", fields: [
                "conversation_id": "conv-a", "request": 1, "side": "reply",
                "status": 200, "tokens_in": 12_000, "tokens_out": 800, "ms": 3_200,
            ])),
            PresentedRecordLine(line(3, at: 13, kind: "tool_call", fields: [
                "conversation_id": "conv-a", "request": 1, "side": "request",
                "tool": "edit", "path": "src/main.rs",
            ])),
            PresentedRecordLine(line(4, at: 14, kind: "tool_call", fields: [
                "conversation_id": "conv-a", "request": 1, "side": "reply",
                "tool": "edit", "path": "src/main.rs", "exit": 0, "ms": 90,
            ])),
            PresentedRecordLine(line(5, at: 20, kind: "model_call", fields: [
                "conversation_id": "conv-a", "request": 2, "side": "request",
                "provider": "anthropic", "model": "claude-sonnet-4-6",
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
