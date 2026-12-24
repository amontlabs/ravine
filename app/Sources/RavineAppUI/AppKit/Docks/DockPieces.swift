import AppKit
import RavineAppCore
import RavineClient

// The small parts the docks and the Settings window are made of.

// MARK: - Places

extension Stack {
    /// `leading` from the start, `trailing` against the end, and what is left over between them.
    static func bar(_ leading: [NSView], _ trailing: [NSView] = [], spacing: CGFloat = 8) -> Stack {
        let room = NSView()
        room.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = Stack.row(leading + [room] + trailing, spacing: spacing)
        bar.distribution = .fill
        return bar
    }

    /// A row its views fill, each as wide as it asks and the one that hugs least taking the rest.
    static func filled(_ views: [NSView], spacing: CGFloat = 6) -> Stack {
        let row = Stack.row(views, spacing: spacing)
        row.distribution = .fill
        return row
    }
}

extension NSView {
    /// Shows or hides the view. One that hides gives the keyboard back to the window first, so it is
    /// never left in a field nobody sees.
    func setShown(_ on: Bool) {
        guard isHidden == on else { return }
        if !on, let window, let holder = window.firstResponder as? NSView, holder.isDescendant(of: self) {
            window.makeFirstResponder(nil)
        }
        isHidden = !on
    }

    /// Makes the view a group that VoiceOver and the tools that drive the app find as `id`.
    func setGroup(_ id: String?, label: String? = nil) {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        if let id { setAccessibilityIdentifier(id) }
        if let label { setAccessibilityLabel(label) }
    }
}

/// Holds `content` on the middle line of a first row `height` high, beside something that may go on under
/// it.
final class DockLead: NSView {
    init(_ content: NSView, height: CGFloat) {
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        fix(height: height)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

/// The content of a dock, scrolled when it is higher than the dock.
final class DockScroll: NSScrollView {
    init(_ content: NSView) {
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        automaticallyAdjustsContentInsets = false
        documentView = content
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: contentView.topAnchor),
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            content.widthAnchor.constraint(equalTo: contentView.widthAnchor),
        ])
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// The scroller lies over the content also for a person whose Mac always shows scroll bars: one beside
    /// it would leave the dock's rows less than their width. macOS sets the style of every scroll view
    /// again when that setting or the mouse changes.
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }
}

