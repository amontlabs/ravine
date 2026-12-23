import AppKit
import CoreGraphics
import CoreText

// The Containment Aperture: one computer drawn as a ring whose gate says its network mode and
// whose inside says what it has done. It has three scales, chosen by its size against
// `DesignGeometry.Aperture`'s thresholds: a glyph in a titlebar, three calm stratum bars in a
// lane of the Overview or the spine, and a chamber of particles, one per record line, in its
// popover. The drawing follows `drawAp` of `design/workbench/index.html` step for step.

/// What a computer is doing, as the aperture shows it.
enum ApertureLifecycle: Equatable, Sendable {
    case running, paused, stopped, transitional, notObserved
}

/// The computer's network mode: the width of the gate in the ring.
enum ApertureBoundaryMode: Equatable, Sendable {
    case closed, limited, open

    var word: String {
        switch self {
        case .closed: "closed"
        case .limited: "limited"
        case .open: "open"
        }
    }
}

/// The kind of record line a particle stands for. The popover's rows filter on the same kinds.
enum ApertureParticleKind: String, CaseIterable, Hashable, Sendable {
    case model, tool, file, host, report, gap, unreadable

    /// The kind's name, from `design/copy.json`.
    var title: String {
        switch self {
        case .model: DesignCopy.KindLabel.modelCall
        case .tool: DesignCopy.KindLabel.toolCall
        case .file: DesignCopy.KindLabel.fileChange
        case .host: DesignCopy.KindLabel.hostReached
        case .report: DesignCopy.KindLabel.report
        case .gap: DesignCopy.KindLabel.gap
        case .unreadable: "Unreadable"
        }
    }
}

/// One record line in the chamber. `u` and `v` place it in the chamber's unit disc, x to the
/// right and y down, from the chamber's center (`ApertureParticleItem.placement`).
struct ApertureParticleItem: Equatable, Sendable {
    let seq: UInt64?
    let kind: ApertureParticleKind
    var u: Double
    var v: Double
    /// A host the boundary refused.
    var isDenied: Bool = false
    var isReport: Bool = false
    var isGap: Bool = false
    var isUnreadable: Bool = false
    /// The line in a few words, shown when the particle is pointed at.
    var summary: String = ""

    init(
        seq: UInt64?, kind: ApertureParticleKind, u: Double, v: Double, isDenied: Bool = false,
        isReport: Bool? = nil, isGap: Bool? = nil, isUnreadable: Bool? = nil, summary: String = ""
    ) {
        self.seq = seq
        self.kind = kind
        self.u = u
        self.v = v
        self.isDenied = isDenied
        self.isReport = isReport ?? (kind == .report)
        self.isGap = isGap ?? (kind == .gap)
        self.isUnreadable = isUnreadable ?? (kind == .unreadable)
        self.summary = summary
    }

    /// A particle placed where the workbench places it: each kind in its own band of the
    /// chamber, spread by a hash of its line number so that it never moves between frames.
    init(seq: UInt64, kind: ApertureParticleKind, isDenied: Bool = false, summary: String = "") {
        let place = Self.placement(seq: seq, kind: kind, isDenied: isDenied)
        self.init(seq: seq, kind: kind, u: place.u, v: place.v, isDenied: isDenied, summary: summary)
    }

    /// The workbench's `pPos`: the band of each kind and a stable spread within it.
    static func placement(seq: UInt64, kind: ApertureParticleKind, isDenied: Bool) -> (u: Double, v: Double) {
        let n = Double(seq)
        let h = hashU(n * 7 + 13)
        let h2 = hashU(n * 13 + 5)
        switch kind {
        case .gap: return (-0.52 + h * 0.4, 0.29)
        case .unreadable: return (0.02 + h * 0.2, 0.29)
        case .model: return (-0.62 + h * 0.92, -0.5 + (h2 - 0.5) * 0.14)
        case .tool: return (-0.76 + h * 1.0, 0.02 + (h2 - 0.5) * 0.14)
        case .file: return (-0.6 + h * 1.02, 0.54 + (h2 - 0.5) * 0.1)
        case .host:
            return isDenied
                ? (0.34 + (h - 0.5) * 0.1, (h2 - 0.5) * 0.5)
                : (0.62 + (h - 0.5) * 0.08, (h2 - 0.5) * 0.62)
        case .report: return (-0.74 + h * 0.7, -0.22 + (h2 - 0.5) * 0.1)
        }
    }

