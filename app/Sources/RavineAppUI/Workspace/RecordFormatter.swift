import AppKit
import RavineAppCore
import RavineClient

/// The pills that narrow the record. Each line is in exactly one besides All.
enum RecordPill: String, Hashable, Identifiable, CaseIterable, Sendable {
    case all, model, tool, files, network, control, reports, gaps, unreadable

    var id: String { rawValue }

    init(particle: ApertureParticleKind) {
        switch particle {
        case .model: self = .model
        case .tool: self = .tool
        case .file: self = .files
        case .host: self = .network
        case .report: self = .reports
        case .gap: self = .gaps
        case .unreadable: self = .unreadable
        }
    }

    static func of(_ row: PresentedRecordLine) -> RecordPill {
        switch row.kind {
        case .gap: return .gaps
        case .report: return .reports
        // A row is a line read: one the app cannot read is shown apart, never in a pill.
        case .fact, .opinion, .unreadable: break
        }
        switch row.line.kind {
        case .modelCall: return .model
        case .toolCall: return .tool
        case .fileChange: return .files
        case .hostReached: return .network
        case .event(let e):
            switch e {
            case .networkMode, .hostAllowed, .hostRevoked, .hostRead, .hostUnread, .secretHost, .linkRequested, .linkResolved,
                 .portOpening, .portState, .portClosed, .serviceGranted, .serviceRevoked:
                return .network
            default:
                return .control
            }
        case .service, .serviceCall, .headerSet, .headerRemoved, .serviceReconnected:
            return .network
        case .control, .gap, .diskGap, .silence, .report, .other, .mark, .caller, .keychainStore, .firstSeenHost, .lookup, .handshakeFailed,
             .requestRefused, .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
             .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten, .websocket,
             .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected, .hostNotReached, .requestCut, .network:
            return .control
        }
    }
}

/// What a line says, as one line of text, from its own fields only.
enum WorkspaceRecordText {
    /// Fields that say most about a line, shown first and without their name.
    static let leadKeys = ["path", "host", "model", "provider", "tool", "name", "status", "state", "mode", "text", "message", "reason"]

    /// The line in words, or its fields for a kind that has none.
    static func summary(_ line: RecordLine, on host: HostID = .local) -> String {
        phrase(line, on: host).text
    }

    static func phrase(_ line: RecordLine, on host: HostID = .local) -> RecordPhrase {
        RecordLineWords.phrase(of: line, on: host) ?? fieldPhrase(line)
    }

    private static func fieldPhrase(_ line: RecordLine) -> RecordPhrase {
        var parts: [RecordPhrase] = []
        switch line.kind {
        case .event(let e): parts.append("\(e.rawValue.replacingOccurrences(of: "_", with: " "))")
        case .other(let name):
            parts.append("\(line.kind == EpistemicClassifier.agentSummaryOfOldRecords ? "agent summary" : name)")
        case .diskGap, .silence, .mark, .caller, .keychainStore, .firstSeenHost, .lookup, .handshakeFailed,
             .requestRefused, .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
             .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten, .websocket,
             .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected, .hostNotReached, .requestCut, .network, .service, .serviceCall, .headerSet, .headerRemoved, .serviceReconnected:
            parts.append("\(line.kind.rawValue)")
        default: break
        }
        let keys = line.fields.keys.filter { $0 != "computer_id" }.sorted { a, b in
            let ia = leadKeys.firstIndex(of: a) ?? Int.max
            let ib = leadKeys.firstIndex(of: b) ?? Int.max
            return ia == ib ? a < b : ia < ib
        }
        for (index, key) in keys.enumerated() {
            guard let value = line.fields[key] else { continue }
            let text: RecordPhrase = "\(name: clip(scalar(value), 200))"
            if index == 0, leadKeys.contains(key) {
                parts.append(text)
            } else {
                parts.append("\(key)=\(text)")
            }
        }
        // Ravine's own words, for the recorder's gap only: never beside what a program inside said.
        if parts.isEmpty, EpistemicClassifier.classify(recordLine: line) == .gap { parts.append("Lines missing from the record") }
        guard let first = parts.first else { return "" }
        return parts.dropFirst().reduce(first) { $0 + "  " + $1 }.clipped(to: 600)
    }

