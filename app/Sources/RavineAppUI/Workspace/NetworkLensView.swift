import RavineAppCore
import RavineClient
import SwiftUI

/// The hosts the record says the computer reached or was refused in the span shown, from its
/// `host_reached` facts, and nothing else, in aligned columns. The boundary itself (network
/// mode, allowed hosts, the hosts it saw and refused, ports, secrets) is the computer's
/// configuration, not something the record saw: `Boundary` opens it in the right dock.
struct NetworkLensView: View {
    let store: RavineStore
    let computerId: UInt64
    let scope: ComputerScope
    var sharedSpan: WorkspaceSpan? = nil
    var externalFilter: String? = nil
    var showsInspector: Bool = true
    var selectedHostRequest: String? = nil
    var stepEvent: LensStepEvent? = nil
    var onCountChange: (@MainActor (Int) -> Void)? = nil
    var onSelectionSpanChange: (@MainActor (SelectedRecordTimeSpan?) -> Void)? = nil
    var onOpenInspector: (@MainActor () -> Void)? = nil
    var onCloseInspector: (@MainActor () -> Void)? = nil
    var onJumpToLine: (@MainActor (RecordLineID) -> Void)? = nil
    var onClearFilter: (@MainActor () -> Void)? = nil

    @State private var selectedHost: String?
    @State private var reveal: RowReveal<String>?
    @State private var cache = LastValueCache<SpanLinesKey, [NetworkHostTally.Entry]>()
    @Environment(\.palette) private var palette
    @Environment(\.shellState) private var shell
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    private var effectiveQuery: String { externalFilter ?? "" }

