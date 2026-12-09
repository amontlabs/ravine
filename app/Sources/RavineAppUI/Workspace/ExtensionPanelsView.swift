import RavineAppCore
import RavineClient
import SwiftUI

/// The Traffic panels of the extensions enabled on a computer, above its calls: what the engine
/// folded from the computer's record, the same values `ravine panels show` prints. A panel read
/// before shows at once and is folded again as the record grows; one still being read keeps its
/// place with bars where its values go. Matches `panelsHTML` in `design/workbench/index.html`.
struct ExtensionPanelsStrip: View {
    let store: RavineStore
    let computerId: UInt64

    @Environment(\.palette) private var palette

    /// The Traffic panels of the extensions whose rules are on this computer, as the engine
    /// lists them; a refused panel is never listed for a screen.
    static func keys(_ list: PanelList?, projection: RavineProjection?, computer: UInt64) -> [PanelKey] {
        let enabled = Set((projection?.extensions(of: computer) ?? []).filter(\.enabled).map(\.id))
        return (list?.panels ?? []).filter { $0.where == .traffic && enabled.contains($0.extension) }
            .map { PanelKey(computer: computer, extension: $0.extension, panel: $0.panel) }
    }

    var body: some View {
        let list = store.trafficPanels.value
        let keys = Self.keys(list, projection: store.projection, computer: computerId)
        let titles = Dictionary((list?.panels ?? []).map { ("\($0.extension)/\($0.panel)", $0.title ?? $0.panel) }, uniquingKeysWith: { a, _ in a })
        Group {
            if !keys.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(keys, id: \.self) { key in
                            ExtensionPanelView(
                                store: store, key: key, title: titles["\(key.extension)/\(key.panel)"] ?? key.panel)
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 24)
                    .padding(.vertical, 8)
                }
                .frame(maxHeight: 260)
                .fixedSize(horizontal: false, vertical: true)
                .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
            }
        }
        // The list read before shows at once; it is read again when the extensions held change.
        .task(id: store.projection?.extensions(of: computerId)) {
            guard store.connectionState.isLive else { return }
            await store.loadTrafficPanels()
        }
    }
}

/// One panel: its title and notes, then each widget. While it is first read, its place holds
/// bars; a panel not read says so in its place.
struct ExtensionPanelView: View {
    let store: RavineStore
    let key: PanelKey
    let title: String

    @Environment(\.palette) private var palette

    var body: some View {
        let state = store.panelViews[key]
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(state?.value?.title ?? title)
                    .font(.ravine(.small, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                Text(verbatim: key.extension)
                    .font(RavineFonts.monoFont(size: 9.5, weight: .medium))
                    .textCase(.uppercase)
                    .tracking(0.6)
                    .foregroundStyle(palette.ink3)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2.5)
                    .overlay {
                        RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                            .strokeBorder(palette.line2, lineWidth: 1)
                    }
                    .fixedSize()
                Spacer(minLength: 8)
                if let view = state?.value {
                    let notes = PanelFormat.notes(view)
                    if !notes.isEmpty {
                        Text(notes.joined(separator: " · "))
                            .font(RavineFonts.monoFont(size: 11))
                            .foregroundStyle(palette.amberText)
                            .lineLimit(1)
                    }
                } else if state?.isLoading == true || state == nil {
                    BusySpinner(size: 10, color: palette.ink3)
                }
            }
            if let view = state?.value {
                PanelWidgets(view: view)
            } else if let error = state?.error {
                Text("\(DesignCopy.Panels.notRead) · \(error.userMessage)")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.carmine)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let reason = state?.unsupportedReason {
                Text(reason)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 18) { ForEach(0..<4, id: \.self) { _ in SkeletonBar(width: 110) } }
                    SkeletonBar(width: 320)
                    SkeletonBar(width: 280)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(DesignCopy.Panels.loading)
            }
        }
        .task(id: key) {
            guard store.connectionState.isLive else { return }
            await store.loadPanel(key)
        }
    }
}

/// Every widget of a panel the engine folded, in its order: a summary as one strip of labelled
/// values, a table or a list as a compact grid.
struct PanelWidgets: View {
    let view: PanelView

    @Environment(\.palette) private var palette

    var body: some View {
        if view.counted == 0 && view.widgets.allSatisfy(Self.isEmpty) {
            Text(DesignCopy.Panels.empty)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(view.widgets.enumerated()), id: \.offset) { _, widget in
                    switch widget {
                    case .summary(let s): PanelSummaryStrip(widget: s)
                    case .table(let t): PanelGrid(columns: t.columns, rows: t.rows, hidden: t.truncated ? t.groups - UInt64(t.rows.count) : 0)
                    case .list(let l): PanelGrid(columns: l.columns, rows: l.rows, hidden: l.truncated ? l.seen - UInt64(l.rows.count) : 0)
                    }
                }
            }
        }
    }

    /// A table or list with no rows; a summary is never empty.
    static func isEmpty(_ widget: PanelWidget) -> Bool {
        switch widget {
        case .summary: false
        case .table(let t): t.rows.isEmpty
        case .list(let l): l.rows.isEmpty
        }
    }
}

/// A summary: each label and its value on one wrapping line, `—` for null.
struct PanelSummaryStrip: View {
    let widget: PanelSummaryWidget

    @Environment(\.palette) private var palette

    var body: some View {
        FlowLayout(spacing: 18) {
            ForEach(Array(widget.items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.label)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                    Text(verbatim: PanelFormat.text(item.value))
                        .font(RavineFonts.monoFont(size: 12.5, weight: .medium))
                        .foregroundStyle(item.value == .null ? palette.ink3 : palette.ink)
                        .lineLimit(1)
                }
                .fixedSize()
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// A table or a list: column headers, then one line per row, numbers on the right. A table with
/// more groups than shown says how many are left out.
struct PanelGrid: View {
    let columns: [PanelColumn]
    let rows: [[JSONValue]]
    /// How many rows the engine left out.
    let hidden: UInt64

    @Environment(\.palette) private var palette

    var body: some View {
        let numeric = columns.indices.map { i in rows.contains { i < $0.count && PanelFormat.isNumber($0[i]) } }
        VStack(alignment: .leading, spacing: 4) {
            if rows.isEmpty {
                Text(DesignCopy.Panels.empty)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 0) {
                    GridRow {
                        ForEach(Array(columns.enumerated()), id: \.offset) { i, column in
                            Text(column.label)
                                .font(RavineFonts.font(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.ink3)
                                .lineLimit(1)
                                .gridColumnAlignment(numeric[i] ? .trailing : .leading)
                        }
                    }
                    .padding(.bottom, 3)
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(columns.indices, id: \.self) { i in
                                let value = i < row.count ? row[i] : .null
                                Text(verbatim: PanelFormat.text(value))
                                    .font(RavineFonts.monoFont(size: 12))
                                    .foregroundStyle(i == 0 ? palette.ink : palette.ink2)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 240, alignment: numeric[i] ? .trailing : .leading)
                            }
                        }
                        .frame(height: 22)
                    }
                }
                .textSelection(.enabled)
            }
            if hidden > 0 {
                Text(verbatim: "+\(hidden) \(DesignCopy.Panels.more)")
                    .font(RavineFonts.monoFont(size: 10, weight: .semibold))
                    .foregroundStyle(palette.ink3)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2.5)
                    .overlay {
                        RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                            .strokeBorder(palette.line2, lineWidth: 1)
                    }
                    .fixedSize()
                    .help(DesignCopy.Panels.moreWhy)
            }
        }
    }
}
