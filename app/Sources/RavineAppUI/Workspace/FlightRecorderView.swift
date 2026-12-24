import AppKit
import CoreText
import RavineAppCore
import RavineClient
import SwiftUI

/// The badge of a kind that is not a fact: `UNVERIFIED REPORT`, `OPINION`, `RECORD GAP`.
struct WorkspaceKindBadge: View {
    let spec: EpistemicVisualSpec

    var body: some View {
        if let text = spec.badgeText {
            StatusBadge(text: text, tone: Self.tone(spec.kind), mono: false)
        }
    }

    static func tone(_ kind: EpistemicKind) -> StatusBadge.Tone {
        switch kind {
        case .fact, .report: .neutral
        case .opinion: .opinion
        case .gap: .attention
        case .unreadable: .neutral
        }
    }
}

// MARK: - Lines as text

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
    /// The width of the widest of `lines` at `advance` per character, rounded up.
    static func width(of lines: [String], advance: CGFloat) -> CGFloat {
        var widest = 0
        for line in lines {
            var columns = 0
            for scalar in line.unicodeScalars where scalar.properties.generalCategory != .nonspacingMark {
                columns += isWide(scalar) ? 2 : 1
            }
            widest = max(widest, columns)
        }
        return ceil(CGFloat(widest) * advance) + 1
    }

    /// Whether a character takes two columns of a monospaced font: Hangul, the Chinese and Japanese blocks, full-width forms and pictographs.
    private static func isWide(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
             0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x20000...0x3FFFD:
            true
        default:
            false
        }
    }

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

