import AppKit
import CoreGraphics
import CoreText
import Testing

@testable import RavineAppCore
@testable import RavineAppUI
@testable import RavineClient

// The design system of Optical Hardware v3: the bundled typefaces, the palette read from
// `design/tokens.json`, rails that tile across 28pt rows and say a failed verification without
// losing their kind, the aperture at its three scales, and the brand mark of
// `design/geometry.json`.

// ---------------------------------------------------------------------------------------------
// Fonts
// ---------------------------------------------------------------------------------------------

@MainActor struct RavineFontsTests {
    @Test func theBundledPlexFacesRegister() {
        #expect(RavineFonts.registerIfNeeded())
        #expect(RavineFonts.registerIfNeeded(), "a second call reads the same result")
        for name in ["IBMPlexSans-Regular", "IBMPlexSans-Medium", "IBMPlexSans-SemiBold", "IBMPlexMono-Regular", "IBMPlexMono-Medium"] {
            #expect(NSFont(name: name, size: 12) != nil, "\(name) is not registered")
        }
    }

    @Test func appFontsArePlexAtTheNearestWeight() {
        #expect(Plex.sans().fontName == "IBMPlexSans-Regular")
        #expect(Plex.sans(13, .medium).fontName == "IBMPlexSans-Medium")
        #expect(Plex.sans(13, .semibold).fontName == "IBMPlexSans-SemiBold")
        #expect(Plex.mono().fontName == "IBMPlexMono-Regular")
        #expect(Plex.mono(12, .medium).fontName == "IBMPlexMono-Medium")
        // Plex Mono is bundled in two weights: a heavier one falls to the nearest.
        #expect(Plex.mono(12, .bold).fontName == "IBMPlexMono-Medium")
        #expect(Plex.mono().pointSize == DesignTokens.FontSize.body - 1)
        #expect(Plex.sans(Plex.Size.caption).pointSize == DesignTokens.FontSize.caption)
    }

    /// Plex is bundled without an italic, so a report's text leans by a shear instead: its
    /// glyphs still slant, and the upright face is left as it was.
    @Test func italicTextLeansWithoutAnItalicFace() {
        for font in [Plex.sans(italic: true), Plex.mono(italic: true)] {
            #expect(font.fontName.hasPrefix("IBMPlex"))
            #expect(CTFontGetMatrix(font as CTFont).c == RavineFonts.obliqueness, "\(font.fontName) leans")
            #expect(font.pointSize == Plex.sans().pointSize || font.pointSize == Plex.mono().pointSize)
        }
        #expect(CTFontGetMatrix(Plex.sans() as CTFont).c == 0)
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
        let dark = Palette(isDark: true)
        let light = Palette(isDark: false)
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
        for isDark in [true, false] {
            let p = Palette(isDark: isDark)
            #expect(p.swatch(.canvas) == p.swatch(.e1))
            #expect(p.swatch(.plane) == p.swatch(.e0))
            #expect(p.swatch(.elevated) == p.swatch(.e2))
            #expect(p.swatch(.lineStrong) == p.swatch(.line2))
            #expect(p.nsColor(.e3) == p.swatch(.e3).nsColor)
            #expect(p.cgColor(.clay) == p.swatch(.clay).cgColor)
        }
    }

