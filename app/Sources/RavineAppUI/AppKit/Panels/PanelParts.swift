import AppKit
import QuartzCore
import RavineAppCore

// What the floating panels are made of, on the primitives: the pane that follows the model, the parts
// of a body that come and go, and the bars, notes and commands every panel shows the same way.

/// A pane that also acts: `update()` writes what it shows, and `follow()` is what it does when
/// something changes, for as long as it is in a window.
class FollowingPane: Pane {
    private var follows: [Task<Void, Never>] = []

    /// What the pane does when something changes (`followShell`).
    func follow() -> [Task<Void, Never>] { [] }
    /// The pane came into a window, or left it.
    func mounted(_ isMounted: Bool) {}

    /// The keyboard is in the pane while none of its fields has it.
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for task in follows { task.cancel() }
        follows = window == nil ? [] : follow()
        mounted(window != nil)
        needsUpdateConstraints = true
    }
}

/// A floating panel of the window, over what every part of the window reads.
class PanelPane: FollowingPane {
    let model: ShellModel

    init(_ model: ShellModel, background: Paint? = .e3) {
        self.model = model
        super.init(background: background)
    }
}

/// One part of a panel's body. The parts are listed again at each update, and the view of a part is
/// kept for as long as a part of its `id` is listed: a part that says something else has another `id`.
struct PanelBlock: Identifiable {
    let id: String
    let make: @MainActor () -> NSView

    init(_ id: String, _ make: @escaping @MainActor () -> NSView) {
        self.id = id
        self.make = make
    }

    /// A view the panel keeps and writes itself, shown while it is listed.
    static func kept(_ id: String, _ view: NSView) -> PanelBlock { PanelBlock(id) { view } }

    /// Text of as many lines as it takes.
    static func text(
        _ text: String, _ paint: Paint = .ink2, size: CGFloat = Plex.Size.small, weight: NSFont.Weight = .regular,
        face: OpticalLabel.Face = .sans, lines: Int = 0, selects: Bool = false
    ) -> PanelBlock {
        PanelBlock("text.\(paint).\(size).\(text)") {
            let label = OpticalLabel(text, paint, face: face, size: size, weight: weight, lines: lines)
            label.isSelectable = selects
            label.setContentHuggingPriority(.init(200), for: .horizontal)
            return label
        }
    }

    static func heading(_ text: String) -> PanelBlock { PanelBlock("heading.\(text)") { OpticalLabel.heading(text) } }

    /// The title of a group of rows, with room over it unless it is the first.
    static func section(_ title: String, isFirst: Bool) -> PanelBlock {
        PanelBlock("section.\(title).\(isFirst)") {
            let label = OpticalLabel.heading(title), box = Pane()
            label.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(label)
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: box.topAnchor, constant: isFirst ? 0 : 8),
                label.bottomAnchor.constraint(equalTo: box.bottomAnchor), label.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                label.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor),
            ])
            return box
        }
    }
    static func note(_ tone: PanelTone, _ text: String, detail: String? = nil) -> PanelBlock {
        PanelBlock("note.\(tone).\(text).\(detail ?? "")") { NoteBox(tone, text, detail: detail) }
    }
    static func command(_ command: String) -> PanelBlock { PanelBlock("command.\(command)") { CommandBox(command) } }
    static var line: PanelBlock { PanelBlock("line") { OpticalDivider() } }

    /// Bars in the place of lines that are still being read, which VoiceOver reads as `label`.
    static func reading(_ label: String, widths: [CGFloat], rowHeight: CGFloat = 16) -> PanelBlock {
        PanelBlock("reading.\(label).\(widths)") {
            let rows = widths.map { width -> NSView in
                let bar = Pane(background: .e4), row = Pane()
                bar.layer?.cornerRadius = 4.5
                bar.fix(width: width, height: 9)
                row.fix(height: rowHeight)
                row.center(bar)
                bar.leadingAnchor.constraint(equalTo: row.leadingAnchor).isActive = true
                return row
            }
            let column = Stack.column(rows, spacing: 0)
            column.setAccessibilityElement(true)
            column.setAccessibilityRole(.progressIndicator)
            column.setAccessibilityLabel(label)
            return column
        }
    }
    /// Takes the room that is left in a row.
    static var gap: PanelBlock { PanelBlock("gap") { panelGap() } }

    /// How something stands, with its mark, and what can be done about it at the trailing edge.
    static func state(_ tone: PanelTone, _ text: String, _ trailing: NSView? = nil) -> PanelBlock {
        PanelBlock("state.\(tone).\(text)") {
            let label = OpticalLabel(text, tone == .neutral ? .ink2 : .ink, lines: 0)
            label.setContentHuggingPriority(.init(200), for: .horizontal)
            let row = Stack.row([tone.mark(), label, trailing].compactMap { $0 })
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
            return row
        }
    }

    /// Parts under one another with `insets` around them, as one part.
    static func group(_ id: String, _ blocks: [PanelBlock], spacing: CGFloat = 8, x: CGFloat = 14, y: CGFloat = 12, on paint: Paint? = nil) -> PanelBlock {
        PanelBlock("group.\(id).\(blocks.map(\.id).joined(separator: "|"))") {
            let column = Stack.column(spacing: spacing)
            column.show(blocks)
            let box = Pane(background: paint)
            box.pin(column, x: x, y: y)
            return box
        }
    }
}

