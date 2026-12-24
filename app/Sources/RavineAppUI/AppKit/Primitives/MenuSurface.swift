import AppKit

/// A menu drawn in the window, under the control that opened it: never a native one. It covers the
/// window with a clear view, so a click outside closes it and reaches nothing else, and it holds
/// the keyboard until it closes: Up and Down move, Return and Space pick, Escape closes.
final class MenuSurface: NSView {
    struct Item: Identifiable {
        enum Kind: Sendable { case choice, heading, divider }
        enum Tone: Sendable { case plain, good, attention, danger }

        /// Names the row for as long as the menu is open, and is its accessibility identifier.
        let id: String
        var kind = Kind.choice
        var title = ""
        var symbol: String?
        /// A second column in mono, such as a count or a host.
        var detail: String?
        var shortcut: String?
        var tone = Tone.plain
        /// Nil where nothing is checked. A menu opens on the row that is.
        var isChecked: Bool?
        var isEnabled = true
        var onPick: (@MainActor () -> Void)?

        static func heading(_ title: String) -> Item { Item(id: "heading.\(title)", kind: .heading, title: title) }
        static func divider(_ id: String) -> Item { Item(id: "divider.\(id)", kind: .divider) }

        fileprivate var isPickable: Bool { kind == .choice && isEnabled }
    }

    static let visibleRows = 12

    /// The rows. They may change while the menu is open: the row the keyboard is on is kept.
    var items: [Item] { didSet { show() } }
    /// The `id` of the row that Return picks.
    private(set) var cursor: String?
    private(set) var isOpen = true

    private weak var anchor: NSView?
    private weak var previous: NSResponder?
    private let leash = Leash()
    private let minWidth: CGFloat
    private let onClose: (@MainActor () -> Void)?
    private let card = NSView(), scroll = NSScrollView(), rows = Stack.column(spacing: 0)

    /// Opens a menu under `anchor`, or over it where there is more room. Nil when `anchor` is in no
    /// window or there is nothing to list.
    @discardableResult
    static func open(
        _ items: [Item], from anchor: NSView, label: String, minWidth: CGFloat = 220, onClose: (@MainActor () -> Void)? = nil
    ) -> MenuSurface? {
        guard let window = anchor.window, let content = window.contentView, !items.isEmpty else { return nil }
        let menu = MenuSurface(items, anchor, label: label, minWidth: minWidth, onClose: onClose)
        // The editor of a field is shared by the window: the field is what takes the keyboard back.
        let editor = window.firstResponder as? NSTextView
        menu.previous = editor?.isFieldEditor == true ? editor?.delegate as? NSView : window.firstResponder
        menu.frame = content.bounds
        content.addSubview(menu, positioned: .above, relativeTo: nil)
        anchor.addSubview(menu.leash)
        window.makeFirstResponder(menu)
        menu.layoutSubtreeIfNeeded()
        menu.reveal()
        menu.scroll.flashScrollers()
        return menu
    }

    private init(_ items: [Item], _ anchor: NSView, label: String, minWidth: CGFloat, onClose: (@MainActor () -> Void)?) {
        self.items = items
        self.anchor = anchor
        self.minWidth = minWidth
        self.onClose = onClose
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        scroll.documentView = rows
        rows.translatesAutoresizingMaskIntoConstraints = false
        rows.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        card.pin(PlateView(.popover, radius: DesignTokens.Radius.popover))
        card.pin(scroll, x: 5, y: 5)
        addSubview(card)
        setAccessibilityElement(true)
        setAccessibilityRole(.menu)
        setAccessibilityLabel(label)
        leash.onGone = { [weak self] in self?.close() }
        cursor = (items.first { $0.isPickable && $0.isChecked == true } ?? items.first(where: \.isPickable))?.id
        show()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Closes the menu and gives the keyboard back to what had it.
    func close() {
        guard isOpen else { return }
        isOpen = false
        NotificationCenter.default.removeObserver(self)
        leash.removeFromSuperview()
        if let window, window.firstResponder === self {
            let back = (previous as? NSView)?.window === window ? previous : nil
            window.makeFirstResponder(back)
        }
        removeFromSuperview()
        onClose?()
    }

    private func pick(_ id: String?) {
        guard let item = items.first(where: { $0.id == id }), item.isPickable else { return }
        // Closed first: what the choice opens may take the keyboard.
        close()
        item.onPick?()
    }

    // MARK: Rows

    private func show() {
        if !items.contains(where: { $0.id == cursor && $0.isPickable }) { cursor = items.first(where: \.isPickable)?.id }
        rows.sync(items, make: { MenuRow($0) }, update: { row, item in
            row.show(item, isUnderCursor: item.id == cursor)
            row.onPress = { [weak self] in self?.pick(item.id) }
            row.onHover = { [weak self] in self?.move(to: item.id) }
        })
        needsLayout = true
    }

    private func move(to id: String) {
        guard id != cursor, let item = items.first(where: { $0.id == id }), item.isPickable else { return }
        cursor = id
        show()
        if let row = row(id) { NSAccessibility.post(element: row, notification: .focusedUIElementChanged) }
    }

    private func move(by step: Int) {
        let pickable = items.filter(\.isPickable).map(\.id)
        guard let at = pickable.firstIndex(where: { $0 == cursor }), pickable.indices.contains(at + step) else { return }
        move(to: pickable[at + step])
        reveal()
    }

    private func row(_ id: String?) -> NSView? { rows.arrangedSubviews.first { ($0 as? MenuRow)?.item.id == id } }

    /// Only the keyboard scrolls the list: one that moved with the pointer would take the row from
    /// under it.
    private func reveal() {
        guard let row = row(cursor) else { return }
        row.scrollToVisible(row.bounds)
    }

    // MARK: Place

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        guard let anchor, anchor.window === window else { return }
        let from = convert(anchor.bounds, from: anchor), room = bounds.insetBy(dx: 8, dy: 8)
        let below = room.maxY - from.maxY - 4, above = from.minY - 4 - room.minY
        let natural = rows.fittingSize
        let wanted = min(natural.height, CGFloat(Self.visibleRows) * DesignTokens.Layout.rowHeight) + 10
        let isUnder = below >= wanted || below >= above
        let height = min(wanted, max(isUnder ? below : above, 0))
        let width = min(max(minWidth, natural.width + 10), room.width)
        card.frame = NSRect(
            x: max(min(from.minX, room.maxX - width), room.minX), y: isUnder ? from.maxY + 4 : from.minY - 4 - height,
            width: width, height: height)
    }