    static func scalar(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .uint(let u): return String(u)
        case .double(let d): return String(d)
        case .string(let s): return s
        case .array, .object:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return "…" }
            return text
        }
    }

    private static func clip(_ s: String, _ limit: Int) -> String {
        s.count > limit ? String(s.prefix(limit)) + "…" : s
    }

    /// A fact or a report of something that failed, was refused or was denied.
    static func isAlert(_ line: RecordLine) -> Bool {
        if line.is == .fact, case .event(let e) = line.kind {
            if e == .callRefused { return true }
            if e == .operationFinished, case .object(let outcome)? = line.fields["outcome"],
               outcome["kind"]?.stringValue == "failed" {
                return true
            }
        }
        if line.kind == .hostReached, line.hostOutcome != .refused { return false }
        if line.fields["denied"]?.boolValue == true || ModelFactWords.unread(line) != nil { return true }
        if let status = line.fields["status"]?.stringValue?.lowercased(), ["denied", "failed", "refused", "error"].contains(status) {
            return true
        }
        return false
    }

    /// The stored line, indented, one string per text line.
    static func prettyLines(_ line: RecordLine) -> [String] {
        guard line.raw.utf8.count <= 256 * 1024,
              let object = try? JSONSerialization.jsonObject(with: Data(line.raw.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8)
        else { return [ShownText.json(line.raw)] }
        return ShownText.json(text).components(separatedBy: "\n")
    }
}

/// Formats record lines to match `ctlText`, `lineText`, `lineHTML`, and `fieldsOf` in `design/workbench/index.html`, supporting both workbench-shaped records and live engine events.
enum WorkbenchRecordFormatter {
    struct InspectorField: Equatable, Sendable {
        let key: String
        let value: String
        var isAlert: Bool = false
        var isSans: Bool = false
    }

    static func kindColumnTitle(_ row: PresentedRecordLine) -> String {
        switch row.kind {
        case .unreadable: return DesignCopy.KindLabel.unreadable
        case .gap: return DesignCopy.KindLabel.gap
        case .report: return DesignCopy.KindLabel.report
        case .fact, .opinion: break
        }
        switch row.line.kind {
        case .modelCall: return DesignCopy.KindLabel.modelCall
        case .toolCall: return DesignCopy.KindLabel.toolCall
        case .fileChange: return DesignCopy.KindLabel.fileChange
        case .hostReached: return DesignCopy.KindLabel.hostReached
        case .report: return DesignCopy.KindLabel.report
        case .gap, .diskGap, .silence: return row.line.isLoss ? DesignCopy.KindLabel.gap : DesignCopy.KindLabel.control
        case .control, .event, .other, .mark, .caller, .keychainStore, .firstSeenHost, .lookup, .handshakeFailed,
             .requestRefused, .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
             .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten, .websocket,
             .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected, .hostNotReached, .requestCut, .network, .service, .serviceCall, .headerSet, .headerRemoved, .serviceReconnected: return DesignCopy.KindLabel.control
        }
    }

