import RavineAppCore
import RavineClient
import SwiftUI

/// The hosts the record says the computer reached or was refused in the span shown, from its
/// `host_reached` facts, and nothing else, in aligned columns. The boundary itself (network
/// mode, allowed hosts, the hosts it saw and refused, ports, secrets) is the computer's
/// configuration, not something the record saw: `Open boundary` opens it in the right dock.
struct NetworkLensView: View {
    let store: RavineStore
    let computerId: UInt64
    let scope: ComputerScope
    var focusFilterTrigger: UUID? = nil
    let onOpenSettings: @MainActor () -> Void

    @State private var selectedHost: String?
    @State private var query = ""
    @State private var width: CGFloat = .infinity
    @Environment(\.palette) private var palette
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    var body: some View {
        Group {
            if store.projection?.computer(computerId) != nil {
                let span = WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
                let whole = SpanWholeness(span)
                let all = NetworkHostTally.of(span.receiptLines)
                let shown = NetworkHostTally.filter(all, query: query)
                let selected = shown.first { $0.host == selectedHost }
                VStack(spacing: 0) {
                    toolbar(hasHosts: !all.isEmpty)
                    Hairline()
                    WorkspaceSpanNotices(span: span, failure: store.feed(computerId).verifyFailure, computerId: computerId)
                    if WorkspaceRecordState.blocks(span) {
                        WorkspaceRecordState(store: store, computerId: computerId, span: span)
                            .padding(WorkspaceMetrics.gutter)
                        Spacer(minLength: 0)
                    } else if all.isEmpty {
                        if !whole.mayLackLines {
                            WorkspaceNotice(
                                symbol: "network",
                                text: scope.isLive ? "The record holds no host reached yet." : "The record holds no host reached in this receipt.")
                                .fixedSize()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Spacer(minLength: 0)
                        }
                    } else {
                        HStack(spacing: 0) {
                            NetworkHostTable(entries: shown, whole: whole, selection: selected?.host) { host in
                                selectedHost = selectedHost == host ? nil : host
                            }
                            .frame(maxWidth: .infinity)
                            if !suppressesInspector, LensLayout.showsInspector(width: width), let selected {
                                Hairline(vertical: true)
                                NetworkHostInspector(
                                    store: store, computerId: computerId, entry: selected, whole: whole,
                                    onOpenBoundary: onOpenSettings, onClose: { selectedHost = nil })
                                    .frame(width: LensLayout.inspectorWidth)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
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
            ActionButton(title: "Open boundary", symbol: "network", role: .secondary, size: .compact, action: onOpenSettings)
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
        for line in lines where line.kind == .hostReached && line.is == .fact {
            guard let host = line.fields["host"]?.stringValue else { continue }
            var entry = byHost[host] ?? Entry(host: host)
            if line.fields["denied"]?.boolValue == true {
                entry.refused += 1
            } else {
                entry.reaches += 1
                entry.bytesOut &+= line.fields["bytes_out"]?.uint64Value ?? 0
                entry.bytesIn &+= line.fields["bytes_in"]?.uint64Value ?? 0
            }
            entry.lines.append(line)
            byHost[host] = entry
        }
        return byHost.values.sorted { ($0.reaches, $0.refused, $1.host) > ($1.reaches, $1.refused, $0.host) }
    }

    static let inspectorLineLimit = 200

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

    static let reachesWidth: CGFloat = 64
    static let bytesWidth: CGFloat = 84
    static let refusedWidth: CGFloat = 64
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
    let select: (String) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(entries) { entry in
                        Button {
                            select(entry.host)
                        } label: {
                            row(entry)
                        }
                        .buttonStyle(NetworkRowStyle(isSelected: entry.host == selection))
                        .focusEffectDisabled()
                        .accessibilityAddTraits(entry.host == selection ? .isSelected : [])
                    }
                    if entries.isEmpty {
                        Text("No host matches")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink2)
                            .frame(maxWidth: .infinity, minHeight: DesignTokens.Layout.rowHeight)
                    }
                }
            }
            .workspaceHardScrollTop()
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Host")
                SpanWholenessChip(whole: whole)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("Reaches").frame(width: NetworkColumns.reachesWidth, alignment: .trailing)
            Text("↑ Out").frame(width: NetworkColumns.bytesWidth, alignment: .trailing)
            Text("↓ In").frame(width: NetworkColumns.bytesWidth, alignment: .trailing)
            Text("Refused").frame(width: NetworkColumns.refusedWidth, alignment: .trailing)
        }
        .font(.ravine(.caption, weight: .medium))
        .foregroundStyle(palette.ink3)
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: 26)
        .accessibilityAddTraits(.isHeader)
    }

