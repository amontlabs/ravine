import AppKit
import RavineAppCore
import RavineClient

/// The Traffic panels of the extensions enabled on a computer, above its calls: what the engine folded
/// from the computer's record, the same values `ravine panels show` prints. A panel read before shows at
/// once and is folded again as the record grows. With no panel to show, the strip takes no room.
final class ExtensionStrip: FollowingPane {
    private struct Shown: Identifiable {
        let id: PanelKey
        let title: String
        /// The name of the extension that brings it, or its id when the list does not name it.
        let badge: String
    }

    private let store: RavineStore
    private let computer: UInt64
    private let cards = Stack.column(spacing: 12)
    /// The panels the engine folds again as the record grows: only those on screen.
    private var folded: Set<PanelKey> = []

    init(store: RavineStore, computer: UInt64) {
        self.store = store
        self.computer = computer
        super.init()
        let box = Pane()
        box.pin(cards, x: 14, y: 8)
        let scroll = PanelScroll(box)
        scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        pin(scroll)
        edgeLine(atTop: false)
    }

    /// The Traffic panels of the extensions whose rules are on this computer, as the engine lists them.
    var keys: [PanelKey] { ExtensionPanelsStrip.keys(store.trafficPanels.value, projection: store.projection, computer: computer) }

    override func update() {
        let listed = store.trafficPanels.value?.panels ?? [], names = ExtensionPanelsStrip.names(store.extensionList.value)
        let shown = keys.map { key in
            Shown(
                id: key, title: listed.first { $0.extension == key.extension && $0.panel == key.panel }?.title ?? key.panel,
                badge: names[key.extension] ?? key.extension)
        }
        isHidden = shown.isEmpty
        cards.sync(shown, make: { _ in ExtensionPanelCard() }, update: { [store] card, panel in
            card.show(store.panelViews[panel.id], title: panel.title, badge: panel.badge, readText: store.readText) {
                Task { await store.loadPanel(panel.id) }
            }
        })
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
            followShell { [store, computer] in WorkspaceReload(id: store.projection?.extensions(of: computer), store: store) } _: { [store] _, _ in
                guard store.connectionState.isLive else { return }
                Task { await store.loadTrafficPanels() }
            },
            followShell { [weak self] in self.map { Reads(keys: $0.keys, reload: WorkspaceReload(id: "panels", store: $0.store)) } } _: {
                [weak self] before, reads in
                guard let self, let reads else { return }
                // A panel no longer listed, or of an extension no longer enabled here, is let go.
                if self.store.trafficPanels.value != nil { self.store.keepPanels(of: self.computer, Set(reads.keys)) }
                self.fold(Set(reads.keys))
                guard self.store.connectionState.isLive else { return }
                let again = before??.reload != reads.reload, known = Set(before??.keys ?? [])
                for key in reads.keys where again || !known.contains(key) { Task { await self.store.loadPanel(key) } }
            },
        ]
    }
}

/// One panel: its title and notes, then each widget. While it is first read its place holds bars, and a
/// panel not read says so in its place.
final class ExtensionPanelCard: Pane {
    private let body = Stack.column(spacing: 8)

    init() {
        super.init()
        pin(body)
    }

    func show(
        _ state: LoadState<PanelView>?, title: String, badge: String, readText: (RavineError) -> String, again: @escaping @MainActor () -> Void
    ) {
        let view = state?.value, notes = view.map(PanelFormat.notes) ?? [], isReading = view == nil && (state == nil || state?.isLoading == true)
        let name = ShownText.inRow(view?.title ?? title)
        var blocks = [PanelBlock("head.\(name).\(badge).\(notes).\(isReading)") {
            let from = OpticalBadge(badge.uppercased())
            let said = notes.isEmpty ? nil : OpticalLabel(notes.joined(separator: " · "), .amberText, face: .mono, size: Plex.Size.micro)
            let parts: [NSView?] = [
                OpticalLabel(name, size: Plex.Size.small, weight: .semibold), from, panelGap(), said, isReading ? Spinner(size: 10, .ink3) : nil,
            ]
            return Stack.row(parts.compactMap { $0 })
        }]
        func unread(_ text: String, _ paint: Paint) -> PanelBlock {
            PanelBlock("unread.\(text)") {
                let said = OpticalLabel(text, paint, size: Plex.Size.small, lines: 2)
                said.setContentHuggingPriority(.init(200), for: .horizontal)
                return Stack.row([said, OpticalButton(DesignCopy.Extensions.readAgain, compact: true, onPress: again)])
            }
        }
        if let view {
            // What was read before stays in place while reading it again failed.
            if let error = state?.error { blocks.append(unread("\(DesignCopy.Panels.stale) · \(readText(error))", .ink3)) }
            blocks += Self.widgets(view)
        } else if let error = state?.error {
            blocks.append(unread("\(DesignCopy.Panels.notRead) · \(readText(error))", .carmine))
        } else if let reason = state?.unsupportedReason {
            blocks.append(.text(reason, .ink3))
        } else {
            blocks.append(.reading(DesignCopy.Panels.loading, widths: [440, 320, 280]))
        }
        body.show(blocks)
    }

