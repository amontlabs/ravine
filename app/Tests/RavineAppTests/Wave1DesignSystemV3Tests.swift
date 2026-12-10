import AppKit
import CoreGraphics
import CoreText
import RavineClient
import SwiftUI
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The design system of Optical Hardware v3: the bundled typefaces, the palette read from
// `design/tokens.json`, rails that tile across 28pt rows and say a failed verification without
// losing their kind, the aperture at its three scales, and the brand mark of
// `design/geometry.json`.

// ---------------------------------------------------------------------------------------------
// Fonts
// ---------------------------------------------------------------------------------------------

struct RavineFontsTests {
    @Test func theBundledPlexFacesRegister() {
        #expect(RavineFonts.registerIfNeeded())
        #expect(RavineFonts.registerIfNeeded(), "a second call reads the same result")
        for name in ["IBMPlexSans-Regular", "IBMPlexSans-Medium", "IBMPlexSans-SemiBold", "IBMPlexMono-Regular", "IBMPlexMono-Medium"] {
            #expect(NSFont(name: name, size: 12) != nil, "\(name) is not registered")
        }
    }

    @Test func appFontsArePlexAtTheNearestWeight() {
        #expect(NSFont.ravine(.body).fontName == "IBMPlexSans-Regular")
        #expect(NSFont.ravine(.body, weight: .medium).fontName == "IBMPlexSans-Medium")
        #expect(NSFont.ravine(.body, weight: .semibold).fontName == "IBMPlexSans-SemiBold")
        #expect(NSFont.ravineMono(.body).fontName == "IBMPlexMono-Regular")
        #expect(NSFont.ravineMono(.body, weight: .medium).fontName == "IBMPlexMono-Medium")
        // Plex Mono is bundled in two weights: a heavier one falls to the nearest.
        #expect(NSFont.ravineMono(.body, weight: .bold).fontName == "IBMPlexMono-Medium")
        #expect(NSFont.ravineMono(.body).pointSize == DesignTokens.FontSize.body - 1)
        #expect(NSFont.ravine(.caption).pointSize == DesignTokens.FontSize.caption)
    }

    /// Plex is bundled without an italic, so a report's text leans by a shear instead: its
    /// glyphs still slant, and the upright face is left as it was.
    @Test func italicTextLeansWithoutAnItalicFace() {
        for font in [NSFont.ravine(.body, italic: true), NSFont.ravineMono(.body, italic: true)] {
            #expect(font.fontName.hasPrefix("IBMPlex"))
            #expect(CTFontGetMatrix(font as CTFont).c == RavineFonts.obliqueness, "\(font.fontName) leans")
            #expect(font.pointSize == NSFont.ravine(.body).pointSize || font.pointSize == NSFont.ravineMono(.body).pointSize)
        }
        #expect(CTFontGetMatrix(NSFont.ravine(.body) as CTFont).c == 0)
        // The system font has an italic face, and that face is used rather than a shear.
        let system = RavineFonts.slanted(.systemFont(ofSize: 13))
        #expect(system.fontDescriptor.symbolicTraits.contains(.italic))
    }

    @Test func registeringFromManyThreadsAtOnceIsOneRegistration() async {
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<16 { group.addTask { RavineFonts.registerIfNeeded() } }
            for await registered in group { #expect(registered) }
        }
        #expect(Set(RavineFonts.registeredNames).count == RavineFonts.registeredNames.count)
    }
}

// ---------------------------------------------------------------------------------------------
// Palette
// ---------------------------------------------------------------------------------------------

