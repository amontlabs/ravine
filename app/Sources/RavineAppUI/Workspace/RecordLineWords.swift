import RavineAppCore
import RavineClient

/// What a line of the record says, in words, for the kinds Ravine's own sources write: the engine,
/// the boundary, the disk tap and the recorder. The names of hosts, rules, secrets and files are
/// those the line holds. Nil for a line whose fields are not those its kind has, and for a kind
/// not known here: such a line shows its fields. `host` is where the computer runs: the ports and
/// files its lines name are that host's.
enum RecordLineWords {
    static func text(of line: RecordLine, on host: HostID = .local) -> String? {
        guard line.is == .fact else { return reported(line) }
        switch line.kind {
        case .event(let kind): return event(line, kind, on: host)
        case .gap, .diskGap, .silence, .mark, .caller, .keychainStore: return recorder(line)
        case .modelCall, .toolCall: return line.fields["fact"]?.stringValue.map(ModelFactWords.text)
        case .fileChange:
            // Blocks no file is known to own have no path.
            return line.fields["path"] == nil ? "Blocks changed that no file is known to hold" : nil
        case .hostReached, .control, .report, .other, .network: return nil
        case .service, .serviceCall, .headerSet, .headerRemoved: return ServiceRecordText.text(of: line)
        case .firstSeenHost, .lookup, .handshakeFailed, .requestRefused, .foreignCredential, .secretSwapped,
             .placeholderSeen, .request, .replyRefused, .requestBodyNotRead, .replyCut, .secretRemoved, .reply,
             .replyRewritten, .websocket, .held, .holdEnded, .yesSpent, .hostReconnected:
            return boundary(line, on: host)
        }
    }

    /// The boundary's and the engine's word for why, in plain words: `not-allowed` reads `not allowed`.
    static func plain(_ code: String) -> String {
        String(code.map { $0 == "-" || $0 == "_" ? " " : $0 })
    }

    private static func why(_ code: String?) -> String {
        guard let code, !code.isEmpty else { return "" }
        return ": \(plain(code))"
    }

    private static func place(of host: HostID) -> String { host.isRemote ? host.displayName : "this Mac" }

    // MARK: The engine

