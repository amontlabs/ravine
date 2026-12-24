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
    /// kind (`paint`), and the solid line of a fact is drawn in dashes, so no damaged line keeps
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
    static func paint(_ style: Style, damaged: Bool = false) -> Paint {
        if damaged { return .carmine }
        switch style {
        case .solid: return .factRail
        case .dotted, .double: return .ink2
        case .dashed: return .amber
        }
    }

    /// Draws one rail at the leading edge of `rect`, in the appearance that is current. The
    /// context's y runs down, as in a flipped view.
    static func draw(
        _ style: Style, damaged: Bool = false, in rect: CGRect, phase: CGFloat = 0, context: CGContext
    ) {
        context.setFillColor(paint(style, damaged: damaged).color.cgColor)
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
final class RailView: DrawnView {
    private let style: Rail.Style
    private let damaged: Bool

    init(_ style: Rail.Style, damaged: Bool = false) {
        self.style = style
        self.damaged = damaged
        super.init(frame: .zero)
        // The text beside the rail says what the rail shows.
        setAccessibilityElement(false)
        // It is as wide as its marks, however short the text beside it.
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: Rail.width, height: NSView.noIntrinsicMetric) }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        Rail.draw(style, damaged: damaged, in: bounds, context: context)
    }
}