    /// The workbench's `hashU`, bit for bit: JavaScript multiplies in doubles and keeps the low
    /// 32 bits of the result, and so does this.
    static func hashU(_ value: Double) -> Double {
        func toInt32(_ x: Double) -> Int64 {
            guard x.isFinite else { return 0 }
            var m = x.rounded(.towardZero).truncatingRemainder(dividingBy: 4_294_967_296)
            if m < 0 { m += 4_294_967_296 }
            if m >= 2_147_483_648 { m -= 4_294_967_296 }
            return Int64(m)
        }
        func ushr16(_ x: Int64) -> Int64 { Int64(UInt32(truncatingIfNeeded: x) >> 16) }
        var n = toInt32(value)
        n = toInt32(Double(ushr16(n) ^ n) * Double(0x45d9f3b))
        n = toInt32(Double(ushr16(n) ^ n) * Double(0x45d9f3b))
        n = ushr16(n) ^ n
        return Double(UInt32(truncatingIfNeeded: n)) / 4_294_967_296
    }
}

/// Everything the aperture draws for one computer. It holds no reference to the store, so the
/// design system can draw it from any source.
struct ApertureModel: Equatable, Sendable {
    var computerId: UInt64
    var computerName: String
    var lifecycle: ApertureLifecycle
    var boundaryMode: ApertureBoundaryMode
    /// Whether the app is connected to the computer's engine. While it is not, the state is the last one
    /// read, and nobody sees whether the change it names goes on.
    var isConnected: Bool = true
    /// Exact user-facing state word (e.g. `"stopping"`, `"restoring"`, `"dropping"`), nil falls back to `lifecycle`.
    var stateWord: String? = nil
    var modelCount: Int = 0
    var toolCount: Int = 0
    var fileCount: Int = 0
    var hostCount: Int = 0
    var refusedCount: Int = 0
    var reportCount: Int = 0
    var gapCount: Int = 0
    var unreadableCount: Int = 0
    /// Nothing happened in the idle window.
    var isIdle: Bool = false
    /// A decision waits for the owner, such as a link to open.
    var isWaiting: Bool = false
    /// A gap in the record within the activity window, or in the receipt.
    var hasRecentGap: Bool = false
    /// The aperture of a receipt: what one span of the record holds.
    var isReceipt: Bool = false
    var receiptSpanText: String?
    /// The latest lines, oldest first.
    var particles: [ApertureParticleItem] = []
    /// Lines left out of `particles`.
    var overflowCount: Int = 0

    /// Whether its ring turns: the computer is between two states, and the app follows it.
    var turns: Bool { lifecycle == .transitional && isConnected && !isReceipt }

    /// The count of one kind, as the popover's rows show it.
    func count(of kind: ApertureParticleKind) -> Int {
        switch kind {
        case .model: modelCount
        case .tool: toolCount
        case .file: fileCount
        case .host: hostCount
        case .report: reportCount
        case .gap: gapCount
        case .unreadable: unreadableCount
        }
    }
}

/// A particle drawn in the chamber, where it was drawn, for the pointer to find.
struct ApertureParticleHit: Equatable, Sendable {
    let seq: UInt64?
    let kind: ApertureParticleKind
    /// In the aperture's own square, origin at the top left, y down.
    let point: CGPoint
    /// `seq · summary`, or `summary` for a proportional receipt slot.
    let text: String

    /// The particle nearest to `location` within `radius`, if any.
    static func nearest(to location: CGPoint, in hits: [ApertureParticleHit], radius: CGFloat = 6) -> ApertureParticleHit? {
        hits.map { ($0, hypot($0.point.x - location.x, $0.point.y - location.y)) }
            .filter { $0.1 <= radius }
            .min { $0.1 < $1.1 }?.0
    }
}