    private func row(_ entry: NetworkHostTally.Entry) -> some View {
        let columns = NetworkColumns(entry, whole: whole)
        return HStack(spacing: 0) {
            Text(entry.host)
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(entry.host)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(columns.reaches)
                .foregroundStyle(palette.ink2)
                .frame(width: NetworkColumns.reachesWidth, alignment: .trailing)
            Text(columns.bytesOut)
                .foregroundStyle(palette.ink)
                .frame(width: NetworkColumns.bytesWidth, alignment: .trailing)
            Text(columns.bytesIn)
                .foregroundStyle(palette.ink)
                .frame(width: NetworkColumns.bytesWidth, alignment: .trailing)
            Text(columns.refused)
                .foregroundStyle(entry.refused > 0 ? palette.carmine : palette.ink3)
                .frame(width: NetworkColumns.refusedWidth, alignment: .trailing)
        }
        .font(.ravineMono(.small))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(entry.host): reached \(columns.reaches), sent \(columns.bytesOut), received \(columns.bytesIn), refused \(entry.refused == 0 ? "0" : columns.refused)")
    }
}

private struct NetworkRowStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        NetworkRowBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct NetworkRowBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    var body: some View {
        configuration.label
            .padding(.horizontal, WorkspaceMetrics.gutter)
            .frame(height: DesignTokens.Layout.rowHeight)
            .background(isSelected || configuration.isPressed ? palette.activeFill : (hovering ? palette.hover : .clear))
            .overlay { FocusRing(visible: isFocused, radius: Metrics.Radius.control).padding(3) }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// One host: its four totals, and its lines in the span, newest first.
private struct NetworkHostInspector: View {
    let store: RavineStore
    let computerId: UInt64
    let entry: NetworkHostTally.Entry
    let whole: SpanWholeness
    let onOpenBoundary: @MainActor () -> Void
    let onClose: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        let columns = NetworkColumns(entry, whole: whole)
        let pin = store.feed(computerId).verifyFailure
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(entry.host)
                    .font(.ravineMono(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                IconButton(symbol: "xmark", title: "Close", compact: true, action: onClose)
            }
            .padding(.horizontal, WorkspaceMetrics.gutter)
            .frame(height: WorkspaceMetrics.subBarHeight)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                        GridRow {
                            tile("Reaches", columns.reaches)
                            tile("Refused", columns.refused, alert: entry.refused > 0)
                        }
                        GridRow {
                            tile("↑ Out", columns.bytesOut)
                            tile("↓ In", columns.bytesIn)
                        }
                    }
                    HStack(spacing: 8) {
                        SpanWholenessChip(whole: whole)
                        Spacer(minLength: 0)
                        ActionButton(title: "Boundary", symbol: "network", role: .ghost, size: .compact, action: onOpenBoundary)
                    }
                    let totalLines = entry.lines.count
                    let recentLines = NetworkHostTally.recentLines(entry.lines)
                    SectionHeader("Recent lines")
                    if totalLines > NetworkHostTally.inspectorLineLimit {
                        Text(verbatim: "Showing newest \(NetworkHostTally.inspectorLineLimit) of \(totalLines)")
                            .font(.ravine(.caption))
                            .foregroundStyle(palette.ink3)
                    }
                    LazyVStack(alignment: .leading, spacing: 0) {
                        // Keyed by RecordLineID(scope: computer, seq: seq) via PresentedRecordLine so
                        // cross-computer fork receipts never collide on seq.
                        ForEach(recentLines) { presented in
                            lineRow(presented, tampered: LensVerifyMark.isTampered(presented.line, computer: computerId, pin: pin))
                        }
                    }
                }
                .padding(WorkspaceMetrics.gutter)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .workspaceHardScrollTop()
        }
        .background(palette.e2, ignoresSafeAreaEdges: [])
    }

    private func tile(_ title: String, _ value: String, alert: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.ravine(.caption, weight: .medium))
                .foregroundStyle(palette.ink3)
            Text(value)
                .font(.ravineMono(.title, weight: .medium))
                .foregroundStyle(alert ? palette.carmine : palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .machinedRecess()
        .accessibilityElement(children: .combine)
    }

    private func lineRow(_ presented: PresentedRecordLine, tampered: Bool) -> some View {
        let line = presented.line
        let refused = line.fields["denied"]?.boolValue == true
        return HStack(spacing: 8) {
            EpistemicRail(kind: presented.kind, alert: refused, tampered: tampered)
            Text(WorkspaceFormat.clock(line.time))
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink2)
            if refused {
                Text("refused")
                    .font(.ravine(.small, weight: .medium))
                    .foregroundStyle(palette.carmine)
            } else {
                Text(verbatim: "↑\(ByteText.of(line.fields["bytes_out"]?.uint64Value ?? 0)) ↓\(ByteText.of(line.fields["bytes_in"]?.uint64Value ?? 0))")
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(verbatim: "seq \(line.seq)")
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink3)
        }
        .frame(height: DesignTokens.Layout.rowHeight)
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
