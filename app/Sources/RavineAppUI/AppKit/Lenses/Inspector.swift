import AppKit
import RavineAppCore

/// One part of what the inspector says of a row.
enum InspectorBlock: Equatable, Sendable {
    /// The name of the row, shown in the inspector's own header: "Model" and "1,204".
    case head(String, detail: String = "")
    /// A heading over the blocks that follow it.
    case section(String, detail: String = "")
    /// What Ravine knows of the row, beside the rail that shows it: a report nobody checked, a
    /// line the record no longer vouches for, the receipt the row is part of.
    case standing(EpistemicKind, damaged: Bool = false, String)
    case fields([Field])
    /// Recorded text as it is, colored when it is JSON.
    case code(String, language: Language = .json)
    /// The rows this one goes with, under a heading that folds them away. They are given oldest
    /// first and listed newest first, like every stream of the app.
    case rows(String, oldestFirst: [Link])

    enum Language: Sendable { case json, plain }

    struct Field: Equatable, Sendable {
        var name: String
        var value: String
        var tone: RowContent.Tone = .ink
        var mono = true
        /// The row the value names: a click on the value goes to it.
        var link: RowID?
    }

    struct Link: Equatable, Sendable {
        var id: RowID
        var lead: String
        var text: String
        var trail: String = ""
        /// The row the inspector is showing.
        var isCurrent = false
    }
}

/// The pane at the right of a lens that says everything known of the selected row.
final class Inspector: NSView {
    static let width = DesignTokens.Layout.inspectorWidth
    static let headerHeight: CGFloat = 36
    /// The most rows a list shows: the newest ones.
    static let listed = 60
    private static let contentWidth = width - 28

    var onClose: (() -> Void)?
    /// A click on a link or on a row of a list.
    var onOpen: ((RowID) -> Void)?
    var pasteboard = NSPasteboard.general

