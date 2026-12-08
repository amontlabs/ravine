import AppKit
import SwiftUI

// MARK: - Swatch

/// One sRGB color value. The SwiftUI `Color`, the AppKit `NSColor` and the CoreGraphics `CGColor`
/// of a token all come from the same swatch, so a SwiftUI view and an AppKit cell never drift.
public struct Swatch: Hashable, Sendable {
    public let hex: UInt32
    public var alpha: Double

    public init(hex: UInt32, alpha: Double = 1) {
        self.hex = hex
        self.alpha = alpha
    }

    public static let white = Swatch(hex: 0xFFFFFF)
    public static let black = Swatch(hex: 0x000000)
    public static let clear = Swatch(hex: 0x000000, alpha: 0)

    public var red: Double { Double((hex >> 16) & 0xFF) / 255 }
    public var green: Double { Double((hex >> 8) & 0xFF) / 255 }
    public var blue: Double { Double(hex & 0xFF) / 255 }

    public var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha) }
    public var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
    public var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }

    /// The same color at a share of its own opacity.
    public func opacity(_ value: Double) -> Swatch { Swatch(hex: hex, alpha: alpha * value) }

    /// The opaque color this swatch shows when laid over `surface`. A translucent fill or rail
    /// has no contrast of its own: it is measured as what it becomes over its surface.
    public func composited(over surface: Swatch) -> Swatch {
        func channel(_ top: Double, _ bottom: Double) -> UInt32 {
            UInt32((min(max(top * alpha + bottom * (1 - alpha), 0), 1) * 255).rounded())
        }
        return Swatch(
            hex: channel(red, surface.red) << 16 | channel(green, surface.green) << 8 | channel(blue, surface.blue)
        )
    }

    /// WCAG relative luminance of the opaque color.
    public var relativeLuminance: Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast of this swatch drawn on `surface`, from 1 to 21.
    public func contrast(on surface: Swatch) -> Double {
        let top = composited(over: surface).relativeLuminance
        let bottom = surface.relativeLuminance
        return (max(top, bottom) + 0.05) / (min(top, bottom) + 0.05)
    }
}

// MARK: - Palette

/// Every color of the app for one color scheme.
///
/// The surfaces step in luminance, never in hue alone: `canvas` is the reading stage, `plane` the
/// chrome around it, `receiptChrome` the cooler chrome of Receipt mode, and `elevated` what floats.
///
/// Contrast, measured over every surface and over `hover` and `activeFill` on it:
/// - `ink` holds 7:1 and `ink2` 4.5:1 everywhere.
/// - `ink3` holds 4.5:1 on a bare surface. On a hovered or selected row use `ink2`.
/// - Each `…Text` color holds 4.5:1 on its own wash.
/// - Rails and marks hold 3.5:1.
///
/// With `highContrast` (the Mac's Increase Contrast setting) fills, lines, rails and marks are
/// stronger, `ink2` holds 7:1 and `ink3` takes the plain `ink2` value and holds 4.5:1 on a
/// hovered or selected row too.
///
/// Color carries one meaning each: amber is a waiting ask or a gap in the record, indigo is an
/// extension's opinion, emerald is running, added or intact, crimson is an alert, a destructive
/// action, a removal or a lost connection. Mode and selection are neutral ink.
public struct StudioPalette: Hashable, Sendable {
    public let scheme: ColorScheme
    public var highContrast: Bool

    public init(scheme: ColorScheme, highContrast: Bool = false) {
        self.scheme = scheme
        self.highContrast = highContrast
    }

    /// The palette an AppKit view draws with, from its `effectiveAppearance`.
    public init(appearance: NSAppearance) {
        // The high-contrast names come first: a high-contrast appearance also matches its plain
        // base, and the first match in the list wins. AppKit only hands out a high-contrast
        // appearance while Increase Contrast is on.
        let match = appearance.bestMatch(from: [
            .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua,
        ])
        let dark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
        let contrast = match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
        self.init(scheme: dark ? .dark : .light, highContrast: contrast)
    }

    public var isDark: Bool { scheme == .dark }