struct PaletteV3Tests {
    static func luminance(_ s: Swatch) -> Double {
        let l = [s.red, s.green, s.blue].map { $0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
    }

    static func contrast(_ a: Swatch, _ b: Swatch) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    @Test func darkAndLightComeFromTheDesignTokens() {
        let dark = Palette(scheme: .dark)
        let light = Palette(scheme: .light)
        let pairs: [(Palette.Token, Swatch, Swatch)] = [
            (.e0, DesignTokens.Dark.e0, DesignTokens.Light.e0),
            (.e1, DesignTokens.Dark.e1, DesignTokens.Light.e1),
            (.e2, DesignTokens.Dark.e2, DesignTokens.Light.e2),
            (.e3, DesignTokens.Dark.e3, DesignTokens.Light.e3),
            (.e4, DesignTokens.Dark.e4, DesignTokens.Light.e4),
            (.ink, DesignTokens.Dark.ink, DesignTokens.Light.ink),
            (.ink2, DesignTokens.Dark.ink2, DesignTokens.Light.ink2),
            (.ink3, DesignTokens.Dark.ink3, DesignTokens.Light.ink3),
            (.line, DesignTokens.Dark.line, DesignTokens.Light.line),
            (.line2, DesignTokens.Dark.line2, DesignTokens.Light.line2),
            (.clay, DesignTokens.Dark.clay, DesignTokens.Light.clay),
            (.clayWash, DesignTokens.Dark.clayWash, DesignTokens.Light.clayWash),
            (.amber, DesignTokens.Dark.amber, DesignTokens.Light.amber),
            (.amberWash, DesignTokens.Dark.amberWash, DesignTokens.Light.amberWash),
            (.carmine, DesignTokens.Dark.bad, DesignTokens.Light.bad),
            (.crimson, DesignTokens.Dark.bad, DesignTokens.Light.bad),
            (.carmineWash, DesignTokens.Dark.carmineWash, DesignTokens.Light.carmineWash),
            (.dangerBg, DesignTokens.Dark.dangerBg, DesignTokens.Light.dangerBg),
            (.emerald, DesignTokens.Dark.emerald, DesignTokens.Light.emerald),
            (.mutedRing, DesignTokens.Dark.mutedRing, DesignTokens.Light.mutedRing),
            (.inv, DesignTokens.Dark.inv, DesignTokens.Light.inv),
            (.invInk, DesignTokens.Dark.invInk, DesignTokens.Light.invInk),
        ]
        for (token, darkSwatch, lightSwatch) in pairs {
            #expect(dark.swatch(token) == darkSwatch, "dark \(token)")
            #expect(light.swatch(token) == lightSwatch, "light \(token)")
        }
        #expect(DesignTokens.Dark.amber.hex == 0xE5A835 && DesignTokens.Light.amber.hex == 0x8F5E00)
    }

    @Test func theOlderSurfaceNamesAreTheirElevations() {
        for scheme in [ColorScheme.dark, .light] {
            let p = Palette(scheme: scheme)
            #expect(p.swatch(.canvas) == p.swatch(.e1))
            #expect(p.swatch(.plane) == p.swatch(.e0))
            #expect(p.swatch(.elevated) == p.swatch(.e2))
            #expect(p.swatch(.lineStrong) == p.swatch(.line2))
            #expect(p.nsColor(.e3) == p.swatch(.e3).nsColor)
            #expect(p.cgColor(.clay) == p.swatch(.clay).cgColor)
        }
    }

    @Test func textReachesItsContrastTargets() {
        for scheme in [ColorScheme.dark, .light] {
            let p = Palette(scheme: scheme)
            for surface in [Palette.Token.e1, .e2, .e3] {
                #expect(Self.contrast(p.swatch(.ink), p.swatch(surface)) >= 7, "\(scheme) ink on \(surface)")
                #expect(Self.contrast(p.swatch(.ink2), p.swatch(surface)) >= 4.5, "\(scheme) ink2 on \(surface)")
            }
            for surface in [Palette.Token.e1, .e2] {
                #expect(Self.contrast(p.swatch(.ink3), p.swatch(surface)) >= 4.5, "\(scheme) ink3 on \(surface)")
            }
            #expect(Self.contrast(p.swatch(.invInk), p.swatch(.inv)) >= 7)
            #expect(Self.contrast(p.swatch(.amber), p.swatch(.e1)) >= 4.5, "\(scheme) amber text")
            #expect(Self.contrast(p.swatch(.carmine), p.swatch(.e1)) >= 4.5, "\(scheme) carmine text")
            #expect(Self.contrast(p.swatch(.clay), p.swatch(.e1)) >= 3, "\(scheme) clay mark")
            #expect(Self.contrast(Swatch.white, p.swatch(.dangerBg)) >= 4.5, "\(scheme) text on danger")
        }
    }

    @Test func increaseContrastStrengthensLinesAndInk() {
        for scheme in [ColorScheme.dark, .light] {
            let plain = Palette(scheme: scheme)
            let strong = Palette(scheme: scheme, highContrast: true)
            #expect(strong.swatch(.line).alpha > plain.swatch(.line).alpha)
            #expect(strong.swatch(.line2).alpha > plain.swatch(.line2).alpha)
            #expect(strong.swatch(.ink3) == plain.swatch(.ink2))
            for surface in [Palette.Token.e0, .e1, .e2, .e3] {
                #expect(Self.contrast(strong.swatch(.ink2), strong.swatch(surface)) >= 7, "\(scheme) ink2 on \(surface)")
            }
        }
    }

    @Test func machinedEdgesComeFromTheTokens() {
        let dark = Palette(scheme: .dark)
        let light = Palette(scheme: .light)
        #expect(dark.shadow(.spec) == DesignTokens.DarkShadow.spec)
        #expect(light.shadow(.recess) == DesignTokens.LightShadow.recess)
        #expect(dark.shadow(.spec).allSatisfy { $0.inset && $0.y == 1 && $0.blur == 0 })
        #expect(dark.shadow(.lip).allSatisfy { !$0.inset && $0.spread == 1 })
        // The recess hairline is the scheme's `line`, as `var(--line)` in the tokens says.
        #expect(dark.shadow(.recess).last?.color == DesignTokens.Dark.line)
        for edge in MachinedEdge.allCases {
            #expect(!dark.shadow(edge).isEmpty && !light.shadow(edge).isEmpty)
        }
    }

    @Test func layoutAndMotionComeFromTheTokens() {
        #expect(Metrics.rowHeight == DesignTokens.Layout.rowHeight)
        #expect(Metrics.rowHeight == 28)
        #expect(Metrics.titlebarHeight == 40)
        #expect(Metrics.spineHeight == 58)
        #expect(Metrics.dockWidth == 360)
        #expect(Metrics.inspectorWidth == 340)
        #expect(Metrics.narrowBreakpoint == 1120)
        #expect(Metrics.extraNarrowBreakpoint == 1024)
        #expect(Metrics.narrowDockBreakpoint == 1360)
        #expect(Metrics.spineNowWidth == 56)
        #expect(Metrics.overviewLaneHeight == 48)
        #expect(Metrics.hoverDuration == 0.12 && Metrics.selectDuration == 0.18 && Metrics.dockDuration == 0.24)
        #expect(Metrics.Radius.control == DesignTokens.Radius.control)
        #expect(Metrics.TextSize.micro.rawValue == 10.5)
        #expect(Motion.eased(0) == 0)
        #expect(Motion.eased(1) == 1)
        // The curve starts fast: a fifth of the time covers more than half the way.
        #expect(Motion.eased(0.2) > 0.5)
    }
}

// ---------------------------------------------------------------------------------------------
// Rails
// ---------------------------------------------------------------------------------------------

struct EpistemicRailV3Tests {
    static let row = DesignTokens.Layout.rowHeight