/// A form sunk one level under the dock.
final class DockCard: NSView {
    init(_ content: NSView, _ paint: Paint = .e1) {
        super.init(frame: .zero)
        pin(PlateView(.flat(paint)))
        pin(content, x: 8, y: 8)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Words

/// The title of a section, how many it lists, and what stands at its end.
final class DockTitle: NSView {
    private let counted = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.micro, weight: .medium)

    init(_ title: String, mark: NSView? = nil, trailing: [NSView] = []) {
        super.init(frame: .zero)
        let words = OpticalLabel.heading(title)
        words.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        pin(Stack.bar([words, counted, mark].compactMap { $0 }, trailing))
        counted.isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var count: Int? {
        didSet {
            counted.text = count.map(WorkbenchFormat.number) ?? ""
            counted.isHidden = count == nil
        }
    }
}

/// A sentence beside what it is about: why something asked for was not done, or what to know before
/// it is. It takes no room while it has nothing to say.
final class DockNotice: NSView {
    enum Tone: Sendable { case neutral, alert, attention }

    let words = OpticalLabel("", size: Plex.Size.small, lines: 0)
    private let glyph: Glyph

    init(_ text: String? = nil, _ tone: Tone = .alert, symbol: String = "exclamationmark.triangle") {
        let (ink, mark): (Paint, Paint) = switch tone {
        case .neutral: (.ink2, .ink3)
        case .alert: (.carmine, .carmine)
        case .attention: (.amberText, .amberText)
        }
        glyph = Glyph(symbol, mark)
        super.init(frame: .zero)
        words.paint = ink
        let row = Stack.filled([DockLead(glyph, height: 16), words], spacing: 8)
        row.alignment = .top
        pin(row, x: 6, y: 5)
        isHidden = true
        self.text = text
        say()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var text: String? { didSet { if text != oldValue { say() } } }

    private func say() {
        words.text = text ?? ""
        isHidden = text == nil
    }
}

// MARK: - Rows

/// One line of a dock's list. It lights up under the pointer, and keeps a Clay edge while something
/// else in the window points at it.
final class DockRow: NSView {
    var isLit = false { didSet { if isLit != oldValue { show() } } }

    private let plate = PlateView(nil)
    private let edge = Pane(background: .clay)
    private var isHovering = false { didSet { if isHovering != oldValue { show() } } }

    /// `high` is a row of two lines, as high as they are.
    init(_ leading: [NSView], _ trailing: [NSView] = [], high: Bool = false) {
        super.init(frame: .zero)
        pin(plate, x: -8)
        edge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(edge)
        edge.fix(width: 2)
        let bar = Stack.bar(leading, trailing)
        // A button at the end lines up its symbol, not its plate, with the text above the list.
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
        pin(bar, x: -4, y: high ? 6 : 0)
        let height = high
            ? heightAnchor.constraint(greaterThanOrEqualToConstant: 30) : heightAnchor.constraint(equalToConstant: 30)
        NSLayoutConstraint.activate([
            height, edge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -8),
            edge.topAnchor.constraint(equalTo: topAnchor, constant: 5), edge.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        show()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func show() {
        plate.style = isLit || isHovering ? .flat(.e3) : nil
        edge.isHidden = !isLit
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }
    override func viewDidMoveToWindow() { isHovering = false }

    /// The small button that takes the row away. `label` names what it takes; `tip` says it short.
    static func remove(_ label: String = "", tip: String) -> OpticalButton {
        OpticalButton(symbol: "xmark", style: .subtle, compact: true, label: label, tip: tip)
    }
}

/// A change that was sent and is not done yet: dashes, a spinner, and what is under way. It never looks
/// like a row of what the engine holds.
final class DockGhost: NSView {
    private let progress = OpticalLabel("", .ink2, size: Plex.Size.small)
    private let subject = OpticalLabel("", .ink2, face: .mono, size: Plex.Size.small - 1, cut: .byTruncatingMiddle)

    init() {
        super.init(frame: .zero)
        pin(PlateView(.ghost), x: 0.5)
        progress.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        pin(Stack.bar([Spinner(size: 11), progress, subject]), x: 8)
        fix(height: 30)
        setGroup(nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    fileprivate func show(_ ghost: DockGhosts.Ghost) {
        progress.text = ghost.progress
        subject.text = ghost.subject ?? ""
        setAccessibilityLabel([ghost.progress, ghost.subject].compactMap { $0 }.joined(separator: ", "))
    }
}

/// The changes under way of one list, at its end.
final class DockGhosts: NSView {
    struct Ghost: Equatable {
        /// What is under way, from `DesignCopy.Progress`.
        let progress: String
        /// What it is done to, such as a host. Nil for a change not asked here, whose subject the engine
        /// does not tell.
        var subject: String?
    }

    private struct Place: Identifiable {
        let id: Int
        let ghost: Ghost
    }

    private let rows = Stack.column(spacing: 2)

    init() {
        super.init(frame: .zero)
        pin(rows, y: 1)
        isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// A row holds nothing of its own, so it is known by its place.
    var ghosts: [Ghost] = [] {
        didSet {
            guard ghosts != oldValue else { return }
            rows.sync(ghosts.enumerated().map(Place.init), make: { _ in DockGhost() }, update: { $0.show($1.ghost) })
            isHidden = ghosts.isEmpty
        }
    }
}

// MARK: - Controls

/// A button that shows what is picked and lists the choices in a menu drawn in the window. The items say
/// which one is picked and what picking another does.
final class DockPicker: Pressable {
    private let words = OpticalLabel("", .ink3)
    private let placeholder: String
    private var items: [MenuSurface.Item] = []
    private weak var opened: MenuSurface?

    /// `width` is that of the button, whatever is picked; nil is as wide as what is picked.
    init(_ placeholder: String, label: String, width: CGFloat? = nil, compact: Bool = false) {
        self.placeholder = placeholder
        super.init(label: label, id: nil, plate: .raised)
        words.font = Plex.sans(compact ? Plex.Size.small : Plex.Size.body)
        words.setContentHuggingPriority(.init(1), for: .horizontal)
        if width == nil { words.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal) }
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
        opened = MenuSurface.open(items, from: self, label: accessibilityLabel() ?? "") { [weak self] in self?.needsDisplay = true }
        needsDisplay = true
    }

    override func updateLayer() {
        super.updateLayer()
        plate.style = opened?.isOpen == true ? .well : .raised
        alphaValue = isEnabled && !items.isEmpty ? 1 : Metrics.disabledOpacity
    }
}

/// One choice among a few that are read as sentences: a ring with a Clay dot in the one that holds, its
/// words, and a line under them.
final class DockChoice: Pressable {
    var isOn = false { didSet { if isOn != oldValue { show() } } }
    /// It was asked and is not in force yet.
    var isBusy = false { didSet { if isBusy != oldValue { show() } } }

    private let ring = CAShapeLayer(), dot = CAShapeLayer()
    private let spinner = Spinner(size: 11)
    private let isCard: Bool

    /// A `card` stands on a plate of its own, edged in Clay when it holds.
    init(_ title: String, why: String? = nil, id: String, card: Bool = false, onPress: (@MainActor () -> Void)? = nil) {
        isCard = card
        super.init(label: title, id: id)
        self.onPress = onPress
        let mark = NSView()
        mark.wantsLayer = true
        mark.fix(width: 14, height: 14)
        for (shape, inset) in [(ring, 0.75), (dot, 4)] {
            shape.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 14, height: 14).insetBy(dx: inset, dy: inset), transform: nil)
            shape.fillColor = nil
            mark.layer?.addSublayer(shape)
        }
        let words = OpticalLabel(title, size: card ? Plex.Size.body : Plex.Size.small, weight: card ? .medium : .regular, lines: 0)
        let more = why.map { OpticalLabel($0, .ink2, size: Plex.Size.small, lines: 0) }
        let row = Stack.filled([DockLead(mark, height: card ? 18 : 16), Stack.column([words, more].compactMap { $0 }, spacing: 2), spinner], spacing: card ? 10 : 8)
        row.alignment = .top
        pin(row, x: card ? 10 : 0, y: card ? 8 : 4)
        setAccessibilityRole(.radioButton)
        setAccessibilityHelp(why)
        show()
    }

    override var takesPresses: Bool { super.takesPresses && !isBusy }

    private func show() {
        spinner.isHidden = !isBusy
        setAccessibilityValue(isOn ? 1 : 0)
        setAccessibilitySelected(isOn)
        needsDisplay = true
    }

    override func updateLayer() {
        super.updateLayer()
        ring.strokeColor = (isOn ? Paint.clay : .line2).color.cgColor
        ring.lineWidth = isOn ? 1.5 : 1
        dot.fillColor = isOn ? Paint.clay.color.cgColor : nil
        guard isCard else { return }
        plate.style = .flat(isOn ? .clayWash : phase == .rest ? .e2 : .e3)
        layer?.cornerRadius = DesignTokens.Radius.control
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = (isOn ? Paint.clay : .line).color.cgColor
    }
}

/// Hosts one after the other, a new line started where the next one does not fit in `width`.
final class DockPills: NSView {
    /// Takes a host out of the list. Set before the hosts are: a pill has its button only with it.
    var onRemove: (@MainActor (String) -> Void)?
    var hosts: [String] = [] { didSet { if hosts != oldValue { show() } } }

    private let width: CGFloat
    private lazy var height = heightAnchor.constraint(equalToConstant: 0)

    init(width: CGFloat) {
        self.width = width
        super.init(frame: .zero)
        height.isActive = true
        isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func show() {
        subviews.forEach { $0.removeFromSuperview() }
        var place = NSPoint.zero
        for host in hosts {
            let remove = onRemove.map { act in { @MainActor in act(host) } }
            let pill = OpticalPill(host, removeLabel: "Remove \(host)", onRemove: remove)
            let size = NSSize(width: min(pill.fittingSize.width, width), height: 20)
            if place.x > 0, place.x + size.width > width { place = NSPoint(x: 0, y: place.y + 24) }
            pill.frame = NSRect(origin: place, size: size)
            addSubview(pill)
            place.x += size.width + 4
        }
        height.constant = hosts.isEmpty ? 0 : place.y + 20
        isHidden = hosts.isEmpty
    }
}

extension OpticalField {
    /// Escape takes the keyboard out of the field, and closes nothing around it.
    func leavingOnEscape() -> OpticalField {
        onEscape = { [weak self] in
            self?.blur()
            return true
        }
        return self
    }
}

/// Remembers the last value given, to do something once each time it is another.
struct DockLast<Value: Equatable> {
    private var value: Value?

    /// Whether `next` is another value than the one before it.
    mutating func isNew(_ next: Value) -> Bool {
        guard next != value else { return false }
        value = next
        return true
    }
}