    public enum Token: CaseIterable, Sendable {
        // Surfaces
        case canvas, plane, receiptChrome, elevated, surfaceSubtle, field
        // Fills and rims laid over a surface
        case topSpecular, hover, activeFill, inactiveActiveFill, badgeFill, thumb, thumbEdge
        case line, lineStrong, focusRing, scrim
        // Text
        case ink, ink2, ink3
        // Waiting asks and gaps in the record
        case amber, amberText, amberWash
        // Opinions of an extension
        case opinion, opinionText, opinionWash, opinionRail
        // Running, added, intact
        case emerald, emeraldText, emeraldWash, emeraldStrongWash
        // Alerts, destructive actions, removals, lost connection
        case crimson, crimsonText, crimsonWash, crimsonStrongWash
        // Rails of what Silo saw and of what it was told
        case factRail, reportRail
        // Syntax. None is indigo or amber.
        case synKw, synStr, synCmt, synType, synFn, synNum
    }

    public func swatch(_ token: Token) -> Swatch {
        switch token {
        // Surfaces
        case .canvas: pick(0x0B0C10, 0xFFFFFF)
        case .plane: pick(0x101217, 0xF4F5F7)
        case .receiptChrome: pick(0x171C27, 0xE7ECF4)
        case .elevated: pick(0x1A1D25, 0xFFFFFF)
        case .surfaceSubtle: pick(0x14171F, 0xECEEF2)
        // The well of a text field: recessed on chrome and on a dialog, level with the canvas.
        case .field: pick(0x0E1015, 0xFFFFFF)

        // The light a raised edge catches at its top.
        case .topSpecular: isDark ? .white.opacity(highContrast ? 0.14 : 0.085) : .white.opacity(0.88)
        case .hover: wash(dark: highContrast ? 0.08 : 0.055, light: highContrast ? 0.07 : 0.045)
        case .activeFill: wash(dark: highContrast ? 0.13 : 0.095, light: highContrast ? 0.12 : 0.08)
        // Selection in a window that is not key.
        case .inactiveActiveFill: wash(dark: highContrast ? 0.10 : 0.06, light: highContrast ? 0.09 : 0.06)
        // Translucent, so a badge stays visible on a hovered or selected row.
        case .badgeFill: wash(dark: highContrast ? 0.10 : 0.075, light: highContrast ? 0.08 : 0.055)
        // The moving part of a segmented control and its edge.
        case .thumb: isDark ? .white.opacity(highContrast ? 0.18 : 0.10) : .white
        case .thumbEdge: wash(dark: highContrast ? 0.30 : 0.10, light: highContrast ? 0.30 : 0.12)

        case .line: wash(dark: highContrast ? 0.24 : 0.075, light: highContrast ? 0.24 : 0.07)
        case .lineStrong: wash(dark: highContrast ? 0.36 : 0.14, light: highContrast ? 0.36 : 0.14)
        case .focusRing: isDark ? Swatch(hex: 0xF2F3F6, alpha: 0.50) : Swatch(hex: 0x0F1115, alpha: 0.55)
        // Behind a dialog.
        case .scrim: .black.opacity(isDark ? 0.32 : 0.14)

        case .ink: pick(0xF2F3F6, 0x0F1115)
        case .ink2: highContrast ? pick(0xCFD3DB, 0x333944) : pick(0xA1A7B4, 0x4E5562)
        case .ink3: highContrast ? pick(0xA1A7B4, 0x4E5562) : pick(0x7F8795, 0x5F6674)

        case .amber: pick(0xF5A524, highContrast ? 0x9A4608 : 0xB45309)
        case .amberText: pick(0xFFBE5C, 0x8F3F07)
        case .amberWash: isDark ? Swatch(hex: 0xF5A524, alpha: 0.14) : Swatch(hex: 0xD97706, alpha: 0.12)

        case .opinion: highContrast ? pick(0xA79BFA, 0x5B21B6) : pick(0x9485F8, 0x6D28D9)
        case .opinionText: pick(0xB7ADFB, 0x5B21B6)
        case .opinionWash: isDark ? Swatch(hex: 0x9485F8, alpha: 0.14) : Swatch(hex: 0x6D28D9, alpha: 0.08)
        case .opinionRail:
            highContrast
                ? pick(0xA79BFA, 0x5B21B6)
                : isDark ? Swatch(hex: 0x9485F8, alpha: 0.90) : Swatch(hex: 0x6D28D9, alpha: 0.82)

        case .emerald: pick(0x3CCB8A, highContrast ? 0x0F6B34 : 0x12803F)
        case .emeraldText: pick(0x5FDBA5, 0x135F31)
        case .emeraldWash: isDark ? Swatch(hex: 0x10B981, alpha: 0.12) : Swatch(hex: 0x16A34A, alpha: 0.10)
        case .emeraldStrongWash: isDark ? Swatch(hex: 0x10B981, alpha: 0.24) : Swatch(hex: 0x16A34A, alpha: 0.19)

        case .crimson: highContrast ? pick(0xF58282, 0xB91C1C) : pick(0xF26D6D, 0xD42A2A)
        case .crimsonText: pick(0xFCA5A5, 0xA31919)
        case .crimsonWash: isDark ? Swatch(hex: 0xEF4444, alpha: 0.14) : Swatch(hex: 0xDC2626, alpha: 0.09)
        case .crimsonStrongWash: isDark ? Swatch(hex: 0xEF4444, alpha: 0.26) : Swatch(hex: 0xDC2626, alpha: 0.17)

        case .factRail:
            isDark
                ? Swatch(hex: 0xF2F3F6, alpha: highContrast ? 0.66 : 0.44)
                : Swatch(hex: 0x0F1115, alpha: highContrast ? 0.76 : 0.54)
        case .reportRail: highContrast ? pick(0xCFD3DB, 0x333944) : pick(0x848C9B, 0x646C7C)

        // Each holds 4.5:1 on canvas, plane and elevated, bare and under both diff washes.
        case .synKw: pick(0xF29FC5, 0xA3195B)
        case .synStr: pick(0x8FD6A4, 0x17603A)
        case .synCmt: pick(0x8C97A9, 0x5C6575)
        case .synType: pick(0x6DD3E3, 0x0F5F70)
        case .synFn: pick(0x8CBFF7, 0x1A4FB0)
        case .synNum: pick(0xE5B687, 0x8A4513)
        }
    }