    /// The dots of a report run on across 28pt rows at one pitch, with no seam where a row
    /// ends and the next starts.
    @Test func reportDotsTileAcrossRowsWithoutASeam() {
        let pitch = EpistemicRailGeometry.dotPitch
        var tops: [CGFloat] = []
        var covered: CGFloat = 0
        for index in 0..<7 {
            let minY = CGFloat(index) * Self.row
            let rects = EpistemicRailGeometry.dotRects(height: Self.row, phase: minY)
            for rect in rects {
                #expect(rect.minY >= 0 && rect.maxY <= Self.row)
                covered += rect.height
                // A dot cut by the top of the row is the end of the one the row above began.
                if rect.minY > 0 || rect.height == EpistemicRailGeometry.dotSize { tops.append(minY + rect.minY) }
            }
        }
        #expect(tops.count > 20)
        for (a, b) in zip(tops, tops.dropFirst()) {
            #expect(abs((b - a) - pitch) < 0.001, "dots at \(a) and \(b)")
        }
        // Seven rows hold the same ink as one tall rail of their height.
        let tall = EpistemicRailGeometry.dotRects(height: 7 * Self.row, phase: 0).reduce(0) { $0 + $1.height }
        #expect(abs(covered - tall) < 0.001)
    }

    @Test func aDotCutByARowEdgeGoesOnInTheNextRow() throws {
        // 28 is not a multiple of 6: the second row begins 4pt into a pitch.
        let first = EpistemicRailGeometry.dotRects(height: Self.row, phase: 0)
        let second = EpistemicRailGeometry.dotRects(height: Self.row, phase: Self.row)
        #expect(first != second)
        let lastOfFirst = try #require(first.last)
        let firstOfSecond = try #require(second.first)
        let gap = (Self.row + firstOfSecond.minY) - lastOfFirst.maxY
        #expect(gap <= EpistemicRailGeometry.dotPitch - EpistemicRailGeometry.dotSize + 0.001)
    }

    @Test func thePhaseOverloadKeepsEveryOtherKindAsItWas() {
        for kind in [EpistemicKind.fact, .opinion, .gap, .unreadable] {
            for phase in [0, 4, 28, 56] as [CGFloat] {
                #expect(
                    EpistemicRailGeometry.shapes(kind, height: Self.row, phase: phase)
                        == EpistemicRailGeometry.shapes(kind, height: Self.row))
            }
        }
    }

    /// No pair of a kind and a failed verification looks like another: the kind's shape stays,
    /// and the broken-chain mark is added on top.
    @Test(arguments: [12, 18, 24, 28, 48] as [CGFloat])
    func everyKindAndTamperedPairHasItsOwnRail(height: CGFloat) {
        var drawn: [(EpistemicKind, Bool, EpistemicRailGeometry.Shapes)] = []
        for kind in EpistemicKind.allCases {
            for tampered in [false, true] {
                drawn.append((kind, tampered, EpistemicRailGeometry.shapes(kind, height: height, phase: 0, tampered: tampered)))
            }
        }
        for i in drawn.indices {
            for j in drawn.indices where i < j {
                #expect(drawn[i].2 != drawn[j].2, "\(drawn[i].0)/\(drawn[i].1) and \(drawn[j].0)/\(drawn[j].1) at \(height)pt")
            }
        }
        for kind in EpistemicKind.allCases {
            let plain = EpistemicRailGeometry.shapes(kind, height: height, phase: 0)
            let tampered = EpistemicRailGeometry.shapes(kind, height: height, phase: 0, tampered: true)
            #expect(tampered.fills == plain.fills && tampered.stems == plain.stems && tampered.diamond == plain.diamond)
            #expect(tampered.brokenChain.count == 2)
            for rect in tampered.brokenChain {
                #expect(rect.minX >= 0 && rect.maxX <= EpistemicRailGeometry.width)
                #expect(rect.minY >= 0 && rect.maxY <= height)
            }
        }
    }