// MARK: - Workbench Record Line Formatting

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

    /// The words of a row, as VoiceOver reads them.
    static func plainText(_ row: PresentedRecordLine, on host: HostID = .local, port: OpenedPort? = nil) -> String {
        phrase(row, on: host, port: port).text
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

    static func attributedSummary(
        _ row: PresentedRecordLine,
        on host: HostID = .local,
        port: OpenedPort? = nil,
        takenBack: AskAction? = nil,
        sans: NSFont,
        sansMedium: NSFont,
        sansItalic: NSFont,
        mono: NSFont,
        palette: Palette
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let ink = palette.nsInk
        let ink2 = palette.nsInk2
        let ink3 = palette.nsInk3
        let carmine = palette.nsCarmine

        func append(_ s: String, font: NSFont, color: NSColor) {
            guard !s.isEmpty else { return }
            out.append(NSAttributedString(string: s, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
            ]))
        }

        let line = row.line
        let f = line.fields

        if let takenBack, let words = RecordLineWords.takenBack(takenBack, by: line, on: host) {
            for piece in words.pieces { append(piece.text, font: piece.isName ? mono : sans, color: ink) }
            return out
        }

        /// `text`, with the names in it set as those of files are when it is the line's own words.
        func appendWords(_ text: String) {
            guard let phrase = RecordLineWords.phrase(of: line, on: host), phrase.text == text else {
                return append(text, font: sans, color: ink)
            }
            for piece in phrase.pieces { append(piece.text, font: piece.isName ? mono : sans, color: ink) }
        }

        switch row.kind {
        case .report:
            let text = reportText(line, on: host)
            append("\u{201C}\(text)\u{201D}", font: sansItalic, color: ink2)
            let src = f["source"]?.stringValue ?? sourceWord(line.source)
            if !src.isEmpty { append(" · \(src)", font: sansItalic, color: ink3) }
            return out
        case .gap:
            if let count = f["count"]?.uint64Value, let src = f["source"]?.stringValue {
                append("\(WorkbenchFormat.number(count)) lines missing from \(src)", font: sans, color: ink)
                if let why = f["why"]?.stringValue, !why.isEmpty {
                    append(" · \(why)", font: sans, color: ink3)
                }
            } else {
                append(WorkspaceRecordText.summary(line, on: host), font: sans, color: ink)
            }
            return out
        case .unreadable:
            append(ShownText.inRow(f["bytes"]?.stringValue ?? line.raw), font: mono, color: ink)
            return out
        case .opinion:
            append(WorkspaceRecordText.summary(line, on: host), font: sans, color: palette.nsOpinionText)
            return out
        case .fact:
            break
        }

        switch line.kind {
        case .fileChange where RecordLineWords.phrase(of: line, on: host) != nil:
            appendWords(WorkspaceRecordText.summary(line, on: host))
        case .modelCall where RecordLineWords.phrase(of: line, on: host) != nil:
            appendWords(WorkspaceRecordText.summary(line, on: host))
            if let req = f["request"].map(WorkspaceRecordText.scalar) { append(" · request \(req)", font: sans, color: ink3) }
        case .toolCall where f["fact"] != nil:
            appendWords(WorkspaceRecordText.summary(line, on: host))
        case .modelCall:
            let side = f["side"]?.stringValue ?? ""
            let req = f["request"].map(WorkspaceRecordText.scalar)
            if side == "request" || (side.isEmpty && f["status"] == nil && f["model"] != nil) {
                let model = (f["model"]?.stringValue).map(ShownText.inRow) ?? WorkspaceRecordText.summary(line, on: host)
                append(model, font: sans, color: ink)
                var tail: [String] = []
                if let req { tail.append("request \(req)") }
                if let provider = f["provider"]?.stringValue, !provider.isEmpty { tail.append(provider) }
                if !tail.isEmpty { append(" · \(tail.joined(separator: " · "))", font: sans, color: ink3) }
            } else if side == "reply" || f["status"] != nil {
                let status = f["status"].map(WorkspaceRecordText.scalar) ?? ""
                append("reply \(status)", font: sans, color: ink)
                var tail: [String] = []
                if let req { tail.append("request \(req)") }
                if let tc = f["tool_calls"]?.uint64Value, tc > 0 {
                    tail.append("\(tc) tool call\(tc == 1 ? "" : "s")")
                }
                if !tail.isEmpty { append(" · \(tail.joined(separator: " · "))", font: sans, color: ink3) }
            } else {
                append(WorkspaceRecordText.summary(line, on: host), font: sans, color: ink)
            }
        case .toolCall:
            let tool = ShownText.inRow(f["tool"]?.stringValue ?? "tool")
            let target = ShownText.inRow(f["command"]?.stringValue ?? f["path"]?.stringValue ?? "")
            let side = f["side"]?.stringValue ?? ""
            if side == "reply" || f["exit"] != nil {
                append(tool, font: sans, color: ink)
                if let exit = f["exit"].map(WorkspaceRecordText.scalar) {
                    append(" · exit \(exit)", font: sans, color: ink3)
                }
                if !target.isEmpty {
                    append(" · ", font: sans, color: ink3)
                    append(target, font: mono, color: ink3)
                }
            } else {
                append(tool, font: sans, color: ink)
                if !target.isEmpty {
                    append(" · ", font: sans, color: ink)
                    append(target, font: mono, color: ink)
                }
            }
        case .fileChange:
            let op = f["op"]?.stringValue ?? "change"
            let path = ShownText.inRow(f["path"]?.stringValue ?? "")
            if op == "rename", let oldPath = (f["old_path"]?.stringValue).map(ShownText.inRow) {
                append("rename ", font: sans, color: ink)
                append(oldPath, font: mono, color: ink)
                append(" → ", font: sans, color: ink3)
                append(path, font: mono, color: ink)
            } else {
                append("\(op) ", font: sans, color: ink)
                append(path, font: mono, color: ink)
            }
        case .hostReached:
            if case .failed = line.hostOutcome {
                for piece in hostPhrase(line).pieces { append(piece.text, font: piece.isName ? mono : sans, color: ink) }
                break
            }
            let host = line.reachedHost ?? ""
            let denied = line.hostOutcome == .refused
            append(host, font: mono, color: ink)
            if denied {
                append(" ", font: sans, color: ink)
                append("refused", font: sansMedium, color: carmine)
                if let rule = f["rule"]?.stringValue, !rule.isEmpty {
                    append(" · \(rule)", font: sans, color: ink3)
                } else if let why = f["why"]?.stringValue, !why.isEmpty {
                    append(" · \(RecordLineWords.plain(why))", font: sans, color: ink3)
                }
            } else {
                append(" reached", font: sans, color: ink3)
            }
        case .control, .event, .other, .diskGap, .silence, .mark, .caller, .keychainStore, .firstSeenHost, .lookup, .handshakeFailed,
             .requestRefused, .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
             .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten, .websocket,
             .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected, .hostNotReached, .requestCut, .network, .service, .serviceCall, .headerSet, .headerRemoved, .serviceReconnected:
            appendWords(controlText(line, on: host, port: port))
            if line.kind == .serviceCall, f["by"]?.stringValue == "you" {
                // The call's own words already say "by you".
            } else if let by = f["by"]?.stringValue {
                append(" · \(by == "you" ? "by you" : "by Ravine")", font: sans, color: ink3)
            }
        case .report, .gap:
            append(WorkspaceRecordText.summary(line, on: host), font: sans, color: ink)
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

    /// The matcher's opinion of one inspected record line, from what is held of its own computer's
    /// opinions (`reports-matched-to-facts`, `never-shown-as-a-fact`): each computer numbers its
    /// lines from one.
    static func opinionFields(for row: PresentedRecordLine, held: [UInt64: LoadState<OpinionLog>]) -> [InspectorField] {
        guard case .computer(let id) = row.line.computer, let verdict = held[id]?.value?.about(row.line) else { return [] }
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
}

// MARK: - Record lens

/// A computer's record, scoped to live or to the receipt open: for a receipt that starts on a computer this one was forked from, the lines of each computer on the way come first, each named by the record it is of.
struct RecorderNavigation: Equatable {
    enum Action: Equatable {
        /// The line `seq` of computer `of`, this one unless its record has no such line in the span.
        case jump(UInt64, of: UInt64? = nil)
        case filter(ApertureParticleKind)
        case newest
        case step(Int)
    }

    let id: UUID
    let action: Action

    init(id: UUID = UUID(), action: Action) {
        self.id = id
        self.action = action
    }
}

struct FlightRecorderView: View {
    let store: RavineStore
    let computerId: UInt64
    let scope: ComputerScope
    var sharedSpan: WorkspaceSpan? = nil
    var isActive: Bool = true
    var navigation: RecorderNavigation? = nil
    var externalSearch: String? = nil
    var allowedKinds: Set<RecordKindFilter>? = nil
    var showsInspector: Bool = true
    var foldToggleTrigger: UUID? = nil
    var onSelectionSpanChange: (@MainActor (SelectedRecordTimeSpan?) -> Void)? = nil
    var onRecordCountChange: (@MainActor (Int) -> Void)? = nil
    var onOpenInspector: (@MainActor () -> Void)? = nil
    var onCloseInspector: (@MainActor () -> Void)? = nil
    var onJumpToDiff: (@MainActor (String) -> Void)? = nil
    var onJumpToNetwork: (@MainActor (String) -> Void)? = nil
    var onJumpToTraffic: (@MainActor (RecordLineID) -> Void)? = nil
    var onClearFilters: (@MainActor () -> Void)? = nil
    var onShowReports: (@MainActor () -> Void)? = nil
    var reportCount: UInt64 = 0

    @State private var pill: RecordPill = .all
    @State private var selection: RecordLineID?
    @State private var unfoldedKeys: Set<String> = []
    @State private var model = RecorderModel.empty
    @State private var diskBrowser = RecordDiskBrowser()
    @State private var mergeCache = LastValueCache<DiskMergeKey, MergedDiskSpan>()
    @State private var frozenSpan: WorkspaceSpan?
    @State private var frozenKey: RecorderKey?
    @State private var pendingNavigation: RecorderNavigation?
    @State private var reveal: UUID?
    @State private var unreadableReveal: RecordLineID?
    @Environment(\.fleetHost) private var fleetHost
    @Environment(\.palette) private var palette
    @Environment(\.shellState) private var shell
    @Environment(\.shellEscape) private var shellEscape
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    private var effectiveSearch: String {
        (externalSearch ?? "").trimmingCharacters(in: .whitespaces)
    }

    private var effectiveAllowedKinds: Set<RecordKindFilter>? {
        guard let allowedKinds else { return nil }
        if allowedKinds.count == RecordKindFilter.allCases.count { return nil }
        return allowedKinds
    }

    var body: some View {
        let span: WorkspaceSpan = if !isActive, let frozenSpan {
            frozenSpan
        } else {
            sharedSpan ?? WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
        }
        let log = span.state?.value
        let activeMissing = activeFilterMissing(log: log, span: span)
        let ancestorCut = ancestorIsCut(span: span)
        let diskContext = makeDiskContext(span: span)
        let browserMatches = diskBrowser.context == diskContext
        let recordVersions = WorkspaceScoping.recordVersions(store: store, computer: computerId, window: span.window)
        let merged = mergeCache.value(for: DiskMergeKey(
            versions: recordVersions,
            baseCount: span.receiptLines.count,
            baseUnreadableCount: span.unreadable.count,
            extraVersion: browserMatches ? diskBrowser.extraVersion : 0,
            browserMatches: browserMatches,
            window: span.window
        )) {
            if !browserMatches || (diskBrowser.extraLines.isEmpty && diskBrowser.extraUnreadable.isEmpty) {
                return MergedDiskSpan(lines: span.receiptLines, unreadable: span.unreadable)
            }
            return MergedDiskSpan(
                lines: RecordDiskBrowser.merge(base: span.receiptLines, extra: diskBrowser.extraLines),
                unreadable: RecordDiskBrowser.mergeUnreadable(
                    base: span.unreadable, extra: diskBrowser.extraUnreadable, computerId: computerId)
            )
        }
        let mergedLines = merged.lines
        let mergedUnreadable = merged.unreadable
        let key: RecorderKey = if !isActive, let frozenKey {
            frozenKey
        } else {
            RecorderKey(
                count: log?.lines.count ?? 0, firstSeq: log?.lines.first?.seq, lastSeq: log?.lines.last?.seq,
                shown: mergedLines.count,
                versions: recordVersions,
                extraVersion: browserMatches ? diskBrowser.extraVersion : 0,
                history: store.projection?.history,
                window: span.window, pill: pill, search: effectiveSearch,
                allowedKinds: effectiveAllowedKinds, unfoldedKeys: unfoldedKeys,
                foldEnabled: true, segments: segmentMetadata(for: span.window), host: fleetHost.host)
        }
        let failure = store.feed(computerId).verifyFailure
        let isCurrent = model.key == key
        let showingUnreadable: Bool = {
            if let kinds = effectiveAllowedKinds {
                return kinds == [.unreadable] && !mergedUnreadable.isEmpty
            }
            return pill == .unreadable && !mergedUnreadable.isEmpty
        }()
        let selectedEntry = selection.flatMap { model.entry(for: $0) }
        let selectionSpan = selection.flatMap { model.selectionSpan(for: $0, fallbackComputer: computerId) }

        HStack(spacing: 0) {
            VStack(spacing: 0) {
                WorkspaceSpanNotices(
                    store: store, span: span, unreadableReveal: unreadableReveal, unreadableAutoExpand: showingUnreadable,
                    failure: failure, computerId: computerId,
                    diskBrowser: diskBrowser,
                    showsStaticCutNotice: (activeMissing.hasMissing && diskBrowser.diskUnavailable) || ancestorCut,
                    unreadableOverride: mergedUnreadable)
                    .frame(maxHeight: showingUnreadable ? .infinity : nil, alignment: .top)
                ZStack {
                    LatestFirstTable(
                        model: model, selection: $selection, reveal: reveal, palette: palette,
                        failedFrom: failure?.seq, computerId: computerId,
                        isActive: isActive && !showingUnreadable && (shell.map { $0.overlay == .none } ?? true),
                        escapeToShellFirst: shell?.dock(for: .computer(computerId)) != nil,
                        onEscape: escape,
                        onToggleFold: { foldKey, targetLine in
                            toggleFold(key: foldKey, targetLine: targetLine)
                        },
                        onDoubleClick: { lineId in
                            selection = lineId
                            onOpenInspector?()
                        },
                        onNearBottom: {
                            diskBrowser.loadOlder(using: store)
                        })
                    placeholder(span: span, isCurrent: isCurrent)
                }
                .frame(maxWidth: .infinity, maxHeight: showingUnreadable ? 0 : .infinity)
                .clipped()
                .opacity(showingUnreadable ? 0 : 1)
                .allowsHitTesting(!showingUnreadable)
            }
            .padding(.top, Metrics.lensbarHeight)
            SlidingSidePanel(
                isOpen: showsInspector && !suppressesInspector,
                width: Metrics.inspectorWidth,
                background: palette.e1,
                animation: Motion.select
            ) {
                RecordInspector(
                    store: store,
                    computerId: computerId,
                    model: model,
                    entry: selectedEntry,
                    failedFrom: failure?.seq,
                    onClose: {
                        if let onCloseInspector {
                            onCloseInspector()
                        } else {
                            selection = nil
                        }
                    },
                    onSelectLine: { lineId, unfoldKey in
                        if let unfoldKey { unfoldedKeys.insert(unfoldKey) }
                        selection = lineId
                        reveal = UUID()
                    },
                    onToggleFold: { foldKey, targetLine in
                        toggleFold(key: foldKey, targetLine: targetLine)
                    },
                    onJumpToDiff: onJumpToDiff,
                    onJumpToNetwork: onJumpToNetwork,
                    onOpenBoundaryHost: { host in
                        shell?.openBoundary(for: computerId, highlightingHost: host)
                    },
                    onJumpToTraffic: onJumpToTraffic)
            }
        }
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .onExitCommand(perform: escape)
        .onChange(of: model.rows.count + mergedUnreadable.count, initial: true) { _, count in
            onRecordCountChange?(count)
        }
        .onDisappear { diskBrowser.cancel() }
        .onChange(of: DiskSyncTrigger(
            context: diskContext, hasMissing: activeMissing.hasMissing,
            initialBeforeSeq: activeMissing.initialBeforeSeq,
            isActive: isActive, connected: store.connectionState.isLive
        ), initial: true) {
            diskBrowser.clearIfContextChanged(diskContext)
            guard isActive, store.connectionState.isLive, span.window.isResolved else { return }
            diskBrowser.sync(
                context: diskContext,
                hasMissing: activeMissing.hasMissing,
                initialBeforeSeq: activeMissing.initialBeforeSeq,
                store: store)
        }
        .onChange(of: selectionSpan, initial: true) { _, nextSpan in
            onSelectionSpanChange?(nextSpan)
        }
        .onChange(of: foldToggleTrigger) { _, trigger in
            guard trigger != nil else { return }
            toggleSelectedFold()
        }
        .onChange(of: navigation, initial: true) {
            guard let navigation else { return }
            if case .filter(let kind) = navigation.action {
                pendingNavigation = nil
                selection = nil
                if effectiveAllowedKinds == nil {
                    pill = RecordPill(particle: kind)
                }
            } else {
                pendingNavigation = navigation
            }
        }
        .onChange(of: key) {
            if model.key?.window != key.window || model.key?.history != key.history {
                unreadableReveal = nil
                unfoldedKeys.removeAll()
            }
        }
        .onChange(of: NavigationReadiness(
            request: pendingNavigation?.id, current: isCurrent, blocked: WorkspaceRecordState.blocks(span),
            active: isActive, version: model.version
        ), initial: true) {
            guard isActive, isCurrent, let pendingNavigation else { return }
            navigate(pendingNavigation, span: span, lines: mergedLines, unreadable: mergedUnreadable)
        }
        .task(id: key) {
            frozenSpan = span
            frozenKey = key
            guard isActive || model.key == nil else { return }
            await refilter(key, lines: mergedLines, typed: key.search != model.key?.search && !key.search.isEmpty)
        }
    }

    private struct DiskSyncTrigger: Equatable {
        let context: RecordDiskBrowser.Context
        let hasMissing: Bool
        let initialBeforeSeq: UInt64?
        let isActive: Bool
        let connected: Bool
    }

    private struct DiskMergeKey: Equatable {
        let versions: [UInt64]
        let baseCount: Int
        let baseUnreadableCount: Int
        let extraVersion: UInt64
        let browserMatches: Bool
        let window: WorkspaceWindow
    }

    private struct MergedDiskSpan {
        let lines: [RecordLine]
        let unreadable: [PresentedUnreadableLine]
    }

    private func makeDiskContext(span: WorkspaceSpan) -> RecordDiskBrowser.Context {
        let disk = RecordKindFilter.diskFilter(for: effectiveAllowedKinds)
        // App time windows are `(fromNs, toNs]`; engine queries are `[sinceNs, untilNs)`.
        let sinceNs: Int64? = span.window.bySeq ? nil : span.window.fromNs.map { $0 == Int64.max ? Int64.max : $0 + 1 }
        let untilNs: Int64? = span.window.bySeq ? nil : span.window.toNs.flatMap { $0 == Int64.max ? nil : $0 + 1 }
        return RecordDiskBrowser.Context(
            computerId: computerId,
            history: store.projection?.history,
            afterSeq: span.window.bySeq ? span.window.afterSeq : nil,
            throughSeq: span.window.bySeq ? span.window.throughSeq : nil,
            sinceNs: sinceNs,
            untilNs: untilNs,
            filter: disk.filter,
            kinds: disk.kinds,
            search: effectiveSearch)
    }

    private func ancestorIsCut(span: WorkspaceSpan) -> Bool {
        guard span.window.isResolved else { return false }
        return span.window.ancestors.contains { seg in
            guard let log = store.recordsByComputer[seg.computer]?.value, let leftOut = log.leftOut else { return false }
            return log.lines.isEmpty || WorkspaceWindow.seq(after: seg.afterSeq, through: seg.throughSeq).reaches(leftOut)
        }
    }

    /// Whether lines matching the active filter were left out of the in-memory `RecordLog`, plus
    /// the exclusive `before_seq` cursor immediately past the newest dropped matching line.
    private func activeFilterMissing(log: RecordLog?, span: WorkspaceSpan) -> (hasMissing: Bool, initialBeforeSeq: UInt64?) {
        guard let log, span.window.isResolved else { return (false, nil) }
        let includesReports = effectiveAllowedKinds?.contains(.report) ?? true
        let includesFacts = effectiveAllowedKinds.map { !$0.subtracting([.report]).isEmpty } ?? true
        var upperDropped: UInt64?
        if includesFacts, let facts = log.factsLeftOut, log.lines.isEmpty || span.window.reaches(facts) {
            upperDropped = max(upperDropped ?? 0, facts.seqs.upperBound)
        }
        if includesReports, let reports = log.reportsLeftOut, log.lines.isEmpty || span.window.reaches(reports) {
            upperDropped = max(upperDropped ?? 0, reports.seqs.upperBound)
        }
        guard let dropped = upperDropped else { return (false, nil) }
        let start: UInt64? = dropped == UInt64.max ? nil : dropped + 1
        if let through = span.window.throughSeq {
            let throughNext: UInt64? = through == UInt64.max ? nil : through + 1
            if let s = start, let t = throughNext { return (true, min(s, t)) }
            return (true, start ?? throughNext)
        }
        return (true, start)
    }

    private struct NavigationReadiness: Equatable {
        let request: UUID?
        let current: Bool
        let blocked: Bool
        let active: Bool
        let version: Int
    }

    private func segmentMetadata(for window: WorkspaceWindow) -> [RecorderSegmentMeta] {
        guard !window.ancestors.isEmpty, case .receipt(let span) = scope else { return [] }
        return RecorderSegmentMeta.of(
            window.ancestors + [ReceiptCut.Segment(computer: computerId, afterSeq: window.afterSeq, throughSeq: window.throughSeq ?? 0)],
            from: span.from, name: { store.recordName(.computer($0)) },
            checkpoint: { checkpointId(atSeq: $1, in: store.recordsByComputer[$0]?.value) },
            forkedAt: { store.projection?.computer($0)?.parentCheckpoint })
    }

    private func checkpointId(atSeq seq: UInt64, in log: RecordLog?) -> UInt64? {
        guard let log, !log.lines.isEmpty else { return nil }
        // `log.lines` is sorted ascending by `seq`: O(log N) binary search instead of a linear scan.
        var low = 0
        var high = log.lines.count - 1
        while low <= high {
            let mid = (low + high) >> 1
            let line = log.lines[mid]
            if line.seq == seq {
                guard line.is == .fact, line.kind == .event(.computerCheckpoint) else { return nil }
                return line.fields["checkpoint"]?.uint64Value
            } else if line.seq < seq {
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return nil
    }

    private func toggleFold(key: String, targetLine: RecordLineID) {
        if unfoldedKeys.contains(key) {
            unfoldedKeys.remove(key)
        } else {
            unfoldedKeys.insert(key)
        }
        selection = targetLine
    }

    private func toggleSelectedFold() {
        guard let selection, let entry = model.entry(for: selection) else { return }
        switch entry {
        case .folded(let run):
            toggleFold(key: run.foldKey, targetLine: run.newest.id)
        case .line(_, _, let foldKey?, _):
            let target = model.newestLineID(inFoldKey: foldKey) ?? selection
            toggleFold(key: foldKey, targetLine: target)
        case .segment, .day, .line:
            break
        }
    }

    private func escape() {
        let action = RecorderEscapeAction.resolve(
            overlay: shell?.overlay,
            dockOpen: shell?.dock(for: .computer(computerId)) != nil,
            hasSelection: selection != nil,
            hasSearch: !effectiveSearch.isEmpty)
        switch action {
        case .shell:
            shellEscape()
        case .clearSelection:
            if showsInspector && !suppressesInspector, let onCloseInspector {
                onCloseInspector()
            } else {
                selection = nil
            }
        case .clearSearch:
            onClearFilters?()
        }
    }

    private func navigate(_ request: RecorderNavigation, span: WorkspaceSpan, lines: [RecordLine], unreadable: [PresentedUnreadableLine]) {
        switch request.action {
        case .jump(let seq, let computer):
            let asked = RecorderModel.wanted(seq, of: computer, own: computerId, in: lines)
            // Check already-loaded lines (including disk-paged lines) before clamping to oldest in-memory.
            if let entry = model.entry(for: asked) {
                if case .folded(let run) = entry {
                    unfoldedKeys.insert(run.foldKey)
                }
                pendingNavigation = nil
                selection = asked
                reveal = request.id
                return
            }
            // A line held that the span does not show was not let go of.
            let isHeld = if case .computer(let id) = asked.scope {
                store.recordsByComputer[id]?.value?.holds(seq: asked.seq) == true
            } else { false }
            let wanted = RecorderModel.oldestHeld(
                asked, in: lines, unreadable: unreadable, isCut: span.isCut && !isHeld)
            if let entry = model.entry(for: wanted) {
                if case .folded(let run) = entry {
                    unfoldedKeys.insert(run.foldKey)
                }
                pendingNavigation = nil
                selection = wanted
                reveal = request.id
                return
            } else if effectiveAllowedKinds?.contains(.report) == false,
                      lines.contains(where: {
                          ($0.seq == asked.seq && $0.computer == asked.scope || $0.seq == wanted.seq && $0.computer == wanted.scope)
                              && EpistemicClassifier.classify(recordLine: $0) == .report
                      }),
                      let onShowReports {
                onShowReports()
                return
            } else if pill != .all || !effectiveSearch.isEmpty || (effectiveAllowedKinds != nil && effectiveAllowedKinds != RecordKindFilter.defaultKinds && effectiveAllowedKinds != RecordKindFilter.allKinds) {
                pill = .all
                onClearFilters?()
                return
            } else if let line = unreadable.first(where: { $0.line.seq == seq && (computer == nil || $0.scope == wanted.scope) }) {
                unreadableReveal = RecordLineID(scope: line.scope, seq: seq)
                selection = nil
                pendingNavigation = nil
                return
            } else {
                if WorkspaceRecordState.blocks(span) { return }
                pendingNavigation = nil
                return
            }
        case .newest:
            pendingNavigation = nil
            if let first = model.entries.first(where: \.holdsLine)?.primaryLineID {
                selection = first
                reveal = request.id
            }
        case .step(let direction):
            pendingNavigation = nil
            guard let nextId = model.line(from: selection, by: direction) else { return }
            selection = nextId
            reveal = request.id
        case .filter:
            pendingNavigation = nil
        }
    }

    /// Works out the rows for `key` off the main actor.
    private func refilter(_ key: RecorderKey, lines: [RecordLine], typed: Bool) async {
        if typed {
            try? await Task.sleep(for: .milliseconds(120))
            if Task.isCancelled { return }
        }
        let held = ([computerId] + key.window.ancestors.map(\.computer)).compactMap { store.recordsByComputer[$0]?.value?.lines }
        guard let next = await RecorderModel.build(
            lines: lines, key: key, version: model.version + 1, reusing: model, held: held) else { return }
        if Task.isCancelled { return }
        model = next
    }

    @ViewBuilder
    private func placeholder(span: WorkspaceSpan, isCurrent: Bool) -> some View {
        if model.entries.isEmpty {
            Group {
                if WorkspaceRecordState.blocks(span) {
                    WorkspaceRecordState(store: store, computerId: computerId, span: span)
                } else if diskBrowser.isSearchingDisk {
                    WorkspaceLoadingLine(text: "Searching full record on disk")
                } else if diskBrowser.isLoadingOlder {
                    WorkspaceLoadingLine(text: "Loading older lines")
                } else if !isCurrent {
                    WorkspaceLoadingLine(text: effectiveSearch.isEmpty ? "Reading the record" : "Searching")
                } else if (pill == .unreadable || effectiveAllowedKinds == [.unreadable]), !span.unreadable.isEmpty {
                    Color.clear
                } else if model.totalInWindow == 0 {
                    VStack(spacing: 8) {
                        Text(emptyText(span))
                            .font(.ravine(.body, weight: .medium))
                            .foregroundStyle(palette.ink2)
                        if diskBrowser.canLoadMore {
                            ActionButton(title: "Load older lines", role: .secondary, size: .compact) {
                                diskBrowser.loadOlder(using: store)
                            }
                        }
                    }
                    .padding(24)
                } else {
                    VStack(spacing: 8) {
                        Text(effectiveSearch.isEmpty && effectiveAllowedKinds == RecordKindFilter.defaultKinds && reportCount > 0
                            ? "No outside facts yet"
                            : "No lines match")
                            .font(.ravine(.body, weight: .medium))
                            .foregroundStyle(palette.ink2)
                        HStack(spacing: 8) {
                            if effectiveAllowedKinds?.contains(.report) == false, reportCount > 0, let onShowReports {
                                ActionButton(title: "Show \(WorkbenchFormat.number(reportCount)) reports", role: .secondary, size: .compact) {
                                    onShowReports()
                                }
                            }
                            if !effectiveSearch.isEmpty || (effectiveAllowedKinds != nil && effectiveAllowedKinds != RecordKindFilter.defaultKinds) {
                                ActionButton(title: "Reset filters", role: .secondary, size: .compact) {
                                    pill = .all
                                    onClearFilters?()
                                }
                            }
                        }
                    }
                    .padding(24)
                }
            }
            .fixedSize()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.e1)
        }
    }

    /// No line in the span: said plainly only when nothing is known to be missing.
    private func emptyText(_ span: WorkspaceSpan) -> String {
        if span.isCut { return "The lines of this span are older than those held in memory." }
        if span.gapCount > 0 { return "No line was recorded in this span, and Ravine missed part of it." }
        return scope.isLive ? "No lines in this computer's record yet." : "No lines in this span"
    }
}

/// Escape unwind order inside the Record lens: floating overlays and open docks always unwind through the shell first, then Inspector selection, then search text, then Receipt → Live.
enum RecorderEscapeAction: Equatable, Sendable {
    case shell
    case clearSelection
    case clearSearch

    static func resolve(
        overlay: ShellOverlay?, dockOpen: Bool, hasSelection: Bool, hasSearch: Bool
    ) -> Self {
        if let overlay, overlay != .none { return .shell }
        if dockOpen { return .shell }
        if hasSelection { return .clearSelection }
        if hasSearch { return .clearSearch }
        return .shell
    }
}

/// Segment header description passed into `RecorderModel.build` for cross-fork receipts.
struct RecorderSegmentMeta: Hashable, Sendable {
    let scope: RecordScope
    let computerName: String
    let spanDetail: String

    /// The headers of a receipt cut in `cut`, oldest first, one for each computer. `from` is the checkpoint
    /// the receipt begins at, whose line can be older than those held; `checkpoint` is the checkpoint a
    /// line of a computer says was taken or restored.
    static func of(
        _ cut: [ReceiptCut.Segment], from: UInt64? = nil, name: (UInt64) -> String, checkpoint: (UInt64, UInt64) -> UInt64?, forkedAt: (UInt64) -> UInt64?
    ) -> [RecorderSegmentMeta] {
        var stretches: [ReceiptCut.Segment] = []
        for segment in cut {
            // A restore cuts a computer's lines in stretches that follow one another.
            if let last = stretches.last, last.computer == segment.computer {
                stretches[stretches.count - 1] = .init(computer: last.computer, afterSeq: last.afterSeq, throughSeq: segment.throughSeq)
            } else {
                stretches.append(segment)
            }
        }
        return stretches.enumerated().map { at, segment in
            // A stretch begins after a checkpoint, or at the line that says one was restored.
            let start = if let after = segment.afterSeq,
                let cp = checkpoint(segment.computer, after) ?? checkpoint(segment.computer, after + 1) {
                "after #\(cp)"
            } else if at == 0, let from, from != forkedAt(segment.computer) {
                "after #\(from)"
            } else if let fork = forkedAt(segment.computer) {
                "from fork at #\(fork)"
            } else {
                "from start"
            }
            let end = checkpoint(segment.computer, segment.throughSeq).map { "#\($0)" }
                ?? (segment.throughSeq > 0 ? "seq \(WorkbenchFormat.number(segment.throughSeq))" : "now")
            let next = at + 1 < stretches.count ? " · forked to \(name(stretches[at + 1].computer))" : ""
            return RecorderSegmentMeta(
                scope: .computer(segment.computer), computerName: name(segment.computer), spanDetail: "\(start) → \(end)\(next)")
        }
    }
}

/// A port of a computer, as the line that opened it says.
struct OpenedPort: Equatable, Sendable {
    let number: UInt64
    let isPreview: Bool

    var text: String { isPreview ? "the preview" : "port \(number)" }
}

/// The ports the records held say were opened, by the number of their row: a line that closes one
/// names it by that number alone.
struct OpenedPorts: Sendable {
    private struct Row: Hashable {
        let scope: RecordScope
        let id: UInt64
    }

    private var ports: [Row: OpenedPort] = [:]

    init(_ records: [[RecordLine]]) {
        for line in records.joined() where line.is == .fact && line.kind == .event(.portOpening) {
            guard let id = line.fields["id"]?.uint64Value, let number = line.fields["guest_port"]?.uint64Value else { continue }
            ports[Row(scope: line.computer, id: id)] = OpenedPort(number: number, isPreview: line.portKind == .preview)
        }
    }

    static func names(_ line: RecordLine) -> Bool {
        line.is == .fact && (line.kind == .event(.portClosed) || line.kind == .event(.portState))
    }

    func port(of line: RecordLine) -> OpenedPort? {
        line.fields["port"]?.uint64Value.flatMap { ports[Row(scope: line.computer, id: $0)] }
    }
}

/// The lines of the records held whose Deny takes back a yes, by the yes: to use up one that no request
/// came for, the engine puts a Deny in its line of the ask. It takes no second answer of a person's on a
/// line unless a request was held on it in between.
struct AnswersTakenBack: Sendable {
    private struct Asked: Hashable {
        let scope: RecordScope
        let line: UInt64
    }

    private var answers: [RecordLineID: AskAction] = [:]

    init(_ records: [[RecordLine]]) {
        var yeses: [Asked: AskAction] = [:]
        for line in records.joined() where line.is == .fact && line.kind == .event(.askLine) {
            guard let number = line.fields["line"]?.uint64Value else { continue }
            let asked = Asked(scope: line.computer, line: number)
            let yes = yeses.removeValue(forKey: asked)
            guard let answer = Self.answer(of: line) else { continue }
            if answer == .deny { answers[line.lineID] = yes }
            if answer == .allowOnce || answer == .allowAndAdd { yeses[asked] = answer }
        }
    }

    private static func answer(of line: RecordLine) -> AskAction? {
        guard line.fields["status"]?.stringValue == AskLineStatus.answered.rawValue else { return nil }
        return line.fields["answer"]?.stringValue.flatMap(AskAction.init(rawValue:))
    }

    static func mayTakeBack(_ line: RecordLine) -> Bool {
        line.is == .fact && line.kind == .event(.askLine) && answer(of: line) == .deny
    }

    func yes(takenBackBy line: RecordLine) -> AskAction? { answers[line.lineID] }
}

/// What the rows on show were worked out from.
struct RecorderKey: Hashable, Sendable {
    let count: Int
    let firstSeq: UInt64?
    let lastSeq: UInt64?
    /// How many lines the span holds, those of the computers above this one too.
    let shown: Int
    /// The versions of the records the span reads (`WorkspaceScoping.recordVersions`), so a line read again with other content at the same number counts as a change without the main actor reading every line.
    let versions: [UInt64]
    /// Changes whenever older lines or search matches arrive from disk.
    let extraVersion: UInt64
    /// The engine's history the lines are of: another gives other lines the same numbers. A connection
    /// that drops and comes back changes none of them.
    let history: String?
    let window: WorkspaceWindow
    let pill: RecordPill
    let search: String
    let allowedKinds: Set<RecordKindFilter>?
    let unfoldedKeys: Set<String>
    let foldEnabled: Bool
    let segments: [RecorderSegmentMeta]
    let host: HostID

    init(
        count: Int, firstSeq: UInt64?, lastSeq: UInt64?, shown: Int,
        versions: [UInt64], extraVersion: UInt64 = 0, history: String? = nil, window: WorkspaceWindow,
        pill: RecordPill, search: String,
        allowedKinds: Set<RecordKindFilter>? = nil,
        unfoldedKeys: Set<String> = [],
        foldEnabled: Bool = true,
        segments: [RecorderSegmentMeta] = [],
        host: HostID = .local
    ) {
        self.count = count
        self.firstSeq = firstSeq
        self.lastSeq = lastSeq
        self.shown = shown
        self.versions = versions
        self.extraVersion = extraVersion
        self.history = history
        self.window = window
        self.pill = pill
        self.search = search
        self.allowedKinds = allowedKinds
        self.unfoldedKeys = unfoldedKeys
        self.foldEnabled = foldEnabled
        self.segments = segments
        self.host = host
    }

    /// What the rows are chosen by, apart from the lines: rows added at the end under the same context are only more of the same list.
    var context: RecorderContext {
        RecorderContext(history: history, window: window, pill: pill, search: search, allowedKinds: allowedKinds)
    }
}

/// The span, filter and search the table's rows are chosen by.
struct RecorderContext: Hashable, Sendable {
    let history: String?
    let window: WorkspaceWindow
    let pill: RecordPill
    let search: String
    var allowedKinds: Set<RecordKindFilter>? = nil
}

struct RecorderModel: Sendable {
    enum FoldBracket: Equatable, Sendable {
        case top, mid, bot
    }

    /// The table formats only rows it draws.
    struct DisplayRow: Sendable, Identifiable, Equatable {
        let row: PresentedRecordLine
        /// Where its computer runs, which its words name.
        let host: HostID
        /// The port the line is about, when it names one by its row alone.
        let port: OpenedPort?
        /// The yes its Deny takes back.
        let takenBack: AskAction?

        var id: RecordLineID { row.id }
        var kind: EpistemicKind { row.kind }
        var line: RecordLine { row.line }
        var tag: String { RecordLineTag.of(line) }
        var summary: String { WorkspaceRecordText.summary(line, on: host) }
        var isAlert: Bool { kind != .opinion && WorkspaceRecordText.isAlert(line) }
        /// Its words, which the filter looks in.
        var phrase: RecordPhrase { WorkbenchRecordFormatter.phrase(row, on: host, port: port, takenBack: takenBack) }
        /// The same as VoiceOver reads them.
        var plainText: String { phrase.text }

        func isTampered(failedFrom: UInt64?, computerId: UInt64) -> Bool {
            id.scope == .computer(computerId) && RecordIntegrity.isTampered(seq: id.seq, failedFrom: failedFrom)
        }

        nonisolated init(_ row: PresentedRecordLine, on host: HostID = .local, port: OpenedPort? = nil, takenBack: AskAction? = nil) {
            self.row = row
            self.host = host
            self.port = port
            self.takenBack = takenBack
        }

        static func == (lhs: DisplayRow, rhs: DisplayRow) -> Bool {
            lhs.id == rhs.id && lhs.port == rhs.port && lhs.takenBack == rhs.takenBack && RecorderModel.sameBytes(lhs.line.raw, rhs.line.raw)
        }
    }

    /// ≥3 consecutive filtered lines sharing a `WorkbenchFormat.foldKey`, kept oldest-first.
    struct FoldedRun: Sendable, Equatable {
        let foldKey: String
        let rows: [DisplayRow]
        /// Precomputed once off the main actor so `draw(_:)` never sums bytes across the run.
        let aggregatedMetric: String
        /// Factual summary for the collapsed row (equals `newest.plainText` when all rows are identical).
        let summaryText: String
        /// True when all rows represent the same repeated line (host, tool, or single file path).
        let isUniform: Bool

        nonisolated init(foldKey: String, rows: [DisplayRow]) {
            self.foldKey = foldKey
            self.rows = rows
            let computed = Self.computeSummaryAndMetric(for: rows)
            self.summaryText = computed.summary
            self.isUniform = computed.isUniform
            self.aggregatedMetric = computed.metric
        }

        var newest: DisplayRow { rows[rows.count - 1] }
        var oldest: DisplayRow { rows[0] }
        var count: Int { rows.count }
        var id: RecordLineID { newest.id }

        func contains(_ lineId: RecordLineID) -> Bool {
            newest.id.scope == lineId.scope && lineId.seq >= oldest.id.seq && lineId.seq <= newest.id.seq
        }

        func containsVerifyBreak(failedFrom: UInt64?, computerId: UInt64) -> Bool {
            guard let failedFrom, newest.id.scope == .computer(computerId) else { return false }
            return failedFrom >= oldest.id.seq && failedFrom <= newest.id.seq
        }

        /// O(1) identity check so cell reuse during Inspector/Dock slides never walks every row.
        static func == (lhs: FoldedRun, rhs: FoldedRun) -> Bool {
            lhs.foldKey == rhs.foldKey
                && lhs.rows.count == rhs.rows.count
                && lhs.rows.first?.id == rhs.rows.first?.id
                && lhs.rows.last?.id == rhs.rows.last?.id
                && lhs.aggregatedMetric == rhs.aggregatedMetric
                && lhs.summaryText == rhs.summaryText
        }

        private nonisolated static func opBreakdown(of rows: [DisplayRow], limit: Int = 4) -> String {
            var counts: [String: Int] = [:]
            for item in rows {
                let op = item.line.fields["op"]?.stringValue ?? item.line.kind.rawValue
                counts[op, default: 0] += 1
            }
            let ranked = counts.sorted { a, b in a.value != b.value ? a.value > b.value : a.key < b.key }
            let shown = ranked.prefix(limit).map { "\(WorkbenchFormat.number($0.value)) \($0.key)" }
            if ranked.count > limit {
                return (shown + ["+\(ranked.count - limit) more"]).joined(separator: ", ")
            }
            return shown.joined(separator: ", ")
        }

        private nonisolated static func computeSummaryAndMetric(for rows: [DisplayRow]) -> (summary: String, isUniform: Bool, metric: String) {
            guard let newest = rows.last else { return ("", true, "") }
            let line = newest.line
            if newest.kind == .report {
                let ops = opBreakdown(of: rows)
                let summary = ops.isEmpty
                    ? "\(WorkbenchFormat.number(rows.count)) reports"
                    : "\(WorkbenchFormat.number(rows.count)) reports · \(ops)"
                return (summary, false, "")
            }
            switch line.kind {
            case .hostReached:
                if line.fields["denied"]?.boolValue == true { return (newest.plainText, true, "") }
                var bytesOut: UInt64 = 0
                var bytesIn: UInt64 = 0
                // A connection that only began has no count of bytes yet, which is not zero.
                guard rows.contains(where: { $0.line.fields["bytes_out"] != nil || $0.line.fields["bytes_in"] != nil }) else {
                    return (newest.plainText, true, "")
                }
                for item in rows {
                    bytesOut &+= item.line.fields["bytes_out"]?.uint64Value ?? 0
                    bytesIn &+= item.line.fields["bytes_in"]?.uint64Value ?? 0
                }
                return (newest.plainText, true, "↑ \(WorkbenchFormat.bytes(bytesOut)) ↓ \(WorkbenchFormat.bytes(bytesIn))")
            case .fileChange:
                let paths = rows.compactMap { $0.line.fields["path"]?.stringValue }.filter { !$0.isEmpty }
                let opsSet = Set(rows.compactMap { $0.line.fields["op"]?.stringValue }.filter { !$0.isEmpty })
                if let common = WorkbenchFormat.commonFilePrefix(of: paths) {
                    if !common.isSingleFile {
                        let uniqueFiles = Set(paths).count
                        let ops = opBreakdown(of: rows, limit: 3)
                        let summary = ops.isEmpty ? common.text : "\(common.text) · \(ops)"
                        return (summary, false, "\(WorkbenchFormat.number(uniqueFiles)) files")
                    } else if opsSet.count > 1 {
                        let ops = opBreakdown(of: rows, limit: 3)
                        let summary = ops.isEmpty ? common.text : "\(common.text) · \(ops)"
                        return (summary, false, WorkbenchFormat.recordMetric(for: line))
                    }
                }
                return (newest.plainText, true, WorkbenchFormat.recordMetric(for: line))
            default:
                return (newest.plainText, true, WorkbenchFormat.recordMetric(for: line))
            }
        }
    }

    /// One visual row in the Record virtual table, ordered newest-first.
    enum DisplayEntry: Sendable, Equatable {
        case segment(id: String, computerName: String, spanDetail: String)
        case folded(FoldedRun)
        case line(DisplayRow, bracket: FoldBracket?, foldKey: String?, foldCount: Int?)
        /// The date of the lines under it, where the one above is of another day: `ns` is the time of the
        /// line right under it.
        case day(id: String, ns: Int64)

        /// False for a header, which no selection lands on.
        var holdsLine: Bool { primaryLineID != nil }

        var isSegment: Bool {
            if case .segment = self { return true }
            return false
        }

        var isDay: Bool {
            if case .day = self { return true }
            return false
        }

        var primaryLineID: RecordLineID? {
            switch self {
            case .segment, .day: nil
            case .folded(let run): run.id
            case .line(let row, _, _, _): row.id
            }
        }

        func matches(_ id: RecordLineID) -> Bool {
            switch self {
            case .segment, .day: false
            case .folded(let run): run.contains(id)
            case .line(let row, _, _, _): row.id == id
            }
        }
    }

    /// Oldest first: by `seq` within each record, the records of the computers above this one first.
    let rows: [DisplayRow]
    /// Newest first display rows with ≥3 consecutive-run folding and cross-fork segment headers.
    let entries: [DisplayEntry]
    /// O(1) lookup from any contained line ID (including inside folded runs) to its entry index.
    let entryIndexByID: [RecordLineID: Int]
    private let index: LatestFirstRecordIndex
    private(set) var revision: LatestFirstRevision
    private(set) var entriesRevision: LatestFirstRevision
    let counts: [RecordPill: Int]
    /// Lines in the window before any pill or search.
    let totalInWindow: Int
    let version: Int
    let key: RecorderKey?
    /// Every row worked out for the lines of the last build, by its line, whether or not the pill and search show it: the next build takes a line whose text has not changed from here instead of working it out again.
    let built: [RecordLineID: DisplayRow]
    /// Which run of the helper wrote each line of the window, whether or not it shows.
    let helperRuns: HelperRuns

    static let empty = RecorderModel(
        rows: [], entries: [], entryIndexByID: [:], index: LatestFirstRecordIndex(lines: []),
        revision: LatestFirstRevision(generation: 0, end: 0),
        entriesRevision: LatestFirstRevision(generation: 0, end: 0),
        counts: [:], totalInWindow: 0, version: 0, key: nil, built: [:], helperRuns: HelperRuns([]))

    func row(_ id: RecordLineID) -> DisplayRow? {
        displayRow(id).map { row(atDisplay: $0) }
    }

    func row(atDisplay row: Int) -> DisplayRow {
        rows[LatestFirstIndex.storageIndex(forDisplayRow: row, count: rows.count, base: 0)]
    }

    func displayRow(_ id: RecordLineID) -> Int? {
        index.displayRow(id, in: rows.lazy.map(\.line))
    }

    func displayRow(seq: UInt64, preferredScope: RecordScope) -> Int? {
        index.displayRow(seq: seq, preferredScope: preferredScope, in: rows.lazy.map(\.line))
    }

    func entryIndex(for id: RecordLineID) -> Int? {
        entryIndexByID[id]
    }

    /// The line a jump to `seq` means: that of `computer` when it is named, else this computer's,
    /// else, when `lines` hold no such line of it, that of the nearest computer it was forked from.
    static func wanted(_ seq: UInt64, of computer: UInt64?, own: UInt64, in lines: [RecordLine]) -> RecordLineID {
        let mine = RecordLineID(scope: .computer(computer ?? own), seq: seq)
        guard computer == nil, !lines.contains(where: { $0.seq == seq && $0.computer == mine.scope }),
              let other = lines.last(where: { $0.seq == seq })
        else { return mine }
        return RecordLineID(scope: other.computer, seq: seq)
    }

    /// `wanted`, or the oldest line held of its computer after it when it is not among `lines` and they are
    /// what is left of a longer record. A line held may be older than one let go of.
    static func oldestHeld(
        _ wanted: RecordLineID, in lines: [RecordLine], unreadable: [PresentedUnreadableLine], isCut: Bool
    ) -> RecordLineID {
        guard isCut, let oldest = lines.first(where: { $0.computer == wanted.scope && $0.seq >= wanted.seq }),
              !unreadable.contains(where: { $0.scope == wanted.scope && $0.line.seq == wanted.seq })
        else { return wanted }
        return oldest.lineID
    }

    /// The line `step` rows down from `id`, or up from it, past the headers.
    func line(from id: RecordLineID?, by step: Int) -> RecordLineID? {
        let selected = id.flatMap { entryIndex(for: $0) }
        // A step of none stays on the line selected, and else goes to the newest.
        let direction = step == 0 ? 1 : step.signum()
        var at = (selected ?? (direction > 0 ? -1 : entries.count)) + (selected == nil && step == 0 ? 1 : step)
        while entries.indices.contains(at), !entries[at].holdsLine { at += direction }
        return entries.indices.contains(at) ? entries[at].primaryLineID : nil
    }

    func entry(for id: RecordLineID) -> DisplayEntry? {
        entryIndex(for: id).map { entries[$0] }
    }

    func newestLineID(inFoldKey foldKey: String) -> RecordLineID? {
        for entry in entries {
            if case .line(let row, _, let fk, _) = entry, fk == foldKey {
                return row.id
            }
        }
        return nil
    }

    func selectionSpan(for id: RecordLineID, fallbackComputer: UInt64) -> SelectedRecordTimeSpan? {
        guard let entry = entry(for: id) else { return nil }
        switch entry {
        case .segment, .day:
            return nil
        case .folded(let run):
            let cid: UInt64 = if case .computer(let c) = run.newest.id.scope { c } else { fallbackComputer }
            return SelectedRecordTimeSpan(computerId: cid, startNs: run.oldest.line.timeNs, endNs: run.newest.line.timeNs)
        case .line(let row, _, _, _):
            let cid: UInt64 = if case .computer(let c) = row.id.scope { c } else { fallbackComputer }
            return SelectedRecordTimeSpan(computerId: cid, startNs: row.line.timeNs, endNs: row.line.timeNs)
        }
    }

    /// `14:02:11.204` in the Mac's time zone, cutting milliseconds directly from integer nanoseconds.
    nonisolated static func clock(ns: Int64) -> String {
        WorkbenchFormat.clockWithMillis(ns: ns)
    }

    /// Whether two texts are the same bytes.
    nonisolated static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        RecordLog.sameBytes(lhs, rhs)
    }

    /// A snapshot can share its revision with the preceding one only if the rows that survived eviction still have the same identities and bytes.
    private func revision(after previous: RecorderModel, index: LatestFirstRecordIndex, version: Int) -> LatestFirstRevision {
        guard key?.context == previous.key?.context, let first = rows.first,
              let oldDisplay = previous.displayRow(first.id), let last = previous.rows.last,
              let newDisplay = index.displayRow(last.id, in: rows.lazy.map(\.line)),
              oldDisplay + 1 == rows.count - newDisplay
        else { return LatestFirstRevision(generation: version, end: rows.count) }

        let oldStart = previous.rows.count - 1 - oldDisplay
        let overlap = oldDisplay + 1
        let unchanged = (0..<overlap).allSatisfy { offset in
            let old = previous.rows[oldStart + offset]
            let new = rows[offset]
            return old.id == new.id && Self.sameBytes(old.line.raw, new.line.raw)
        }
        return unchanged
            ? LatestFirstRevision(generation: previous.revision.generation, end: previous.revision.end + newDisplay)
            : LatestFirstRevision(generation: version, end: rows.count)
    }

    private func entriesRevision(after previous: RecorderModel, version: Int, rowsReusedGeneration: Bool) -> LatestFirstRevision {
        guard rowsReusedGeneration,
              key?.context == previous.key?.context,
              key?.unfoldedKeys == previous.key?.unfoldedKeys,
              key?.segments == previous.key?.segments,
              let oldTop = previous.entries.first,
              !entries.isEmpty
        else { return LatestFirstRevision(generation: version, end: entries.count) }

        func sameShape(_ lhs: DisplayEntry, _ rhs: DisplayEntry) -> Bool {
            switch (lhs, rhs) {
            case (.segment(let idA, let nameA, let detA), .segment(let idB, let nameB, let detB)):
                idA == idB && nameA == nameB && detA == detB
            case (.day(let idA, _), .day(let idB, _)):
                idA == idB
            case (.folded(let a), .folded(let b)):
                a.foldKey == b.foldKey && a.count == b.count && a.oldest.id == b.oldest.id && a.newest.id == b.newest.id
            case (.line(let a, let brA, let fkA, let fcA), .line(let b, let brB, let fkB, let fcB)):
                a.id == b.id && brA == brB && fkA == fkB && fcA == fcB
            default:
                false
            }
        }

        let scanLimit = min(entries.count, 512)
        var inserted: Int?
        for idx in 0..<scanLimit where sameShape(entries[idx], oldTop) {
            inserted = idx
            break
        }
        guard let inserted else { return LatestFirstRevision(generation: version, end: entries.count) }
        let overlap = entries.count - inserted
        guard overlap > 0, overlap <= previous.entries.count else {
            return LatestFirstRevision(generation: version, end: entries.count)
        }
        for offset in 0..<overlap {
            if !sameShape(entries[inserted + offset], previous.entries[offset]) {
                return LatestFirstRevision(generation: version, end: entries.count)
            }
        }
        return LatestFirstRevision(generation: previous.entriesRevision.generation, end: previous.entriesRevision.end + inserted)
    }

    /// Builds newest-first `DisplayEntry` list with `≥3` consecutive-run folding and cross-fork segment headers.
    nonisolated static func buildEntries(
        from rows: [DisplayRow],
        unfoldedKeys: Set<String>,
        foldEnabled: Bool,
        segments: [RecorderSegmentMeta]
    ) -> [DisplayEntry]? {
        guard !rows.isEmpty else { return [] }
        // Split oldest-first `rows` into contiguous slices by computer scope.
        var slices: [(scope: RecordScope, range: Range<Int>)] = []
        var sliceStart = 0
        while sliceStart < rows.count {
            let scope = rows[sliceStart].id.scope
            var sliceEnd = sliceStart + 1
            while sliceEnd < rows.count, rows[sliceEnd].id.scope == scope {
                sliceEnd += 1
            }
            slices.append((scope: scope, range: sliceStart..<sliceEnd))
            sliceStart = sliceEnd
        }

        let segmentByScope = Dictionary(segments.map { ($0.scope, $0) }, uniquingKeysWith: { _, last in last })
        let showSegmentHeaders = segments.count > 1 || slices.count > 1
        var entries: [DisplayEntry] = []
        entries.reserveCapacity(min(rows.count, 4096) + slices.count)

        enum RunItem {
            case single(Int)
            case folded(range: Range<Int>, key: String)
        }

        // The day of the line above, going down the list.
        var day = WorkbenchDay()
        func openDay(_ row: DisplayRow) {
            guard !day.takes(row.line.timeNs) else { return }
            entries.append(.day(id: "day:\(scopePrefix(row.id.scope)):\(row.id.seq)", ns: row.line.timeNs))
        }

        for slice in slices.reversed() {
            if showSegmentHeaders {
                let meta = segmentByScope[slice.scope]
                let name = meta?.computerName ?? scopeName(slice.scope)
                let detail = meta?.spanDetail ?? ""
                entries.append(.segment(id: "seg:\(slice.scope):\(slice.range.lowerBound)", computerName: name, spanDetail: detail))
            }
            var items: [RunItem] = []
            var i = slice.range.lowerBound
            let end = slice.range.upperBound
            var key = foldEnabled ? WorkbenchFormat.foldKey(for: rows[i].line) : nil
            var runDay = WorkbenchDay()
            while i < end {
                if i & 255 == 0, Task.isCancelled { return nil }
                // The run of lines that share the key of line `i`, and the key of the line after it.
                var j = i + 1
                var nextKey: String?
                _ = runDay.takes(rows[i].line.timeNs)
                while foldEnabled, j < end {
                    nextKey = WorkbenchFormat.foldKey(for: rows[j].line)
                    guard key != nil, nextKey == key, runDay.takes(rows[j].line.timeNs) else { break }
                    j += 1
                }
                if j - i >= 3 {
                    items.append(.folded(range: i..<j, key: "\(scopePrefix(rows[i].id.scope)):\(rows[i].id.seq)"))
                } else {
                    for index in i..<j { items.append(.single(index)) }
                }
                i = j
                key = nextKey
            }

            for item in items.reversed() {
                switch item {
                case .single(let idx):
                    openDay(rows[idx])
                    entries.append(.line(rows[idx], bracket: nil, foldKey: nil, foldCount: nil))
                case .folded(let range, let runKey):
                    openDay(rows[range.upperBound - 1])
                    let prefix = scopePrefix(rows[range.lowerBound].id.scope)
                    let matchedUnfoldKey: String? = if unfoldedKeys.contains(runKey) {
                        runKey
                    } else if !unfoldedKeys.isEmpty {
                        rows[range].lazy.map { "\(prefix):\($0.id.seq)" }.first { unfoldedKeys.contains($0) }
                    } else {
                        nil
                    }
                    if let activeKey = matchedUnfoldKey {
                        for x in stride(from: range.upperBound - 1, through: range.lowerBound, by: -1) {
                            let bracket: FoldBracket =
                                x == range.upperBound - 1 ? .top : x == range.lowerBound ? .bot : .mid
                            entries.append(.line(rows[x], bracket: bracket, foldKey: activeKey, foldCount: range.count))
                        }
                    } else {
                        entries.append(.folded(FoldedRun(foldKey: runKey, rows: Array(rows[range]))))
                    }
                }
            }
        }
        return entries
    }

    private nonisolated static func scopePrefix(_ scope: RecordScope) -> String {
        switch scope {
        case .engine: "engine"
        case .computer(let id): "c\(id)"
        }
    }

    private nonisolated static func scopeName(_ scope: RecordScope) -> String {
        switch scope {
        case .engine: "engine"
        case .computer(let id): "computer #\(id)"
        }
    }

    /// The rows of `lines` (already those of the window) for a pill and a search. `held` are the
    /// records the app holds of their computers, where a line can name what an earlier one says.
    @concurrent
    nonisolated static func build(
        lines: [RecordLine], key: RecorderKey, version: Int, reusing previous: RecorderModel = .empty,
        held: [[RecordLine]] = []
    ) async -> RecorderModel? {
        let query = key.search
        let allowedKinds = key.allowedKinds
        var counts: [RecordPill: Int] = [:]
        var matched = 0
        var rows: [DisplayRow] = []
        var built: [RecordLineID: DisplayRow] = [:]
        built.reserveCapacity(lines.count)
        if query.isEmpty, allowedKinds == nil, key.pill == .all { rows.reserveCapacity(lines.count) }
        var openedPorts: OpenedPorts?
        var answersTakenBack: AnswersTakenBack?
        for (index, line) in lines.enumerated() {
            if index & 255 == 0, Task.isCancelled { return nil }
            let id = RecordLineID(scope: line.computer, seq: line.seq)
            var kept = previous.built[id].flatMap { sameBytes($0.line.raw, line.raw) ? $0 : nil }
            var port: OpenedPort?
            if OpenedPorts.names(line), kept?.port == nil {
                if openedPorts == nil { openedPorts = OpenedPorts(held.isEmpty ? [lines] : held) }
                port = openedPorts?.port(of: line)
                if port != nil { kept = nil }
            }
            var takenBack: AskAction?
            if AnswersTakenBack.mayTakeBack(line), kept?.takenBack == nil {
                if answersTakenBack == nil { answersTakenBack = AnswersTakenBack(held.isEmpty ? [lines] : held) }
                takenBack = answersTakenBack?.yes(takenBackBy: line)
                if takenBack != nil { kept = nil }
            }
            let display = kept ?? DisplayRow(PresentedRecordLine(line), on: key.host, port: port, takenBack: takenBack)
            if !query.isEmpty {
                let rawMatches = line.raw.localizedStandardContains(query)
                if !rawMatches && !display.phrase.holds(query) {
                    if let kept { built[id] = kept }
                    continue
                }
            }
            built[id] = display
            let group = RecordPill.of(display.row)
            counts[group, default: 0] += 1
            matched += 1
            let passes: Bool
            if let allowedKinds {
                passes = allowedKinds.contains(RecordKindFilter.of(display.row))
            } else {
                passes = key.pill == .all || key.pill == group
            }
            if passes { rows.append(display) }
        }
        if matched > 0 { counts[.all] = matched }
        guard let entries = buildEntries(
            from: rows, unfoldedKeys: key.unfoldedKeys, foldEnabled: key.foldEnabled, segments: key.segments)
        else { return nil }
        var entryIndexByID: [RecordLineID: Int] = [:]
        entryIndexByID.reserveCapacity(rows.count)
        for (idx, entry) in entries.enumerated() {
            switch entry {
            case .segment, .day:
                break
            case .line(let row, _, _, _):
                entryIndexByID[row.id] = idx
            case .folded(let run):
                for member in run.rows {
                    entryIndexByID[member.id] = idx
                }
            }
        }
        let index = LatestFirstRecordIndex(lines: rows.lazy.map(\.line))
        var model = RecorderModel(
            rows: rows, entries: entries, entryIndexByID: entryIndexByID, index: index,
            revision: LatestFirstRevision(generation: version, end: rows.count),
            entriesRevision: LatestFirstRevision(generation: version, end: entries.count),
            counts: counts, totalInWindow: lines.count, version: version, key: key, built: built, helperRuns: HelperRuns(lines))
        model.revision = model.revision(after: previous, index: index, version: version)
        let rowsReused = model.revision.generation == previous.revision.generation
        model.entriesRevision = model.entriesRevision(after: previous, version: version, rowsReusedGeneration: rowsReused)
        return model
    }
}

// MARK: Sub-bar

/// The band under the sub-bar when reading the record again failed and the lines kept are from the last read that worked: it says so, gives the error in full, and offers to read again while the engine is connected.
struct RecordStaleBand: View {
    /// Why the read failed, in words.
    let reason: String
    /// A read is under way, so Try again waits for it.
    let isReading: Bool
    let canRetry: Bool
    let retry: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.crimsonText)
                    .frame(width: EpistemicRailGeometry.width)
                    .accessibilityHidden(true)
                Text("Lines from the last read.")
                    .font(.ravine(.small, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .layoutPriority(1)
                Text(reason)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if canRetry {
                    ActionButton(title: "Try again", role: .secondary, size: .compact, isBusy: isReading, action: retry)
                }
            }
            .padding(.horizontal, WorkspaceMetrics.gutter)
            .padding(.vertical, 4)
            .frame(minHeight: Metrics.rowHeight + 4)
            .background(palette.crimsonWash)
            Hairline()
        }
        .accessibilityElement(children: .contain)
    }
}

