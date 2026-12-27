import AppKit
import Observation
import RavineAppCore
import RavineClient

/// The model calls and tool calls the record holds for the span shown, under a heading for each
/// conversation, the one with the newest call first. Every name, status and number is a field of a line.
@MainActor @Observable
final class TrafficLens: WorkspaceLens {
    /// The line whose call another lens asked for.
    private var asked: RecordLineID?
    @ObservationIgnored private var calls: [TrafficConversation] = []
    @ObservationIgnored private var requests: [String: TrafficRequestEntry] = [:]
    @ObservationIgnored private var builds = LastValueCache<SpanLinesKey, [TrafficConversation]>()
    @ObservationIgnored private var pages = ListPages<PageKey>()
    /// The panels of the extensions, over the calls. With none to show, the strip hides itself.
    @ObservationIgnored private let panels: ExtensionStrip
    /// Whether the panels of the extensions stand over the calls: they fold the whole record as it is now.
    @ObservationIgnored private var showsPanels = false

    private struct PageKey: Equatable {
        let span: SpanLinesKey, whole: SpanWholeness, damage: RecordDamage, search: String, names: [String]
    }

    init(
        _ bridge: PresenterBridge,
        _ windowState: WindowState,
        _ computer: UInt64,
        _ filter: LensFilter,
        host: HostID? = nil
    ) {
        let resolvedHost = host ?? windowState.host
        panels = ExtensionStrip(bridge: bridge, window: windowState, computer: computer, host: resolvedHost)
        super.init(.traffic, bridge, windowState, computer, filter, host: resolvedHost)
    }

    override var head: NSView? { showsPanels ? panels : nil }

    /// Shows the call that holds `line`.
    func ask(for line: RecordLineID) { asked = line }

    override func forget() {
        super.forget()
        asked = nil
    }

