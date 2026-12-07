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

    var title: String {
        switch self {
        case .all: "All"
        case .model: "Model"
        case .tool: "Tool"
        case .files: "Files"
        case .network: "Network"
        case .control: "Control"
        case .reports: "Reports"
        case .gaps: "Gaps"
        case .unreadable: "Unreadable"
        }
    }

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
            case .networkMode, .hostAllowed, .hostRevoked, .secretHost, .linkRequested, .linkResolved,
                 .portOpening, .portState, .portClosed:
                return .network
            default:
                return .control
            }
        case .control, .gap, .report, .other:
            return .control
        }
    }
}

/// What a line says, as one line of text, from its own fields only.
enum WorkspaceRecordText {
    /// The width of the widest of `lines` at `advance` per character, rounded up. A character
    /// that takes two columns, as in Chinese, counts twice.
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

    /// Whether a character takes two columns of a monospaced font: Hangul, the Chinese and
    /// Japanese blocks, full-width forms and pictographs.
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

    static func summary(_ line: RecordLine) -> String {
        var parts: [String] = []
        switch line.kind {
        case .event(let e): parts.append(e.rawValue.replacingOccurrences(of: "_", with: " "))
        case .other(let name):
            parts.append(line.kind == EpistemicClassifier.agentSummaryOfOldRecords ? "agent summary" : name)
        default: break
        }
        let keys = line.fields.keys.filter { $0 != "computer_id" }.sorted { a, b in
            let ia = leadKeys.firstIndex(of: a) ?? Int.max
            let ib = leadKeys.firstIndex(of: b) ?? Int.max
            return ia == ib ? a < b : ia < ib
        }
        for (index, key) in keys.enumerated() {
            guard let value = line.fields[key] else { continue }
            let text = clip(scalar(value), 200)
            if index == 0, leadKeys.contains(key) {
                parts.append(text)
            } else {
                parts.append("\(key)=\(text)")
            }
        }
        // Ravine's own words, for the recorder's gap only: never beside what a program inside said.
        if parts.isEmpty, EpistemicClassifier.classify(recordLine: line) == .gap { parts.append("Lines missing from the record") }
        return clip(parts.joined(separator: "  "), 600)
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
        if line.fields["denied"]?.boolValue == true { return true }
        if let status = line.fields["status"]?.stringValue?.lowercased(), ["denied", "failed", "refused", "error"].contains(status) {
            return true
        }
        return false
    }

    /// The stored line, indented, one string per text line. A line too long to lay out is shown
    /// as stored.
    static func prettyLines(_ line: RecordLine) -> [String] {
        guard line.raw.utf8.count <= 256 * 1024,
              let object = try? JSONSerialization.jsonObject(with: Data(line.raw.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8)
        else { return [line.raw] }
        return text.components(separatedBy: "\n")
    }

    static func source(_ line: RecordLine) -> String {
        switch line.source {
        case .engineEvent(let seq, _): "Engine event \(seq)"
        case .outside(let name): "Outside: \(name)"
        case .inside(let name): "Inside, unverified: \(name)"
        }
    }
}

// MARK: - Record lens

/// A computer's record, scoped to live or to the receipt open: for a receipt that starts on a
/// computer this one was forked from, the lines of each computer on the way come first, each
/// named by the record it is of. Lines are an AppKit table, which
/// stays smooth over the 10,000 lines the store keeps. Pills and search are worked out off the
/// main actor, the search after a short pause in typing.
struct RecorderNavigation: Equatable {
    enum Action: Equatable {
        case jump(UInt64)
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
    var isActive: Bool = true
    var navigation: RecorderNavigation?
    var focusFilterTrigger: UUID? = nil