// MARK: Inspector

/// The 340pt sliding workbench Inspector for the Record lens (`e1` surface): folded run overview + member list, or single-line tags, metadata, structured fields, same-request siblings, chain prev hash, cross-lens jump buttons, and collapsible raw JSON.
private struct RecordInspector: View {
    let store: RavineStore
    let computerId: UInt64
    let model: RecorderModel
    let entry: RecorderModel.DisplayEntry?
    let failedFrom: UInt64?
    let onClose: @MainActor () -> Void
    let onSelectLine: @MainActor (RecordLineID, String?) -> Void
    let onToggleFold: @MainActor (String, RecordLineID) -> Void
    var onJumpToDiff: (@MainActor (String) -> Void)?
    var onJumpToNetwork: (@MainActor (String) -> Void)?
    var onOpenBoundaryHost: (@MainActor (String) -> Void)?
    var onJumpToTraffic: (@MainActor (RecordLineID) -> Void)?

    @State private var rawOpen = false
    @State private var copiedJSON = false
    @State private var copiedHash = false
    @Environment(\.palette) private var palette

    private var hasSelection: Bool {
        switch entry {
        case nil, .segment, .day: false
        case .folded, .line: true
        }
    }

    /// Whose opinions to read, those of the line shown's computer, and the record they are about: they
    /// are read on each time it grows.
    private struct OpinionsShown: Equatable {
        let computer: UInt64
        let version: UInt64
        let line: RecordLineID?
        let epoch: UInt64
    }

