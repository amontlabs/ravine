import AppKit
import RavineAppCore

/// One row of a lens as it is drawn. Record, Diff, Network, Traffic and History fill in the parts
/// their rows have, and each part stands in the same place in every one of them.
struct RowContent: Equatable, Sendable {
    typealias Tone = Paint

    /// One letter in the rail's place, as Diff marks a file added, modified or deleted.
    struct Glyph: Equatable, Sendable {
        var letter: String
        var tone: Tone
    }

    /// A cell of a set width before the text.
    struct Cell: Equatable, Sendable {
        var text: String
        var width: CGFloat
        var tone: Tone = .ink2
        var mono = true
        /// Set against the end of the cell, as numbers are.
        var trailing = false
        /// Clear space at the start of the cell, inside its width.
        var lead: CGFloat = 0

        /// A line's number in its record.
        static func seq(_ text: String) -> Cell { Cell(text: text, width: 58, tone: .ink3, trailing: true) }
        /// A time of day.
        static func time(_ text: String) -> Cell { Cell(text: text, width: 120, lead: 16) }
        /// The kind of a line, in a word.
        static func kind(_ text: String) -> Cell { Cell(text: text, width: 66, mono: false) }
    }

    /// A stretch of the row's text.
    struct Run: Equatable, Sendable {
        var text: String
        var tone: Tone = .ink
        var mono = false
        var medium = false
    }

    /// A figure at the end of the row: a size, a count, a change in bytes.
    struct Metric: Equatable, Sendable {
        var text: String
        var tone: Tone = .ink3
        /// A set width puts the figures of every row in one column. Without one the figure is as
        /// wide as its text.
        var width: CGFloat?
        /// What the figure counts holds a gap, so the true figure may be higher.
        var atLeast = false

        var shown: String { atLeast ? "≥\(text)" : text }
    }

    /// What Ravine knows of the row, when the row is a line of a record or stands for missing
    /// ones. It alone sets the rail, the tag before the text and the slant of a report's text, so
    /// no lens can draw a report or a gap as a fact.
    var kind: EpistemicKind?
    var glyph: Glyph?
    /// The record no longer vouches for this line, or for one of those this row counts: its rail is
    /// carmine. A row that is no line of a record has the rail in the margin then.
    var damaged = false
    /// The line where the record's chain breaks.
    var breaksChain = false
    var cells: [Cell] = []
    var text: [Run] = []
    var metrics: [Metric] = []
    /// A heading over the rows under it: its first run is its name. It takes no selection.
    var isSection = false
    /// What VoiceOver reads of the row, after its kind.
    var spoken: String
    var identifier: String?
    /// What Copy puts on the pasteboard, when it is not the row's text.
    var copyText: String?

    static func section(_ name: String, detail: String = "") -> RowContent {
        RowContent(
            text: [Run(text: name)] + (detail.isEmpty ? [] : [Run(text: detail)]), isSection: true,
            spoken: detail.isEmpty ? name : "\(name) \(detail)")
    }

    var copied: String { copyText ?? text.map(\.text).joined() }

    /// The kind is read first, and damage before it: a report is never read out as a fact.
    var accessibilityLabel: String {
        let said = kind.map { EpistemicVisualSpec.of($0).accessibilityText(spoken) } ?? spoken
        return damaged ? "\(DesignCopy.EpistemicBadge.verifyFailed), \(said)" : said
    }
}

