import Darwin
import Foundation
import RavineAppCore
import RavineClient

/// The eight line kinds in the workbench Kinds menu (`design/copy.json`).
enum RecordKindFilter: String, CaseIterable, Hashable, Identifiable, Sendable {
    case modelCall = "model_call"
    case toolCall = "tool_call"
    case fileChange = "file_change"
    case hostReached = "host_reached"
    case report = "report"
    case control = "control"
    case gap = "gap"
    case unreadable = "unreadable"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .modelCall: DesignCopy.KindLabel.modelCall
        case .toolCall: DesignCopy.KindLabel.toolCall
        case .fileChange: DesignCopy.KindLabel.fileChange
        case .hostReached: DesignCopy.KindLabel.hostReached
        case .report: DesignCopy.KindLabel.report
        case .control: DesignCopy.KindLabel.control
        case .gap: DesignCopy.KindLabel.gap
        case .unreadable: "Unreadable"
        }
    }

    init(particle: ApertureParticleKind) {
        switch particle {
        case .model: self = .modelCall
        case .tool: self = .toolCall
        case .file: self = .fileChange
        case .host: self = .hostReached
        case .report: self = .report
        case .gap: self = .gap
        case .unreadable: self = .unreadable
        }
    }

    static func of(_ row: PresentedRecordLine) -> RecordKindFilter {
        switch row.kind {
        case .gap: return .gap
        case .report: return .report
        case .unreadable: return .unreadable
        case .fact, .opinion: break
        }
        switch row.line.kind {
        case .modelCall: return .modelCall
        case .toolCall: return .toolCall
        case .fileChange: return .fileChange
        case .hostReached: return .hostReached
        case .report: return .report
        case .gap, .diskGap, .silence: return .gap
        case .event, .control, .other, .mark, .caller, .keychainStore, .firstSeenHost, .lookup, .handshakeFailed,
             .requestRefused, .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
             .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten, .websocket,
             .held, .holdEnded, .yesSpent, .hostReconnected, .network, .service, .serviceCall, .headerSet, .headerRemoved: return .control
        }
    }
}

/// Time span of the currently selected Record line (or folded run) so the 58pt Spine draws its
/// Clay timing needle or folded bracket directly over the strata.
struct SelectedRecordTimeSpan: Equatable, Sendable {
    let computerId: UInt64
    let startNs: Int64
    let endNs: Int64
}

/// Live counts shown beside the four tabs of the single 36pt Workspace Lens Bar.
struct LensCounts: Equatable, Sendable {
    var record: Int = 0
    var diff: Int = 0
    var network: Int = 0
    var traffic: Int = 0
}

/// Keyboard row-navigation event routed from `ComputerWorkspaceView` to Diff, Network, and Traffic.
struct LensStepEvent: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case step(Int)
        case newest
    }

    let id: UUID
    let lens: ComputerLens
    let action: Action

    init(id: UUID = UUID(), lens: ComputerLens, action: Action) {
        self.id = id
        self.lens = lens
        self.action = action
    }
}

/// Exact number, byte, token, duration and clock formatting matching `design/workbench/index.html`.
enum WorkbenchFormat {
    private static let narrowSpace = "\u{202F}"

    static func number(_ value: Int) -> String {
        number(UInt64(max(0, value)))
    }

    static func number(_ value: UInt64) -> String {
        let digits = String(value)
        guard digits.count > 3 else { return digits }
        var out = ""
        out.reserveCapacity(digits.count + digits.count / 3)
        for (idx, ch) in digits.enumerated() {
            if idx > 0 && (digits.count - idx) % 3 == 0 { out.append(narrowSpace) }
            out.append(ch)
        }
        return out
    }

    static func bytes(_ value: UInt64) -> String {
        if value < 1_000 { return "\(value) B" }
        if value < 1_000_000 {
            let kb = Double(value) / 1_000
            return kb < 10 ? String(format: "%.1f KB", kb) : String(format: "%.0f KB", kb)
        }
        return String(format: "%.1f MB", Double(value) / 1_000_000)
    }

    static func signedBytes(_ delta: Int64) -> String {
        let sign = delta > 0 ? "+" : delta < 0 ? "−" : "±"
        let mag = delta == Int64.min ? UInt64(Int64.max) + 1 : UInt64(abs(delta))
        return sign + bytes(mag)
    }

    static func tokens(_ value: UInt64) -> String {
        value < 1_000 ? String(value) : String(format: "%.1fk", Double(value) / 1_000)
    }