    private(set) var blocks: [InspectorBlock] = []
    /// The lists folded away, by their heading. A list stays folded while other rows are shown.
    private var folded: Set<String> = []
    private let title = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let stack = InspectorStack()
    private lazy var close = InspectorPress(width: 22, height: 22, label: "Close inspector") { press, bounds in
        if press.isHovered {
            LensPaint.e3.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        let cross = NSBezierPath()
        cross.move(to: NSPoint(x: 7.5, y: 7.5))
        cross.line(to: NSPoint(x: 14.5, y: 14.5))
        cross.move(to: NSPoint(x: 14.5, y: 7.5))
        cross.line(to: NSPoint(x: 7.5, y: 14.5))
        cross.lineWidth = 1.2
        cross.lineCapStyle = .round
        (press.isHovered ? LensPaint.ink : LensPaint.ink2).setStroke()
        cross.stroke()
    } onPress: { [weak self] in self?.onClose?() }

    init(identifier: String? = nil) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 400))
        setAccessibilityIdentifier(identifier)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Inspector")
        title.lineBreakMode = .byTruncatingTail
        emptyLabel.font = LensFont.sans(12.5)
        emptyLabel.textColor = LensPaint.ink3
        emptyLabel.alignment = .center
        close.toolTip = "Close"

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 20, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = stack
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        [title, close, scroll, emptyLabel].forEach(addSubview)
        show([])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: Self.width, height: NSView.noIntrinsicMetric) }

    /// Shows what `blocks` say, or `empty` when they say nothing: no row is selected.
    func show(_ blocks: [InspectorBlock], empty: String = "") {
        emptyLabel.stringValue = empty
        guard blocks != self.blocks || stack.arrangedSubviews.isEmpty else { return }
        self.blocks = blocks
        rebuild()
    }

    private func rebuild() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var head = (name: "Inspector", detail: "")
        for block in blocks {
            switch block {
            case .head(let name, let detail): head = (name, detail)
            case .section(let name, let detail): add(heading(name, detail), spaceAfter: 8)
            case .standing(let kind, let damaged, let text): add(standing(kind, damaged, text))
            case .fields(let fields): add(grid(fields))
            case .code(let text, let language): add(code(text, language))
            case .rows(let name, let links): addRows(name, links)
            }
        }
        let shown = NSMutableAttributedString(
            string: head.name, attributes: [.font: LensFont.sans(13, .semibold), .foregroundColor: LensPaint.ink])
        if !head.detail.isEmpty {
            shown.append(
                NSAttributedString(
                    string: "  \(head.detail)", attributes: [.font: LensFont.mono(12), .foregroundColor: LensPaint.ink3]))
        }
        title.attributedStringValue = shown
        let isEmpty = stack.arrangedSubviews.isEmpty
        scroll.isHidden = isEmpty
        emptyLabel.isHidden = !isEmpty
        needsLayout = true
    }

    private func add(_ view: NSView, spaceAfter: CGFloat? = nil) {
        view.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        if let spaceAfter { stack.setCustomSpacing(spaceAfter, after: view) }
    }

    // MARK: Blocks

    private func heading(_ name: String, _ detail: String) -> NSView {
        let text = NSMutableAttributedString(
            string: name.uppercased(),
            attributes: [.font: LensFont.sans(10.5, .medium), .foregroundColor: LensPaint.ink3, .kern: 0.945])
        if !detail.isEmpty {
            text.append(
                NSAttributedString(
                    string: "  \(detail)", attributes: [.font: LensFont.mono(10.5), .foregroundColor: LensPaint.ink3]))
        }
        let label = NSTextField(labelWithAttributedString: text)
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    private func standing(_ kind: EpistemicKind, _ damaged: Bool, _ text: String) -> NSView {
        let box = LensSurface(fill: LensPaint.e0, edge: LensPaint.line, radius: DesignTokens.Radius.control)
        let spec = EpistemicVisualSpec.of(kind)
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = LensFont.sans(12, italic: spec.usesItalicText)
        label.textColor = LensPaint.ink2
        label.isSelectable = true
        label.setAccessibilityLabel(
            damaged ? "\(DesignCopy.EpistemicBadge.verifyFailed), \(spec.accessibilityPrefix)" : spec.accessibilityPrefix)
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        var textLeading = box.leadingAnchor
        var textInset: CGFloat = 10
        if let style = Rail.Style(kind) {
            let rail = RailView(style, damaged: damaged)
            rail.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(rail)
            NSLayoutConstraint.activate([
                rail.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
                rail.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
                rail.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            ])
            (textLeading, textInset) = (rail.trailingAnchor, 8)
        }
        label.preferredMaxLayoutWidth = Self.contentWidth - 20 - (textInset == 8 ? Rail.width + 8 : 0)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: textLeading, constant: textInset),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
        ])
        return box
    }

    /// Names at the left and values at the right. A click on a name copies its value, a value
    /// is selected like any text, and a value that names a row is a link to it.
    private func grid(_ fields: [InspectorBlock.Field]) -> NSView {
        let grid = NSGridView(views: fields.map { [name(of: $0), value(of: $0)] })
        grid.column(at: 0).width = 86
        grid.column(at: 1).xPlacement = .fill
        grid.columnSpacing = 10
        grid.rowSpacing = 5
        // Plex Sans and Plex Mono share their ascent, so a name and a value set at the top of a
        // row stand on one baseline.
        grid.rowAlignment = .none
        grid.yPlacement = .top
        return grid
    }

    private func name(of field: InspectorBlock.Field) -> NSView {
        let press = InspectorPress(width: 86, height: 16, label: "Copy \(field.name)") { press, bounds in
            // The name answers a click for a moment, in the place it stands.
            LensText.draw(
                press.isMarked ? "Copied" : field.name, in: bounds, font: LensFont.sans(12),
                color: press.isMarked || press.isHovered ? LensPaint.ink : LensPaint.ink3)
        }
        press.toolTip = "Copy value"
        press.onPress = { [weak self, weak press] in
            guard let self, let press else { return }
            pasteboard.clearContents()
            pasteboard.setString(field.value, forType: .string)
            press.isMarked = true
            Task { [weak press] in
                try? await Task.sleep(for: .seconds(1.4))
                press?.isMarked = false
            }
        }
        return press
    }

    private func value(of field: InspectorBlock.Field) -> NSView {
        let font = field.mono ? LensFont.mono(12) : LensFont.sans(12)
        guard let link = field.link else {
            let label = NSTextField(wrappingLabelWithString: field.value)
            label.font = font
            label.textColor = field.tone.color
            label.isSelectable = true
            // A hash or a path has no space to break at.
            label.lineBreakMode = field.mono ? .byCharWrapping : .byWordWrapping
            label.preferredMaxLayoutWidth = Self.contentWidth - 96
            label.setAccessibilityLabel(field.name)
            return label
        }
        let press = InspectorPress(width: nil, height: 16, label: "\(field.name): \(field.value)") { press, bounds in
            LensText.draw(
                field.value, in: bounds, font: font, color: press.isHovered ? LensPaint.clay : field.tone.color,
                dotted: true)
        } onPress: { [weak self] in self?.onOpen?(link) }
        press.setAccessibilityRole(.link)
        return press
    }

    private func code(_ text: String, _ language: InspectorBlock.Language) -> NSView {
        let box = LensSurface(fill: LensPaint.e0, edge: LensPaint.line, radius: DesignTokens.Radius.control)
        let width = Self.contentWidth - 20
        let view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.isVerticallyResizable = false
        view.autoresizingMask = []
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        view.textStorage?.setAttributedString(InspectorCode.attributed(text, language))
        var height: CGFloat = 17
        if let container = view.textContainer, let layout = view.layoutManager {
            layout.ensureLayout(for: container)
            height = ceil(layout.usedRect(for: container).height)
        }
        view.frame = NSRect(x: 10, y: 8, width: width, height: height)
        box.addSubview(view)
        box.heightAnchor.constraint(equalToConstant: height + 16).isActive = true
        return box
    }

    private func addRows(_ name: String, _ links: [InspectorBlock.Link]) {
        let isOpen = !folded.contains(name)
        let count = links.count > Self.listed ? "newest \(Self.listed) of \(links.count)" : "\(links.count)"
        let header = InspectorPress(width: nil, height: 16, label: name) { press, bounds in
            let chevron = NSBezierPath()
            chevron.move(to: isOpen ? NSPoint(x: 1.5, y: 6) : NSPoint(x: 3, y: 4.5))
            chevron.line(to: isOpen ? NSPoint(x: 4.5, y: 9) : NSPoint(x: 6, y: 7.5))
            chevron.line(to: isOpen ? NSPoint(x: 7.5, y: 6) : NSPoint(x: 3, y: 10.5))
            chevron.lineWidth = 1.2
            chevron.lineCapStyle = .round
            chevron.lineJoinStyle = .round
            (press.isHovered ? LensPaint.ink : LensPaint.ink3).setStroke()
            chevron.stroke()
            LensText.draw(
                name.uppercased(), in: bounds.insetBy(dx: 7, dy: 0).offsetBy(dx: 7, dy: 0),
                font: LensFont.sans(10.5, .medium), color: LensPaint.ink3, kern: 0.945)
            LensText.draw(count, in: bounds, font: LensFont.mono(10.5), color: LensPaint.ink3, trailing: true)
        } onPress: { [weak self] in
            guard let self else { return }
            if isOpen { folded.insert(name) } else { folded.remove(name) }
            rebuild()
        }
        header.setAccessibilityValue(isOpen ? "open, \(links.count)" : "folded, \(links.count)")
        add(header, spaceAfter: isOpen ? 8 : nil)
        guard isOpen else { return }
        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.distribution = .fill
        rows.spacing = 0
        for link in links.suffix(Self.listed).reversed() {
            let row = InspectorPress(
                width: Self.contentWidth, height: 26,
                label: [link.lead, link.text, link.trail].filter { !$0.isEmpty }.joined(separator: " ")
            ) { press, bounds in
                if press.isHovered || press.isMarked {
                    LensPaint.e3.setFill()
                    NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
                }
                let inner = bounds.insetBy(dx: 6, dy: 0)
                LensText.draw(
                    link.lead, in: NSRect(x: inner.minX, y: 0, width: 52, height: bounds.height),
                    font: LensFont.mono(12), color: LensPaint.ink3, trailing: true)
                let trail = ceil((link.trail as NSString).size(withAttributes: [.font: LensFont.mono(11.5)]).width)
                LensText.draw(link.trail, in: inner, font: LensFont.mono(11.5), color: LensPaint.ink3, trailing: true)
                LensText.draw(
                    link.text,
                    in: NSRect(x: inner.minX + 60, y: 0, width: inner.width - 68 - trail, height: bounds.height),
                    font: LensFont.sans(12), color: LensPaint.ink)
            } onPress: { [weak self] in self?.onOpen?(link.id) }
            row.isMarked = link.isCurrent
            // The fill of a row under the pointer reaches past the text on both sides.
            row.outset = 6
            rows.addArrangedSubview(row)
        }
        add(rows)
    }

    // MARK: Layout and drawing

    override func layout() {
        super.layout()
        title.frame = NSRect(x: 14, y: 9, width: bounds.width - 14 - 38, height: 18)
        close.frame = NSRect(x: bounds.width - 30, y: 7, width: 22, height: 22)
        let body = NSRect(x: 0, y: Self.headerHeight, width: bounds.width, height: max(0, bounds.height - Self.headerHeight))
        scroll.frame = body
        emptyLabel.frame = NSRect(x: 24, y: body.midY - 9, width: max(0, bounds.width - 48), height: 18)
    }

    override func draw(_ dirtyRect: NSRect) {
        LensPaint.e1.setFill()
        bounds.fill()
        LensPaint.line.setFill()
        NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill(using: .sourceOver)
        NSRect(x: 0, y: Self.headerHeight - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
}

/// The inspector's blocks, one under the other from the top.
private final class InspectorStack: NSStackView {
    override var isFlipped: Bool { true }
}

/// A filled and edged surface in the colors of the appearance it is shown in.
final class LensSurface: NSView {
    private let fill: NSColor?
    private let edge: NSColor?
    private let radius: CGFloat

    init(fill: NSColor?, edge: NSColor? = nil, radius: CGFloat = 0) {
        self.fill = fill
        self.edge = edge
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = fill?.cgColor
        layer?.borderWidth = edge == nil ? 0 : 1
        layer?.borderColor = edge?.cgColor
    }
}

/// Something in the inspector that takes a click: the name of a field, a link, a row of a list.
/// It draws its own text, lit while the pointer is on it.
final class InspectorPress: NSView {
    var onPress: () -> Void
    /// The row shown, or a name whose value was just copied.
    var isMarked = false {
        didSet { if isMarked != oldValue { needsDisplay = true } }
    }
    /// How far the view reaches past the place layout gives it, on both sides.
    var outset: CGFloat = 0
    private(set) var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }
    private let size: NSSize
    private let paint: (InspectorPress, NSRect) -> Void

    init(
        width: CGFloat?, height: CGFloat, label: String, paint: @escaping (InspectorPress, NSRect) -> Void,
        onPress: @escaping () -> Void = {}
    ) {
        size = NSSize(width: width ?? NSView.noIntrinsicMetric, height: height)
        self.paint = paint
        self.onPress = onPress
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        addTrackingArea(
            NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { size }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: outset, bottom: 0, right: outset) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) { paint(self, bounds) }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress() }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
    }
}

