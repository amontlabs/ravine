import AppKit

/// What a lens says of all its rows, above them.
struct LensNotice: Equatable, Sendable {
    enum Tone: Sendable {
        /// Something to know of the rows.
        case note
        /// Lines are missing, so a total may be short.
        case gap
        /// The record is damaged.
        case damage
    }

    var tone: Tone = .note
    var text: String
    var identifier: String?
}

/// One way to read what a computer did: Record, Diff, Network, Traffic or History. A lens holds
/// what it shows, and `LensView` draws every lens the same way.
@MainActor
protocol Lens: AnyObject {
    /// The rows as they are now, the newest first.
    var rows: any RowPage { get }
    var notices: [LensNotice] { get }
    /// What the list says while it holds no row.
    var emptyMessage: String { get }
    /// Everything known of the row named `id`.
    func inspect(_ id: RowID) -> [InspectorBlock]
}

/// Shows one lens at a time: its notices, its rows and, at the right, the inspector of the
/// selected row.
///
/// Each lens keeps a table of its own, with its place and its selection. Only the table of the
/// lens shown is in the view tree: the table of any other lens draws nothing, scrolls nothing
/// and reads nothing until its lens is shown again.
final class LensView: NSView {
    /// The person chose a row of the lens shown, or the selected row left its list.
    var onSelect: ((RowID?) -> Void)?
    var onActivate: ((RowID) -> Void)?
    /// A link of the inspector names a row the lens shown does not list.
    var onOpenElsewhere: ((RowID) -> Void)?
    /// The person opened or closed the inspector.
    var onInspectorToggle: ((Bool) -> Void)?
    /// What the inspector says while no row is selected.
    var noSelectionText = "Nothing selected"

    let inspector = Inspector()
    private(set) var lens: (any Lens)?
    private var tables: [(lens: any Lens, table: RowTable)] = []
    private var notices: [LensNotice] = []
    private var noticeViews: [LensNoticeView] = []
    private let emptyLabel = NSTextField(labelWithString: "")

    /// The table of the lens shown.
    var table: RowTable? { tables.first { $0.lens === lens }?.table }

