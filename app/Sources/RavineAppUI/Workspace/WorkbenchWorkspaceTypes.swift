import Darwin
import Foundation
import RavineAppCore
import RavineClient
import SwiftUI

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

    /// Default Record view: outside facts, gaps, and unreadable lines (inside reports stay one click away).
    static let defaultKinds: Set<RecordKindFilter> = Set(allCases).subtracting([.report])
    static let allKinds: Set<RecordKindFilter> = Set(allCases)

    var id: String { rawValue }

    var queryKind: RecordQueryKind? {
        switch self {
        case .modelCall: .modelCall
        case .toolCall: .toolCall
        case .fileChange: .fileChange
        case .hostReached: .hostReached
        case .report: .report
        case .control: .control
        case .gap: .gap
        case .unreadable: nil
        }
    }

    /// Translates a selected set of UI filters into engine `RecordFilter` + optional kind bitmask.
    static func diskFilter(for selected: Set<RecordKindFilter>?) -> (filter: RecordFilter, kinds: Set<RecordQueryKind>?) {
        guard let selected, selected != allKinds else { return (.all, nil) }
        if selected == defaultKinds { return (.facts, nil) }
        if selected == [.report] { return (.reports, nil) }
        let hasReport = selected.contains(.report)
        let hasFacts = !selected.subtracting([.report]).isEmpty
        let filter: RecordFilter = hasReport ? (hasFacts ? .all : .reports) : .facts
        let queryKinds = Set(selected.compactMap(\.queryKind))
        return (filter, queryKinds.isEmpty ? nil : queryKinds)
    }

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
        case .gap, .diskGap, .silence: return row.line.isLoss ? .gap : .control
        case .event, .control, .other, .mark, .caller, .keychainStore, .firstSeenHost, .lookup, .handshakeFailed,
             .requestRefused, .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
             .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten, .websocket,
             .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected, .hostNotReached, .requestCut, .network, .service, .serviceCall, .headerSet, .headerRemoved, .serviceReconnected: return .control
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
    /// Nil while nothing read says how many files there are.
    var diff: Int? = 0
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

/// The calendar day of the last moment given, in the time zone of the Mac. Its bounds are kept, so the
/// calendar is asked once a day and not once a line.
struct WorkbenchDay {
    private var bounds: Range<Int64>?