    @Test func textReachesItsContrastTargets() {
        for isDark in [true, false] {
            let p = Palette(isDark: isDark), scheme = isDark ? "dark" : "light"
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
        for isDark in [true, false] {
            let plain = Palette(isDark: isDark), scheme = isDark ? "dark" : "light"
            let strong = Palette(isDark: isDark, highContrast: true)
            #expect(strong.swatch(.line).alpha > plain.swatch(.line).alpha)
            #expect(strong.swatch(.line2).alpha > plain.swatch(.line2).alpha)
            #expect(strong.swatch(.ink3) == plain.swatch(.ink2))
            for surface in [Palette.Token.e0, .e1, .e2, .e3] {
                #expect(Self.contrast(strong.swatch(.ink2), strong.swatch(surface)) >= 7, "\(scheme) ink2 on \(surface)")
            }
        }
    }

    @Test func machinedEdgesComeFromTheTokens() {
        let dark = Palette(isDark: true)
        let light = Palette(isDark: false)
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

    @MainActor @Test func layoutAndMotionComeFromTheTokens() {
        typealias Layout = DesignTokens.Layout
        #expect(RowView.height == Layout.rowHeight && Layout.rowHeight == 28)
        #expect(Layout.titlebarHeight == 40)
        #expect(Layout.spineHeight == 58)
        #expect(Layout.dockWidth == 360)
        #expect(Inspector.width == Layout.inspectorWidth && Layout.inspectorWidth == 340)
        #expect(Metrics.narrowBreakpoint == 1120)
        #expect(Layout.extraNarrowBreakpoint == 1024)
        #expect(Layout.narrowDockBreakpoint == 1360)
        #expect(Metrics.spineNowWidth == 56)
        #expect(TimelineLayout.laneHeight == Layout.overviewLaneHeight && Layout.overviewLaneHeight == 48)
        typealias Seconds = DesignTokens.Motion
        #expect(Seconds.hoverSeconds == 0.12 && Seconds.selectSeconds == 0.18 && Seconds.dockSeconds == 0.24)
        #expect(Plex.Size.micro == 10.5)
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
        var tops: [CGFloat] = []
        var covered: CGFloat = 0
        for index in 0..<7 {
            let minY = CGFloat(index) * Self.row
            for rect in Rail.bars(.dotted, height: Self.row, phase: minY) {
                #expect(rect.minY >= 0 && rect.maxY <= Self.row)
                covered += rect.height
                // A dot cut by the top of the row is the end of the one the row above began.
                if rect.minY > 0 || rect.height == Rail.dotSize { tops.append(minY + rect.minY) }
            }
        }
        #expect(tops.count > 20)
        for (a, b) in zip(tops, tops.dropFirst()) {
            #expect(abs((b - a) - Rail.dotPitch) < 0.001, "dots at \(a) and \(b)")
        }
        // Seven rows hold the same ink as one tall rail of their height.
        let tall = Rail.bars(.dotted, height: 7 * Self.row).reduce(0) { $0 + $1.height }
        #expect(abs(covered - tall) < 0.001)
    }

    @Test func aDotCutByARowEdgeGoesOnInTheNextRow() throws {
        // 28 is not a multiple of the pitch: the second row begins inside one.
        let first = Rail.bars(.dotted, height: Self.row), second = Rail.bars(.dotted, height: Self.row, phase: Self.row)
        #expect(first != second)
        let gap = (Self.row + (try #require(second.first)).minY) - (try #require(first.last)).maxY
        #expect(gap <= Rail.dotPitch - Rail.dotSize + 0.001)
    }

    /// The whole lines of a fact and of a line that cannot be read have no pattern to go on.
    @Test func thePhaseMovesOnlyThePatterns() {
        for style in [Rail.Style.solid, .double] {
            for phase in [0, 4, 28, 56] as [CGFloat] {
                #expect(Rail.bars(style, height: Self.row, phase: phase) == Rail.bars(style, height: Self.row))
            }
        }
        #expect(Rail.bars(.dashed, height: Self.row, phase: 3) != Rail.bars(.dashed, height: Self.row))
    }

    /// No kind looks like another, and none that a check found damaged looks like one that holds.
    @Test(arguments: [12, 18, 24, 28, 48] as [CGFloat])
    func everyKindAndDamagedPairHasItsOwnRail(height: CGFloat) {
        struct Look: Equatable { let bars: [CGRect], paint: Paint }
        func look(_ style: Rail.Style, damaged: Bool) -> Look {
            Look(bars: Rail.bars(style, damaged: damaged, height: height), paint: Rail.paint(style, damaged: damaged))
        }
        let styles = Rail.Style.allCases
        for (index, style) in styles.enumerated() {
            for other in styles[(index + 1)...] {
                for damaged in [false, true] {
                    #expect(look(style, damaged: damaged).bars != look(other, damaged: damaged).bars, "\(style) and \(other) at \(height)pt")
                }
            }
            for other in styles { #expect(look(style, damaged: true) != look(other, damaged: false), "\(style) damaged and \(other)") }
            if style != .solid { #expect(look(style, damaged: true).bars != Rail.bars(.solid, height: height), "only a fact is a whole line") }
            for damaged in [false, true] {
                for rect in Rail.bars(style, damaged: damaged, height: height) {
                    #expect(rect.minX >= 0 && rect.maxX <= Rail.width && rect.minY >= 0 && rect.maxY <= height)
                }
            }
        }
    }

    @Test func aDamagedRailIsCarmineWhateverItsKind() {
        for style in Rail.Style.allCases {
            #expect(Rail.paint(style, damaged: true) == .carmine && Rail.paint(style) != .carmine)
        }
    }

    @Test func railMeasuresComeFromTheGeometry() {
        #expect(Rail.lineWidth == DesignGeometry.EpistemicRail.lineWidth)
        #expect(Rail.dotSize == DesignGeometry.EpistemicRail.dotSize && Rail.dotPitch == DesignGeometry.EpistemicRail.dotPitch)
        #expect(Rail.dotSize < Rail.dashLength, "a piece of a gap is longer than a report's dot")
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

    @Test(arguments: [true, false])
    func everyScaleDrawsIntoABitmap(isDark: Bool) {
        let palette = Palette(isDark: isDark), scheme = isDark ? "dark" : "light"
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
            in: Self.bitmap(size), size: size, model: Self.model(), palette: Palette(isDark: true), isDark: true)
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
            in: Self.bitmap(size), size: size, model: model, palette: Palette(isDark: true), isDark: true)
        let hit = try #require(hits.first)
        #expect(hit.point.y < size / 2, "a particle at v = -0.5 is in the top half")
    }

    @Test func stoppedPausedAndTransitionalAreDrawnAtEveryScale() {
        let palette = Palette(isDark: false)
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
        let palette = Palette(isDark: true)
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
            let view = ApertureView(side: DesignGeometry.Aperture.overviewLaneSize)
            view.apply(Self.model(), pulseToken: 0, denialToken: 0)
            #expect(!view.isAnimating)
            // A new token off screen starts nothing: no window, no frames.
            view.apply(Self.model(), pulseToken: 1, pulseStratum: 0, denialToken: 1)
            #expect(!view.isAnimating)
            view.apply(Self.model(.transitional), pulseToken: 1, pulseStratum: 0, denialToken: 1)
            #expect(!view.isAnimating)
        }
    }

    @Test func theSpokenTextSaysStateRefusalsAndGaps() {
        let text = Self.model().spoken
        #expect(text.hasPrefix("agent-1, \(DesignCopy.StateWord.running)"))
        #expect(text.contains("1 refused"))
        // A small mark shows nothing of what waits: VoiceOver says it.
        #expect(text.contains("waiting for you"))
        var quiet = Self.model()
        quiet.isWaiting = false
        #expect(!quiet.spoken.contains("waiting"))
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
        ctx.setFillColor(Palette(isDark: true).cgColor(.ink))
        ctx.fillPath()
        #expect(ApertureRendererTests.inkedPixels(ctx) > 200)
    }
}

// ---------------------------------------------------------------------------------------------
// Wave 1 Integration: ApertureBridge & Light e0 contrast
// ---------------------------------------------------------------------------------------------

struct Wave1IntegrationTests {
    @Test func lightInk3HoldsContrastOnE0Plane() {
        let light = Palette(isDark: false)
        let ratio = PaletteV3Tests.contrast(light.swatch(.ink3), light.swatch(.e0))
        #expect(ratio >= 4.5, "light ink3 on e0 was \(ratio)")
    }

    @MainActor
    @Test func apertureBridgeOrdersParticlesOldestFirstAndCountsRefusedHosts() async throws {
        let nowNs: Int64 = 600_000_000_000
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        h.backend.modifyRecord(computer: 1) { record in
            record.stratum = (
                PresenterStratumCounts(ofKind: [1, 1, 0, 1, 1, 0, 0, 0], total: 4, overflow: 0, nextChangeNs: nil, isIdle: false, hasGap: false),
                [
                    PresenterParticle(seq: 13, computer: 1, u: 0.1, v: 0.02, kind: UInt32(ApertureKind.tool.rawValue), summary: "cargo test"),
                    PresenterParticle(seq: 12, computer: 1, u: 0.34, v: 0.1, kind: UInt32(ApertureKind.denied.rawValue), summary: "registry.npmjs.org"),
                    PresenterParticle(seq: 11, computer: 1, u: 0.62, v: -0.1, kind: UInt32(ApertureKind.host.rawValue), summary: "api.anthropic.com"),
                    PresenterParticle(seq: 10, computer: 1, u: -0.2, v: -0.5, kind: UInt32(ApertureKind.model.rawValue), summary: "claude-sonnet"),
                ]
            )
        }
        let profile = try h.bridge.stratumCounts(computer: 1, nowNs: nowNs)
        let summary = FleetComputerSummary(
            id: 1, name: "fix-auth", state: .running, networkMode: .limited,
            sshAlias: "ravine-fix-auth", waitingLinkCount: 1,
            recentRefusedCount: 1, hasRecentGap: false, hasVerifyFailure: false)
        let model = ApertureModel(summary: summary, profile: profile, waiting: 1)

        #expect(model.hostCount == 2)
        #expect(model.refusedCount == 1)
        #expect(model.isWaiting)
        // Oldest first so ApertureRenderer fades older particles and keeps newest at full ink.
        #expect(model.particles.map(\.seq) == [10, 11, 12, 13])
        await h.close()
    }

    @MainActor
    @Test func receiptApertureSlotsHaveNilSeqAndSpokenTextIncludesBoundaryMode() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        h.backend.modifyRecord(computer: 1) { record in
            record.receiptApertures[TestPresenterBackend.ReceiptScopeKey(from: 0, to: 2)] = (
                PresenterStratumCounts(ofKind: [1, 1, 0, 0, 0, 0, 0, 0], total: 2, overflow: 0, nextChangeNs: nil, isIdle: false, hasGap: false),
                [
                    PresenterReceiptSlot(u: -0.2, v: -0.5, kind: UInt32(ApertureKind.model.rawValue)),
                    PresenterReceiptSlot(u: 0.1, v: 0.02, kind: UInt32(ApertureKind.tool.rawValue)),
                ]
            )
        }
        let slots = try h.bridge.receiptAperture(computer: 1, scope: PresenterView.Scope(from: nil, to: 2))
        let computer = try RavineJSON.decoder().decode(
            ComputerRow.self,
            from: PresenterTestWire.computerRow(id: 1, name: "worker", state: .running, networkMode: .limited, lastCheckpoint: 2).json())
        let model = ApertureModel(computer: computer, receipt: slots, spanText: "#2")

        #expect(model.isReceipt)
        #expect(!model.particles.isEmpty)
        #expect(model.particles.allSatisfy { $0.seq == nil })
        #expect(ApertureParticleKind.unreadable.title == "Unreadable")

        let hits = ApertureRenderer.draw(
            in: ApertureRendererTests.bitmap(DesignGeometry.Aperture.popoverSize),
            size: DesignGeometry.Aperture.popoverSize,
            model: model, palette: Palette(isDark: true), isDark: true)
        #expect(hits.count == model.particles.count)
        #expect(hits.allSatisfy { $0.seq == nil && !$0.text.contains(" · ") })

        for (mode, expected) in [(ApertureBoundaryMode.closed, "closed"), (.limited, "limited"), (.open, "open")] {
            var m = ApertureRendererTests.model()
            m.boundaryMode = mode
            let spoken = m.spoken
            #expect(spoken.hasPrefix("agent-1, \(DesignCopy.StateWord.running), \(expected)"))
        }
        await h.close()
    }

    @MainActor
    @Test func grainAxisExtremeSpansDoNotTrapAndEmphasizedStrataCoversTraffic() throws {
        let extreme = GrainAxis(knots: [
            GrainKnot(timeNs: Int64.min, x: 0),
            GrainKnot(timeNs: Int64.max, x: 1000),
        ])
        #expect(GrainBenchColumns.project(sources: [.empty()], axis: extreme, columnPitch: 2).xs.count == 500)

        // Duplicate Int64.max knot does not overflow in GrainBenchColumns.project.
        let maxKnots = GrainAxis(knots: [
            GrainKnot(timeNs: Int64.max - 10, x: 0),
            GrainKnot(timeNs: Int64.max, x: 100),
            GrainKnot(timeNs: Int64.max, x: 200),
        ])
        let projected = GrainBenchColumns.project(sources: [.empty()], axis: maxKnots, columnPitch: 2)
        #expect(!projected.xs.isEmpty)

        #expect(GrainBenchStyle.emphasizedStrata(for: .record) == nil)
        #expect(GrainBenchStyle.emphasizedStrata(for: .diff) == IndexSet(integer: 2))
        #expect(GrainBenchStyle.emphasizedStrata(for: .network) == IndexSet(integer: 3))
        #expect(GrainBenchStyle.emphasizedStrata(for: .traffic) == IndexSet([0, 1]))
        #expect(GrainBenchStyle.opacities(emphasized: IndexSet([0, 1])) == [1, 1, 0.4, 0.4, 0.4])
    }

    @MainActor
    @Test func theGrainsLinesPastTheAxisCountInItsLastColumn() async throws {
        let second: Int64 = 1_000_000_000
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let samples: [(timeNs: Int64, stratum: Int?, denied: Bool)] = [
            (2 * second, 0, false),
            (15 * second, 0, false),
            (16 * second, nil, true),
        ]
        h.backend.setGrainProjectHandler { request, capacity in
            guard capacity > 0, request.toNs >= request.fromNs else { return [] }
            let span = UInt64(bitPattern: request.toNs &- request.fromNs)
            var counts = Array(repeating: (UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0)), count: capacity)
            var denied = Array(repeating: false, count: capacity)
            for sample in samples where sample.timeNs >= request.fromNs && (request.keepsLater || sample.timeNs <= request.toNs) {
                let offset = UInt64(bitPattern: sample.timeNs &- request.fromNs)
                let col: Int
                if offset >= span || span == 0 {
                    col = capacity - 1
                } else {
                    let product = offset.multipliedFullWidth(by: UInt64(capacity))
                    col = Int(span.dividingFullWidth(product).quotient)
                }
                if sample.stratum == 0 { counts[col].0 += 1 }
                if sample.denied { denied[col] = true }
            }
            return (0..<capacity).map { PresenterGrainColumn(counts: counts[$0], isDenied: denied[$0]) }
        }
        let overviewAxis = GrainAxis(knots: [
            GrainKnot(timeNs: 0, x: 0),
            GrainKnot(timeNs: 10 * second, x: 100),
        ])
        let openTail = GrainBenchColumns.project(
            sources: [.presenter(h.bridge, computer: 1, throughNs: nil)], axis: overviewAxis, columnPitch: 2)
        #expect(openTail.own[0].reduce(0, +) == 2)
        #expect(openTail.own[0].last == 1)
        #expect(openTail.denied.last == true)

        let boundedTail = GrainBenchColumns.project(
            sources: [.presenter(h.bridge, computer: 1, throughNs: 10 * second)], axis: overviewAxis, columnPitch: 2)
        #expect(boundedTail.own[0].reduce(0, +) == 1)
        #expect(!boundedTail.denied.contains(true))
        await h.close()
    }
}
