import AppKit

/// One sRGB color value.
struct Swatch: Equatable, Sendable {
    let hex: UInt32
    var alpha: Double = 1

    static let white = Swatch(hex: 0xFFFFFF)
    static let black = Swatch(hex: 0x000000)

    var red: Double { Double((hex >> 16) & 0xFF) / 255 }
    var green: Double { Double((hex >> 8) & 0xFF) / 255 }
    var blue: Double { Double(hex & 0xFF) / 255 }

    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
    var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }

    func opacity(_ value: Double) -> Swatch { Swatch(hex: hex, alpha: alpha * value) }
}

/// One layer of a machined edge, as `design/tokens.json` writes it in CSS `box-shadow` terms: an
/// inner layer (`inset`) or an outer one, its offset, its blur and how far it spreads.
struct ShadowLayer: Equatable, Sendable {
    let inset: Bool
    let x: CGFloat
    let y: CGFloat
    let blur: CGFloat
    let spread: CGFloat
    let color: Swatch
}

/// Every color of the app, in the dark or in the light, read from `DesignTokens` (`design/tokens.json`),
/// the one source the HTML workbench reads too. The surfaces are five steps of elevation:
/// `e0` recessed, `e1` the canvas, `e2` chrome, `e3` a raised control or a popover, `e4` hover.
/// The older names stay as aliases of those steps: `canvas` is `e1`, `plane` is `e0`, `elevated`
/// is `e2`. Text tokens reach 4.5:1 on the surfaces named beside them. Lines, rails and marks
/// reach 3.5:1 where they carry meaning.
///
/// With `highContrast` (the system's Increase Contrast setting) lines, rails and fills are
/// stronger, `ink2` reaches 7:1 on every surface, and `ink3` takes the plain `ink2` value.
struct Palette: Hashable, Sendable {
    let isDark: Bool
    var highContrast: Bool = false

    enum Token: CaseIterable, Sendable {
        case e0, e1, e2, e3, e4
        case stage, stageInk, stageInk2, stageSel
        case line2, clay, clayWash, carmine, carmineWash, dangerBg, onDanger, mutedRing, inv, invInk
        case canvas, plane, elevated
        case hover, activeFill, inactiveActiveFill, thumb, thumbEdge
        case line, lineStrong, focusRing
        case ink, ink2, ink3
        case amber, amberText, amberWash, onAmber
        case crimson, crimsonText, crimsonWash, crimsonStrongWash, onCrimson
        case emerald, emeraldText, emeraldWash, emeraldStrongWash
        case opinion, opinionText, opinionWash, opinionRail, onOpinion
        case synKw, synStr, synCmt, synType, synFn, synNum
        case factRail, reportRail
    }