    @Test func aTamperedRailIsCarmineInEveryScheme() {
        for scheme in [ColorScheme.dark, .light] {
            for contrast in [false, true] {
                let p = Palette(scheme: scheme, highContrast: contrast)
                for kind in EpistemicKind.allCases {
                    #expect(p.railSwatch(kind, tampered: true) == p.swatch(.carmine))
                    #expect(p.railSwatch(kind, tampered: false) == p.railSwatch(kind))
                }
            }
        }
    }

    @Test func railMeasuresComeFromTheGeometry() {
        #expect(EpistemicRailGeometry.width == DesignGeometry.EpistemicRail.columnWidth)
        #expect(EpistemicRailGeometry.dotPitch == DesignGeometry.EpistemicRail.dotPitch)
        #expect(EpistemicRailGeometry.gapBreak == DesignGeometry.EpistemicRail.gapBreak)
    }
}

// ---------------------------------------------------------------------------------------------
// Aperture
// ---------------------------------------------------------------------------------------------

struct ApertureRendererTests {
    /// A bitmap at 2× in sRGB, cleared to transparent.
    static func bitmap(_ size: CGFloat) -> CGContext {
        let px = Int(size * 2)
        let ctx = CGContext(
            data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.scaleBy(x: 2, y: 2)
        return ctx
    }

    /// The pixels with any ink in them.
    static func inkedPixels(_ ctx: CGContext) -> Int {
        guard let data = ctx.data else { return 0 }
        let bytes = data.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * ctx.height)
        var count = 0
        for i in stride(from: 3, to: ctx.bytesPerRow * ctx.height, by: 4) where bytes[i] > 0 { count += 1 }
        return count
    }

    static func model(_ lifecycle: ApertureLifecycle = .running, receipt: Bool = false) -> ApertureModel {
        var particles: [ApertureParticleItem] = [
            ApertureParticleItem(seq: 10, kind: .model, summary: "claude call"),
            ApertureParticleItem(seq: 11, kind: .tool, summary: "bash"),
            ApertureParticleItem(seq: 12, kind: .file, summary: "src/main.rs"),
            ApertureParticleItem(seq: 13, kind: .report),
            ApertureParticleItem(seq: 14, kind: .gap),
            ApertureParticleItem(seq: 15, kind: .unreadable),
            ApertureParticleItem(seq: 16, kind: .host, summary: "api.example.com"),
        ]
        particles.append(ApertureParticleItem(seq: 17, kind: .host, isDenied: true, summary: "evil.example"))
        return ApertureModel(
            computerId: 1, computerName: "agent-1", lifecycle: lifecycle, boundaryMode: .limited,
            modelCount: 5, toolCount: 3, fileCount: 2, hostCount: 2, refusedCount: 1, reportCount: 1,
            gapCount: 1, unreadableCount: 1, isIdle: false, isWaiting: true, hasRecentGap: true,
            isReceipt: receipt, receiptSpanText: receipt ? "#2 → #4" : nil, particles: particles, overflowCount: 3)
    }

    @Test func theScaleFollowsTheThresholds() {
        #expect(ApertureScale(size: DesignGeometry.Aperture.titlebarSize) == .glyph)
        #expect(ApertureScale(size: DesignGeometry.Aperture.overviewLaneSize) == .strata)
        #expect(ApertureScale(size: DesignGeometry.Aperture.spineCapSize) == .strata)
        #expect(ApertureScale(size: DesignGeometry.Aperture.popoverSize) == .chamber)
        #expect(ApertureScale(size: DesignGeometry.Aperture.smallMaxPt) == .glyph)
        #expect(ApertureScale(size: DesignGeometry.Aperture.largeMinPt) == .chamber)
    }

    @Test(arguments: [ColorScheme.dark, .light])
    func everyScaleDrawsIntoABitmap(scheme: ColorScheme) {
        let palette = Palette(scheme: scheme)
        let sizes: [(CGFloat, Bool)] = [
            (DesignGeometry.Aperture.titlebarSize, false),
            (DesignGeometry.Aperture.overviewLaneSize, false),
            (DesignGeometry.Aperture.spineCapSize, true),
            (DesignGeometry.Aperture.popoverSize, false),
        ]
        for (size, receipt) in sizes {
            let ctx = Self.bitmap(size)
            let hits = ApertureRenderer.draw(
                in: ctx, size: size, model: Self.model(receipt: receipt), palette: palette, isDark: palette.isDark)
            #expect(Self.inkedPixels(ctx) > Int(size), "\(scheme) \(size)pt drew nothing")
            if size >= DesignGeometry.Aperture.largeMinPt {
                #expect(hits.count == Self.model().particles.count)
                for hit in hits {
                    #expect(hit.point.x > 0 && hit.point.x < size && hit.point.y > 0 && hit.point.y < size)
                }
                #expect(hits.contains { $0.seq == 17 && $0.text.hasPrefix("17 · evil.example") })
            } else {
                #expect(hits.isEmpty)
            }
        }
    }

