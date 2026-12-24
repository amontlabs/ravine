import AppKit

/// Views in a row or a column, top to bottom and leading to trailing.
final class Stack: NSStackView {
    private var kept: [AnyHashable: NSView] = [:]
    private let fills: Bool

    static func row(_ views: [NSView] = [], spacing: CGFloat = 8) -> Stack {
        Stack(views, .horizontal, .centerY, spacing, fills: false)
    }

    /// Every view of a column that `fills` is as wide as the column, inside its insets.
    static func column(_ views: [NSView] = [], spacing: CGFloat = 8, fills: Bool = true) -> Stack {
        Stack(views, .vertical, .leading, spacing, fills: fills)
    }

    /// A row its views fill, each as wide as it asks and the one that hugs least taking the rest.
    static func filled(_ views: [NSView], spacing: CGFloat = 6) -> Stack {
        let row = Stack.row(views, spacing: spacing)
        row.distribution = .fill
        return row
    }

    /// `leading` from the start, `trailing` against the end, and what is left over between them.
    static func bar(_ leading: [NSView], _ trailing: [NSView] = [], spacing: CGFloat = 8) -> Stack {
        filled(leading + [gap()] + trailing, spacing: spacing)
    }

    /// `mark` on the middle line of a first row `height` high, beside `views`, which may go on under it.
    static func led(by mark: NSView?, height: CGFloat = 16, _ views: [NSView], spacing: CGFloat = 8) -> Stack {
        let lead = mark.map { mark -> NSView in
            let lead = NSView()
            lead.fix(height: height)
            lead.center(mark)
            lead.widthAnchor.constraint(equalTo: mark.widthAnchor).isActive = true
            lead.setContentHuggingPriority(.required, for: .horizontal)
            return lead
        }
        let row = Stack.filled([lead].compactMap { $0 } + views, spacing: spacing)
        row.alignment = .top
        return row
    }

    /// A view of no size of its own that takes the room left in a row.
    static func gap() -> NSView {
        let gap = NSView()
        gap.setContentHuggingPriority(.init(1), for: .horizontal)
        gap.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return gap
    }