/// The level of detail an aperture of one size draws.
enum ApertureScale: Equatable, Sendable {
    /// A glyph: the ring and one dot.
    case glyph
    /// Three stratum bars.
    case strata
    /// The chamber of particles.
    case chamber

    init(size: CGFloat) {
        if size <= DesignGeometry.Aperture.smallMaxPt {
            self = .glyph
        } else if size >= DesignGeometry.Aperture.largeMinPt {
            self = .chamber
        } else {
            self = .strata
        }
    }
}

/// Draws an aperture with Core Graphics, the same in a view, a popover and a test bitmap.
enum ApertureRenderer {
    /// How long one turn of the spinner of a computer between two states takes.
    static let spinnerPeriod: Double = 1.2

    /// Draws the aperture into the square `(0, 0, size, size)` of `ctx`.
    ///
    /// - `contextIsFlipped`: true when `ctx` already runs y down, as in a flipped `NSView`.
    /// - `pulseProgress`, `flashProgress`: how far the arrival pulse and the denial flash have
    ///   run, from 0 to 1; at 1 or more nothing of them is drawn.
    /// - `spinnerAngle`: in degrees, for a computer between two states.
    ///
    /// Returns the particles drawn in the chamber, in the square's top-left coordinates.
    @discardableResult
    static func draw(
        in ctx: CGContext,
        size: CGFloat,
        model: ApertureModel,
        palette: Palette,
        isDark: Bool,
        highlightKind: ApertureParticleKind? = nil,
        highlightSeq: UInt64? = nil,
        pulseStratum: Int? = nil,
        pulseProgress: Double = 1,
        flashProgress: Double = 1,
        spinnerAngle: Double = 0,
        contextIsFlipped: Bool = false
    ) -> [ApertureParticleHit] {
        guard size > 0 else { return [] }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        if !contextIsFlipped {
            ctx.translateBy(x: 0, y: size)
            ctx.scaleBy(x: 1, y: -1)
        }
        var pen = Pen(ctx: ctx, size: size, model: model, palette: palette, isDark: isDark)
        return pen.draw(
            highlightKind: highlightKind, highlightSeq: highlightSeq, pulseStratum: pulseStratum,
            pulseProgress: pulseProgress, flashProgress: flashProgress, spinnerAngle: spinnerAngle)
    }
}

/// One drawing of one aperture, in a y-down square.
private struct Pen {
    let ctx: CGContext
    let s: CGFloat
    let model: ApertureModel
    let palette: Palette
    let isDark: Bool

    let scale: ApertureScale
    let cx: CGFloat
    let cy: CGFloat
    /// How much the strokes grow with the size.
    let km: CGFloat
    /// The ring's radius, its line width, the chamber's radius and the inner radius things are
    /// placed on.
    let ringRadius: CGFloat
    let lineWidth: CGFloat
    let chamberRadius: CGFloat
    let innerRadius: CGFloat
    /// Half the gate, in degrees.
    let halfGate: Double

    init(ctx: CGContext, size: CGFloat, model: ApertureModel, palette: Palette, isDark: Bool) {
        self.ctx = ctx
        self.s = size
        self.model = model
        self.palette = palette
        self.isDark = isDark
        scale = ApertureScale(size: size)
        cx = size / 2
        cy = size / 2
        let large = scale == .chamber
        km = large ? min(size / 44, 2) : size / 28
        ringRadius = model.isReceipt && !large ? size * 0.365 : (large ? size / 2 - 4.2 : size / 2 - 2.3 * km)
        lineWidth = large ? 2.4 : max(1.45, 1.75 * km)
        chamberRadius = ringRadius - lineWidth / 2
        innerRadius = large ? ringRadius - lineWidth / 2 - 6.5 : ringRadius - lineWidth / 2 - 2.5 * km
        let gate: Double
        switch model.boundaryMode {
        case .closed: gate = DesignGeometry.Aperture.closedGateDeg
        case .limited: gate = DesignGeometry.Aperture.limitedGateDeg
        case .open: gate = DesignGeometry.Aperture.openGateDeg
        }
        halfGate = gate / 2
    }