    @Test func aHitFindsTheParticleUnderThePointer() {
        let size = DesignGeometry.Aperture.popoverSize
        let hits = ApertureRenderer.draw(
            in: Self.bitmap(size), size: size, model: Self.model(), palette: Palette(scheme: .dark), isDark: true)
        for hit in hits {
            let near = ApertureParticleHit.nearest(to: CGPoint(x: hit.point.x + 1, y: hit.point.y - 1), in: hits)
            #expect(near != nil)
        }
        #expect(ApertureParticleHit.nearest(to: CGPoint(x: -50, y: -50), in: hits) == nil)
    }

    /// The renderer's y-down hits land where the ink is: a flipped bitmap and a plain one put
    /// the particle at the same place on screen.
    @Test func hitsAreInTopLeftCoordinates() throws {
        let size = DesignGeometry.Aperture.popoverSize
        var model = Self.model()
        model.particles = [ApertureParticleItem(seq: 1, kind: .model, u: 0, v: -0.5)]
        model.isWaiting = false
        model.hasRecentGap = false
        model.overflowCount = 0
        let hits = ApertureRenderer.draw(
            in: Self.bitmap(size), size: size, model: model, palette: Palette(scheme: .dark), isDark: true)
        let hit = try #require(hits.first)
        #expect(hit.point.y < size / 2, "a particle at v = -0.5 is in the top half")
    }

    @Test func stoppedPausedAndTransitionalAreDrawnAtEveryScale() {
        let palette = Palette(scheme: .light)
        for lifecycle in [ApertureLifecycle.paused, .stopped, .transitional, .notObserved] {
            for size in [DesignGeometry.Aperture.titlebarSize, DesignGeometry.Aperture.overviewLaneSize, DesignGeometry.Aperture.popoverSize] {
                let ctx = Self.bitmap(size)
                let hits = ApertureRenderer.draw(
                    in: ctx, size: size, model: Self.model(lifecycle), palette: palette, isDark: false, spinnerAngle: 90)
                #expect(Self.inkedPixels(ctx) > 0, "\(lifecycle) at \(size)pt")
                if lifecycle != .notObserved { #expect(hits.isEmpty, "\(lifecycle) at \(size)pt shows no particles") }
            }
        }
    }

    @Test func pulseAndFlashChangeTheFrameAndEndWithoutTrace() {
        let size = DesignGeometry.Aperture.popoverSize
        let palette = Palette(scheme: .dark)
        func image(pulse: Double, flash: Double, at size: CGFloat) -> Data {
            let ctx = Self.bitmap(size)
            ApertureRenderer.draw(
                in: ctx, size: size, model: Self.model(), palette: palette, isDark: true,
                pulseStratum: 0, pulseProgress: pulse, flashProgress: flash)
            return Data(bytes: ctx.data!, count: ctx.bytesPerRow * ctx.height)
        }
        #expect(image(pulse: 1, flash: 0.1, at: size) != image(pulse: 1, flash: 1, at: size))
        #expect(image(pulse: 1, flash: 1, at: size) == image(pulse: 1, flash: 2, at: size))
        let lane = DesignGeometry.Aperture.overviewLaneSize
        #expect(image(pulse: 0.1, flash: 1, at: lane) != image(pulse: 1, flash: 1, at: lane))
    }

    /// The placement of a particle is the workbench's, bit for bit.
    @Test func particlePlacementMatchesTheWorkbenchHash() {
        // Values of `hashU` printed by the workbench's JavaScript, under Node.
        let printed: [(Double, Double)] = [
            (20, 0.5519474325701594), (34, 0.03645074088126421), (1013, 0.1383937255013734),
            (864_205, 0.9963631371501833), (12_839_506_178, 0.4557225643657148),
        ]
        for (input, value) in printed {
            #expect(ApertureParticleItem.hashU(input) == value, "hashU(\(input))")
        }
        #expect(ApertureParticleItem.hashU(0) == 0)
        let spread = Set((1...200).map { ApertureParticleItem.hashU(Double($0)) })
        #expect(spread.count == 200)
        let place = ApertureParticleItem.placement(seq: 3, kind: .file, isDenied: false)
        #expect(place.v > 0.48 && place.v < 0.6)
    }

    @Test func anIdleViewRunsNoDisplayLink() async {
        await MainActor.run {
            let view = ApertureNSView(size: DesignGeometry.Aperture.overviewLaneSize)
            view.apply(model: Self.model(), pulseToken: 0, pulseStratum: nil, denialToken: 0, isNew: true)
            #expect(!view.isAnimating)
            // A new token off screen starts nothing: no window, no frames.
            view.apply(model: Self.model(), pulseToken: 1, pulseStratum: 0, denialToken: 1, isNew: false)
            #expect(!view.isAnimating)
            view.apply(model: Self.model(.transitional), pulseToken: 1, pulseStratum: 0, denialToken: 1, isNew: false)
            #expect(!view.isAnimating)
            #expect(view.animatedFrameCount == 0)
            view.tearDown()
        }
    }

    @Test func theSpokenTextSaysStateRefusalsAndGaps() {
        let text = ApertureNSView.spokenText(Self.model())
        #expect(text.hasPrefix("agent-1, \(DesignCopy.StateWord.running)"))
        #expect(text.contains("1 refused"))
    }
}

// ---------------------------------------------------------------------------------------------
// Brand mark
// ---------------------------------------------------------------------------------------------

struct BrandMarkV3Tests {
    @Test func theMarkIsThePathOfTheGeometry() {
        let rect = CGRect(x: 0, y: 0, width: DesignGeometry.BrandMark.viewBox, height: DesignGeometry.BrandMark.viewBox)
        let hood = RavineLogoGeometry.outerPath(in: rect)
        let core = RavineLogoGeometry.innerPath(in: rect)
        #expect(!hood.isEmpty && !core.isEmpty)
        // In its own view box the mark has the bounds of `design/geometry.json`'s paths.
        #expect(abs(hood.boundingBoxOfPath.minX - 11.2) < 0.01)
        #expect(abs(hood.boundingBoxOfPath.maxX - 52.4) < 0.01)
        #expect(abs(hood.boundingBoxOfPath.minY - 10.4) < 0.01)
        #expect(abs(hood.boundingBoxOfPath.maxY - 53.6) < 0.01)
        #expect(abs(core.boundingBoxOfPath.minX - 30) < 0.01)
        #expect(abs(core.boundingBoxOfPath.minY - 29.2) < 0.01)
        #expect(abs(core.boundingBoxOfPath.maxY - 53.6) < 0.01)
        // The core sits inside the hood's bounds and the two do not cross.
        #expect(hood.boundingBoxOfPath.contains(core.boundingBoxOfPath))
        #expect(!hood.contains(CGPoint(x: core.boundingBoxOfPath.midX, y: core.boundingBoxOfPath.midY)))
    }