    /// Whether `ns` is on the day held, or the first given; the day held is then that of `ns`.
    mutating func takes(_ ns: Int64) -> Bool {
        if let bounds, bounds.contains(ns) { return true }
        let isFirst = bounds == nil
        let at = Date(timeIntervalSince1970: Double(ns / 1_000_000_000))
        guard let day = WorkbenchFormat.calendar().dateInterval(of: .day, for: at) else { return true }
        let start = Int64(day.start.timeIntervalSince1970) * 1_000_000_000
        bounds = start..<max(start + 1, Int64(day.end.timeIntervalSince1970) * 1_000_000_000)
        return isFirst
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

    private static let units = ["KB", "MB", "GB", "TB", "PB", "EB"]
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// The short name of a month, counted from 1.
    static func month(_ number: Int) -> String {
        months[max(0, min(11, number - 1))]
    }

    static func formatBytes(_ value: UInt64, trimZero: Bool) -> String {
        guard value >= 1_000 else { return "\(value) B" }
        var scaled = Double(value) / 1_000
        var unit = 0
        while scaled >= 999.95, unit < units.count - 1 {
            scaled /= 1_000
            unit += 1
        }
        let threshold: Double = trimZero ? 99.95 : (unit == 0 ? 10 : 99.95)
        let formatted = scaled < threshold ? String(format: "%.1f", scaled) : String(format: "%.0f", scaled)
        let out = (trimZero && formatted.hasSuffix(".0")) ? String(formatted.dropLast(2)) : formatted
        return "\(out) \(units[unit])"
    }

    static func bytes(_ value: UInt64) -> String {
        formatBytes(value, trimZero: false)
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

    private static func localParts(ns: Int64) -> (tm: Darwin.tm, ms: Int) {
        let totalMs = ns / 1_000_000 - (ns % 1_000_000 < 0 ? 1 : 0)
        let ms = Int(((totalMs % 1_000) + 1_000) % 1_000)
        var secs = time_t((totalMs - Int64(ms)) / 1_000)
        var broken = Darwin.tm()
        localtime_r(&secs, &broken)
        return (broken, ms)
    }

    /// Local `HH:MM:SS.mmm` using lock-free `localtime_r` and whole-number millisecond math.
    static func clockWithMillis(ns: Int64) -> String {
        let (tm, ms) = localParts(ns: ns)
        let h = Int(tm.tm_hour), m = Int(tm.tm_min), s = Int(tm.tm_sec)
        let z: UInt8 = 48
        let utf8: [UInt8] = [
            z &+ UInt8(h / 10), z &+ UInt8(h % 10), 58,
            z &+ UInt8(m / 10), z &+ UInt8(m % 10), 58,
            z &+ UInt8(s / 10), z &+ UInt8(s % 10), 46,
            z &+ UInt8(ms / 100), z &+ UInt8((ms / 10) % 10), z &+ UInt8(ms % 10),
        ]
        return String(decoding: utf8, as: UTF8.self)
    }

    /// Local `HH:MM:SS`.
    static func clock(ns: Int64) -> String {
        let (tm, _) = localParts(ns: ns)
        let h = Int(tm.tm_hour), m = Int(tm.tm_min), s = Int(tm.tm_sec)
        let z: UInt8 = 48
        let utf8: [UInt8] = [
            z &+ UInt8(h / 10), z &+ UInt8(h % 10), 58,
            z &+ UInt8(m / 10), z &+ UInt8(m % 10), 58,
            z &+ UInt8(s / 10), z &+ UInt8(s % 10),
        ]
        return String(decoding: utf8, as: UTF8.self)
    }

    /// Local `HH:MM`.
    static func hourMinute(ns: Int64) -> String {
        let (tm, _) = localParts(ns: ns)
        let h = Int(tm.tm_hour), m = Int(tm.tm_min)
        let z: UInt8 = 48
        let utf8: [UInt8] = [
            z &+ UInt8(h / 10), z &+ UInt8(h % 10), 58,
            z &+ UInt8(m / 10), z &+ UInt8(m % 10),
        ]
        return String(decoding: utf8, as: UTF8.self)
    }

    /// The calendar every date of the app is read in: Gregorian, as its month names are, in the time
    /// zone of `mac`, the calendar the Mac is set to.
    static func calendar(_ mac: Calendar = .current) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = mac.timeZone
        return calendar
    }

    /// A day as read on the day of `nowNs`, no wider than a clock: `4 Dec`, and in another year its
    /// month and year, `Dec 2025`.
    static func date(ns: Int64, nowNs: Int64 = GrainBenchClock.nowNs()) -> String {
        let (then, _) = localParts(ns: ns)
        if then.tm_year == localParts(ns: nowNs).tm.tm_year { return date(then, withYear: false) }
        return "\(month(Int(then.tm_mon) + 1)) \(Int(then.tm_year) + 1900)"
    }

    private static func date(_ day: Darwin.tm, withYear: Bool) -> String {
        "\(day.tm_mday) \(month(Int(day.tm_mon) + 1))" + (withYear ? " \(Int(day.tm_year) + 1900)" : "")
    }

    /// A moment with its date and its year: `4 Dec 2026 14:02:11`.
    static func fullMoment(ns: Int64) -> String {
        "\(date(localParts(ns: ns).tm, withYear: true)) \(clock(ns: ns))"
    }

    /// A moment as read on the day of `nowNs`: its clock alone that day, with its date before it on
    /// another (`4 Dec 14:02:11`), and with its year too in another year.
    static func moment(ns: Int64, nowNs: Int64 = GrainBenchClock.nowNs(), seconds: Bool = true) -> String {
        let clock = seconds ? clock(ns: ns) : hourMinute(ns: ns)
        return dayUnlessToday(ns: ns, nowNs: nowNs).map { "\($0) \(clock)" } ?? clock
    }

    /// The day of a moment, with its year when that is not the year of `nowNs`.
    static func day(ns: Int64, nowNs: Int64 = GrainBenchClock.nowNs()) -> String {
        let (then, _) = localParts(ns: ns)
        return date(then, withYear: then.tm_year != localParts(ns: nowNs).tm.tm_year)
    }

    /// The date of a moment, with its year when that is another; nil on the day of `nowNs`.
    static func dayUnlessToday(ns: Int64, nowNs: Int64 = GrainBenchClock.nowNs()) -> String? {
        let (then, _) = localParts(ns: ns)
        let (now, _) = localParts(ns: nowNs)
        if then.tm_year == now.tm_year, then.tm_yday == now.tm_yday { return nil }
        return date(then, withYear: then.tm_year != now.tm_year)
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
            if line.removesFile { return "" }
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

    /// Splits a file path into its directory components (excluding the filename) and whether it
    /// starts with `/`. Returns `nil` for bare filenames with no parent directory.
    static func fileDirectoryParts(_ path: String) -> (absolute: Bool, dirs: [Substring])? {
        guard !path.isEmpty else { return nil }
        let absolute = path.hasPrefix("/")
        var trimmed = path[...]
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
        let rawParts = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        guard rawParts.count >= 2 else { return nil }
        return (absolute, Array(rawParts.dropLast()))
    }

    /// Mechanical directory bucket for folding ≥3 consecutive `file_change` facts:
    /// - bare filename (`foo` or `/foo`): exact path only
    /// - 1-level directory (`/tmp/a` or `src/a.swift`): that directory (`/tmp` or `src`)
    /// - under a user home (`/home/<user>/…` or `/Users/<user>/…`): direct files in `~` stay
    ///   exact path only (so dotfiles like `.bashrc` never fold together), and subdirectories
    ///   bucket by their top-level folder inside `~` (`/home/<user>/.ssh` vs `/home/<user>/app`)
    /// - other 2+ level directories (`/var/log/journal/x`, `/var/lib/apt/…`): first 2 components
    static func fileFoldBucket(for path: String) -> String {
        guard let parts = fileDirectoryParts(path) else { return "exact|\(path)" }
        if parts.absolute, parts.dirs.count >= 2, parts.dirs[0] == "home" || parts.dirs[0] == "Users" {
            if parts.dirs.count == 2 { return "exact|\(path)" }
            return "dir3|/\(parts.dirs[0])/\(parts.dirs[1])/\(parts.dirs[2])"
        }
        let prefix = parts.absolute ? "/" : ""
        if parts.dirs.count == 1 {
            return "dir1|\(prefix)\(parts.dirs[0])"
        }
        return "dir2|\(prefix)\(parts.dirs[0])/\(parts.dirs[1])"
    }

    /// Exact longest common directory prefix shared by `paths`, or the single path when all match.
    static func commonFilePrefix(of paths: [String]) -> (text: String, isSingleFile: Bool)? {
        guard let first = paths.first, !first.isEmpty else { return nil }
        if paths.allSatisfy({ $0 == first }) { return (first, true) }
        guard let firstParts = fileDirectoryParts(first) else { return (first, false) }
        var common = firstParts.dirs
        for path in paths.dropFirst() {
            guard let next = fileDirectoryParts(path), next.absolute == firstParts.absolute else {
                return nil
            }
            var k = 0
            let limit = min(common.count, next.dirs.count)
            while k < limit && common[k] == next.dirs[k] { k += 1 }
            if k == 0 { return nil }
            common = Array(common.prefix(k))
        }
        let prefix = firstParts.absolute ? "/" : ""
        return ("\(prefix)\(common.joined(separator: "/"))/…", false)
    }

    /// Key for mechanically folding ≥3 consecutive noisy record lines (`foldKey(l)` in workbench).
    /// Reports use a dedicated `r|` namespace so an unverified report never folds with a fact.
    static func foldKey(for line: RecordLine) -> String? {
        if line.is == .report { return "r|report" }
        let f = line.fields
        switch line.kind {
        case .hostReached:
            let host = line.reachedHost ?? ""
            let how = switch line.hostOutcome {
            case .reached: "false"
            case .refused: "true"
            case .failed(let why): why
            }
            return host.isEmpty ? nil : "h|\(host)|\(how)"
        case .toolCall:
            let tool = f["tool"]?.stringValue ?? ""
            let side = f["side"]?.stringValue ?? ""
            let target = f["command"]?.stringValue ?? f["path"]?.stringValue ?? ""
            return tool.isEmpty ? nil : "t|\(tool)|\(side)|\(target)"
        case .fileChange:
            let path = f["path"]?.stringValue ?? ""
            return path.isEmpty ? nil : "f|\(fileFoldBucket(for: path))"
        default:
            return nil
        }
    }
}

private extension JSONValue {
    /// The whole part of a count, or nil for one that is negative or past what a `UInt64` holds.
    var uint64Value: UInt64? {
        switch self {
        case .uint(let u): u
        case .int(let i) where i >= 0: UInt64(i)
        case .double(let d) where d >= 0: UInt64(exactly: d.rounded(.down))
        default: nil
        }
    }
}

extension RecordLine {
    /// The line among those of every computer: a number counts within one record.
    var lineID: RecordLineID { RecordLineID(scope: computer, seq: seq) }

    /// Whether a `file_change` line says a name was removed: the size it holds is then nobody's.
    var removesFile: Bool {
        fields["op"]?.stringValue == "unlink" || fields["op"]?.stringValue == "delete"
    }

    /// The host a `host_reached` line is about, or its address when the connection was refused before
    /// it named one.
    var reachedHost: String? {
        let named = [fields["host"], fields["address"]].compactMap { $0?.stringValue }
        return named.first { !$0.isEmpty } ?? named.first
    }
}

extension RavineStore {
    /// The name a line's record goes by in the lenses.
    func recordName(_ scope: RecordScope) -> String {
        switch scope {
        case .engine: "engine"
        case .computer(let id): computerName(id) ?? "computer #\(id)"
        }
    }
}

/// Keeps the last value built, until its key changes.
@MainActor
final class LastValueCache<Key: Equatable, Value> {
    private var last: (key: Key, value: Value)?

    func value(for key: Key, build: () -> Value) -> Value {
        if let last, last.key == key { return last.value }
        let value = build()
        last = (key, value)
        return value
    }
}

/// What the lines of a span are read from: equal keys mean the same lines.
struct SpanLinesKey: Equatable {
    let computerId: UInt64
    let window: WorkspaceWindow
    let versions: [UInt64]
    let lineCount: Int

    @MainActor
    init(store: RavineStore, computerId: UInt64, span: WorkspaceSpan) {
        self.computerId = computerId
        window = span.window
        versions = WorkspaceScoping.recordVersions(store: store, computer: computerId, window: span.window)
        lineCount = span.receiptLines.count
    }
}

/// What a lens says when its list is empty. Under a filter the span can hold what the filter hides.
enum LensEmptyText {
    static func diff(filtered: Bool) -> String { filtered ? "No files match" : "No changes on disk" }
    static func network(filtered: Bool) -> String { filtered ? "No hosts match" : "No host reached" }
    static func traffic(filtered: Bool) -> String { filtered ? "No calls match" : "No calls recorded" }
}

// MARK: - A list that follows its selection

/// A row a list brings into view: the one a key moved to, or that another lens asked for. A click asks for
/// none, since its row is in view. Each has its own `id`, so the same row can be asked for again.
struct RowReveal<Row: Hashable>: Equatable {
    let id = UUID()
    let row: Row
    /// The row above, brought into view first: a header that stays at the top of the list covers the row under it.
    var above: Row?

    /// The reveal of `row` among `rows`, in the order they are shown.
    init(_ row: Row, among rows: [Row] = []) {
        self.row = row
        above = rows.firstIndex(of: row).flatMap { $0 > 0 ? rows[$0 - 1] : nil }
    }
}

/// Scrolls the list in `content` as little as it takes to show the row asked for, at once when the list
/// comes after the request.
struct RevealingList<Row: Hashable, Content: View>: View {
    let reveal: RowReveal<Row>?
    @ViewBuilder let content: Content

    var body: some View {
        ScrollViewReader { proxy in
            content.onChange(of: reveal, initial: true) { _, reveal in
                guard let reveal else { return }
                if let above = reveal.above { proxy.scrollTo(above) }
                proxy.scrollTo(reveal.row)
            }
        }
    }
}

// MARK: - Shared Workbench Inspector Primitives

/// Shared 340pt sliding Inspector shell (`e1` surface, 36pt header with bottom hairline and close
/// button, hard-top-edge scroll body, and empty placeholder) used across Record, Diff, Network, and Traffic.
struct WorkbenchInspectorShell<Header: View, Content: View>: View {
    let hasSelection: Bool
    var emptyText: String = "Nothing selected"
    let onClose: @MainActor () -> Void
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if hasSelection {
                    header
                } else {
                    Text("Inspector")
                        .font(.ravine(.body, weight: .semibold))
                        .foregroundStyle(palette.ink)
                }
                Spacer(minLength: 8)
                IconButton(symbol: "xmark", title: "Close inspector (⌘I)", compact: true, action: onClose)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: Metrics.lensbarHeight)
            .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if hasSelection {
                        content
                    } else {
                        Text(emptyText)
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink3)
                    }
                }
                .padding(.top, 12)
                .padding(.horizontal, 14)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .workspaceHardScrollTop()
        }
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .accessibilityElement(children: .contain)
    }
}

