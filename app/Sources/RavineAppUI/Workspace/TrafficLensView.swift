import RavineAppCore
import RavineClient
import SwiftUI

/// The model calls and tool calls the record holds for the span shown, grouped by conversation
/// when the lines name one, newest first: the conversation with the newest call on top, and the
/// newest call on top of each. Every name, status and number shown is a field of the line itself.
/// When Ravine may have missed part of the span, every count is written `≥`.
struct TrafficLensView: View {
    let store: RavineStore
    let computerId: UInt64
    let scope: ComputerScope

    @State private var selection: RecordLineID?
    @State private var width: CGFloat = .infinity
    @Environment(\.palette) private var palette
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    var body: some View {
        let span = WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
        let whole = SpanWholeness(span)
        let calls = span.receiptLines
            .filter { $0.kind == .modelCall || $0.kind == .toolCall }
            .map(PresentedRecordLine.init)
        let groups = TrafficGroup.build(calls)
        let picked = calls.first { $0.id == selection }
        // Until a call is picked the newest shows as picked from the first frame.
        let selected = picked ?? TrafficGroup.newest(groups)
        let pin = store.feed(computerId).verifyFailure
        VStack(spacing: 0) {
            WorkspaceSpanNotices(span: span, failure: pin, computerId: computerId)
            Group {
                if WorkspaceRecordState.blocks(span) {
                    centered(WorkspaceRecordState(store: store, computerId: computerId, span: span))
                } else if calls.isEmpty {
                    if !whole.mayLackLines {
                        centered(WorkspaceNotice(symbol: "bubble.left.and.bubble.right", text: emptyText))
                    } else {
                        centered(WorkspaceNotice(symbol: "bubble.left.and.bubble.right", text: "The record held in memory has no traffic for this span."))
                    }
                } else {
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            TrafficTotals(calls: calls.count, groups: groups.count, whole: whole)
                            Hairline()
                            TrafficList(
                                groups: groups, selection: selected?.id, whole: whole,
                                tampered: { LensVerifyMark.isTampered($0.line, computer: computerId, pin: pin) }
                            ) { selection = $0 }
                        }
                        .frame(maxWidth: .infinity)
                        if !suppressesInspector, LensLayout.showsInspector(width: width), let selected {
                            Hairline(vertical: true)
                            TrafficInspector(
                                row: selected, from: WorkspaceScoping.otherComputer(selected.line, shown: computerId, store: store),
                                conversation: groups.first { group in group.rows.contains { $0.id == selected.id } },
                                isTampered: { LensVerifyMark.isTampered($0.line, computer: computerId, pin: pin) }
                            ) { selection = $0 }
                            .frame(width: LensLayout.inspectorWidth)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // The newest call is then kept as the pick, so new calls do not move the selection.
        .task(id: picked == nil ? selected?.id : nil) {
            if picked == nil, let newest = selected?.id { selection = newest }
        }
    }

    private var emptyText: String {
        scope.isLive ? "No traffic recorded for this span yet." : "No traffic recorded for this span."
    }

    private func centered(_ view: some View) -> some View {
        view.fixedSize().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Grouping

/// The calls of one conversation, as the lines name it, or the calls that name none.
struct TrafficGroup: Identifiable {
    static let conversationKeys = ["conversation_id", "conversation", "thread_id", "session_id"]

    let id: String
    let conversation: String?
    /// Newest first.
    let rows: [PresentedRecordLine]

    /// `calls` come oldest first, as the span holds them. The groups come back with the one
    /// whose newest call is the newest first, and the calls of each newest first.
    static func build(_ calls: [PresentedRecordLine]) -> [TrafficGroup] {
        var byKey: [String: (conversation: String?, rows: [PresentedRecordLine], newest: Int)] = [:]
        for (index, row) in calls.enumerated() {
            let conversation = conversationKeys.lazy.compactMap { row.line.fields[$0].map(WorkspaceRecordText.scalar) }.first
            let key = conversation.map { "c:\($0)" } ?? "-"
            var entry = byKey[key] ?? (conversation, [], index)
            entry.rows.append(row)
            entry.newest = index
            byKey[key] = entry
        }
        return byKey
            .sorted { $0.value.newest > $1.value.newest }
            .map { TrafficGroup(id: $0.key, conversation: $0.value.conversation, rows: $0.value.rows.reversed()) }
    }

    static let inspectorRowLimit = 200

    /// The newest `limit` calls from `rows` (already newest first).
    static func recentRows(_ rows: [PresentedRecordLine], limit: Int = inspectorRowLimit) -> [PresentedRecordLine] {
        Array(rows.prefix(max(0, limit)))
    }

    /// The newest call of all: the first of the first group.
    static func newest(_ groups: [TrafficGroup]) -> PresentedRecordLine? {
        groups.first?.rows.first
    }
}

private enum TrafficText {
    static func title(_ line: RecordLine) -> String {
        let keys = line.kind == .modelCall ? ["model", "provider", "name"] : ["tool", "name", "command"]
        for key in keys {
            if let value = line.fields[key] { return WorkspaceRecordText.scalar(value) }
        }
        return line.kind == .modelCall ? "Model call" : "Tool call"
    }

    static func detail(_ line: RecordLine) -> String? {
        var parts: [String] = []
        if line.kind == .modelCall, line.fields["model"] != nil, let provider = line.fields["provider"] {
            parts.append(WorkspaceRecordText.scalar(provider))
        }
        for key in ["turn", "turn_id"] {
            if let turn = line.fields[key] {
                parts.append("turn \(WorkspaceRecordText.scalar(turn))")
                break
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func status(_ line: RecordLine) -> String? {
        line.fields["status"].map(WorkspaceRecordText.scalar)
    }
}

// MARK: - List

/// How many calls and conversations the span holds, with `≥` and a gap mark when it may lack
/// lines.
private struct TrafficTotals: View {
    let calls: Int
    let groups: Int
    let whole: SpanWholeness

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Text(whole.count(calls, one: "call", many: "calls"))
                .font(.ravineMono(.small, weight: .medium))
                .foregroundStyle(palette.ink)
            Text(whole.count(groups, one: "conversation", many: "conversations"))
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink2)
            Spacer(minLength: 6)
            SpanWholenessChip(whole: whole)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: DesignTokens.Layout.rowHeight)
        .accessibilityElement(children: .combine)
    }
}

private struct TrafficList: View {
    let groups: [TrafficGroup]
    let selection: RecordLineID?
    let whole: SpanWholeness
    let tampered: (PresentedRecordLine) -> Bool
    let select: (RecordLineID) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.rows) { row in
                            Button {
                                select(row.id)
                            } label: {
                                TrafficRow(row: row, tampered: tampered(row))
                            }
                            .buttonStyle(TrafficRowStyle(isSelected: row.id == selection))
                            .focusEffectDisabled()
                            .accessibilityAddTraits(row.id == selection ? .isSelected : [])
                            .id(row.id)
                        }
                    } header: {
                        header(group)
                    }
                }
            }
        }
        .defaultScrollAnchor(.top)
        .workspaceHardScrollTop()
    }

    private func header(_ group: TrafficGroup) -> some View {
        HStack(spacing: 6) {
            Image(systemName: group.conversation == nil ? "circle.dashed" : "bubble.left.and.bubble.right")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(palette.ink3)
                .accessibilityHidden(true)
            if let conversation = group.conversation {
                Text(conversation)
                    .font(.ravineMono(.small, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text("No conversation named")
                    .font(.ravine(.small, weight: .medium))
                    .foregroundStyle(palette.ink2)
            }
            Spacer(minLength: 6)
            Text(whole.count(group.rows.count, one: "call", many: "calls"))
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink2)
            SpanWholenessChip(whole: whole)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: 26)
        .background(palette.e2)
        .overlay(alignment: .bottom) { Hairline() }
        .accessibilityAddTraits(.isHeader)
    }
}

