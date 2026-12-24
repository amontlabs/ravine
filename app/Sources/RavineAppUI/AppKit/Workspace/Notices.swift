import AppKit
import RavineAppCore
import RavineClient

// What the workspace says around the rows of a lens: what may be missing from them, over them, and why
// there are none, in their place.

/// Something the person can do about what is said.
struct LensAct {
    let title: String
    var isBusy = false
    let run: @MainActor () -> Void

    init(_ title: String, isBusy: Bool = false, _ run: @escaping @MainActor () -> Void) {
        self.title = title
        self.isBusy = isBusy
        self.run = run
    }
}

/// One line over the rows of a lens, with at most one thing to do about it.
struct LensRemark: Identifiable {
    enum Mark { case busy, symbol(String, Paint), rail(EpistemicKind) }

    let id: String
    let mark: Mark
    var tag: String?
    /// What comes before the text, in medium.
    var lead = ""
    let text: String
    var wash = Paint.e1
    var act: LensAct?

    /// What may be missing from `span`, the worst first. A record read for the first time says so by its
    /// totals alone.
    @MainActor
    static func of(
        _ span: WorkspaceSpan, _ store: RavineStore, _ computer: UInt64, isCut: Bool, unreadable: LensAct? = nil
    ) -> [LensRemark] {
        var remarks: [LensRemark] = []
        if let error = span.staleError {
            let retry = LensAct("Try again", isBusy: span.state?.isLoading == true) {
                Task { await store.loadRecords(computer: computer, full: true) }
            }
            remarks.append(LensRemark(
                id: "stale", mark: .symbol("exclamationmark.triangle", .carmine), lead: "Lines from the last read.",
                text: store.readText(error), wash: .carmineWash, act: span.isConnected ? retry : nil))
        }
        if let count = span.unreadable.count as Int?, count > 0 {
            remarks.append(LensRemark(
                id: "unreadable", mark: .rail(.unreadable), tag: DesignCopy.EpistemicBadge.unreadable,
                text: count == 1 ? "\(PresentedUnreadableLine.title)." : "\(count) lines this app cannot read.", act: unreadable))
        }
        if span.gapCount > 0 {
            remarks.append(LensRemark(
                id: "gap", mark: .rail(.gap), tag: DesignCopy.EpistemicBadge.gap,
                text: "Ravine missed part of this span, so this list may be incomplete.", wash: .amberWash))
        }
        if let above = span.notRead, let error = store.recordsByComputer[above]?.error {
            remarks.append(LensRemark(
                id: "above", mark: .symbol("exclamationmark.triangle", .carmine),
                text: "The lines of \(store.recordName(.computer(above))) are not read. \(store.readText(error))", wash: .carmineWash))
        }
        if isCut {
            remarks.append(LensRemark(
                id: "cut", mark: .symbol("scissors", .ink3),
                text: "Older lines are past what the app holds: \(RecordLog.limitText)."))
        }
        return remarks
    }

    /// How far the lines on disk past those held were read. Nil when all of them are here.
    @MainActor
    static func of(_ disk: RecordDiskBrowser, _ store: RavineStore, isConnected: Bool) -> LensRemark? {
        func older(_ title: String) -> LensAct? {
            disk.canLoadMore && isConnected ? LensAct(title) { disk.loadOlder(using: store) } : nil
        }
        if disk.isSearchingDisk { return LensRemark(id: "disk.busy", mark: .busy, text: "Searching full record on disk…") }
        if disk.isLoadingOlder { return LensRemark(id: "disk.busy", mark: .busy, text: "Loading older lines from disk…") }
        if let error = disk.error {
            return LensRemark(id: "disk.error", mark: .symbol("exclamationmark.triangle", .carmine), text: error, act: older("Try again"))
        }
        if disk.atCap {
            let count = WorkbenchFormat.number(disk.extraLines.count + disk.extraUnreadable.count)
            return LensRemark(
                id: "disk", mark: .symbol("internaldrive", .ink3),
                text: "Showing \(count) older lines from disk. Narrow the search or kind filter to load more.")
        }
        guard disk.canLoadMore else { return nil }
        let isSearch = disk.context?.search.isEmpty == false
        return LensRemark(
            id: "disk", mark: .symbol("internaldrive", .ink3),
            text: isSearch ? "More matching lines exist earlier on disk." : "Older lines stay on disk. Scroll down or load them here.",
            act: older("Load older"))
    }
}

/// A `LensRemark` as it is drawn. Its mark and its tag stay, and its words and its button follow it.
final class RemarkRow: Pane {
    static let height = DesignTokens.Layout.rowHeight + 4

    let text = OpticalLabel("", .ink2, size: Plex.Size.small)
    let act = OpticalButton(" ", compact: true)
    private let lead = OpticalLabel("", size: Plex.Size.small, weight: .medium)

    init(_ remark: LensRemark) {
        super.init(background: remark.wash)
        let mark: NSView = switch remark.mark {
        case .busy: Spinner(size: 10)
        case .symbol(let name, let paint): Glyph(name, size: 10, paint)
        case .rail(let kind): RailView(Rail.Style(kind) ?? .dashed)
        }
        if mark is RailView { mark.fix(width: Rail.width, height: 18) }
        let tag = remark.tag.map { OpticalBadge($0, remark.id == "gap" ? .attention : .neutral, face: .sans) }
        for label in [lead, tag as NSView?].compactMap({ $0 }) { label.setContentCompressionResistancePriority(.required, for: .horizontal) }
        pin(Stack.bar([mark, tag, lead, text].compactMap { $0 }, [act]), x: 14)
        edgeLine(atTop: false)
        fix(height: Self.height)
        setGroup("ravine.workspace.remark.\(remark.id)")
        show(remark)
    }