    @Test func theMarkScalesIntoAnyRect() {
        let rect = CGRect(x: 10, y: 20, width: 32, height: 48)
        let hood = RavineLogoGeometry.outerPath(in: rect).boundingBoxOfPath
        let scale = 32 / DesignGeometry.BrandMark.viewBox
        #expect(abs(hood.minX - (10 + 11.2 * scale)) < 0.01)
        #expect(abs(hood.minY - (20 + 8 + 10.4 * scale)) < 0.01)
    }

    @Test func theParserReadsRelativeAndAbsoluteCommands() {
        let absolute = SVGPathParser.path("M0 0H10V10H0Z")
        let relative = SVGPathParser.path("m0 0h10v10h-10z")
        #expect(absolute.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 10, height: 10))
        #expect(relative.boundingBoxOfPath == absolute.boundingBoxOfPath)
        let curve = SVGPathParser.path("M0 0C0 10 10 10 10 0")
        #expect(curve.boundingBoxOfPath.maxY > 5)
    }

    @Test func theMarkRenders() {
        #expect(RavineIconRenderer.appIconImage(side: 64).size.width == 64)
        #expect(RavineIconRenderer.menuBarTemplateImage().isTemplate)
        let ctx = ApertureRendererTests.bitmap(32)
        ctx.addPath(RavineLogoGeometry.outerPath(in: CGRect(x: 0, y: 0, width: 32, height: 32)))
        ctx.setFillColor(Palette(scheme: .dark).cgColor(.ink))
        ctx.fillPath()
        #expect(ApertureRendererTests.inkedPixels(ctx) > 200)
    }
}

// ---------------------------------------------------------------------------------------------
// Wave 1 Integration: ApertureBridge & Light e0 contrast
// ---------------------------------------------------------------------------------------------

struct Wave1IntegrationTests {
    @Test func lightInk3HoldsContrastOnE0Plane() {
        let light = Palette(scheme: .light)
        let ratio = PaletteV3Tests.contrast(light.swatch(.ink3), light.swatch(.e0))
        #expect(ratio >= 4.5, "light ink3 on e0 was \(ratio)")
    }

    @Test func apertureBridgeOrdersParticlesOldestFirstAndCountsRefusedHosts() {
        let nowNs: Int64 = 600_000_000_000
        let history = Wire.historyHex(1)
        let lines: [RecordLine] = [
            Wire.recordLine(
                seq: 10, history: history, eventSeq: 10, computer: 1,
                timeNs: nowNs - 30_000_000_000, kind: "model_call", fields: ["model": "claude-sonnet"], outside: "test"),
            Wire.recordLine(
                seq: 11, history: history, eventSeq: 11, computer: 1,
                timeNs: nowNs - 20_000_000_000, kind: "host_reached", fields: ["host": "api.anthropic.com"], outside: "test"),
            Wire.recordLine(
                seq: 12, history: history, eventSeq: 12, computer: 1,
                timeNs: nowNs - 10_000_000_000, kind: "host_reached",
                fields: ["host": "registry.npmjs.org", "denied": true], outside: "test"),
            Wire.recordLine(
                seq: 13, history: history, eventSeq: 13, computer: 1,
                timeNs: nowNs - 5_000_000_000, kind: "tool_call", fields: ["tool": "cargo test"], outside: "test"),
        ]
        let log = RecordLog(lines: lines)
        let profile = StratumProfile(log: log, nowNs: nowNs)
        let summary = FleetComputerSummary(
            id: 1, name: "fix-auth", state: .running, networkMode: .limited,
            sshAlias: "ravine-fix-auth", waitingLinkCount: 1,
            recentRefusedCount: 1, hasRecentGap: false, hasVerifyFailure: false)
        let model = ApertureModel(summary: summary, profile: profile)

        #expect(model.hostCount == 2)
        #expect(model.refusedCount == 1)
        #expect(model.isWaiting)
        // Oldest first so ApertureRenderer fades older particles and keeps newest at full ink.
        #expect(model.particles.map(\.seq) == [10, 11, 12, 13])
    }

