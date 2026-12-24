import AppKit
import RavineAppCore
import RavineClient

/// The Traffic panels of the extensions enabled on a computer, above its calls: what the engine folded
/// from the computer's record, the same values `ravine panels show` prints. A panel read before shows at
/// once and is folded again as the record grows. With no panel to show, the strip takes no room.
final class ExtensionStrip: FollowingPane {
    private let store: RavineStore
    private let computer: UInt64
    private let cards = Stack.column(spacing: 12)
    /// The panels the engine folds again as the record grows: only those on screen.
    private var folded: Set<PanelKey> = []

    init(store: RavineStore, computer: UInt64) {
        self.store = store
        self.computer = computer
        super.init(background: .e1)
        let box = Pane()
        box.pin(cards, x: 14, y: 8)
        pin(OpticalScroll(box, cap: 260))
        edgeLine(.bottom)
        setGroup("ravine.workspace.panels", label: "Panels")
    }

    isolated deinit { fold([]) }

    /// The Traffic panels of the extensions whose rules are on this computer, as the engine lists them.
    var keys: [PanelKey] { ExtensionStrip.keys(store.trafficPanels.value, projection: store.projection, computer: computer) }

    override func update() {
        let listed = store.trafficPanels.value?.panels ?? [], names = ExtensionStrip.names(store.extensionList.value), keys = keys
        isHidden = keys.isEmpty
        cards.show(keys.map { [store] key in
            let title = listed.first { $0.extension == key.extension && $0.panel == key.panel }?.title ?? key.panel
            // The name of the extension that brings it, or its id when the list does not name it.
            let badge = names[key.extension] ?? key.extension, blocks = Self.blocks(
                store.panelViews[key], title: title, badge: badge, readText: store.readText
            ) { Task { await store.loadPanel(key) } }
            return .group("\(key.extension)/\(key.panel)", blocks, x: 0, y: 0)
        })
        // What it says takes more or less room of the rows under it.
        superview?.needsLayout = true
    }

    override func mounted(_ isMounted: Bool) { if !isMounted { fold([]) } }

    private func fold(_ keys: Set<PanelKey>) {
        for key in keys.subtracting(folded) { store.panelShown(key) }
        for key in folded.subtracting(keys) { store.panelHidden(key) }
        folded = keys
    }

    override func follow() -> [Task<Void, Never>] {
        struct Reads: Equatable {
            let keys: [PanelKey]
            let reload: WorkspaceReload<String>
        }
        return [
            // The list is read again when the extensions held change, and on every connection, state read
            // again or history changed.
            followTask { [store, computer] in WorkspaceReload(id: store.projection?.extensions(of: computer), store: store) } _: { [store] asked in
                if asked.isLive { await store.loadTrafficPanels() }
            },
            followValue { [weak self] in self.map { Reads(keys: $0.keys, reload: WorkspaceReload(id: "panels", store: $0.store)) } } _: {
                [weak self] before, reads in
                guard let self, let reads else { return }
                // A panel no longer listed, or of an extension no longer enabled here, is let go.
                if store.trafficPanels.value != nil { store.keepPanels(of: computer, Set(reads.keys)) }
                fold(Set(reads.keys))
                guard store.connectionState.isLive else { return }
                let again = before??.reload != reads.reload, known = Set(before??.keys ?? [])
                for key in reads.keys where again || !known.contains(key) { Task { [store] in await store.loadPanel(key) } }
            },
        ]
    }

    // MARK: One panel

    /// Its title and notes, then each widget. While it is first read its place holds bars, and a panel not
    /// read says so in its place.
    static func blocks(
        _ state: LoadState<PanelView>?, title: String, badge: String, readText: (RavineError) -> String, again: @escaping @MainActor () -> Void
    ) -> [PanelBlock] {
        let view = state?.value, notes = view.map(PanelFormat.notes) ?? [], isReading = view == nil && (state == nil || state?.isLoading == true)
        let head = [
            PanelBlock.text(ShownText.inRow(view?.title ?? title), .ink, weight: .semibold, lines: 1),
            PanelBlock("badge.\(badge)") { OpticalBadge(badge.uppercased()) }, .gap,
        ] + (notes.isEmpty ? [] : [.text(notes.joined(separator: " · "), .amberText, size: Plex.Size.micro, face: .mono, lines: 1)])
            + (isReading ? [PanelBlock("spinner") { Spinner(size: 10, .ink3) }] : [])
        func unread(_ text: String, _ paint: Paint) -> PanelBlock {
            .row("unread", [.text(text, paint, lines: 2), .button(DesignCopy.Extensions.readAgain) { again() }])
        }
        var blocks = [PanelBlock.row("head", head)]
        if let view {
            // What was read before stays in place while reading it again failed.
            if let error = state?.error { blocks.append(unread("\(DesignCopy.Panels.stale) · \(readText(error))", .ink3)) }
            blocks += widgets(view)
        } else if let error = state?.error {
            blocks.append(unread("\(DesignCopy.Panels.notRead) · \(readText(error))", .carmine))
        } else if let reason = state?.unsupportedReason {
            blocks.append(.text(reason, .ink3))
        } else {
            blocks.append(.reading(DesignCopy.Panels.loading, widths: [440, 320, 280]))
        }
        return blocks
    }