    @State private var pill: RecordPill = .all
    @State private var search = ""
    @State private var selection: RecordLineID?
    @State private var model = RecorderModel.empty
    @State private var pendingNavigation: RecorderNavigation?
    @State private var reveal: UUID?
    @State private var unreadableReveal: RecordLineID?
    @Environment(\.palette) private var palette
    @Environment(\.shellState) private var shell
    @Environment(\.shellEscape) private var shellEscape
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    var body: some View {
        let span = WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
        let log = span.state?.value
        let key = RecorderKey(
            count: log?.lines.count ?? 0, firstSeq: log?.lines.first?.seq, lastSeq: log?.lines.last?.seq,
            shown: span.receiptLines.count,
            versions: WorkspaceScoping.recordVersions(store: store, computer: computerId, window: span.window), epoch: store.epoch,
            window: span.window, pill: pill, search: search.trimmingCharacters(in: .whitespaces))
        let failure = store.feed(computerId).verifyFailure
        let isCurrent = model.key == key
        let showingUnreadable = pill == .unreadable && !span.unreadable.isEmpty
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                RecorderSubBar(
                    store: store, computerId: computerId, pill: $pill, search: $search, counts: model.counts,
                    unreadableCount: span.unreadable.count, state: span.state, focusFilterTrigger: focusFilterTrigger)
                Hairline()
                if log != nil, let error = span.state?.error {
                    RecordStaleBand(error: error, isReading: span.state?.isLoading == true, canRetry: span.isConnected) {
                        Task { await store.loadRecords(computer: computerId, full: true) }
                    }
                }
                WorkspaceSpanNotices(
                    span: span, unreadableReveal: unreadableReveal, unreadableAutoExpand: pill == .unreadable,
                    failure: failure, computerId: computerId)
                    .frame(maxHeight: showingUnreadable ? .infinity : nil, alignment: .top)
                ZStack {
                    LatestFirstTable(
                        model: model, selection: $selection, reveal: reveal, palette: palette,
                        failedFrom: failure?.seq, computerId: computerId,
                        isActive: isActive && !showingUnreadable && (shell.map { $0.overlay == .none } ?? true),
                        escapeToShellFirst: shell?.dock(for: .computer(computerId)) != nil,
                        onEscape: escape)
                    placeholder(span: span, isCurrent: isCurrent)
                }
                .frame(maxWidth: .infinity, maxHeight: showingUnreadable ? 0 : .infinity)
                .clipped()
                .opacity(showingUnreadable ? 0 : 1)
                .allowsHitTesting(!showingUnreadable)
            }
            if !suppressesInspector, let selection, let row = model.row(selection) {
                Hairline(vertical: true)
                RecordInspector(
                    row: row.row, from: WorkspaceScoping.otherComputer(row.line, shown: computerId, store: store),
                    isTampered: row.isTampered(failedFrom: failure?.seq, computerId: computerId),
                    onClose: { self.selection = nil })
                    .frame(width: DesignTokens.Layout.inspectorWidth)
            }
        }
        .background(palette.canvas, ignoresSafeAreaEdges: [])
        .onExitCommand(perform: escape)
        .onChange(of: navigation, initial: true) {
            guard let navigation else { return }
            if case .filter(let kind) = navigation.action {
                pendingNavigation = nil
                selection = nil
                search = ""
                pill = RecordPill(particle: kind)
            } else {
                pendingNavigation = navigation
            }
        }
        .onChange(of: key) {
            if model.key?.window != key.window || model.key?.epoch != key.epoch { unreadableReveal = nil }
        }
        .onChange(of: NavigationReadiness(
            request: pendingNavigation?.id, current: isCurrent, blocked: WorkspaceRecordState.blocks(span),
            active: isActive, version: model.version
        ), initial: true) {
            guard isActive, isCurrent, let pendingNavigation else { return }
            navigate(pendingNavigation, span: span)
        }
        .task(id: key) {
            await refilter(key, lines: span.receiptLines, typed: key.search != model.key?.search && !key.search.isEmpty)
        }
    }

    private struct NavigationReadiness: Equatable {
        let request: UUID?
        let current: Bool
        let blocked: Bool
        let active: Bool
        let version: Int
    }

    private func escape() {
        let action = RecorderEscapeAction.resolve(
            overlay: shell?.overlay,
            dockOpen: shell?.dock(for: .computer(computerId)) != nil,
            hasSelection: selection != nil,
            hasSearch: !search.isEmpty)
        switch action {
        case .shell:
            shellEscape()
        case .clearSelection:
            selection = nil
        case .clearSearch:
            search = ""
        }
    }