/// Colors recorded JSON: names, strings, numbers and `true`, `false` and `null`. Text longer
/// than `maximumColoredLength`, and text that is not JSON, keeps one color.
enum InspectorCode {
    static let maximumColoredLength = 16 * 1024

    static func attributed(_ code: String, _ language: InspectorBlock.Language) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byCharWrapping
        style.minimumLineHeight = 17
        style.maximumLineHeight = 17
        let out = NSMutableAttributedString(
            string: code,
            attributes: [.font: LensFont.mono(11.5), .foregroundColor: LensPaint.ink2, .paragraphStyle: style])
        let units = Array(code.utf16)
        guard language == .json, units.count <= maximumColoredLength else { return out }

        func isLetter(_ unit: UInt16) -> Bool { (65...90).contains(unit) || (97...122).contains(unit) || unit == 95 }
        func isDigit(_ unit: UInt16) -> Bool { (48...57).contains(unit) }
        func color(_ range: Range<Int>, _ color: NSColor) {
            out.addAttribute(.foregroundColor, value: color, range: NSRange(location: range.lowerBound, length: range.count))
        }
        var index = 0
        while index < units.count {
            let unit = units[index]
            var end = index + 1
            if unit == 34 {
                // A string runs to its closing quote. Followed by a colon it is a name.
                while end < units.count, units[end] != 34 { end += units[end] == 92 ? 2 : 1 }
                end = min(end + 1, units.count)
                var after = end
                while after < units.count, units[after] == 32 || units[after] == 9 { after += 1 }
                color(index..<end, after < units.count && units[after] == 58 ? LensPaint.jsonName : LensPaint.jsonString)
            } else if isLetter(unit) {
                while end < units.count, isLetter(units[end]) || isDigit(units[end]) { end += 1 }
                let word = String(decoding: units[index..<end], as: UTF16.self)
                if ["true", "false", "null"].contains(word) { color(index..<end, LensPaint.jsonWord) }
            } else if isDigit(unit) {
                while end < units.count, isDigit(units[end]) || isLetter(units[end]) || [43, 45, 46].contains(units[end]) {
                    end += 1
                }
                color(index..<end, LensPaint.jsonNumber)
            }
            index = end
        }
        return out
    }
}