    @Test func receiptApertureSlotsHaveNilSeqAndSpokenTextIncludesBoundaryMode() throws {
        let history = Wire.historyHex(1)
        let log = RecordLog(lines: [
            Wire.recordLine(seq: 10, history: history, eventSeq: 10, computer: 1, timeNs: 1_000_000_000, kind: "model_call", fields: [:], outside: "test"),
            Wire.recordLine(seq: 11, history: history, eventSeq: 11, computer: 1, timeNs: 2_000_000_000, kind: "tool_call", fields: [:], outside: "test"),
        ])
        let segments = [ReceiptCut.Segment(computer: 1, afterSeq: nil, throughSeq: 11)]
        let slots = ReceiptApertureSlots.compute(segments: segments, computerId: 1, toCheckpoint: 2) { $0 == 1 ? log : nil }
        let computer = Wire.decode(ComputerRow.self, [
            "id": 1, "name": "worker", "state": "running", "network_mode": "limited",
            "hosts": [], "read_hosts": [], "ask_unlisted": false, "ask_revision": 0, "services": [Any](), "last_checkpoint": 2, "parent_computer": NSNull(), "parent_checkpoint": NSNull(), "op": NSNull(),
        ] as [String: Any])
        let model = ApertureModel(computer: computer, receipt: slots, spanText: "#2")

        #expect(model.isReceipt)
        #expect(!model.particles.isEmpty)
        #expect(model.particles.allSatisfy { $0.seq == nil })
        #expect(ApertureParticleKind.unreadable.title == "Unreadable")

        let hits = ApertureRenderer.draw(
            in: ApertureRendererTests.bitmap(DesignGeometry.Aperture.popoverSize),
            size: DesignGeometry.Aperture.popoverSize,
            model: model, palette: Palette(scheme: .dark), isDark: true)
        #expect(hits.count == model.particles.count)
        #expect(hits.allSatisfy { $0.seq == nil && !$0.text.contains(" · ") })

        for (mode, expected) in [(ApertureBoundaryMode.closed, "closed"), (.limited, "limited"), (.open, "open")] {
            var m = ApertureRendererTests.model()
            m.boundaryMode = mode
            let spoken = ApertureNSView.spokenText(m)
            #expect(spoken.hasPrefix("agent-1, \(DesignCopy.StateWord.running), \(expected)"))
        }
    }

    @MainActor
    @Test func grainAxisExtremeSpansDoNotTrapAndEmphasizedStrataCoversTraffic() throws {
        let extreme = GrainAxis(knots: [
            GrainKnot(timeNs: Int64.min, x: 0),
            GrainKnot(timeNs: Int64.max, x: 1000),
        ])
        #expect(extreme.time(at: 0) == Int64.min)
        #expect(extreme.time(at: 1000) == Int64.max)
        #expect(extreme.time(at: 500) != nil)
        #expect(extreme.time(at: 999.9999999999999) != nil)

        // Duplicate Int64.max knot does not overflow in GrainBenchColumns.project.
        let maxKnots = GrainAxis(knots: [
            GrainKnot(timeNs: Int64.max - 10, x: 0),
            GrainKnot(timeNs: Int64.max, x: 100),
            GrainKnot(timeNs: Int64.max, x: 200),
        ])
        let projected = GrainBenchColumns.project(sources: [GrainBenchSource(series: GrainSeries())], axis: maxKnots, columnPitch: 2)
        #expect(projected.count > 0)

        #expect(GrainBenchStyle.emphasizedStrata(for: .record) == nil)
        #expect(GrainBenchStyle.emphasizedStrata(for: .diff) == IndexSet(integer: 2))
        #expect(GrainBenchStyle.emphasizedStrata(for: .network) == IndexSet(integer: 3))
        #expect(GrainBenchStyle.emphasizedStrata(for: .traffic) == IndexSet([0, 1]))
        #expect(GrainBenchStyle.opacities(emphasized: IndexSet([0, 1])) == [1, 1, 0.4, 0.4, 0.4])

        var content = GrainBenchContent(
            sources: [GrainBenchSource(series: GrainSeries())], grainVersion: 1,
            axis: GrainAxis(knots: [GrainKnot(timeNs: 0, x: 6), GrainKnot(timeNs: 10_000_000_000, x: 406)]),
            style: .spine, emphasizedStrata: GrainBenchStyle.emphasizedStrata(for: .traffic),
            nowX: 406, verifyFailX: 180)
        let view = GrainBenchNSView()
        view.frame = CGRect(x: 0, y: 0, width: 412, height: DesignTokens.Layout.spineHeight)
        view.palette = Palette(scheme: .dark)
        view.apply(content)
        #expect(view.stratumLayers.map(\.opacity) == [1, 1, 0.4, 0.4, 0.4])
        #expect(!view.verifyFailLayer.isHidden)
        #expect(view.verifyFailLayer.fillColor == Palette(scheme: .dark).swatch(.carmine).cgColor)
        content.verifyFailX = nil
        view.apply(content)
        #expect(view.verifyFailLayer.isHidden)
        view.tearDown()
    }