    private func color(_ token: Palette.Token) -> CGColor { palette.cgColor(token) }

    mutating func draw(
        highlightKind: ApertureParticleKind?, highlightSeq: UInt64?, pulseStratum: Int?,
        pulseProgress: Double, flashProgress: Double, spinnerAngle: Double
    ) -> [ApertureParticleHit] {
        let state = model.lifecycle
        let receipt = model.isReceipt
        let ringColor: CGColor =
            state == .stopped || state == .transitional ? color(.mutedRing) : state == .paused ? color(.ink2) : color(.ink)

        // The chamber and the glass sheen on its top.
        ctx.setFillColor(color(.e0))
        ctx.fillEllipse(in: CGRect(x: cx - chamberRadius, y: cy - chamberRadius, width: 2 * chamberRadius, height: 2 * chamberRadius))
        if state != .stopped {
            ctx.setStrokeColor(Swatch.white.opacity(isDark ? 0.08 : 0.95).cgColor)
            ctx.setLineWidth(max(0.6, 0.55 * km))
            arc(214, 326, chamberRadius - max(0.8, 0.8 * km))
        }

        // The ring: whole when closed, cut by the gate otherwise, in dashes when not observed,
        // and with an amber arc where a recent gap is.
        ctx.setLineCap(.butt)
        ctx.setLineWidth(lineWidth)
        ctx.setStrokeColor(ringColor)
        let gapArc = scale == .chamber && model.hasRecentGap
        if state == .notObserved {
            let segments = 20
            let seg = 360.0 / Double(segments)
            for i in stride(from: 0, to: segments, by: 2) {
                arc(Double(i) * seg, Double(i) * seg + seg * 0.85, ringRadius)
            }
        } else if gapArc {
            let a = DesignGeometry.Aperture.gapArcStartDeg
            let b = DesignGeometry.Aperture.gapArcEndDeg
            if halfGate > 0 {
                arc(halfGate, a, ringRadius)
                arc(b, 360 - halfGate, ringRadius)
            } else {
                arc(0, a, ringRadius)
                arc(b, 360, ringRadius)
            }
            ctx.setStrokeColor(color(.amber))
            arc(a, b, ringRadius + 0.85 * km)
        } else if halfGate > 0 {
            arc(halfGate, 360 - halfGate, ringRadius)
        } else {
            arc(0, 360, ringRadius)
        }
        ctx.setLineWidth(lineWidth)
        if model.boundaryMode == .limited {
            jamb(-halfGate, ringColor)
            jamb(halfGate, ringColor)
        }

        if state == .transitional {
            ctx.setStrokeColor(color(.ink))
            ctx.setLineWidth(lineWidth)
            let a0 = spinnerAngle - 90
            arc(a0, a0 + 44, ringRadius)
            return []
        }

        let boost = pulseStratum != nil && pulseProgress < 1 ? max(0, min(1, 1 - pulseProgress)) : 0
        switch scale {
        case .glyph:
            drawGlyph(boost: boost)
            return []
        case .strata:
            drawStrata(boost: boost, pulseStratum: pulseStratum)
            return []
        case .chamber:
            return drawChamber(
                highlightKind: highlightKind, highlightSeq: highlightSeq, flashProgress: flashProgress, receipt: receipt)
        }
    }

    // MARK: Scales

    /// A titlebar or switcher glyph: nothing when stopped, two bars when paused, a hollow ring
    /// when idle and a dot otherwise.
    private func drawGlyph(boost: Double) {
        switch model.lifecycle {
        case .stopped: return
        case .paused:
            ctx.setFillColor(color(.ink2))
            let bw: CGFloat = 1.6, bh = max(4.4, innerRadius * 0.95), gap: CGFloat = 1.8
            ctx.fill(CGRect(x: cx - gap / 2 - bw, y: cy - bh / 2, width: bw, height: bh))
            ctx.fill(CGRect(x: cx + gap / 2, y: cy - bh / 2, width: bw, height: bh))
        default:
            if model.isIdle && !model.isReceipt {
                ctx.setStrokeColor(palette.swatch(.ink2).opacity(0.8).cgColor)
                ctx.setLineWidth(1.2)
                ctx.strokeEllipse(in: CGRect(x: cx - 2.3, y: cy - 2.3, width: 4.6, height: 4.6))
            } else {
                let r = 2.4 + CGFloat(boost) * 0.7
                ctx.setFillColor(palette.swatch(.ink).opacity(0.95).cgColor)
                ctx.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
            }
        }
    }

