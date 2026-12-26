import AppKit

/// What lies over the window under the control that opened it: a menu, or a card with a form in it. It covers
/// the window with a clear view, so a press outside closes it and reaches nothing else, and no key goes on to
/// the window while it is open. It closes with its control, and gives the keyboard back to what had it.
class AnchoredSurface: Pane {
    private(set) var isOpen = false
    var onClose: (@MainActor () -> Void)?
    fileprivate(set) weak var anchor: NSView?
    let card: FloatingCard
    private weak var previous: NSResponder?
    private var leash: NSView?

    init(_ content: NSView, from anchor: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        self.anchor = anchor
        card = FloatingCard(content, insets: insets)
        super.init()
        autoresizingMask = [.width, .height]
        addSubview(card)
    }

    /// Whether it could open: not when its control is in no window. `focus` has the keyboard first.
    fileprivate func open(focus: NSView? = nil) -> Bool {
        guard let anchor, let window = anchor.window, let content = window.contentView else { return false }
        // The editor of a field is shared by the window: the field is what takes the keyboard back.
        let editor = window.firstResponder as? NSTextView
        previous = editor?.isFieldEditor == true ? editor?.delegate as? NSView : window.firstResponder
        isOpen = true
        frame = content.bounds
        content.addSubview(self, positioned: .above, relativeTo: nil)
        leash = anchor.attachLeash { [weak self] in self?.close() }
        layoutSubtreeIfNeeded()
        // Tab stays in what lies on top.
        KeyViewLoop.refresh(in: window)
        if let field = focus as? OpticalField { field.focus() } else { window.makeFirstResponder(focus ?? self) }
        return true
    }

    @objc func close() {
        guard isOpen else { return }
        isOpen = false
        leash?.removeFromSuperview()
        let window = window
        if let window, (window.firstResponder as? NSView)?.isDescendant(of: self) == true {
            let back = previous as? NSView
            if back?.window !== window || back?.isHiddenOrHasHiddenAncestor != false || !window.makeFirstResponder(back) {
                window.takeKeyboardBack()
            }
        }
        removeFromSuperview()
        KeyViewLoop.refresh(in: window)
        onClose?()
    }

    override func takeEscape() -> Bool {
        close()
        return true
    }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    /// The second click of a double click on the control that opened it leaves it open.
    override func mouseDown(with event: NSEvent) {
        if event.clickCount < 2, !card.frame.contains(convert(event.locationInWindow, from: nil)) { close() }
    }
    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func scrollWheel(with event: NSEvent) {}
    override func keyDown(with event: NSEvent) { if Key.isEscape(event) { close() } }
}

/// A card under the control that opened it, with a form or details in it.
final class AnchoredCard: AnchoredSurface {
    private lazy var x = card.leadingAnchor.constraint(equalTo: leadingAnchor)
    private lazy var y = card.topAnchor.constraint(equalTo: topAnchor)

    /// Nil when `anchor` is in no window. `focus` has the keyboard first: a field with its text selected.
    static func open(_ content: NSView, from anchor: NSView, id: String, label: String, focus: NSView? = nil) -> AnchoredCard? {
        let card = AnchoredCard(content, from: anchor)
        card.setGroup(id, label: label)
        // It is as large as what is in it, and lays itself out again when that grows.
        card.card.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([card.x, card.y])
        return card.open(focus: focus) ? card : nil
    }

    /// The control may move while the card is open, and what the card says may grow.
    override func layout() {
        if let anchor, anchor.window === window {
            let from = convert(anchor.bounds, from: anchor), size = card.fittingSize
            x.constant = max(8, min(from.minX, bounds.width - size.width - 8))
            y.constant = max(8, min(from.maxY + 4, bounds.height - size.height - 8))
        }
        super.layout()
    }
}

extension NSWindow {
    /// Whether something lies over what the window shows and has its keys: a menu or a card, the preview of an
    /// aperture, a sheet or a popover.
    var isCovered: Bool {
        attachedSheet != nil || contentView?.subviews.contains { $0 is AnchoredSurface || $0 is PreviewBackdrop } == true
            || childWindows?.contains { $0.isVisible && ($0 is NSPanel || NSStringFromClass(type(of: $0)).contains("Popover")) } == true
    }
}

// MARK: - Menu

/// A menu drawn in the window, under the control that opened it: never a native one. Up and Down move,
/// Return and Space pick, Escape closes.
final class MenuSurface: AnchoredSurface {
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

