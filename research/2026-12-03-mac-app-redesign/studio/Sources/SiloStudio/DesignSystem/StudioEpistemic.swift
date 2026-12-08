import AppKit
import SwiftUI

// What Silo knows of an item sets how it looks. Every rail, in SwiftUI or in an AppKit cell,
// takes its shapes from `EpistemicRailGeometry` and its color from `StudioPalette.railSwatch`,
// so a report, an opinion or a gap is never drawn as a fact.

extension StudioPalette {
    /// The color of the rail of one item. An alert turns a fact or a report crimson. An opinion
    /// is always indigo and a gap always amber: crimson on either would make it read as
    /// something Silo saw.
    public func railSwatch(_ kind: EpistemicKind, alert: Bool = false) -> Swatch {
        switch kind {
        case .fact: swatch(alert ? .crimson : .factRail)
        case .report: swatch(alert ? .crimson : .reportRail)
        case .opinion: swatch(.opinionRail)
        case .gap: swatch(.amber)
        // A line the app cannot read says nothing, so its rail takes no color of a kind.
        case .unreadable: swatch(.ink3)
        }
    }
}

/// The geometry of a rail, shared by the SwiftUI rail and by AppKit cells that draw it: a solid
/// line for a fact, a dotted one for a report, a diamond on a faint stem for an opinion, a line
/// broken in its middle for a gap, and two thin lines with nothing between them for a line the
/// app cannot read. Each differs by shape as well as by color. Every rail is symmetric top to
/// bottom, so it reads the same in a flipped view; y runs down from the top.
public enum EpistemicRailGeometry {
    /// The column the rail sits in.
    public static let width: CGFloat = 12
    public static let lineWidth: CGFloat = 2
    public static let dotSize: CGFloat = 2
    /// On a height that is a multiple of the pitch, like a 24pt or a 30pt row, the dots of one
    /// row go on into the next without a seam.
    public static let dotPitch: CGFloat = 6

    /// The diamond of an opinion, corner to corner, and the stroke it is drawn with.
    public static let diamondSize: CGFloat = 6
    public static let diamondStroke: CGFloat = 1.25
    /// The line above and below the diamond, and the clear space it leaves around the diamond.
    public static let stemWidth: CGFloat = 1
    public static let stemGap: CGFloat = 2.5

    /// The clear break in the middle of a gap's rail. A short rail breaks for a third of its
    /// height, so each piece stays longer than a report's dot.
    public static let gapBreak: CGFloat = 8

    /// The stem's share of the rail's color: faint beside the diamond, and stronger under
    /// Increase Contrast so it still reads.
    public static func stemOpacity(highContrast: Bool) -> Double { highContrast ? 0.7 : 0.35 }

    /// What to draw for one rail: rectangles to fill in the rail's color, stems to fill at
    /// `stemOpacity` of it, and a diamond to stroke at `diamondStroke` with a miter join.
    public struct Shapes: Equatable {
        public var fills: [CGRect] = []
        public var stems: [CGRect] = []
        public var diamond: CGPath?
    }

    public static func shapes(_ kind: EpistemicKind, height: CGFloat) -> Shapes {
        switch kind {
        case .fact: Shapes(fills: [lineRect(height: height)])
        case .report: Shapes(fills: dotRects(height: height))
        case .gap: Shapes(fills: gapRects(height: height))
        case .opinion: Shapes(stems: stemRects(height: height), diamond: diamondPath(height: height))
        case .unreadable: Shapes(fills: hollowRects(height: height))
        }
    }

    /// The solid rail of a fact, full height so that rows join.
    public static func lineRect(height: CGFloat) -> CGRect {
        CGRect(x: (width - lineWidth) / 2, y: 0, width: lineWidth, height: max(0, height))
    }