    @MainActor
    @Test func grainBenchAdvancesLiveEndWithoutStarvingRefreshAndProjectsOverviewTrailingBins() {
        let second: Int64 = 1_000_000_000
        let history = Wire.historyHex(1)
        var now: Int64 = 100 * second
        var series = GrainSeries()
        series.append(lines: [
            Wire.recordLine(seq: 1, history: history, eventSeq: 1, computer: 1, timeNs: 20 * second, kind: "model_call", fields: [:], outside: "test"),
        ][...], unreadableTimes: [])

        let baseAxis = GrainAxis(knots: [
            GrainKnot(timeNs: 0, x: 6),
            GrainKnot(timeNs: 60 * second, x: 206),
        ])
        let view = GrainBenchNSView()
        view.frame = CGRect(x: 0, y: 0, width: 412, height: DesignTokens.Layout.spineHeight)
        view.palette = Palette(scheme: .dark)
        view.visibilityOverride = true
        view.clock = { now }
        defer { view.tearDown() }

        var content = GrainBenchContent(
            sources: [GrainBenchSource(series: series)], grainVersion: 1,
            axis: baseAxis, style: .spine, isLive: true, liveEndX: 406)
        view.apply(content)
        #expect(view.drawnAxis.endNs == 100 * second)
        #expect(view.isRefreshScheduled)
        #expect(view.refreshScheduleCount == 1)

        // An incidental re-raster at the same live clock does not cancel & restart the refresh timer.
        let rastersBefore = view.rasterizeCount
        content.grainVersion = 2
        view.apply(content)
        #expect(view.rasterizeCount == rastersBefore + 1)
        #expect(view.refreshScheduleCount == 1)
        #expect(view.isRefreshScheduled)

        // A new arrival at a later clock immediately advances drawnAxis to now and projects the mark.
        now = 102 * second
        series.append(lines: [
            Wire.recordLine(seq: 2, history: history, eventSeq: 2, computer: 1, timeNs: now, kind: "model_call", fields: [:], outside: "test"),
        ][...], unreadableTimes: [])
        content.sources = [GrainBenchSource(series: series)]
        content.grainVersion = 3
        view.apply(content)
        #expect(view.drawnAxis.endNs == 102 * second)
        #expect(view.columns.own[0].reduce(0, +) == 2)
        #expect(view.refreshScheduleCount == 2)

        // Unhiding reschedules live refresh.
        view.isHidden = true
        view.scheduleRefresh()
        #expect(!view.isRefreshScheduled)
        view.isHidden = false
        view.viewDidUnhide()
        #expect(view.isRefreshScheduled)

        // Overview trailing bins past the last knot land in the last column only when throughNs == nil.
        var overviewSeries = GrainSeries()
        overviewSeries.append(lines: [
            Wire.recordLine(seq: 10, history: history, eventSeq: 10, computer: 1, timeNs: 2 * second, kind: "model_call", fields: [:], outside: "test"),
            Wire.recordLine(seq: 11, history: history, eventSeq: 11, computer: 1, timeNs: 15 * second, kind: "model_call", fields: [:], outside: "test"),
            Wire.recordLine(seq: 12, history: history, eventSeq: 12, computer: 1, timeNs: 16 * second, kind: "host_reached", fields: ["host": "bad.example", "denied": true], outside: "test"),
        ][...], unreadableTimes: [])
        let overviewAxis = GrainAxis(knots: [
            GrainKnot(timeNs: 0, x: 0),
            GrainKnot(timeNs: 10 * second, x: 100),
        ])
        let openTail = GrainBenchColumns.project(
            sources: [GrainBenchSource(series: overviewSeries, throughNs: nil)], axis: overviewAxis, columnPitch: 2)
        #expect(openTail.own[0].reduce(0, +) == 2)
        #expect(openTail.own[0].last == 1)
        #expect(openTail.denied.last == true)

        let boundedTail = GrainBenchColumns.project(
            sources: [GrainBenchSource(series: overviewSeries, throughNs: 10 * second)], axis: overviewAxis, columnPitch: 2)
        #expect(boundedTail.own[0].reduce(0, +) == 1)
        #expect(!boundedTail.denied.contains(true))
    }
}
