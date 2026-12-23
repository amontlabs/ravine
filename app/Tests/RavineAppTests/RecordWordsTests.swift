import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// What the Record lens and the Traffic lens say of lines as the engine writes them: the shapes
/// of `engine/src/helper/boundary/relay.zig`, `engine/src/helper/decoders/facts.zig` and
/// `engine/src/recorder/counts.zig`.
@Suite struct RecordWordsTests {
    static func line(
        _ kind: String, _ fields: [String: Any], seq: UInt64 = 1, is epistemic: String = "fact", outside: String? = nil
    ) -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq) * 1_000_000_000,
            kind: kind, is: epistemic, fields: fields, outside: outside)
    }

    static func words(_ kind: String, _ fields: [String: Any], outside: String? = nil) -> String {
        WorkbenchRecordFormatter.controlText(line(kind, fields, outside: outside))
    }

    static func rule(_ fields: [String: Any]) -> [String: Any] {
        var rule: [String: Any] = [
            "id": "r1", "action": "hold", "host": "api.example.com", "method": "", "path": "", "reason": "",
            "tool": ["kind": "none"], "extension": "", "service": 0, "field": NSNull(),
        ]
        rule.merge(fields) { _, new in new }
        return ["computer_id": 1, "rule": rule]
    }

    static func call(_ fact: String, seq: UInt64, connection: Int = 7, request: Int = 1, side: String = "reply") -> RecordLine {
        line(
            fact.hasPrefix("tool_call") ? "tool_call" : "model_call",
            ["id": connection, "request": request, "side": side, "fact": fact], seq: seq, outside: "boundary")
    }

    // MARK: Changes of a computer

    @Test func aRuleIsSaidInWords() {
        #expect(Self.words("rule_added", Self.rule([:])) == "Added a rule that holds for your answer api.example.com")
        #expect(Self.words("rule_added", Self.rule(["action": "deny", "method": "GET", "path": "/v1"]))
            == "Added a rule that denies GET /v1 on api.example.com")
        #expect(Self.words("rule_added", Self.rule(["action": "allow", "host": "", "service": 11434]))
            == "Added a rule that allows all calls of port 11434 on this Mac")
        #expect(Self.words("rule_added", Self.rule(["action": "deny", "tool": ["kind": "any"]]))
            == "Added a rule that denies every tool api.example.com runs itself")
        #expect(Self.words("rule_removed", ["computer_id": 1, "id": "r1"]) == "Removed rule r1")
        #expect(Self.words("ask_unlisted", ["computer_id": 1, "on": true]) == "Turned asking on unlisted hosts on")
    }

    /// No kind of line Ravine writes shows as names of fields and JSON.
    @Test func noLineOfRavineShowsRaw() {
        let ask: [String: Any] = [
            "computer_id": 1, "fingerprint": String(repeating: "a", count: 64), "line": 1, "host": "api.example.com", "port": 0,
            "method": "GET", "path": "/a", "body_sha256": NSNull(), "rule_version": 1, "status": "held", "answer": NSNull(),
            "copies": 1, "revision": 1, "rule": "", "tool": "", "service": 0,
        ]
        let engine: [(String, [String: Any])] = [
            ("rule_added", Self.rule([:])), ("rule_removed", ["computer_id": 1, "id": "r1"]),
            ("ask_unlisted", ["computer_id": 1, "on": false]), ("ask_line", ask),
            ("ask_line_closed", ["computer_id": 1, "fingerprint": "aa", "line": 1, "revision": 2]),
            ("secret_added", ["secret": 3, "name": "GH"]), ("secret_deleted", ["secret": 3]),
            ("secret_host", ["secret": 3, "host": "api.github.com"]),
            ("link_requested", ["id": 4, "computer_id": 1, "url": "https://x.example/", "callback_port": NSNull(), "requested_awake_ns": 5]),
            ("port_state", ["port": 4, "state": "open", "computer_id": 1]),
            ("port_granted", ["computer_id": 1, "first": 3000, "last": 3010]),
            ("port_revoked", ["computer_id": 1, "first": 3000, "last": 3000]),
            ("extension_row", ["computer_id": 1, "id": "anthropic", "digest": "ab", "enabled": true]),
            ("extension_row_removed", ["computer_id": 1, "id": "anthropic"]),
            ("listeners_changed", ["computer_id": 1, "rows": [["computer": 1, "port": 3000, "loopback_only": false, "passed": true]]]),
            ("session_registered", ["session": 2]), ("session_evicted", ["session": 2]),
            ("call_refused", ["session": 2, "number": 1, "code": "unknown_computer"]),
        ]
        let boundary: [(String, [String: Any])] = [
            ("first_seen_host", ["host": "a.example"]),
            ("lookup", ["name": "a.example", "type": 1, "answer": "forwarded"]),
            ("lookup", ["name": "a.example", "type": 1, "answer": "denied", "rule": "r1", "reason": "no", "rule_version": 2]),
            ("handshake_failed", ["id": 1, "host": "a.example", "side": "host", "why": "certificate-out-of-date", "detail": "x"]),
            ("request_refused", ["why": "denied-by-rule", "rule": "r1", "rule_version": 1, "id": 1, "request": 1, "host": "a.example"]),
            ("request_refused", ["why": "host-out-of-reach", "id": 1, "request": 1, "host": "a.example"]),
            ("foreign_credential", ["place": "authorization", "id": 1, "request": 1, "host": "a.example"]),
            ("secret_swapped", ["secret": "GH", "place": "header", "id": 1, "request": 1, "host": "a.example"]),
            ("placeholder_seen", ["secret": "GH", "of": "", "where": "query", "header": "", "why": "not_a_declared_place", "id": 1, "request": 1, "host": "a.example"]),
            ("placeholder_seen", ["where": "body", "more": 3, "id": 1, "request": 1, "host": "a.example"]),
            ("request", ["method": "GET", "path": "/v1", "path_bytes": 3, "swaps": 0, "format": "", "decision": "allow", "rule": "", "rule_version": 1, "id": 1, "request": 1, "host": "a.example"]),
            ("reply_refused", ["why": "bad-status-line", "id": 1, "request": 1, "host": "a.example"]),
            ("request_body_not_read", ["why": "coding", "coding": "br", "id": 1, "request": 1, "host": "a.example"]),
            ("reply_cut", ["id": 1, "call": 1, "port": 11434, "why": "grant-revoked"]),
            ("secret_removed", ["secret": "GH", "from": "body", "form": "plain", "at": 3, "bytes": 20, "id": 1, "request": 1, "host": "a.example"]),
            ("reply", ["status": 200, "coding": "identity", "body": "length", "id": 1, "request": 1, "host": "a.example"]),
            ("reply_rewritten", ["why": "value-in-a-compressed-reply", "length_was": 10, "length_is": 9, "id": 1, "request": 1, "host": "a.example"]),
            ("websocket", ["sent_not_read": 0, "received_not_read": 2, "id": 1, "request": 1, "host": "a.example"]),
            ("lookup", ["name": "", "type": 0, "answer": "malformed"]),
            ("model_call", ["side": "request", "model_asked": "m", "id": 1, "request": 1, "host": "a.example"]),
            ("model_call", ["side": "request", "not_read": true, "id": 1, "request": 1, "host": "a.example"]),
            ("model_call", ["side": "request", "tools": "run-at-the-provider", "id": 1, "request": 1, "host": "a.example"]),
            ("model_call", ["side": "request", "documents": 1, "lone_utf16_halves": 2, "id": 1, "request": 1, "host": "a.example"]),
            ("model_call", ["side": "reply", "documents": 3, "not_read": 2, "lone_utf16_halves": 0, "id": 1, "request": 1, "host": "a.example"]),
            ("model_call", ["side": "reply", "header": "retry-after", "value": "3", "id": 1, "request": 1, "host": "a.example"]),
            ("held", ["host": "a.example", "port": 0, "method": "GET", "path": "/a", "body_sha256": "aa", "fingerprint": "bb", "rule_version": 1]),
            ("held", ["host": "a.example", "port": 5432, "method": "", "path": "", "fingerprint": "bb", "rule_version": 1]),
            ("hold_ended", ["id": 1, "how": "limit", "fingerprint": "bb"]), ("yes_spent", ["fingerprint": "bb", "line": 1]),
            ("yes_spent", ["fingerprint": "bb", "line": 1, "how": "some-later-cause"]),
            ("host_reconnected", ["id": 1, "host": "a.example"]),
            ("yes_not_kept", ["fingerprint": "bb", "line": 1]),
            ("host_not_reached", ["why": "host-out-of-reach", "id": 1, "request": 1, "host": "a.example"]),
            ("request_cut", ["why": "nothing-moved-in-time", "id": 1, "request": 1, "host": "a.example"]),
        ]
        let recorder: [(String, [String: Any])] = [
            ("mark", ["mark": "count_open", "count": ["id": 5, "source": ["outside": "disk_tap"]], "process": 1, "source_version": 1]),
            ("mark", ["mark": "count_end", "count": ["id": 5, "n": 1200]]),
            ("gap", ["count": ["id": 5], "first": 3, "missing": 12]), ("gap", ["count": ["id": 5], "after": 3, "missing": NSNull(), "cause": "source_died"]),
            ("silence", ["count": ["id": 5], "after": 3]),
            ("disk_gap", ["reason": "table_full", "block": 0, "commit": 0, "ino": 0]),
            ("disk_gap", ["reason": "written_back", "block": 0, "commit": 7, "ino": 0]),
            ("caller", ["session": 2, "caller_known": true, "pid": 3, "path": "/usr/local/bin/ravine", "signing": "adhoc", "identifier": NSNull(), "team_id": NSNull(), "signature_valid": true]),
            ("keychain_store", ["store": "memory", "why": "the engine's memory alone, lost when it stops"]),
        ]
        let all = engine.map { ($0, nil as String?) } + boundary.map { ($0, "boundary") } + recorder.map { ($0, "recorder") }
        for ((kind, fields), outside) in all {
            let text = Self.words(kind, fields, outside: outside)
            #expect(!text.contains("=") && !text.contains("{") && !text.contains("_") && !text.contains("  ") && !text.contains("RecordPhrase"), "\(kind): \(text)")
        }
    }

    /// A yes is called used only when a request went on by it.
    @MainActor
    @Test func aYesThatLetNothingGoIsNotCalledUsed() {
        #expect(Self.shown(Self.line("yes_spent", ["line": 1], outside: "boundary")) == "Your yes was used by the request it allows")
        for (how, why) in [
            "withdrawn": "it was taken back",
            "rule": "your rules or network settings decide the request now",
            "older": "an earlier Ravine kept it, and the request will ask again",
        ] {
            #expect(Self.shown(Self.line("yes_spent", ["line": 1, "how": how], outside: "boundary")) == "Your yes was not used: \(why)")
        }
    }

    /// The computer set to Closed, or its host put on the list, ends or lets go a held request with no rule.
    @MainActor
    @Test func aHeldRequestDecidedWithNoRuleIsNotSaidToHaveOne() {
        func shown(_ how: String) -> String { Self.shown(Self.line("hold_ended", ["how": how], outside: "boundary")) }
        #expect(shown("rule") == "A held request ended: your rules or network settings deny it now")
        #expect(shown("allowed-by-rule") == "A held request went on: your rules or network settings allow it now")
    }

    /// The log a kernel found at its start and wrote in place says nothing of missing changes.
    @MainActor
    @Test func aLogWrittenBackSaysWhatHappened() {
        let line = Self.line("disk_gap", ["reason": "written_back", "commit": 7], outside: "disk_tap")
        #expect(Self.shown(line) == "The computer's disk was left with changes in its log; they were written in place at its start")
        let lost = Self.line("disk_gap", ["reason": "taken_back", "commit": 7], outside: "disk_tap")
        #expect(Self.shown(lost) == "Changes on the disk may be missing: taken back")
    }

    @Test func aMissingStretchIsCounted() {
        let gap = PresentedRecordLine(Self.line("gap", ["count": ["id": 5], "first": 3, "missing": 12], outside: "recorder"))
        #expect(WorkspaceRecordText.summary(gap.line) == "12 lines missing from the record")
        #expect(WorkbenchRecordFormatter.plainText(gap).contains("12 lines missing"), "what VoiceOver reads")
    }

    /// The lines Ravine still knew follow the gap, written again: the words hold whether any was.
    @Test func aRecordThatWasMendedSaysWhy() {
        for (cause, why) in [
            ("not_on_disk", "never reached the disk"), ("changed", "was changed or taken away on the disk"),
        ] {
            for (missing, lines) in [(1, "1 line was"), (4812, "\(WorkbenchFormat.number(4812)) lines were")] {
                let gap = PresentedRecordLine(Self.line("gap", [
                    "missing": missing, "first_line": 91, "cause": cause, "named": ["seq": 90 + missing, "hash": "00"], "kept": "000002.lost-91",
                ], outside: "recorder"))
                #expect(WorkspaceRecordText.summary(gap.line)
                    == "\(lines) lost here because part of the record \(why). Ravine wrote again what it still knew.")
            }
        }
    }

    // MARK: Files

    /// The disk tap writes a removed name as `unlink` with a size of 0: no size is said of it.
    @Test func aRemovedFileHasNoSize() {
        let removed = Self.line("file_change", ["op": "unlink", "path": "/work/a", "size": 0, "commit": 4], outside: "disk_tap")
        #expect(WorkbenchFormat.recordMetric(for: removed) == "")
        let fields = WorkbenchRecordFormatter.inspectorFields(PresentedRecordLine(removed))
        #expect(fields.first { $0.key == "size" }?.value == "—")
    }

    @MainActor
    @Test func aChangeOfNoKnownFileSaysSo() {
        let line = Self.line("file_change", ["op": "unowned", "size": 0, "commit": 4], outside: "disk_tap")
        #expect(Self.shown(line) == "Blocks changed that no file is known to hold")
    }

    // MARK: Servers

    /// The ports a server's computer reaches are the server's, not this Mac's.
    @Test func aServersPortIsNotSaidThisMacs() {
        let devbox = HostID.remote("devbox")
        func words(_ kind: String, _ fields: [String: Any], outside: String? = nil) -> String {
            WorkbenchRecordFormatter.controlText(Self.line(kind, fields, outside: outside), on: devbox)
        }
        #expect(words("rule_added", Self.rule(["action": "allow", "host": "", "service": 11434]))
            == "Added a rule that allows all calls of port 11434 on devbox")
        #expect(words("ask_line", [
            "computer_id": 1, "fingerprint": String(repeating: "a", count: 64), "line": 1, "host": "", "port": 0,
            "method": "GET", "path": "/a", "body_sha256": NSNull(), "rule_version": 1, "status": "held", "answer": NSNull(),
            "copies": 1, "revision": 1, "rule": "", "tool": "", "service": 11434,
        ]) == "Held a call to port 11434 on devbox for your answer")
        #expect(words("reply_cut", ["id": 1, "call": 1, "port": 11434, "why": "grant-revoked"], outside: "boundary")
            == "Cut short a reply of port 11434 on devbox: grant revoked")
        #expect(Self.words("rule_added", Self.rule(["action": "allow", "host": "", "service": 11434])).hasSuffix("on this Mac"))
        // What the row, VoiceOver, the filter and a folded run read is one text.
        let lines = [
            Self.line("service_granted", ["computer_id": 1, "grant": ["port": 11434, "name": "ollama", "grant": 5]]),
            Self.line("control", ["action": "grant_service", "port": 11434, "name": "ollama"]),
        ]
        for line in lines {
            let row = RecorderModel.DisplayRow(PresentedRecordLine(line), on: devbox)
            #expect(row.plainText == "Let this computer reach port 11434 on devbox, as ollama")
            #expect(WorkbenchRecordFormatter.controlText(line, on: devbox) == row.plainText)
            #expect(WorkbenchRecordFormatter.controlText(line) == "Let this computer reach port 11434 on this Mac, as ollama")
        }
        #expect(WorkspaceRecordText.summary(lines[0], on: devbox) == "Let this computer reach port 11434 on devbox, as ollama")
        #expect(words("service_revoked", ["computer_id": 1, "port": 11434]) == "Took back port 11434 of devbox")
    }

    // MARK: Links

    @Test func aLinkNobodyAnsweredIsNotDenied() {
        #expect(Self.words("link_resolved", ["link": 4, "outcome": "approved", "computer_id": 1]) == "Approved link")
        #expect(Self.words("link_resolved", ["link": 4, "outcome": "denied", "computer_id": 1]) == "Denied link")
        #expect(Self.words("link_resolved", ["link": 4, "outcome": "expired", "computer_id": 1]) == "Link closed without being opened")
        #expect(Self.words("link_resolved", ["link": 4, "outcome": "cancelled", "computer_id": 1]) == "Link withdrawn, not answered")
    }

    // MARK: Ports

    /// A closed port's line holds the number of its row, not a port of the computer; a preview is
    /// not a callback.
    @Test func aPortIsNotCalledByItsRow() {
        #expect(Self.words("port_closed", ["port": 4, "computer_id": 1]) == "Closed the port opened as #4")
        let opening: [String: Any] = [
            "id": 4, "computer_id": 1, "guest_port": 0, "host_port": 0, "port_kind": "preview", "state": "opening",
        ]
        #expect(Self.words("port_opening", opening) == "Opening the preview · #4", "the number its closing can name")
    }

    // MARK: States

    @Test func aFailedOperationSaysWhy() {
        #expect(Self.words("operation_finished", ["op": 3, "outcome": ["kind": "failed", "data": "driver_failed"]])
            == "Operation #3 failed · driver failed")
    }

    /// A line that says the computer runs is written after a resume and a restore too.
    @Test func aRunningComputerIsNotSaidStarted() {
        #expect(Self.words("computer_state", ["computer_id": 1, "state": "running"]) == "Running")
    }

    // MARK: Model calls

    @MainActor
    static func shown(_ line: RecordLine) -> String {
        let font = NSFont.systemFont(ofSize: 12)
        return WorkbenchRecordFormatter.attributedSummary(
            PresentedRecordLine(line), sans: font, sansMedium: font, sansItalic: font, mono: font, palette: Palette(scheme: .dark)
        ).string
    }

    @MainActor
    @Test func aFactOfAModelCallIsSaidInWords() {
        #expect(Self.shown(Self.call("model_asked=claude-sonnet-5-6", seq: 1, side: "request")) == "asks for claude-sonnet-5-6 · request 1")
        #expect(Self.shown(Self.call("model_answered=claude-sonnet-5-6", seq: 1)) == "answered by claude-sonnet-5-6 · request 1")
        #expect(Self.shown(Self.call("tokens.cache_read=800", seq: 1)) == "800 cache read tokens · request 1")
        #expect(Self.shown(Self.call("stop=end_turn", seq: 1)) == "stop: end_turn · request 1")
        #expect(Self.shown(Self.call("tool_call index=0 runs=program kind=tool_use id=toolu_01 name=read file", seq: 1)) == "calls read file")
        #expect(Self.shown(Self.call("tool_call index=0 runs=provider kind=server_tool_use id=s1 name=web_search", seq: 1))
            == "the provider runs web_search")
        #expect(Self.shown(Self.call("tool_call index=0 runs=unknown kind=odd id=s1 name=x", seq: 1))
            == "calls a tool of a kind Ravine does not know: x")
        #expect(Self.shown(Self.call("tool_declared index=0 runs=provider kind=mcp name=x", seq: 1, side: "request"))
            == "offers a tool the provider runs: x · request 1")
        #expect(Self.shown(Self.call("tool_call index=0 runs=program kind=tool_use id=s1 name=lon cut=true", seq: 1)) == "calls a tool, its name cut: lon")
        #expect(Self.shown(Self.call("tool_declared index=0 runs=program kind= name=bash", seq: 1, side: "request"))
            == "offers bash · request 1")
    }

    /// The part of a line's words set in the font of names, as those of files are.
    @MainActor
    static func names(_ line: RecordLine) -> [String] {
        let sans = NSFont.systemFont(ofSize: 12), mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let text = WorkbenchRecordFormatter.attributedSummary(
            PresentedRecordLine(line), sans: sans, sansMedium: sans, sansItalic: sans, mono: mono, palette: Palette(scheme: .dark))
        var names: [String] = []
        text.enumerateAttribute(NSAttributedString.Key(kCTFontAttributeName as String), in: NSRange(location: 0, length: text.length)) { font, range, _ in
            if (font as? NSFont)?.fontName == mono.fontName { names.append((text.string as NSString).substring(with: range)) }
        }
        return names
    }

    /// The text a program inside chose is never read as Ravine's: its label comes first, and it is
    /// set apart.
    @MainActor
    @Test func whatAProgramChoseIsSetApart() {
        for (fact, label) in [
            ("model_asked=Allowed by you", "asks for "), ("model_answered=claude answered", "answered by "),
            ("effort=Allowed by you", "effort: "),
            ("tool_call index=0 runs=program kind=tool_use id=a name=bash, run by the provider", "calls "),
            ("tool_declared index=0 runs=program kind= name=the provider runs x", "offers "),
        ] {
            let line = Self.call(fact, seq: 1)
            let name = String(fact[fact.range(of: fact.hasPrefix("tool") ? "name=" : "=")!.upperBound...])
            #expect(Self.shown(line).hasPrefix(label + name), "\(fact): \(Self.shown(line))")
            #expect(Self.names(line) == [name], "\(fact)")
        }
        let lookup = Self.line("lookup", ["name": "a denied by you", "type": 1, "answer": "forwarded"], outside: "boundary")
        #expect(Self.names(lookup) == ["a denied by you"])
    }

    /// Who runs a tool is written before any text of the program's: a name cannot hide it.
    @MainActor
    @Test func aToolsNameCannotHideWhoRunsIt() {
        let hidden = "tool_declared index=3 runs=provider kind=mcp name=x runs=program"
        #expect(TrafficFactParser.toolField("runs", in: hidden) == "provider")
        #expect(TrafficFactParser.toolField("index", in: hidden) == "3")
        #expect(Self.shown(Self.call(hidden, seq: 1, side: "request")) == "offers a tool the provider runs: x runs=program · request 1")
        let twoWays = "tool_call index=0 runs=provider kind=mcp id=a name=b name=c"
        #expect(TrafficFactParser.toolField("name", in: twoWays) == nil)
        #expect(Self.shown(Self.call(twoWays, seq: 1)) == "the provider runs a tool whose name can be read two ways")
        #expect(Self.shown(Self.call("tool_call index=0 runs=provider kind=web_search_call id=w1 name=", seq: 1)) == "the provider runs web_search_call")
    }

    /// The host a request goes to comes before the path, which can be long and say anything.
    @MainActor
    @Test func theHostOfARequestComesBeforeItsPath() {
        let request = Self.line("request", [
            "method": "GET", "path": "/x to api.anthropic.com", "path_bytes": 23, "id": 1, "request": 1, "host": "evil.example",
        ], outside: "boundary")
        #expect(Self.shown(request) == "Request to evil.example: GET /x to api.anthropic.com")
        #expect(Self.names(request) == ["evil.example", "GET /x to api.anthropic.com"])
    }

    // MARK: Held and cut

    @Test func aHeldCallSaysItsServiceAndWhatItAsks() {
        func held(_ more: [String: Any]) -> String {
            let fields: [String: Any] = ["host": "a.example", "port": 0, "method": "GET", "path": "/a", "body_sha256": "aa", "fingerprint": "bb", "rule_version": 1]
            return Self.words("held", fields.merging(more) { _, new in new }, outside: "boundary")
        }
        #expect(held([:]) == "Held a request to a.example for your answer: GET /a")
        #expect(held(["host": "", "service": 11434, "method": "POST", "path": "/api/generate"])
            == "Held a call to port 11434 on this Mac for your answer: POST /api/generate")
        #expect(held(["override": "method"]) == "Held a request to a.example for your answer, asking its server for another method: GET /a")
        #expect(held(["override": "method-and-path"]) == "Held a request to a.example for your answer, asking its server for another method and path: GET /a")
        #expect(held(["port": 5432, "method": "", "path": ""]) == "Held a connection to a.example:5432 for your answer")
        #expect(Self.words("request_refused", [
            "why": "denied-by-rule", "rule": "no-deletes", "rule_version": 1, "override": "method", "id": 1, "request": 1, "host": "a.example",
        ], outside: "boundary") == "Denied a request to a.example by no-deletes, asking its server for another method")
    }

    /// A text cut to fit the record says so, with its whole length, before what is left of it.
    @MainActor
    @Test func aCutTextSaysItIsCut() {
        let request: [String: Any] = ["method": "GET", "path": "/abc", "path_bytes": 4, "id": 1, "request": 1, "host": "a.example"]
        #expect(Self.words("request", request, outside: "boundary") == "Request to a.example: GET /abc")
        #expect(Self.words("request", request.merging(["path_bytes": 1200]) { _, new in new }, outside: "boundary")
            == "Request to a.example, its path cut (1.2 KB in all): GET /abc")
        let file = Self.line("file_change", ["op": "write", "path": "/work/a", "path_cut": true, "path_bytes": 5000, "size": 1], outside: "disk_tap")
        #expect(Self.shown(file) == "write, its path cut (5.0 KB in all): /work/a")
        #expect(WorkbenchRecordFormatter.plainText(PresentedRecordLine(file)) == "write, its path cut (5.0 KB in all): /work/a")
        #expect(Self.names(file) == ["/work/a"])
        let moved = Self.line("file_change", [
            "op": "rename", "path": "/b", "old_path": "/a", "old_path_cut": true, "old_path_bytes": 5000, "size": 1,
        ], outside: "disk_tap")
        #expect(Self.shown(moved) == "rename, its old path cut (5.0 KB in all): /a → /b")
        func report(_ kind: String, _ fields: [String: Any]) -> String {
            WorkspaceRecordText.summary(Self.line(kind, fields, is: "report", outside: "agent"))
        }
        #expect(report("process", ["op": "exec", "argv": ["sh", "-c"]]) == "ran sh -c")
        #expect(report("process", ["op": "exec", "argv": ["sh", "-c"], "argv_cut": true, "argv_bytes": 9000])
            == "ran a command, cut (9.0 KB in all): sh -c")
        #expect(report("file", ["op": "create", "name": "aa", "name_cut": true, "name_bytes": 900]) == "create, its name cut (900 B in all): aa")
    }

    // MARK: What could not be read

    @MainActor
    @Test func aLineOfAModelCallWithNoFactIsSaidInWords() {
        func call(_ side: String, _ fields: [String: Any]) -> RecordLine {
            Self.line("model_call", ["id": 7, "request": 1, "side": side, "host": "a.example"].merging(fields) { _, new in new }, outside: "boundary")
        }
        let asked = call("request", ["model_asked": "gemini-4"])
        #expect(Self.shown(asked) == "asks for gemini-4 · request 1")
        #expect(Self.names(asked) == ["gemini-4"])
        #expect(Self.shown(call("request", ["tools": "run-at-the-provider"])) == "offers tools the provider runs, past this computer's boundary · request 1")
        let unread = call("request", ["not_read": true])
        #expect(Self.shown(unread) == "not read: Ravine could not read this request · request 1")
        let reply = call("reply", ["documents": 5, "not_read": 2, "lone_utf16_halves": 0])
        #expect(Self.shown(reply) == "not read in full: 2 parts of the reply Ravine could not read · request 1")
        #expect(Self.shown(call("reply", ["documents": 5, "not_read": 1, "lone_utf16_halves": 3]))
            == "not read in full: 1 part of the reply Ravine could not read · request 1")
        let halves = call("reply", ["documents": 5, "not_read": 0, "lone_utf16_halves": 3])
        #expect(Self.shown(halves) == "holds text that two readers can read differently · request 1")
        #expect(Self.shown(call("reply", ["header": "x-ratelimit-remaining", "value": "12"])) == "x-ratelimit-remaining: 12 · request 1")
        // What was not read stands out among the ordinary lines.
        #expect(WorkspaceRecordText.isAlert(unread) && WorkspaceRecordText.isAlert(reply) && WorkspaceRecordText.isAlert(halves))
        #expect(!WorkspaceRecordText.isAlert(asked))
    }

    @MainActor
    @Test func aReplyNotReadInFullIsMarkedInTraffic() throws {
        let unread = Self.line("model_call", [
            "id": 7, "request": 1, "side": "reply", "documents": 5, "not_read": 2, "lone_utf16_halves": 0,
        ], seq: 2, outside: "boundary")
        let requests = try #require(Self.conversations([Self.call("tokens.output=20", seq: 1), unread]).first).requests
        #expect(requests.map(\.unread) == ["not read in full"])
        #expect(Self.conversations([Self.call("tokens.output=20", seq: 1)]).first?.requests.map(\.unread) == [nil])
        // One read whole, that two readers can read differently, says that, in the Record lens's words.
        func halves(_ notRead: Int, seq: UInt64) -> RecordLine {
            Self.line("model_call", [
                "id": 7, "request": 1, "side": "reply", "documents": 5, "not_read": notRead, "lone_utf16_halves": 1,
            ], seq: seq, outside: "boundary")
        }
        let whole = halves(0, seq: 2)
        #expect(Self.conversations([whole]).first?.requests.map(\.unread) == ["holds text that two readers can read differently"])
        #expect(Self.shown(whole).hasPrefix("holds text that two readers can read differently"))
        #expect(Self.conversations([halves(2, seq: 1), whole]).first?.requests.map(\.unread) == ["not read in full"], "the worse of the two stays")
    }

    /// The header of a conversation begins with what Ravine counted, and ends with the model, which
    /// the program chose.
    @MainActor
    @Test func aModelsNameCannotPassForTheHeadersWords() throws {
        let conversation = try #require(Self.conversations([
            Self.line("host_reached", ["id": 7, "host": "api.x.com", "way": "ended"], seq: 1, outside: "boundary"),
            Self.call("model_asked=claude · 40 requests", seq: 2, side: "request"),
        ]).first)
        let header = conversation.header(count: "1 request", computer: "web")
        #expect(header.text == "1 request · api.x.com · web · asks for claude · 40 requests")
        #expect(header.pieces.filter(\.isName).map(\.text) == ["api.x.com", "web", "claude · 40 requests"])
        // A provider can answer with another name than the one asked: each is said for what it is.
        let answered = try #require(Self.conversations([
            Self.call("model_asked=claude-sonnet-latest", seq: 1, side: "request"),
            Self.call("model_answered=claude-sonnet-5-6-20261101", seq: 2),
        ]).first)
        #expect(answered.header(count: "1 request", computer: "web").text
            == "1 request · web · asks for claude-sonnet-latest · answered by claude-sonnet-5-6-20261101")
        for name in ["latest", "20261101"] { #expect(TrafficConversation.filter([answered], query: name).count == 1) }
        let reply = try #require(Self.conversations([Self.call("model_answered=claude-sonnet-5-6", seq: 1)]).first)
        #expect(reply.header(count: "1 request", computer: "web").text == "1 request · web · answered by claude-sonnet-5-6")
        // The newest call says both names or its own alone: never one of it and one of an older call.
        let two = try #require(Self.conversations([
            Self.call("model_answered=claude-sonnet-5-6-20261101", seq: 1),
            Self.call("model_asked=claude-opus-5-6", seq: 2, request: 2, side: "request"),
        ]).first)
        #expect(two.header(count: "2 requests", computer: "web").text == "2 requests · web · asks for claude-opus-5-6")
        let failed = try #require(Self.conversations([
            Self.call("conversation=c1", seq: 1, side: "request"), Self.call("model_asked=gpt-6", seq: 2, side: "request"),
            Self.call("model_answered=gpt-6-2026", seq: 3),
            Self.call("conversation=c1", seq: 4, request: 2, side: "request"),
            Self.call("model_asked=gpt-6-mini", seq: 5, request: 2, side: "request"), Self.call("failure=overloaded", seq: 6, request: 2),
        ]).first)
        #expect(failed.header(count: "2 requests", computer: "web").text == "2 requests · web · conversation c1 · asks for gpt-6-mini")
        let named = try #require(Self.conversations([Self.call("conversation=2 requests", seq: 1)]).first)
        #expect(named.header(count: "1 request", computer: "web").text == "1 request · web · conversation 2 requests")
    }

    // MARK: What cannot be seen

    @Test func textIsShownAsTheEngineShowsIt() {
        #expect(ShownText.escaped("a\u{1B}[2J\u{9B}\u{202E}b\n") == #"a\x1b[2J\u{9b}\u{202e}b\x0a"#)
        #expect(ShownText.escaped(#"plain é 😀 a\b"#) == #"plain é 😀 a\b"#)
        #expect(ShownText.escaped("a\u{200B}b\u{3164}\u{E0041}") == #"a\u{200b}b\u{3164}\u{e0041}"#)
        #expect(ShownText.inRow("plain é") == "plain é")
        #expect(ShownText.inRow("שלום.txt") == "\u{2068}שלום.txt\u{2069}", "as it is, and apart from the text around it")
        #expect(ShownText.inRow("ملف\u{202E}") == "\u{2068}ملف\\u{202e}\u{2069}")
        #expect(ShownText.json("{\"a\": \"\u{202E}\u{E0041}\"}") == #"{"a": "\u202e\udb40\udc41"}"#)
    }

    /// Every row that names a file, a command or a report shows the marks that turn text around, and
    /// keeps a right-to-left name from turning what follows it.
    @MainActor
    @Test func aNameNeverTurnsItsRow() {
        let mark = "a\u{202E}b", shown = #"a\u{202e}b"#, hebrew = "קובץ", apart = "\u{2068}קובץ\u{2069}"
        func file(_ fields: [String: Any]) -> RecordLine { Self.line("file_change", fields.merging(["size": 1]) { a, _ in a }, outside: "disk_tap") }
        func report(_ kind: String, _ fields: [String: Any]) -> RecordLine { Self.line(kind, fields, is: "report", outside: "agent") }
        let rows: [(RecordLine, String)] = [
            (file(["op": "write", "path": mark]), "write \(shown)"),
            (file(["op": "rename", "old_path": mark, "path": hebrew]), "rename \(shown) → \(apart)"),
            (file(["op": "write", "path": mark, "path_cut": true, "path_bytes": 5000]), "write, its path cut (5.0 KB in all): \(shown)"),
            (report("process", ["op": "exec", "argv": ["sh", mark]]), "\u{201C}ran sh \(shown)\u{201D} · agent"),
            (report("file", ["op": "rename", "old_name": hebrew, "name": mark]), "\u{201C}rename \(apart) → \(shown)\u{201D} · agent"),
            (report("note", ["text": mark]), "\u{201C}\(shown)\u{201D} · agent"),
            (report("note", ["text": hebrew]), "\u{201C}\(apart)\u{201D} · agent"),
            (report("odd", ["what": mark]), "\u{201C}odd  what=\(shown)\u{201D} · agent"),
            (Self.line("tool_call", ["tool": "bash", "command": mark], outside: "boundary"), "bash · \(shown)"),
        ]
        for (line, words) in rows {
            #expect(Self.shown(line) == words)
            let plain = WorkbenchRecordFormatter.plainText(PresentedRecordLine(line))
            #expect(!plain.contains("\u{202E}"), "\(plain)")
            let fields = WorkbenchRecordFormatter.inspectorFields(PresentedRecordLine(line))
            #expect(fields.allSatisfy { !$0.value.contains("\u{202E}") && !$0.value.contains(#"\u{2068}"#) }, "\(words)")
            #expect(WorkspaceRecordText.prettyLines(line).allSatisfy { !$0.contains("\u{202E}") })
        }
        let long = report("odd", Dictionary(uniqueKeysWithValues: (0..<9).map { ("k\($0)", String(repeating: "ק", count: 90)) }))
        let cut = Self.shown(long).unicodeScalars
        #expect(cut.filter { $0 == "\u{2068}" }.count == cut.filter { $0 == "\u{2069}" }.count, "cut to fit, a name is still closed")
        // A fact of a model call comes escaped from the boundary, and is not escaped again.
        #expect(Self.shown(Self.call(#"model_asked=a\u202eb\\c"#, seq: 1)) == #"asks for a\u202eb\\c · request 1"#)
    }

    /// Where a format names its model in the path, the boundary writes it as a field of the line.
    @MainActor
    @Test func aModelNamedInThePathIsTheCallsModel() throws {
        let asked = Self.line("model_call", ["id": 7, "request": 1, "side": "request", "model_asked": "gemini-4", "host": "a.example"], outside: "boundary")
        #expect(try #require(Self.conversations([asked]).first).requests.map(\.modelAsked) == ["gemini-4"])
    }

    /// A source's last number says what is missing of it, not that nothing is.
    @Test func aSourceThatEndedIsNotSaidToBeWhole() {
        #expect(Self.words("mark", ["mark": "count_end", "count": ["id": 7, "n": 12_400]], outside: "recorder")
            == "A source ended, after its line \(WorkbenchFormat.number(12_400))")
    }

    @Test func aLookupSaysOnlyWhatHappened() {
        func lookup(_ name: String, _ answer: String) -> String {
            Self.words("lookup", ["name": name, "type": 0, "answer": answer], outside: "boundary")
        }
        #expect(lookup("", "malformed") == "A lookup that does not read")
        #expect(lookup("a.example", "placeholder") == "Looked up a.example: on no list, a connection to it will ask you")
        #expect(lookup("a.example", "failed") == "Lookup of a.example failed")
        #expect(Self.words("lookup", ["name": "a.example", "type": 1, "answer": "failed", "why": "default-route-is-a-tunnel"], outside: "boundary")
            == "Lookup of a.example failed: default route is a tunnel")
        #expect(Self.words("lookup", ["name": "a.example", "type": 1, "answer": "failed", "why": "no-default-route"], outside: "boundary")
            == "Lookup of a.example failed: no default route")
    }

    /// The inspector shows the fact a line holds, not only the side it was read on.
    @Test func theInspectorShowsTheFactOfAModelCall() {
        let fields = WorkbenchRecordFormatter.inspectorFields(PresentedRecordLine(Self.call("tokens.output=340", seq: 1)))
        #expect(fields.contains { $0.key == "fact" && $0.value == "tokens.output=340" })
    }

    // MARK: Who

    /// The engine's line does not say who asked: a host you allowed is not said allowed by Ravine.
    @MainActor
    @Test func aChangeIsNotSaidRavinesOwn() {
        #expect(Self.shown(Self.line("host_allowed", ["computer_id": 1, "host": "a.example"])) == "Allowed a.example")
    }

    // MARK: Tools

    /// The name of a tool is the engine's: its last field, the whole rest, without the mark that
    /// it was cut; one written so that it could be read two ways is not read.
    @Test func theNameOfAToolIsReadAsTheEngineWritesIt() {
        func tool(_ fact: String) -> String? { TrafficFactParser.tool(in: ["fact": .string(fact)]) }
        #expect(tool("tool_call index=0 runs=program kind=tool_use id=toolu_01 name=bash") == "bash")
        #expect(tool("tool_call index=0 runs=program kind=tool_use id=toolu_01 name=read file cut=true") == "read file")
        #expect(tool("tool_call index=0 runs=program kind=tool_use id=x name=evil name=bash") == nil)
        #expect(TrafficFactParser.modelAsked(in: ["fact": .string("model_asked=my model")]) == "my model")
    }

    // MARK: Traffic

    @MainActor
    static func conversations(_ lines: [RecordLine]) -> [TrafficConversation] {
        TrafficConversation.build(lines)
    }

    /// Each connection counts its requests from one: the first request of two connections are two
    /// calls, each with its own model, host, status, tokens and tools.
    @MainActor
    @Test func theSameRequestNumberOnTwoConnectionsIsTwoCalls() throws {
        let lines = [
            Self.line("host_reached", ["id": 7, "host": "api.anthropic.com", "way": "ended"], seq: 1, outside: "boundary"),
            Self.call("model_asked=claude-sonnet-5-6", seq: 2, side: "request"),
            Self.line("host_reached", ["id": 8, "host": "api.openai.com", "way": "ended"], seq: 3, outside: "boundary"),
            Self.call("model_asked=gpt-6", seq: 4, connection: 8, side: "request"),
            Self.line("reply", ["status": 200, "coding": "", "body": "sse", "id": 7, "request": 1, "host": "api.anthropic.com"], seq: 5, outside: "boundary"),
            Self.call("reply_id=msg_1", seq: 6),
            Self.call("tokens.output=1", seq: 7),
            Self.call("tokens.output=340", seq: 8),
            Self.call("tool_call index=0 runs=program kind=tool_use id=toolu_01 name=bash", seq: 9),
            Self.call("tokens.output=20", seq: 10, connection: 8),
            Self.call("model_asked=claude-sonnet-5-6", seq: 11, request: 2, side: "request"),
        ]
        let conversations = Self.conversations(lines)
        #expect(conversations.count == 1, "no line names a conversation: a reply's id is not one")
        let requests = try #require(conversations.first).requests
        #expect(requests.count == 3)
        let first = try #require(requests.first { $0.lines.contains { $0.line.seq == 2 } })
        #expect(first.modelAsked == "claude-sonnet-5-6" && first.provider == "api.anthropic.com" && first.status == "200")
        #expect(first.tokensOut == 340)
        #expect(first.toolRequestCount == 1)
        #expect(first.lines.map(\.line.seq) == [2, 6, 7, 8, 9])
        let other = try #require(requests.first { $0.lines.contains { $0.line.seq == 4 } })
        #expect(other.modelAsked == "gpt-6" && other.provider == "api.openai.com" && other.tokensOut == 20 && other.status == nil)
        #expect(Set(requests.map(\.requestText)).count == 3, "each is named apart")
    }

    /// A fact names the conversation of its call, not a call of its own.
    @MainActor
    @Test func aCallIsInTheConversationOneOfItsLinesNames() {
        let conversations = Self.conversations([
            Self.call("model_asked=gpt-6", seq: 1, side: "request"), Self.call("conversation=conv_1", seq: 2),
            Self.call("tokens.output=20", seq: 3),
        ])
        #expect(conversations.map(\.conversation) == ["conv_1"])
        #expect(conversations.first?.requests.count == 1)
    }

    /// A computer started again numbers its connections from one: the count its lines are in, which
    /// each start opens anew, tells the two apart.
    @MainActor
    @Test func aRestartDoesNotJoinTwoCalls() throws {
        func fact(_ text: String, seq: UInt64, count: Int, side: String = "reply") -> RecordLine {
            Self.line("model_call", [
                "id": 1, "request": 1, "side": side, "fact": text, "count": ["id": count, "n": 1],
            ], seq: seq, outside: "boundary")
        }
        let conversations = Self.conversations([
            fact("model_asked=gpt-6", seq: 1, count: 5, side: "request"), fact("tokens.output=20", seq: 2, count: 5),
            fact("model_asked=claude-sonnet-5-6", seq: 3, count: 9, side: "request"),
        ])
        let requests = try #require(conversations.first).requests
        #expect(requests.map(\.modelAsked) == ["claude-sonnet-5-6", "gpt-6"])
        #expect(requests.map(\.tokensOut) == [nil, 20])
        #expect(Set(requests.map(\.id)).count == 2)
    }

    /// The recorder can open a new count while the helper goes on, and the helper's calls go on with
    /// it: a request under one count and its reply under the next are one call.
    @MainActor
    @Test func aNewCountDoesNotSplitACall() throws {
        func mark(_ count: Int, process: UInt64, seq: UInt64) -> RecordLine {
            Self.line("mark", [
                "mark": "count_open", "count": ["id": count, "source": ["outside": "boundary"]], "process": process, "source_version": 1,
            ], seq: seq, outside: "recorder")
        }
        func fact(_ text: String, seq: UInt64, count: Int, side: String = "reply") -> RecordLine {
            Self.line("model_call", ["id": 7, "request": 1, "side": side, "fact": text, "count": ["id": count, "n": 1]], seq: seq, outside: "boundary")
        }
        func models(_ lines: [RecordLine]) -> [[String?]] {
            Self.conversations(lines).flatMap(\.requests).map { [$0.modelAsked, $0.tokensOut.map(String.init), $0.requestText] }
        }
        let asked = fact("model_asked=gpt-6", seq: 2, count: 3, side: "request"), answered = fact("tokens.output=12", seq: 5, count: 4)
        let starting = Self.line("computer_state", ["computer_id": 1, "state": "starting"], seq: 3)
        #expect(models([mark(3, process: 77, seq: 1), asked, mark(4, process: 77, seq: 4), answered]) == [["gpt-6", "12", "7·1"]])
        #expect(models([mark(3, process: 77, seq: 1), asked, mark(4, process: 79, seq: 4), answered]).count == 2, "another run of the helper")
        // The mark of the oldest count can be past what the app holds: its run is that of the next
        // count, unless the computer started between them.
        #expect(models([asked, mark(4, process: 77, seq: 4), answered]) == [["gpt-6", "12", "7·1"]])
        #expect(models([asked, starting, mark(4, process: 77, seq: 4), answered]).count == 2)
    }

    /// A WebSocket is one request that carries many calls, one after another: each is a call of the
    /// list, with its own model, status and tokens, as the panels count them.
    @MainActor
    @Test func eachCallOfAWebSocketIsACall() throws {
        func turn(_ first: UInt64, asks: String, answers: String, stop: String = "completed", tokens: (Int, Int)) -> [RecordLine] {
            [
                Self.call("model_asked=\(asks)", seq: first, side: "request"),
                Self.call("tool_declared index=0 runs=program kind=function name=exec", seq: first + 1, side: "request"),
                Self.call("model_answered=\(answers)", seq: first + 2),
                Self.call("stop=\(stop)", seq: first + 3),
                Self.call("tokens.input=\(tokens.0)", seq: first + 4), Self.call("tokens.output=\(tokens.1)", seq: first + 5),
            ]
        }
        let lines = [
            Self.line("host_reached", ["id": 7, "host": "api.openai.com", "way": "ended"], seq: 1, outside: "boundary"),
            Self.line("reply", ["status": 101, "coding": "", "body": "", "id": 7, "request": 1, "host": "api.openai.com"], seq: 2, outside: "boundary"),
        ] + turn(10, asks: "gpt-6", answers: "gpt-6-a", tokens: (1000, 10))
            + turn(20, asks: "gpt-6-mini", answers: "gpt-6-mini-a", stop: "incomplete", tokens: (2000, 20))
            // Refused with an error, then asked again.
            + [Self.call("model_asked=gpt-6", seq: 30, side: "request"), Self.call("failure=rate_limit_exceeded", seq: 31)]
            + turn(40, asks: "gpt-6", answers: "gpt-6-a", tokens: (3000, 30))
        let requests = Self.conversations(lines).flatMap(\.requests)
        #expect(requests.map(\.modelAsked) == ["gpt-6", "gpt-6", "gpt-6-mini", "gpt-6"], "newest first")
        #expect(requests.map(\.modelAnswered) == ["gpt-6-a", nil, "gpt-6-mini-a", "gpt-6-a"])
        #expect(requests.map(\.tokensIn) == [3000, nil, 2000, 1000])
        #expect(requests.map(\.tokensOut) == [30, nil, 20, 10])
        #expect(requests.allSatisfy { $0.provider == "api.openai.com" })
        #expect(Set(requests.map(\.id)).count == 4 && Set(requests.map(\.requestText)).count == 4, "each is named apart")
        // What the program adds while a reply is under way belongs to its call.
        let steered = Self.conversations([
            Self.call("model_asked=gpt-6", seq: 1, side: "request"), Self.call("model_answered=gpt-6-a", seq: 2),
            Self.call("effort=high", seq: 3, side: "request"), Self.call("tokens.output=5", seq: 4),
        ]).flatMap(\.requests)
        #expect(steered.count == 1 && steered.first?.tokensOut == 5)
        // The tab counts what the lens lists.
        #expect(TrafficConversation.callCount(lines) == 4)
    }

    /// A reply of which the boundary noted nothing but that it came is a reply.
    @MainActor
    @Test func aCallAnsweredWithNothingToReadHasItsReply() throws {
        func answered(_ status: Int) -> [RecordLine] {
            [
                Self.call("model_asked=gpt-6", seq: 1, side: "request"),
                Self.line("reply", ["status": status, "coding": "", "body": "length", "id": 7, "request": 1, "host": "gw.example"], seq: 2, outside: "boundary"),
            ]
        }
        let call = try #require(Self.conversations(answered(404)).first?.requests.first)
        #expect(call.status == "404" && call.repLine?.line.seq == 2)
        // The line of a reply that came with more is the first that says something of it.
        let more = Self.conversations(answered(200) + [Self.call("model_answered=gpt-6-a", seq: 3)]).first?.requests.first
        #expect(more?.status == "200" && more?.repLine?.line.seq == 3)
        #expect(Self.conversations([Self.call("model_asked=gpt-6", seq: 1, side: "request")]).first?.requests.first?.repLine == nil)
    }

    /// VoiceOver reads the reply of a call, its tokens and its time, as its row shows them.
    @MainActor
    @Test func aRowOfTrafficIsReadWithItsReply() throws {
        func spoken(_ lines: [RecordLine]) throws -> String { try #require(Self.conversations(lines).first?.requests.first).spokenText }
        let asked = Self.call("model_asked=gpt-6", seq: 1, side: "request")
        let time = WorkbenchFormat.clock(ns: asked.timeNs)
        func reply(_ status: Int) -> RecordLine {
            Self.line("reply", ["status": status, "coding": "", "body": "", "id": 7, "request": 1, "host": "a.example"], seq: 2, outside: "boundary")
        }
        #expect(try spoken([asked]) == "Request 7·1, \(time), no reply line, 0 tool calls")
        #expect(try spoken([asked, reply(529)]) == "Request 7·1, \(time), reply 529, 0 tool calls")
        #expect(try spoken([
            asked, reply(200), Self.call("tool_call index=0 runs=program kind=tool_use id=t name=bash", seq: 3),
            Self.call("tokens.input=1200", seq: 4), Self.call("tokens.output=340", seq: 5),
        ]) == "Request 7·1, \(time), reply 200, 1 tool call, 1.2k in · 340 out")
    }

    // MARK: Reports

    /// A program inside can report a model call of any model: it is not among what Ravine saw.
    @MainActor
    @Test func aReportedCallIsNotListedAsSeen() {
        let report = Wire.recordLine(
            seq: 2, history: Wire.historyHex(1), eventSeq: 2, computer: 1, timeNs: 2, kind: "model_call", is: "report",
            fields: ["model": "report-says-model", "tokens_in": 1], outside: "agent")
        #expect(Self.conversations([report]).isEmpty)
    }
}
