import AppKit
import SwiftUI

/// The Skerne mark (`5A` · Fault Interlock): an upright machined square cleaved NW→SE into two
/// solid halves. One geometry feeds the SwiftUI view, the menu bar image, and the app icon.
enum SkerneLogoGeometry {
    /// Signal Vermilion brand accent for the lower half (distinct from app UI chrome and states).
    static let vermilionLight = Swatch(hex: 0xD14922)
    static let vermilionDark = Swatch(hex: 0xED643B)

    /// Upper solid half on the 32×32 canonical grid, scaled into `rect`.
    static func upperPath(in rect: CGRect) -> CGPath {
        let side = min(rect.width, rect.height)
        let ox = rect.midX - side / 2
        let oy = rect.midY - side / 2
        let s = side / 32
        let r = 2.5 * s
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

        let p = CGMutablePath()
        p.move(to: pt(5.5, 8.0))
        p.addArc(tangent1End: pt(5.5, 5.5), tangent2End: pt(8.0, 5.5), radius: r)
        p.addLine(to: pt(24.0, 5.5))
        p.addArc(tangent1End: pt(26.5, 5.5), tangent2End: pt(26.5, 8.0), radius: r)
        p.addLine(to: pt(26.5, 17.5))
        p.addLine(to: pt(19.62, 17.5))
        p.addLine(to: pt(13.62, 11.5))
        p.addLine(to: pt(5.5, 11.5))
        p.closeSubpath()
        return p
    }

    /// Lower solid half on the 32×32 canonical grid, scaled into `rect`.
    static func lowerPath(in rect: CGRect) -> CGPath {
        let side = min(rect.width, rect.height)
        let ox = rect.midX - side / 2
        let oy = rect.midY - side / 2
        let s = side / 32
        let r = 2.5 * s
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

        let p = CGMutablePath()
        p.move(to: pt(5.5, 14.5))
        p.addLine(to: pt(12.38, 14.5))
        p.addLine(to: pt(18.38, 20.5))
        p.addLine(to: pt(26.5, 20.5))
        p.addLine(to: pt(26.5, 24.0))
        p.addArc(tangent1End: pt(26.5, 26.5), tangent2End: pt(24.0, 26.5), radius: r)
        p.addLine(to: pt(8.0, 26.5))
        p.addArc(tangent1End: pt(5.5, 26.5), tangent2End: pt(5.5, 24.0), radius: r)
        p.closeSubpath()
        return p
    }
}

/// The mark as a SwiftUI view. Without explicit colors it takes the palette's ink for the upper
/// half and Signal Vermilion for the lower half.
struct SkerneLogoMark: View {
    var size: CGFloat = 16
    var accent: Color?
    var primary: Color?

    @Environment(\.palette) private var palette

    var body: some View {
        let accent = accent ?? (palette.isDark ? SkerneLogoGeometry.vermilionDark.color : SkerneLogoGeometry.vermilionLight.color)
        let primary = primary ?? palette.ink

        Canvas { context, canvasSize in
            let rect = CGRect(origin: .zero, size: canvasSize)
            context.fill(Path(SkerneLogoGeometry.upperPath(in: rect)), with: .color(primary))
            context.fill(Path(SkerneLogoGeometry.lowerPath(in: rect)), with: .color(accent))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Draws the mark as AppKit images.
enum SkerneIconRenderer {
    /// For `NSStatusItem` or a `MenuBarExtra` title. A template image: the menu bar tints it.
    static func menuBarTemplateImage(side: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            fillMark(in: context, rect: rect.insetBy(dx: 0.5, dy: 0.5), primary: NSColor.black, accent: NSColor.black)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Skerne"
        return image
    }

    /// For `NSApp.applicationIconImage`: the `5A` mark on a warm obsidian rounded tile, on the
    /// macOS icon grid.
    static func appIconImage(side: CGFloat = 512) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let unit = min(rect.width, rect.height) / 1024
            let tile = rect.insetBy(dx: 100 * unit, dy: 100 * unit)
            let tilePath = RoundedRectangle(cornerRadius: 185 * unit, style: .continuous).path(in: tile).cgPath

            context.saveGState()
            context.addPath(tilePath)
            context.clip()
            let colors = [Swatch(hex: 0x1E1D1A).cgColor, Swatch(hex: 0x11110F).cgColor] as CFArray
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
                rect: tile.insetBy(dx: 108 * unit, dy: 108 * unit),
                primary: Swatch(hex: 0xEFEDE8),
                accent: SkerneLogoGeometry.vermilionDark
            )
            return true
        }
        image.accessibilityDescription = "Skerne"
        return image
    }

    private static func fillMark(in context: CGContext, rect: CGRect, primary: Swatch, accent: Swatch) {
        context.saveGState()
        context.addPath(SkerneLogoGeometry.upperPath(in: rect))
        context.setFillColor(primary.cgColor)
        context.fillPath()
        context.addPath(SkerneLogoGeometry.lowerPath(in: rect))
        context.setFillColor(accent.cgColor)
        context.fillPath()
        context.restoreGState()
    }

    private static func fillMark(in context: CGContext, rect: CGRect, primary: NSColor, accent: NSColor) {
        context.saveGState()
        context.addPath(SkerneLogoGeometry.upperPath(in: rect))
        context.setFillColor(primary.cgColor)
        context.fillPath()
        context.addPath(SkerneLogoGeometry.lowerPath(in: rect))
        context.setFillColor(accent.cgColor)
        context.fillPath()
        context.restoreGState()
    }
}
