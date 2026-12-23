import RavineAppCore
import RavineClient
import SwiftUI

/// Words of Ravine's with names in them: of hosts, files, tools and models, and any other text a
/// program or a server chose. A name is kept apart from the words around it, so that a row can set
/// it as the names of files are set, and none reads as Ravine's own.
struct RecordPhrase: ExpressibleByStringInterpolation, Equatable, Sendable {
    struct Piece: Equatable, Sendable {
        /// The text as it is, as a person types it.
        let typed: String
        let isName: Bool
        /// The text as a row has it: in a name, what cannot be seen is shown.
        var text: String { isName ? ShownText.inRow(typed) : typed }
    }

    private(set) var pieces: [Piece]

    var text: String { pieces.map(\.text).joined() }
    /// The text with each name as it is.
    var typed: String { pieces.map(\.typed).joined() }

    /// Whether a search for `query` finds it. A name is found as it is, and as its row has it: a mark
    /// nobody sees can only be typed as the row shows it.
    func holds(_ query: String) -> Bool {
        if typed.localizedStandardContains(query) { return true }
        return pieces.contains { $0.isName && $0.text != $0.typed } && text.localizedStandardContains(query)
    }

    /// The same for a name that stands alone.
    static func finds(_ query: String, inName name: String) -> Bool { ("\(name: name)" as RecordPhrase).holds(query) }

    /// The first `limit` characters, and `…` when there are more.
    func clipped(to limit: Int) -> RecordPhrase {
        var out = self, left = limit
        out.pieces = []
        for piece in pieces {
            guard piece.typed.count > left else { left -= piece.typed.count; out.pieces.append(piece); continue }
            out.pieces.append(Piece(typed: String(piece.typed.prefix(left)), isName: piece.isName))
            return out + "…"
        }
        return out
    }

    init(stringLiteral value: String) { pieces = value.isEmpty ? [] : [Piece(typed: value, isName: false)] }
    init(stringInterpolation: StringInterpolation) { pieces = stringInterpolation.pieces }

    /// The phrase for a `Text`, each part in its font.
    func attributed(words: Font, names: Font) -> AttributedString {
        pieces.reduce(into: AttributedString()) { out, piece in
            var part = AttributedString(piece.text)
            part.font = piece.isName ? names : words
            out += part
        }
    }

    static func + (a: RecordPhrase, b: RecordPhrase) -> RecordPhrase {
        var sum = a
        sum.pieces += b.pieces
        return sum
    }

    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var pieces: [Piece] = []

        init(literalCapacity: Int, interpolationCount: Int) {}

        private mutating func add(_ text: String, isName: Bool) {
            if !text.isEmpty { pieces.append(Piece(typed: text, isName: isName)) }
        }

        mutating func appendLiteral(_ literal: String) { add(literal, isName: false) }
        /// Words of Ravine's own.
        mutating func appendInterpolation(_ words: String) { add(words, isName: false) }
        mutating func appendInterpolation(_ number: UInt64) { add(String(number), isName: false) }
        mutating func appendInterpolation(_ phrase: RecordPhrase) { pieces += phrase.pieces }
        /// A text Ravine did not choose.
        mutating func appendInterpolation(name: String) { add(name, isName: true) }
    }
}

/// What a line of the record says, in words, for the kinds Ravine's own sources write: the engine,
/// the boundary, the disk tap and the recorder. The names of hosts, rules, secrets and files are
/// those the line holds. Nil for a line whose fields are not those its kind has, and for a kind
/// not known here: such a line shows its fields. `host` is where the computer runs: the ports and
/// files its lines name are that host's.
enum RecordLineWords {
    static func text(of line: RecordLine, on host: HostID = .local) -> String? { phrase(of: line, on: host)?.text }