private struct TrafficRow: View {
    let row: PresentedRecordLine
    var tampered = false

    @Environment(\.palette) private var palette

    var body: some View {
        let spec = row.visual
        let alert = row.kind != .opinion && WorkspaceRecordText.isAlert(row.line)
        HStack(spacing: 8) {
            EpistemicRail(kind: row.kind, alert: alert, tampered: tampered)
            Text(RecordLineTag.of(row.line))
                .font(.ravine(.caption, weight: .medium))
                .foregroundStyle(palette.ink2)
                .frame(width: 36, alignment: .leading)
            Text(TrafficText.title(row.line))
                .font(.ravineMono(.small, italic: spec.usesItalicText))
                .foregroundStyle(row.kind == .report ? palette.ink2 : palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            if let detail = TrafficText.detail(row.line) {
                Text(detail)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            // The badges keep their width, so a long title is what gets shortened.
            WorkspaceKindBadge(spec: spec)
                .fixedSize()
            if let status = TrafficText.status(row.line) {
                StatusBadge(text: status, tone: alert ? .alert : .neutral, mono: false)
                    .fixedSize()
            }
            Text(WorkspaceFormat.clock(row.line.time))
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink3)
                .fixedSize()
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: DesignTokens.Layout.rowHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spec.accessibilityText("\(RecordLineTag.of(row.line)), \(TrafficText.title(row.line))"))
    }
}

private struct TrafficRowStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        TrafficRowBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct TrafficRowBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    var body: some View {
        configuration.label
            .background(isSelected || configuration.isPressed ? palette.activeFill : (hovering ? palette.hover : .clear))
            .overlay { FocusRing(visible: isFocused, radius: Metrics.Radius.control).padding(3) }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

// MARK: - Inspector

/// Typography for the traffic inspector's recorded JSON block: unverified reports stay slanted so
/// they never masquerade as observed facts.
enum TrafficInspectorStyle {
    static func recordedJSONUsesItalic(_ spec: EpistemicVisualSpec) -> Bool {
        spec.usesItalicText
    }