    private func navigate(_ request: RecorderNavigation, span: WorkspaceSpan) {
        let target: Int?
        switch request.action {
        case .jump(let seq):
            if let row = model.displayRow(seq: seq, preferredScope: .computer(computerId)) {
                target = row
            } else if pill != .all || !search.isEmpty {
                pill = .all
                search = ""
                return
            } else if let line = span.unreadable.first(where: { $0.line.seq == seq }) {
                unreadableReveal = RecordLineID(scope: line.scope, seq: seq)
                selection = nil
                pendingNavigation = nil
                return
            } else {
                // A first read may still bring the requested line into the window.
                if WorkspaceRecordState.blocks(span) { return }
                target = nil
            }
        case .newest:
            target = model.rows.isEmpty ? nil : 0
        case .step(let direction):
            let proposed = selection.flatMap(model.displayRow).map { $0 + direction } ?? 0
            target = model.rows.isEmpty ? nil : min(max(0, proposed), model.rows.count - 1)
        case .filter:
            target = nil
        }
        pendingNavigation = nil
        guard let target else { return }
        selection = model.row(atDisplay: target).id
        reveal = request.id
    }

    /// Works out the rows for `key` off the main actor. A new search waits for typing to pause;
    /// a newer key cancels it.
    private func refilter(_ key: RecorderKey, lines: [RecordLine], typed: Bool) async {
        if typed {
            try? await Task.sleep(for: .milliseconds(120))
            if Task.isCancelled { return }
        }
        guard let next = await RecorderModel.build(lines: lines, key: key, version: model.version + 1, reusing: model) else { return }
        if Task.isCancelled { return }
        model = next
    }

    @ViewBuilder
    private func placeholder(span: WorkspaceSpan, isCurrent: Bool) -> some View {
        if model.rows.isEmpty {
            Group {
                if WorkspaceRecordState.blocks(span) {
                    WorkspaceRecordState(store: store, computerId: computerId, span: span)
                } else if !isCurrent {
                    WorkspaceLoadingLine(text: search.isEmpty ? "Reading the record" : "Searching")
                } else if pill == .unreadable, !span.unreadable.isEmpty {
                    Color.clear
                } else if model.totalInWindow == 0 {
                    WorkspaceNotice(symbol: "list.bullet", text: emptyText(span))
                } else {
                    WorkspaceNotice(symbol: "line.3.horizontal.decrease", text: "No lines match.")
                }
            }
            .fixedSize()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas)
        }
    }

    /// No line in the span: said plainly only when nothing is known to be missing.
    private func emptyText(_ span: WorkspaceSpan) -> String {
        if span.isCut { return "The lines of this span are older than those held in memory." }
        if span.gapCount > 0 { return "No line was recorded in this span, and Ravine missed part of it." }
        return scope.isLive ? "No lines in this computer's record yet." : "No lines of the record fall in this receipt."
    }
}

/// Escape unwind order inside the Record lens: floating overlays and open docks always unwind
/// through the shell first, then Inspector selection, then search text, then Receipt → Live.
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

/// What the rows on show were worked out from.
struct RecorderKey: Hashable, Sendable {
    let count: Int
    let firstSeq: UInt64?
    let lastSeq: UInt64?
    /// How many lines the span holds, those of the computers above this one too.
    let shown: Int
    /// The versions of the records the span reads (`WorkspaceScoping.recordVersions`), so a line
    /// read again with other content at the same number counts as a change without the main
    /// actor reading every line.
    let versions: [UInt64]
    let epoch: UInt64
    let window: WorkspaceWindow
    let pill: RecordPill
    let search: String

    /// What the rows are chosen by, apart from the lines: rows added at the end under the same
    /// context are only more of the same list.
    var context: RecorderContext {
        RecorderContext(epoch: epoch, window: window, pill: pill, search: search)
    }
}

/// The span, filter and search the table's rows are chosen by.
struct RecorderContext: Hashable, Sendable {
    let epoch: UInt64
    let window: WorkspaceWindow
    let pill: RecordPill
    let search: String
}

struct RecorderModel: Sendable {
    /// The table formats only rows it draws. Building a snapshot chooses their order and
    /// keeps the original bytes available for the inspector.
    struct DisplayRow: Sendable, Identifiable {
        let row: PresentedRecordLine

        var id: RecordLineID { row.id }
        var kind: EpistemicKind { row.kind }
        var line: RecordLine { row.line }
        var clock: String { RecorderModel.clock(ns: line.timeNs) }
        var tag: String { RecordLineTag.of(line) }
        var summary: String { WorkspaceRecordText.summary(line) }
        var isAlert: Bool { kind != .opinion && WorkspaceRecordText.isAlert(line) }
        var seqText: String { String(line.seq) }
        var truncatesMiddle: Bool { line.kind == .fileChange }

