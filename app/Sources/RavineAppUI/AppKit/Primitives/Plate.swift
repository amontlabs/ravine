import AppKit
import QuartzCore

/// The machined surfaces of Optical Hardware: cut from one block, with a hairline of light on the top
/// edge, a one-pixel lip and a short contact shadow, or sunk into the surface around them.
///
/// A surface is drawn once for each look, at the smallest size that holds its corners, and the
/// layer that shows it stretches the middle pixel (nine parts).
@MainActor
enum Plate {
    enum Style: Hashable, Sendable {
        /// One color and no edges.
        case flat(Paint)
        /// A button, or the knob of a segmented control.
        case raised
        /// A host in a list: raised by its lip alone.
        case chip
        /// A field or a track.
        case recessed
        /// A button held down, or one that is on.
        case well
        /// The one ordinary confirm of a panel.
        case primary
        /// Outside control, in Clay.
        case accent
        /// A decision that waits for the owner.
        case amber
        /// Something waits for the owner: a wash of amber in an amber edge.
        case waiting
        /// An action that cannot be undone.
        case carmine
        /// A boxed region: one color with a line around it, faint when the line has a color of its own.
        case edged(Paint, Paint)
        /// A menu or a popover, with its long shadow.
        case popover
        /// What was sent and is not done yet: dashes and no fill, so it never looks like what is.
        case ghost
    }

    enum Phase: Hashable, Sendable { case rest, hover, pressed }

    /// How far light, shadow and focus ring reach past the edge of a plate.
    nonisolated static let margin: CGFloat = 4
    nonisolated static let dash: [CGFloat] = [3, 2]

    /// A drawn surface with `margin` around it, and its middle pixel as a layer's `contentsCenter`.
    struct Sheet {
        let image: CGImage
        let center: CGRect
    }

    private struct Key: Hashable {
        let style: Style
        let phase: Phase
        let look: Look
        let radius, scale: CGFloat
        let width, height: Int
    }

    private static var sheets: [Key: Sheet] = [:]