    private var lineShown: RecordLine? {
        if case .line(let item, _, _, _)? = entry { item.line } else { nil }
    }

    private var opinionsShown: OpinionsShown {
        let line = lineShown
        let computer: UInt64 = if case .computer(let id)? = line?.computer { id } else { computerId }
        return OpinionsShown(computer: computer, version: store.recordVersion(of: computer), line: line?.lineID, epoch: store.epoch)
    }

    var body: some View {
        WorkbenchInspectorShell(
            hasSelection: hasSelection,
            emptyText: "No line selected",
            onClose: onClose
        ) {
            headerTitle
        } content: {
            switch entry {
            case nil, .segment, .day:
                EmptyView()
            case .folded(let run):
                foldedBody(run)
            case .line(let item, _, let foldKey, let foldCount):
                singleBody(item, foldKey: foldKey, foldCount: foldCount)
            }
        }
        .onChange(of: entry?.primaryLineID) {
            copiedJSON = false
            copiedHash = false
        }
        .task(id: opinionsShown) {
            guard let line = lineShown else { return }
            await store.readOpinions(computer: opinionsShown.computer, about: line)
        }
        .resetCopyFlash($copiedJSON)
        .resetCopyFlash($copiedHash)
    }

    @ViewBuilder
    private var headerTitle: some View {
        switch entry {
        case nil, .segment, .day:
            Text("Inspector")
                .font(.ravine(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
        case .folded(let run):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(WorkbenchRecordFormatter.kindColumnTitle(run.newest.row))
                    .font(.ravine(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                Text(verbatim: "×\(run.count) folded")
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink3)
            }
            .lineLimit(1)
        case .line(let item, _, _, _):
            let otherName = otherComputerName(item.line)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.kind == .unreadable ? "Unreadable" : WorkbenchRecordFormatter.kindColumnTitle(item.row))
                    .font(.ravine(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                Text(verbatim: "\(WorkbenchFormat.number(item.line.seq))\(otherName.map { " · \($0)" } ?? "")")
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink3)
            }
            .lineLimit(1)
        }
    }

    @ViewBuilder
    private func foldedBody(_ run: RecorderModel.FoldedRun) -> some View {
        let members = Array(run.rows.suffix(60).reversed())
        WorkbenchKeyValueGrid(items: [
            .init(key: "lines", value: "\(WorkbenchFormat.number(run.oldest.line.seq)) – \(WorkbenchFormat.number(run.newest.line.seq))"),
            .init(key: "from", value: RecorderModel.clock(ns: run.oldest.line.timeNs), help: run.oldest.line.timeString),
            .init(key: "to", value: RecorderModel.clock(ns: run.newest.line.timeNs), help: run.newest.line.timeString),
            .init(key: run.isUniform ? "same" : "group", value: run.summaryText),
        ])
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                WorkbenchSectionTitle(title: "LINES", detail: "\(run.count)")
                Spacer(minLength: 0)
                Button {
                    onToggleFold(run.foldKey, run.newest.id)
                } label: {
                    HStack(spacing: 5) {
                        Text("Unfold")
                        KeyCap(text: "Space")
                    }
                }
                .buttonStyle(ActionButtonStyle(role: .secondary, compact: true))
                .focusEffectDisabled()
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(members) { member in
                    let metric = WorkbenchFormat.recordMetric(for: member.line)
                    WorkbenchInspectorLinkRow(
                        seq: member.line.seq,
                        text: member.plainText,
                        trailing: metric.isEmpty ? WorkbenchFormat.clock(ns: member.line.timeNs) : metric,
                        action: { onSelectLine(member.id, run.foldKey) })
                }
            }
        }
    }

    @ViewBuilder
    private func singleBody(_ item: RecorderModel.DisplayRow, foldKey: String?, foldCount: Int?) -> some View {
        let line = item.line
        let isTampered = item.isTampered(failedFrom: failedFrom, computerId: computerId)
        let isBreak = isTampered && line.seq == failedFrom
        let tags = epistemicTags(item: item, isTampered: isTampered, isBreak: isBreak)
        if !tags.isEmpty {
            FlowLayout(spacing: 6) {
                ForEach(Array(tags.enumerated()), id: \.offset) { _, tag in
                    WorkbenchInlineTag(text: tag.text, style: tag.style)
                        .help(tag.help)
                }
            }
        }

        let compName = store.recordName(line.computer)
        WorkbenchKeyValueGrid(items: [
            .init(key: "time", value: RecorderModel.clock(ns: line.timeNs), help: line.timeString),
            .init(key: "computer", value: compName),
            .init(key: "is", value: line.is.rawValue),
        ])

        let fields = WorkbenchRecordFormatter.inspectorFields(item.row)
        if !fields.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                WorkbenchSectionTitle(title: "Fields")
                WorkbenchKeyValueGrid(items: fields.map {
                    .init(key: $0.key, value: $0.value, isAlert: $0.isAlert, isSans: $0.isSans)
                })
            }
        }

        let opinionFields = WorkbenchRecordFormatter.opinionFields(for: item.row, held: store.opinionsByComputer)
        if !opinionFields.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                WorkbenchSectionTitle(title: "Opinion · unverified")
                WorkbenchKeyValueGrid(items: opinionFields.map {
                    .init(key: $0.key, value: $0.value, isAlert: $0.isAlert, isSans: $0.isSans)
                })
            }
        }

        let siblings = sameRequestSiblings(for: item)
        if !siblings.isEmpty, let call = TrafficCallKey(line, in: model.helperRuns) {
            VStack(alignment: .leading, spacing: 8) {
                WorkbenchSectionTitle(title: "Same request", detail: call.conversation.map { "\($0) · \(call.request)" } ?? call.text)
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(siblings) { sibling in
                        let side = sibling.line.fields["side"]?.stringValue ?? ""
                        let toolPart = sibling.line.kind == .toolCall
                            ? (TrafficFactParser.tool(in: sibling.line.fields).map { " · \($0)" } ?? "") : ""
                        let metric = WorkbenchFormat.recordMetric(for: sibling.line)
                        WorkbenchInspectorLinkRow(
                            seq: sibling.line.seq,
                            text: "\(WorkbenchRecordFormatter.kindColumnTitle(sibling.row))\(side.isEmpty ? "" : " · \(side)")\(toolPart)",
                            trailing: metric.isEmpty ? WorkbenchFormat.clock(ns: sibling.line.timeNs) : metric,
                            isCurrent: sibling.id == item.id,
                            action: { onSelectLine(sibling.id, nil) })
                    }
                }
            }
        }

        if !line.prev.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                WorkbenchSectionTitle(title: "Chain")
                HStack(spacing: 8) {
                    Text("prev")
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink3)
                    Text(line.prev)
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(line.prev)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    IconButton(
                        symbol: copiedHash ? "checkmark" : "doc.on.doc",
                        title: copiedHash ? "Copied" : "Copy prev hash",
                        compact: true
                    ) {
                        Clipboard.copy(line.prev)
                        copiedHash = true
                    }
                }
            }
        }

        jumpButtons(item: item, foldKey: foldKey, foldCount: foldCount)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    rawOpen.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.ink3)
                            .rotationEffect(.degrees(rawOpen ? 90 : 0))
                            .ravineAnimation(Motion.select, value: rawOpen)
                        Text("Raw line")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
                WidthLockedCopyButton(copied: copiedJSON, help: "Copy JSON") {
                    Clipboard.copy(line.raw)
                    copiedJSON = true
                } idleContent: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                        Text("Copy JSON")
                    }
                }
            }
            if rawOpen {
                rawJSONBox(item.row)
            }
        }
    }

    @ViewBuilder
    private func jumpButtons(item: RecorderModel.DisplayRow, foldKey: String?, foldCount: Int?) -> some View {
        let line = item.line
        // The other lenses list what Ravine saw, never a report.
        let seen = line.is == .fact
        // A path cut to fit names no file of the diff.
        let diffPath = seen && line.kind == .fileChange && line.fields["path_cut"]?.boolValue != true ? line.fields["path"]?.stringValue : nil
        let netHost = seen && line.kind == .hostReached ? line.reachedHost : nil
        let isCall = seen && (line.kind == .modelCall || line.kind == .toolCall)
        let hasAny = diffPath != nil || netHost != nil || isCall || (foldKey != nil && foldCount != nil)

        if hasAny {
            FlowLayout(spacing: 6) {
                if let diffPath {
                    ActionButton(title: "Show in Diff", role: .secondary, size: .compact) {
                        onJumpToDiff?(diffPath)
                    }
                }
                if let netHost {
                    ActionButton(title: "Show in Network", role: .secondary, size: .compact) {
                        onJumpToNetwork?(netHost)
                    }
                    ActionButton(title: "Boundary", symbol: "shield", role: .secondary, size: .compact) {
                        onOpenBoundaryHost?(netHost)
                    }
                }
                if isCall {
                    ActionButton(title: "Show in Traffic", role: .secondary, size: .compact) {
                        onJumpToTraffic?(item.id)
                    }
                }
                if let foldKey, let foldCount {
                    Button {
                        let target = model.newestLineID(inFoldKey: foldKey) ?? item.id
                        onToggleFold(foldKey, target)
                    } label: {
                        HStack(spacing: 5) {
                            Text("Fold ×\(foldCount)")
                            KeyCap(text: "Space")
                        }
                    }
                    .buttonStyle(ActionButtonStyle(role: .secondary, compact: true))
                    .focusEffectDisabled()
                }
            }
        }
    }

    private func epistemicTags(
        item: RecorderModel.DisplayRow, isTampered: Bool, isBreak: Bool
    ) -> [(text: String, style: WorkbenchInlineTag.Style, help: String)] {
        var out: [(String, WorkbenchInlineTag.Style, String)] = []
        switch item.kind {
        case .report: out.append((DesignCopy.EpistemicBadge.report, .report, "Said by a program, not seen"))
        case .gap: out.append((DesignCopy.EpistemicBadge.gap, .gap, "Lines missing; no total is whole"))
        case .unreadable: out.append((DesignCopy.EpistemicBadge.unreadable, .unreadable, "Bytes do not parse"))
        case .fact, .opinion: break
        }
        if isTampered {
            out.append((
                isBreak ? DesignCopy.EpistemicBadge.verifyFailed : "NOT VERIFIED",
                .verifyFailed,
                isBreak ? "Hash chain breaks here" : "After the break; not verified"
            ))
        }
        return out
    }

    private func sameRequestSiblings(for item: RecorderModel.DisplayRow) -> [RecorderModel.DisplayRow] {
        let line = item.line
        guard line.kind == .modelCall || line.kind == .toolCall,
              let call = TrafficCallKey(line, in: model.helperRuns)
        else { return [] }
        guard let displayIdx = model.displayRow(item.id) else { return [] }
        let storageIdx = LatestFirstIndex.storageIndex(forDisplayRow: displayIdx, count: model.rows.count, base: 0)
        let lo = max(0, storageIdx - 300)
        let hi = min(model.rows.count, storageIdx + 300)
        var found: [RecorderModel.DisplayRow] = []
        for idx in lo..<hi {
            let candidate = model.rows[idx]
            guard candidate.id.scope == item.id.scope,
                  candidate.line.kind == .modelCall || candidate.line.kind == .toolCall,
                  TrafficCallKey(candidate.line, in: model.helperRuns) == call
            else { continue }
            found.append(candidate)
        }
        return found
    }

    private func rawJSONBox(_ row: PresentedRecordLine) -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        return ScrollView(.horizontal) {
            WorkspaceRecordedJSON(
                line: row.line,
                font: .ravineMono(.caption, italic: row.visual.usesItalicText),
                scrollable: true
            )
            .textSelection(.enabled)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(shape.fill(palette.e0))
        .overlay(shape.strokeBorder(palette.line, lineWidth: 1))
    }

    private func otherComputerName(_ line: RecordLine) -> String? {
        guard case .computer(let id) = line.computer, id != computerId else { return nil }
        return store.recordName(line.computer)
    }
}

