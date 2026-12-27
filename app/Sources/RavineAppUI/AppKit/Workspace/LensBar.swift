import AppKit
import RavineAppCore
import RavineClient

/// The one bar over a lens: the four lenses with what each counts, what arrived over the rows in view, the
/// span they are of, what narrows them, and the inspector.
final class LensBar: Pane {
    /// What the bar shows besides the filter, which it shares with the lenses.
    struct Shown {
        var lens = ComputerLens.record
        var counts = LensCounts()
        var whole = SpanWholeness()
        /// The record is damaged.
        var isDamaged = false
        var reports: (count: UInt64, isApproximate: Bool) = (0, false)
        /// The receipt the lenses are held to; nil while they follow the computer live.
        var pinned: ReceiptSpan?
        /// Whether there is a receipt to hold them to.
        var canPin = false
        var hasInspector = false
        var isNarrow = false
    }

    var onLens: ((ComputerLens) -> Void)?
    var onInspector: (() -> Void)?
    var onPin: (() -> Void)?
    var onNewest: (() -> Void)?
    /// The keyboard leaves the filter for the rows under it.
    var onRows: (() -> Void)?

    let tabs = ComputerLens.allCases.enumerated().map { at, lens in
        BarButton(lens.title, id: "ravine.lens.\(lens.rawValue)", tip: "\(lens.title) (\(at + 1))")
    }
    let newest = OpticalButton(" ", compact: true, id: "ravine.lens.newest")
    let scope = OpticalButton("Live", style: .subtle, compact: true, id: "ravine.lens.scope")
    let reports = BarButton("Reports", id: "ravine.lens.reports", mark: RailView(.dotted))
    let kinds = BarButton("Kinds", id: "ravine.lens.kinds", mark: Glyph("square.grid.2x2", weight: .regular), hasMenu: true)
    let field: OpticalField
    let clear = OpticalButton(symbol: "xmark.circle.fill", style: .subtle, compact: true, id: "ravine.lens.filter.clear", label: "Clear filter")
    let inspector = OpticalButton(symbol: "sidebar.right", style: .subtle, id: "ravine.lens.inspector", label: "Inspector", tip: "Inspector (⌘I)")

    private let filter: LensFilter
    private let room: Stack
    private lazy var fieldWidth = field.widthAnchor.constraint(equalToConstant: 180)

    init(_ filter: LensFilter) {
        self.filter = filter
        field = OpticalField(
            "Filter…", id: "ravine.lens.filter", label: "Filter", symbol: "line.3.horizontal.decrease", accessory: clear).leavingOnEscape()
        // Without room for all, the span gives way first, since the spine says it, then the kinds.
        room = Stack.row([reports, kinds, scope], spacing: 4)
        super.init(background: .e1)
        let bar = Stack.bar(tabs, [newest, room, field, inspector], spacing: 4)
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        for view in tabs { bar.setCustomSpacing(2, after: view) }
        pin(bar)
        room.givesUpItsLast()
        fieldWidth.priority = .init(740)
        fieldWidth.isActive = true
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
        edgeLine(.bottom)
        setGroup("ravine.lens.bar", label: "Lenses")

        for (tab, lens) in zip(tabs, ComputerLens.allCases) { tab.onPress = { [weak self] in self?.onLens?(lens) } }
        newest.onPress = { [weak self] in self?.onNewest?() }
        scope.onPress = { [weak self] in self?.onPin?() }
        inspector.onPress = { [weak self] in self?.onInspector?() }
        reports.onPress = { [weak self] in self?.toggle(.report) }
        kinds.onPress = { [weak self] in self?.openKinds() }
        clear.onPress = { filter.text = "" }
        field.onChange = { filter.text = $0 }
        field.onSubmit = { [weak self] in self?.onRows?() }
        field.onArrow = { [weak self] in if $0 > 0 { self?.onRows?() } }
        arrived(0)
    }

    func show(_ shown: Shown) {
        for (tab, lens) in zip(tabs, ComputerLens.allCases) {
            tab.isOn = lens == shown.lens
            tab.detail = LensBar.count(lens, of: shown.counts, whole: shown.whole) ?? ""
            tab.alert = lens == .record && shown.isDamaged ? "Record damaged" : nil
        }
        let isRecord = shown.lens == .record, hasReports = filter.kinds.contains(.report), count = shown.reports.count
        reports.isHidden = !isRecord
        reports.isOn = hasReports
        reports.title = shown.isNarrow ? "" : "Reports"
        reports.detail = count == 0 ? ""
            : (shown.reports.isApproximate ? "≥" : "") + (shown.isNarrow ? WorkbenchFormat.tokens(count) : WorkbenchFormat.number(count))
        reports.tip = hasReports ? "Hide unverified inside reports" : "Show unverified inside reports"
        reports.setAccessibilityLabel(count > 0 ? "Reports, \(count)" : "Reports")
        kinds.isHidden = !isRecord
        kinds.title = shown.isNarrow ? "" : Self.title(of: filter.kinds)
        kinds.setAccessibilityLabel("Kinds")
        scope.title = shown.pinned == nil ? "Live" : "#\(shown.pinned?.from.map { "\($0) → #" } ?? "")\(shown.pinned?.to ?? 0)"
        scope.isOn = shown.pinned != nil
        scope.isEnabled = shown.pinned != nil || shown.canPin
        scope.tip = shown.pinned == nil ? "Hold to a receipt (R)" : "Back to Live (R)"
        scope.setAccessibilityLabel(shown.pinned == nil ? "Live" : "Receipt \(scope.title)")
        if field.text != filter.text { field.text = filter.text }
        clear.isHidden = filter.text.isEmpty
        fieldWidth.constant = shown.isNarrow ? 140 : 180
        inspector.isOn = shown.hasInspector
    }

