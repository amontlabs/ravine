import AppKit
import RavineAppCore

// What Ravine knows of a line sets the rail at its start (`kinds-look-different`). The rows of
// every lens and the inspector take a rail's shape and color from here and nowhere else, so a
// report, a gap or a line the app cannot read is never drawn as a fact (`never-shown-as-a-fact`).

/// The rail at the start of a line.
enum Rail {
    /// The shape of a rail, one for each kind of line of a record (`mac-app-design-v4`).
    enum Style: String, CaseIterable, Sendable {
        /// A fact: something Ravine saw itself.
        case solid
        /// A report: something a program inside the computer said. Unverified.
        case dotted
        /// A gap: lines the record says are missing.
        case dashed
        /// A line this app cannot read.
        case double

        /// The rail of a line of that kind. An opinion is no line of a record, so it has none.
        init?(_ kind: EpistemicKind) {
            switch kind {
            case .fact: self = .solid
            case .report: self = .dotted
            case .gap: self = .dashed
            case .unreadable: self = .double
            case .opinion: return nil
            }
        }
    }

    /// The column a rail stands in.
    static let width: CGFloat = 3
    static let lineWidth = DesignGeometry.EpistemicRail.lineWidth
    static let dotSize = DesignGeometry.EpistemicRail.dotSize
    static let dotPitch = DesignGeometry.EpistemicRail.dotPitch
    static let dashLength: CGFloat = 4
    static let dashGap: CGFloat = 3

    /// What a rail `height` tall fills, in a column `width` wide, y running down from its top.
    /// `phase` is where that top stands in the pattern the whole list shares, so the dots and
    /// dashes of one row go on into the next without a seam. Given a height and a phase on whole
    /// points every edge is on a whole point, so the rail is sharp on a 1x and on a 2x screen.
    ///
    /// `damaged` is a line the record no longer vouches for. Its rail is carmine whatever its
    /// kind (`color`), and the solid line of a fact is drawn in dashes, so no damaged line keeps
    /// the look of a fact.
    static func bars(_ style: Style, damaged: Bool = false, height: CGFloat, phase: CGFloat = 0) -> [CGRect] {
        guard height > 0 else { return [] }
        switch (style, damaged) {
        case (.solid, false):
            return [CGRect(x: 0, y: 0, width: lineWidth, height: height)]
        case (.solid, true), (.dashed, _):
            return stretches(of: dashLength, every: dashLength + dashGap, lead: 0, height: height, phase: phase)
        case (.dotted, _):
            return stretches(
                of: dotSize, every: dotPitch, lead: (dotPitch - dotSize) / 2, height: height, phase: phase)
        case (.double, _):
            return [0, 2].map { CGRect(x: $0, y: 0, width: 1, height: height) }
        }
    }

    /// The color of a rail: carmine on a damaged line whatever its kind, amber on a gap.
    static func color(_ style: Style, damaged: Bool = false) -> NSColor {
        if damaged { return LensPaint.carmine }
        switch style {
        case .solid: return LensPaint.factRail
        case .dotted, .double: return LensPaint.ink2
        case .dashed: return LensPaint.amber
        }
    }

    /// Draws one rail at the leading edge of `rect`, in the appearance that is current. The
    /// context's y runs down, as in a flipped view.
    static func draw(
        _ style: Style, damaged: Bool = false, in rect: CGRect, phase: CGFloat = 0, context: CGContext
    ) {
        context.setFillColor(color(style, damaged: damaged).cgColor)
        context.fill(
            bars(style, damaged: damaged, height: rect.height, phase: phase)
                .map { $0.offsetBy(dx: rect.minX, dy: rect.minY) })
    }

    /// The filled stretches of a pattern: `length` filled in every `pitch`, starting `lead` into
    /// each pitch. A stretch cut by the rail's top or bottom is cut there and goes on in the row
    /// beside it.
    private static func stretches(
        of length: CGFloat, every pitch: CGFloat, lead: CGFloat, height: CGFloat, phase: CGFloat
    ) -> [CGRect] {
        let shift = phase.truncatingRemainder(dividingBy: pitch)
        var y = lead - (shift < 0 ? shift + pitch : shift)
        if y + length <= 0 { y += pitch }
        var rects: [CGRect] = []
        while y < height {
            let top = max(0, y)
            let bottom = min(height, y + length)
            if bottom > top { rects.append(CGRect(x: 0, y: top, width: lineWidth, height: bottom - top)) }
            y += pitch
        }
        return rects
    }
}

/// A rail on its own, where no row draws one: beside what the inspector says of a line.
final class RailView: NSView {
    var style: Rail.Style {
        didSet { if style != oldValue { needsDisplay = true } }
    }
    var damaged: Bool {
        didSet { if damaged != oldValue { needsDisplay = true } }
    }

