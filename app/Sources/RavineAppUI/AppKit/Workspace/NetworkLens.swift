import AppKit
import Observation
import RavineAppCore
import RavineClient

/// The hosts the record says the computer reached or was refused in the span shown, the one reached most
/// first, and nothing else. What it may reach is the boundary's to say, in the dock.
@MainActor @Observable
final class NetworkLens: WorkspaceLens {
    @ObservationIgnored private var hosts: [String: NetworkHostTally.Entry] = [:]
    @ObservationIgnored private var tallies = LastValueCache<SpanLinesKey, [NetworkHostTally.Entry]>()
    @ObservationIgnored private var pages = ListPages<PageKey>()
    @ObservationIgnored private let columns = ListHead([
        ("reaches", NetworkColumns.reachesWidth), ("↑ out", NetworkColumns.bytesWidth), ("↓ in", NetworkColumns.bytesWidth),
        ("refused", NetworkColumns.refusedWidth),
    ])

    private struct PageKey: Equatable { let span: SpanLinesKey, whole: SpanWholeness, damage: RecordDamage, search: String }

    init(
        _ bridge: PresenterBridge,
        _ windowState: WindowState,
        _ computer: UInt64,
        _ filter: LensFilter,
        host: HostID? = nil
    ) {
        super.init(.network, bridge, windowState, computer, filter, host: host)
        columns.title.text = "Host"
    }

    override var head: NSView? { hosts.isEmpty ? nil : columns }

    override func read() {
        guard let scene else { return }
        let whole = scene.whole, key = SpanLinesKey(bridge: bridge, computerId: computer, span: scene.span, on: host)
        let all = tallies.value(for: key) { NetworkHostTally.of(scene.span.receiptLines) }
        hosts = Dictionary(all.map { ($0.host, $0) }, uniquingKeysWith: { first, _ in first })
        rows = pages.page(for: PageKey(span: key, whole: whole, damage: scene.damage, search: filter.search)) {
            NetworkHostTally.filter(all, query: filter.search).map { Self.row($0, whole, scene.damage) }
        }
        count = all.count
        columns.show(whole)
        remarks = LensRemark.of(scene.span, bridge, windowState, computer, on: host, isCut: scene.span.isCut)
        blank = blank(
            whole.mayLackLines ? nil : LensEmptyText.network(filtered: false), filtered: LensEmptyText.network(filtered: true),
            isFiltered: !all.isEmpty)
    }

    private static func row(
        _ entry: NetworkHostTally.Entry, _ whole: SpanWholeness, _ damage: RecordDamage
    ) -> (id: RowID, row: RowContent) {
        let said = NetworkColumns(entry, whole: whole)
        return (RowID(entry.host), RowContent(
            damaged: damage.covers(anyOf: entry.lines.map(\.lineID)),
            text: [.init(text: entry.host, mono: true)],
            metrics: [
                .init(text: said.reaches, tone: .ink2, width: NetworkColumns.reachesWidth),
                .init(text: said.bytesOut, width: NetworkColumns.bytesWidth), .init(text: said.bytesIn, width: NetworkColumns.bytesWidth),
                .init(text: said.refused, tone: entry.refused > 0 ? .carmine : .ink3, width: NetworkColumns.refusedWidth),
            ],
            spoken: "\(entry.host): reached \(said.reaches), sent \(said.bytesOut), received \(said.bytesIn), "
                + "refused \(entry.refused == 0 ? "0" : said.refused)"))
    }

    override func moment(of id: RowID) -> SelectedRecordTimeSpan? {
        id.value(as: String.self).flatMap { hosts[$0]?.lines.last }.map(moment(of:))
    }

    override func inspect(_ id: RowID) -> [InspectorBlock] {
        guard let entry = id.value(as: String.self).flatMap({ hosts[$0] }) else { return [] }
        let whole = scene?.whole ?? SpanWholeness(), said = NetworkColumns(entry, whole: whole)
        let connections = whole.prefix(false) + WorkbenchFormat.number(entry.reaches + entry.refused + entry.failed)
        let totals: [InspectorBlock] = [
            .head(entry.host),
            .fields([
                .init(name: "Reaches", value: said.reaches),
                .init(name: "Refused", value: entry.refused == 0 ? "0" : said.refused, tone: entry.refused > 0 ? .carmine : .ink),
                .init(name: "↑ out", value: said.bytesOut), .init(name: "↓ in", value: said.bytesIn),
                .init(name: "Connections", value: connections),
            ]),
        ]
        return totals + broken(entry.lines.map(\.lineID)) + Self.lacking(whole) + [
            .rows("Actions", oldestFirst: [Self.act("Boundary", .boundary(host: entry.host))]),
            .rows("Lines", oldestFirst: entry.lines.map { line in
                let moved = line.fields["bytes_out"] != nil || line.fields["bytes_in"] != nil
                let out = line.fields["bytes_out"]?.uint64Value ?? 0, back = line.fields["bytes_in"]?.uint64Value ?? 0
                return .init(
                    id: RowID(line.lineID), lead: WorkbenchFormat.number(line.seq), text: NetworkHostTally.word(line),
                    trail: line.hostOutcome == .refused || !moved
                        ? WorkbenchFormat.clock(ns: line.timeNs) : "↑ \(WorkbenchFormat.bytes(out)) ↓ \(WorkbenchFormat.bytes(back))")
            }),
        ]
    }
}
