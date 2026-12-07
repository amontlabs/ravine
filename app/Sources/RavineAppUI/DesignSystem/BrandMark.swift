import AppKit
import SwiftUI

/// The Ravine mark (`R1` · Overhang `r`): an architectural lowercase `r` hood enclosing an isolated
/// concentric core across a uniform channel. One geometry feeds the SwiftUI view, the menu bar
/// image, and the app icon.
enum RavineLogoGeometry {
    /// Clay brand accent for the inner isolated core (distinct from achromatic app chrome and states).
    static let clayLight = Swatch(hex: 0xC25327)
    static let clayDark = Swatch(hex: 0xE5784C)

    /// Outer `r` hood on the 32×32 canonical grid, scaled into `rect`.
    static func outerPath(in rect: CGRect) -> CGPath {
        let side = min(rect.width, rect.height)
        let ox = rect.midX - side / 2
        let oy = rect.midY - side / 2
        let s = side / 32
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

        let p = CGMutablePath()
        p.move(to: pt(5.6, 14.6))
        p.addCurve(to: pt(16.0, 5.2), control1: pt(5.6, 8.4), control2: pt(9.8, 5.2))
        p.addLine(to: pt(25.4, 5.2))
        p.addCurve(to: pt(26.2, 6.0), control1: pt(25.9, 5.2), control2: pt(26.2, 5.5))
        p.addLine(to: pt(26.2, 10.2))
        p.addCurve(to: pt(25.4, 11.0), control1: pt(26.2, 10.7), control2: pt(25.9, 11.0))
        p.addLine(to: pt(16.6, 11.0))
        p.addCurve(to: pt(11.4, 15.8), control1: pt(13.2, 11.0), control2: pt(11.4, 12.6))
        p.addLine(to: pt(11.4, 26.0))
        p.addCurve(to: pt(10.6, 26.8), control1: pt(11.4, 26.5), control2: pt(11.1, 26.8))
        p.addLine(to: pt(6.4, 26.8))
        p.addCurve(to: pt(5.6, 26.0), control1: pt(5.9, 26.8), control2: pt(5.6, 26.5))
        p.closeSubpath()
        return p
    }

    /// Inner isolated core on the 32×32 canonical grid, scaled into `rect`.
    static func innerPath(in rect: CGRect) -> CGPath {
        let side = min(rect.width, rect.height)
        let ox = rect.midX - side / 2
        let oy = rect.midY - side / 2
        let s = side / 32
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

        let p = CGMutablePath()
        p.move(to: pt(15.0, 17.6))
        p.addCurve(to: pt(18.0, 14.6), control1: pt(15.0, 15.8), control2: pt(16.2, 14.6))
        p.addLine(to: pt(25.4, 14.6))
        p.addCurve(to: pt(26.2, 15.4), control1: pt(25.9, 14.6), control2: pt(26.2, 14.9))
        p.addLine(to: pt(26.2, 26.0))
        p.addCurve(to: pt(25.4, 26.8), control1: pt(26.2, 26.5), control2: pt(25.9, 26.8))
        p.addLine(to: pt(15.8, 26.8))
        p.addCurve(to: pt(15.0, 26.0), control1: pt(15.3, 26.8), control2: pt(15.0, 26.5))
        p.closeSubpath()
        return p
    }
}

/// The mark as a SwiftUI view. Without explicit colors it takes the palette's ink for the outer
/// overhang and Clay for the inner core.
struct RavineLogoMark: View {
    var size: CGFloat = 16
    var accent: Color?
    var primary: Color?

    @Environment(\.palette) private var palette

    var body: some View {
        let accent = accent ?? (palette.isDark ? RavineLogoGeometry.clayDark.color : RavineLogoGeometry.clayLight.color)
        let primary = primary ?? palette.ink

        Canvas { context, canvasSize in
            let rect = CGRect(origin: .zero, size: canvasSize)
            context.fill(Path(RavineLogoGeometry.outerPath(in: rect)), with: .color(primary))
            context.fill(Path(RavineLogoGeometry.innerPath(in: rect)), with: .color(accent))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Draws the mark as AppKit images.
enum RavineIconRenderer {
    /// For `NSStatusItem` or a `MenuBarExtra` title. A template image: the menu bar tints it.
    static func menuBarTemplateImage(side: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            fillMark(in: context, rect: rect.insetBy(dx: 0.5, dy: 0.5), primary: NSColor.black, accent: NSColor.black)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Ravine"
        return image
    }

    /// For `NSApp.applicationIconImage`: the `R1` mark on a dark warm limestone rounded tile, on
    /// the macOS icon grid.
    static func appIconImage(side: CGFloat = 512) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let unit = min(rect.width, rect.height) / 1024
            let tile = rect.insetBy(dx: 100 * unit, dy: 100 * unit)
            let tilePath = RoundedRectangle(cornerRadius: 185 * unit, style: .continuous).path(in: tile).cgPath

            context.saveGState()
            context.addPath(tilePath)
            context.clip()
            let colors = [Swatch(hex: 0x211F1A).cgColor, Swatch(hex: 0x12110E).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: tile.midX, y: tile.minY),
                    end: CGPoint(x: tile.midX, y: tile.maxY),
                    options: []
                )
            }
            // An inner edge light, drawn inside the clip so that only its inner half shows.
            context.addPath(tilePath)
            context.setStrokeColor(Swatch.white.opacity(0.13).cgColor)
            context.setLineWidth(8 * unit)
            context.strokePath()
            context.restoreGState()

            fillMark(
                in: context,
                rect: tile.insetBy(dx: 104 * unit, dy: 104 * unit),
                primary: Swatch(hex: 0xF0ECE2),
                accent: RavineLogoGeometry.clayDark
            )
            return true
        }
        image.accessibilityDescription = "Ravine"
        return image
    }

    private static func fillMark(in context: CGContext, rect: CGRect, primary: Swatch, accent: Swatch) {
        context.saveGState()
        context.addPath(RavineLogoGeometry.outerPath(in: rect))
        context.setFillColor(primary.cgColor)
        context.fillPath()
        context.addPath(RavineLogoGeometry.innerPath(in: rect))
        context.setFillColor(accent.cgColor)
        context.fillPath()
        context.restoreGState()
    }

    private static func fillMark(in context: CGContext, rect: CGRect, primary: NSColor, accent: NSColor) {
        context.saveGState()
        context.addPath(RavineLogoGeometry.outerPath(in: rect))
        context.setFillColor(primary.cgColor)
        context.fillPath()
        context.addPath(RavineLogoGeometry.innerPath(in: rect))
        context.setFillColor(accent.cgColor)
        context.fillPath()
        context.restoreGState()
    }
}