    func swatch(_ token: Token) -> Swatch {
        switch token {
        // The five elevations of Optical Hardware.
        case .e0: v3(DesignTokens.Dark.e0, DesignTokens.Light.e0)
        case .e1: v3(DesignTokens.Dark.e1, DesignTokens.Light.e1)
        case .e2: v3(DesignTokens.Dark.e2, DesignTokens.Light.e2)
        case .e3: v3(DesignTokens.Dark.e3, DesignTokens.Light.e3)
        case .e4: v3(DesignTokens.Dark.e4, DesignTokens.Light.e4)

        // The stage the window sits on in the workbench.
        case .stage: v3(DesignTokens.Dark.stage, DesignTokens.Light.stage)
        case .stageInk: v3(DesignTokens.Dark.stageInk, DesignTokens.Light.stageInk)
        case .stageInk2: v3(DesignTokens.Dark.stageInk2, DesignTokens.Light.stageInk2)
        case .stageSel: v3(DesignTokens.Dark.stageSel, DesignTokens.Light.stageSel)

        // Clay is the brand and the one accent of attention: a selection, a highlight, focus.
        case .clay: v3(DesignTokens.Dark.clay, DesignTokens.Light.clay)
        case .clayWash: v3(DesignTokens.Dark.clayWash, DesignTokens.Light.clayWash)
        // Carmine: something was refused or is wrong.
        case .carmine: v3(DesignTokens.Dark.bad, DesignTokens.Light.bad)
        case .carmineWash: v3(DesignTokens.Dark.carmineWash, DesignTokens.Light.carmineWash)
        // The fill of a button whose action cannot be undone.
        case .dangerBg: v3(DesignTokens.Dark.dangerBg, DesignTokens.Light.dangerBg)
        case .onDanger: .white
        // The ring of a computer that is stopped or between two states.
        case .mutedRing: v3(DesignTokens.Dark.mutedRing, DesignTokens.Light.mutedRing)
        // An inverted surface and the ink on it.
        case .inv: v3(DesignTokens.Dark.inv, DesignTokens.Light.inv)
        case .invInk: v3(DesignTokens.Dark.invInk, DesignTokens.Light.invInk)
        case .line2:
            highContrast ? wash(0.36) : v3(DesignTokens.Dark.line2, DesignTokens.Light.line2)

        // The older surface names, kept as the elevations they now are.
        case .canvas: swatch(.e1)
        case .plane: swatch(.e0)
        case .elevated: swatch(.e2)

        // Fills laid over a surface
        case .hover: wash(dark: highContrast ? 0.10 : 0.06, light: highContrast ? 0.09 : 0.05)
        case .activeFill: wash(dark: highContrast ? 0.18 : 0.10, light: highContrast ? 0.15 : 0.08)
        // Selection in a window that is not key.
        case .inactiveActiveFill: wash(dark: highContrast ? 0.12 : 0.07, light: highContrast ? 0.11 : 0.06)
        // The moving part of a sliding control.
        case .thumb: isDark ? .white.opacity(0.14) : swatch(.e3)

        // The edge of that part, stronger than `lineStrong` so the choice shows on its track.
        case .thumbEdge: isDark ? .white.opacity(0.30) : .black.opacity(0.30)

        // Lines
        case .line: highContrast ? wash(0.24) : v3(DesignTokens.Dark.line, DesignTokens.Light.line)
        case .lineStrong: swatch(.line2)
        case .focusRing: swatch(.clay)

        // Ink. `ink3` holds 4.5:1 on `e1` and `e2`; on a fill or a wash use `ink2`. Under high
        // contrast `ink2` holds 7:1 on every surface and `ink3` takes the plain `ink2`.
        case .ink: v3(DesignTokens.Dark.ink, DesignTokens.Light.ink)
        case .ink2: highContrast ? pick(0xB4BBC8, 0x3F4654) : v3(DesignTokens.Dark.ink2, DesignTokens.Light.ink2)
        case .ink3: highContrast ? v3(DesignTokens.Dark.ink2, DesignTokens.Light.ink2) : v3(DesignTokens.Dark.ink3, DesignTokens.Light.ink3)

        // Amber: a decision that waits for the owner, a gap, a host seen for the first time.
        // It is dark enough in light mode to be read as text on its own wash.
        case .amber: v3(DesignTokens.Dark.amber, DesignTokens.Light.amber)
        // Under Increase Contrast amber text and edges step further from the surface, so they
        // hold 3.5:1 over amber washes laid on `e0` and `e1`.
        case .amberText: highContrast ? pick(0xFFC861, 0x6B4500) : swatch(.amber)
        case .amberWash: v3(DesignTokens.Dark.amberWash, DesignTokens.Light.amberWash)
        case .onAmber: pick(0x181004, 0xFFFFFF)

        // Crimson is carmine: something is wrong. `crimsonText` is for text on a crimson wash.
        case .crimson: swatch(.carmine)
        case .crimsonText: swatch(.carmine)
        case .crimsonWash: swatch(.carmineWash)
        case .crimsonStrongWash: swatch(.carmine).opacity(isDark ? 0.26 : 0.17)
        case .onCrimson: isDark ? swatch(.e1) : Swatch.white

        // Emerald: running, added, passed. `emeraldText` is for text that sits on an emerald wash.
        case .emerald: v3(DesignTokens.Dark.emerald, DesignTokens.Light.emerald)
        case .emeraldText: isDark ? swatch(.emerald) : Swatch(hex: 0x166534)
        case .emeraldWash: swatch(.emerald).opacity(isDark ? 0.12 : 0.09)
        case .emeraldStrongWash: swatch(.emerald).opacity(isDark ? 0.26 : 0.18)

        // Indigo: an opinion from an extension, and nothing else. `opinionText` holds 7:1 on
        // canvas, on plane and on the wash over either. `opinionRail` is the indigo diamond rail
        // beside an opinion and holds 3.5:1; under Increase Contrast it is the solid `opinion`.
        // `onOpinion` is for text on a solid `opinion` fill.
        case .opinion: pick(0x8B7CF6, 0x6D28D9)
        case .opinionText: pick(0xB4A9FA, 0x5B21B6)
        case .opinionWash: isDark ? Swatch(hex: 0x8B7CF6, alpha: 0.14) : Swatch(hex: 0x6D28D9, alpha: 0.08)
        case .opinionRail:
            highContrast
                ? pick(0x8B7CF6, 0x6D28D9)
                : isDark ? Swatch(hex: 0x8B7CF6, alpha: 0.80) : Swatch(hex: 0x6D28D9, alpha: 0.72)
        case .onOpinion: isDark ? swatch(.e1) : Swatch.white

        // Syntax. Each holds 4.5:1 on canvas and on both diff washes. None is indigo: indigo is for
        // an opinion and nothing else.
        case .synKw: pick(0xF9A8D4, 0x9D174D)
        case .synStr: pick(0x86EFAC, 0x15603A)
        case .synCmt: pick(0x8B95A7, 0x596273)
        case .synType: pick(0x67E8F9, 0x155E75)
        case .synFn: pick(0x93C5FD, 0x1A46C4)
        case .synNum: pick(0xFDBA74, 0x9A3412)

        // Rails: a fact is a solid edge, a report is dotted. Both hold 3.5:1.
        case .factRail:
            isDark
                ? swatch(.ink).opacity(highContrast ? 0.66 : 0.44)
                : swatch(.ink).opacity(highContrast ? 0.76 : 0.54)
        case .reportRail: swatch(.ink3)
        }
    }