    var body: some View {
        let span = sharedSpan ?? WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
        let whole = SpanWholeness(span)
        let all = cache.value(for: SpanLinesKey(store: store, computerId: computerId, span: span)) {
            NetworkHostTally.of(span.receiptLines)
        }
        let shown = NetworkHostTally.filter(all, query: effectiveQuery)
        let selected = shown.first { $0.host == selectedHost } ?? shown.first
        let selectionSpan = computeSelectionSpan(selected)

        Group {
            if store.projection?.computer(computerId) != nil {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        WorkspaceSpanNotices(store: store, span: span, failure: store.feed(computerId).verifyFailure, computerId: computerId)
                        if WorkspaceRecordState.blocks(span) {
                            WorkspaceRecordState(store: store, computerId: computerId, span: span)
                                .padding(WorkspaceMetrics.gutter)
                            Spacer(minLength: 0)
                        } else if all.isEmpty {
                            if !whole.mayLackLines {
                                VStack(spacing: 8) {
                                    Text(LensEmptyText.network(filtered: false))
                                        .font(.ravine(.body, weight: .medium))
                                        .foregroundStyle(palette.ink2)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                Spacer(minLength: 0)
                            }
                        } else {
                            NetworkHostTable(
                                entries: shown,
                                whole: whole,
                                selection: selected?.host,
                                reveal: reveal,
                                hasFilter: !effectiveQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                onSelect: select,
                                onDoubleClick: { host in
                                    select(host)
                                    onOpenInspector?()
                                },
                                onClearFilter: {
                                    onClearFilter?()
                                })
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .padding(.top, Metrics.lensbarHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    SlidingSidePanel(
                        isOpen: showsInspector && !suppressesInspector,
                        width: Metrics.inspectorWidth,
                        background: palette.e1,
                        animation: Motion.select
                    ) {
                        NetworkHostInspector(
                            store: store,
                            computerId: computerId,
                            entry: selected,
                            whole: whole,
                            onOpenBoundary: { host in
                                shell?.openBoundary(for: computerId, highlightingHost: host)
                            },
                            onClose: {
                                if let onCloseInspector {
                                    onCloseInspector()
                                } else {
                                    selectedHost = nil
                                }
                            },
                            onJumpToLine: onJumpToLine)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .onChange(of: all.count, initial: true) { _, count in
            onCountChange?(count)
        }
        .onChange(of: selectedHostRequest, initial: true) { _, requested in
            guard let requested else { return }
            select(requested)
            reveal = RowReveal(requested)
        }
        .onChange(of: stepEvent) { _, event in
            guard let event, !shown.isEmpty else { return }
            switch event.action {
            case .newest:
                select(shown[0].host)
                reveal = RowReveal(shown[0].host)
            case .step(let delta):
                let cur = selected.flatMap { sel in shown.firstIndex { $0.host == sel.host } } ?? 0
                let next = min(max(cur + delta, 0), shown.count - 1)
                select(shown[next].host)
                reveal = RowReveal(shown[next].host)
            }
        }
        .onChange(of: selectionSpan, initial: true) { _, nextSpan in
            onSelectionSpanChange?(nextSpan)
        }
    }

    /// Selects a host, in the open Boundary dock too.
    private func select(_ host: String) {
        selectedHost = host
        if shell?.dock(for: .computer(computerId)) == .boundary {
            shell?.highlightBoundaryHost(host, for: computerId)
        }
    }

    private func computeSelectionSpan(_ entry: NetworkHostTally.Entry?) -> SelectedRecordTimeSpan? {
        guard let line = entry?.lines.last else { return nil }
        let cid: UInt64 = if case .computer(let c) = line.computer { c } else { computerId }
        return SelectedRecordTimeSpan(computerId: cid, startNs: line.timeNs, endNs: line.timeNs)
    }
}

// MARK: - Hosts reached

/// What the `host_reached` facts of a span say of each host: how often it was reached and how
/// much went each way, and how often it was refused.
enum NetworkHostTally {
    struct Entry: Equatable, Identifiable {
        let host: String
        var reaches = 0
        var refused = 0
        /// Connections that neither reached the host nor were refused.
        var failed = 0
        var bytesOut: UInt64 = 0
        var bytesIn: UInt64 = 0
        /// How many of the connections have no count of their bytes: those Ravine reads say it when they end.
        var uncounted = 0
        /// The host's lines, oldest first.
        var lines: [RecordLine] = []

        var id: String { host }
    }

    /// Most reached first, then most refused, then by name.
    static func of(_ lines: [RecordLine]) -> [Entry] {
        var byHost: [String: Entry] = [:]
        // A boundary-terminated TLS connection emits both `way: "ended"` (open) and `way: "closed"`
        // (close with byte counts) for the same connection id. Deduplicate them so one connection
        // is counted as one reach, while a lone `closed` (opened before the span) still counts (B20i).
        // Each computer numbers its connections from one, and again each time it starts.
        struct Begun: Hashable {
            let computer: RecordScope
            let id: UInt64
        }
        var begun: [String: Set<Begun>] = [:]
        var endedNoId: [String: Int] = [:]
        for line in lines where line.kind == .hostReached && line.is == .fact {
            guard let host = line.reachedHost else { continue }
            var entry = byHost[host] ?? Entry(host: host)
            switch line.hostOutcome {
            case .refused: entry.refused += 1
            case .failed: entry.failed += 1
            case .reached:
                let way = line.fields["way"]?.stringValue
                if way == "ended" {
                    entry.reaches += 1
                    if let cid = line.fields["id"]?.uint64Value {
                        // One of the same number that never ended is another, cut with its helper.
                        if !begun[host, default: []].insert(Begun(computer: line.computer, id: cid)).inserted { entry.uncounted += 1 }
                    } else {
                        endedNoId[host, default: 0] += 1
                    }
                } else if way == "closed" {
                    let matchedOpen: Bool
                    if let cid = line.fields["id"]?.uint64Value {
                        matchedOpen = begun[host]?.remove(Begun(computer: line.computer, id: cid)) != nil
                    } else if let open = endedNoId[host], open > 0 {
                        endedNoId[host] = open - 1
                        matchedOpen = true
                    } else {
                        matchedOpen = false
                    }
                    if !matchedOpen {
                        entry.reaches += 1
                    }
                    entry.bytesOut &+= line.fields["bytes_out"]?.uint64Value ?? 0
                    entry.bytesIn &+= line.fields["bytes_in"]?.uint64Value ?? 0
                } else {
                    entry.reaches += 1
                    entry.bytesOut &+= line.fields["bytes_out"]?.uint64Value ?? 0
                    entry.bytesIn &+= line.fields["bytes_in"]?.uint64Value ?? 0
                }
            }
            entry.lines.append(line)
            byHost[host] = entry
        }
        for host in byHost.keys { byHost[host]!.uncounted += (begun[host]?.count ?? 0) + (endedNoId[host] ?? 0) }
        return byHost.values.sorted { ($0.reaches, $0.refused, $1.host) > ($1.reaches, $1.refused, $0.host) }
    }

    /// What a line says of its connection. One Ravine reads has a line when it begins and one when it ends.
    static func word(_ line: RecordLine) -> String {
        switch line.hostOutcome {
        case .refused: return "refused"
        case .failed(let why): return RecordLineWords.plain(why)
        case .reached: return line.fields["way"]?.stringValue == "closed" ? "ended" : "reached"
        }
    }

    static let inspectorLineLimit = 60

    /// The newest `limit` lines from `lines` (oldest first), ordered newest first.
    static func recentLines(_ lines: [RecordLine], limit: Int = inspectorLineLimit) -> [PresentedRecordLine] {
        lines.suffix(max(0, limit)).reversed().map(PresentedRecordLine.init)
    }

    static func filter(_ entries: [Entry], query: String) -> [Entry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return entries }
        return entries.filter { RecordPhrase.finds(q, inName: $0.host) }
    }
}

/// The columns of one host, each a lower bound written `≥` when the span may lack lines, or while a
/// connection goes on for its bytes. No refusal is `—`, and so are bytes nothing says yet.
struct NetworkColumns: Equatable {
    let reaches: String
    let bytesOut: String
    let bytesIn: String
    let refused: String

    static let reachesWidth: CGFloat = 72
    static let bytesWidth: CGFloat = 86
    static let refusedWidth: CGFloat = 72
}

extension NetworkColumns {
    init(_ entry: NetworkHostTally.Entry, whole: SpanWholeness) {
        /// What the connections counted moved: a lower bound while others go on, and nothing known when it is none.
        func bytes(_ n: UInt64) -> String {
            if entry.uncounted == 0 { return whole.bytes(n) }
            return n == 0 ? "—" : "≥\(ByteText.of(n))"
        }
        self.init(
            reaches: whole.count(entry.reaches), bytesOut: bytes(entry.bytesOut), bytesIn: bytes(entry.bytesIn),
            refused: entry.refused == 0 ? "—" : whole.count(entry.refused))
    }
}

private struct NetworkHostTable: View {
    let entries: [NetworkHostTally.Entry]
    let whole: SpanWholeness
    let selection: String?
    let reveal: RowReveal<String>?
    let hasFilter: Bool
    let onSelect: (String) -> Void
    let onDoubleClick: (String) -> Void
    let onClearFilter: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            if entries.isEmpty {
                VStack(spacing: 8) {
                    Text(LensEmptyText.network(filtered: hasFilter))
                        .font(.ravine(.body, weight: .medium))
                        .foregroundStyle(palette.ink2)
                    if hasFilter {
                        ActionButton(title: "Clear filter", role: .secondary, size: .compact, action: onClearFilter)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RevealingList(reveal: reveal) { ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            NetworkHostRowView(
                                entry: entry,
                                whole: whole,
                                isSelected: entry.host == selection,
                                onSelect: { onSelect(entry.host) },
                                onDoubleClick: { onDoubleClick(entry.host) })
                        }
                    }
                }
                .workspaceHardScrollTop() }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 12)
            HStack(spacing: 6) {
                Text("Host")
                SpanWholenessChip(whole: whole)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("reaches").frame(width: NetworkColumns.reachesWidth, alignment: .trailing)
            Text("↑ out").frame(width: NetworkColumns.bytesWidth, alignment: .trailing)
            Text("↓ in").frame(width: NetworkColumns.bytesWidth, alignment: .trailing)
            Text("refused").frame(width: NetworkColumns.refusedWidth, alignment: .trailing)
        }
        .font(.ravine(.small))
        .foregroundStyle(palette.ink3)
        .padding(.trailing, 14)
        .frame(height: Metrics.lensHeaderHeight)
        .background(palette.e1)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct NetworkHostRowView: View {
    let entry: NetworkHostTally.Entry
    let whole: SpanWholeness
    let isSelected: Bool
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        let columns = NetworkColumns(entry, whole: whole)
        HStack(spacing: 0) {
            Color.clear.frame(width: 12)
            Text(entry.host)
                .font(RavineFonts.monoFont(size: 12))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(entry.host)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(columns.reaches)
                .foregroundStyle(palette.ink2)
                .frame(width: NetworkColumns.reachesWidth, alignment: .trailing)
            Text(columns.bytesOut)
                .foregroundStyle(palette.ink3)
                .frame(width: NetworkColumns.bytesWidth, alignment: .trailing)
            Text(columns.bytesIn)
                .foregroundStyle(palette.ink3)
                .frame(width: NetworkColumns.bytesWidth, alignment: .trailing)
            Text(columns.refused)
                .foregroundStyle(entry.refused > 0 ? palette.carmine : palette.ink3)
                .frame(width: NetworkColumns.refusedWidth, alignment: .trailing)
        }
        .font(RavineFonts.monoFont(size: 12))
        .padding(.trailing, 14)
        .frame(height: DesignTokens.Layout.rowHeight)
        .background(isSelected ? palette.e3 : (hovering ? palette.e2 : .clear))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onDoubleClick() }
        .onTapGesture(count: 1) { onSelect() }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(entry.host): reached \(columns.reaches), sent \(columns.bytesOut), received \(columns.bytesIn), refused \(entry.refused == 0 ? "0" : columns.refused)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Sliding 340pt workbench Network Inspector (`e1` surface).
private struct NetworkHostInspector: View {
    let store: RavineStore
    let computerId: UInt64
    let entry: NetworkHostTally.Entry?
    let whole: SpanWholeness
    let onOpenBoundary: @MainActor (String) -> Void
    let onClose: @MainActor () -> Void
    var onJumpToLine: (@MainActor (RecordLineID) -> Void)?

    @Environment(\.palette) private var palette

    var body: some View {
        WorkbenchInspectorShell(
            hasSelection: entry != nil,
            onClose: onClose
        ) {
            if let entry {
                Text(entry.host)
                    .font(RavineFonts.monoFont(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            } else {
                Text("Inspector")
                    .font(.ravine(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
            }
        } content: {
            if let entry {
                inspectorBody(entry)
            }
        }
    }

    @ViewBuilder
    private func inspectorBody(_ entry: NetworkHostTally.Entry) -> some View {
        let columns = NetworkColumns(entry, whole: whole)
        let totalLines = entry.lines.count
        let connections = entry.reaches + entry.refused + entry.failed
        let recentLines = NetworkHostTally.recentLines(entry.lines)

        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    statCell("Reaches", columns.reaches)
                    statCell("Refused", entry.refused == 0 ? "0" : columns.refused, alert: entry.refused > 0)
                }
                GridRow {
                    statCell("↑ out", columns.bytesOut)
                    statCell("↓ in", columns.bytesIn)
                }
            }
            SpanWholenessChip(whole: whole)
        }

        ActionButton(title: "Boundary", symbol: "shield", role: .secondary, size: .compact) {
            onOpenBoundary(entry.host)
        }

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                WorkbenchSectionTitle(title: "CONNECTIONS", detail: whole.prefix(connections == 0) + WorkbenchFormat.number(connections))
                if totalLines > NetworkHostTally.inspectorLineLimit {
                    Text(verbatim: "· last \(NetworkHostTally.inspectorLineLimit) lines")
                        .font(RavineFonts.font(size: 10.5))
                        .foregroundStyle(palette.ink3)
                }
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(recentLines) { presented in
                    let line = presented.line
                    let refused = line.hostOutcome == .refused
                    let out = line.fields["bytes_out"]?.uint64Value ?? 0
                    let inc = line.fields["bytes_in"]?.uint64Value ?? 0
                    let counted = line.fields["bytes_out"] != nil || line.fields["bytes_in"] != nil
                    let trailing = refused || !counted
                        ? WorkbenchFormat.clock(ns: line.timeNs)
                        : "↑ \(WorkbenchFormat.bytes(out)) ↓ \(WorkbenchFormat.bytes(inc))"
                    WorkbenchInspectorLinkRow(
                        seq: line.seq,
                        text: NetworkHostTally.word(line),
                        textColor: refused ? palette.carmine : palette.ink,
                        trailing: trailing,
                        action: { onJumpToLine?(line.lineID) })
                }
            }
        }
    }

    private func statCell(_ title: String, _ value: String, alert: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(RavineFonts.font(size: 11))
                .foregroundStyle(palette.ink3)
            Text(value)
                .font(RavineFonts.monoFont(size: 14, weight: .medium))
                .foregroundStyle(alert ? palette.carmine : palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
