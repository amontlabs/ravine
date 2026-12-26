import Foundation
@testable import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// Moving through the Record lens: a jump lands on the line asked for or on none, a step on a
/// line, and a header says what lies under it.
@Suite struct RecorderNavigationTests {
    static func line(
        _ seq: UInt64,
        computer: UInt64 = 1,
        kind: String = "host_reached",
        _ fields: [String: JSONValue] = ["host": .string("a.example")]
    ) -> RecordLine {
        WorkspaceTestWire.recordLine(
            seq: seq, eventSeq: seq, computer: computer, timeNs: Int64(seq) * 1_000_000_000,
            kind: kind, fields: fields, outside: "boundary")
    }

    static func model(_ lines: [RecordLine], only kinds: Set<RecordKindFilter>? = nil) async throws -> RecorderModel {
        let key = RecorderKey(
            count: lines.count, firstSeq: lines.first?.seq, lastSeq: lines.last?.seq, shown: lines.count,
            versions: [1], window: .live, pill: .all, search: "", allowedKinds: kinds)
        return try #require(await RecorderModel.build(lines: lines, key: key, version: 1))
    }

    // MARK: Jumps

    /// #3 is hidden by the filter and lies between lines folded as one: it is not among them.
    @Test func aHiddenLineIsNotFoundInARunAroundIt() async throws {
        let lines = [
            Self.line(1), Self.line(2),
            Self.line(3, kind: "file_change", ["op": .string("write"), "path": .string("a")]),
            Self.line(4),
        ]
        let model = try await Self.model(lines, only: [.hostReached])
        #expect(model.entries.count == 1)
        let wanted = RecorderModel.wanted(3, of: nil, own: 1, in: lines)
        #expect(wanted == RecordLineID(scope: .computer(1), seq: 3))
        #expect(model.entryIndex(for: wanted) == nil)
    }

    /// A line of this computer hidden by the filter is not the line of the same number of the
    /// computer it was forked from.
    @Test func aHiddenLineIsNotTheOneOfAnotherComputer() async throws {
        let lines = [
            Self.line(2, computer: 9), Self.line(1),
            Self.line(2, kind: "file_change", ["op": .string("write"), "path": .string("a")]),
        ]
        let model = try await Self.model(lines, only: [.hostReached])
        #expect(model.entryIndex(for: RecorderModel.wanted(2, of: nil, own: 1, in: lines)) == nil)
    }

    /// Two computers of one receipt number their lines alike: a jump from a line of the other lens
    /// says whose, and one that does not goes to the computer it was forked from only when this one
    /// has no such line.
    @Test func aJumpGoesToTheComputerItNames() {
        let lines = [Self.line(2, computer: 9), Self.line(3, computer: 9), Self.line(1), Self.line(2)]
        #expect(RecorderModel.wanted(2, of: 9, own: 1, in: lines) == RecordLineID(scope: .computer(9), seq: 2))
        #expect(RecorderModel.wanted(2, of: nil, own: 1, in: lines) == RecordLineID(scope: .computer(1), seq: 2))
        #expect(RecorderModel.wanted(3, of: nil, own: 1, in: lines) == RecordLineID(scope: .computer(9), seq: 3))
        #expect(RecorderModel.wanted(8, of: nil, own: 1, in: lines) == RecordLineID(scope: .computer(1), seq: 8))
    }

