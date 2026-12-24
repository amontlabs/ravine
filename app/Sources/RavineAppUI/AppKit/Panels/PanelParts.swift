import AppKit
import QuartzCore
import RavineAppCore

// What the floating panels are made of, on the primitives: the parts of a body that come and go, and the bars
// and commands every panel shows the same way.

/// A floating panel of the window, over what every part of the window reads. The keyboard is in the panel
/// while none of its fields has it.
class PanelPane: ModelPane {
    override init(_ model: ShellModel, background: Paint? = .e3) { super.init(model, background: background) }

    override var acceptsFirstResponder: Bool { true }
    override func takeEscape() -> Bool { model.unwind() }
}

/// One part of a panel's body. The parts are listed again at each update. The view of a part is kept for as
/// long as a part of its `id` is listed, and `update` writes it each time: what a press does is what the part
/// listed last says. A part with no `update` says something else under another `id`.
struct PanelBlock: Identifiable {
    let id: String
    let make: @MainActor () -> NSView
    var update: (@MainActor (NSView) -> Void)?

    init(_ id: String, _ make: @escaping @MainActor () -> NSView) {
        self.id = id
        self.make = make
    }

    init<Part: NSView>(_ id: String, make: @escaping @MainActor () -> Part, update: @escaping @MainActor (Part) -> Void) {
        self.id = id
        self.make = make
        self.update = { ($0 as? Part).map(update) }
    }

    /// A view the panel keeps and writes itself, shown while it is listed.
    static func kept(_ id: String, _ view: NSView) -> PanelBlock { PanelBlock(id) { view } }

    /// Text of as many lines as it takes.
    static func text(
        _ text: String, _ paint: Paint = .ink2, size: CGFloat = Plex.Size.small, weight: NSFont.Weight = .regular,
        face: OpticalLabel.Face = .sans, lines: Int = 0, selects: Bool = false
    ) -> PanelBlock {
        PanelBlock("text.\(paint).\(size).\(text)") {
            let label = OpticalLabel(text, paint, face: face, size: size, weight: weight, lines: lines).spreading()
            label.isSelectable = selects
            return label
        }
    }

    static func heading(_ text: String) -> PanelBlock { PanelBlock("heading.\(text)") { OpticalLabel.heading(text) } }

    /// The title of a group of rows, with room over it unless it is the first.
    static func section(_ title: String, isFirst: Bool) -> PanelBlock {
        PanelBlock("section.\(title).\(isFirst)") {
            let box = Pane()
            box.pin(OpticalLabel.heading(title), insets: NSEdgeInsets(top: isFirst ? 0 : 8, left: 0, bottom: 0, right: 0))
            return box
        }
    }

    static func note(_ tone: OpticalNotice.Tone, _ text: String, detail: String? = nil) -> PanelBlock {
        PanelBlock("note.\(tone).\(text).\(detail ?? "")") { OpticalNotice(text, tone, detail: detail, isBoxed: true) }
    }

    /// A command to run in a terminal, whole however long it is, with a button that copies it.
    static func command(_ command: String) -> PanelBlock {
        PanelBlock("command.\(command)") {
            let text = OpticalLabel(command, face: .mono, size: Plex.Size.caption, lines: 0).spreading().selectable()
            let row = Stack.filled([text, OpticalButton.copying(style: .subtle) { command }], spacing: 8)
            row.alignment = .top
            return Pane(row, on: .recessed, x: 9, y: 6)
        }
    }

    static var line: PanelBlock { PanelBlock("line") { OpticalDivider() } }
    /// Takes the room that is left in a row.
    static var gap: PanelBlock { PanelBlock("gap") { Stack.gap() } }

    /// Something under way, in words.
    static func busy(_ text: String) -> PanelBlock {
        .row("busy.\(text)", [PanelBlock("spinner") { Spinner(size: 11) }, .text(text, lines: 1)], spacing: 6)
    }

    /// Bars in the place of lines that are still being read, which VoiceOver reads as `label`.
    static func reading(_ label: String, widths: [CGFloat], rowHeight: CGFloat = 16) -> PanelBlock {
        PanelBlock("reading.\(label).\(widths)") {
            let column = Stack.column(widths.map { width -> NSView in
                let bar = Pane(background: .e4), row = Pane()
                bar.layer?.cornerRadius = 4.5
                bar.fix(width: width, height: 9)
                row.fix(height: rowHeight)
                row.center(bar)
                bar.leadingAnchor.constraint(equalTo: row.leadingAnchor).isActive = true
                return row
            }, spacing: 0)
            column.setAccessibilityElement(true)
            column.setAccessibilityRole(.progressIndicator)
            column.setAccessibilityLabel(label)
            return column
        }
    }