    static func recordedJSONFont(_ spec: EpistemicVisualSpec) -> Font {
        .ravineMono(.body, italic: recordedJSONUsesItalic(spec))
    }
}

/// One call in full: its rail and kind, the computer whose record holds it when that is another
/// than the one open, every scalar field it carries, the other calls of its conversation newest
/// first, and the line as stored.
private struct TrafficInspector: View {
    let row: PresentedRecordLine
    /// The computer the line is of, when it is not the one open.
    let from: String?
    /// The group the call is in.
    let conversation: TrafficGroup?
    let isTampered: (PresentedRecordLine) -> Bool
    let select: (RecordLineID) -> Void

    /// The line last copied, while "Copied" shows. Each copy is a new round, so copying again
    /// starts the wait over.
    @State private var copied: CopyMark?
    @Environment(\.palette) private var palette

    private struct CopyMark: Equatable {
        let line: RecordLineID
        let round: UInt64
    }

    var body: some View {
        let spec = row.visual
        let isCopied = copied?.line == row.id
        let alert = row.kind != .opinion && WorkspaceRecordText.isAlert(row.line)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                EpistemicRail(kind: row.kind, alert: alert, tampered: isTampered(row))
                    .frame(height: 20)
                Text(TrafficText.title(row.line))
                    .font(.ravineMono(.body, weight: .semibold, italic: spec.usesItalicText))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                WorkspaceKindBadge(spec: spec)
                Spacer(minLength: 8)
                IconButton(symbol: isCopied ? "checkmark" : "doc.on.doc", title: isCopied ? "Copied" : "Copy line", compact: true) {
                    WorkspacePasteboard.copy(row.line.raw)
                    copied = CopyMark(line: row.id, round: (copied?.round ?? 0) &+ 1)
                }
            }
            .padding(.horizontal, WorkspaceMetrics.gutter)
            .frame(height: WorkspaceMetrics.subBarHeight)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let from {
                        Text(from)
                            .font(.ravine(.small, weight: .medium))
                            .foregroundStyle(palette.ink2)
                    }
                    WorkspaceFactGrid(rows: fieldRows)
                    if let conversation, conversation.rows.count > 1 {
                        let totalCalls = conversation.rows.count
                        let recentCalls = TrafficGroup.recentRows(conversation.rows)
                        SectionHeader(conversation.conversation == nil ? "Calls naming no conversation" : "In this conversation")
                        if totalCalls > TrafficGroup.inspectorRowLimit {
                            Text(verbatim: "Showing newest \(TrafficGroup.inspectorRowLimit) of \(totalCalls)")
                                .font(.ravine(.caption))
                                .foregroundStyle(palette.ink3)
                        }
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(recentCalls) { other in
                                Button {
                                    select(other.id)
                                } label: {
                                    sublistRow(other)
                                }
                                .buttonStyle(TrafficRowStyle(isSelected: other.id == row.id))
                                .focusEffectDisabled()
                            }
                        }
                    }
                    SectionHeader("Line as recorded")
                    WorkspaceRecordedJSON(line: row.line, font: TrafficInspectorStyle.recordedJSONFont(spec))
                        .textSelection(.enabled)
                }
                .padding(WorkspaceMetrics.gutter)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .workspaceHardScrollTop()
        }
        .background(palette.e2, ignoresSafeAreaEdges: [])
        .accessibilityElement(children: .contain)
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = nil
        }
    }

    private func sublistRow(_ other: PresentedRecordLine) -> some View {
        let alert = other.kind != .opinion && WorkspaceRecordText.isAlert(other.line)
        return HStack(spacing: 6) {
            EpistemicRail(kind: other.kind, alert: alert, tampered: isTampered(other))
            Text(RecordLineTag.of(other.line))
                .font(.ravine(.caption, weight: .medium))
                .foregroundStyle(palette.ink2)
                .frame(width: 32, alignment: .leading)
            Text(TrafficText.title(other.line))
                .font(.ravineMono(.small, italic: other.visual.usesItalicText))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(WorkspaceFormat.clock(other.line.time))
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink3)
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(other.visual.accessibilityText("\(RecordLineTag.of(other.line)), \(TrafficText.title(other.line))"))
    }

    /// The line's number, time and source, then each field whose value is a single value.
    private var fieldRows: [(String, String)] {
        var rows: [(String, String)] = [
            ("seq", "\(row.line.seq)"),
            ("time", row.line.timeString),
            ("source", WorkspaceRecordText.source(row.line)),
        ]
        let keys = row.line.fields.keys.sorted { a, b in
            let ia = WorkspaceRecordText.leadKeys.firstIndex(of: a) ?? Int.max
            let ib = WorkspaceRecordText.leadKeys.firstIndex(of: b) ?? Int.max
            return ia == ib ? a < b : ia < ib
        }
        for key in keys {
            guard let value = row.line.fields[key] else { continue }
            switch value {
            case .array, .object: continue
            default: rows.append((key, WorkspaceRecordText.scalar(value)))
            }
        }
        return rows
    }
}