    init(_ style: Rail.Style, damaged: Bool = false) {
        self.style = style
        self.damaged = damaged
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        // The text beside the rail says what the rail shows.
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Rail.width, height: NSView.noIntrinsicMetric)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let resized = frame.size != newSize
        super.setFrameSize(newSize)
        if resized { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        Rail.draw(style, damaged: damaged, in: bounds, context: context)
    }
}

// MARK: - Colors and type of the lenses

/// The colors the lenses draw with, from `DesignTokens`. Each resolves in the appearance of the
/// view that draws it, and takes its stronger value under Increase Contrast.
enum LensPaint {
    static let e0 = of(DesignTokens.Dark.e0, DesignTokens.Light.e0)
    static let e1 = of(DesignTokens.Dark.e1, DesignTokens.Light.e1)
    static let e2 = of(DesignTokens.Dark.e2, DesignTokens.Light.e2)
    static let e3 = of(DesignTokens.Dark.e3, DesignTokens.Light.e3)
    static let ink = of(DesignTokens.Dark.ink, DesignTokens.Light.ink)
    static let ink2 = of(
        DesignTokens.Dark.ink2, DesignTokens.Light.ink2, contrast: (Swatch(hex: 0xB4BBC8), Swatch(hex: 0x3F4654)))
    static let ink3 = of(
        DesignTokens.Dark.ink3, DesignTokens.Light.ink3, contrast: (DesignTokens.Dark.ink2, DesignTokens.Light.ink2))
    static let line = of(
        DesignTokens.Dark.line, DesignTokens.Light.line, contrast: (.white.opacity(0.24), .black.opacity(0.24)))
    static let line2 = of(
        DesignTokens.Dark.line2, DesignTokens.Light.line2, contrast: (.white.opacity(0.36), .black.opacity(0.36)))
    static let clay = of(DesignTokens.Dark.clay, DesignTokens.Light.clay)
    static let amber = of(DesignTokens.Dark.amber, DesignTokens.Light.amber)
    static let amberWash = of(DesignTokens.Dark.amberWash, DesignTokens.Light.amberWash)
    static let carmine = of(DesignTokens.Dark.bad, DesignTokens.Light.bad)
    static let carmineWash = of(DesignTokens.Dark.carmineWash, DesignTokens.Light.carmineWash)
    static let emerald = of(DesignTokens.Dark.emerald, DesignTokens.Light.emerald)
    /// The solid rail of a fact.
    static let factRail = of(
        DesignTokens.Dark.ink3.opacity(0.55), DesignTokens.Light.ink3.opacity(0.55),
        contrast: (DesignTokens.Dark.ink2.opacity(0.55), DesignTokens.Light.ink2.opacity(0.55)))
    /// JSON: a name, a string, a number, and `true`, `false` or `null`. None is indigo, which is
    /// for an opinion and nothing else.
    static let jsonName = of(Swatch(hex: 0x93C5FD), Swatch(hex: 0x1A46C4))
    static let jsonString = of(Swatch(hex: 0x86EFAC), Swatch(hex: 0x15603A))
    static let jsonNumber = of(Swatch(hex: 0xFDBA74), Swatch(hex: 0x9A3412))
    static let jsonWord = of(Swatch(hex: 0xF9A8D4), Swatch(hex: 0x9D174D))

    static func of(_ dark: Swatch, _ light: Swatch, contrast: (dark: Swatch, light: Swatch)? = nil) -> NSColor {
        NSColor(name: nil) { appearance in
            let names: [NSAppearance.Name] = [
                .darkAqua, .aqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua,
            ]
            switch appearance.bestMatch(from: names) {
            case .accessibilityHighContrastDarkAqua: return (contrast?.dark ?? dark).nsColor
            case .accessibilityHighContrastAqua: return (contrast?.light ?? light).nsColor
            case .darkAqua: return dark.nsColor
            default: return light.nsColor
            }
        }
    }
}

/// The type of the lenses: IBM Plex as the app bundles it.
enum LensFont {
    static func sans(_ size: CGFloat, _ weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        RavineFonts.nsFont(size: size, weight: weight, italic: italic)
    }

    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        RavineFonts.monoNSFont(size: size, weight: weight, italic: italic)
    }
}

/// Text the lenses draw themselves, outside a table's rows.
enum LensText {
    /// One line of text centered on the height of `rect`, cut at its end when it is too long.
    /// The view it is drawn in is flipped.
    static func draw(
        _ text: String, in rect: NSRect, font: NSFont, color: NSColor, trailing: Bool = false, dotted: Bool = false,
        kern: CGFloat = 0
    ) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = trailing ? .right : .left
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color, .paragraphStyle: style, .kern: kern,
        ]
        if dotted {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
            attributes[.underlineColor] = LensPaint.ink3
        }
        let height = ceil(font.ascender - font.descender + font.leading)
        (text as NSString).draw(
            with: NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }
}