    /// A lane of the Overview or the spine: three calm bars for models, tools and files, with
    /// no red or amber inside; dim tracks when idle, two bars when paused, an empty ring when
    /// stopped, and Clay brackets around a receipt.
    private func drawStrata(boost: Double, pulseStratum: Int?) {
        let receipt = model.isReceipt
        if model.lifecycle == .stopped && !receipt { return }
        if model.lifecycle == .paused && !receipt {
            ctx.setFillColor(color(.ink2))
            let bw = max(1.8, 2.0 * km), bh = innerRadius * 0.9, gap = max(2.0, 2.3 * km)
            roundRect(CGRect(x: cx - gap / 2 - bw, y: cy - bh / 2, width: bw, height: bh), radius: bw / 2)
            roundRect(CGRect(x: cx + gap / 2, y: cy - bh / 2, width: bw, height: bh), radius: bw / 2)
            return
        }
        let values = [model.modelCount, model.toolCount, model.fileCount]
        let peak = Double(max(1, values.max() ?? 1))
        let offsets = DesignGeometry.Aperture.stratumBarOffsets
        let maxWidth = innerRadius * 1.24
        let x0 = cx - maxWidth / 2
        let barHeight = max(2.0, 2.2 * km)
        let stratumBoost = receipt ? 0 : boost
        for (index, value) in values.enumerated() where index < offsets.count {
            let y = cy + offsets[index] * innerRadius - barHeight / 2
            ctx.setFillColor(palette.swatch(.ink3).opacity(model.isIdle ? 0.26 : 0.2).cgColor)
            roundRect(CGRect(x: x0, y: y, width: maxWidth, height: barHeight), radius: barHeight / 2)
            guard !model.isIdle, value > 0 else { continue }
            let ratio = max(0.18, pow(Double(value) / peak, 0.65))
            let b = pulseStratum == index ? stratumBoost : 0
            let width = max(3.2, maxWidth * CGFloat(min(1, ratio + b * 0.18)))
            let alpha = min(1, (0.94 - Double(index) * 0.08) + b * 0.15)
            ctx.setFillColor(palette.swatch(.ink).opacity(alpha).cgColor)
            roundRect(CGRect(x: x0, y: y, width: width, height: barHeight), radius: barHeight / 2)
        }
        if receipt { brackets() }
    }