    private static func event(_ line: RecordLine, _ kind: RavineEventKind, on host: HostID) -> String? {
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
        case .ruleAdded, .askLine, .filesImported, .portGranted, .portRevoked:
            guard let event = try? line.engineEvent() else { return nil }
            return decoded(event, on: host)
        default: return nil
        }
    }

    private static func decoded(_ event: RavineEvent, on host: HostID) -> String? {
        let place = place(of: host)
        switch event {
        case .ruleAdded(let row): return "Added a rule that \(row.rule.action.verb) \(named(row.rule, on: host))"
        case .portGranted(let range): return "Pre-granted \(ports(range))"
        case .portRevoked(let range): return "Removed the pre-grant of \(ports(range))"
        case .askLine(let row):
            let what = row.isServiceCall ? "a call to port \(row.service) on \(place)" : "a request to \(row.host)"
            switch row.status {
            case .held: return "Held \(what) for your answer" + (row.copies > 1 ? " · \(row.copies) copies" : "")
            case .notAnswered: return "\(what.prefix(1).uppercased())\(what.dropFirst()) ended without your answer"
            case .answered: return row.answer.map { "\($0.title) for \(what)" }
            }
        case .filesImported(let e):
            let dest = "~/\(e.spec.dest)"
            switch e.outcome {
            case .done: return "Copied from \(host.isRemote ? place : "your Mac") to \(dest)"
            case .failed(.outcomeUnknown): return "Copy to \(dest) not known to be in place"
            case .failed: return "Copy to \(dest) placed nothing"
            }
        default: return nil
        }
    }

    /// What a rule matches: `GET /v1 on api.example.com`, the tools of a model call, or the calls
    /// to a port of the Mac.
    private static func named(_ rule: Rule, on host: HostID) -> String {
        if rule.isServiceRule { return "\(ServiceRuleText.callsPhrase(rule)) of port \(rule.service) on \(place(of: host))" }
        switch rule.tool {
        case .none:
            let what = [rule.method, rule.path].filter { !$0.isEmpty }.joined(separator: " ")
            return what.isEmpty ? rule.host : "\(what) on \(rule.host)"
        case .any: return "every tool \(rule.host) runs itself"
        case .equals(let kind): return "the tool \(kind) \(rule.host) runs itself"
        case .versionedPrefix(let prefix): return "the tool \(prefix)… \(rule.host) runs itself"
        }
    }

    private static func ports(_ r: PortRange) -> String {
        r.first == r.last ? "port \(r.first)" : "ports \(r.first)–\(r.last)"
    }

    // MARK: The recorder and the disk tap

    private static func recorder(_ line: RecordLine) -> String? {
        let f = line.fields
        switch line.kind {
        case .gap:
            if let missing = f["missing"]?.whole ?? f["dropped"]?.whole {
                return "\(WorkbenchFormat.number(missing)) \(missing == 1 ? "line" : "lines") missing from the record"
            }
            guard let after = f["after"]?.whole else { return nil }
            return "Lines missing from the record after a source's line \(WorkbenchFormat.number(after))"
                + why(f["cause"]?.stringValue)
        case .diskGap: return "Changes on the disk may be missing" + why(f["reason"]?.stringValue)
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
                return "A source ended whole, after its line \(WorkbenchFormat.number(last))"
            default: return nil
            }
        case .caller:
            guard let session = f["session"]?.whole else { return nil }
            return "Session #\(session) was opened by \(f["path"]?.stringValue ?? "a program Ravine could not name")"
        case .keychainStore: return f["why"]?.stringValue.map { "Where the values of secrets are kept: \($0)" }
        default: return nil
        }
    }

    // MARK: The boundary

    private static func boundary(_ line: RecordLine, on place: HostID) -> String? {
        let f = line.fields
        func text(_ key: String) -> String? { f[key]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } }
        /// The host a request goes to, or the port of a service on the computer's host.
        let host = text("host") ?? f["port"]?.whole.flatMap { $0 == 0 ? nil : "port \($0) on \(Self.place(of: place))" }
        let request = host.map { "a request to \($0)" } ?? "a request"
        let reply = host.map { "a reply of \($0)" } ?? "a reply"
        let by = text("rule").map { " by \($0)" } ?? ""
        let reason = why(text("why"))
        switch line.kind {
        case .firstSeenHost: return host.map { "\($0) named for the first time" }
        case .lookup:
            guard let name = text("name") else { return nil }
            switch text("answer") {
            case "forwarded": return "Looked up \(name)"
            case "denied": return "Lookup of \(name) denied\(by)"
            case "refused": return "Lookup of \(name) refused"
            case "not_found": return "Looked up \(name): no such name"
            case "empty": return "Looked up \(name): no address"
            case "failed": return "Lookup of \(name) failed"
            case "malformed": return "A lookup that does not read"
            case "placeholder": return "Looked up \(name), which waits for your answer"
            default: return nil
            }
        case .handshakeFailed:
            let side = text("side") == "computer" ? "with the program inside, for" : "with"
            return host.map { "No encrypted connection \(side) \($0)\(reason)" }
        case .requestRefused:
            return text("why") == "denied-by-rule" ? "Denied \(request)\(by)" : "Refused \(request)\(reason)"
        case .foreignCredential: return "A credential that is not this computer's in \(request)"
        case .secretSwapped: return text("secret").map { "Put secret \($0) in \(request)" }
        case .placeholderSeen:
            if let more = f["more"]?.whole { return "\(more) more placeholders of secrets left in \(request)" }
            return text("secret").map { "The placeholder of secret \($0) left in \(request)\(reason)" }
        case .request:
            guard let method = text("method"), let path = text("path") else { return nil }
            return "\(method) \(path)" + (host.map { " to \($0)" } ?? "")
        case .replyRefused: return "Refused \(reply)\(reason)"
        case .requestBodyNotRead: return "The body of \(request) not read\(reason)"
        case .replyCut: return "Cut short \(reply)\(reason)"
        case .secretRemoved:
            if let more = f["more"]?.whole { return "Took \(more) more values of secrets out of \(reply)" }
            return text("secret").map { "Took the value of secret \($0) out of \(reply)" }
        case .reply: return f["status"]?.whole.map { "Reply \($0)" + (host.map { " of \($0)" } ?? "") }
        case .replyRewritten: return "Rewrote \(reply)\(reason)"
        case .websocket:
            let unread = [("sent", f["sent_not_read"]?.whole ?? 0), ("received", f["received_not_read"]?.whole ?? 0)]
                .filter { $0.1 > 0 }.map { "\(WorkbenchFormat.number($0.1)) \($0.0)" }
            return "WebSocket" + (host.map { " with \($0)" } ?? "") + " ended"
                + (unread.isEmpty ? "" : ", messages not read: \(unread.joined(separator: ", "))")
        case .held:
            let what = [text("method"), text("path")].compactMap { $0 }.joined(separator: " ")
            if !what.isEmpty { return "Held \(what)\(host.map { " to \($0)" } ?? "") for your answer" }
            guard let name = text("host") else { return "Held a connection for your answer" }
            let port = f["port"]?.whole.flatMap { $0 == 0 ? nil : ":\($0)" } ?? ""
            return "Held a connection to \(name)\(port) for your answer"
        case .holdEnded:
            switch text("how") {
            case "allowed-by-you": return "A held request went on: you allowed it"
            case "allowed-by-rule": return "A held request went on: a rule allows it"
            case "limit": return "A held request ended: no answer in time"
            case "closed": return "A held request ended: the program closed it"
            case "stopped": return "A held request ended: the computer was paused or stopped"
            case "rule": return "A held request ended: a rule denies it"
            case "you": return "A held request ended: you denied it"
            case let how?: return "A held request ended: \(plain(how))"
            case nil: return nil
            }
        case .yesSpent: return "Your yes was used by the request it allows"
        case .hostReconnected: return host.map { "Connected to \($0) again" }
        default: return nil
        }
    }

    // MARK: Reports

    /// What Ravine's kernel in the computer, and the programs' own model requests, say. These are
    /// reports: whoever shows them says so.
    private static func reported(_ line: RecordLine) -> String? {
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
                return words.isEmpty ? nil : "ran \(words.joined(separator: " "))"
            case "fork": return "\(process) started"
            case "exit": return "\(process) ended" + (f["exit_code"]?.whole.map { " with \($0)" } ?? "")
            case "ptrace", "memwrite": return "\(process) touched another process"
            default: return nil
            }
        case "file":
            let name = f["name"]?.stringValue ?? f["ino"]?.whole.map { "file \($0)" }
            guard let name, !op.isEmpty else { return nil }
            return "\(plain(op)) " + (f["old_name"]?.stringValue.map { "\($0) → " } ?? "") + name
        case "connection":
            guard let dst = f["dst"]?.stringValue, let port = f["dport"]?.whole else { return nil }
            return "\(op == "connect" ? "connected to" : "sent to") \(dst):\(port)"
        case "program_account":
            guard let fact = f["fact"]?.stringValue else { return nil }
            return ModelFactWords.text(fact.hasPrefix("program.") ? String(fact.dropFirst("program.".count)) : fact)
        default: return nil
        }
    }
}

