import AppKit

/// Views in a row or a column, top to bottom and leading to trailing.
final class Stack: NSStackView {
    private var kept: [AnyHashable: NSView] = [:]
    private let fills: Bool

    static func row(_ views: [NSView] = [], spacing: CGFloat = 8) -> Stack {
        Stack(views, .horizontal, .centerY, spacing, fills: false)
    }

    /// Every view of a column that `fills` is as wide as the column.
    static func column(_ views: [NSView] = [], spacing: CGFloat = 8, fills: Bool = true) -> Stack {
        Stack(views, .vertical, .leading, spacing, fills: fills)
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

    override func didAddSubview(_ view: NSView) {
        super.didAddSubview(view)
        if fills { view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true }
    }

    /// As wide as its views and no wider, so none of them is stretched.
    func hug() -> Stack {
        setHuggingPriority(.required, for: .horizontal)
        for view in arrangedSubviews { view.setContentHuggingPriority(.required, for: .horizontal) }
        return self
    }

    /// Shows one view for each item, in the order of `items`. The view of an item is made once and
    /// kept for as long as an item of the same `id` is listed, so a field keeps its text and its
    /// focus while the rows around it come and go. A stack that is synced holds nothing else.
    func sync<Item: Identifiable, Row: NSView>(_ items: [Item], make: (Item) -> Row, update: (Row, Item) -> Void) {
        let ids = Set(items.map { AnyHashable($0.id) })
        assert(ids.count == items.count, "two items of one id would share a view")
        for (id, view) in kept where !ids.contains(id) {
            view.removeFromSuperview()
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

extension NSView {
    /// Adds `view` and holds its edges `x` and `y` inside this view's.
    func pin(_ view: NSView, x: CGFloat = 0, y: CGFloat = 0) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: x),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -x),
            view.topAnchor.constraint(equalTo: topAnchor, constant: y),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -y),
        ])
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
}