    private let minWidth: CGFloat
    private let rows = Stack.column(spacing: 0), scroll: OpticalScroll
    private var pointer = PointerRest()

    /// Opens a menu under `anchor`, or over it where there is more room, in the place of a menu that is open.
    /// Nil when `anchor` is in no window or there is nothing to list.
    @discardableResult
    static func open(
        _ items: [Item], from anchor: NSView, label: String, minWidth: CGFloat = 220, onClose: (@MainActor () -> Void)? = nil
    ) -> MenuSurface? {
        guard !items.isEmpty else { return nil }
        for shown in anchor.window?.contentView?.subviews ?? [] { (shown as? MenuSurface)?.close() }
        let menu = MenuSurface(items, anchor, label: label, minWidth: minWidth)
        guard menu.open() else { return nil }
        menu.onClose = onClose
        NotificationCenter.default.addObserver(
            menu, selector: #selector(close), name: NSWindow.didResignKeyNotification, object: menu.window)
        menu.reveal()
        menu.scroll.flashScrollers()
        return menu
    }

    private init(_ items: [Item], _ anchor: NSView, label: String, minWidth: CGFloat) {
        self.items = items
        self.minWidth = minWidth
        scroll = OpticalScroll(rows, fills: true)
        super.init(scroll, from: anchor, insets: NSEdgeInsets(top: 5, left: 5, bottom: 5, right: 5))
        scroll.verticalScrollElasticity = .none
        setAccessibilityElement(true)
        setAccessibilityRole(.menu)
        setAccessibilityLabel(label)
        cursor = (items.first { $0.isPickable && $0.isChecked == true } ?? items.first(where: \.isPickable))?.id
        show()
    }

    private func pick(_ id: String?) {
        guard let item = items.first(where: { $0.id == id }), item.isPickable else { return }
        // Closed first: what the choice opens may take the keyboard.
        close()
        item.onPick?()
    }

    private func show() {
        if !items.contains(where: { $0.id == cursor && $0.isPickable }) { cursor = items.first(where: \.isPickable)?.id }
        rows.sync(items, make: { MenuRow($0) }, update: { row, item in
            row.show(item)
            row.isOn = item.id == cursor
            row.onPress = { [weak self] in self?.pick(item.id) }
            row.onHover = { [weak self, weak row] in
                if let self, let place = row?.pointer, pointer.moved(to: place) { move(to: item.id) }
            }
        })
        needsLayout = true
    }

    /// Only the two rows change: a menu can be long.
    private func move(to id: String) {
        guard id != cursor, items.first(where: { $0.id == id })?.isPickable == true else { return }
        row(cursor)?.isOn = false
        cursor = id
        guard let row = row(id) else { return }
        row.isOn = true
        NSAccessibility.post(element: row, notification: .focusedUIElementChanged)
    }

    private func move(by step: Int) {
        let pickable = items.filter(\.isPickable).map(\.id)
        guard let at = pickable.firstIndex(where: { $0 == cursor }), pickable.indices.contains(at + step) else { return }
        move(to: pickable[at + step])
        reveal()
    }

    private func row(_ id: String?) -> MenuRow? { rows.arrangedSubviews.lazy.compactMap { $0 as? MenuRow }.first { $0.item.id == id } }

    /// Only the keyboard scrolls the list: one that moved with the pointer would take the row from
    /// under it.
    private func reveal() {
        guard let row = row(cursor) else { return }
        row.scrollToVisible(row.bounds)
    }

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

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case Key.down: move(by: 1)
        case Key.up: move(by: -1)
        case _ where Key.press.contains(event.keyCode) && event.isPlain && !event.isARepeat: pick(cursor)
        default: super.keyDown(with: event)
        }
    }

    /// Every key is the menu's while it is open, those held with Command too.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isOpen, event.type == .keyDown else { return false }
        keyDown(with: event)
        return true
    }
}

private final class MenuRow: RowButton {
    private(set) var item: MenuSurface.Item