    /// `port` is the port a line about one names by its row, when the line that opened it is held.
    static func controlText(_ line: RecordLine, on host: HostID = .local, port: OpenedPort? = nil) -> String {
        let f = line.fields
        if let action = f["action"]?.stringValue {
            switch action {
            case "checkpoint":
                let cp = f["checkpoint"].map(WorkspaceRecordText.scalar) ?? ""
                var out = "Checkpoint #\(cp) taken"
                if let name = line.label, !name.isEmpty { out += " · \(name)" }
                if let trigger = f["trigger"]?.stringValue {
                    if trigger == "before_restore" { out += " · before restore" }
                    else if trigger == "before_drop" { out += " · before drop" }
                }
                return out
            case "set_up": return "Set up"
            case "fork":
                let from = f["from"]?.stringValue ?? ""
                let at = f["at"].map(WorkspaceRecordText.scalar) ?? ""
                return "Forked from \(from) at #\(at)"
            case "allow_host": return "Allowed \(f["host"]?.stringValue ?? "")"
            case "revoke_host": return "Revoked \(f["host"]?.stringValue ?? "")"
            case "read_host": return "Turned reading on for \(f["host"]?.stringValue ?? "")"
            case "unread_host": return "Turned reading off for \(f["host"]?.stringValue ?? "")"
            case "set_mode":
                let mode = f["mode"]?.stringValue ?? ""
                let was = f["was"]?.stringValue
                return "Network mode set to \(mode)\(was.map { " (was \($0))" } ?? "")"
            case "attach_secret":
                let secret = f["secret"]?.stringValue ?? ""
                let env = f["env"]?.stringValue
                return "Attached secret \(secret)\(env.map { " as \($0)" } ?? "")"
            case "detach_secret":
                let secret = f["secret"]?.stringValue ?? ""
                let env = f["env"]?.stringValue
                return "Detached secret \(secret)\(env.map { " (\($0))" } ?? "")"
            case "open_port":
                let port = f["port"].map(WorkspaceRecordText.scalar) ?? ""
                let kind = f["kind"]?.stringValue.map(portKindWord)
                return "Opened port \(port)\(kind.map { " · \($0)" } ?? "")"
            case "close_port": return "Closed port \(f["port"].map(WorkspaceRecordText.scalar) ?? "")"
            case "drop": return "Dropped \(f["name"]?.stringValue ?? "")"
            case "grant_service", "revoke_service":
                guard let port = f["port"]?.uint64Value else { return WorkspaceRecordText.summary(line, on: host) }
                return RecordLineWords.reach(port, name: f["name"]?.stringValue, granted: action == "grant_service", on: host).text
            case "link_opened": return "Opened link in browser · \(f["host"]?.stringValue ?? "no plain host")"
            case "link_denied": return "Denied link · \(f["host"]?.stringValue ?? "no plain host")"
            case "pause": return "Paused"
            case "resume": return "Resumed"
            case "stop": return "Stopped"
            case "start": return "Started"
            case "restore":
                let cp = f["checkpoint"].map(WorkspaceRecordText.scalar) ?? ""
                let took = f["took"].map(WorkspaceRecordText.scalar)
                return "Restored to #\(cp)\(took.map { " · took #\($0) first" } ?? "")"
            default:
                return action
            }
        }
        if case .event(let event) = line.kind {
            switch event {
            case .computerCheckpoint:
                let cp = f["checkpoint"].map(WorkspaceRecordText.scalar) ?? ""
                let taken = line.taken ?? true
                var out = taken ? "Checkpoint #\(cp) taken" : "Restored to #\(cp)"
                if let name = line.label, !name.isEmpty { out += " · \(name)" }
                if let trigger = f["trigger"]?.stringValue {
                    if trigger == "before_restore" { out += " · before restore" }
                    else if trigger == "before_drop" { out += " · before drop" }
                }
                return out
            case .computerAdded:
                if let pc = f["parent_checkpoint"], pc != .null {
                    let name = f["name"]?.stringValue
                    let suffix = name.map { " \($0)" } ?? ""
                    return "Forked\(suffix) at #\(WorkspaceRecordText.scalar(pc))"
                }
                if let name = f["name"]?.stringValue, !name.isEmpty {
                    return "Set up \(name)"
                }
                return "Set up"
            case .operationStarted:
                let kind = (f["operation_kind"]?.stringValue ?? "").replacingOccurrences(of: "_", with: " ")
                let op = f["op"].map(WorkspaceRecordText.scalar)
                let idSuffix = op.map { " #\($0)" } ?? ""
                return kind.isEmpty ? "Operation\(idSuffix) started" : "Started \(kind)\(idSuffix)"
            case .operationFinished:
                let op = f["op"].map(WorkspaceRecordText.scalar)
                let idSuffix = op.map { " #\($0)" } ?? ""
                if case .object(let outcome)? = f["outcome"], outcome["kind"]?.stringValue == "failed" {
                    let msg = (outcome["message"] ?? outcome["data"])?.stringValue.map(RecordLineWords.plain)
                    let base = "Operation\(idSuffix) failed"
                    return msg.map { "\(base) · \($0)" } ?? base
                }
                return "Operation\(idSuffix) finished"
            case .computerEpochs:
                if let ack = f["acked_epoch"].map(WorkspaceRecordText.scalar),
                   let pol = f["policy_epoch"].map(WorkspaceRecordText.scalar) {
                    return "Policy epoch \(ack)/\(pol)"
                }
                return "Policy epoch updated"
            case .networkMode:
                return "Network mode set to \(f["mode"]?.stringValue ?? "")"
            case .hostAllowed:
                return "Allowed \(f["host"]?.stringValue ?? "")"
            case .hostRevoked:
                return "Revoked \(f["host"]?.stringValue ?? "")"
            case .hostRead:
                return "Turned reading on for \(f["host"]?.stringValue ?? "")"
            case .hostUnread:
                return "Turned reading off for \(f["host"]?.stringValue ?? "")"
            case .secretAttached:
                let env = f["env_var"]?.stringValue
                let s = f["secret"].map(WorkspaceRecordText.scalar) ?? ""
                return "Attached secret #\(s)\(env.map { " as \($0)" } ?? "")"
            case .secretDetached:
                let s = f["secret"].map(WorkspaceRecordText.scalar) ?? ""
                return "Detached secret #\(s)"
            case .portOpening:
                let p = f["guest_port"].map(WorkspaceRecordText.scalar) ?? ""
                // The number of its row, by which the lines that follow name it.
                let row = f["id"].map { " · #\(WorkspaceRecordText.scalar($0))" } ?? ""
                if line.portKind == .preview { return "Opening the preview\(row)" }
                let k = line.portKind.map { portKindWord($0.rawValue) }
                return "Opening port \(p)\(k.map { " · \($0)" } ?? "")\(row)"
            case .portClosed:
                return "Closed \(port?.text ?? "the port opened as #\(f["port"].map(WorkspaceRecordText.scalar) ?? "")")"
            case .portState:
                guard let port, let state = f["state"]?.stringValue else { return WorkspaceRecordText.summary(line, on: host) }
                return "\(port.text.prefix(1).uppercased())\(port.text.dropFirst()) is \(RecordLineWords.plain(state))"
            case .computerState:
                switch f["state"]?.stringValue {
                // A resume and a restore end in this state too.
                case "running": return "Running"
                case "paused": return DesignCopy.StateWord.paused(f["pause_cause"]?.stringValue.flatMap(PauseCause.init(rawValue:)))
                case "stopped": return "Stopped"
                case let state?: return state.replacingOccurrences(of: "_", with: " ").capitalized
                default: return WorkspaceRecordText.summary(line, on: host)
                }
            case .computerDropped:
                return "Dropped"
            case .linkResolved:
                switch f["outcome"]?.stringValue {
                // Whether the browser then opened is not in the line.
                case "approved": return "Approved link"
                case "denied": return "Denied link"
                // It was not answered, or its port could not be opened.
                case "expired": return "Link closed without being opened"
                case "cancelled": return "Link withdrawn, not answered"
                default: return WorkspaceRecordText.summary(line, on: host)
                }
            default:
                break
            }
        }
        return WorkspaceRecordText.summary(line, on: host)
    }