enum RecordIntegrity {
    static func isTampered(seq: UInt64, failedFrom: UInt64?) -> Bool {
        failedFrom.map { seq >= $0 } ?? false
    }
}

// MARK: - Table

/// Adds what an AppKit table lacks: a hovered row, Esc to clear the selection, Space and fold-pill clicks to toggle consecutive-run folds, a click that selects even when it also brings the window forward, and a redraw of the selected row when the table takes or loses the keyboard focus.
final class RecorderTableView: NSTableView {
    private static let escapeKeyCode: UInt16 = 53
    private static let spaceKeyCode: UInt16 = 49

    /// False while another lens covers the table.
    var isInteractive = true {
        didSet {
            guard isInteractive != oldValue else { return }
            if isInteractive {
                refreshHover()
            } else {
                isLiveScrolling = false
                clearHover()
                if window?.firstResponder === self { window?.makeFirstResponder(nil) }
            }
        }
    }

    private(set) var hoveredRow = -1
    private var hoveredFoldRow = -1
    private var hoverArea: NSTrackingArea?
    private var isLiveScrolling = false
    private var isFocused = false

    /// The color of the keyboard focus ring.
    var focusColor: NSColor = .keyboardFocusIndicatorColor {
        didSet { updateFocusRing() }
    }

    /// Called when the user clicks a fold pill/bracket or presses Space on a foldable row.
    var onToggleFoldRow: (@MainActor (Int) -> Bool)?