    /// Every widget the engine folded, in its order: a summary as one line of labelled values that
    /// wraps, a table or a list as a grid.
    private static func widgets(_ view: PanelView) -> [PanelBlock] {
        // A panel with no calls counted says so once, never rows of zeros over an empty line per table.
        guard !PanelWidgets.showsEmpty(view) else { return [.text(DesignCopy.Panels.empty, .ink3)] }
        return view.widgets.enumerated().flatMap { index, widget -> [PanelBlock] in
            switch widget {
            case .summary(let summary):
                return [PanelBlock("summary.\(index).\(summary.hashValue)") {
                    let line = NSMutableAttributedString()
                    for item in summary.items {
                        let unpriced = PanelSummaryStrip.unpriced(item).map { " \($0)" } ?? ""
                        line.append(NSAttributedString(string: "\(ShownText.inRow(item.label)) ", attributes: [
                            .font: Plex.sans(Plex.Size.small), .foregroundColor: Paint.ink3.color,
                        ]))
                        line.append(NSAttributedString(string: "\(PanelFormat.text(item.value))\(unpriced)     ", attributes: [
                            .font: Plex.mono(Plex.Size.small, .medium), .foregroundColor: (item.value == .null ? Paint.ink3 : .ink).color,
                        ]))
                    }
                    let label = OpticalLabel(lines: 0)
                    label.attributedStringValue = line
                    return label
                }]
            case .table(let table):
                let more = PanelMore.text(truncated: table.truncated, total: table.groups, shown: table.rows.count, capped: true)
                return grid("table.\(index).\(table.hashValue)", table.columns, table.rows, more: more)
            case .list(let list):
                let more = PanelMore.text(truncated: list.truncated, total: list.seen, shown: list.rows.count, capped: false)
                return grid("list.\(index).\(list.hashValue)", list.columns, list.rows, more: more)
            }
        }
    }

    /// Column titles, then one line for each row, numbers on the right, and how many rows were left out.
    private static func grid(_ id: String, _ columns: [PanelColumn], _ rows: [[JSONValue]], more: String?) -> [PanelBlock] {
        guard !rows.isEmpty else { return [.text(DesignCopy.Panels.empty, .ink3)] }
        let table = PanelBlock(id) {
            let titles = columns.map { OpticalLabel(ShownText.inRow($0.label), .ink3, size: Plex.Size.micro, weight: .medium) }
            let cells = rows.map { row in
                columns.indices.map { index -> NSView in
                    let label = OpticalLabel(
                        PanelFormat.text(index < row.count ? row[index] : .null), index == 0 ? .ink : .ink2, face: .mono,
                        size: Plex.Size.small, cut: .byTruncatingMiddle)
                    label.isSelectable = true
                    label.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
                    return label
                }
            }
            let grid = NSGridView(views: [titles] + cells)
            (grid.columnSpacing, grid.rowSpacing, grid.rowAlignment) = (12, 4, .firstBaseline)
            for index in columns.indices where rows.contains(where: { index < $0.count && PanelFormat.isNumber($0[index]) }) {
                grid.column(at: index).xPlacement = .trailing
            }
            return Stack.row([grid, panelGap()])
        }
        let left = more.map { text in
            PanelBlock("more.\(text)") {
                let badge = OpticalBadge(text)
                badge.toolTip = DesignCopy.Panels.moreWhy
                return Stack.row([badge, panelGap()])
            }
        }
        return [table] + (left.map { [$0] } ?? [])
    }
}