    /// The words of a row, with the names in them.
    static func phrase(_ row: PresentedRecordLine, on host: HostID, port: OpenedPort?, takenBack: AskAction? = nil) -> RecordPhrase {
        let line = row.line
        if let takenBack, let words = RecordLineWords.takenBack(takenBack, by: line, on: host) { return words }
        let f = line.fields
        let words = WorkspaceRecordText.phrase(line, on: host)
        /// ` request 2`, for a line of a model call that says which.
        let request: RecordPhrase = f["request"].map { " request \(WorkspaceRecordText.scalar($0))" } ?? ""
        switch row.kind {
        case .report: return reportPhrase(line, on: host) + " unverified report"
        case .gap: return "record gap \(words)"
        case .unreadable: return "unreadable \(name: f["bytes"]?.stringValue ?? line.raw)"
        case .fact, .opinion: break
        }
        switch line.kind {
        case .fileChange where RecordLineWords.phrase(of: line, on: host) != nil: return words
        case .modelCall where RecordLineWords.phrase(of: line, on: host) != nil, .toolCall where f["fact"] != nil:
            return words + request
        case .modelCall:
            let side = f["side"]?.stringValue ?? ""
            if side == "request" || (side.isEmpty && f["model"] != nil) {
                return "\(name: f["model"]?.stringValue ?? "model")" + request
            }
            return "reply \(f["status"].map(WorkspaceRecordText.scalar) ?? "")" + request
        case .toolCall:
            let tool: RecordPhrase = "\(name: f["tool"]?.stringValue ?? "tool")"
            let target = f["command"]?.stringValue ?? f["path"]?.stringValue ?? ""
            return target.isEmpty ? tool : tool + " \(name: target)"
        case .fileChange:
            let old: RecordPhrase = (f["old_path"]?.stringValue).map { "\(name: $0) " } ?? ""
            return "\(f["op"]?.stringValue ?? "change") \(old)\(name: f["path"]?.stringValue ?? "")"
        case .hostReached:
            return hostPhrase(line)
        // Lines of these kinds read as the record holds them, by their fields.
        case .control, .event, .other, .diskGap, .silence, .mark, .caller, .keychainStore, .firstSeenHost, .lookup, .handshakeFailed,
             .requestRefused, .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
             .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten, .websocket,
             .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected, .hostNotReached, .requestCut, .network, .service, .serviceCall, .headerSet, .headerRemoved, .serviceReconnected:
            let text = controlText(line, on: host, port: port)
            return text == words.text ? words : "\(text)"
        case .report: return reportPhrase(line, on: host) + " unverified report"
        case .gap: return "record gap \(words)"
        }
    }