    /// A button, known by its accessibility identifier or its title.
    static func button(
        _ title: String = "", symbol: String? = nil, _ style: OpticalButton.Style = .raised, id: String? = nil, label: String? = nil,
        tip: String? = nil, isOn: Bool = false, isBusy: Bool = false, isEnabled: Bool = true, _ press: @escaping @MainActor () -> Void
    ) -> PanelBlock {
        PanelBlock("button.\(id ?? label ?? title)") {
            OpticalButton(title, symbol: symbol, style: style, compact: true, id: id, label: label, tip: tip)
        } update: { button in
            (button.title, button.style, button.isOn) = (title, style, isOn)
            if let symbol { button.glyph?.symbol = symbol }
            if let label { button.setAccessibilityLabel(label) }
            button.isBusy = isBusy
            button.isEnabled = isEnabled || isBusy
            button.onPress = press
        }
    }

    /// A button that opens and closes what is listed under it.
    static func fold(_ title: String, isOpen: Bool, _ toggle: @escaping @MainActor () -> Void) -> PanelBlock {
        let button = PanelBlock.button(title, symbol: isOpen ? "chevron.down" : "chevron.right", .subtle, toggle)
        return PanelBlock("fold.\(title)", make: button.make) { view in
            button.update?(view)
            view.setAccessibilityValue(isOpen ? "expanded" : "collapsed")
        }
    }

    /// Parts beside one another, as one part.
    static func row(_ id: String, _ blocks: [PanelBlock], spacing: CGFloat = 8) -> PanelBlock {
        PanelBlock("row.\(id)", make: { Stack.filled([], spacing: spacing) }, update: { $0.show(blocks) })
    }

    /// Parts under one another with `insets` around them, as one part.
    static func group(
        _ id: String, _ blocks: [PanelBlock], spacing: CGFloat = 8, x: CGFloat = 14, y: CGFloat = 12, on plate: Plate.Style? = nil
    ) -> PanelBlock {
        PanelBlock("group.\(id)", make: { PanelGroup(spacing: spacing, x: x, y: y, on: plate) }, update: { $0.column.show(blocks) })
    }

    /// How something stands, with its mark, and what can be done about it at the trailing edge.
    static func state(_ tone: OpticalNotice.Tone, _ text: String, _ trailing: PanelBlock? = nil) -> PanelBlock {
        let mark = tone == .neutral ? nil : PanelBlock("mark.\(tone)") { tone.mark() ?? NSView() }
        return .row("state.\(tone).\(text)", [mark, .text(text, tone == .neutral ? .ink2 : .ink, size: Plex.Size.body), trailing].compactMap { $0 })
    }
}

private final class PanelGroup: Pane {
    let column: Stack

    init(spacing: CGFloat, x: CGFloat, y: CGFloat, on plate: Plate.Style?) {
        column = Stack.column(spacing: spacing)
        super.init()
        if let plate { pin(PlateView(plate)) }
        pin(column, x: x, y: y)
    }
}

extension Stack {
    /// Shows `blocks` in this order. A second block of one `id` is another view.
    func show(_ blocks: [PanelBlock]) {
        struct Placed: Identifiable {
            let id: String
            let block: PanelBlock
        }
        var seen: [String: Int] = [:]
        sync(blocks.map { block in
            seen[block.id, default: 0] += 1
            return Placed(id: seen[block.id] == 1 ? block.id : "\(block.id)#\(seen[block.id] ?? 0)", block: block)
        }, make: { $0.block.make() }, update: { $1.block.update?($0) })
    }
}

// MARK: - Bars

/// The bar at the top of a panel: the way back, its name, and the way out.
final class PanelHead: Pane {
    let title = OpticalLabel(size: Plex.Size.title, weight: .semibold).holding(.defaultHigh)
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
        row = Stack.bar([self.back, title].compactMap { $0 } + beside, trailing + [close])
        super.init()
        title.text = text
        pin(row)
        fix(height: height)
        showBack()
    }

    var showsBack = false { didSet { showBack() } }

    private func showBack() {
        back?.setShown(showsBack)
        row.edgeInsets = NSEdgeInsets(top: 0, left: showsBack && back != nil ? 6 : 14, bottom: 0, right: 8)
    }
}

/// The bar at the foot of a panel: what it says of its action, then its buttons.
final class PanelFoot: Pane {
    let row = Stack.filled([], spacing: 8)

    init() {
        super.init(background: .e2)
        edgeLine(.top)
        pin(row, x: 14, y: 8)
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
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
        addSubview(fill)
        fix(height: 4)
        setAccessibilityElement(false)
    }

    /// A layer that leaves the screen loses its animations.
    override func redraw() {
        super.redraw()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = bounds.width, part = fraction.map { min(1, max(0, $0)) }, bar = max(24, width * 0.32)
        fill.layer?.removeAnimation(forKey: "glide")
        fill.frame = NSRect(
            x: part == nil ? (width - bar) / 2 : 0, y: 0, width: part.map { $0 > 0 ? max(4, width * $0) : 0 } ?? bar, height: bounds.height)
        guard part == nil, mayMove, width > bar else { return }
        let glide = CABasicAnimation(keyPath: "transform.translation.x")
        (glide.fromValue, glide.toValue, glide.duration) = (-(width - bar) / 2, (width - bar) / 2, 1.1)
        glide.autoreverses = true
        glide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        fill.layer?.move("glide", glide)
    }
}