    /// The popover's chamber: `M T F` reticles, one particle per line, carmine refused hosts and
    /// the flash on the gate's jambs, the amber latch of a waiting decision, and Clay rings on
    /// what is pointed at.
    private func drawChamber(
        highlightKind: ApertureParticleKind?, highlightSeq: UInt64?, flashProgress: Double, receipt: Bool
    ) -> [ApertureParticleHit] {
        let edge = halfGate > 0 ? halfGate : 16
        let flash = !receipt && flashProgress < 1 ? Motion.eased(max(0, min(1, 1 - flashProgress))) : 0
        if flash > 0 {
            ctx.saveGState()
            ctx.setAlpha(flash)
            jamb(-edge, color(.carmine))
            jamb(edge, color(.carmine))
            ctx.setStrokeColor(color(.carmine))
            arc(edge, edge + 18, ringRadius)
            arc(-edge - 18, -edge, ringRadius)
            ctx.restoreGState()
        }
        let waiting = !receipt && model.isWaiting
        if waiting {
            ctx.setStrokeColor(color(.amber))
            ctx.setLineWidth(lineWidth)
            arc(-edge, edge, ringRadius)
        }

        if model.lifecycle == .stopped && !receipt {
            text(
                DesignCopy.StateWord.stopped.lowercased(), at: CGPoint(x: cx, y: cy),
                font: RavineFonts.nsFont(size: DesignTokens.FontSize.micro, weight: .medium),
                color: color(.ink3), baseline: .middle)
            return []
        }
        if model.lifecycle == .paused && !receipt {
            ctx.setFillColor(color(.ink2))
            roundRect(CGRect(x: cx - 8, y: cy - 11, width: 5, height: 22), radius: 2.5)
            roundRect(CGRect(x: cx + 3, y: cy - 11, width: 5, height: 22), radius: 2.5)
            return []
        }

        // The reticles of the three strata, along the chamber's left wall.
        let reticles: [(String, CGFloat)] = [
            (DesignCopy.strata[0], DesignGeometry.Aperture.reticleModelOffset),
            (DesignCopy.strata[1], DesignGeometry.Aperture.reticleToolOffset),
            (DesignCopy.strata[2], DesignGeometry.Aperture.reticleFileOffset),
        ]
        let reticleFont = RavineFonts.monoNSFont(size: 8.5, weight: .semibold)
        for (word, offset) in reticles {
            let y = cy + offset * innerRadius
            let reach = chamberRadius - 2
            let half = sqrt(max(0, reach * reach - (offset * innerRadius) * (offset * innerRadius)))
            text(
                String(word.prefix(1)), at: CGPoint(x: cx - half + 5, y: y), font: reticleFont,
                color: palette.swatch(.ink2).opacity(0.85).cgColor, baseline: .middle, align: .left)
        }

        var hits: [ApertureParticleHit] = []
        let ordinary = model.particles.filter { !$0.isDenied }
        let refused = model.particles.filter(\.isDenied)
        let count = ordinary.count
        for (index, particle) in ordinary.enumerated() {
            // Older lines fade: the newest is whole, the oldest a little under half.
            let age = count - 1 - index
            var opacity = 1 - 0.55 * Double(age) / Double(max(1, count - 1))
            if receipt { opacity = 0.85 }
            if model.lifecycle == .notObserved { opacity = 0.35 }
            mark(particle, opacity: opacity, highlightKind: highlightKind, highlightSeq: highlightSeq, hits: &hits)
        }
        for particle in refused {
            mark(particle, opacity: 0.95, highlightKind: highlightKind, highlightSeq: highlightSeq, hits: &hits)
        }

        if model.overflowCount > 0 {
            text(
                "+\(model.overflowCount)", at: CGPoint(x: cx, y: cy + innerRadius * 0.96 + 3),
                font: RavineFonts.monoNSFont(size: 8.5, weight: .medium),
                color: palette.swatch(.ink3).opacity(0.82).cgColor, baseline: .alphabetic)
        }
        if waiting {
            ctx.setFillColor(color(.amber))
            roundRect(CGRect(x: cx + innerRadius * 0.84, y: cy - 5, width: 2.8, height: 10), radius: 1.4)
        }
        if receipt { brackets() }
        return hits
    }

    // MARK: Pieces