    /// `api.example.com reached`, `… refused`, or `Did not reach db.example.com: host out of reach`, as the
    /// boundary's own line says it of a request it let go.
    private static func hostPhrase(_ line: RecordLine) -> RecordPhrase {
        let host = line.reachedHost ?? ""
        return switch line.hostOutcome {
        case .reached: "\(name: host) reached"
        case .refused: "\(name: host) refused"
        case .failed(let why): "Did not reach \(name: host): \(RecordLineWords.plain(why))"
        }
    }

    /// The words of a line, each stretch with what it is: a name a program or a server chose is set in mono.
    static func runs(
        of row: PresentedRecordLine, on host: HostID = .local, port: OpenedPort? = nil, takenBack: AskAction? = nil
    ) -> [RowContent.Run] {
        var out: [RowContent.Run] = []

        func append(_ text: String, _ tone: RowContent.Tone = .ink, mono: Bool = false, medium: Bool = false) {
            guard !text.isEmpty else { return }
            var run = RowContent.Run(text: text, tone: tone, mono: mono, medium: medium)
            if let last = out.last, last.tone == tone, last.mono == mono, last.medium == medium {
                out.removeLast()
                run.text = last.text + text
            }
            out.append(run)
        }

        let line = row.line
        let f = line.fields

        if let takenBack, let words = RecordLineWords.takenBack(takenBack, by: line, on: host) {
            for piece in words.pieces { append(piece.text, mono: piece.isName) }
            return out
        }

        /// `text`, with the names in it set as those of files are when it is the line's own words.
        func appendWords(_ text: String) {
            guard let phrase = RecordLineWords.phrase(of: line, on: host), phrase.text == text else {
                return append(text)
            }
            for piece in phrase.pieces { append(piece.text, mono: piece.isName) }
        }

        switch row.kind {
        case .report:
            let text = reportText(line, on: host)
            append("\u{201C}\(text)\u{201D}", .ink2)
            let src = f["source"]?.stringValue ?? sourceWord(line.source)
            if !src.isEmpty { append(" · \(src)", .ink3) }
            return out
        case .gap:
            if let count = f["count"]?.uint64Value, let src = f["source"]?.stringValue {
                append("\(WorkbenchFormat.number(count)) lines missing from \(src)")
                if let why = f["why"]?.stringValue, !why.isEmpty {
                    append(" · \(why)", .ink3)
                }
            } else {
                append(WorkspaceRecordText.summary(line, on: host))
            }
            return out
        case .unreadable:
            append(ShownText.inRow(f["bytes"]?.stringValue ?? line.raw), mono: true)
            return out
        case .opinion:
            append(WorkspaceRecordText.summary(line, on: host))
            return out
        case .fact:
            break
        }

        switch line.kind {
        case .fileChange where RecordLineWords.phrase(of: line, on: host) != nil:
            appendWords(WorkspaceRecordText.summary(line, on: host))
        case .modelCall where RecordLineWords.phrase(of: line, on: host) != nil:
            appendWords(WorkspaceRecordText.summary(line, on: host))
            if let req = f["request"].map(WorkspaceRecordText.scalar) { append(" · request \(req)", .ink3) }
        case .toolCall where f["fact"] != nil:
            appendWords(WorkspaceRecordText.summary(line, on: host))
        case .modelCall:
            let side = f["side"]?.stringValue ?? ""
            let req = f["request"].map(WorkspaceRecordText.scalar)
            if side == "request" || (side.isEmpty && f["status"] == nil && f["model"] != nil) {
                let model = (f["model"]?.stringValue).map(ShownText.inRow) ?? WorkspaceRecordText.summary(line, on: host)
                append(model)
                var tail: [String] = []
                if let req { tail.append("request \(req)") }
                if let provider = f["provider"]?.stringValue, !provider.isEmpty { tail.append(provider) }
                if !tail.isEmpty { append(" · \(tail.joined(separator: " · "))", .ink3) }
            } else if side == "reply" || f["status"] != nil {
                let status = f["status"].map(WorkspaceRecordText.scalar) ?? ""
                append("reply \(status)")
                var tail: [String] = []
                if let req { tail.append("request \(req)") }
                if let tc = f["tool_calls"]?.uint64Value, tc > 0 {
                    tail.append("\(tc) tool call\(tc == 1 ? "" : "s")")
                }
                if !tail.isEmpty { append(" · \(tail.joined(separator: " · "))", .ink3) }
            } else {
                append(WorkspaceRecordText.summary(line, on: host))
            }
        case .toolCall:
            let tool = ShownText.inRow(f["tool"]?.stringValue ?? "tool")
            let target = ShownText.inRow(f["command"]?.stringValue ?? f["path"]?.stringValue ?? "")
            let side = f["side"]?.stringValue ?? ""
            if side == "reply" || f["exit"] != nil {
                append(tool)
                if let exit = f["exit"].map(WorkspaceRecordText.scalar) {
                    append(" · exit \(exit)", .ink3)
                }
                if !target.isEmpty {
                    append(" · ", .ink3)
                    append(target, .ink3, mono: true)
                }
            } else {
                append(tool)
                if !target.isEmpty {
                    append(" · ")
                    append(target, mono: true)
                }
            }
        case .fileChange:
            let op = f["op"]?.stringValue ?? "change"
            let path = ShownText.inRow(f["path"]?.stringValue ?? "")
            if op == "rename", let oldPath = (f["old_path"]?.stringValue).map(ShownText.inRow) {
                append("rename ")
                append(oldPath, mono: true)
                append(" → ", .ink3)
                append(path, mono: true)
            } else {
                append("\(op) ")
                append(path, mono: true)
            }
        case .hostReached:
            if case .failed = line.hostOutcome {
                for piece in hostPhrase(line).pieces { append(piece.text, mono: piece.isName) }
                break
            }
            let host = line.reachedHost ?? ""
            let denied = line.hostOutcome == .refused
            append(host, mono: true)
            if denied {
                append(" ")
                append("refused", .carmine, medium: true)
                if let rule = f["rule"]?.stringValue, !rule.isEmpty {
                    append(" · \(rule)", .ink3)
                } else if let why = f["why"]?.stringValue, !why.isEmpty {
                    append(" · \(RecordLineWords.plain(why))", .ink3)
                }
            } else {
                append(" reached", .ink3)
            }
        case .control, .event, .other, .diskGap, .silence, .mark, .caller, .keychainStore, .firstSeenHost, .lookup, .handshakeFailed,
             .requestRefused, .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
             .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten, .websocket,
             .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected, .hostNotReached, .requestCut, .network, .service, .serviceCall, .headerSet, .headerRemoved, .serviceReconnected:
            appendWords(controlText(line, on: host, port: port))
            if line.kind == .serviceCall, f["by"]?.stringValue == "you" {
                // The call's own words already say "by you".
            } else if let by = f["by"]?.stringValue {
                append(" · \(by == "you" ? "by you" : "by Ravine")", .ink3)
            }
        case .report, .gap:
            append(WorkspaceRecordText.summary(line, on: host))
        }
        return out
    }