    // MARK: Pointer and keyboard

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// The second click of a double click on the control that opened the menu leaves it open.
    override func mouseDown(with event: NSEvent) {
        if event.clickCount < 2, !card.frame.contains(convert(event.locationInWindow, from: nil)) { close() }
    }
    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func scrollWheel(with event: NSEvent) {}

    /// No key goes on to the window while the menu is open.
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case Key.down: move(by: 1)
        case Key.up: move(by: -1)
        case Key.escape: close()
        case _ where Key.press.contains(event.keyCode) && !event.isARepeat: pick(cursor)
        default: break
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(leave), name: NSWindow.didResignKeyNotification, object: window)
    }

    @objc private func leave() { close() }
}

/// Stands in the control a menu was opened from, and says when that control leaves the screen: a menu
/// never outlives what opened it.
private final class Leash: NSView {
    var onGone: (@MainActor () -> Void)?
    override func viewDidMoveToWindow() { if window == nil { onGone?() } }
    override func viewDidHide() { onGone?() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class MenuRow: Pressable {
    private(set) var item: MenuSurface.Item
    var onHover: (@MainActor () -> Void)?

    private let title: OpticalLabel
    private let check = Glyph("checkmark", size: 10, weight: .semibold, .ink)
    private let symbol: Glyph?
    private let detail = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.caption - 1)
    private let shortcut = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.micro - 1)

    init(_ item: MenuSurface.Item) {
        self.item = item
        let isHeading = item.kind == .heading
        title = isHeading ? .heading(item.title) : OpticalLabel(item.title, size: Plex.Size.small)
        symbol = item.symbol.map { Glyph($0, size: 12, weight: .regular) }
        super.init(label: item.title, id: item.id, radius: DesignTokens.Radius.badge)
        setAccessibilityRole(.menuItem)
        guard item.kind != .divider else {
            pin(OpticalDivider(), x: 4, y: 5)
            setAccessibilityElement(false)
            return
        }
        if isHeading { setAccessibilityRole(.staticText) }
        [check, symbol].forEach { $0?.fix(width: 14) }
        let spacer = NSView()
        spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 5).isActive = true
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        pin(Stack.row([check, symbol, title, detail, spacer, shortcut].compactMap { $0 }, spacing: 9), x: 9)
        fix(height: DesignTokens.Layout.rowHeight)
    }

    override var takesPresses: Bool { super.takesPresses && item.kind == .choice }
    /// The menu holds the keyboard, and moves its cursor along the rows.
    override var acceptsFirstResponder: Bool { false }

    func show(_ item: MenuSurface.Item, isUnderCursor: Bool) {
        self.item = item
        if item.kind == .choice {
            title.text = item.title
            title.paint = ink(plain: .ink)
        }
        symbol?.paint = ink(plain: .ink2)
        // A hidden view leaves its row, and an unchecked one keeps the titles in line.
        check.isHidden = item.isChecked == nil
        check.alphaValue = item.isChecked == true ? 1 : 0
        detail.text = item.detail ?? ""
        detail.isHidden = item.detail == nil
        shortcut.text = item.shortcut ?? ""
        shortcut.isHidden = item.shortcut == nil
        isEnabled = item.isEnabled
        plate.style = isUnderCursor ? .flat(.e4) : nil
        setAccessibilityLabel(item.title)
        setAccessibilitySelected(item.isChecked == true)
        setAccessibilityFocused(isUnderCursor)
    }

    private func ink(plain: Paint) -> Paint {
        switch item.tone {
        case .plain: plain
        case .good: .emerald
        case .attention: .amberText
        case .danger: .carmine
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isHovering { onHover?() }
    }
}