    /// The square dots of a report, on whole points.
    public static func dotRects(height: CGFloat) -> [CGRect] {
        let count = Int((height / dotPitch).rounded(.down))
        guard count > 0 else { return [] }
        let leftover = height - CGFloat(count) * dotPitch
        let top = ((leftover + dotPitch - dotSize) / 2).rounded()
        return (0..<count).map { index in
            CGRect(x: (width - dotSize) / 2, y: top + CGFloat(index) * dotPitch, width: dotSize, height: dotSize)
        }
    }

    /// The rail of a gap: a line broken in its middle, as the record is. Its two pieces run to
    /// both ends, so it never reads as the solid line of a fact, whatever the colors.
    public static func gapRects(height: CGFloat) -> [CGRect] {
        let x = (width - lineWidth) / 2
        let piece = (height - min(gapBreak, height / 3)) / 2
        guard piece > 0 else { return [] }
        return [
            CGRect(x: x, y: 0, width: lineWidth, height: piece),
            CGRect(x: x, y: height - piece, width: lineWidth, height: piece),
        ]
    }

    /// The rail of a line the app cannot read: two thin lines, full height, with the space
    /// between them empty, as its content is to the app.
    public static func hollowRects(height: CGFloat) -> [CGRect] {
        let thin = lineWidth / 2
        let left = (width - lineWidth) / 2 - thin
        return [
            CGRect(x: left, y: 0, width: thin, height: max(0, height)),
            CGRect(x: left + thin + lineWidth, y: 0, width: thin, height: max(0, height)),
        ]
    }

    /// The middle of the rail, where an opinion's one diamond sits. `nil` on a rail too short to
    /// hold it.
    public static func diamondCenter(height: CGFloat) -> CGPoint? {
        guard height >= diamondSize + 2 * diamondStroke else { return nil }
        return CGPoint(x: width / 2, y: height / 2)
    }

    /// The outline of the diamond. `nil` on a rail too short to hold it.
    public static func diamondPath(height: CGFloat) -> CGPath? {
        guard let center = diamondCenter(height: height) else { return nil }
        let half = diamondSize / 2
        let path = CGMutablePath()
        path.move(to: CGPoint(x: center.x, y: center.y - half))
        path.addLine(to: CGPoint(x: center.x + half, y: center.y))
        path.addLine(to: CGPoint(x: center.x, y: center.y + half))
        path.addLine(to: CGPoint(x: center.x - half, y: center.y))
        path.closeSubpath()
        return path
    }

    /// The lines above and below the diamond. They run to both ends of the rail, so the opinions
    /// of rows that follow each other hang on one line.
    public static func stemRects(height: CGFloat) -> [CGRect] {
        guard let center = diamondCenter(height: height) else { return [] }
        let reach = diamondSize / 2 + stemGap
        let x = (width - stemWidth) / 2
        return [
            CGRect(x: x, y: 0, width: stemWidth, height: center.y - reach),
            CGRect(x: x, y: center.y + reach, width: stemWidth, height: height - center.y - reach),
        ].filter { $0.height > 0 }
    }

    /// Draws one rail into the current AppKit graphics context, for cells that are not SwiftUI.
    /// `bounds` is the rail's 12pt column at the row's full height.
    public static func draw(_ kind: EpistemicKind, color: NSColor, stemOpacity: Double, in bounds: NSRect) {
        let shapes = shapes(kind, height: bounds.height)
        color.setFill()
        for rect in shapes.fills { NSBezierPath(rect: rect.offsetBy(dx: bounds.minX, dy: bounds.minY)).fill() }
        color.withAlphaComponent(color.alphaComponent * stemOpacity).setFill()
        for rect in shapes.stems { NSBezierPath(rect: rect.offsetBy(dx: bounds.minX, dy: bounds.minY)).fill() }
        if let diamond = shapes.diamond {
            let path = NSBezierPath(cgPath: diamond)
            path.transform(using: AffineTransform(translationByX: bounds.minX, byY: bounds.minY))
            path.lineWidth = diamondStroke
            path.lineJoinStyle = .miter
            color.setStroke()
            path.stroke()
        }
    }