    /// What a program inside says in a report, or its report in words.
    private static func reportPhrase(_ line: RecordLine, on host: HostID) -> RecordPhrase {
        (line.fields["text"]?.stringValue).map { "\(name: $0)" } ?? WorkspaceRecordText.phrase(line, on: host)
    }

    private static func reportText(_ line: RecordLine, on host: HostID) -> String { reportPhrase(line, on: host).text }

    static func inspectorFields(_ row: PresentedRecordLine) -> [InspectorField] {
        fields(of: row).map {
            // A report's text is shown already, as its row has it.
            let value = row.kind == .report && $0.key == "text" ? $0.value : ShownText.escaped($0.value)
            return InspectorField(key: $0.key, value: value, isAlert: $0.isAlert, isSans: $0.isSans)
        }
    }

    private static func fields(of row: PresentedRecordLine) -> [InspectorField] {
        let line = row.line
        let f = line.fields
        switch row.kind {
        case .report:
            var items: [InspectorField] = []
            items.append(InspectorField(key: "source", value: f["source"]?.stringValue ?? sourceWord(line.source)))
            items.append(InspectorField(key: "text", value: reportText(line, on: .local), isSans: true))
            return items
        case .gap:
            var items: [InspectorField] = []
            if let src = f["source"]?.stringValue { items.append(InspectorField(key: "source", value: src)) }
            if let from = f["from"]?.uint64Value { items.append(InspectorField(key: "from", value: WorkbenchFormat.number(from))) }
            if let count = f["count"]?.uint64Value { items.append(InspectorField(key: "count", value: WorkbenchFormat.number(count))) }
            if let why = f["why"]?.stringValue { items.append(InspectorField(key: "why", value: why, isSans: true)) }
            if items.isEmpty {
                return line.fields.sorted { $0.key < $1.key }.map { InspectorField(key: $0.key, value: WorkspaceRecordText.scalar($0.value)) }
            }
            return items
        case .unreadable:
            return [InspectorField(key: "bytes", value: f["bytes"]?.stringValue ?? line.raw)]
        case .fact, .opinion:
            break
        }
        switch line.kind {
        case .modelCall where RecordLineWords.phrase(of: line) != nil, .toolCall where f["fact"] != nil:
            return allFields(line)
        case .fileChange:
            var items: [InspectorField] = []
            if let op = f["op"]?.stringValue { items.append(InspectorField(key: "op", value: op)) }
            if let path = f["path"]?.stringValue { items.append(InspectorField(key: "path", value: path)) }
            if let old = f["old_path"]?.stringValue { items.append(InspectorField(key: "old_path", value: old)) }
            if line.removesFile {
                items.append(InspectorField(key: "size", value: "—"))
            } else if let size = f["size"]?.uint64Value {
                items.append(InspectorField(key: "size", value: "\(WorkbenchFormat.number(size)) B"))
            }
            if let commit = f["commit"]?.uint64Value {
                items.append(InspectorField(key: "commit", value: WorkbenchFormat.number(commit)))
            }
            if let ino = f["ino"]?.uint64Value {
                let gen = f["gen"].map(WorkspaceRecordText.scalar) ?? "0"
                items.append(InspectorField(key: "ino·gen", value: "\(WorkbenchFormat.number(ino)) · \(gen)"))
            }
            return items
        case .hostReached:
            var items: [InspectorField] = []
            if let host = line.reachedHost { items.append(InspectorField(key: "host", value: host)) }
            if let way = f["way"]?.stringValue { items.append(InspectorField(key: "way", value: way)) }
            if let out = f["bytes_out"]?.uint64Value { items.append(InspectorField(key: "↑ out", value: WorkbenchFormat.bytes(out))) }
            if let inc = f["bytes_in"]?.uint64Value { items.append(InspectorField(key: "↓ in", value: WorkbenchFormat.bytes(inc))) }
            if case .failed(let why) = line.hostOutcome {
                items.append(InspectorField(key: "not reached", value: RecordLineWords.plain(why)))
            } else if f["denied"]?.boolValue == true {
                let named = f["rule"]?.stringValue ?? ""
                let rule = named.isEmpty ? RecordLineWords.plain(f["why"]?.stringValue ?? "") : named
                items.append(InspectorField(key: "refused", value: rule.isEmpty ? "yes" : "yes · \(rule)", isAlert: true))
            }
            return items
        case .modelCall:
            var items: [InspectorField] = []
            let side = f["side"]?.stringValue ?? ""
            if !side.isEmpty { items.append(InspectorField(key: "side", value: side)) }
            if let conv = TrafficFactParser.conversation(in: f) {
                let req = TrafficFactParser.requestIndex(in: f) ?? ""
                items.append(InspectorField(key: "id·request", value: req.isEmpty ? conv : "\(conv) · \(req)"))
            }
            if side == "request" {
                var parts: [String] = []
                if let p = f["provider"]?.stringValue { parts.append(p) }
                if let m = f["model"]?.stringValue { parts.append(m) }
                if let out = f["bytes_out"]?.uint64Value { parts.append("↑ \(WorkbenchFormat.bytes(out))") }
                if !parts.isEmpty { items.append(InspectorField(key: "fact", value: parts.joined(separator: " · "))) }
            } else if side == "reply" || f["status"] != nil {
                var parts: [String] = []
                if let st = f["status"].map(WorkspaceRecordText.scalar) { parts.append("status \(st)") }
                if let ti = f["tokens_in"]?.uint64Value { parts.append("\(WorkbenchFormat.tokens(ti)) in") }
                if let to = f["tokens_out"]?.uint64Value { parts.append("\(WorkbenchFormat.tokens(to)) out") }
                if let ms = f["ms"]?.uint64Value ?? f["duration_ms"]?.uint64Value { parts.append(WorkbenchFormat.durationMs(ms)) }
                if let tc = f["tool_calls"]?.uint64Value, tc > 0 { parts.append("\(tc) tool call\(tc == 1 ? "" : "s")") }
                if !parts.isEmpty { items.append(InspectorField(key: "fact", value: parts.joined(separator: " · "))) }
            }
            if items.isEmpty {
                return line.fields.sorted { $0.key < $1.key }.map { InspectorField(key: $0.key, value: WorkspaceRecordText.scalar($0.value)) }
            }
            return items
        case .toolCall:
            var items: [InspectorField] = []
            let side = f["side"]?.stringValue ?? ""
            if !side.isEmpty { items.append(InspectorField(key: "side", value: side)) }
            if let conv = TrafficFactParser.conversation(in: f) {
                let req = TrafficFactParser.requestIndex(in: f) ?? ""
                items.append(InspectorField(key: "id·request", value: req.isEmpty ? conv : "\(conv) · \(req)"))
            }
            let tool = TrafficFactParser.tool(in: f) ?? ""
            let target = f["command"]?.stringValue ?? f["path"]?.stringValue ?? ""
            if side == "reply" || f["exit"] != nil {
                var parts: [String] = []
                if let exit = f["exit"].map(WorkspaceRecordText.scalar) { parts.append("exit \(exit)") }
                if let ms = f["ms"]?.uint64Value ?? f["duration_ms"]?.uint64Value { parts.append(WorkbenchFormat.durationMs(ms)) }
                if !target.isEmpty { parts.append(target) }
                if !parts.isEmpty { items.append(InspectorField(key: "fact", value: parts.joined(separator: " · "))) }
            } else {
                let parts = [tool, target].filter { !$0.isEmpty }
                if !parts.isEmpty { items.append(InspectorField(key: "fact", value: parts.joined(separator: " · "))) }
            }
            if items.isEmpty {
                return line.fields.sorted { $0.key < $1.key }.map { InspectorField(key: $0.key, value: WorkspaceRecordText.scalar($0.value)) }
            }
            return items
        default:
            return allFields(line)
        }
    }