    private func mark(
        _ particle: ApertureParticleItem, opacity: Double, highlightKind: ApertureParticleKind?,
        highlightSeq: UInt64?, hits: inout [ApertureParticleHit]
    ) {
        let selected = highlightSeq != nil && particle.seq == highlightSeq
        var alpha = particle.isDenied ? max(0.95, opacity) : opacity
        if let highlightKind, particle.kind != highlightKind { alpha *= 0.18 }
        if highlightSeq != nil && !selected { alpha *= 0.18 }
        if selected { alpha = 1 }

        let point = CGPoint(x: cx + CGFloat(particle.u) * innerRadius, y: cy + CGFloat(particle.v) * innerRadius)
        let swatch = particle.isDenied ? palette.swatch(.carmine) : particle.isGap ? palette.swatch(.amber) : palette.swatch(.ink)
        let ink = swatch.opacity(alpha).cgColor
        let radius: CGFloat = 2.6
        if particle.isGap {
            ctx.setFillColor(ink)
            ctx.fill(CGRect(x: point.x - 4, y: point.y - 1.2, width: 8, height: 2.4))
        } else if particle.isUnreadable {
            ctx.setStrokeColor(ink)
            ctx.setLineWidth(1.3)
            let h = radius + 0.4
            ctx.stroke(CGRect(x: point.x - h, y: point.y - h, width: 2 * h, height: 2 * h))
        } else if particle.isReport {
            ctx.setStrokeColor(ink)
            ctx.setLineWidth(1.3)
            let r = radius + 0.4
            ctx.strokeEllipse(in: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r))
        } else {
            let r = particle.isDenied ? radius + 0.6 : radius
            ctx.setFillColor(ink)
            ctx.fillEllipse(in: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r))
        }
        if selected || (highlightKind != nil && particle.kind == highlightKind) {
            ctx.setStrokeColor(palette.swatch(.clay).opacity(0.95).cgColor)
            ctx.setLineWidth(1.2)
            let r = radius + 3.1
            ctx.strokeEllipse(in: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r))
        }
        let summary = particle.summary.isEmpty ? particle.kind.title : particle.summary
        let text = particle.seq.map { "\($0) · \(summary)" } ?? summary
        hits.append(ApertureParticleHit(seq: particle.seq, kind: particle.kind, point: point, text: text))
    }

    /// An arc of the ring from `a0` to `a1` degrees, clockwise on screen from three o'clock.
    private func arc(_ a0: Double, _ a1: Double, _ radius: CGFloat) {
        ctx.beginPath()
        ctx.addArc(
            center: CGPoint(x: cx, y: cy), radius: radius,
            startAngle: CGFloat(a0 * .pi / 180), endAngle: CGFloat(a1 * .pi / 180), clockwise: false)
        ctx.strokePath()
    }

    /// A short radial stroke across the ring at `angle` degrees: a jamb of the gate.
    private func jamb(_ angle: Double, _ stroke: CGColor) {
        let r = CGFloat(angle * .pi / 180)
        let r0 = ringRadius - 2.0 * km, r1 = ringRadius + 1.6 * km
        ctx.setStrokeColor(stroke)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: cx + cos(r) * r0, y: cy + sin(r) * r0))
        ctx.addLine(to: CGPoint(x: cx + cos(r) * r1, y: cy + sin(r) * r1))
        ctx.strokePath()
    }

    private func roundRect(_ rect: CGRect, radius: CGFloat) {
        let r = min(radius, rect.width / 2, rect.height / 2)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.fillPath()
    }

    /// The Clay corners of a receipt.
    private func brackets() {
        ctx.setStrokeColor(color(.clay))
        ctx.setLineWidth(1.1)
        let length = max(4, s * 0.14), o: CGFloat = 0.55
        ctx.beginPath()
        ctx.addLines(between: [CGPoint(x: o, y: o + length), CGPoint(x: o, y: o), CGPoint(x: o + length, y: o)])
        ctx.addLines(between: [CGPoint(x: s - o - length, y: o), CGPoint(x: s - o, y: o), CGPoint(x: s - o, y: o + length)])
        ctx.addLines(between: [CGPoint(x: s - o, y: s - o - length), CGPoint(x: s - o, y: s - o), CGPoint(x: s - o - length, y: s - o)])
        ctx.addLines(between: [CGPoint(x: o + length, y: s - o), CGPoint(x: o, y: s - o), CGPoint(x: o, y: s - o - length)])
        ctx.strokePath()
    }

    private enum Baseline { case middle, alphabetic }
    private enum Align { case center, left }

    /// One line of text in the y-down square.
    private func text(
        _ string: String, at point: CGPoint, font: NSFont, color: CGColor, baseline: Baseline, align: Align = .center
    ) {
        let attributed = NSAttributedString(
            string: string,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font,
                         NSAttributedString.Key(kCTForegroundColorAttributeName as String): color])
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let x = align == .center ? point.x - width / 2 : point.x
        let y = baseline == .middle ? point.y + (ascent - descent) / 2 : point.y
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