    /// Whether the inspector is open. Closed, it is out of the view tree.
    var showsInspector = false {
        didSet {
            guard showsInspector != oldValue else { return }
            if showsInspector {
                addSubview(inspector)
            } else {
                // The keyboard goes back to the list, never to a view that is gone.
                let hadKeyboard = (window?.firstResponder as? NSView)?.isDescendant(of: inspector) == true
                inspector.removeFromSuperview()
                if hadKeyboard { window?.makeFirstResponder(table?.table) }
            }
            needsLayout = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.group)
        emptyLabel.font = LensFont.sans(12.5)
        emptyLabel.textColor = LensPaint.ink3
        emptyLabel.alignment = .center
        emptyLabel.lineBreakMode = .byTruncatingTail
        addSubview(emptyLabel)
        inspector.onClose = { [weak self] in self?.toggleInspector(nil) }
        inspector.onOpen = { [weak self] id in self?.open(id) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// Shows `lens`, whose list VoiceOver reads as `label`. The table of the lens shown before
    /// leaves the view tree, and the keyboard goes with the lens when its list had it.
    func show(_ lens: any Lens, label: String, identifier: String? = nil) {
        guard lens !== self.lens else { return reload() }
        let hadKeyboard = table.map { window?.firstResponder === $0.table } ?? false
        table?.removeFromSuperview()
        self.lens = lens
        let next = tables.first { $0.lens === lens }?.table ?? make(for: lens, label: label, identifier: identifier)
        addSubview(next, positioned: .below, relativeTo: emptyLabel)
        if hadKeyboard { window?.makeFirstResponder(next.table) }
        reload()
    }

    /// Drops the table kept for `lens`, which will not be shown again.
    func forget(_ lens: any Lens) {
        if lens === self.lens {
            table?.removeFromSuperview()
            self.lens = nil
        }
        tables.removeAll { $0.lens === lens }
        reload()
    }

    /// Reads the lens again. With observation tracking on in the app, a change of what the lens
    /// holds asks for this by itself, since `layout()` is where the lens is read.
    func reload() {
        needsLayout = true
    }

    /// Selects the row named `id` in the lens shown, or none.
    func select(_ id: RowID?) {
        table?.select(id)
        reload()
    }

    @objc func toggleInspector(_ sender: Any?) {
        showsInspector.toggle()
        onInspectorToggle?(showsInspector)
    }

    private func make(for lens: any Lens, label: String, identifier: String?) -> RowTable {
        let table = RowTable(label: label, identifier: identifier)
        table.onSelect = { [weak self, weak table] id in
            guard let self, table === self.table else { return }
            reload()
            onSelect?(id)
        }
        table.onActivate = { [weak self] id in self?.onActivate?(id) }
        tables.append((lens, table))
        return table
    }

    /// A click on a link of the inspector: the row it names is selected, when the lens lists it.
    private func open(_ id: RowID) {
        guard let table, table.page.index(of: id) != nil else { onOpenElsewhere?(id); return }
        table.select(id)
        reload()
        onSelect?(id)
    }

    // MARK: Layout

    /// Brings what is shown up to what the lens holds now.
    private func sync() {
        let said = lens?.notices ?? []
        if said != notices {
            notices = said
            noticeViews.forEach { $0.removeFromSuperview() }
            noticeViews = said.map(LensNoticeView.init)
            noticeViews.forEach(addSubview)
        }
        guard let lens, let table else {
            emptyLabel.isHidden = true
            return
        }
        table.show(lens.rows)
        emptyLabel.stringValue = lens.emptyMessage
        emptyLabel.isHidden = table.page.count > 0
        if showsInspector {
            inspector.show(table.selection.map(lens.inspect) ?? [], empty: noSelectionText)
        }
    }

    override func layout() {
        super.layout()
        // Rows that arrive while the window is resized wait for the resize to end, so each of
        // its frames only moves what is already shown.
        if !inLiveResize { sync() }
        let listWidth = max(0, bounds.width - (showsInspector ? Inspector.width : 0))
        var y: CGFloat = 0
        for view in noticeViews {
            view.frame = NSRect(x: 0, y: y, width: listWidth, height: LensNoticeView.height)
            y += LensNoticeView.height
        }
        let list = NSRect(x: 0, y: y, width: listWidth, height: max(0, bounds.height - y))
        table?.frame = list
        emptyLabel.frame = NSRect(x: 24, y: list.midY - 9, width: max(0, listWidth - 48), height: 18)
        if showsInspector {
            inspector.frame = NSRect(x: listWidth, y: 0, width: Inspector.width, height: bounds.height)
        }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        reload()
    }

    override func draw(_ dirtyRect: NSRect) {
        LensPaint.e1.setFill()
        bounds.fill()
    }

    /// Command-I opens and closes the inspector, whichever view of the window has the keyboard.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard held == .command, event.charactersIgnoringModifiers == "i", lens != nil, !isHiddenOrHasHiddenAncestor
        else { return super.performKeyEquivalent(with: event) }
        if !event.isARepeat { toggleInspector(nil) }
        return true
    }
}

/// One notice above the rows: a dot in the color of what it is about, and one line of text.
final class LensNoticeView: NSView {
    static let height: CGFloat = 28
    let notice: LensNotice

    init(_ notice: LensNotice) {
        self.notice = notice
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(notice.text)
        setAccessibilityIdentifier(notice.identifier)
        // Cut text is whole in the tooltip.
        toolTip = notice.text
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let (wash, dot) =
            switch notice.tone {
            case .note: (LensPaint.e2, LensPaint.ink2)
            case .gap: (LensPaint.amberWash, LensPaint.amber)
            case .damage: (LensPaint.carmineWash, LensPaint.carmine)
            }
        wash.setFill()
        bounds.fill(using: .sourceOver)
        dot.setFill()
        NSBezierPath(ovalIn: NSRect(x: 14, y: (bounds.height - 7) / 2, width: 7, height: 7)).fill()
        LensText.draw(
            notice.text, in: NSRect(x: 31, y: 0, width: max(0, bounds.width - 45), height: bounds.height),
            font: LensFont.sans(12.5), color: LensPaint.ink)
        LensPaint.line.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
}