    override func read() {
        guard let scene else { return }
        let whole = scene.whole, key = SpanLinesKey(bridge: bridge, computerId: computer, span: scene.span, on: host)
        calls = builds.value(for: key) { TrafficConversation.build(scene.span.receiptLines) }
        requests = Dictionary(calls.flatMap(\.requests).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if scene.span.isRead, let line = asked {
            asked = nil
            if let call = TrafficConversation.request(holding: line, in: calls) { (picked, reveals) = (RowID(call.id), true) }
        }
        rows = pages.page(for: PageKey(
            span: key, whole: whole, damage: scene.damage, search: filter.search, names: calls.map { bridge.recordName($0.computerScope, on: host) }
        )) {
            TrafficConversation.filter(calls, query: filter.search).flatMap { talk in
                let calls = talk.requests.map { Self.row($0, damaged: scene.damage.covers(anyOf: $0.restsOn)) }
                return [heading(talk, whole, damaged: calls.contains(where: \.row.damaged))] + calls
            }
        }
        count = requests.count
        showsPanels = scene.scope.isLive
        remarks = LensRemark.of(scene.span, bridge, windowState, computer, on: host, isCut: scene.span.isCut)
        blank = blank(
            whole.mayLackLines ? "The record held in memory has no traffic for this span." : LensEmptyText.traffic(filtered: false),
            filtered: LensEmptyText.traffic(filtered: true), isFiltered: !calls.isEmpty)
    }

    private func heading(_ call: TrafficConversation, _ whole: SpanWholeness, damaged: Bool) -> (id: RowID, row: RowContent) {
        let words = call.header(
            count: whole.count(call.requests.count, one: "request", many: "requests"),
            computer: bridge.recordName(call.computerScope, on: host))
        let lack = SpanWholenessBadge.of(whole).map { " · \($0.text)" } ?? ""
        return (RowID("conversation \(call.id)"), .section(call.isNamed ? "Conversation" : "Conversation —", detail: words.text + lack + (damaged ? " · damaged" : "")))
    }

    private static func row(_ call: TrafficRequestEntry, damaged: Bool) -> (id: RowID, row: RowContent) {
        var text: [RowContent.Run] = [.init(text: call.replyText, tone: call.repLine == nil ? .ink3 : .ink)]
        if let unread = call.unread { text.append(.init(text: " · \(unread)", tone: .carmine, medium: true)) }
        text.append(.init(text: " · \(call.toolCallsText)", tone: .ink3))
        let time = call.reqLine.map { WorkbenchFormat.clock(ns: $0.line.timeNs) }
        return (RowID(call.id), RowContent(
            damaged: damaged,
            cells: [
                .init(text: "request \(call.requestText)", width: 110, mono: false),
                .init(text: time ?? "—", width: 94, tone: time == nil ? .ink3 : .ink2),
            ],
            text: text, metrics: call.metric.isEmpty ? [] : [.init(text: call.metric)], spoken: call.spokenText))
    }

    override func moment(of id: RowID) -> SelectedRecordTimeSpan? {
        let call = id.value(as: String.self).flatMap { requests[$0] }
        return (call?.reqLine ?? call?.lines.first).map { moment(of: $0.line) }
    }

    // MARK: The call picked

    override func inspect(_ id: RowID) -> [InspectorBlock] {
        guard let call = id.value(as: String.self).flatMap({ requests[$0] }) else { return [] }
        func number(_ value: UInt64?) -> String { value.map(WorkbenchFormat.number) ?? "—" }
        func seq(_ line: RecordLine) -> InspectorBlock.Field {
            .init(name: "seq", value: "\(WorkbenchFormat.number(line.seq)) ↗", link: RowID(line.lineID))
        }
        func missing(_ words: String) -> InspectorBlock { .fields([.init(name: "line", value: words, tone: .ink2, mono: false)]) }

        var blocks: [InspectorBlock] = [.head("Request \(call.requestText)", detail: call.conversation)]
            + broken(call.restsOn) + [.section("Request side")]
        blocks.append(call.reqLine.map { asked in
            let f = asked.line.fields
            return .fields([
                seq(asked.line), .init(name: "provider", value: call.provider ?? f["provider"]?.stringValue ?? "—"),
                .init(name: "model", value: call.modelAsked.map(ShownText.escaped) ?? "—"),
                .init(name: "↑ out", value: f["bytes_out"]?.uint64Value.map(WorkbenchFormat.bytes) ?? "—"),
                .init(name: "time", value: RecorderModel.clock(ns: asked.line.timeNs)),
            ])
        } ?? missing("No request line in this span."))
        blocks.append(.section("Reply side"))
        blocks.append(call.repLine.map { reply in
            let f = reply.line.fields
            return .fields([
                seq(reply.line), .init(name: "status", value: call.status ?? "—"),
                .init(name: "model", value: call.modelAnswered.map(ShownText.escaped) ?? "—"),
                .init(name: "tokens in", value: number(call.tokensIn ?? f["tokens_in"]?.uint64Value)),
                .init(name: "tokens out", value: number(call.tokensOut ?? f["tokens_out"]?.uint64Value)),
                .init(name: "took", value: (f["ms"]?.uint64Value ?? f["duration_ms"]?.uint64Value).map(WorkbenchFormat.durationMs) ?? "—"),
            ])
        } ?? missing("No reply line in this span."))
        blocks.append(call.toolLines.isEmpty
            ? .fields([.init(name: "tool calls", value: "None.", tone: .ink2, mono: false)])
            : .rows("Tool calls", oldestFirst: call.toolLines.map(Self.link)))
        return blocks + ((call.reqLine ?? call.repLine ?? call.lines.last).map { stored($0.line) } ?? [])
    }

    private static func link(_ tool: PresentedRecordLine) -> InspectorBlock.Link {
        let f = tool.line.fields, side = f["side"]?.stringValue ?? "", name = ShownText.inRow(TrafficFactParser.tool(in: f) ?? "tool")
        let target = ShownText.inRow(f["command"]?.stringValue ?? f["path"]?.stringValue ?? "")
        let words: String = if let fact = f["fact"]?.stringValue {
            ModelFactWords.text(fact).text
        } else if side == "reply" || f["exit"] != nil {
            "\(name) · reply · exit \(f["exit"].map(WorkspaceRecordText.scalar) ?? "0")"
        } else {
            [name, side, target].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let took = side == "reply" ? f["ms"]?.uint64Value ?? f["duration_ms"]?.uint64Value : nil
        return .init(
            id: RowID(tool.id), lead: WorkbenchFormat.number(tool.id.seq), text: words,
            trail: took.map(WorkbenchFormat.durationMs) ?? WorkbenchFormat.clock(ns: tool.line.timeNs),
            tone: tool.kind != .opinion && WorkspaceRecordText.isAlert(tool.line) ? .carmine : .ink)
    }
}