    func nsColor(_ token: Token) -> NSColor { swatch(token).nsColor }
    func cgColor(_ token: Token) -> CGColor { swatch(token).cgColor }

    private func pick(_ dark: UInt32, _ light: UInt32) -> Swatch {
        Swatch(hex: isDark ? dark : light)
    }

    private func v3(_ dark: Swatch, _ light: Swatch) -> Swatch {
        isDark ? dark : light
    }

    /// The layers of one machined edge.
    func shadow(_ edge: MachinedEdge) -> [ShadowLayer] {
        switch edge {
        case .spec: isDark ? DesignTokens.DarkShadow.spec : DesignTokens.LightShadow.spec
        case .lip: isDark ? DesignTokens.DarkShadow.lip : DesignTokens.LightShadow.lip
        case .contact: isDark ? DesignTokens.DarkShadow.contact : DesignTokens.LightShadow.contact
        case .primaryLip: isDark ? DesignTokens.DarkShadow.primaryLip : DesignTokens.LightShadow.primaryLip
        case .recess: isDark ? DesignTokens.DarkShadow.recess : DesignTokens.LightShadow.recess
        case .pressed: isDark ? DesignTokens.DarkShadow.pressed : DesignTokens.LightShadow.pressed
        case .window: isDark ? DesignTokens.DarkShadow.shadow : DesignTokens.LightShadow.shadow
        case .pop: isDark ? DesignTokens.DarkShadow.pop : DesignTokens.LightShadow.pop
        }
    }

    /// White over a dark surface, black over a light one, at the given opacity.
    private func wash(_ alpha: Double) -> Swatch {
        wash(dark: alpha, light: alpha)
    }

    private func wash(dark: Double, light: Double) -> Swatch {
        isDark ? .white.opacity(dark) : .black.opacity(light)
    }
}

extension NSView {
    /// Pixels to a point where the view is shown, or on the main screen before it is.
    var pixelScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }
}

/// The machined edges of `design/tokens.json`: a specular hairline, a lip, a contact shadow, the
/// edge of a primary button, a recess, a pressed recess, a window and a popover.
enum MachinedEdge: Sendable, CaseIterable {
    case spec, lip, contact, primaryLip, recess, pressed, window, pop
}
