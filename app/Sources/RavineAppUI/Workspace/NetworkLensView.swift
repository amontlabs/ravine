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
    var openBoundary: (@MainActor () -> Void)? = nil
    var focusFilterTrigger: UUID? = nil
    var externalFilter: String? = nil
    var showsInspector: Bool = true
    var selectedHostRequest: String? = nil
    var stepEvent: LensStepEvent? = nil
    var onCountChange: (@MainActor (Int) -> Void)? = nil
    var onSelectionSpanChange: (@MainActor (SelectedRecordTimeSpan?) -> Void)? = nil
    var onOpenInspector: (@MainActor () -> Void)? = nil
    var onCloseInspector: (@MainActor () -> Void)? = nil
    var onJumpToLine: (@MainActor (UInt64) -> Void)? = nil
    var onClearFilter: (@MainActor () -> Void)? = nil

    @State private var selectedHost: String?
    @State private var query = ""
    @Environment(\.palette) private var palette
    @Environment(\.shellState) private var shell
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    private var usesExternalControls: Bool { externalFilter != nil }
    private var effectiveQuery: String { externalFilter ?? query }

    var body: some View {
        let span = WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
        let whole = SpanWholeness(span)
        let all = NetworkHostTally.of(span.receiptLines)
        let shown = NetworkHostTally.filter(all, query: effectiveQuery)
        let selected = shown.first { $0.host == selectedHost } ?? shown.first
        let selectionSpan = computeSelectionSpan(selected)

        Group {
            if store.projection?.computer(computerId) != nil {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if !usesExternalControls {
                            toolbar(hasHosts: !all.isEmpty)
                            Hairline()
                        }
                        WorkspaceSpanNotices(span: span, failure: store.feed(computerId).verifyFailure, computerId: computerId)
                        if WorkspaceRecordState.blocks(span) {
                            WorkspaceRecordState(store: store, computerId: computerId, span: span)
                                .padding(WorkspaceMetrics.gutter)
                            Spacer(minLength: 0)
                        } else if all.isEmpty {
                            if !whole.mayLackLines {
                                VStack(spacing: 8) {
                                    Text("No host reached")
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
                                hasFilter: !effectiveQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                onSelect: { host in
                                    selectedHost = host
                                    if shell?.dock(for: .computer(computerId)) == .boundary {
                                        shell?.highlightBoundaryHost(host, for: computerId)
                                    }
                                },
                                onDoubleClick: { host in
                                    selectedHost = host
                                    if shell?.dock(for: .computer(computerId)) == .boundary {
                                        shell?.highlightBoundaryHost(host, for: computerId)
                                    }
                                    onOpenInspector?()
                                },
                                onClearFilter: {
                                    query = ""
                                    onClearFilter?()
                                })
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .padding(.top, usesExternalControls ? Metrics.lensbarHeight : 0)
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
                                if let shell {
                                    shell.openBoundary(for: computerId, highlightingHost: host)
                                } else {
                                    openBoundary?()
                                }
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
            if let requested {
                selectedHost = requested
                if shell?.dock(for: .computer(computerId)) == .boundary {
                    shell?.highlightBoundaryHost(requested, for: computerId)
                }
            }
        }
        .onChange(of: stepEvent) { _, event in
            guard let event, !shown.isEmpty else { return }
            let nextHost: String
            switch event.action {
            case .newest:
                nextHost = shown[0].host
            case .step(let delta):
                let cur = selected.flatMap { sel in shown.firstIndex { $0.host == sel.host } } ?? 0
                let next = min(max(cur + delta, 0), shown.count - 1)
                nextHost = shown[next].host
            }
            selectedHost = nextHost
            if shell?.dock(for: .computer(computerId)) == .boundary {
                shell?.highlightBoundaryHost(nextHost, for: computerId)
            }
        }
        .onChange(of: selectionSpan, initial: true) { _, nextSpan in
            onSelectionSpanChange?(nextSpan)
        }
    }

    private func computeSelectionSpan(_ entry: NetworkHostTally.Entry?) -> SelectedRecordTimeSpan? {
        guard let line = entry?.lines.last else { return nil }
        let cid: UInt64 = if case .computer(let c) = line.computer { c } else { computerId }
        return SelectedRecordTimeSpan(computerId: cid, startNs: line.timeNs, endNs: line.timeNs)
    }

    private func toolbar(hasHosts: Bool) -> some View {
        HStack(spacing: 8) {
            Text(scope.isLive ? "Hosts reached" : "Hosts reached in this receipt")
                .font(.ravine(.small, weight: .semibold))
                .foregroundStyle(palette.ink2)
            if hasHosts {
                WorkspaceFilterField(placeholder: "Filter hosts", text: $query, monospaced: true, focusTrigger: focusFilterTrigger)
                    .frame(maxWidth: 220)
            }
            Spacer(minLength: 8)
            ActionButton(title: "Open boundary", symbol: "network", role: .secondary, size: .compact) {
                if let shell {
                    shell.openBoundary(for: computerId, highlightingHost: selectedHost)
                } else {
                    openBoundary?()
                }
            }
            .help("Network mode, hosts, ports and secrets")
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.subBarHeight)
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
        var bytesOut: UInt64 = 0
        var bytesIn: UInt64 = 0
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
        var endedIds: [String: Set<UInt64>] = [:]
        var endedNoId: [String: Int] = [:]
        for line in lines where line.kind == .hostReached && line.is == .fact {
            guard let host = line.fields["host"]?.stringValue else { continue }
            var entry = byHost[host] ?? Entry(host: host)
            if line.fields["denied"]?.boolValue == true {
                entry.refused += 1
            } else {
                let way = line.fields["way"]?.stringValue
                if way == "ended" {
                    entry.reaches += 1
                    if let cid = line.fields["id"]?.uint64Value {
                        endedIds[host, default: []].insert(cid)
                    } else {
                        endedNoId[host, default: 0] += 1
                    }
                } else if way == "closed" {
                    let matchedOpen: Bool
                    if let cid = line.fields["id"]?.uint64Value {
                        matchedOpen = endedIds[host]?.remove(cid) != nil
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
        return byHost.values.sorted { ($0.reaches, $0.refused, $1.host) > ($1.reaches, $1.refused, $0.host) }
    }

    static let inspectorLineLimit = 60

    /// The newest `limit` lines from `lines` (oldest first), ordered newest first.
    static func recentLines(_ lines: [RecordLine], limit: Int = inspectorLineLimit) -> [PresentedRecordLine] {
        lines.suffix(max(0, limit)).reversed().map(PresentedRecordLine.init)
    }

    static func filter(_ entries: [Entry], query: String) -> [Entry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return entries }
        return entries.filter { $0.host.localizedCaseInsensitiveContains(q) }
    }
}

/// The columns of one host, each a lower bound written `≥` when the span may lack lines. No
/// refusal is `—`.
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
        self.init(
            reaches: whole.count(entry.reaches), bytesOut: whole.bytes(entry.bytesOut), bytesIn: whole.bytes(entry.bytesIn),
            refused: entry.refused == 0 ? "—" : whole.count(entry.refused))
    }
}

private struct NetworkHostTable: View {
    let entries: [NetworkHostTally.Entry]
    let whole: SpanWholeness
    let selection: String?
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
                    Text("No host reached")
                        .font(.ravine(.body, weight: .medium))
                        .foregroundStyle(palette.ink2)
                    if hasFilter {
                        ActionButton(title: "Clear filter", role: .secondary, size: .compact, action: onClearFilter)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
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
                .workspaceHardScrollTop()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 12)
            HStack(spacing: 6) {
                Text("Host")
                if let badge = SpanWholenessBadge.of(whole) {
                    if badge == .gap {
                        WorkbenchInlineTag(text: "gap", style: .miniGap)
                            .help(SpanWholenessBadge.help(for: whole) ?? "Totals miss lines in a gap")
                    } else {
                        SpanWholenessChip(whole: whole)
                    }
                }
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
    var onJumpToLine: (@MainActor (UInt64) -> Void)?

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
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
                Spacer(minLength: 8)
                IconButton(symbol: "xmark", title: "Close inspector (⌘I)", compact: true, action: onClose)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: Metrics.lensbarHeight)
            .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let entry {
                        inspectorBody(entry)
                    } else {
                        Text("Nothing selected")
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
    }

    @ViewBuilder
    private func inspectorBody(_ entry: NetworkHostTally.Entry) -> some View {
        let columns = NetworkColumns(entry, whole: whole)
        let totalLines = entry.lines.count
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
            if let badge = SpanWholenessBadge.of(whole) {
                if badge == .gap {
                    WorkbenchInlineTag(text: "gap", style: .miniGap)
                        .help(SpanWholenessBadge.help(for: whole) ?? "Totals miss lines in a gap")
                } else {
                    SpanWholenessChip(whole: whole)
                }
            }
        }

        ActionButton(title: "Boundary", symbol: "shield", role: .secondary, size: .compact) {
            onOpenBoundary(entry.host)
        }

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("CONNECTIONS")
                    .font(RavineFonts.font(size: 10.5, weight: .medium))
                    .tracking(0.95)
                    .foregroundStyle(palette.ink3)
                Text(WorkbenchFormat.number(totalLines))
                    .font(.ravineMono(.caption))
                    .foregroundStyle(palette.ink3)
                if totalLines > NetworkHostTally.inspectorLineLimit {
                    Text(verbatim: "· last \(NetworkHostTally.inspectorLineLimit)")
                        .font(RavineFonts.font(size: 10.5))
                        .foregroundStyle(palette.ink3)
                }
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                // Keyed by RecordLineID(scope: computer, seq: seq) via PresentedRecordLine so
                // cross-computer fork receipts never collide on seq.
                ForEach(recentLines) { presented in
                    let line = presented.line
                    let refused = line.fields["denied"]?.boolValue == true
                    let out = line.fields["bytes_out"]?.uint64Value ?? 0
                    let inc = line.fields["bytes_in"]?.uint64Value ?? 0
                    let trailing = refused
                        ? WorkbenchFormat.clock(ns: line.timeNs)
                        : "↑ \(WorkbenchFormat.bytes(out)) ↓ \(WorkbenchFormat.bytes(inc))"
                    WorkbenchInspectorLinkRow(
                        seq: line.seq,
                        text: refused ? "refused" : "reached",
                        textColor: refused ? palette.carmine : palette.ink,
                        trailing: trailing,
                        action: { onJumpToLine?(line.seq) })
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

// MARK: - Computer settings

/// How current the settings followed with the engine's state are, by the connection: the engine's
/// now while it is followed, being read while the app connects or reads it again, and what was
/// last read while it is not connected.
enum SettingsFreshness: Equatable {
    case now, reading, offline

    init(_ connection: ConnectionState) {
        self = switch connection {
        case .live: .now
        case .syncing, .resyncing: .reading
        case .disconnected: .offline
        }
    }

    var title: String {
        switch self {
        case .now: "Now"
        case .reading: "Reading"
        case .offline: "Offline"
        }
    }

    var tone: StatusBadge.Tone {
        self == .now ? .positive : .neutral
    }

    /// What the badge speaks for: not the seen and denied hosts, read on their own.
    var help: String {
        switch self {
        case .now: "As the engine has it now"
        case .reading: "Reading the engine's state again"
        case .offline: "Last read from the engine"
        }
    }
}

extension PortKind {
    var workspaceTitle: String {
        switch self {
        case .forward: "Forward"
        case .oneshotCallback: "One-shot callback"
        case .preview: "Preview"
        }
    }
}

extension PortState {
    var workspaceTitle: String {
        switch self {
        case .opening: "Opening"
        case .open: "Open"
        case .closing: "Closing"
        }
    }
}