    static func durationMs(_ ms: UInt64) -> String {
        ms < 1_000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1_000)
    }

    static func gapPrefixed(_ text: String, count: Int, hasGap: Bool) -> String {
        (hasGap && count > 0) ? "≥\(text)" : text
    }

    static func gapPrefixed(_ value: UInt64, hasGap: Bool) -> String {
        gapPrefixed(number(value), count: value > 0 ? 1 : 0, hasGap: hasGap)
    }

    /// Local `HH:MM:SS.mmm` using lock-free `localtime_r`.
    static func clockWithMillis(ns: Int64) -> String {
        var secs = time_t(ns / 1_000_000_000)
        var rem = ns % 1_000_000_000
        if rem < 0 {
            secs -= 1
            rem += 1_000_000_000
        }
        let ms = Int(rem / 1_000_000)
        var tm = Darwin.tm()
        localtime_r(&secs, &tm)
        return String(format: "%02d:%02d:%02d.%03d", tm.tm_hour, tm.tm_min, tm.tm_sec, ms)
    }

    /// Local `HH:MM:SS`.
    static func clock(ns: Int64) -> String {
        var secs = time_t(ns / 1_000_000_000)
        if ns % 1_000_000_000 < 0 { secs -= 1 }
        var tm = Darwin.tm()
        localtime_r(&secs, &tm)
        return String(format: "%02d:%02d:%02d", tm.tm_hour, tm.tm_min, tm.tm_sec)
    }

    /// Local `HH:MM`.
    static func hourMinute(ns: Int64) -> String {
        var secs = time_t(ns / 1_000_000_000)
        if ns % 1_000_000_000 < 0 { secs -= 1 }
        var tm = Darwin.tm()
        localtime_r(&secs, &tm)
        return String(format: "%02d:%02d", tm.tm_hour, tm.tm_min)
    }

    /// Right-aligned per-line metric matching `lineMetric(l)` in `design/workbench/index.html`.
    static func recordMetric(for line: RecordLine) -> String {
        let f = line.fields
        switch line.kind {
        case .modelCall:
            let side = f["side"]?.stringValue ?? ""
            if side == "request" {
                if let out = f["bytes_out"]?.uint64Value { return "↑ \(bytes(out))" }
                return ""
            }
            var parts: [String] = []
            if let ti = f["tokens_in"]?.uint64Value ?? TrafficFactParser.tokensIn(in: f) { parts.append("\(tokens(ti)) in") }
            if let to = f["tokens_out"]?.uint64Value ?? TrafficFactParser.tokensOut(in: f) { parts.append("\(tokens(to)) out") }
            if let ms = f["ms"]?.uint64Value ?? f["duration_ms"]?.uint64Value { parts.append(durationMs(ms)) }
            return parts.joined(separator: " · ")
        case .toolCall:
            if f["side"]?.stringValue == "reply", let ms = f["ms"]?.uint64Value ?? f["duration_ms"]?.uint64Value {
                return durationMs(ms)
            }
            return ""
        case .fileChange:
            if f["op"]?.stringValue == "delete" { return "" }
            if let size = f["size"]?.uint64Value { return bytes(size) }
            return ""
        case .hostReached:
            if f["denied"]?.boolValue == true { return "" }
            let out = f["bytes_out"]?.uint64Value
            let inc = f["bytes_in"]?.uint64Value
            if let out, let inc { return "↑ \(bytes(out)) ↓ \(bytes(inc))" }
            if let out { return "↑ \(bytes(out))" }
            if let inc { return "↓ \(bytes(inc))" }
            return ""
        default:
            return ""
        }
    }

    /// Key for folding ≥3 consecutive identical noisy record lines (`foldKey(l)` in workbench).
    static func foldKey(for line: RecordLine) -> String? {
        guard line.is == .fact else { return nil }
        let f = line.fields
        switch line.kind {
        case .hostReached:
            let host = f["host"]?.stringValue ?? ""
            let denied = f["denied"]?.boolValue == true
            return host.isEmpty ? nil : "h|\(host)|\(denied)"
        case .toolCall:
            let tool = f["tool"]?.stringValue ?? ""
            let side = f["side"]?.stringValue ?? ""
            let target = f["command"]?.stringValue ?? f["path"]?.stringValue ?? ""
            return tool.isEmpty ? nil : "t|\(tool)|\(side)|\(target)"
        case .fileChange:
            let op = f["op"]?.stringValue ?? ""
            let path = f["path"]?.stringValue ?? ""
            return path.isEmpty ? nil : "f|\(op)|\(path)"
        default:
            return nil
        }
    }
}

private extension JSONValue {
    var uint64Value: UInt64? {
        switch self {
        case .uint(let u): u
        case .int(let i) where i >= 0: UInt64(i)
        case .double(let d) where d >= 0: UInt64(d)
        default: nil
        }
    }
}