    public func color(_ token: Token) -> Color { swatch(token).color }
    public func nsColor(_ token: Token) -> NSColor { swatch(token).nsColor }
    public func cgColor(_ token: Token) -> CGColor { swatch(token).cgColor }

    /// An AppKit color that follows the appearance of whatever draws it, for a cell or a layer
    /// that is set up once and outlives a change of color scheme.
    public static func dynamicNSColor(_ token: Token) -> NSColor {
        NSColor(name: nil) { appearance in
            StudioPalette(appearance: appearance).nsColor(token)
        }
    }

    private func pick(_ dark: UInt32, _ light: UInt32) -> Swatch {
        Swatch(hex: isDark ? dark : light)
    }

    /// White over a dark surface, black over a light one.
    private func wash(dark: Double, light: Double) -> Swatch {
        isDark ? .white.opacity(dark) : .black.opacity(light)
    }

    // MARK: Elevation

    /// One layer of the shadow under a floating surface.
    public struct Shadow: Hashable, Sendable {
        public let color: Swatch
        public let radius: CGFloat
        public let y: CGFloat
    }

    /// The wide, soft layer: it lifts a dialog, a toast or the palette off the stage.
    public var shadowAmbient: Shadow {
        isDark
            ? Shadow(color: .black.opacity(0.58), radius: 30, y: 16)
            : Shadow(color: .black.opacity(0.11), radius: 20, y: 8)
    }

    /// The tight layer that seats the surface's edge.
    public var shadowContact: Shadow {
        isDark
            ? Shadow(color: .black.opacity(0.42), radius: 3, y: 1)
            : Shadow(color: .black.opacity(0.08), radius: 2, y: 0.5)
    }

    /// The neutral tone laid into the Command Palette's glass. It only pulls the glass toward
    /// the app's own surfaces: no color that carries meaning ever tints a surface.
    public var glassTint: Color {
        (isDark ? Swatch(hex: 0x161923, alpha: 0.975) : Swatch(hex: 0xFCFDFE, alpha: 0.975)).color
    }

    // MARK: SwiftUI colors