    static func phrase(of line: RecordLine, on host: HostID = .local) -> RecordPhrase? {
        guard line.is == .fact else { return reported(line) }
        switch line.kind {
        case .event(let kind): return event(line, kind, on: host)
        case .gap, .diskGap, .silence, .mark, .caller, .keychainStore: return recorder(line)
        case .modelCall, .toolCall:
            return line.fields["fact"]?.stringValue.map(ModelFactWords.text) ?? ModelFactWords.text(of: line.fields)
        case .fileChange:
            // Blocks no file is known to own have no path.
            guard let path = line.fields["path"]?.stringValue else { return "Blocks changed that no file is known to hold" }
            // One whose names are whole is set by its row, from its fields.
            let cuts = cut(line.fields, "path", "its path") + cut(line.fields, "old_path", "its old path")
            guard !cuts.pieces.isEmpty else { return nil }
            let old = line.fields["old_path"]?.stringValue
            return "\(plain(line.fields["op"]?.stringValue ?? "change"))\(cuts): \(old.map { "\(name: $0) → " } ?? "")\(name: path)"
        case .hostReached, .control, .report, .other, .network: return nil
        case .service, .serviceCall, .headerSet, .headerRemoved, .serviceReconnected: return service(line)
        case .firstSeenHost, .lookup, .handshakeFailed, .requestRefused, .foreignCredential, .secretSwapped,
             .placeholderSeen, .request, .replyRefused, .requestBodyNotRead, .replyCut, .secretRemoved, .reply,
             .replyRewritten, .websocket, .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected, .hostNotReached, .requestCut:
            return boundary(line, on: host)
        }
    }

    /// The boundary's and the engine's word for why, in plain words: `not-allowed` reads `not allowed`.
    static func plain(_ code: String) -> String {
        String(code.map { $0 == "-" || $0 == "_" ? " " : $0 })
    }

    private static func why(_ code: String?) -> RecordPhrase {
        guard let code, !code.isEmpty else { return "" }
        return ": \(plain(code))"
    }

    /// `, its path cut (1.2 KB in all)` when a request's path is what was kept of a longer one. The
    /// record keeps its first bytes, and says how many there were.
    private static func pathCut(_ f: [String: JSONValue], _ path: String) -> RecordPhrase {
        guard let whole = f["path_bytes"]?.whole, whole > UInt64(path.utf8.count) else { return cut(f, "path", "its path") }
        return cut("its path", whole: whole)
    }

    /// `, asking its server for another method`: a header or a parameter of a request asks its server
    /// to take it as another one.
    private static func asking(_ f: [String: JSONValue]) -> RecordPhrase {
        guard let what = f["override"]?.stringValue, !what.isEmpty else { return "" }
        return ", asking its server for another \(plain(what))"
    }

    /// `, its path cut (1.2 KB in all)` when the text under `key` is what was left of a longer one.
    private static func cut(_ f: [String: JSONValue], _ key: String, _ what: String) -> RecordPhrase {
        guard f["\(key)_cut"]?.boolValue == true else { return "" }
        return cut(what, whole: f["\(key)_bytes"]?.whole)
    }

    private static func cut(_ what: String, whole: UInt64?) -> RecordPhrase {
        ", \(what) cut\(whole.map { " (\(WorkbenchFormat.bytes($0)) in all)" } ?? "")"
    }

    private static func place(of host: HostID) -> String { host.placed("this Mac") }

    // MARK: The engine