    /// How many rows came in over those in view.
    func arrived(_ count: Int) {
        newest.isHidden = count == 0
        newest.title = "\(WorkbenchFormat.number(count)) new ↑"
        newest.setAccessibilityLabel("Show \(count.formatted()) new lines")
    }

    // MARK: Kinds

    private static func title(of kinds: Set<RecordKindFilter>) -> String {
        if kinds == RecordKindFilter.defaultKinds || kinds == RecordKindFilter.allKinds { return "Kinds" }
        return kinds.count == 1 ? "1 kind" : "\(kinds.count) kinds"
    }

    private func toggle(_ kind: RecordKindFilter) {
        let next = filter.kinds.symmetricDifference([kind])
        filter.kinds = next.isEmpty ? RecordKindFilter.defaultKinds : next
    }

    private func openKinds() {
        let shown = filter.kinds
        func set(_ id: String, _ title: String, _ kinds: Set<RecordKindFilter>) -> MenuSurface.Item {
            .init(id: id, title: title, isChecked: shown == kinds) { [filter] in filter.kinds = kinds }
        }
        kinds.isOn = true
        let menu = MenuSurface.open(
            [set("kinds.facts", "Facts (default)", RecordKindFilter.defaultKinds), set("kinds.all", "All kinds (with reports)", RecordKindFilter.allKinds),
             .divider("kinds")] + RecordKindFilter.allCases.map { kind in
                .init(id: "kind.\(kind.rawValue)", title: kind.title, shortcut: kind.rawValue, isChecked: shown.contains(kind)) { [weak self] in
                    self?.toggle(kind)
                }
            }, from: kinds, label: "Kinds") { [weak self] in self?.kinds.isOn = false }
        if menu == nil { kinds.isOn = false }
    }
}

/// A button of the bar: a mark, its words and a figure in mono, on a raised plate while it is on.
final class BarButton: Pressable {
    var title: String { didSet { if title != oldValue { showWords() } } }
    var detail = "" { didSet { if detail != oldValue { showWords() } } }
    var isOn = false { didSet { if isOn != oldValue { needsDisplay = true } } }
    /// Says what is wrong, with a carmine dot.
    var alert: String? { didSet { if alert != oldValue { showWords() } } }

    private let words = OpticalLabel("", weight: .medium), figure = OpticalLabel("", .ink3, face: .mono)
    private let dot = Dot(.carmine)

    init(_ title: String, id: String, tip: String? = nil, mark: NSView? = nil, hasMenu: Bool = false) {
        self.title = title
        super.init(label: title, id: id, tip: tip)
        if mark is RailView { mark?.fix(height: 12) }
        let chevron = hasMenu ? Glyph("chevron.down", size: 8.5, weight: .semibold) : nil
        pin(Stack.row([mark, words.holding(), figure.holding(), dot, chevron].compactMap { $0 }, spacing: 6).hug(), x: 9)
        fix(height: Metrics.controlHeight(compact: false))
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        showWords()
    }

    private func showWords() {
        words.text = title
        words.isHidden = title.isEmpty
        figure.text = detail
        figure.isHidden = detail.isEmpty
        dot.isHidden = alert == nil
        dot.toolTip = alert
        setAccessibilityValue([detail, alert].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
    }

    override func updateLayer() {
        super.updateLayer()
        plate.style = isOn ? .raised : phase == .rest ? nil : .flat(.e2)
        words.paint = isOn || phase != .rest ? .ink : .ink2
        setAccessibilitySelected(isOn)
    }
}

// MARK: - What a tab counts

extension LensBar {
    /// What a tab counts, a lower bound when the span may lack lines, as the lens itself writes it. The
    /// files of a diff are the engine's to count.
    static func count(_ option: ComputerLens, of counts: LensCounts, whole: SpanWholeness) -> String? {
        func atLeast(_ n: Int) -> String { whole.prefix(n == 0) + WorkbenchFormat.number(n) }
        return switch option {
        case .record: atLeast(counts.record)
        case .diff: counts.diff.map(WorkbenchFormat.number)
        case .network: atLeast(counts.network)
        case .traffic: atLeast(counts.traffic)
        }
    }
}