    /// The sheet for a plate of `size`. Every size that holds the corners shares one sheet; a side
    /// too short for them has one of its own, which is not stretched along it.
    static func sheet(
        _ style: Style, _ phase: Phase = .rest, radius: CGFloat, size: CGSize, look: Look, scale: CGFloat
    ) -> Sheet? {
        guard style != .ghost, size.width > 0, size.height > 0 else { return nil }
        let corner = Int(((radius * 1.528665 + margin) * scale).rounded(.up))
        let width = min(Int((size.width * scale).rounded()), 2 * corner + 1)
        let height = min(Int((size.height * scale).rounded()), 2 * corner + 1)
        let key = Key(style: style, phase: phase, look: look, radius: radius, scale: scale, width: width, height: height)
        if let known = sheets[key] { return known }

        let edge = Int((margin * scale).rounded(.up))
        let (across, down) = (width + 2 * edge, height + 2 * edge)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: across, height: down, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        let rect = CGRect(
            x: CGFloat(edge) / scale, y: CGFloat(edge) / scale, width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        draw(cut(style, phase, look), radius: radius, in: rect, context, scale: scale)
        guard let image = context.makeImage() else { return nil }
        let center = CGRect(
            x: CGFloat(across / 2) / CGFloat(across), y: CGFloat(down / 2) / CGFloat(down),
            width: 1 / CGFloat(across), height: 1 / CGFloat(down))
        let made = Sheet(image: image, center: center)
        sheets[key] = made
        return made
    }

    /// The continuous corner of SwiftUI and Core Animation. On a side under 3.06 radii its long
    /// tails draw in, down to an all but round end at two radii.
    nonisolated static func squircle(_ rect: CGRect, radius: CGFloat) -> CGPath {
        let r = min(radius, rect.width / 2, rect.height / 2)
        guard r > 0 else { return CGPath(rect: rect, transform: nil) }
        /// Where the curve leaves a side of this length, and the two controls on that side.
        func tails(_ side: CGFloat) -> [CGFloat] {
            let room = min(1, (side / (2 * r) - 1) / 0.528665)
            return [1 + 0.528665 * room, 0.96 + 0.128493 * room, 0.82 + 0.048407 * room]
        }
        let (h, v) = (tails(rect.width), tails(rect.height))
        let path = CGMutablePath()
        for (index, right, bottom) in [(0, true, false), (1, true, true), (2, false, true), (3, false, false)] {
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: right ? rect.maxX - x * r : rect.minX + x * r, y: bottom ? rect.maxY - y * r : rect.minY + y * r)
            }
            var points = [
                at(h[0], 0), at(h[1], 0), at(h[2], 0), at(0.631494, 0.074911), at(0.372824, 0.169060),
                at(0.169060, 0.372824), at(0.074911, 0.631494), at(0, v[2]), at(0, v[1]), at(0, v[0]),
            ]
            if right == bottom { points.reverse() }
            if index == 0 { path.move(to: points[0]) } else { path.addLine(to: points[0]) }
            for i in [1, 4, 7] { path.addCurve(to: points[i + 2], control1: points[i], control2: points[i + 1]) }
        }
        path.closeSubpath()
        return path
    }

    // MARK: Cutting

    private typealias Cut = (fill: Swatch, over: Swatch?, edges: [ShadowLayer])

    private static func cut(_ style: Style, _ phase: Phase, _ look: Look) -> Cut {
        typealias D = DesignTokens.DarkShadow
        typealias L = DesignTokens.LightShadow
        func edges(_ dark: [ShadowLayer], _ light: [ShadowLayer]) -> [ShadowLayer] { look.isDark ? dark : light }
        let pressed = edges(D.pressed, L.pressed), lip = edges(D.primaryLip, L.primaryLip)
        /// Under the pointer a solid fill moves away from its text, so the text loses no contrast.
        func shade(_ hover: Swatch, _ press: Swatch) -> Swatch? {
            switch phase {
            case .rest: nil
            case .hover: hover
            case .pressed: press
            }
        }
        let shaded = shade(
            look.isDark ? .white.opacity(0.12) : .black.opacity(0.10), .black.opacity(look.isDark ? 0.16 : 0.20))
        func line(_ color: Swatch) -> ShadowLayer { ShadowLayer(inset: true, x: 0, y: 0, blur: 0, spread: 1, color: color) }
        /// Light and shadow alone do not set a surface apart for someone who asked for more contrast.
        let outline = look.highContrast ? [line(Paint.line2.swatch(look))] : []

        switch style {
        case .flat(let paint): return (paint.swatch(look), nil, [])
        case .raised where phase == .pressed: return (Paint.e3.swatch(look), nil, pressed + outline)
        case .raised:
            let light = edges(D.spec + D.lip + D.contact, L.spec + L.lip + L.contact)
            return ((phase == .hover ? Paint.e4 : .e3).swatch(look), nil, light + outline)
        case .chip: return (Paint.e3.swatch(look), nil, edges(D.lip, L.lip) + outline)
        case .recessed: return (Paint.e0.swatch(look), nil, edges(D.recess, L.recess) + outline)
        case .well: return (Paint.e4.swatch(look), nil, pressed + outline)
        case .primary:
            let away: Swatch = look.isDark ? .black : .white
            return (Paint.inv.swatch(look), shade(away.opacity(look.isDark ? 0.10 : 0.14), away.opacity(look.isDark ? 0.20 : 0.24)), lip)
        case .accent: return (Paint.clay.swatch(look), shaded, lip)
        case .amber: return (Paint.amber.swatch(look), shaded, lip)
        case .waiting:
            let amber = Paint.amber.swatch(look)
            return (phase == .rest ? Paint.amberWash.swatch(look) : amber.opacity(0.18), nil, [line(amber.opacity(look.highContrast ? 1 : 0.35))])
        case .edged(let fill, let edge):
            return (fill.swatch(look), nil, [line(edge.swatch(look).opacity(edge == .line || look.highContrast ? 1 : 0.35))])
        case .carmine: return (Paint.dangerBg.swatch(look), shade(.black.opacity(0.12), .black.opacity(0.20)), lip)
        case .popover: return (Paint.e3.swatch(look), nil, edges(D.spec, L.spec) + pop(look).filter { $0.blur == 0 } + outline)
        case .ghost: return (.black.opacity(0), nil, [])
        }
    }

    fileprivate static func pop(_ look: Look) -> [ShadowLayer] {
        look.isDark ? DesignTokens.DarkShadow.pop : DesignTokens.LightShadow.pop
    }

    /// `y` of a layer points down, as in CSS, and up in `context`. A shadow is not scaled by the
    /// context, so its offset and blur are given in pixels.
    private static func draw(_ cut: Cut, radius: CGFloat, in rect: CGRect, _ context: CGContext, scale: CGFloat) {
        let shape = squircle(rect, radius: radius)
        func fill(_ color: Swatch, _ path: CGPath = shape, rule: CGPathFillRule = .winding) {
            context.addPath(path)
            context.setFillColor(color.cgColor)
            context.fillPath(using: rule)
        }
        func stroke(_ layer: ShadowLayer, outset: CGFloat) {
            context.addPath(squircle(rect.insetBy(dx: -outset, dy: -outset), radius: radius + outset))
            context.setStrokeColor(layer.color.cgColor)
            context.setLineWidth(layer.spread)
            context.strokePath()
        }
        func shadow(_ layer: ShadowLayer, from x: CGFloat = 0) {
            context.setShadow(
                offset: CGSize(width: (layer.x - x) * scale, height: -layer.y * scale), blur: layer.blur * scale,
                color: layer.color.cgColor)
        }
        func alone(_ body: () -> Void) {
            context.saveGState()
            body()
            context.restoreGState()
        }

        for layer in cut.edges where !layer.inset {
            if layer.blur > 0 {
                alone { shadow(layer); fill(cut.fill) }
            } else if layer.spread > 0 {
                stroke(layer, outset: layer.spread / 2)
            } else {
                alone { context.translateBy(x: layer.x, y: -layer.y); fill(layer.color) }
            }
        }
        fill(cut.fill)
        for layer in cut.edges where layer.inset && layer.spread == 0 {
            alone {
                context.addPath(shape)
                context.clip()
                if layer.blur == 0 {
                    let y = layer.y > 0 ? rect.maxY - layer.y : rect.minY
                    fill(layer.color, CGPath(rect: CGRect(x: rect.minX, y: y, width: rect.width, height: abs(layer.y)), transform: nil))
                } else {
                    // The shadow of everything around the shape, cast from out of sight.
                    let away = 2 * rect.width + 100
                    let around = CGMutablePath()
                    around.addRect(rect.insetBy(dx: -20, dy: -20).offsetBy(dx: away, dy: 0))
                    around.addPath(shape, transform: CGAffineTransform(translationX: away, y: 0))
                    shadow(layer, from: away)
                    fill(.black, around, rule: .evenOdd)
                }
            }
        }
        for layer in cut.edges where layer.inset && layer.spread > 0 { stroke(layer, outset: -layer.spread / 2) }
        if let over = cut.over { fill(over) }
    }
}