    private static func event(_ line: RecordLine, _ kind: RavineEventKind, on host: HostID) -> RecordPhrase? {
        let f = line.fields
        func text(_ key: String) -> String? { f[key]?.stringValue }
        func number(_ key: String) -> UInt64? { f[key]?.whole }
        switch kind {
        case .ruleRemoved: return text("id").map { "Removed rule \($0)" }
        case .askUnlisted: return f["on"]?.boolValue.map { "Turned asking on unlisted hosts \($0 ? "on" : "off")" }
        case .askLineClosed: return "Closed a held request"
        case .secretAdded: return text("name").map { "Added secret \($0)" }
        case .secretDeleted: return number("secret").map { "Deleted secret #\($0)" }
        case .secretHost:
            guard let secret = number("secret"), let host = text("host") else { return nil }
            return "Set the host of secret #\(secret) to \(host)"
        case .linkRequested: return "Asked to open a sign-in link"
        case .portState:
            guard let port = number("port"), let state = text("state") else { return nil }
            return "The port opened as #\(port) is \(plain(state))"
        case .extensionRow:
            guard let id = text("id"), let enabled = f["enabled"]?.boolValue else { return nil }
            return "\(enabled ? "Enabled" : "Disabled") the extension \(id)"
        case .extensionRowRemoved: return text("id").map { "Removed the extension \($0)" }
        case .listenersChanged:
            guard case .array(let rows)? = f["rows"] else { return nil }
            let ports = rows.compactMap { row -> UInt64? in
                if case .object(let row) = row { return row["port"]?.whole }
                return nil
            }
            guard ports.count == rows.count else { return nil }
            if ports.isEmpty { return "No program listens on a port" }
            return "Programs listen on \(ports.count == 1 ? "port" : "ports") \(ports.map(String.init).joined(separator: ", "))"
        case .sessionRegistered: return number("session").map { "Session #\($0) connected" }
        case .sessionEvicted: return number("session").map { "Session #\($0) ended by Ravine" }
        case .callRefused:
            guard let session = number("session"), let code = text("code") else { return nil }
            return "Refused a call of session #\(session): \(plain(code))"
        case .serviceGranted, .serviceRevoked:
            var grant = f
            if case .object(let row)? = f["grant"] { grant.merge(row) { _, new in new } }
            guard let port = grant["port"]?.whole else { return nil }
            return kind == .serviceGranted
                ? reach(port, name: grant["name"]?.stringValue, granted: true, on: host) : reach(port, name: nil, granted: false, on: host)
        case .ruleAdded, .askLine, .filesImported, .portGranted, .portRevoked:
            guard let event = try? line.engineEvent() else { return nil }
            return decoded(event, on: host)
        default: return nil
        }
    }

    /// `Took back Allow once for a request to api.example.com`, for the line whose Deny takes back `yes`.
    static func takenBack(_ yes: AskAction, by line: RecordLine, on host: HostID) -> RecordPhrase? {
        guard case .askLine(let row)? = try? line.engineEvent() else { return nil }
        return "Took back \(yes.title) for \(asked(row, "a", on: host))"
    }

    private static func asked(_ row: AskLineRow, _ article: String, on host: HostID) -> RecordPhrase {
        row.isServiceCall
            ? "\(article) call to port \(UInt64(row.service)) on \(place(of: host))" : "\(article) request to \(name: row.destination)"
    }

    private static func decoded(_ event: RavineEvent, on host: HostID) -> RecordPhrase? {
        switch event {
        case .ruleAdded(let row): return "Added a rule that \(row.rule.action.verb) \(row.rule.matched(on: host))"
        case .portGranted(let range): return "Pre-granted \(range.text)"
        case .portRevoked(let range): return "Removed the pre-grant of \(range.text)"
        case .askLine(let row):
            func what(_ article: String) -> RecordPhrase { asked(row, article, on: host) }
            switch row.status {
            case .held: return "Held \(what("a")) for your answer" + (row.copies > 1 ? " · \(UInt64(row.copies)) copies" : "")
            case .notAnswered: return "\(what("A")) ended without your answer"
            case .answered: return row.answer.map { "\($0.title) for \(what("a"))" }
            }
        case .filesImported(let e):
            let dest = "~/\(e.spec.dest)"
            switch e.outcome {
            case .done: return "Copied from \(host.placed("your Mac")) to \(dest)"
            case .failed(.outcomeUnknown): return "Copy to \(dest) not known to be in place"
            case .failed: return "Copy to \(dest) placed nothing"
            }
        default: return nil
        }
    }

