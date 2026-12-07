import AppKit
import SwiftUI

/// The Ravine mark (`R1` · Overhang `r`): an architectural lowercase `r` hood enclosing an isolated
/// concentric core across a uniform channel. Its two paths are those of `design/geometry.json`
/// (`DesignGeometry.BrandMark`), the ones the HTML workbench draws, so the SwiftUI view, the menu
/// bar image and the app icon are the same shape as every other drawing of the mark.
enum RavineLogoGeometry {
    /// Clay, the brand accent of the inner core, distinct from the achromatic chrome and states.
    static let clayLight = DesignTokens.Light.clay
    static let clayDark = DesignTokens.Dark.clay

    /// The outer `r` hood, scaled from its square view box into the largest square centered in
    /// `rect`. y runs down, as in the view box.
    static func outerPath(in rect: CGRect) -> CGPath {
        SVGPathParser.path(DesignGeometry.BrandMark.hoodPath, transform: viewBoxTransform(into: rect))
    }

    /// The inner isolated core, in the same square as `outerPath(in:)`.
    static func innerPath(in rect: CGRect) -> CGPath {
        SVGPathParser.path(DesignGeometry.BrandMark.corePath, transform: viewBoxTransform(into: rect))
    }

    /// Maps the view box onto the largest square centered in `rect`.
    static func viewBoxTransform(into rect: CGRect) -> CGAffineTransform {
        let side = min(rect.width, rect.height)
        let scale = side / DesignGeometry.BrandMark.viewBox
        return CGAffineTransform(translationX: rect.midX - side / 2, y: rect.midY - side / 2)
            .scaledBy(x: scale, y: scale)
    }
}

/// Reads the SVG path data the design files hold: moves, lines, cubic curves, horizontal and
/// vertical lines and closes, absolute (`M L C H V Z`) or relative (`m l c h v z`).
enum SVGPathParser {
    static func path(_ data: String, transform: CGAffineTransform = .identity) -> CGPath {
        let path = CGMutablePath()
        var tokens = tokenize(data)[...]
        var command: Character = "M"
        var current = CGPoint.zero
        var start = CGPoint.zero

        func number() -> CGFloat? {
            guard case .number(let value)? = tokens.first else { return nil }
            tokens.removeFirst()
            return value
        }
        func point(relative: Bool) -> CGPoint? {
            guard let x = number(), let y = number() else { return nil }
            return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        }

        while let token = tokens.first {
            if case .command(let c) = token {
                command = c
                tokens.removeFirst()
            }
            let relative = command.isLowercase
            switch command.uppercased().first {
            case "M":
                guard let p = point(relative: relative) else { return path.copy() ?? path }
                path.move(to: p, transform: transform)
                current = p
                start = p
                // Pairs after a move are lines.
                command = relative ? "l" : "L"
            case "L":
                guard let p = point(relative: relative) else { return path.copy() ?? path }
                path.addLine(to: p, transform: transform)
                current = p
            case "H":
                guard let x = number() else { return path.copy() ?? path }
                current = CGPoint(x: relative ? current.x + x : x, y: current.y)
                path.addLine(to: current, transform: transform)
            case "V":
                guard let y = number() else { return path.copy() ?? path }
                current = CGPoint(x: current.x, y: relative ? current.y + y : y)
                path.addLine(to: current, transform: transform)
            case "C":
                guard let c1 = point(relative: relative), let c2 = point(relative: relative),
                    let p = point(relative: relative)
                else { return path.copy() ?? path }
                path.addCurve(to: p, control1: c1, control2: c2, transform: transform)
                current = p
            case "Z":
                path.closeSubpath()
                current = start
                // A close takes no numbers: anything after it starts with its own command.
                if case .number? = tokens.first { tokens.removeFirst() }
            default:
                // A command this parser does not know ends the path where it stands.
                return path.copy() ?? path
            }
        }
        return path.copy() ?? path
    }

    private enum Token {
        case command(Character)
        case number(CGFloat)
    }

    private static func tokenize(_ data: String) -> [Token] {
        var tokens: [Token] = []
        var number = ""
        func flush() {
            if let value = Double(number) { tokens.append(.number(CGFloat(value))) }
            number = ""
        }
        for ch in data {
            if ch.isLetter && ch != "e" && ch != "E" {
                flush()
                tokens.append(.command(ch))
            } else if ch == "-" && !number.isEmpty && number.last != "e" && number.last != "E" {
                flush()
                number = "-"
            } else if ch == "." && number.contains(".") && !number.contains("e") {
                flush()
                number = "."
            } else if ch.isNumber || ch == "." || ch == "-" || ch == "e" || ch == "E" {
                number.append(ch)
            } else {
                flush()
            }
        }
        flush()
        return tokens
    }
}

/// The mark as a SwiftUI view. Without explicit colors it takes the palette's ink for the outer
/// hood, `ink3` when it stands for nothing yet (`isEmpty`), and Clay for the inner core.
struct RavineLogoMark: View {
    var size: CGFloat = 16
    var accent: Color?
    var primary: Color?
    /// A mark shown where there is nothing yet, such as an empty list.
    var isEmpty: Bool = false

    @Environment(\.palette) private var palette

    var body: some View {
        let accent = accent ?? palette.clay
        let primary = primary ?? (isEmpty ? palette.ink3 : palette.ink)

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