    /// A line older than those the app holds is not in the list: the jump goes to the oldest there is, and
    /// only when lines were let go.
    @Test func aJumpToALineLetGoGoesToTheOldestHeld() {
        let lines = [Self.line(5, computer: 9), Self.line(500), Self.line(501)]
        func held(_ seq: UInt64, of computer: UInt64 = 1, isCut: Bool = true, unreadable: [PresentedUnreadableLine] = []) -> UInt64 {
            RecorderModel.oldestHeld(
                RecordLineID(scope: .computer(computer), seq: seq), in: lines, unreadable: unreadable, isCut: isCut).seq
        }
        #expect(held(412) == 500 && held(501) == 501 && held(900) == 900)
        #expect(RecorderModel.oldestHeld(
            RecordLineID(scope: .computer(1), seq: 412), in: [Self.line(3)] + lines, unreadable: [], isCut: true).seq == 500,
            "a fact older than the lines let go is held")
        #expect(held(2, of: 9) == 5 && held(2, of: 7) == 2, "each computer numbers its own")
        #expect(held(412, isCut: false) == 412)
        let badRow = PresenterRecordRow(PresenterTestWire.unreadableRow(seq: 499, computer: 1, reason: "cut", text: "{", raw: "{"))!
        guard case .unreadable(let unreadableLine) = badRow.entry else { fatalError() }
        let bad = PresentedUnreadableLine(unreadableLine, scope: .computer(1))
        #expect(held(499, unreadable: [bad]) == 499, "held, and shown apart")
    }

    /// The spine draws activity whose lines were let go: a click on it opens the oldest line held.
    @Test func aClickOnActivityLetGoOpensTheOldestLineHeld() {
        let lines = [Self.line(500), Self.line(501)]
        func opened(_ seconds: Int64, isCut: Bool = true) -> UInt64? {
            SpineBench.oldestHeld(after: seconds * 1_000_000_000, in: lines, isCut: isCut)?.seq
        }
        #expect(opened(10) == 500 && opened(499) == 500)
        #expect(opened(500) == nil && opened(900) == nil, "the nearest line is held")
        #expect(opened(10, isCut: false) == nil && SpineBench.oldestHeld(after: 1, in: [], isCut: true) == nil)
    }

    // MARK: Steps

    /// Return in the filter field goes to the list: its newest line when none is selected.
    @MainActor @Test func goingToTheListSelectsItsNewestLine() async throws {
        let model = try await Self.model([Self.line(1), Self.line(2, ["host": .string("b.example")])])
        let table = RowTable(label: "Record"), hosted = HostedView(table, width: 600, height: 200)
        defer { hosted.close() }
        table.show(RecordPage(model, RecordDamage(), 0))
        hosted.draw()
        let newest = RowID(RecordLineID(scope: .computer(1), seq: 2)), older = RowID(RecordLineID(scope: .computer(1), seq: 1))
        table.move(.newest)
        #expect(table.selection == newest)
        table.move(.down)
        #expect(table.selection == older)
        table.move(.down)
        #expect(table.selection == older, "there is none under it")
        table.select(nil)
        table.move(.down)
        #expect(table.selection == newest, "a step with none selected starts at the first row in view")
        table.show(RecordPage(try await Self.model([]), RecordDamage(), 1))
        table.move(.newest)
        #expect(table.selection == nil)
    }

    // MARK: Ports

    /// A line that closes a port holds the number of its row: the port is that of the line that
    /// opened it, when the app holds it, in the span shown or before it.
    @Test func aClosedPortSaysItsNumber() async throws {
        func event(_ seq: UInt64, _ kind: String, _ fields: [String: JSONValue], computer: UInt64 = 1) -> RecordLine {
            WorkspaceTestWire.recordLine(
                seq: seq, eventSeq: seq, computer: computer, timeNs: Int64(seq) * 1_000_000_000,
                kind: kind, fields: fields.merging(["computer_id": .uint(computer)]) { _, new in new })
        }
        func opening(_ seq: UInt64, _ id: UInt64, port: Int, kind: String = "forward", computer: UInt64 = 1) -> RecordLine {
            event(seq, "port_opening", [
                "id": .uint(id), "guest_port": .int(Int64(port)), "host_port": .int(Int64(port)),
                "port_kind": .string(kind), "state": .string("opening"),
            ], computer: computer)
        }
        let lines = [
            opening(1, 4, port: 3000),
            event(2, "port_state", ["port": .int(4), "state": .string("open")]),
            event(3, "port_closed", ["port": .int(4)]),
            opening(4, 5, port: 0, kind: "preview"),
            event(5, "port_closed", ["port": .int(5)]),
        ]
        func words(_ shown: [RecordLine], held: [RecordLine]) async throws -> [String] {
            let key = RecorderKey(
                count: shown.count, firstSeq: shown.first?.seq, lastSeq: shown.last?.seq, shown: shown.count,
                versions: [1], window: .live, pill: .all, search: "")
            return try #require(await RecorderModel.build(lines: shown, key: key, version: 1, held: [held])).rows.map(\.plainText)
        }
        #expect(try await words(lines, held: lines) == [
            "Opening port 3000 · forward · #4", "Port 3000 is open", "Closed port 3000", "Opening the preview · #5", "Closed the preview",
        ])
        #expect(try await words([lines[2]], held: lines) == ["Closed port 3000"], "opened before the span shown")
        #expect(try await words([lines[1], lines[2]], held: [lines[1], lines[2]]) == ["The port opened as #4 is open", "Closed the port opened as #4"])
        #expect(try await words([lines[2]], held: [opening(1, 4, port: 8080, computer: 2)]) == ["Closed the port opened as #4"], "another computer's")
    }

    // MARK: Answers

    /// A Deny the engine puts in a line whose yes was kept takes the yes back, and says so.
    @Test func aDenyThatTakesBackAYesSaysSo() async throws {
        func ask(_ seq: UInt64, _ status: String, _ answer: String? = nil, line: Int = 1) -> RecordLine {
            var fields: [String: JSONValue] = [
                "computer_id": .int(1),
                "fingerprint": .string(String(repeating: "a", count: 64)),
                "line": .int(Int64(line)),
                "host": .string("api.example.com"),
                "port": .int(443),
                "method": .string("GET"),
                "path": .string("/"),
                "rule_version": .int(1),
                "status": .string(status),
                "copies": .int(1),
                "revision": .int(1),
                "rule": .string(""),
                "tool": .string(""),
                "service": .int(0),
            ]
            if let answer { fields["answer"] = .string(answer) }
            return WorkspaceTestWire.recordLine(
                seq: seq, eventSeq: seq, computer: 1, timeNs: Int64(seq) * 1_000_000_000, kind: "ask_line", fields: fields)
        }
        let taken = "Took back Allow once for a request to api.example.com", denied = "Deny for a request to api.example.com"
        #expect(try await Self.model([ask(1, "held"), ask(2, "answered", "allow_once"), ask(3, "answered", "deny")]).rows.last?.plainText == taken)
        #expect(try await Self.model([ask(1, "held"), ask(2, "answered", "deny")]).rows.last?.plainText == denied)
        #expect(try await Self.model([
            ask(1, "answered", "allow_once"), ask(2, "held"), ask(3, "answered", "deny"), ask(4, "answered", "allow_once"), ask(5, "answered", "deny", line: 2),
        ]).rows.filter { $0.plainText == denied }.map(\.line.seq) == [3, 5])
    }

    // MARK: The filter

    /// The filter finds a name as a person types it, though its row shows what cannot be seen in it.
    /// The engine stores such a character escaped, so the stored line does not have it either.
    @Test(arguments: ["نمی\u{200C}دانم.txt", "ශ්\u{200D}රී.txt", "👨\u{200D}👩\u{200D}👧.png", "❤\u{FE0F}.txt", "שלום.txt"])
    func theFilterFindsANameAsItIsTyped(_ name: String) async throws {
        let stored = ShownText.json(#"{"op":"write","path":"\#(name)","size":1}"#).dropFirst()
        let raw = #"{"v":1,"seq":1,"prev":"\#(String(repeating: "0", count: 64))","time":"2026-12-22T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","# + stored
        let lines = [try RecordLine.decode(line: raw)]
        #expect(lines[0].fields["path"]?.stringValue == name)
        for query in [name, "write \(name)", ShownText.escaped(name)] {
            let key = RecorderKey(
                count: 1, firstSeq: 1, lastSeq: 1, shown: 1, versions: [1], window: .live, pill: .all, search: query)
            #expect(try #require(await RecorderModel.build(lines: lines, key: key, version: 1)).rows.count == 1, "\(query)")
        }
        let report = WorkspaceTestWire.recordLine(
            seq: 1, eventSeq: 1, computer: 1, timeNs: 1, kind: "odd", is: .report,
            fields: ["what": .string(name)], outside: "agent")
        #expect(RecorderModel.DisplayRow(PresentedRecordLine(report)).phrase.typed == "odd  what=\(name) unverified report")
    }

    /// Every lens finds a name as it is and as its row shows it: a mark that turns text around cannot
    /// be typed, and is what the row is there to show.
    @MainActor
    @Test func everyFilterFindsANameAsItsRowShowsIt() {
        let name = "a\u{202E}b", shown = #"A\u{202e}b"#
        #expect(RecordPhrase.finds(name, inName: name) && RecordPhrase.finds(shown, inName: name))
        #expect(!RecordPhrase.finds("ab", inName: name) && !RecordPhrase.finds(shown, inName: "ab"))
        // Backslashes the name really has are found as they are.
        #expect(RecordPhrase.finds(shown, inName: #"a\u{202e}b"#))
        let hosts = NetworkHostTally.of([
            Self.line(1, ["host": .string(name), "id": .int(1), "way": .string("ended")]),
            Self.line(2, ["host": .string("ab"), "id": .int(2), "way": .string("ended")]),
        ])
        let calls = TrafficConversation.build([
            Self.line(1, kind: "model_call", ["id": .int(7), "request": .int(1), "side": .string("request"), "fact": .string("model_asked=\(name)")]),
            Self.line(2, kind: "model_call", ["id": .int(8), "request": .int(1), "side": .string("request"), "fact": .string("model_asked=ab")]),
        ])
        for query in [name, shown] {
            #expect(NetworkHostTally.filter(hosts, query: query).map(\.host) == [name])
            #expect(TrafficConversation.filter(calls, query: query).flatMap(\.requests).map(\.modelAsked) == [name])
        }
    }

    // MARK: Runs

    /// The boundary writes no bytes when a connection begins: a run of those has none to add up.
    @Test func aRunWithoutBytesSaysNone() async throws {
        let model = try await Self.model((1...3).map {
            Self.line(UInt64($0), ["host": .string("a.example"), "id": .int(Int64($0)), "way": .string("ended")])
        })
        guard case .folded(let run)? = model.entries.first else {
            Issue.record("not folded")
            return
        }
        #expect(run.aggregatedMetric == "")
    }

    // MARK: Headers

    static func headers(
        _ cut: [PresenterReceiptSegment],
        checkpoints: [UInt64: [UInt64: UInt64]],
        forkedAt: [UInt64: UInt64] = [:]
    ) -> [RecorderSegmentMeta] {
        RecorderSegmentMeta.of(cut, name: { "c\($0)" }, checkpoint: { checkpoints[$0]?[$1] }, forkedAt: { forkedAt[$0] })
    }

    /// A restore cuts the way through one computer in two stretches: they are one computer under
    /// one header, never forked to itself.
    @Test func stretchesOfOneComputerShareAHeader() {
        // Computer 2, forked at #2 of computer 1: #4 at line 5, a restore to #4 at line 9, #6 at line 12.
        let cut: [PresenterReceiptSegment] = [
            .init(computer: 1, name: "c1", after: 3, through: 6, isCut: false),
            .init(computer: 2, name: "c2", after: 0, through: 5, isCut: false, forkedAt: 2),
            .init(computer: 2, name: "c2", after: 8, through: 12, isCut: false, forkedAt: 2),
        ]
        let headers = Self.headers(cut, checkpoints: [1: [3: 1, 6: 2], 2: [5: 4, 9: 4, 12: 6]], forkedAt: [2: 2])
        #expect(headers.map(\.computerName) == ["c1", "c2"])
        #expect(headers.map(\.spanDetail) == ["after #1 → #2 · forked to c2", "from fork at #2 → #6"])
    }

    /// The line of the checkpoint a receipt begins at can be older than those held: it is named all the same.
    @Test func aReceiptCutShortNamesWhereItBegins() {
        let cut: [PresenterReceiptSegment] = [
            .init(computer: 1, name: "c1", after: 0, through: 499, isCut: true),
            .init(computer: 1, name: "c1", after: 610, through: 700, isCut: false),
            .init(computer: 2, name: "c2", after: 0, through: 5, isCut: false, forkedAt: 4),
        ]
        func details(from: UInt64?) -> [String] {
            RecorderSegmentMeta.of(
                cut, from: from, name: { "c\($0)" },
                checkpoint: { [1: [700: 4], 2: [5: 9]][$0]?[$1] },
                forkedAt: { [2: 4][$0] }
            ).map(\.spanDetail)
        }
        #expect(details(from: 1) == ["after #1 → #4 · forked to c2", "from fork at #4 → #9"])
        #expect(details(from: nil).first == "from start → #4 · forked to c2")
    }

    /// A receipt that begins at a restore begins after the checkpoint restored.
    @Test func aStretchThatBeginsAtARestoreNamesItsCheckpoint() {
        let cut: [PresenterReceiptSegment] = [.init(computer: 1, name: "c1", after: 8, through: 12, isCut: false, forkedAt: 2)]
        #expect(Self.headers(cut, checkpoints: [1: [9: 4, 12: 6]], forkedAt: [1: 2]).map(\.spanDetail) == ["after #4 → #6"])
    }

    // MARK: Hosts

    /// A host that is down, a name that is nowhere and a program that left are no refusal: the
    /// computer neither reached the host nor was kept from it.
    @Test(arguments: ["host-out-of-reach", "no-default-route", "default-route-is-a-tunnel", "name-not-found", "closed-before-hello", "no-hello-in-time", "program-left"])
    func aConnectionThatFailedIsNotRefused(_ why: String) {
        func ended(_ seq: UInt64, _ why: String) -> RecordLine {
            Self.line(seq, [
                "id": .uint(seq), "host": .string("db.example.com"), "address": .string("203.0.113.9:443"),
                "way": .string("refused"), "why": .string(why), "denied": .bool(true),
            ])
        }
        let entry = NetworkHostTally.of([ended(1, why), ended(2, why), ended(3, "outbound-denied")]).first
        #expect(entry?.refused == 1 && entry?.reaches == 0 && entry?.lines.count == 3)
        #expect(RecorderModel.DisplayRow(PresentedRecordLine(ended(1, why))).plainText.hasPrefix("Did not reach db.example.com: "))
        #expect(RecorderModel.DisplayRow(PresentedRecordLine(ended(3, "outbound-denied"))).plainText == "db.example.com refused")
        #expect(ApertureKind(ended(1, why)) == nil && ApertureKind(ended(3, "outbound-denied")) == .denied)
        let seen = BoundarySeenHost.build(lists: nil, lines: [ended(1, why)], allowed: [])
        #expect(seen.allSatisfy { !$0.summary.contains("refused") && !$0.summary.contains("reached") })
    }

    /// A line that says how a connection ended, and not that it was denied, still tells a refusal.
    @Test func aConnectionThatEndedRefusedIsRefusedWithoutTheWordDenied() {
        func ended(_ why: String) -> RecordLine {
            Self.line(1, [
                "id": .int(1), "host": .string("db.example.com"), "address": .string("203.0.113.9:443"),
                "way": .string("refused"), "why": .string(why),
            ])
        }
        #expect(ended("denied-by-rule").hostOutcome == .refused)
        #expect(ended("name-not-found").hostOutcome == .failed(why: "name-not-found"))
        #expect(NetworkHostTally.of([ended("denied-by-rule")]).first?.reaches == 0)
    }

    /// A host reached and then refused is said to have been both.
    @Test func aHostReachedAndRefusedSaysBoth() {
        let reached = (1...12).map { Self.line(UInt64($0), ["id": .int(Int64($0)), "host": .string("paste.example"), "way": .string("ended")]) }
        let refused = Self.line(13, [
            "id": .int(13), "host": .string("paste.example"), "way": .string("refused"),
            "why": .string("outbound-denied"), "denied": .bool(true),
        ])
        func summary(_ lines: [RecordLine]) -> [String] { BoundarySeenHost.build(lists: nil, lines: lines, allowed: []).map(\.summary) }
        #expect(summary(reached + [refused]) == ["reached 12× · refused 1×"])
        #expect(summary(reached) == ["reached 12×"] && summary([refused]) == ["refused 1×"])
    }

    /// A connection Ravine reads has two lines, which do not both say that a host was reached.
    @Test func theTwoLinesOfAConnectionAreToldApart() {
        func line(_ fields: [String: JSONValue]) -> String {
            NetworkHostTally.word(Self.line(1, fields.merging(["host": .string("a.example"), "id": .int(1)]) { a, _ in a }))
        }
        #expect(line(["way": .string("ended")]) == "reached" && line(["way": .string("closed"), "bytes_out": .int(1), "bytes_in": .int(1)]) == "ended")
        #expect(line(["way": .string("passed"), "bytes_out": .int(1), "bytes_in": .int(1)]) == "reached" && line([:]) == "reached")
        #expect(line(["way": .string("refused"), "why": .string("outbound-denied"), "denied": .bool(true)]) == "refused")
    }

    /// The bytes of a connection Ravine reads are told when it ends: until then they are not zero.
    @Test func theBytesOfAnOpenConnectionAreNotSaidToBeNone() throws {
        func opened(_ seq: UInt64, _ id: Int) -> RecordLine {
            Self.line(seq, ["id": .int(Int64(id)), "host": .string("api.example.com"), "way": .string("ended")])
        }
        func closed(_ seq: UInt64, _ id: Int) -> RecordLine {
            Self.line(seq, [
                "id": .int(Int64(id)), "host": .string("api.example.com"), "way": .string("closed"),
                "bytes_out": .int(10_000), "bytes_in": .int(20_000),
            ])
        }
        func columns(_ lines: [RecordLine]) throws -> [String] {
            let columns = NetworkColumns(
                try #require(NetworkHostTally.of(lines).first),
                whole: SpanWholeness(gapCount: 0, isCut: false, unreadableCount: 0, receiptLeftOut: nil))
            return [columns.reaches, columns.bytesOut, columns.bytesIn]
        }
        #expect(try columns([opened(1, 1)]) == ["1", "—", "—"])
        #expect(try columns([opened(1, 1), closed(2, 1)]) == ["1", "10 KB", "20 KB"])
        #expect(try columns([opened(1, 1), closed(2, 1), opened(3, 2)]) == ["2", "≥10 KB", "≥20 KB"])
    }

    /// Two computers of one receipt number their connections alike, and so do two runs of one: each is a
    /// connection of its own.
    @Test func connectionsOfOneNumberAreToldApart() throws {
        func line(_ seq: UInt64, _ way: String, computer: UInt64 = 1) -> RecordLine {
            var fields: [String: JSONValue] = ["id": .int(7), "host": .string("api.example.com"), "way": .string(way)]
            if way == "closed" { fields.merge(["bytes_out": .int(1_000), "bytes_in": .int(2_000)]) { a, _ in a } }
            return Self.line(seq, computer: computer, fields)
        }
        // Computer 9's goes on; computer 1's began before the span.
        let across = try #require(NetworkHostTally.of([line(1, "ended", computer: 9), line(2, "closed")]).first)
        #expect(across.reaches == 2 && across.uncounted == 1)
        // The first run ended with its helper.
        let runs = try #require(NetworkHostTally.of([line(1, "ended"), line(2, "ended"), line(3, "closed")]).first)
        #expect(runs.reaches == 2 && runs.uncounted == 1 && runs.bytesOut == 1_000)
    }

    /// A connection refused before its host is known has only an address: it is named by it.
    @Test func aConnectionWithoutAHostIsNamedByItsAddress() {
        let entries = NetworkHostTally.of([
            Self.line(1, [
                "id": .int(1), "host": .string(""), "address": .string("10.0.0.5:22"),
                "way": .string("refused"), "why": .string("destination-is-a-private-address"), "denied": .bool(true),
            ]),
        ])
        #expect(entries.map(\.host) == ["10.0.0.5:22"])
        #expect(entries.first?.refused == 1)
        let line = PresentedRecordLine(Self.line(1, [
            "id": .int(1), "host": .string(""), "address": .string("10.0.0.5:22"),
            "way": .string("refused"), "why": .string("no-route"), "denied": .bool(true),
        ]))
        #expect(RecorderModel.DisplayRow(line).plainText.contains("10.0.0.5:22"))
    }
}