    private init(
        _ views: [NSView], _ axis: NSUserInterfaceLayoutOrientation, _ alignment: NSLayoutConstraint.Attribute, _ spacing: CGFloat,
        fills: Bool
    ) {
        self.fills = fills
        super.init(frame: .zero)
        orientation = axis
        self.alignment = alignment
        self.spacing = spacing
        views.forEach(addArrangedSubview)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private static let span = "span"
    private var inset: CGFloat { -edgeInsets.left - edgeInsets.right }

    override var edgeInsets: NSEdgeInsets {
        didSet { for constraint in constraints where constraint.identifier == Self.span { constraint.constant = inset } }
    }

    override func addArrangedSubview(_ view: NSView) {
        super.addArrangedSubview(view)
        spread(view)
    }

    override func insertArrangedSubview(_ view: NSView, at index: Int) {
        super.insertArrangedSubview(view, at: index)
        spread(view)
    }

    private func spread(_ view: NSView) {
        guard fills, !constraints.contains(where: { $0.identifier == Self.span && $0.firstItem === view }) else { return }
        let width = view.widthAnchor.constraint(equalTo: widthAnchor, constant: inset)
        width.identifier = Self.span
        width.isActive = true
    }

    /// As wide as its views and no wider, so none of them is stretched.
    func hug() -> Stack {
        setHuggingPriority(.required, for: .horizontal)
        for view in arrangedSubviews { view.setContentHuggingPriority(.required, for: .horizontal) }
        return self
    }

    /// Without room for all its views it leaves out the last ones, each whole.
    func givesUpItsLast() {
        setClippingResistancePriority(.init(100), for: .horizontal)
        for (index, view) in arrangedSubviews.enumerated() {
            setVisibilityPriority(.init(max(1, 900 - Float(index))), for: view)
        }
    }

    /// Shows one view for each item, in the order of `items`. The view of an item is made once and
    /// kept for as long as an item of the same `id` is listed, so a field keeps its text and its
    /// focus while the rows around it come and go. Of two items of one `id`, as a broken server may
    /// list, the first is shown. A stack that is synced holds nothing else.
    func sync<Item: Identifiable, Row: NSView>(_ items: [Item], make: (Item) -> Row, update: (Row, Item) -> Void) {
        var ids: Set<AnyHashable> = []
        let items = items.filter { ids.insert($0.id).inserted }
        for (id, view) in kept where !ids.contains(id) {
            view.leaveShell()
            kept[id] = nil
        }
        for (index, item) in items.enumerated() {
            let row = kept[item.id] as? Row ?? make(item)
            update(row, item)
            guard index >= arrangedSubviews.count || arrangedSubviews[index] !== row else { continue }
            kept[item.id] = row
            insertArrangedSubview(row, at: min(index, arrangedSubviews.count))
        }
    }
}

// MARK: - Places

extension NSView {
    /// Adds `view` and holds its edges inside this view's.
    func pin(_ view: NSView, insets: NSEdgeInsets) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.right),
            view.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
        ])
    }

    /// Adds `view` with its edges `x` and `y` inside this view's.
    func pin(_ view: NSView, x: CGFloat = 0, y: CGFloat = 0) {
        pin(view, insets: NSEdgeInsets(top: y, left: x, bottom: y, right: x))
    }

    /// Adds `view` in the middle of this one.
    func center(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: centerXAnchor), view.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func fix(width: CGFloat? = nil, height: CGFloat? = nil) {
        if let width { widthAnchor.constraint(equalToConstant: width).isActive = true }
        if let height { heightAnchor.constraint(equalToConstant: height).isActive = true }
    }

    /// A line one pixel thick along one edge of the view.
    func edgeLine(_ edge: NSLayoutConstraint.Attribute) {
        let isVertical = edge == .leading || edge == .trailing, line = OpticalDivider(vertical: isVertical)
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate((isVertical ? [edge, .top, .bottom] : [edge, .leading, .trailing]).map { side in
            NSLayoutConstraint(item: line, attribute: side, relatedBy: .equal, toItem: self, attribute: side, multiplier: 1, constant: 0)
        })
    }

    /// A bar of one color, 2 points wide, along the start of the view.
    @discardableResult
    func edgeBar(_ paint: Paint, x: CGFloat = 0, y: CGFloat = 0) -> Pane {
        let bar = Pane(background: paint)
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        bar.fix(width: 2)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: x), bar.topAnchor.constraint(equalTo: topAnchor, constant: y),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -y),
        ])
        return bar
    }

    /// Makes the view a group that VoiceOver and the tools that drive the app find as `id`.
    func setGroup(_ id: String?, label: String? = nil) {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        if let id { setAccessibilityIdentifier(id) }
        if let label { setAccessibilityLabel(label) }
    }
}

// MARK: - The keyboard, as views come and go

extension NSView {
    private func leavesKeyboard() {
        if let window, let holder = window.firstResponder as? NSView, holder.isDescendant(of: self) { window.takeKeyboardBack() }
    }

    /// Shows or hides the view. The keyboard goes back to the window first when it was in a view that hides, so
    /// it is never left in a field nobody sees.
    func setShown(_ on: Bool) {
        guard isHidden == on else { return }
        if !on { leavesKeyboard() }
        isHidden = !on
    }

    /// Takes the view out of its window, and the keyboard out of the view first.
    func leaveShell() {
        leavesKeyboard()
        removeFromSuperview()
    }

    /// Calls `onGone` when the view leaves the screen: hidden, or out of its window. What opened from it never
    /// outlives it. The leash ends when it is taken out.
    func attachLeash(onGone: @escaping @MainActor () -> Void) -> NSView {
        let leash = Leash()
        leash.onGone = onGone
        addSubview(leash)
        return leash
    }
}

private final class Leash: NSView {
    var onGone: (@MainActor () -> Void)?
    override func viewDidMoveToWindow() { if window == nil { onGone?() } }
    override func viewDidHide() { onGone?() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension NSWindow {
    /// Gives the keyboard to the window itself, also from a field that refuses to end its editing.
    func takeKeyboardBack() {
        if !makeFirstResponder(self) { endEditing(for: nil) }
    }
}