    /// What a gap says that the engine gives as its fields alone, in JSON: those of the line of the
    /// record that says it, or of none. Nil for a text cut to fit, and for fields no gap has.
    static func gap(named text: String) -> String? {
        guard let f = try? JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)) else { return nil }
        return (f["reason"] == nil ? missing(f) : diskGap(f))?.text
    }

    private static func missing(_ f: [String: JSONValue]) -> RecordPhrase? {
        if let missing = f["missing"]?.whole ?? f["dropped"]?.whole {
            let lines: RecordPhrase = "\(WorkbenchFormat.number(missing)) \(missing == 1 ? "line" : "lines")"
            // Said by a start that found the record incomplete. Lines after the lost ones are
            // counted too, whole or not, and so are those the same start then writes again.
            func lost(_ why: RecordPhrase) -> RecordPhrase {
                lines + (missing == 1 ? " was" : " were") + " lost here because part of the record " + why
                    + ". Ravine wrote again what it still knew."
            }
            switch f["cause"]?.stringValue {
            case "not_on_disk": return lost("never reached the disk")
            case "changed": return lost("was changed or taken away on the disk")
            default: return lines + " missing from the record"
            }
        }
        guard let after = f["after"]?.whole else {
            // What no line of the record says (`engine/src/receipts/export.zig`, `unsaidTexts`).
            switch f["cause"]?.stringValue {
            case "not_yet_recorded": return "\(lacking(f["source"])) are still on their way to the record"
            case "source_died":
                return "\(lacking(f["source"])) may be missing: the computer stopped before they were all in the record"
            default: return nil
            }
        }
        return "Lines missing from the record after a source's line \(WorkbenchFormat.number(after))"
            + why(f["cause"]?.stringValue)
    }

    /// What is missing when lines of a source are, as an engine's receipt says it (`Which.lacks` in
    /// `engine/src/receipts/tap.zig`). An engine that names no source speaks of files alone.
    private static func lacking(_ source: JSONValue?) -> String {
        guard case .object(let named)? = source else { return "File changes" }
        return switch named["outside"]?.stringValue ?? named["inside"]?.stringValue {
        case "disk_tap": "File changes"
        case "boundary": "Hosts and calls"
        case "kernel_ring": "Reports of Ravine's kernel"
        case "cli_report": "Reports of programs"
        default: "Lines"
        }
    }

    private static func diskGap(_ f: [String: JSONValue]) -> RecordPhrase {
        "Changes on the disk may be missing" + why(f["reason"]?.stringValue)
    }

    // MARK: The recorder and the disk tap

    private static func recorder(_ line: RecordLine) -> RecordPhrase? {
        let f = line.fields
        switch line.kind {
        case .gap: return missing(f)
        case .diskGap:
            guard line.isLoss else {
                return "The computer's disk was left with changes in its log; they were written in place at its start"
            }
            return diskGap(f)
        case .silence:
            guard let after = f["after"]?.whole else { return "A source said nothing for longer than it should" }
            return "A source said nothing after its line \(WorkbenchFormat.number(after)) for longer than it should"
        case .mark:
            guard case .object(let count)? = f["count"] else { return nil }
            switch f["mark"]?.stringValue {
            case "count_open":
                guard case .object(let source)? = count["source"],
                      let name = (source["outside"] ?? source["inside"])?.stringValue
                else { return nil }
                return "The \(plain(name)) began to report"
            case "count_end":
                guard let last = count["n"]?.whole else { return nil }
                return "A source ended, after its line \(WorkbenchFormat.number(last))"
            default: return nil
            }
        case .caller:
            guard let session = f["session"]?.whole else { return nil }
            guard let path = f["path"]?.stringValue else { return "Session #\(session) was opened by a program Ravine could not name" }
            return "Session #\(session) was opened by \(name: path)"
        case .keychainStore: return f["why"]?.stringValue.map { "Where the values of secrets are kept: \($0)" }
        default: return nil
        }
    }

    // MARK: The boundary

    private static func boundary(_ line: RecordLine, on place: HostID) -> RecordPhrase? {
        let f = line.fields
        func text(_ key: String) -> String? { f[key]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } }
        /// The host a request goes to, or the port of a service on the computer's host.
        let host: RecordPhrase? = text("host").map { "\(name: $0)" }
            ?? f["port"]?.whole.flatMap { $0 == 0 ? nil : "port \($0) on \(Self.place(of: place))" }
        let request: RecordPhrase = host.map { "a request to \($0)" } ?? "a request"
        let reply: RecordPhrase = host.map { "a reply of \($0)" } ?? "a reply"
        let by: RecordPhrase = text("rule").map { " by \(name: $0)" } ?? ""
        let reason = why(text("why"))
        let asking = asking(f)
        switch line.kind {
        case .firstSeenHost: return host.map { "\($0) named for the first time" }
        case .lookup:
            // A lookup that does not read has no name.
            if text("answer") == "malformed" { return "A lookup that does not read" }
            guard let name = text("name") else { return nil }
            switch text("answer") {
            case "forwarded": return "Looked up \(name: name)"
            case "denied": return "Lookup of \(name: name) denied\(by)"
            case "refused": return "Lookup of \(name: name) refused"
            case "not_found": return "Looked up \(name: name): no such name"
            case "empty": return "Looked up \(name: name): no address"
            case "failed": return "Lookup of \(name: name) failed\(reason)"
            case "placeholder": return "Looked up \(name: name): on no list, a connection to it will ask you"
            default: return nil
            }
        case .handshakeFailed:
            let side = text("side") == "computer" ? "with the program inside, for" : "with"
            return host.map { "No encrypted connection \(side) \($0)\(reason)" }
        case .requestRefused:
            return text("why") == "denied-by-rule" ? "Denied \(request)\(by)\(asking)" : "Refused \(request)\(reason)\(asking)"
        case .foreignCredential: return "A credential that is not this computer's in \(request)"
        case .secretSwapped: return text("secret").map { "Put secret \(name: $0) in \(request)" }
        case .placeholderSeen:
            if let more = f["more"]?.whole { return "\(more) more placeholders of secrets left in \(request)" }
            return text("secret").map { "The placeholder of secret \(name: $0) left in \(request)\(reason)" }
        case .request:
            guard let method = text("method"), let path = text("path") else { return nil }
            // The path is the program's, and can be long: where the request goes comes before it.
            let to: RecordPhrase = host.map { " to \($0)" } ?? ""
            return "Request\(to)\(pathCut(f, path)): \(name: "\(method) \(path)")"
        case .replyRefused: return "Refused \(reply)\(reason)"
        case .requestBodyNotRead: return "The body of \(request) not read\(reason)"
        case .replyCut: return "Cut short \(reply)\(reason)"
        case .secretRemoved:
            if let more = f["more"]?.whole { return "Took \(more) more values of secrets out of \(reply)" }
            return text("secret").map { "Took the value of secret \(name: $0) out of \(reply)" }
        case .reply: return f["status"]?.whole.map { "Reply \($0)" + (host.map { " of \($0)" } ?? "") }
        case .replyRewritten: return "Rewrote \(reply)\(reason)"
        case .websocket:
            let unread = [("sent", f["sent_not_read"]?.whole ?? 0), ("received", f["received_not_read"]?.whole ?? 0)]
                .filter { $0.1 > 0 }.map { "\(WorkbenchFormat.number($0.1)) \($0.0)" }
            return "WebSocket" + (host.map { " with \($0)" } ?? "") + " ended"
                + (unread.isEmpty ? "" : ", messages not read: \(unread.joined(separator: ", "))")
        case .held:
            let what = [text("method"), text("path")].compactMap { $0 }.joined(separator: " ")
            if !what.isEmpty {
                let service = f["service"]?.whole.flatMap { $0 == 0 ? nil : $0 }
                // A request read names a port only when it is not 443; an older engine wrote 0 for each.
                let port = f["port"]?.whole.flatMap { $0 == 0 || $0 == 443 ? nil : ":\($0)" } ?? ""
                let held: RecordPhrase = service.map { "a call to port \($0) on \(Self.place(of: place))" }
                    ?? text("host").map { "a request to \(name: $0 + port)" } ?? request
                return "Held \(held) for your answer\(asking)\(Self.cut(f, "path", "its path")): \(name: what)"
            }
            guard let name = text("host") else { return "Held a connection for your answer" }
            let port = f["port"]?.whole.flatMap { $0 == 0 ? nil : ":\($0)" } ?? ""
            return "Held a connection to \(name: name + port) for your answer"
        case .holdEnded:
            switch text("how") {
            case "allowed-by-you": return "A held request went on: you allowed it"
            case "allowed-by-rule": return "A held request went on: your rules or network settings allow it now"
            case "limit": return "A held request ended: no answer in time"
            case "closed": return "A held request ended: the program closed it"
            case "stopped": return "A held request ended: the computer was paused or stopped"
            case "rule": return "A held request ended: your rules or network settings deny it now"
            case "you": return "A held request ended: you denied it"
            case let how?: return "A held request ended: \(plain(how))"
            case nil: return nil
            }
        case .yesSpent:
            switch text("how") {
            case "withdrawn": return "Your yes was not used: it was taken back"
            case "rule": return "Your yes was not used: your rules or network settings decide the request now"
            case "older": return "Your yes was not used: an earlier Ravine kept it, and the request will ask again"
            case let how?: return "Your yes was not used: \(plain(how))"
            case nil: return "Your yes was used by the request it allows"
            }
        case .yesNotKept: return "Your yes was not used: it stays for the same request"
        case .hostReconnected: return host.map { "Connected to \($0) again" }
        case .hostNotReached: return host.map { "Did not reach \($0)\(reason)" }
        case .requestCut: return host.map { "Cut a request to \($0)\(reason)" }
        default: return nil
        }
    }

    // MARK: A channel to a port of the host

    /// Your grant of a port of the computer's host, or your taking it back.
    static func reach(_ port: UInt64, name: String?, granted: Bool, on host: HostID) -> RecordPhrase {
        granted
            ? "Let this computer reach port \(port) on \(place(of: host))" + (name.map { ", as \(name: $0)" } ?? "")
            : "Took back port \(port) of \(place(of: host))" + (name.map { " (\(name: $0))" } ?? "")
    }

    /// The boundary's lines of a channel (`engine/src/helper/boundary/service.zig`): `service` for a
    /// connection opened, refused or cut, `service_call` for each call it decided, and what it changed
    /// in that call's headers.
    private static func service(_ line: RecordLine) -> RecordPhrase? {
        let f = line.fields
        func text(_ key: String) -> String? { f[key]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } }
        guard let number = f["port"]?.whole else { return nil }
        let port: RecordPhrase = "port \(number)" + (line.label.map { " (\(name: $0))" } ?? "")
        switch line.kind {
        case .service:
            let way = text("way") ?? "refused"
            return "Channel to \(port) \(plain(way))" + (way == "opened" ? "" : why(text("why")))
        case .serviceCall:
            var out: RecordPhrase = "Call to \(port)"
            // The boundary writes `allow`, `deny`, `refused` (whatever the rules say, or by Ravine's
            // limit) and `cut` (its grant taken back before it was forwarded).
            if let verdict = text("verdict") {
                out = out + " \(["allow": "allowed", "deny": "denied"][verdict] ?? plain(verdict))"
            }
            // A call refused whatever the rules say was not refused by the rule, or the person, that
            // let it go on: the reason says what did.
            if text("verdict") == "refused", let why = text("why") {
                out = out + ", \(plain(why))"
            } else if text("by") == "you" {
                out = out + " by you"
            } else if let rule = text("rule") {
                out = out + " by \(name: rule)"
            } else if let why = text("why") {
                out = out + ", \(plain(why))"
            }
            if let key = text("field") {
                out = out + " (\(name: key) " + (f["value"]?.stringValue.map { "\(name: $0)" } ?? "unclear") + ")"
            }
            // The path is the program's, and can say anything: the verdict comes before it.
            let what = [text("method"), text("path")].compactMap { $0 }.joined(separator: " ")
            out = out + asking(f) + pathCut(f, text("path") ?? "")
            return what.isEmpty ? out : out + ": \(name: what)"
        case .serviceReconnected: return "Connected to \(port) again"
        case .headerSet:
            guard let call = f["call"]?.whole else { return nil }
            return "\((text("name") ?? "header").capitalized) set on call \(call) to \(port)" + (text("was").map { " (was \(name: $0))" } ?? "")
        case .headerRemoved:
            guard let call = f["call"]?.whole else { return nil }
            let count = f["count"]?.whole ?? 1
            return "\((text("name") ?? "header").capitalized) removed from call \(call) to \(port)" + (count > 1 ? " (\(count))" : "")
        default: return nil
        }
    }

    // MARK: Reports

    /// What Ravine's kernel in the computer, and the programs' own model requests, say. These are
    /// reports: whoever shows them says so.
    private static func reported(_ line: RecordLine) -> RecordPhrase? {
        guard case .other(let kind) = line.kind else { return nil }
        let f = line.fields
        let op = f["op"]?.stringValue ?? ""
        let process = f["pid"]?.whole.map { "process \($0)" } ?? "a process"
        switch kind {
        case "process":
            switch op {
            case "exec":
                guard case .array(let argv)? = f["argv"] else { return nil }
                let words = argv.compactMap(\.stringValue).filter { !$0.isEmpty }
                guard !words.isEmpty else { return nil }
                let command: RecordPhrase = "\(name: words.joined(separator: " "))"
                guard f["argv_cut"]?.boolValue == true else { return "ran \(command)" }
                return "ran a command\(f["argv_bytes"]?.whole.map { ", cut (\(WorkbenchFormat.bytes($0)) in all)" } ?? ", cut"): \(command)"
            case "fork": return "\(process) started"
            case "exit": return "\(process) ended" + (f["exit_code"]?.whole.map { " with \($0)" } ?? "")
            case "ptrace", "memwrite": return "\(process) touched another process"
            default: return nil
            }
        case "file":
            let name = f["name"]?.stringValue ?? f["ino"]?.whole.map { "file \($0)" }
            guard let name, !op.isEmpty else { return nil }
            let cuts = cut(f, "name", "its name") + cut(f, "old_name", "its old name")
            return "\(plain(op))\(cuts)\(cuts.pieces.isEmpty ? " " : ": ")"
                + (f["old_name"]?.stringValue.map { "\(name: $0) → " } ?? "") + "\(name: name)"
        case "connection":
            guard let dst = f["dst"]?.stringValue, let port = f["dport"]?.whole else { return nil }
            return "\(op == "connect" ? "connected to" : "sent to") \(name: "\(dst):\(port)")"
        case "program_account":
            guard let fact = f["fact"]?.stringValue else { return nil }
            return ModelFactWords.text(fact.hasPrefix("program.") ? String(fact.dropFirst("program.".count)) : fact)
        default: return nil
        }
    }
}