    private let title: OpticalLabel
    private let check = Glyph("checkmark", size: 10, weight: .semibold, .ink)
    private let symbol: Glyph?
    private let detail = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.caption - 1)
    private let shortcut = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.micro - 1)

    init(_ item: MenuSurface.Item) {
        self.item = item
        let isHeading = item.kind == .heading, isDivider = item.kind == .divider
        title = isHeading ? .heading(item.title) : OpticalLabel(item.title, size: Plex.Size.small)
        symbol = item.symbol.map { Glyph($0, size: 12, weight: .regular) }
        let gap = Stack.gap()
        gap.widthAnchor.constraint(greaterThanOrEqualToConstant: 5).isActive = true
        [check, symbol].forEach { $0?.fix(width: 14) }
        super.init(
            isDivider ? [] : [check, symbol, title, detail, gap, shortcut], label: item.title, id: item.id,
            height: isDivider ? 11 : DesignTokens.Layout.rowHeight)
        setAccessibilityRole(isHeading ? .staticText : .menuItem)
        guard isDivider else { return }
        setAccessibilityElement(false)
        let line = OpticalDivider()
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), line.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
        ])
    }

    override var takesPresses: Bool { super.takesPresses && item.kind == .choice }
    /// The menu holds the keyboard, and moves its cursor along the rows.
    override var acceptsFirstResponder: Bool { false }

    func show(_ item: MenuSurface.Item) {
        self.item = item
        title.text = item.title
        if item.kind == .choice { title.paint = ink(plain: .ink) }
        if let name = item.symbol { symbol?.symbol = name }
        symbol?.paint = ink(plain: .ink2)
        // A hidden view leaves its row, and an unchecked one keeps the titles in line.
        check.isHidden = item.isChecked == nil
        check.alphaValue = item.isChecked == true ? 1 : 0
        detail.say(item.detail)
        shortcut.say(item.shortcut)
        isEnabled = item.isEnabled
        setAccessibilityLabel(item.title)
        needsDisplay = true
    }

    private func ink(plain: Paint) -> Paint {
        switch item.tone {
        case .plain: plain
        case .good: .emerald
        case .attention: .amberText
        case .danger: .carmine
        }
    }

    override func updateLayer() {
        super.updateLayer()
        // Only the row the keyboard is on is lit, which the pointer moves too.
        plate.style = isOn ? .flat(.e4) : nil
        setAccessibilitySelected(item.isChecked == true)
        setAccessibilityFocused(isOn)
    }
}

// MARK: - Picker

/// A button that shows what is picked and lists the choices in a menu drawn in the window. The items say
/// which one is picked and what picking another does.
final class OpticalPicker: Pressable {
    /// The menu it opened, while that one is open.
    private(set) weak var opened: MenuSurface?
    private let words: OpticalLabel
    private let placeholder: String
    private var items: [MenuSurface.Item] = []

    /// `width` is that of the button, whatever is picked; nil is as wide as what is picked.
    init(_ placeholder: String, label: String, id: String? = nil, width: CGFloat? = nil, compact: Bool = false) {
        self.placeholder = placeholder
        words = OpticalLabel("", .ink3, size: compact ? Plex.Size.small : Plex.Size.body).spreading(1)
        super.init(label: label, id: id, plate: .raised)
        if width == nil { _ = words.holding(.defaultHigh) }
        pin(Stack.filled([words, Glyph("chevron.up.chevron.down", size: compact ? 8 : 9, weight: .semibold, .ink3)]), x: compact ? 7 : 9)
        fix(width: width, height: Metrics.controlHeight(compact: compact))
        setContentHuggingPriority(.required, for: .horizontal)
        setAccessibilityRole(.popUpButton)
        onPress = { [weak self] in self?.open() }
        show([])
    }

    /// `standing` takes the place of the placeholder, such as while the choices are being read.
    func show(_ items: [MenuSurface.Item], standing: String? = nil) {
        self.items = items
        let picked = items.first { $0.isChecked == true }
        words.text = picked?.title ?? standing ?? placeholder
        words.paint = picked == nil ? .ink3 : .ink
        setAccessibilityValue(words.text)
        opened?.items = items
        needsDisplay = true
    }

    override var takesPresses: Bool { super.takesPresses && !items.isEmpty }

    private func open() {
        opened = MenuSurface.open(items, from: self, label: accessibilityLabel() ?? "", minWidth: max(bounds.width, 160)) { [weak self] in
            self?.needsDisplay = true
        }
        needsDisplay = true
    }

    override func updateLayer() {
        super.updateLayer()
        plate.style = opened?.isOpen == true ? .well : .raised
        alphaValue = isEnabled && !items.isEmpty ? 1 : Metrics.disabledOpacity
    }
}