extension NSView {
    /// A line one pixel thick along the top or the bottom of the view.
    func edgeLine(atTop: Bool) {
        let line = OpticalDivider()
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([
            atTop ? line.topAnchor.constraint(equalTo: topAnchor) : line.bottomAnchor.constraint(equalTo: bottomAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
}

/// A view of no size of its own that takes the room left in a row.
@MainActor func panelGap() -> NSView {
    let gap = NSView()
    gap.setContentHuggingPriority(.init(1), for: .horizontal)
    gap.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return gap
}

extension Stack {
    /// Shows `blocks` in this order. A second block of one `id` is another view. The keyboard goes back
    /// to the window when the view that had it is no longer listed.
    func show(_ blocks: [PanelBlock]) {
        var seen: [String: Int] = [:]
        let unique = blocks.map { block -> PanelBlock in
            seen[block.id, default: 0] += 1
            return seen[block.id] == 1 ? block : PanelBlock("\(block.id)#\(seen[block.id] ?? 0)", block.make)
        }
        sync(unique, make: { $0.make() }, update: { _, _ in })
        if let window, let left = window.firstResponder as? NSView, left.window !== window { window.makeFirstResponder(nil) }
    }
}

/// What a note or a row says by its mark as well as its color.
enum PanelTone: Sendable {
    case neutral, busy, ok, amber, bad

    @MainActor func mark(size: CGFloat = 11) -> NSView? {
        switch self {
        case .neutral: nil
        case .busy: Spinner(size: size)
        case .ok: Glyph("checkmark", size: size, weight: .semibold, .emeraldText)
        case .amber: Glyph("exclamationmark.triangle", size: size, .amberText)
        case .bad: Glyph("exclamationmark.triangle", size: size, .carmine)
        }
    }

    var wash: Paint {
        switch self {
        case .neutral, .busy: .e0
        case .ok: .emeraldWash
        case .amber: .amberWash
        case .bad: .carmineWash
        }
    }

    var edge: Paint {
        switch self {
        case .neutral, .busy: .line
        case .ok: .emerald
        case .amber: .amber
        case .bad: .carmine
        }
    }
}

// MARK: - Bars

/// The bar at the top of a panel: the way back, its name, and the way out.
final class PanelHead: Pane {
    let title = OpticalLabel(size: Plex.Size.title, weight: .semibold)
    let back: OpticalButton?
    let close: OpticalButton
    private let row: Stack

    /// `beside` stands after the name, and `trailing` before the way out.
    init(
        _ text: String, closeID: String, back: (title: String, id: String)? = nil, beside: [NSView] = [], trailing: [NSView] = [],
        height: CGFloat = 44
    ) {
        self.back = back.map { OpticalButton($0.title, symbol: "chevron.left", style: .subtle, compact: true, id: $0.id) }
        close = OpticalButton(symbol: "xmark", style: .subtle, id: closeID, tip: "Close (esc)")
        let leading: [NSView?] = [self.back, title]
        row = Stack.row(leading.compactMap { $0 } + beside + [panelGap()] + trailing + [close], spacing: 8)
        super.init()
        title.text = text
        title.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        pin(row)
        fix(height: height)
        showsBack = false
        indent()
    }

    var showsBack = false {
        didSet {
            back?.isHidden = !showsBack
            indent()
        }
    }

    private func indent() { row.edgeInsets = NSEdgeInsets(top: 0, left: showsBack && back != nil ? 6 : 14, bottom: 0, right: 8) }
}

/// The bar at the foot of a panel: what it says of its action, then its buttons.
final class PanelFoot: Pane {
    let row = Stack.row(spacing: 8)

    init() {
        super.init(background: .e2)
        edgeLine(atTop: true)
        pin(row, x: 14, y: 8)
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    }
}

/// Scrolls `document`. It is as high as the document while the panel has the room, unless it `fills`
/// a height given from outside.
final class PanelScroll: NSScrollView {
    init(_ document: NSView, fills: Bool = false, minHeight: CGFloat = 0) {
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        let holder = Holder()
        holder.pin(document)
        holder.translatesAutoresizingMaskIntoConstraints = false
        documentView = holder
        let whole = heightAnchor.constraint(equalTo: holder.heightAnchor)
        whole.priority = .defaultHigh
        let least = heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight)
        least.priority = .defaultHigh
        NSLayoutConstraint.activate([
            holder.topAnchor.constraint(equalTo: contentView.topAnchor),
            holder.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            holder.widthAnchor.constraint(equalTo: contentView.widthAnchor), least,
        ])
        whole.isActive = !fills
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private final class Holder: NSView { override var isFlipped: Bool { true } }
}

/// One choice among many, in a menu drawn in the window under its button: never a native one.
final class PanelPicker<Value: Hashable>: Pressable {
    struct Option {
        let value: Value
        /// What the button and the row say; also the row's accessibility identifier.
        let title: String
        var detail: String?
        var isEnabled = true
    }

    private(set) var options: [Option] = []
    private(set) var selected: Value?
    var onPick: (@MainActor (Value) -> Void)?
    /// The menu it opened, while that one is open.
    private(set) weak var opened: MenuSurface?

    private let words = OpticalLabel(size: Plex.Size.small, weight: .medium)
    private let placeholder: String

    init(label: String, id: String?, placeholder: String = "") {
        self.placeholder = placeholder
        super.init(label: label, id: id, plate: .raised)
        pin(Stack.row([words, panelGap(), Glyph("chevron.up.chevron.down", size: 9, .ink3)], spacing: 6), x: 9)
        fix(height: Metrics.controlHeight(compact: false))
        setAccessibilityRole(.popUpButton)
        onPress = { [weak self] in self?.open() }
    }

    func show(_ options: [Option], selected: Value?) {
        self.options = options
        self.selected = selected
        words.text = options.first { $0.value == selected }?.title ?? placeholder
        setAccessibilityValue(words.text)
    }

    func open() {
        // Two rows of one title are two rows: the second takes its place in the list as well.
        let items = options.enumerated().map { index, option in
            let isSecond = options.prefix(index).contains { $0.title == option.title }
            return MenuSurface.Item(
                id: isSecond ? "\(option.title) \(index)" : option.title, title: option.title, detail: option.detail,
                isChecked: option.value == selected, isEnabled: option.isEnabled, onPick: { [weak self] in self?.onPick?(option.value) })
        }
        opened = MenuSurface.open(items, from: self, label: accessibilityLabel() ?? "", minWidth: bounds.width)
    }
}

// MARK: - Notes, commands and progress

/// A boxed region of a panel: one color, a hairline around it, and the corners of a control.
class BoxPane: Pane {
    private let edge: Paint
    /// How faint the hairline is, for an edge of a color that has no transparency of its own.
    private let edgeAlpha: CGFloat?

    init(_ fill: Paint = .e2, edge: Paint = .line, edgeAlpha: CGFloat? = nil) {
        self.edge = edge
        self.edgeAlpha = edgeAlpha
        super.init(background: fill)
        layer?.cornerRadius = DesignTokens.Radius.control
        layer?.cornerCurve = .continuous
    }

    override func updateLayer() {
        super.updateLayer()
        layer?.borderWidth = 1 / pixelScale
        layer?.borderColor = (edgeAlpha.map(edge.color.withAlphaComponent) ?? edge.color).cgColor
    }
}

/// A boxed line that says how something stands, with what to know about it under it.
final class NoteBox: BoxPane {
    init(_ tone: PanelTone, _ text: String, detail: String? = nil) {
        let plain = tone == .neutral || tone == .busy
        super.init(tone.wash, edge: tone.edge, edgeAlpha: plain ? nil : 0.35)
        let said = OpticalLabel(text, size: Plex.Size.small, lines: 0)
        let more = detail.map { OpticalLabel($0, .ink2, size: Plex.Size.small, lines: 0) }
        for label in [said, more] { label?.isSelectable = true }
        let words = Stack.column([said, more].compactMap { $0 }, spacing: 3)
        let row = Stack.row([tone.mark(), words].compactMap { $0 })
        row.alignment = .top
        pin(row, x: 10, y: 8)
    }
}

/// A command to run in a terminal, whole however long it is, with a button that copies it.
final class CommandBox: Pane {
    let command: String

    init(_ command: String) {
        self.command = command
        super.init()
        let text = OpticalLabel(command, face: .mono, size: Plex.Size.caption, lines: 0)
        text.isSelectable = true
        text.setContentHuggingPriority(.init(200), for: .horizontal)
        let copy = OpticalButton(DesignCopy.Onboarding.copy, symbol: "doc.on.doc", style: .subtle, compact: true)
        copy.onPress = { [weak copy] in
            Clipboard.copy(command)
            copy?.title = DesignCopy.Onboarding.copied
            Task { [weak copy] in
                try? await Task.sleep(for: .milliseconds(1300))
                copy?.title = DesignCopy.Onboarding.copy
            }
        }
        pin(PlateView(.recessed))
        let row = Stack.row([text, copy])
        row.alignment = .top
        pin(row, x: 9, y: 6)
    }
}

/// A thin bar that fills with `fraction`. With none, how far the work is cannot be told: a part of the
/// bar glides, and stands in the middle under Reduce Motion.
final class ProgressBar: Pane {
    var fraction: Double? { didSet { if fraction != oldValue { needsLayout = true } } }
    private let fill = Pane(background: .clay)

    init(fraction: Double? = nil, track: Paint = .e4) {
        self.fraction = fraction
        super.init(background: track)
        for view in [self, fill] {
            view.layer?.cornerRadius = 2
            view.layer?.masksToBounds = true
        }
        fill.translatesAutoresizingMaskIntoConstraints = true
        addSubview(fill)
        fix(height: 4)
        setAccessibilityElement(false)
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        fill.layer?.removeAnimation(forKey: "glide")
        guard let fraction else {
            let bar = max(24, width * 0.32)
            fill.frame = NSRect(x: (width - bar) / 2, y: 0, width: bar, height: bounds.height)
            guard window != nil, width > bar, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let glide = CABasicAnimation(keyPath: "transform.translation.x")
            (glide.fromValue, glide.toValue, glide.duration) = (-(width - bar) / 2, (width - bar) / 2, 1.1)
            (glide.autoreverses, glide.repeatCount) = (true, .infinity)
            glide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fill.layer?.add(glide, forKey: "glide")
            return
        }
        let part = min(1, max(0, fraction))
        fill.frame = NSRect(x: 0, y: 0, width: part > 0 ? max(4, width * part) : 0, height: bounds.height)
    }

    /// A layer that leaves the screen loses its animations.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }
}