/// A plate behind the content of a view, with the ring of keyboard focus around it. It takes no
/// clicks. Its alignment rect is the edge of the plate: constrain that to the view it stands behind.
final class PlateView: DrawnView {
    /// Nil shows nothing but the ring.
    var style: Plate.Style? { didSet { if style != oldValue { fade() } } }
    var phase: Plate.Phase = .rest { didSet { if phase != oldValue { fade() } } }
    var isRinged = false { didSet { if isRinged != oldValue { redraw() } } }
    let radius: CGFloat

    private var dashes: CAShapeLayer?
    private var ring: CAShapeLayer?
    private var fades = false

    init(_ style: Plate.Style?, radius: CGFloat = DesignTokens.Radius.control) {
        self.style = style
        self.radius = radius
        super.init(frame: .zero)
    }

    private func fade() {
        fades = true
        redraw()
    }

    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsets(top: Plate.margin, left: Plate.margin, bottom: Plate.margin, right: Plate.margin)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        let look = Look(effectiveAppearance), scale = pixelScale
        let plate = bounds.insetBy(dx: Plate.margin, dy: Plate.margin)
        CATransaction.begin()
        defer { CATransaction.commit() }
        CATransaction.setDisableActions(true)

        if fades, layer.contents != nil { layer.play(CATransition(), seconds: DesignTokens.Motion.hoverSeconds) }
        fades = false
        let sheet = style.flatMap { Plate.sheet($0, phase, radius: radius, size: plate.size, look: look, scale: scale) }
        layer.contents = sheet?.image
        layer.contentsCenter = sheet?.center ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        layer.contentsScale = scale