/// One fact the boundary read of a model call (`engine/src/helper/decoders/facts.zig`), in words. A
/// text of the program or the provider comes after what it is, so that none can pass for it.
enum ModelFactWords {
    static func text(_ fact: String) -> RecordPhrase {
        if fact.hasPrefix("tool_call ") || fact.hasPrefix("tool_declared ") { return tool(fact) }
        guard let equals = fact.firstIndex(of: "="), !fact[..<equals].contains(" ") else { return "\(fact)" }
        let key = String(fact[..<equals])
        let value = TrafficFactParser.stringValue(prefix: "\(key)=", in: fact) ?? String(fact[fact.index(after: equals)...])
        switch key {
        case "model_asked": return "asks for \(name: value)"
        case "model_answered": return "answered by \(name: value)"
        case "failure": return "failed: \(name: value)"
        case "reasoning_bytes": return "\(value) bytes of hidden reasoning"
        case _ where key.hasPrefix("tokens."): return "\(value) \(RecordLineWords.plain(String(key.dropFirst("tokens.".count)))) tokens"
        default: return "\(RecordLineWords.plain(key)): \(name: value)"
        }
    }

    /// What the boundary writes of a call beside its facts (`engine/src/helper/boundary/relay.zig`): the
    /// model a path names, tools past its reach, what it could not read, and the provider's limits.
    static func text(of f: [String: JSONValue]) -> RecordPhrase? {
        if let model = f["model_asked"]?.stringValue { return "asks for \(name: model)" }
        if f["tools"]?.stringValue == "run-at-the-provider" { return "offers tools the provider runs, past this computer's boundary" }
        if f["not_read"]?.boolValue == true { return "not read: Ravine could not read this request" }
        if let parts = f["not_read"]?.whole, parts > 0 {
            return "not read in full: \(WorkbenchFormat.number(parts)) \(parts == 1 ? "part" : "parts") of the reply Ravine could not read"
        }
        if let halves = f["lone_utf16_halves"]?.whole, halves > 0 { return "\(twoReaders)" }
        if let header = f["header"]?.stringValue, let value = f["value"]?.stringValue { return "\(name: header): \(name: value)" }
        return nil
    }