        func isTampered(failedFrom: UInt64?, computerId: UInt64) -> Bool {
            id.scope == .computer(computerId) && RecordIntegrity.isTampered(seq: id.seq, failedFrom: failedFrom)
        }

        nonisolated init(_ row: PresentedRecordLine) { self.row = row }
    }

    /// Oldest first: by `seq` within each record, the records of the computers above this one
    /// first.
    let rows: [DisplayRow]
    private let index: LatestFirstRecordIndex
    private(set) var revision: LatestFirstRevision
    let counts: [RecordPill: Int]
    /// Lines in the window before any pill or search.
    let totalInWindow: Int
    let version: Int
    let key: RecorderKey?
    /// Every row worked out for the lines of the last build, by its line, whether or not the
    /// pill and search show it: the next build takes a line whose text has not changed from
    /// here instead of working it out again.
    let built: [RecordLineID: DisplayRow]

    static let empty = RecorderModel(
        rows: [], index: LatestFirstRecordIndex(lines: []), revision: LatestFirstRevision(generation: 0, end: 0),
        counts: [:], totalInWindow: 0, version: 0, key: nil, built: [:])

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

    /// `14:02:11.204` in the Mac's time zone, like `WorkspaceFormat.clock`, which belongs to the
    /// main actor. The milliseconds are cut from the nanoseconds in whole numbers: through a
    /// `Double` of seconds since 1970, `.123` can come out as `.122`.
    nonisolated static func clock(ns: Int64) -> String {
        // Rounded down, also before 1970.
        let totalMs = ns >= 0 ? ns / 1_000_000 : -((-ns + 999_999) / 1_000_000)
        let ms = Int(((totalMs % 1000) + 1000) % 1000)
        var t = time_t((totalMs - Int64(ms)) / 1000)
        var broken = tm()
        localtime_r(&t, &broken)
        let h = Int(broken.tm_hour)
        let m = Int(broken.tm_min)
        let s = Int(broken.tm_sec)
        let zero: UInt8 = 48
        let bytes: [UInt8] = [
            zero &+ UInt8(h / 10), zero &+ UInt8(h % 10), 58,
            zero &+ UInt8(m / 10), zero &+ UInt8(m % 10), 58,
            zero &+ UInt8(s / 10), zero &+ UInt8(s % 10), 46,
            zero &+ UInt8(ms / 100), zero &+ UInt8((ms / 10) % 10), zero &+ UInt8(ms % 10),
        ]
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Whether `new` is `old` with rows added at the end: every row of `old` in its place, with
    /// the same text.
    nonisolated static func isAppend(old: [DisplayRow], new: [DisplayRow]) -> Bool {
        guard !old.isEmpty, new.count > old.count else { return false }
        return old.indices.allSatisfy { new[$0].id == old[$0].id && sameBytes(new[$0].line.raw, old[$0].line.raw) }
    }

    /// Whether two texts are the same bytes. `String`'s `==` takes texts that differ only in how
    /// an accent is written (`é` as one character, or `e` and a combining accent) as equal; a
    /// line whose bytes changed must still be worked out again.
    nonisolated static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        RecordLog.sameBytes(lhs, rhs)
    }

    /// A snapshot can share its revision with the preceding one only if the rows that
    /// survived eviction still have the same identities and bytes.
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

    /// The rows of `lines` (already those of the window) for a pill and a search. Off the main
    /// actor; nil once cancelled. The search ignores case and accents, as Finder does: `resume`
    /// finds `résumé.txt`.
    ///
    /// A row of `reusing` whose line has the same text is taken as it is, so one line added to
    /// 10,000 works out one row.
    @concurrent
    nonisolated static func build(
        lines: [RecordLine], key: RecorderKey, version: Int, reusing previous: RecorderModel = .empty
    ) async -> RecorderModel? {
        let query = key.search
        var counts: [RecordPill: Int] = [:]
        var rows: [DisplayRow] = []
        var built: [RecordLineID: DisplayRow] = [:]
        built.reserveCapacity(lines.count)
        if query.isEmpty, key.pill == .all { rows.reserveCapacity(lines.count) }
        for (index, line) in lines.enumerated() {
            if index & 255 == 0, Task.isCancelled { return nil }
            let id = RecordLineID(scope: line.computer, seq: line.seq)
            let kept = previous.built[id].flatMap { sameBytes($0.line.raw, line.raw) ? $0 : nil }
            if !query.isEmpty, !line.raw.localizedStandardContains(query) {
                if let kept { built[id] = kept }
                continue
            }
            let display = kept ?? DisplayRow(PresentedRecordLine(line))
            built[id] = display
            let group = RecordPill.of(display.row)
            counts[group, default: 0] += 1
            counts[.all, default: 0] += 1
            if key.pill == .all || key.pill == group { rows.append(display) }
        }
        let index = LatestFirstRecordIndex(lines: rows.lazy.map(\.line))
        var model = RecorderModel(
            rows: rows, index: index, revision: LatestFirstRevision(generation: version, end: rows.count),
            counts: counts, totalInWindow: lines.count, version: version, key: key, built: built)
        model.revision = model.revision(after: previous, index: index, version: version)
        return model
    }
}