    private static func allFields(_ line: RecordLine) -> [InspectorField] {
        line.fields
            .filter { $0.key != "computer_id" && $0.value != .null }
            .sorted { $0.key < $1.key }
            .map { InspectorField(key: $0.key, value: WorkspaceRecordText.scalar($0.value)) }
    }

    private static func portKindWord(_ raw: String) -> String {
        switch raw {
        case "oneshot_callback": DesignCopy.PortKindLabel.oneshot_callback
        case "preview": DesignCopy.PortKindLabel.preview
        default: DesignCopy.PortKindLabel.forward
        }
    }

    private static func sourceWord(_ source: RecordSource) -> String {
        switch source {
        case .engineEvent: "engine"
        case .outside(let name): name
        case .inside(let name): name
        }
    }

    /// The matcher's opinion of one inspected record line, as the presenter returns it alongside
    /// the line (`reports-matched-to-facts`, `never-shown-as-a-fact`).
    static func opinionFields(for row: PresentedRecordLine, verdict: MatcherOpinion.Verdict?) -> [InspectorField] {
        guard let verdict else { return [] }
        switch row.kind {
        case .report:
            switch verdict {
            case .reportMatched:
                return [InspectorField(key: "matcher", value: "matched · still unverified", isSans: true)]
            case .reportMismatch:
                return [InspectorField(key: "matcher", value: "MISMATCH · disagrees with facts", isAlert: true, isSans: true)]
            case .reportUnverified(let reason):
                return [InspectorField(key: "matcher", value: "unverified · \(reason)", isSans: true)]
            case .other(let raw):
                return [InspectorField(key: "matcher", value: raw, isSans: true)]
            case .factMatched, .factUnattributed, .factUnverifiedTouched:
                return []
            }
        case .fact:
            switch verdict {
            case .factMatched(let run):
                return [InspectorField(key: "matcher", value: "attributed to run \(run) · opinion, not fact", isSans: true)]
            case .factUnattributed(let reason):
                return [InspectorField(key: "matcher", value: "unattributed · \(reason)", isSans: true)]
            case .factUnverifiedTouched:
                return [InspectorField(key: "matcher", value: "unverified process touched", isAlert: true, isSans: true)]
            case .other(let raw):
                return [InspectorField(key: "matcher", value: raw, isSans: true)]
            case .reportMatched, .reportMismatch, .reportUnverified:
                return []
            }
        case .gap, .opinion, .unreadable:
            return []
        }
    }

    /// Reads the matcher verdict directly from `PresenterInspectedLine.opinion`.
    static func opinionFields(for row: PresentedRecordLine, inspected: PresenterInspectedLine?) -> [InspectorField] {
        opinionFields(for: row, verdict: inspected?.opinion)
    }
}

enum RecordIntegrity {
    static func isTampered(seq: UInt64, failedFrom: UInt64?) -> Bool {
        failedFrom.map { seq >= $0 } ?? false
    }
}