    static let notReadInFull = "not read in full"
    static let twoReaders = "holds text that two readers can read differently"

    /// What stands out of how a call was read: that Ravine did not read all of it, or that another
    /// reader can read it differently. Nil for every other line.
    static func unread(_ line: RecordLine) -> String? {
        guard line.is == .fact, line.kind == .modelCall else { return nil }
        let f = line.fields
        if f["not_read"]?.boolValue == true || (f["not_read"]?.whole ?? 0) > 0 { return notReadInFull }
        return (f["lone_utf16_halves"]?.whole ?? 0) > 0 ? twoReaders : nil
    }

    /// `calls bash`, `the provider runs web_search`, or `offers bash`.
    private static func tool(_ fact: String) -> RecordPhrase {
        let offered = fact.hasPrefix("tool_declared ")
        let name = TrafficFactParser.toolField("name", in: fact)
        let named: RecordPhrase? = [name, name == nil ? nil : TrafficFactParser.toolField("kind", in: fact)]
            .compactMap { $0 }.first { !$0.isEmpty }.map { "\(name: $0)" }
        let unnamed: RecordPhrase = name == nil ? "a tool whose name can be read two ways" : "a tool"
        let what: RecordPhrase = fact.hasSuffix(" cut=true") ? "a tool, its name cut: \(named ?? "")" : named ?? unnamed
        switch TrafficFactParser.toolField("runs", in: fact) {
        case "provider": return offered ? "offers a tool the provider runs: \(what)" : "the provider runs \(what)"
        case "unknown": return "\(offered ? "offers" : "calls") a tool of a kind Ravine does not know: \(what)"
        default: return "\(offered ? "offers" : "calls") \(what)"
        }
    }
}

private extension JSONValue {
    var whole: UInt64? {
        switch self {
        case .uint(let u): u
        case .int(let i) where i >= 0: UInt64(i)
        default: nil
        }
    }
}