    public var canvas: Color { color(.canvas) }
    public var plane: Color { color(.plane) }
    public var receiptChrome: Color { color(.receiptChrome) }
    public var elevated: Color { color(.elevated) }
    public var surfaceSubtle: Color { color(.surfaceSubtle) }
    public var field: Color { color(.field) }
    public var topSpecular: Color { color(.topSpecular) }
    public var hover: Color { color(.hover) }
    public var activeFill: Color { color(.activeFill) }
    public var inactiveActiveFill: Color { color(.inactiveActiveFill) }
    public var badgeFill: Color { color(.badgeFill) }
    public var thumb: Color { color(.thumb) }
    public var thumbEdge: Color { color(.thumbEdge) }
    public var line: Color { color(.line) }
    public var lineStrong: Color { color(.lineStrong) }
    public var focusRing: Color { color(.focusRing) }
    public var scrim: Color { color(.scrim) }
    public var ink: Color { color(.ink) }
    public var ink2: Color { color(.ink2) }
    public var ink3: Color { color(.ink3) }
    public var amber: Color { color(.amber) }
    public var amberText: Color { color(.amberText) }
    public var amberWash: Color { color(.amberWash) }
    public var opinion: Color { color(.opinion) }
    public var opinionText: Color { color(.opinionText) }
    public var opinionWash: Color { color(.opinionWash) }
    public var opinionRail: Color { color(.opinionRail) }
    public var emerald: Color { color(.emerald) }
    public var emeraldText: Color { color(.emeraldText) }
    public var emeraldWash: Color { color(.emeraldWash) }
    public var emeraldStrongWash: Color { color(.emeraldStrongWash) }
    public var crimson: Color { color(.crimson) }
    public var crimsonText: Color { color(.crimsonText) }
    public var crimsonWash: Color { color(.crimsonWash) }
    public var crimsonStrongWash: Color { color(.crimsonStrongWash) }
    public var factRail: Color { color(.factRail) }
    public var reportRail: Color { color(.reportRail) }
    public var synKw: Color { color(.synKw) }
    public var synStr: Color { color(.synStr) }
    public var synCmt: Color { color(.synCmt) }
    public var synType: Color { color(.synType) }
    public var synFn: Color { color(.synFn) }
    public var synNum: Color { color(.synNum) }

    // MARK: AppKit colors, from the same swatches

    public var nsCanvas: NSColor { nsColor(.canvas) }
    public var nsPlane: NSColor { nsColor(.plane) }
    public var nsReceiptChrome: NSColor { nsColor(.receiptChrome) }
    public var nsElevated: NSColor { nsColor(.elevated) }
    public var nsSurfaceSubtle: NSColor { nsColor(.surfaceSubtle) }
    public var nsField: NSColor { nsColor(.field) }
    public var nsTopSpecular: NSColor { nsColor(.topSpecular) }
    public var nsHover: NSColor { nsColor(.hover) }
    public var nsActiveFill: NSColor { nsColor(.activeFill) }
    public var nsInactiveActiveFill: NSColor { nsColor(.inactiveActiveFill) }
    public var nsBadgeFill: NSColor { nsColor(.badgeFill) }
    public var nsLine: NSColor { nsColor(.line) }
    public var nsLineStrong: NSColor { nsColor(.lineStrong) }
    public var nsFocusRing: NSColor { nsColor(.focusRing) }
    public var nsInk: NSColor { nsColor(.ink) }
    public var nsInk2: NSColor { nsColor(.ink2) }
    public var nsInk3: NSColor { nsColor(.ink3) }
    public var nsAmber: NSColor { nsColor(.amber) }
    public var nsAmberText: NSColor { nsColor(.amberText) }
    public var nsAmberWash: NSColor { nsColor(.amberWash) }
    public var nsOpinion: NSColor { nsColor(.opinion) }
    public var nsOpinionText: NSColor { nsColor(.opinionText) }
    public var nsOpinionWash: NSColor { nsColor(.opinionWash) }
    public var nsOpinionRail: NSColor { nsColor(.opinionRail) }
    public var nsEmerald: NSColor { nsColor(.emerald) }
    public var nsEmeraldText: NSColor { nsColor(.emeraldText) }
    public var nsEmeraldWash: NSColor { nsColor(.emeraldWash) }
    public var nsEmeraldStrongWash: NSColor { nsColor(.emeraldStrongWash) }
    public var nsCrimson: NSColor { nsColor(.crimson) }
    public var nsCrimsonText: NSColor { nsColor(.crimsonText) }
    public var nsCrimsonWash: NSColor { nsColor(.crimsonWash) }
    public var nsCrimsonStrongWash: NSColor { nsColor(.crimsonStrongWash) }
    public var nsFactRail: NSColor { nsColor(.factRail) }
    public var nsReportRail: NSColor { nsColor(.reportRail) }
    public var nsSynKw: NSColor { nsColor(.synKw) }
    public var nsSynStr: NSColor { nsColor(.synStr) }
    public var nsSynCmt: NSColor { nsColor(.synCmt) }
    public var nsSynType: NSColor { nsColor(.synType) }
    public var nsSynFn: NSColor { nsColor(.synFn) }
    public var nsSynNum: NSColor { nsColor(.synNum) }
}

extension EnvironmentValues {
    /// The palette of the current color scheme and contrast. It is read from `colorScheme` and
    /// `colorSchemeContrast`, so a subtree that sets either gets the matching palette below it.
    public var palette: StudioPalette {
        StudioPalette(scheme: colorScheme, highContrast: colorSchemeContrast == .increased)
    }
}