    func show(_ remark: LensRemark) {
        lead.text = remark.lead
        lead.isHidden = remark.lead.isEmpty
        text.text = remark.text
        // Cut text is whole in the tooltip.
        text.toolTip = remark.text
        background = remark.wash
        setAccessibilityLabel([remark.tag, remark.lead, remark.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "))
        act.isHidden = remark.act == nil
        if let said = remark.act {
            act.title = said.title
            act.setAccessibilityLabel(said.title)
            act.isBusy = said.isBusy
            act.onPress = said.run
        }
    }
}

// MARK: - In the place of the rows

/// Why a lens shows no row, and what can be done about it.
struct LensBlank {
    let text: String
    var isReading = false
    var isAlert = false
    var acts: [LensAct] = []

    init(_ text: String, isReading: Bool = false, isAlert: Bool = false, acts: [LensAct] = []) {
        self.text = text
        self.isReading = isReading
        self.isAlert = isAlert
        self.acts = acts
    }

    /// The state of the record itself while it is not read or the receipt has no bounds: reading, not
    /// connected, not supported, or failed with a way to read it again.
    @MainActor
    static func of(_ span: WorkspaceSpan, _ store: RavineStore, _ computer: UInt64) -> LensBlank? {
        if let reason = span.unsupportedReason { return LensBlank(reason) }
        if let error = span.error {
            return LensBlank(store.readText(error), isAlert: true, acts: [LensAct("Try again") {
                Task { await store.loadRecords(computer: computer, full: true) }
            }])
        }
        guard span.isRead else {
            return span.isConnected ? LensBlank("Reading the record", isReading: true) : LensBlank(store.connectionState.userMessage)
        }
        guard !span.window.isResolved else { return nil }
        guard let problem = span.boundsProblem else { return LensBlank("Reading the bounds of this receipt", isReading: true) }
        let retry = LensAct("Try again") {
            Task {
                store.tryAgain()
                for id in span.boundsComputers { await store.loadCheckpoints(computer: id) }
            }
        }
        return LensBlank(problem, isAlert: true, acts: span.isConnected ? [retry] : [])
    }
}

/// A `LensBlank` in the middle of the place of the rows.
final class BlankView: Pane {
    private(set) var acts: [OpticalButton] = []
    private(set) var said = ""
    private let column = Stack.column(spacing: 10, fills: false)

    init() {
        super.init(background: .e1)
        column.alignment = .centerX
        center(column)
        column.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48).isActive = true
        setGroup("ravine.workspace.blank")
    }

    func show(_ blank: LensBlank) {
        let key = "\(blank.isReading) \(blank.isAlert) \(blank.text) \(blank.acts.map(\.title))"
        if key != said {
            said = key
            let text = OpticalLabel(blank.text, blank.isAlert ? .carmine : .ink2, weight: .medium, lines: 0)
            text.alignment = .center
            let words = Stack.row([blank.isReading ? Spinner() : nil, text].compactMap { $0 })
            acts = blank.acts.map { OpticalButton($0.title, compact: true) }
            column.arrangedSubviews.forEach { $0.removeFromSuperview() }
            column.addArrangedSubview(words)
            if !acts.isEmpty { column.addArrangedSubview(Stack.row(acts)) }
            setAccessibilityLabel(blank.text)
        }
        // A button does what the blank says now, not what it said when the button was made.
        for (button, act) in zip(acts, blank.acts) {
            button.onPress = act.run
            button.isBusy = act.isBusy
        }
    }
}

// MARK: - Over the columns

/// The heading of a list: what it lists, whether that may lack lines, and the names of its columns, each as
/// wide as the figures under it.
final class ListHead: Pane {
    let title = OpticalLabel("", .ink3, size: Plex.Size.small)
    let detail = OpticalLabel("", .ink2, face: .mono, size: Plex.Size.small - 1, weight: .medium)
    let figures: [OpticalLabel]
    private let gap = OpticalBadge(SpanWholenessBadge.gap.text, .attention, face: .sans)
    private let partial = OpticalBadge(SpanWholenessBadge.partial.text, .neutral, face: .sans)

    init(_ columns: [(name: String, width: CGFloat?)] = []) {
        figures = columns.map { column in
            let label = OpticalLabel(column.name, .ink3, size: Plex.Size.small)
            label.alignment = .right
            if let width = column.width { label.fix(width: width) }
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            return label
        }
        super.init(background: .e1)
        for view in [detail, gap, partial] { view.isHidden = true }
        let bar = Stack.bar([title, detail, gap, partial], [Stack.row(figures, spacing: 0)])
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 14)
        pin(bar)
        edgeLine(atTop: false)
        fix(height: Metrics.lensHeaderHeight)
        title.setAccessibilityRole(.staticText)
    }

    /// Says beside the title that a total over the list may be short, and why under the pointer.
    func show(_ whole: SpanWholeness) {
        let badge = SpanWholenessBadge.of(whole), why = SpanWholenessBadge.help(for: whole)
        for (view, kind) in [(gap, SpanWholenessBadge.gap), (partial, .partial)] {
            view.isHidden = badge != kind
            view.toolTip = why
            view.setAccessibilityHelp(why)
        }
    }
}