    /// Draws one rail with the palette's color for its kind.
    public static func draw(_ kind: EpistemicKind, alert: Bool = false, palette: StudioPalette, in bounds: NSRect) {
        draw(
            kind,
            color: palette.railSwatch(kind, alert: alert).nsColor,
            stemOpacity: stemOpacity(highContrast: palette.highContrast),
            in: bounds
        )
    }
}

/// The 12pt rail at the start of an item, drawn from `EpistemicRailGeometry`. It fills the
/// height it is given.
public struct EpistemicRail: View {
    private let kind: EpistemicKind
    private let alert: Bool

    @Environment(\.palette) private var palette

    public init(kind: EpistemicKind, alert: Bool = false) {
        self.kind = kind
        self.alert = alert
    }

    public var body: some View {
        let kind = kind
        let color = palette.railSwatch(kind, alert: alert).color
        let stemOpacity = EpistemicRailGeometry.stemOpacity(highContrast: palette.highContrast)
        Canvas { context, size in
            let shapes = EpistemicRailGeometry.shapes(kind, height: size.height)
            for rect in shapes.fills { context.fill(Path(rect), with: .color(color)) }
            for rect in shapes.stems {
                context.fill(Path(rect), with: .color(color.opacity(stemOpacity)))
            }
            if let diamond = shapes.diamond {
                context.stroke(
                    Path(diamond), with: .color(color),
                    style: StrokeStyle(lineWidth: EpistemicRailGeometry.diamondStroke, lineJoin: .miter))
            }
        }
        .frame(width: EpistemicRailGeometry.width)
        .help(kind.accessibilityPrefix)
        .accessibilityHidden(true)
    }
}

/// The tag of a kind that is not a fact: `Unverified`, `Opinion`, `Gap` or `Unreadable`. A fact
/// has none, and this draws nothing for one.
public struct EpistemicTag: View {
    private let kind: EpistemicKind

    public init(kind: EpistemicKind) {
        self.kind = kind
    }

    public var body: some View {
        if let text = kind.tagText {
            SiloBadge(text: text, tone: tone, mono: false)
                .accessibilityHidden(true)
        }
    }

    private var tone: SiloBadge.Tone {
        switch kind {
        case .fact, .report, .unreadable: .neutral
        case .opinion: .opinion
        case .gap: .attention
        }
    }
}

/// An item with the look of its kind: the rail before it, its text in italics for a report, and
/// the kind's tag after it. VoiceOver reads the kind before the item.
public struct EpistemicRow<Content: View>: View {
    private let kind: EpistemicKind
    private let alert: Bool
    private let showsTag: Bool
    private let accessibilityText: String
    private let content: Content

    /// - Parameters:
    ///   - showsTag: False where the row is too dense for a tag; the rail and the italics stay.
    ///   - accessibilityText: What VoiceOver reads after the kind.
    public init(
        kind: EpistemicKind,
        alert: Bool = false,
        showsTag: Bool = true,
        accessibilityText: String,
        @ViewBuilder content: () -> Content
    ) {
        self.kind = kind
        self.alert = alert
        self.showsTag = showsTag
        self.accessibilityText = accessibilityText
        self.content = content()
    }

    public var body: some View {
        HStack(alignment: .center, spacing: Space.sm) {
            EpistemicRail(kind: kind, alert: alert)
                .frame(maxHeight: .infinity)
            content
                .italic(kind.usesItalic)
                .frame(maxWidth: .infinity, alignment: .leading)
            if showsTag {
                EpistemicTag(kind: kind)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(kind.accessibilityLabel(for: accessibilityText))
    }
}

extension EpistemicKind {
    /// The text VoiceOver reads for an item of this kind: the kind, then the item. AppKit cells
    /// that set their own label use it too, so every row says its kind the same way.
    public func accessibilityLabel(for text: String) -> String {
        "\(accessibilityPrefix): \(text)"
    }
}