/// Draws one `RowContent` in one pass: its fill, its rail or glyph, its cells, its text and its
/// figures. It is the row view of a `RowTable` and holds no other view.
final class RowView: NSTableRowView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("RowView")
    static let height = DesignTokens.Layout.rowHeight

    private static let sans = Plex.sans(12.5)
    private static let sansMedium = Plex.sans(12.5, .medium)
    private static let sansItalic = Plex.sans(12.5, italic: true)
    private static let mono = Plex.mono(12)
    private static let monoItalic = Plex.mono(12, italic: true)
    private static let glyphFont = Plex.mono(12, .semibold)
    private static let tagFont = Plex.mono(9.5, .medium)
    private static let sectionFont = Plex.sans(10.5, .medium)
    private static let sectionDetailFont = Plex.mono(11.5)

    var content = RowContent(spoken: "") {
        didSet {
            guard content != oldValue else { return }
            lines = nil
            // What the rail means is said on hover too, and in the row's accessible name.
            let meaning = [
                content.damaged ? DesignCopy.EpistemicBadge.verifyFailed : nil,
                content.kind.map { EpistemicVisualSpec.of($0).accessibilityPrefix },
            ].compactMap { $0 }
            toolTip = meaning.isEmpty ? nil : meaning.joined(separator: ", ")
            setAccessibilityLabel(content.accessibilityLabel)
            setAccessibilityIdentifier(content.identifier)
            needsDisplay = true
        }
    }

    /// Where the row's top stands in the pattern the rails of its list share (`Rail.bars`).
    var phase: CGFloat = 0 {
        didSet { if phase != oldValue, content.kind != nil { needsDisplay = true } }
    }

    var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }

    override var isSelected: Bool {
        didSet { if isSelected != oldValue { needsDisplay = true } }
    }

    private struct Lines {
        var glyph: CTLine?
        var cells: [CTLine] = []
        var metrics: [CTLine] = []
        var tag: CTLine?
        var chainTag: CTLine?
        var text: CTLine
        var ellipsis: CTLine
    }

    /// The row's text, laid out once and kept until the row or the appearance changes.
    private var lines: Lines?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(viewDidChangeEffectiveAppearance),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        let resized = frame.size != newSize
        super.setFrameSize(newSize)
        if resized { needsDisplay = true }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        lines = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let lines = self.lines ?? makeLines()
        self.lines = lines
        drawFill(context)
        if content.isSection {
            drawSection(lines, context)
        } else {
            drawLine(lines, context)
        }
    }

    /// The fill of a heading, of the selected row and of the row under the pointer. The selected
    /// row is edged while its table has the keyboard.
    private func drawFill(_ context: CGContext) {
        let fill = content.isSection ? Paint.e0.color : isSelected ? Paint.e3.color : isHovered ? Paint.e2.color : nil
        if let fill {
            context.setFillColor(fill.cgColor)
            context.fill(bounds)
        }
        if isSelected, !content.isSection, window?.isKeyWindow == true, window?.firstResponder === superview {
            context.setStrokeColor(Paint.line2.color.cgColor)
            context.stroke(bounds.insetBy(dx: 0.5, dy: 0.5), width: 1)
        }
    }

    private func drawSection(_ lines: Lines, _ context: CGContext) {
        var x: CGFloat = 14
        for (index, line) in lines.cells.enumerated() {
            let width = min(ceil(Self.width(line)), bounds.maxX - 14 - x)
            Self.draw(
                line, in: CGRect(x: x, y: 0, width: width, height: bounds.height),
                color: index == 0 ? Paint.ink3.color : Paint.ink2.color, context: context)
            x += width + 8
        }
    }

    private func drawLine(_ lines: Lines, _ context: CGContext) {
        let height = bounds.height
        if content.breaksChain {
            context.setFillColor(Paint.carmine.color.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 2, height: height))
        }

        var x: CGFloat = 12
        if let glyph = content.glyph, let line = lines.glyph {
            Self.draw(line, in: CGRect(x: x, y: 0, width: 14, height: height), color: glyph.tone.color, context: context)
            x += 26
        } else if let style = content.kind.flatMap(Rail.Style.init) {
            let column = CGRect(x: x, y: 0, width: Rail.width, height: height)
            Rail.draw(style, damaged: content.damaged, in: column, phase: phase, context: context)
            x += Rail.width + 10
        } else if content.damaged {
            // Only facts are counted, so it is the rail of one. The text stays in line with the rows around it.
            let margin = CGRect(x: Rail.tickReach, y: 0, width: Rail.width, height: height)
            Rail.draw(.solid, damaged: true, in: margin, context: context)
        }
        for (cell, line) in zip(content.cells, lines.cells) {
            Self.draw(
                line, in: CGRect(x: x + cell.lead, y: 0, width: cell.width - cell.lead, height: height),
                color: cell.tone.color, trailing: cell.trailing, context: context)
            x += cell.width
        }

        // The figures stand at the end, the last one against the edge.
        var right = bounds.maxX - 14
        for (metric, line) in zip(content.metrics, lines.metrics).reversed() {
            let width = metric.width ?? ceil(Self.width(line))
            guard right - width >= x else { break }
            Self.draw(
                line, in: CGRect(x: right - width, y: 0, width: width, height: height),
                color: metric.tone.color, trailing: true, context: context)
            right -= width + (metric.width == nil ? 14 : 0)
        }

        if let tag = lines.tag, let kind = content.kind {
            let width = ceil(Self.width(tag)) + (kind == .unreadable ? 12 : 10)
            if x + width < right {
                drawTag(tag, in: CGRect(x: x, y: (height - 16) / 2, width: width, height: 16), kind: kind, context)
                x += width + 8
            }
        }

        // The tag of the line where the chain breaks follows the text, or takes the end of the
        // row when the text is too long to leave it room.
        var textRight = right
        if let chainTag = lines.chainTag {
            let width = ceil(Self.width(chainTag)) + 10
            let after = x + ceil(Self.width(lines.text)) + 8
            var tagX: CGFloat?
            if after + width <= right {
                tagX = after
            } else if right - width - 8 > x + 24 {
                tagX = right - width
                textRight = right - width - 8
            }
            if let tagX {
                drawTag(chainTag, in: CGRect(x: tagX, y: (height - 16) / 2, width: width, height: 16), kind: nil, context)
            }
        }
        // The color is that of the ellipsis: every run of the text names its own.
        Self.draw(
            lines.text, in: CGRect(x: x, y: 0, width: max(0, textRight - x), height: height),
            color: content.kind == .report ? Paint.ink2.color : Paint.ink3.color, ellipsis: lines.ellipsis,
            context: context)
    }

    /// A tag in the row. Each kind has an edge of its own, like its rail: dotted for a report,
    /// amber for a gap, double for a line the app cannot read. `nil` is the carmine tag of the
    /// line where the chain breaks.
    private func drawTag(_ line: CTLine, in rect: CGRect, kind: EpistemicKind?, _ context: CGContext) {
        let ink: NSColor
        let edge: NSColor?
        switch kind {
        case nil: (ink, edge) = (Paint.carmine.color, Paint.carmine.color)
        case .gap: (ink, edge) = (Paint.amber.color, Paint.amber.color)
        case .report, .unreadable: (ink, edge) = (Paint.ink2.color, Paint.ink3.color)
        case .fact, .opinion: (ink, edge) = (Paint.ink2.color, nil)
        }
        if let edge {
            let radius = DesignTokens.Radius.badge
            let outer = rect.insetBy(dx: 0.5, dy: 0.5)
            context.saveGState()
            context.setStrokeColor(edge.cgColor)
            context.setLineWidth(1)
            if kind == .report { context.setLineDash(phase: 0, lengths: [1.5, 2]) }
            context.addPath(CGPath(roundedRect: outer, cornerWidth: radius, cornerHeight: radius, transform: nil))
            if kind == .unreadable {
                let inner = outer.insetBy(dx: 2, dy: 2)
                context.addPath(CGPath(roundedRect: inner, cornerWidth: radius - 2, cornerHeight: radius - 2, transform: nil))
            }
            context.strokePath()
            context.restoreGState()
        }
        Self.draw(line, in: rect.insetBy(dx: kind == .unreadable ? 6 : 5, dy: 0), color: ink, context: context)
    }

    private func makeLines() -> Lines {
        let spec = content.kind.map(EpistemicVisualSpec.of)
        let slanted = spec?.usesItalicText == true
        let ellipsis = Self.line("…", slanted ? Self.sansItalic : Self.sans)
        if content.isSection {
            let cells = content.text.enumerated().map { index, run in
                index == 0
                    ? Self.line(run.text.uppercased(), Self.sectionFont, kern: 0.84)
                    : Self.line(run.text, Self.sectionDetailFont)
            }
            return Lines(cells: cells, text: ellipsis, ellipsis: ellipsis)
        }
        let text = NSMutableAttributedString()
        for run in content.text {
            let font =
                run.mono
                ? (slanted ? Self.monoItalic : Self.mono)
                : slanted ? Self.sansItalic : run.medium ? Self.sansMedium : Self.sans
            // A report's text is slanted and a step quieter than a fact's.
            let color = slanted && run.tone == .ink ? Paint.ink2.color : run.tone.color
            text.append(
                NSAttributedString(
                    string: run.text,
                    attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): font,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
                    ]))
        }
        return Lines(
            glyph: content.glyph.map { Self.line($0.letter, Self.glyphFont) },
            cells: content.cells.map { Self.line($0.text, $0.mono ? Self.mono : Self.sans) },
            metrics: content.metrics.map { Self.line($0.shown, Self.mono) },
            tag: spec?.badgeText.map { Self.line($0, Self.tagFont, kern: 0.665) },
            chainTag: content.breaksChain
                ? Self.line(DesignCopy.EpistemicBadge.verifyFailed, Self.tagFont, kern: 0.665) : nil,
            text: CTLineCreateWithAttributedString(text),
            ellipsis: ellipsis)
    }

    /// A line of one font that takes its color when it is drawn.
    private static func line(_ text: String, _ font: NSFont, kern: CGFloat = 0) -> CTLine {
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        if kern != 0 { attributes[NSAttributedString.Key(kCTKernAttributeName as String)] = kern }
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    private static func width(_ line: CTLine) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    /// Draws `line` centered on the height of `rect`, in `color` where its runs name none, and
    /// cut with `ellipsis` when it is wider than `rect`.
    private static func draw(
        _ line: CTLine, in rect: CGRect, color: NSColor = Paint.ink3.color, trailing: Bool = false,
        ellipsis: CTLine? = nil, context: CGContext
    ) {
        guard rect.width > 0 else { return }
        let shown =
            if let ellipsis, width(line) > rect.width {
                CTLineCreateTruncatedLine(line, Double(rect.width), .end, ellipsis) ?? line
            } else { line }
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(shown, &ascent, &descent, nil))
        context.saveGState()
        context.clip(to: rect)
        context.translateBy(
            x: trailing ? rect.maxX - width : rect.minX, y: (rect.midY + (ascent - descent) / 2).rounded())
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        context.setFillColor(color.cgColor)
        CTLineDraw(shown, context)
        context.restoreGState()
    }
}