        let drop = style == .popover ? Plate.pop(look).first { $0.blur > 0 } : nil
        layer.shadowOpacity = drop == nil ? 0 : 1
        if let drop {
            layer.shadowColor = drop.color.cgColor
            layer.shadowRadius = drop.blur / 2
            layer.shadowOffset = CGSize(width: drop.x, height: -drop.y)
            layer.shadowPath = Plate.squircle(plate, radius: radius)
        }
        outline(&dashes, shown: style == .ghost, around: plate, outset: -0.5, width: 1, .ink2, dash: Plate.dash)
        outline(&ring, shown: isRinged, around: plate, outset: 1.75, width: 1.5, .focusRing)
    }

    private func outline(
        _ line: inout CAShapeLayer?, shown: Bool, around plate: CGRect, outset: CGFloat, width: CGFloat, _ paint: Paint,
        dash: [CGFloat] = []
    ) {
        guard shown, let layer, plate.width > 1, plate.height > 1 else {
            line?.removeFromSuperlayer()
            line = nil
            return
        }
        let made = line ?? CAShapeLayer()
        if line == nil { layer.addSublayer(made) }
        line = made
        made.frame = bounds
        made.path = Plate.squircle(plate.insetBy(dx: -outset, dy: -outset), radius: radius + outset)
        made.fillColor = nil
        made.strokeColor = paint.color.cgColor
        made.lineWidth = width
        made.lineDashPattern = dash.isEmpty ? nil : dash.map { NSNumber(value: Double($0)) }
    }
}

/// What floats over the window, on the plate of a popover, whose corners cut what it holds.
final class FloatingCard: Pane {
    init(_ content: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        super.init()
        let clip = Pane()
        clip.layer?.cornerRadius = DesignTokens.Radius.popover
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        clip.pin(content, insets: insets)
        pin(PlateView(.popover, radius: DesignTokens.Radius.popover))
        pin(clip)
    }
}

// MARK: - Motion

@MainActor
extension CALayer {
    /// Plays `animation` on the app's one curve, unless the person asked for less motion.
    func play(_ animation: CAAnimation, seconds: Double, key: String = "play") {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let (x1, y1, x2, y2) = DesignTokens.Motion.easeCubic
        animation.duration = seconds
        animation.timingFunction = CAMediaTimingFunction(controlPoints: Float(x1), Float(y1), Float(x2), Float(y2))
        add(animation, forKey: key)
    }

    /// Comes in from `start`, where its place and its clicks already are the final ones.
    func appear(from start: CATransform3D, seconds: Double) {
        let fade = CABasicAnimation(keyPath: "opacity"), move = CABasicAnimation(keyPath: "transform"), both = CAAnimationGroup()
        fade.fromValue = 0
        move.fromValue = start
        both.animations = [fade, move]
        play(both, seconds: seconds, key: "appear")
    }

    /// Leaves a picture of `view`, a subview of this layer's view, that fades out over `color`: over what
    /// the view shows when it is `onTop`, and else under it.
    func fadeOut(pictureOf view: NSView, over color: CGColor? = nil, onTop: Bool = false, seconds: Double) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, view.window?.isVisible == true,
              let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: picture)
        let whole = CALayer(), image = CALayer()
        whole.frame = bounds
        // Its places count from the top as this layer's do.
        whole.isGeometryFlipped = isGeometryFlipped
        whole.backgroundColor = color
        whole.opacity = 0
        image.frame = view.frame
        image.contents = picture.cgImage
        whole.addSublayer(image)
        if onTop { addSublayer(whole) } else { insertSublayer(whole, at: 0) }
        CATransaction.begin()
        CATransaction.setCompletionBlock { whole.removeFromSuperlayer() }
        let fade = CABasicAnimation(keyPath: "opacity")
        (fade.fromValue, fade.toValue) = (1, 0)
        whole.play(fade, seconds: seconds)
        CATransaction.commit()
    }
}