// MARK: Sub-bar

/// The band under the sub-bar when reading the record again failed and the lines kept are from
/// the last read that worked: it says so, gives the error in full, and offers to read again
/// while the engine is connected.
private struct RecordStaleBand: View {
    let error: RavineError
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
                Text(error.userMessage)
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

private struct RecorderSubBar: View {
    let store: RavineStore
    let computerId: UInt64
    @Binding var pill: RecordPill
    @Binding var search: String
    let counts: [RecordPill: Int]
    let unreadableCount: Int
    let state: LoadState<RecordLog>?
    var focusFilterTrigger: UUID? = nil

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                pills(withCounts: true)
                pills(withCounts: false)
                ScrollView(.horizontal, showsIndicators: false) { pills(withCounts: false) }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            if state?.value?.isTruncated == true {
                Image(systemName: "scissors")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.ink3)
                    .help("Showing \(RecordLog.limitText)")
                    .accessibilityLabel("Showing \(RecordLog.limitText)")
            }
            WorkspaceFilterField(placeholder: "Search", text: $search, focusTrigger: focusFilterTrigger)
                .frame(minWidth: 112, maxWidth: 168)
            IconButton(symbol: "arrow.clockwise", title: "Read the whole record again", compact: true) {
                Task { await store.loadRecords(computer: computerId, full: true) }
            }
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.subBarHeight)
        .background(palette.canvas, ignoresSafeAreaEdges: [])
    }

    private func pills(withCounts: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(RecordPill.allCases.filter { $0 != .unreadable || unreadableCount > 0 || pill == .unreadable }) { option in
                let count = option == .unreadable ? unreadableCount : counts[option] ?? 0
                FilterPill(title: option.title, count: withCounts ? count : nil, isSelected: pill == option) {
                    pill = option
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: Inspector

/// The selected line in full: its kind, number, time and source, the computer whose record
/// holds it when that is another than the one open, and the line as stored.
private struct RecordInspector: View {
    let row: PresentedRecordLine
    let from: String?
    let isTampered: Bool
    let onClose: @MainActor @Sendable () -> Void

    @State private var copied = false
    @Environment(\.palette) private var palette

    var body: some View {
        let spec = row.visual
        let alert = row.kind != .opinion && WorkspaceRecordText.isAlert(row.line)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                EpistemicRail(kind: row.kind, alert: alert, tampered: isTampered)
                    .frame(height: 20)
                Text(RecordLineTag.of(row.line))
                    .font(.ravine(.body, weight: .semibold, italic: spec.usesItalicText))
                    .foregroundStyle(palette.ink)
                WorkspaceKindBadge(spec: spec)
                Spacer(minLength: 0)
                IconButton(symbol: "xmark", title: "Close inspector", compact: true, action: onClose)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            Hairline()
            if isTampered {
                Label(DesignCopy.EpistemicBadge.verifyFailed, systemImage: "exclamationmark.circle.fill")
                    .font(.ravine(.small, weight: .semibold))
                    .foregroundStyle(palette.carmine)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(palette.carmineWash)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(WorkspaceRecordText.summary(row.line))
                        .font(.ravine(.body, italic: spec.usesItalicText))
                        .textSelection(.enabled)
                    WorkspaceFactGrid(items: facts)
                    if !row.line.fields.isEmpty {
                        WorkspaceFactGrid(rows: row.line.fields.sorted { $0.key < $1.key }.map { key, value in
                            (key, WorkspaceRecordText.scalar(value))
                        })
                    }
                    DisclosureGroup("Raw JSON") {
                        rawJSON(italic: spec.usesItalicText)
                    }
                    ActionButton(
                        title: copied ? "Copied" : "Copy JSON", symbol: copied ? "checkmark" : "doc.on.doc",
                        role: .secondary, size: .compact
                    ) {
                        WorkspacePasteboard.copy(row.line.raw)
                        copied = true
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(palette.e2, ignoresSafeAreaEdges: [])
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spec.accessibilityText("line \(row.line.seq)"))
        .onChange(of: row.id) { copied = false }
    }

    private var facts: [WorkspaceFactGrid.Row] {
        var result: [WorkspaceFactGrid.Row] = [
            .init(key: "Seq", value: String(row.line.seq)),
            .init(key: "Time", value: WorkspaceFormat.localTimestamp(ns: row.line.timeNs), help: row.line.timeString),
            .init(key: "Source", value: WorkspaceRecordText.source(row.line)),
        ]
        if let from { result.append(.init(key: "Computer", value: from)) }
        return result
    }

    private func rawJSON(italic: Bool) -> some View {
        let cache = InspectorRenderCache.of(row, palette: palette)
        return ScrollView(.horizontal) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(cache.lines.indices, id: \.self) { index in
                    Text(cache.highlighted(index))
                        .font(.ravineMono(.body, italic: italic))
                        .fixedSize()
                        .frame(minHeight: 18, alignment: .leading)
                }
            }
            .frame(minWidth: cache.contentWidth, alignment: .leading)
            .textSelection(.enabled)
        }
    }
}

enum RecordIntegrity {
    static func isTampered(seq: UInt64, failedFrom: UInt64?) -> Bool {
        failedFrom.map { seq >= $0 } ?? false
    }
}

/// The text lines of the open line and their highlighting, kept for as long as that line and
/// palette stay open so that a state change of the inspector, such as Copy, does not parse and
/// color the line again. Each line is colored the first time it is shown.
@MainActor
private final class InspectorRenderCache {
    private static var current: InspectorRenderCache?

    private let id: RecordLineID
    private let raw: String
    private let palette: Palette
    let lines: [String]
    /// The width of the widest line in the inspector's monospaced font.
    let contentWidth: CGFloat
    private var rendered: [AttributedString?]

    private init(_ row: PresentedRecordLine, palette: Palette) {
        id = row.id
        raw = row.line.raw
        self.palette = palette
        lines = WorkspaceRecordText.prettyLines(row.line)
        contentWidth = WorkspaceRecordText.width(of: lines, advance: Self.advance)
        rendered = Array(repeating: nil, count: lines.count)
    }

    /// The advance of one character of the inspector's font.
    private static let advance: CGFloat = ("0" as NSString).size(withAttributes: [.font: NSFont.ravineMono(.body)]).width

    static func of(_ row: PresentedRecordLine, palette: Palette) -> InspectorRenderCache {
        if let current, current.id == row.id, current.palette == palette, RecorderModel.sameBytes(current.raw, row.line.raw) {
            return current
        }
        let next = InspectorRenderCache(row, palette: palette)
        current = next
        return next
    }

    func highlighted(_ index: Int) -> AttributedString {
        if let text = rendered[index] { return text }
        let text = CodeSyntax.render(lines[index], language: .json, palette: palette)
        rendered[index] = text
        return text
    }
}

// MARK: - Table

/// Adds what an AppKit table lacks: a hovered row, Esc to clear the selection, a click that
/// selects even when it also brings the window forward, and a redraw of the selected row when
/// the table takes or loses the keyboard focus.
final class RecorderTableView: NSTableView {
    private static let escapeKeyCode: UInt16 = 53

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
    private var hoverArea: NSTrackingArea?
    private var isLiveScrolling = false
    private var isFocused = false

    /// The color of the keyboard focus ring.
    var focusColor: NSColor = .keyboardFocusIndicatorColor {
        didSet { updateFocusRing() }
    }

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

    /// The table with the focus and no line selected says so with a ring, drawn here on the
    /// scroll view's layer rather than by SwiftUI: a SwiftUI state for it would update the
    /// representable, whose selection sync would then undo the click that gave the focus. The
    /// ring shows only while the person moves with the keyboard; a selected line is its own cue.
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

    /// Called when Escape is pressed with no row selected, or when a shell dock/overlay takes
    /// Escape before clearing table selection.
    var escapeToShellFirst = false
    var onEscape: (@MainActor @Sendable () -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == Self.escapeKeyCode {
            cancelOperation(self)
        } else {
            super.keyDown(with: event)
        }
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
        setHoveredRow(row(at: convert(event.locationInWindow, from: nil)))
    }

    func clearHover() {
        setHoveredRow(-1)
    }

    /// Finds the hovered row again after the rows moved under a pointer that did not.
    func refreshHover() {
        guard isInteractive, !isLiveScrolling, let window else {
            clearHover()
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHoveredRow(visibleRect.contains(point) ? row(at: point) : -1)
    }

    private func setHoveredRow(_ row: Int) {
        guard row != hoveredRow else { return }
        let previous = hoveredRow
        hoveredRow = row
        for (index, hovered) in [(previous, false), (row, true)] where index >= 0 && index < numberOfRows {
            (rowView(atRow: index, makeIfNecessary: false) as? RecorderRowView)?.isHovered = hovered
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

    /// The selected row is dimmer in a window that is not key.
    @objc private func windowKeyStateChanged() {
        guard selectedRow >= 0 else { return }
        rowView(atRow: selectedRow, makeIfNecessary: false)?.needsDisplay = true
    }
}

/// Draws a gap's amber wash, the hover and the selection across the whole row. The selection is
/// full only while the table has the focus in the key window.
final class RecorderRowView: NSTableRowView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("RecorderRow")

    var palette = Palette(scheme: .dark) {
        didSet { if palette != oldValue { needsDisplay = true } }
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
        if isGap {
            palette.nsAmberWash.setFill()
            bounds.fill(using: .sourceOver)
        }
        if isHovered, !isSelected {
            palette.nsHover.setFill()
            bounds.fill(using: .sourceOver)
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        if isGap {
            palette.nsAmberWash.setFill()
            bounds.fill(using: .sourceOver)
        }
        let isActive = (window?.isKeyWindow ?? false) && superview != nil && window?.firstResponder === superview
        (isActive ? palette.nsActiveFill : palette.nsInactiveActiveFill).setFill()
        bounds.fill(using: .sourceOver)
    }

    override func drawSeparator(in dirtyRect: NSRect) {}
}

/// One virtual row. Core Text keeps the glyphs independent of appearance and selection.
final class FlightRecorderRowView: NSView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("FlightRecorderRow")
    private static let timeFont = NSFont.ravineMono(.small)
    private static let tagFont = NSFont.ravine(.caption, weight: .medium)
    private static let summaryFont = NSFont.ravineMono(.body)
    private static let reportFont = NSFont.ravineMono(.body, italic: true)
    private static let gapFont = NSFont.ravine(.body)
    private static let ellipsis = line("…", font: summaryFont)
    private static let reportEllipsis = line("…", font: reportFont)
    private static let gapEllipsis = line("…", font: gapFont)
    private static let tagEllipsis = line("…", font: tagFont)

    private struct TextLines {
        let time: CTLine
        let tag: CTLine
        let summary: CTLine
        let seq: CTLine
        let badge: CTLine?
    }

    private var item: RecorderModel.DisplayRow?
    private var text: TextLines?
    private var palette = Palette(scheme: .dark)
    private var phase: CGFloat = 0
    private var isTampered = false

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var wantsUpdateLayer: Bool { false }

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

    func configure(_ item: RecorderModel.DisplayRow, palette: Palette, phase: CGFloat, isTampered: Bool) {
        let newText = self.item.map { $0.id != item.id || !RecorderModel.sameBytes($0.line.raw, item.line.raw) } ?? true
        if newText {
            self.item = item
            text = nil
        }
        guard newText || self.palette != palette || self.phase != phase || self.isTampered != isTampered else { return }
        if newText || self.isTampered != isTampered {
            let prefix = isTampered ? "\(DesignCopy.EpistemicBadge.verifyFailed), " : ""
            toolTip = prefix + item.row.visual.accessibilityPrefix
            setAccessibilityLabel(prefix + item.row.visual.accessibilityText("\(item.tag), \(item.summary)"))
        }
        self.palette = palette
        self.phase = phase
        self.isTampered = isTampered
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let item, let context = NSGraphicsContext.current?.cgContext else { return }
        let gutter = WorkspaceMetrics.gutter
        let rail = CGRect(x: gutter, y: 0, width: EpistemicRailGeometry.width, height: bounds.height)
        let swatch = palette.railSwatch(item.kind, alert: item.isAlert, tampered: isTampered)
        EpistemicRailGeometry.draw(
            item.row.visual.railStyle, color: swatch.nsColor, stemOpacity: EpistemicRailGeometry.stemOpacity(highContrast: palette.highContrast),
            in: rail, phase: phase, tampered: isTampered)

        let text = text ?? makeText(for: item)
        self.text = text
        var x = rail.maxX + 4
        var right = bounds.maxX - gutter
        let spacing: CGFloat = 8
        Self.draw(text.time, in: CGRect(x: x, y: 0, width: 61, height: bounds.height), color: palette.nsInk2, context: context)
        x += 61 + spacing
        Self.draw(text.tag, in: CGRect(x: x, y: 0, width: 74, height: bounds.height), color: palette.nsInk2,
                  token: Self.tagEllipsis, context: context)
        x += 74 + spacing

        let seqWidth = ceil(Self.width(text.seq))
        right -= seqWidth
        Self.draw(text.seq, in: CGRect(x: right, y: 0, width: seqWidth, height: bounds.height), color: palette.nsInk3, context: context)
        right -= spacing
        if let badge = text.badge {
            let badgeWidth = ceil(Self.width(badge)) + 10
            if right - badgeWidth >= x + 24 {
                right -= badgeWidth
                drawBadge(badge, at: right, width: badgeWidth, kind: item.kind, context: context)
                right -= spacing
            }
        }

        let color: NSColor
        let token: CTLine
        switch item.kind {
        case .fact: (color, token) = (palette.nsInk, Self.ellipsis)
        case .report: (color, token) = (palette.nsInk2, Self.reportEllipsis)
        case .opinion: (color, token) = (palette.nsOpinionText, Self.ellipsis)
        case .gap: (color, token) = (palette.nsInk, Self.gapEllipsis)
        case .unreadable: (color, token) = (palette.nsInk3, Self.ellipsis)
        }
        Self.draw(text.summary, in: CGRect(x: x, y: 0, width: max(0, right - x), height: bounds.height), color: color,
                  token: token, truncation: item.truncatesMiddle ? .middle : .end, context: context)
    }

    private func makeText(for item: RecorderModel.DisplayRow) -> TextLines {
        let font = item.kind == .report ? Self.reportFont : item.kind == .gap ? Self.gapFont : Self.summaryFont
        return TextLines(
            time: Self.line(String(item.clock.prefix(8)), font: Self.timeFont),
            tag: Self.line(item.tag, font: Self.tagFont),
            summary: Self.line(item.summary, font: font),
            seq: Self.line(item.seqText, font: Self.timeFont),
            badge: item.row.visual.badgeText.map { Self.line($0, font: Self.tagFont) })
    }

    private func drawBadge(_ text: CTLine, at x: CGFloat, width: CGFloat, kind: EpistemicKind, context: CGContext) {
        let rect = CGRect(x: x, y: (bounds.height - 16) / 2, width: width, height: 16)
        let radius = Metrics.Radius.badge
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let foreground: NSColor
        let fill: NSColor
        switch kind {
        case .opinion: (foreground, fill) = (palette.nsOpinionText, palette.nsOpinionWash)
        case .gap: (foreground, fill) = (palette.nsAmberText, palette.nsAmberWash)
        default: (foreground, fill) = (palette.nsInk2, palette.nsHover)
        }
        fill.setFill()
        path.fill()
        Self.draw(text, in: rect.insetBy(dx: 5, dy: 0), color: foreground, context: context)
    }

    private static func line(_ value: String, font: NSFont) -> CTLine {
        let text = NSAttributedString(string: value, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
        return CTLineCreateWithAttributedString(text)
    }

    private static func width(_ line: CTLine) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private static func draw(
        _ text: CTLine, in rect: CGRect, color: NSColor, token: CTLine? = nil,
        truncation: CTLineTruncationType = .end, context: CGContext
    ) {
        guard rect.width > 0 else { return }
        let line = if let token, width(text) > rect.width {
            CTLineCreateTruncatedLine(text, rect.width, truncation, token) ?? text
        } else { text }
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        context.saveGState()
        context.clip(to: rect)
        context.translateBy(x: rect.minX, y: (rect.midY + (ascent - descent) / 2).rounded())
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        context.setFillColor(color.cgColor)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