    /// Every widget the engine folded, in its order: a summary as one line of labelled values that
    /// wraps, a table or a list as a grid.
    private static func widgets(_ view: PanelView) -> [PanelBlock] {
        // A panel with no calls counted says so once, never rows of zeros over an empty line per table.
        guard !ExtensionStrip.showsEmpty(view) else { return [.text(DesignCopy.Panels.empty, .ink3)] }
        return view.widgets.enumerated().flatMap { index, widget -> [PanelBlock] in
            switch widget {
            case .summary(let summary): return [PanelBlock("summary.\(index).\(summary.hashValue)") { said(summary.items) }]
            case .table(let table):
                let more = PanelMore.text(truncated: table.truncated, total: table.groups, shown: table.rows.count, capped: true)
                return grid("table.\(index).\(table.hashValue)", table.columns, table.rows, more: more)
            case .list(let list):
                let more = PanelMore.text(truncated: list.truncated, total: list.seen, shown: list.rows.count, capped: false)
                return grid("list.\(index).\(list.hashValue)", list.columns, list.rows, more: more)
            }
        }
    }

    /// Each name and its value, on as many lines as they take: none is left out.
    private static func said(_ items: [PanelSummaryWidget.Item]) -> NSView {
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
            if let left = ExtensionStrip.unpriced(item) { add(" \(left)", .ink3, Plex.mono(11)) }
        }
        let label = OpticalLabel(lines: 0)
        label.attributedStringValue = text
        return label
    }

    /// Column titles, then one line for each row, numbers on the right, and how many rows were left out.
    private static func grid(_ id: String, _ columns: [PanelColumn], _ rows: [[JSONValue]], more: String?) -> [PanelBlock] {
        guard !rows.isEmpty else { return [.text(DesignCopy.Panels.empty, .ink3)] }
        let table = PanelBlock(id) {
            let titles = columns.map { OpticalLabel(ShownText.inRow($0.label), .ink3, size: Plex.Size.micro, weight: .medium).holding() }
            let grid = NSGridView(views: [titles] + rows.map { row in
                columns.indices.map { index -> NSView in
                    let label = OpticalLabel(
                        PanelFormat.text(index < row.count ? row[index] : .null), index == 0 ? .ink : .ink2, face: .mono,
                        size: Plex.Size.small, cut: .byTruncatingMiddle).selectable()
                    label.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
                    return label
                }
            })
            (grid.columnSpacing, grid.rowSpacing, grid.rowAlignment) = (12, 4, .firstBaseline)
            for index in columns.indices where rows.contains(where: { index < $0.count && PanelFormat.isNumber($0[index]) }) {
                grid.column(at: index).xPlacement = .trailing
            }
            return Stack.bar([grid])
        }
        let left = more.map { text in PanelBlock("more.\(text)") { Stack.bar([OpticalBadge(text, tip: DesignCopy.Panels.moreWhy)]) } }
        return [table] + (left.map { [$0] } ?? [])
    }
}

// MARK: - What a panel shows

extension ExtensionStrip {
    /// The Traffic panels of the extensions whose rules are on this computer, as the engine
    /// lists them; a refused panel is never listed for a screen.
    static func keys(_ list: PanelList?, projection: RavineProjection?, computer: UInt64) -> [PanelKey] {
        let enabled = Set((projection?.extensions(of: computer) ?? []).filter(\.enabled).map(\.id))
        return (list?.panels ?? []).filter { $0.where == .traffic && enabled.contains($0.extension) }
            .map { PanelKey(computer: computer, extension: $0.extension, panel: $0.panel) }
    }

    /// Each extension's name as the engine lists it, by id: what a panel's badge says.
    static func names(_ list: ExtensionList?) -> [String: String] {
        Dictionary((list?.extensions ?? []).map { ($0.id, $0.name ?? $0.id) }, uniquingKeysWith: { a, _ in a })
    }

    /// A panel with no calls counted and nothing in it shows one `No calls yet`, as the workbench
    /// does, never rows of zeros over an empty line per table.
    static func showsEmpty(_ view: PanelView) -> Bool {
        view.counted == 0 && view.widgets.allSatisfy(isEmpty)
    }

    /// A table or list with no rows; a summary whose every value is zero or null.
    static func isEmpty(_ widget: PanelWidget) -> Bool {
        switch widget {
        case .summary(let s): s.items.allSatisfy { isZero($0.value) }
        case .table(let t): t.rows.isEmpty
        case .list(let l): l.rows.isEmpty
        }
    }

    private static func isZero(_ value: JSONValue) -> Bool {
        switch value {
        case .null: true
        case .int(let n): n == 0
        case .uint(let n): n == 0
        case .double(let d): d == 0
        case .bool, .string, .array, .object: false
        }
    }

    /// `(2 not priced)`: a sum priced from a table, with how many rows found no price, as
    /// `ravine panels show` writes it. Nil when every row was priced.
    static func unpriced(_ item: PanelSummaryWidget.Item) -> String? {
        guard let n = item.unpriced, n > 0 else { return nil }
        return "(\(n) \(DesignCopy.Panels.notPriced))"
    }
}