    override var acceptsFirstResponder: Bool { isInteractive }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(focusRingInputsChanged), name: KeyboardFocusTracker.didChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(focusRingInputsChanged), name: NSTableView.selectionDidChangeNotification, object: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { focusChanged(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { focusChanged(false) }
        return resigned
    }

    private func focusChanged(_ isFocused: Bool) {
        self.isFocused = isFocused
        if selectedRow >= 0 { rowView(atRow: selectedRow, makeIfNecessary: false)?.needsDisplay = true }
        updateFocusRing()
    }

    @objc private func focusRingInputsChanged() {
        updateFocusRing()
    }

    private func updateFocusRing() {
        guard let scroll = enclosingScrollView else { return }
        let shows = Self.showsFocusRing(
            isFocused: isFocused, hasSelection: selectedRow >= 0,
            isKeyboardNavigating: KeyboardFocusTracker.shared.isKeyboardNavigating)
        scroll.wantsLayer = true
        scroll.layer?.borderColor = focusColor.cgColor
        scroll.layer?.borderWidth = shows ? Metrics.focusRingWidth : 0
    }

    static func showsFocusRing(isFocused: Bool, hasSelection: Bool, isKeyboardNavigating: Bool) -> Bool {
        isFocused && !hasSelection && isKeyboardNavigating
    }

    /// Called when Escape is pressed with no row selected, or when a shell dock/overlay takes Escape before clearing table selection.
    var escapeToShellFirst = false
    var onEscape: (@MainActor @Sendable () -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == Self.escapeKeyCode {
            cancelOperation(self)
        } else if event.keyCode == Self.spaceKeyCode,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  selectedRow >= 0,
                  onToggleFoldRow?(selectedRow) == true {
            return
        } else {
            super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let clicked = row(at: point)
        if clicked >= 0,
           let cell = view(atColumn: 0, row: clicked, makeIfNecessary: false) as? FlightRecorderRowView {
            let local = cell.convert(point, from: self)
            if cell.hitTestsFold(at: local), onToggleFoldRow?(clicked) == true {
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if isInteractive, !escapeToShellFirst, selectedRow >= 0 {
            deselectAll(nil)
        } else {
            onEscape?()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverArea == nil else { return }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self,
            userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        hover(at: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        hover(at: event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        clearHover()
    }

    private func hover(at event: NSEvent) {
        guard isInteractive, !isLiveScrolling else { return }
        let point = convert(event.locationInWindow, from: nil)
        let r = row(at: point)
        setHoveredRow(r)
        updateFoldHover(row: r, tablePoint: point)
    }

    func clearHover() {
        setHoveredRow(-1)
        setHoveredFoldRow(-1)
    }

    /// Finds the hovered row again after the rows moved under a pointer that did not.
    func refreshHover() {
        guard isInteractive, !isLiveScrolling, let window else {
            clearHover()
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let r = visibleRect.contains(point) ? row(at: point) : -1
        setHoveredRow(r)
        updateFoldHover(row: r, tablePoint: point)
    }

    private func setHoveredRow(_ row: Int) {
        guard row != hoveredRow else { return }
        let previous = hoveredRow
        hoveredRow = row
        for (index, hovered) in [(previous, false), (row, true)] where index >= 0 && index < numberOfRows {
            if let rowView = rowView(atRow: index, makeIfNecessary: false) as? RecorderRowView {
                rowView.isHovered = hovered && !rowView.isSegment
            }
        }
    }

    private func updateFoldHover(row: Int, tablePoint: NSPoint) {
        guard row >= 0, row < numberOfRows,
              let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? FlightRecorderRowView
        else {
            setHoveredFoldRow(-1)
            return
        }
        let local = cell.convert(tablePoint, from: self)
        setHoveredFoldRow(cell.hitTestsFold(at: local) ? row : -1)
    }

    private func setHoveredFoldRow(_ row: Int) {
        guard row != hoveredFoldRow else { return }
        let previous = hoveredFoldRow
        hoveredFoldRow = row
        if previous >= 0, previous < numberOfRows,
           let cell = view(atColumn: 0, row: previous, makeIfNecessary: false) as? FlightRecorderRowView {
            cell.isFoldHovered = false
        }
        if row >= 0, row < numberOfRows,
           let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? FlightRecorderRowView {
            cell.isFoldHovered = true
        }
    }

    func observeScrolling(of scroll: NSScrollView) {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(liveScrollStarted), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(liveScrollEnded), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }

    /// No hover while the rows fly by: it would redraw two rows on every frame.
    @objc private func liveScrollStarted() {
        isLiveScrolling = true
        clearHover()
    }

    @objc private func liveScrollEnded() {
        isLiveScrolling = false
        refreshHover()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else {
            isLiveScrolling = false
            clearHover()
            return
        }
        center.addObserver(self, selector: #selector(windowKeyStateChanged), name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(windowKeyStateChanged), name: NSWindow.didResignKeyNotification, object: window)
    }

    /// The selected row updates focus ring border when the window key state changes.
    @objc private func windowKeyStateChanged() {
        guard selectedRow >= 0 else { return }
        rowView(atRow: selectedRow, makeIfNecessary: false)?.needsDisplay = true
    }
}

/// Draws workbench elevation fills (`e0` segment header, `e2` hover, `e3` selection with `line2` focus inset) across the full 28pt row.
final class RecorderRowView: NSTableRowView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("RecorderRow")

    var palette = Palette(scheme: .dark) {
        didSet { if palette != oldValue { needsDisplay = true } }
    }

    var isSegment = false {
        didSet { if isSegment != oldValue { needsDisplay = true } }
    }

    /// Holds a date and no line, so the pointer over it changes nothing.
    var isDay = false {
        didSet { if isDay != oldValue { needsDisplay = true } }
    }

    var isGap = false {
        didSet { if isGap != oldValue { needsDisplay = true } }
    }

    var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isSelected: Bool {
        didSet { if isSelected != oldValue { needsDisplay = true } }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let resized = frame.size != newSize
        super.setFrameSize(newSize)
        if resized { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The palette sets every text color itself.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawBackground(in dirtyRect: NSRect) {
        if isSegment {
            palette.nsE0.setFill()
            bounds.fill(using: .sourceOver)
            return
        }
        if isHovered, !isSelected, !isDay {
            palette.nsE2.setFill()
            bounds.fill(using: .sourceOver)
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        if isSegment {
            palette.nsE0.setFill()
            bounds.fill(using: .sourceOver)
            return
        }
        palette.nsE3.setFill()
        bounds.fill(using: .sourceOver)
        let isFocusedTable = (window?.isKeyWindow ?? false) && superview != nil && window?.firstResponder === superview
        if isFocusedTable {
            palette.nsLine2.setStroke()
            let path = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
            path.lineWidth = 1
            path.stroke()
        }
    }

    override func drawSeparator(in dirtyRect: NSRect) {}
}

/// One virtual 28pt workbench row rendered directly in CoreText & CoreGraphics.
final class FlightRecorderRowView: NSView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("FlightRecorderRow")

    private static let seqFont = RavineFonts.monoNSFont(size: 12, weight: .regular)
    private static let timeFont = RavineFonts.monoNSFont(size: 12, weight: .regular)
    private static let kindFont = RavineFonts.nsFont(size: 12.5, weight: .regular)
    private static let summarySansFont = RavineFonts.nsFont(size: 12.5, weight: .regular)
    private static let summarySansMediumFont = RavineFonts.nsFont(size: 12.5, weight: .medium)
    private static let summaryReportFont = RavineFonts.nsFont(size: 12.5, weight: .regular, italic: true)
    private static let summaryMonoFont = RavineFonts.monoNSFont(size: 12, weight: .regular)
    private static let metricFont = RavineFonts.monoNSFont(size: 12, weight: .regular)
    private static let foldFont = RavineFonts.monoNSFont(size: 11, weight: .medium)
    private static let tagFont = RavineFonts.monoNSFont(size: 9.5, weight: .medium)
    private static let segmentNameFont = RavineFonts.nsFont(size: 10.5, weight: .medium)
    private static let segmentDetailFont = RavineFonts.monoNSFont(size: 11.5, weight: .regular)

    private struct CachedLines {
        let seq: CTLine
        let time: CTLine
        let kind: CTLine
        let summary: CTLine
        let summaryEllipsis: CTLine
        let metric: CTLine?
        let foldText: CTLine?
        let leadingTag: (line: CTLine, kind: EpistemicKind)?
        let verifyTag: CTLine?
    }

    private struct CachedSegment {
        let name: CTLine
        let detail: CTLine
    }

    private var entry: RecorderModel.DisplayEntry?
    private var cached: CachedLines?
    private var cachedSegment: CachedSegment?
    private var cachedDay: CTLine?
    private var palette = Palette(scheme: .dark)
    private var phase: CGFloat = 0
    private var failedFrom: UInt64?
    private var computerId: UInt64 = 0

    /// Updated on draw so `RecorderTableView` can hit-test clicks and hover directly on the fold pill/bracket.
    private(set) var foldPillRect: CGRect = .zero
    private(set) var foldBracketRect: CGRect = .zero

    var isFoldHovered = false {
        didSet { if isFoldHovered != oldValue { needsDisplay = true } }
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        let resized = frame.size != newSize
        super.setFrameSize(newSize)
        if resized { needsDisplay = true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.reuseIdentifier
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func hitTestsFold(at localPoint: NSPoint) -> Bool {
        (!foldPillRect.isEmpty && foldPillRect.insetBy(dx: -2, dy: -2).contains(localPoint))
            || (!foldBracketRect.isEmpty && foldBracketRect.contains(localPoint))
    }

    func configure(
        _ entry: RecorderModel.DisplayEntry, palette: Palette, phase: CGFloat,
        failedFrom: UInt64?, computerId: UInt64
    ) {
        let entryChanged = self.entry != entry
        let paletteChanged = self.palette != palette
        let verifyChanged = self.failedFrom != failedFrom || self.computerId != computerId
        if entryChanged || paletteChanged || verifyChanged {
            self.entry = entry
            cached = nil
            cachedSegment = nil
            cachedDay = nil
        }
        let phaseChanged: Bool = {
            guard self.phase != phase else { return false }
            switch entry {
            case .segment, .day:
                return false
            case .folded(let run):
                return run.newest.kind == .report || run.newest.kind == .gap
                    || run.newest.isTampered(failedFrom: failedFrom, computerId: computerId)
            case .line(let item, _, _, _):
                return item.kind == .report || item.kind == .gap
                    || item.isTampered(failedFrom: failedFrom, computerId: computerId)
            }
        }()
        self.phase = phase
        guard entryChanged || paletteChanged || phaseChanged || verifyChanged else { return }
        self.palette = palette
        self.failedFrom = failedFrom
        self.computerId = computerId
        if entryChanged || verifyChanged {
            updateToolTip(for: entry)
        }
        needsDisplay = true
    }

    private func updateToolTip(for entry: RecorderModel.DisplayEntry) {
        switch entry {
        case .segment, .day:
            toolTip = nil
        case .folded(let run):
            let item = run.newest
            let tampered = item.isTampered(failedFrom: failedFrom, computerId: computerId)
            toolTip = (tampered ? "\(DesignCopy.EpistemicBadge.verifyFailed), " : "") + item.row.visual.accessibilityPrefix
        case .line(let item, _, _, _):
            let tampered = item.isTampered(failedFrom: failedFrom, computerId: computerId)
            toolTip = (tampered ? "\(DesignCopy.EpistemicBadge.verifyFailed), " : "") + item.row.visual.accessibilityPrefix
        }
    }

    override func accessibilityLabel() -> String? {
        guard let entry else { return nil }
        switch entry {
        case .segment(_, let name, let detail):
            return "\(name) \(detail)"
        case .day(_, let ns):
            return WorkbenchFormat.day(ns: ns)
        case .folded(let run):
            let item = run.newest
            let tampered = item.isTampered(failedFrom: failedFrom, computerId: computerId)
            let prefix = tampered ? "\(DesignCopy.EpistemicBadge.verifyFailed), " : ""
            return "\(prefix)\(item.row.visual.accessibilityText("\(WorkbenchRecordFormatter.kindColumnTitle(item.row)), \(run.summaryText), folded \(run.count) lines"))"
        case .line(let item, _, _, _):
            let tampered = item.isTampered(failedFrom: failedFrom, computerId: computerId)
            let prefix = tampered ? "\(DesignCopy.EpistemicBadge.verifyFailed), " : ""
            return prefix + item.row.visual.accessibilityText("\(WorkbenchRecordFormatter.kindColumnTitle(item.row)), \(item.plainText)")
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let entry, let context = NSGraphicsContext.current?.cgContext else { return }
        foldPillRect = .zero
        foldBracketRect = .zero

        if case .segment(_, let computerName, let spanDetail) = entry {
            drawSegment(computerName: computerName, spanDetail: spanDetail, context: context)
            return
        }
        if case .day(_, let ns) = entry {
            drawDay(ns: ns, context: context)
            return
        }

        let item: RecorderModel.DisplayRow
        let bracket: RecorderModel.FoldBracket?
        let foldCount: Int?
        let isFolded: Bool
        let isVerifyBreak: Bool

        switch entry {
        case .segment, .day:
            return
        case .folded(let run):
            item = run.newest
            bracket = nil
            foldCount = run.count
            isFolded = true
            isVerifyBreak = run.containsVerifyBreak(failedFrom: failedFrom, computerId: computerId)
        case .line(let row, let br, _, let fc):
            item = row
            bracket = br
            foldCount = br == .top ? fc : nil
            isFolded = false
            isVerifyBreak = row.id.scope == .computer(computerId) && failedFrom == row.id.seq
        }

        let isTampered = item.isTampered(failedFrom: failedFrom, computerId: computerId)

        // 1. Leftmost 2pt solid carmine verify-break bar (.vfmark)
        if isVerifyBreak {
            context.setFillColor(palette.cgColor(.carmine))
            context.fill(CGRect(x: 0, y: 0, width: 2, height: bounds.height))
        }

        // 2. 12pt fold bracket column (.bk)
        if let bracket {
            foldBracketRect = CGRect(x: 0, y: 0, width: 12, height: bounds.height)
            drawFoldBracket(bracket, context: context)
        }

        // 3. 3pt epistemic rail at x = 12pt + 10pt right margin (.rl)
        drawWorkbenchRail(kind: item.kind, isTampered: isTampered, context: context)

        let lines = cached ?? makeCachedLines(entry: entry, item: item, foldCount: foldCount, isVerifyBreak: isVerifyBreak)
        cached = lines

        // 4. 58pt right-aligned seq (x = 25 ..< 83)
        let seqRect = CGRect(x: 25, y: 0, width: 58, height: bounds.height)
        Self.draw(lines.seq, in: seqRect, color: palette.nsInk3, alignment: .right, context: context)

        // 5. 16pt padding + 104pt local timestamp with millis (x = 99 ..< 203)
        let timeRect = CGRect(x: 99, y: 0, width: 104, height: bounds.height)
        Self.draw(lines.time, in: timeRect, color: palette.nsInk2, context: context)

        // 6. 66pt Kind column (x = 203 ..< 269)
        let kindRect = CGRect(x: 203, y: 0, width: 66, height: bounds.height)
        Self.draw(lines.kind, in: kindRect, color: palette.nsInk2, context: context)

        // Reserve right side: 14pt right padding, optional metric, optional fold pill
        var right = bounds.maxX - 14
        if let metric = lines.metric {
            let mw = ceil(Self.width(metric))
            let mRect = CGRect(x: max(269, right - mw), y: 0, width: mw, height: bounds.height)
            Self.draw(metric, in: mRect, color: palette.nsInk3, alignment: .right, context: context)
            right = mRect.minX - 14
        }

        if let foldLine = lines.foldText {
            let showChevron = !isFolded && bracket == .top
            let textW = ceil(Self.width(foldLine))
            let pillW = textW + 12 + (showChevron ? 12 : 0)
            let pillX = right - pillW
            if pillX >= 280 {
                let pillRect = CGRect(x: pillX, y: (bounds.height - 18) / 2, width: pillW, height: 18)
                foldPillRect = pillRect
                drawFoldPill(foldLine, in: pillRect, showChevron: showChevron, context: context)
                right = pillRect.minX - 8
            }
        }

        // 7. Leading inline epistemic tag (UNVERIFIED REPORT / RECORD GAP / UNREADABLE LINE)
        var summaryX: CGFloat = 269
        if let leading = lines.leadingTag {
            let tagW = ceil(Self.width(leading.line)) + (leading.kind == .unreadable ? 12 : 10)
            if summaryX + tagW < right {
                let tagRect = CGRect(x: summaryX, y: (bounds.height - 16) / 2, width: tagW, height: 16)
                drawInlineTag(leading.line, in: tagRect, kind: leading.kind, verifyFailed: false, context: context)
                summaryX += tagW + 8
            }
        }

        // Optional trailing VERIFY FAILED tag
        var summaryRight = right
        var verifyTagRect: CGRect?
        if let verifyLine = lines.verifyTag {
            let tagW = ceil(Self.width(verifyLine)) + 10
            let naturalSummaryW = ceil(Self.width(lines.summary))
            if summaryX + naturalSummaryW + 8 + tagW <= right {
                verifyTagRect = CGRect(x: summaryX + naturalSummaryW + 8, y: (bounds.height - 16) / 2, width: tagW, height: 16)
            } else if right - tagW - 8 > summaryX + 24 {
                verifyTagRect = CGRect(x: right - tagW, y: (bounds.height - 16) / 2, width: tagW, height: 16)
                summaryRight = right - tagW - 8
            }
        }

        // 8. Rich multi-attribute summary CTLine
        let summaryRect = CGRect(x: summaryX, y: 0, width: max(0, summaryRight - summaryX), height: bounds.height)
        Self.draw(lines.summary, in: summaryRect, ellipsis: lines.summaryEllipsis, context: context)

        if let verifyLine = lines.verifyTag, let rect = verifyTagRect {
            drawInlineTag(verifyLine, in: rect, kind: .fact, verifyFailed: true, context: context)
        }
    }

    private func drawSegment(computerName: String, spanDetail: String, context: CGContext) {
        let seg = cachedSegment ?? {
            let nameAttr = NSAttributedString(string: computerName.uppercased(), attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): Self.segmentNameFont,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                NSAttributedString.Key(kCTKernAttributeName as String): CGFloat(0.84),
            ])
            let built = CachedSegment(
                name: CTLineCreateWithAttributedString(nameAttr),
                detail: Self.plainLine(spanDetail, font: Self.segmentDetailFont))
            cachedSegment = built
            return built
        }()
        let nameW = ceil(Self.width(seg.name))
        Self.draw(seg.name, in: CGRect(x: 14, y: 0, width: nameW, height: bounds.height), color: palette.nsInk3, context: context)
        let detailX = 14 + nameW + 8
        Self.draw(
            seg.detail,
            in: CGRect(x: detailX, y: 0, width: max(0, bounds.maxX - 14 - detailX), height: bounds.height),
            color: palette.nsInk2, context: context)
    }

    /// The date in the time column, then a hairline across the row.
    private func drawDay(ns: Int64, context: CGContext) {
        let date = cachedDay ?? Self.plainLine(WorkbenchFormat.day(ns: ns), font: Self.segmentDetailFont)
        cachedDay = date
        let width = ceil(Self.width(date))
        Self.draw(date, in: CGRect(x: 99, y: 0, width: width, height: bounds.height), color: palette.nsInk3, context: context)
        context.setFillColor(palette.cgColor(.line))
        let y = floor(bounds.midY)
        context.fill(CGRect(x: 12, y: y, width: 99 - 8 - 12, height: 1))
        let after = 99 + width + 8
        context.fill(CGRect(x: after, y: y, width: max(0, bounds.maxX - 14 - after), height: 1))
    }

    private func drawFoldBracket(_ bracket: RecorderModel.FoldBracket, context: CGContext) {
        context.saveGState()
        context.setStrokeColor(palette.cgColor(.ink2))
        context.setLineWidth(1)
        let x: CGFloat = 5.5
        let h = bounds.height
        context.beginPath()
        switch bracket {
        case .top:
            context.move(to: CGPoint(x: 10, y: 9.5))
            context.addLine(to: CGPoint(x: x, y: 9.5))
            context.addLine(to: CGPoint(x: x, y: h))
        case .mid:
            context.move(to: CGPoint(x: x, y: 0))
            context.addLine(to: CGPoint(x: x, y: h))
        case .bot:
            context.move(to: CGPoint(x: x, y: 0))
            context.addLine(to: CGPoint(x: x, y: h - 9.5))
            context.addLine(to: CGPoint(x: 10, y: h - 9.5))
        }
        context.strokePath()
        context.restoreGState()
    }

    private func drawWorkbenchRail(kind: EpistemicKind, isTampered: Bool, context: CGContext) {
        let x: CGFloat = 12
        let h = bounds.height
        context.saveGState()
        switch kind {
        case .fact:
            if isTampered {
                context.setStrokeColor(palette.cgColor(.carmine))
                context.setLineWidth(2)
                context.setLineDash(phase: phase, lengths: [4, 3])
                context.move(to: CGPoint(x: x + 1, y: 0))
                context.addLine(to: CGPoint(x: x + 1, y: h))
                context.strokePath()
            } else {
                context.setFillColor(palette.swatch(.ink3).opacity(0.55).cgColor)
                context.fill(CGRect(x: x, y: 0, width: 2, height: h))
            }
        case .report:
            context.setFillColor(isTampered ? palette.cgColor(.carmine) : palette.cgColor(.ink2))
            for dot in EpistemicRailGeometry.dotRects(height: h, phase: phase) {
                context.fill(CGRect(x: x, y: dot.minY, width: 2, height: dot.height))
            }
        case .gap:
            context.setStrokeColor(isTampered ? palette.cgColor(.carmine) : palette.cgColor(.amber))
            context.setLineWidth(2)
            context.setLineDash(phase: phase, lengths: [4, 3])
            context.move(to: CGPoint(x: x + 1, y: 0))
            context.addLine(to: CGPoint(x: x + 1, y: h))
            context.strokePath()
        case .unreadable:
            context.setFillColor(isTampered ? palette.cgColor(.carmine) : palette.cgColor(.ink2))
            context.fill(CGRect(x: x, y: 0, width: 1, height: h))
            context.fill(CGRect(x: x + 2, y: 0, width: 1, height: h))
        case .opinion:
            let railRect = CGRect(x: x - 4, y: 0, width: EpistemicRailGeometry.width, height: h)
            let swatch = palette.railSwatch(.opinion, tampered: isTampered)
            EpistemicRailGeometry.draw(
                .diamond, color: swatch.nsColor,
                stemOpacity: EpistemicRailGeometry.stemOpacity(highContrast: palette.highContrast),
                in: railRect, phase: phase, tampered: isTampered)
        }
        context.restoreGState()
    }

    private func drawFoldPill(_ text: CTLine, in rect: CGRect, showChevron: Bool, context: CGContext) {
        context.saveGState()
        let path = CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        let bg = isFoldHovered
            ? (palette.nsE4.blended(withFraction: 0.25, of: palette.nsInk3) ?? palette.nsE4)
            : palette.nsE4
        context.addPath(path)
        context.setFillColor(bg.cgColor)
        context.fillPath()

        // Top 1px specular hairline matching `--spec`
        if let spec = palette.shadow(.spec).first {
            context.saveGState()
            context.addPath(path)
            context.clip()
            context.setFillColor(spec.color.cgColor)
            context.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 1))
            context.restoreGState()
        }

        let fg = isFoldHovered ? palette.nsInk : palette.nsInk2
        let textW = ceil(Self.width(text))
        Self.draw(text, in: CGRect(x: rect.minX + 6, y: rect.minY, width: textW, height: rect.height), color: fg, context: context)

        if showChevron {
            let cx = rect.maxX - 9
            let cy = rect.midY
            context.setStrokeColor(fg.cgColor)
            context.setLineWidth(1.2)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.beginPath()
            context.move(to: CGPoint(x: cx - 3, y: cy - 1.5))
            context.addLine(to: CGPoint(x: cx, y: cy + 1.5))
            context.addLine(to: CGPoint(x: cx + 3, y: cy - 1.5))
            context.strokePath()
        }
        context.restoreGState()
    }

    private func drawInlineTag(
        _ text: CTLine, in rect: CGRect, kind: EpistemicKind, verifyFailed: Bool, context: CGContext
    ) {
        context.saveGState()
        let strokeRect = rect.insetBy(dx: 0.5, dy: 0.5)
        let radius: CGFloat = Metrics.Radius.badge
        let fg: NSColor
        if verifyFailed {
            fg = palette.nsCarmine
            context.setStrokeColor(palette.cgColor(.carmine))
            context.setLineWidth(1)
            context.addPath(CGPath(roundedRect: strokeRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.strokePath()
        } else {
            switch kind {
            case .report:
                fg = palette.nsInk2
                context.setStrokeColor(palette.cgColor(.ink3))
                context.setLineWidth(1)
                context.setLineDash(phase: 0, lengths: [1.5, 2])
                context.addPath(CGPath(roundedRect: strokeRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.strokePath()
            case .gap:
                fg = palette.nsAmber
                context.setStrokeColor(palette.cgColor(.amber))
                context.setLineWidth(1)
                context.addPath(CGPath(roundedRect: strokeRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.strokePath()
            case .unreadable:
                fg = palette.nsInk2
                context.setStrokeColor(palette.cgColor(.ink3))
                context.setLineWidth(1)
                context.addPath(CGPath(roundedRect: strokeRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.strokePath()
                let inner = strokeRect.insetBy(dx: 2, dy: 2)
                context.addPath(CGPath(roundedRect: inner, cornerWidth: max(1, radius - 2), cornerHeight: max(1, radius - 2), transform: nil))
                context.strokePath()
            case .fact, .opinion:
                fg = palette.nsInk2
            }
        }
        let padX: CGFloat = (!verifyFailed && kind == .unreadable) ? 6 : 5
        Self.draw(text, in: rect.insetBy(dx: padX, dy: 0), color: fg, context: context)
        context.restoreGState()
    }

    private func makeCachedLines(
        entry: RecorderModel.DisplayEntry,
        item: RecorderModel.DisplayRow,
        foldCount: Int?,
        isVerifyBreak: Bool
    ) -> CachedLines {
        let metricText = if case .folded(let run) = entry {
            run.aggregatedMetric
        } else {
            WorkbenchFormat.recordMetric(for: item.line)
        }
        let summaryAttr: NSAttributedString
        if case .folded(let run) = entry, !run.isUniform {
            let font = item.kind == .report ? Self.summaryReportFont : Self.summaryMonoFont
            let color = item.kind == .report ? palette.nsInk2 : palette.nsInk
            summaryAttr = NSAttributedString(string: run.summaryText, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
            ])
        } else {
            summaryAttr = WorkbenchRecordFormatter.attributedSummary(
                item.row, on: item.host, port: item.port, takenBack: item.takenBack,
                sans: Self.summarySansFont,
                sansMedium: Self.summarySansMediumFont,
                sansItalic: Self.summaryReportFont,
                mono: Self.summaryMonoFont,
                palette: palette)
        }
        let ellipsisFont = item.kind == .report ? Self.summaryReportFont : Self.summarySansFont
        let ellipsisColor = item.kind == .report ? palette.nsInk2 : palette.nsInk3
        let ellipsisAttr = NSAttributedString(string: "…", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): ellipsisFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): ellipsisColor.cgColor,
        ])
        let leadingTag: (CTLine, EpistemicKind)? = {
            switch item.kind {
            case .report: return (Self.tagLine(DesignCopy.EpistemicBadge.report), .report)
            case .gap: return (Self.tagLine(DesignCopy.EpistemicBadge.gap), .gap)
            case .unreadable: return (Self.tagLine(DesignCopy.EpistemicBadge.unreadable), .unreadable)
            case .fact, .opinion: return nil
            }
        }()
        return CachedLines(
            seq: Self.plainLine(WorkbenchFormat.number(item.line.seq), font: Self.seqFont),
            time: Self.plainLine(RecorderModel.clock(ns: item.line.timeNs), font: Self.timeFont),
            kind: Self.plainLine(WorkbenchRecordFormatter.kindColumnTitle(item.row), font: Self.kindFont),
            summary: CTLineCreateWithAttributedString(summaryAttr),
            summaryEllipsis: CTLineCreateWithAttributedString(ellipsisAttr),
            metric: metricText.isEmpty ? nil : Self.plainLine(metricText, font: Self.metricFont),
            foldText: foldCount.map { Self.plainLine("×\($0)", font: Self.foldFont) },
            leadingTag: leadingTag,
            verifyTag: isVerifyBreak ? Self.tagLine(DesignCopy.EpistemicBadge.verifyFailed) : nil)
    }

    private static func plainLine(_ value: String, font: NSFont) -> CTLine {
        let text = NSAttributedString(string: value, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
        return CTLineCreateWithAttributedString(text)
    }

    private static func tagLine(_ value: String) -> CTLine {
        let text = NSAttributedString(string: value, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): tagFont,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            NSAttributedString.Key(kCTKernAttributeName as String): CGFloat(0.665),
        ])
        return CTLineCreateWithAttributedString(text)
    }

    private static func width(_ line: CTLine) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private enum HorizontalAlignment { case left, right }

    /// Draws `text` centered on `rect`'s height, in `color` where its attributes name none, cut with `ellipsis` when it is wider.
    private static func draw(
        _ text: CTLine, in rect: CGRect, color: NSColor? = nil, alignment: HorizontalAlignment = .left,
        ellipsis: CTLine? = nil, context: CGContext
    ) {
        guard rect.width > 0 else { return }
        let drawnLine = if let ellipsis, width(text) > rect.width {
            CTLineCreateTruncatedLine(text, rect.width, .end, ellipsis) ?? text
        } else { text }
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let lineW = CGFloat(CTLineGetTypographicBounds(drawnLine, &ascent, &descent, nil))
        let x = alignment == .right ? rect.maxX - lineW : rect.minX
        context.saveGState()
        context.clip(to: rect)
        context.translateBy(x: x, y: (rect.midY + (ascent - descent) / 2).rounded())
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        if let color { context.setFillColor(color.cgColor) }
        CTLineDraw(drawnLine, context)
        context.restoreGState()
    }
}