/// Shared 86pt-label key-value row and grid used across all 4 lens inspectors.
struct WorkbenchKeyValueRow<Value: View>: View {
    let key: String
    @ViewBuilder var value: Value

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
                .frame(width: 86, alignment: .leading)
                .lineLimit(1)
            value
            Spacer(minLength: 0)
        }
    }
}

struct WorkbenchKeyValueGrid: View {
    struct Item {
        let key: String
        let value: String
        var isAlert: Bool = false
        var isSans: Bool = false
        var help: String? = nil
    }

    let items: [Item]

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, row in
                WorkbenchKeyValueRow(key: row.key) {
                    let text = Text(row.value)
                        .font(row.isSans ? .ravine(.small) : .ravineMono(.small))
                        .foregroundStyle(row.isAlert ? palette.carmine : palette.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let help = row.help {
                        text.help(help)
                    } else {
                        text
                    }
                }
            }
        }
    }
}

/// Clickable 26pt row shared by Record, Diff, Network, and Traffic inspectors (`.lk`).
struct WorkbenchInspectorLinkRow<Leading: View>: View {
    let seq: UInt64
    let text: String
    var textColor: Color? = nil
    let trailing: String
    var isCurrent: Bool = false
    let action: @MainActor () -> Void
    @ViewBuilder var leading: Leading

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                leading
                Text(WorkbenchFormat.number(seq))
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink3)
                    .frame(width: 52, alignment: .trailing)
                Text(text)
                    .font(.ravine(.small))
                    .foregroundStyle(textColor ?? palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text(trailing)
                    .font(.ravineMono(.caption))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 6)
            .frame(height: 26)
            .background {
                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                    .fill(isCurrent || hovering ? palette.e3 : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -6)
        .onHover { hovering = $0 }
    }
}

extension WorkbenchInspectorLinkRow where Leading == EmptyView {
    init(
        seq: UInt64,
        text: String,
        textColor: Color? = nil,
        trailing: String,
        isCurrent: Bool = false,
        action: @escaping @MainActor () -> Void
    ) {
        self.init(
            seq: seq, text: text, textColor: textColor, trailing: trailing,
            isCurrent: isCurrent, action: action
        ) { EmptyView() }
    }
}
