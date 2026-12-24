import AppKit
import CoreText
import QuartzCore

/// Rasters the five strata of a grain bench (Model, Tool, File, Host, Report), each into an image of
/// its own, and rasters one again only when its marks, the bench's width, the palette or the scale
/// changed.
struct GrainRaster {
    private struct Key: Equatable {
        let xs: [CGFloat]
        let own: [UInt64]
        let ancestor: [UInt64]
        let width: CGFloat
        let palette: Palette
        let scale: CGFloat
    }

    private var keys = [Key?](repeating: nil, count: DesignGeometry.GrainBench.strataCount)

    /// The strata whose image changed, each with its new one.
    mutating func redraw(
        _ columns: GrainBenchColumns, width: CGFloat, palette: Palette, scale: CGFloat
    ) -> [(stratum: Int, image: CGImage?)] {
        var redrawn: [(stratum: Int, image: CGImage?)] = []
        for stratum in keys.indices {
            let key = Key(
                xs: columns.xs, own: columns.own[stratum], ancestor: columns.ancestor[stratum], width: width,
                palette: palette, scale: scale)
            guard key != keys[stratum] else { continue }
            keys[stratum] = key
            redrawn.append((stratum, Self.image(of: stratum, columns, width: width, palette: palette, scale: scale)))
        }
        return redrawn
    }

    /// One stratum: a bar for each column that holds a line, taller with more of them. Reports are
    /// what a program said and nobody checked, so they are dotted.
    private static func image(
        of stratum: Int, _ columns: GrainBenchColumns, width: CGFloat, palette: Palette, scale: CGFloat
    ) -> CGImage? {
        let pitch = DesignGeometry.GrainBench.stratumPitch, middle = pitch / 2
        let ink = palette.swatch(.ink)
        return .raster(width: width, height: pitch, scale: scale) { ctx in
            func fill(_ counts: [UInt64], _ alpha: Double, bars: (UInt64) -> [(top: CGFloat, height: CGFloat)]) {
                var rects: [CGRect] = []
                for (column, count) in counts.enumerated() where count > 0 {
                    let x = columns.xs[column].rounded(.down)
                    rects += bars(count).map { CGRect(x: x, y: $0.top, width: 1, height: $0.height) }
                }
                ctx.fill(rects, ink.opacity(alpha))
            }
            if stratum == DesignGeometry.GrainBench.strataCount - 1 {
                let reports = zip(columns.own[stratum], columns.ancestor[stratum]).map { $0 &+ $1 }
                fill(reports, 0.9) { _ in [(middle - 1.5, 1), (middle + 0.5, 1)] }
            } else {
                for (counts, alpha) in [(columns.ancestor[stratum], 0.42), (columns.own[stratum], 0.86)] {
                    fill(counts, alpha) { count in
                        let height: CGFloat = count == 1 ? 2 : count <= 3 ? 3 : 4
                        return [(middle - height / 2, height)]
                    }
                }
            }
        }
    }
}

// MARK: - Drawing by hand

extension CGImage {
    /// An sRGB image `width` by `height` points at `scale`, which `draw` fills in points from its top
    /// left corner. Nil when it has no size.
    static func raster(width: CGFloat, height: CGFloat, scale: CGFloat, draw: (CGContext) -> Void) -> CGImage? {
        let pixelsWide = Int((width * scale).rounded(.up)), pixelsHigh = Int((height * scale).rounded(.up))
        guard pixelsWide > 0, pixelsHigh > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: pixelsWide, height: pixelsHigh, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(pixelsHigh))
        ctx.scaleBy(x: scale, y: -scale)
        draw(ctx)
        return ctx.makeImage()
    }
}

extension CGContext {
    func fill(_ rects: [CGRect], _ swatch: Swatch) {
        guard !rects.isEmpty else { return }
        setFillColor(swatch.cgColor)
        fill(rects)
    }
}

/// One line of text, laid out once to be measured and then drawn in a context whose y runs down.
struct CanvasLabel {
    let width: CGFloat
    private let line: CTLine
    /// From the middle of the line down to its baseline.
    private let drop: CGFloat

    init(_ text: String, _ font: NSFont) {
        line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text,
            attributes: [.font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true]))
        var ascent: CGFloat = 0, descent: CGFloat = 0
        width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        drop = (ascent - descent) / 2
    }

    func draw(in ctx: CGContext, x: CGFloat, baseline: CGFloat, _ swatch: Swatch) {
        ctx.setFillColor(swatch.cgColor)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(line, ctx)
    }

    func draw(in ctx: CGContext, x: CGFloat, middle: CGFloat, _ swatch: Swatch) {
        draw(in: ctx, x: x, baseline: middle + drop, swatch)
    }
}

extension CATransaction {
    /// Changes layers at once, without the animation Core Animation gives each change.
    static func still(_ change: () -> Void) {
        begin()
        setDisableActions(true)
        change()
        commit()
    }
}
