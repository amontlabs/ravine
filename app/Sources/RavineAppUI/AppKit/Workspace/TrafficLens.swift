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
    @ObservationIgnored private let panels: TrafficPanels
    /// Whether the panels of the extensions stand over the calls: they fold the whole record as it is now.
    @ObservationIgnored private var showsPanels = false

    private struct PageKey: Equatable { let span: SpanLinesKey, whole: SpanWholeness, search: String, names: [String] }

    init(_ store: RavineStore, _ computer: UInt64, _ filter: LensFilter) {
        panels = TrafficPanels(store, computer)
        super.init(.traffic, store, computer, filter)
    }

    override var head: NSView? { showsPanels && !panels.isEmpty ? panels : nil }
    override func follow() -> [Task<Void, Never>] { panels.follow() }

    /// Shows the call that holds `line`.
    func ask(for line: RecordLineID) { asked = line }

    override func forget() {
        super.forget()
        asked = nil
    }

    override func read() {
        guard let scene else { return }
        let whole = scene.whole, key = SpanLinesKey(store: store, computerId: computer, span: scene.span)
        calls = builds.value(for: key) { TrafficConversation.build(scene.span.receiptLines) }
        requests = Dictionary(calls.flatMap(\.requests).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if scene.span.isRead, let line = asked {
            asked = nil
            if let call = TrafficConversation.request(holding: line, in: calls) { (picked, reveals) = (RowID(call.id), true) }
        }
        rows = pages.page(for: PageKey(
            span: key, whole: whole, search: filter.search, names: calls.map { store.recordName($0.computerScope) }
        )) {
            TrafficConversation.filter(calls, query: filter.search).flatMap { [heading($0, whole)] + $0.requests.map(Self.row) }
        }
        count = requests.count
        showsPanels = scene.scope.isLive
        panels.read()
        remarks = LensRemark.of(scene.span, store, computer, isCut: scene.span.isCut)
        blank = blank(
            whole.mayLackLines ? "The record held in memory has no traffic for this span." : LensEmptyText.traffic(filtered: false),
            filtered: LensEmptyText.traffic(filtered: true), isFiltered: !calls.isEmpty)
    }

    private func heading(_ call: TrafficConversation, _ whole: SpanWholeness) -> (id: RowID, row: RowContent) {
        let words = call.header(
            count: whole.count(call.requests.count, one: "request", many: "requests"), computer: store.recordName(call.computerScope))
        let lack = SpanWholenessBadge.of(whole).map { " · \($0.text)" } ?? ""
        return (RowID("conversation \(call.id)"), .section(call.isNamed ? "Conversation" : "Conversation —", detail: words.text + lack))
    }

    private static func row(_ call: TrafficRequestEntry) -> (id: RowID, row: RowContent) {
        var text: [RowContent.Run] = [.init(text: call.replyText, tone: call.repLine == nil ? .ink3 : .ink)]
        if let unread = call.unread { text.append(.init(text: " · \(unread)", tone: .carmine, medium: true)) }
        text.append(.init(text: " · \(call.toolCallsText)", tone: .ink3))
        let time = call.reqLine.map { WorkbenchFormat.clock(ns: $0.line.timeNs) }
        return (RowID(call.id), RowContent(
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

        var blocks: [InspectorBlock] = [.head("Request \(call.requestText)", detail: call.conversation), .section("Request side")]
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
            trail: took.map(WorkbenchFormat.durationMs) ?? WorkbenchFormat.clock(ns: tool.line.timeNs))
    }
}

// MARK: - Panels of the extensions

/// The Traffic panels of the extensions on a computer, over its calls: what the engine folded from the
/// record, the same values `ravine panels show` prints. One read before shows at once; one read for the
/// first time says so in its place.
final class TrafficPanels: Pane {
    private(set) var isEmpty = true
    private let store: RavineStore
    private let computer: UInt64
    private let column = Stack.column(spacing: 12)
    private let inset = NSView()
    private lazy var scroll = PanelScroll(inset)
    private var keys: [PanelKey] = []

    init(_ store: RavineStore, _ computer: UInt64) {
        self.store = store
        self.computer = computer
        super.init(background: .e1)
        inset.pin(column, x: 14, y: 8)
        pin(scroll)
        scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        edgeLine(atTop: false)
        setGroup("ravine.workspace.panels", label: "Panels")
    }

    private var listed: [PanelKey] { ExtensionPanelsStrip.keys(store.trafficPanels.value, projection: store.projection, computer: computer) }

    /// Reads the list again when the extensions of the computer change, and folds each panel shown on.
    func follow() -> [Task<Void, Never>] {
        [
            followTask { [store, computer] in WorkspaceReload(id: store.projection?.extensions(of: computer), store: store) } _: { [store] asked in
                if asked.isLive { await store.loadTrafficPanels() }
            },
            followTask { [weak self, store] in WorkspaceReload(id: self?.listed ?? [], store: store) } _: { [store, computer] asked in
                if store.trafficPanels.value != nil { store.keepPanels(of: computer, Set(asked.id)) }
                for key in asked.id { store.panelShown(key) }
                if asked.isLive { for key in asked.id { await store.loadPanel(key) } }
                // Only a panel shown is folded again as the record grows.
                while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
                for key in asked.id { store.panelHidden(key) }
            },
        ]
    }

    func read() {
        keys = listed
        isEmpty = keys.isEmpty
        let titles = Dictionary(
            (store.trafficPanels.value?.panels ?? []).map { ("\($0.extension)/\($0.panel)", $0.title ?? $0.panel) }, uniquingKeysWith: { a, _ in a })
        let names = ExtensionPanelsStrip.names(store.extensionList.value)
        column.show(keys.flatMap { key -> [PanelBlock] in
            let state = store.panelViews[key], id = "\(key.extension)/\(key.panel)"
            let title = ShownText.inRow(state?.value?.title ?? titles[id] ?? key.panel), badge = names[key.extension] ?? key.extension
            var blocks = [PanelBlock("\(id) \(title) \(badge) \(state?.value.map(PanelFormat.notes) ?? []) \(state?.isLoading == true)") {
                let notes = state?.value.map(PanelFormat.notes)?.joined(separator: " · ") ?? ""
                let isReading = state?.value == nil && state?.error == nil && state?.unsupportedReason == nil
                return Stack.bar(
                    [OpticalLabel(title, size: Plex.Size.small, weight: .semibold), OpticalBadge(badge)],
                    [isReading ? Spinner(size: 10, .ink3) : OpticalLabel(notes, .amberText, face: .mono, size: 11)])
            }]
            if let view = state?.value {
                if let error = state?.error {
                    let why = "\(DesignCopy.Panels.stale) · \(store.readText(error))"
                    blocks.append(PanelBlock("\(id) stale \(why)") { [store] in
                        Stack.bar(
                            [OpticalLabel(why, .carmine, size: Plex.Size.small)],
                            [OpticalButton("Try again", compact: true) { Task { await store.loadPanel(key) } }])
                    })
                }
                blocks += Self.widgets(of: view, id)
            } else if let error = state?.error {
                blocks.append(.text("\(DesignCopy.Panels.notRead) · \(store.readText(error))", .carmine))
            } else {
                blocks.append(.text(state?.unsupportedReason ?? DesignCopy.Panels.loading, .ink3))
            }
            return blocks
        })
    }

    /// Every widget the engine folded, in its order. A panel that counted nothing says so once.
    private static func widgets(of view: PanelView, _ id: String) -> [PanelBlock] {
        guard !PanelWidgets.showsEmpty(view) else { return [.text(DesignCopy.Panels.empty, .ink3)] }
        return view.widgets.enumerated().map { at, widget in
            PanelBlock("\(id) \(at) \(widget.hashValue)") {
                switch widget {
                case .summary(let s): return summary(s.items)
                case .table(let t):
                    return grid(t.columns, t.rows, PanelMore.text(truncated: t.truncated, total: t.groups, shown: t.rows.count, capped: true))
                case .list(let l):
                    return grid(l.columns, l.rows, PanelMore.text(truncated: l.truncated, total: l.seen, shown: l.rows.count, capped: false))
                }
            }
        }
    }

    /// Each name and its value, on as many lines as they take: none is left out.
    private static func summary(_ items: [PanelSummaryWidget.Item]) -> NSView {
        let text = NSMutableAttributedString()
        func add(_ words: String, _ paint: Paint, _ font: NSFont) {
            // A line ends between two items, never inside one.
            let whole = words.replacingOccurrences(of: " ", with: "\u{A0}")
            text.append(NSAttributedString(string: whole, attributes: [.font: font, .foregroundColor: paint.color]))
        }
        for item in items {
            if text.length > 0 { text.append(NSAttributedString(string: "    ", attributes: [.font: Plex.sans(Plex.Size.small)])) }
            add("\(ShownText.inRow(item.label)) ", .ink3, Plex.sans(Plex.Size.small))
            add(PanelFormat.text(item.value), item.value == .null ? .ink3 : .ink, Plex.mono(12.5, .medium))
            if let left = PanelSummaryStrip.unpriced(item) { add(" \(left)", .ink3, Plex.mono(11)) }
        }
        let label = OpticalLabel("", lines: 0)
        label.attributedStringValue = text
        return label
    }

    /// The names of the columns, then a line for each row, numbers against the right.
    private static func grid(_ columns: [PanelColumn], _ rows: [[JSONValue]], _ more: String?) -> NSView {
        guard !rows.isEmpty else { return OpticalLabel(DesignCopy.Panels.empty, .ink3, size: Plex.Size.small) }
        let names = columns.map { OpticalLabel(ShownText.inRow($0.label), .ink3, size: Plex.Size.micro, weight: .medium) as NSView }
        let grid = NSGridView(views: [names] + rows.map { row in
            columns.indices.map { at in
                OpticalLabel(PanelFormat.text(at < row.count ? row[at] : .null), at == 0 ? .ink : .ink2, face: .mono, size: 12, cut: .byTruncatingMiddle)
            }
        })
        grid.columnSpacing = 12
        grid.rowSpacing = 6
        for at in columns.indices where rows.contains(where: { at < $0.count && PanelFormat.isNumber($0[at]) }) {
            grid.column(at: at).xPlacement = .trailing
        }
        for at in columns.indices { grid.column(at: at).cell(at: 0).contentView?.setContentHuggingPriority(.required, for: .horizontal) }
        guard let more else { return Stack.bar([grid]) }
        let mark = OpticalBadge(more)
        mark.toolTip = DesignCopy.Panels.moreWhy
        return Stack.column([Stack.bar([grid]), Stack.bar([mark])], spacing: 4)
    }
}