/// One fact the boundary read of a model call (`engine/src/helper/decoders/facts.zig`), in words.
enum ModelFactWords {
    static func text(_ fact: String) -> String {
        if fact.hasPrefix("tool_call ") { return tool(fact) }
        if fact.hasPrefix("tool_declared ") { return "offers \(tool(fact))" }
        guard let equals = fact.firstIndex(of: "="), !fact[..<equals].contains(" ") else { return fact }
        let key = String(fact[..<equals])
        let value = TrafficFactParser.stringValue(prefix: "\(key)=", in: fact) ?? String(fact[fact.index(after: equals)...])
        switch key {
        case "model_asked": return value
        case "model_answered": return "\(value) answered"
        case "failure": return "failed: \(value)"
        case "reasoning_bytes": return "\(value) bytes of hidden reasoning"
        case _ where key.hasPrefix("tokens."): return "\(value) \(RecordLineWords.plain(String(key.dropFirst("tokens.".count)))) tokens"
        default: return "\(RecordLineWords.plain(key)): \(value)"
        }
    }

    /// `bash`, or `web_search, run by the provider`.
    private static func tool(_ fact: String) -> String {
        func field(_ key: String) -> String? {
            TrafficFactParser.toolField(key, in: fact).flatMap { $0.isEmpty ? nil : $0 }
        }
        let name = field("name") ?? field("kind") ?? "a tool"
        switch field("runs") {
        case "provider": return "\(name), run by the provider"
        case "unknown": return "\(name), of a kind Ravine does not know"
        default: return name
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
