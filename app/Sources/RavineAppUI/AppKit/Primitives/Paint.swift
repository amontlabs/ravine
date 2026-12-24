import AppKit

/// What decides the value of a color: Obsidian Graphite in the dark, Mineral Alabaster in the light,
/// and the stronger lines, fills and inks of the Mac's Increase Contrast setting.
struct Look: Hashable, Sendable {
    let isDark: Bool
    let highContrast: Bool

    static let all = [true, false].flatMap { dark in [false, true].map { Look(isDark: dark, highContrast: $0) } }

    init(isDark: Bool, highContrast: Bool = false) {
        self.isDark = isDark
        self.highContrast = highContrast
    }

    init(_ appearance: NSAppearance) {
        isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }
}

/// Every color of the app's views, from `DesignTokens`. `color` follows the appearance it is drawn
/// in, so it is set once and never again. A `cgColor` does not: it is read in `updateLayer()`.
enum Paint: CaseIterable, Sendable {
    /// Five elevations: recessed, the canvas, chrome, a raised control, and one under the pointer.
    case e0, e1, e2, e3, e4
    /// Fills laid over any elevation, and lines.
    case hover, activeFill, line, line2
    /// `ink3` is read on `e1` and `e2`; on a fill or a wash use `ink2`.
    case ink, ink2, ink3
    /// The inverted surface of a primary action, and the ink on it.
    case inv, invInk
    /// Outside control, receipt calipers, selection crosshairs, and the ring of keyboard focus.
    case clay, clayWash, focusRing
    /// Refused or wrong, and the fill of an action that cannot be undone.
    case carmine, carmineWash, dangerBg, onDanger
    /// Waits for the owner, or a gap.
    case amber, amberText, amberWash, onAmber
    /// Running, added or passed.
    case emerald, emeraldText, emeraldWash, mutedRing
    /// What an extension thinks, and nothing else.
    case opinion, opinionText, opinionWash, opinionRail
    /// A fact is a solid rail and a report a dotted one.
    case factRail, reportRail

    var color: NSColor { Self.colors[self]! }

    private static let colors = Dictionary(uniqueKeysWithValues: allCases.map { paint in
        (paint, NSColor(name: nil) { paint.swatch(Look($0)).nsColor })
    })

    /// The value in one look. `design/tokens.json` holds no wash, no opinion color and nothing for
    /// high contrast: those values are the ones written out here.
    func swatch(_ look: Look) -> Swatch {
        typealias D = DesignTokens.Dark
        typealias L = DesignTokens.Light
        let strong = look.highContrast
        func pick(_ dark: Swatch, _ light: Swatch) -> Swatch { look.isDark ? dark : light }
        /// White over a dark surface, black over a light one.
        func wash(_ dark: Double, _ light: Double) -> Swatch { pick(.white.opacity(dark), .black.opacity(light)) }

        switch self {
        case .e0: return pick(D.e0, L.e0)
        case .e1: return pick(D.e1, L.e1)
        case .e2: return pick(D.e2, L.e2)
        case .e3: return pick(D.e3, L.e3)
        case .e4: return pick(D.e4, L.e4)

        case .hover: return strong ? wash(0.10, 0.09) : wash(0.06, 0.05)
        case .activeFill: return strong ? wash(0.18, 0.15) : wash(0.10, 0.08)
        case .line: return strong ? wash(0.24, 0.24) : pick(D.line, L.line)
        case .line2: return strong ? wash(0.36, 0.36) : pick(D.line2, L.line2)

        case .ink: return pick(D.ink, L.ink)
        case .ink2: return strong ? pick(Swatch(hex: 0xB4BBC8), Swatch(hex: 0x3F4654)) : pick(D.ink2, L.ink2)
        case .ink3: return strong ? pick(D.ink2, L.ink2) : pick(D.ink3, L.ink3)
        case .inv: return pick(D.inv, L.inv)
        case .invInk: return pick(D.invInk, L.invInk)

        case .clay, .focusRing: return pick(D.clay, L.clay)
        case .clayWash: return pick(D.clayWash, L.clayWash)

        case .carmine: return pick(D.bad, L.bad)
        case .carmineWash: return pick(D.carmineWash, L.carmineWash)
        case .dangerBg: return pick(D.dangerBg, L.dangerBg)
        case .onDanger: return .white

        case .amber: return pick(D.amber, L.amber)
        case .amberText: return strong ? pick(Swatch(hex: 0xFFC861), Swatch(hex: 0x6B4500)) : pick(D.amber, L.amber)
        case .amberWash: return pick(D.amberWash, L.amberWash)
        case .onAmber: return pick(Swatch(hex: 0x181004), .white)

        case .emerald: return pick(D.emerald, L.emerald)
        case .emeraldText: return pick(D.emerald, Swatch(hex: 0x166534))
        case .emeraldWash: return pick(D.emerald.opacity(0.12), L.emerald.opacity(0.09))
        case .mutedRing: return pick(D.mutedRing, L.mutedRing)

        case .opinion: return pick(Swatch(hex: 0x8B7CF6), Swatch(hex: 0x6D28D9))
        case .opinionText: return pick(Swatch(hex: 0xB4A9FA), Swatch(hex: 0x5B21B6))
        case .opinionWash: return pick(Paint.opinion.swatch(look).opacity(0.14), Paint.opinion.swatch(look).opacity(0.08))
        case .opinionRail: return Paint.opinion.swatch(look).opacity(strong ? 1 : look.isDark ? 0.80 : 0.72)

        case .factRail: return pick(D.ink.opacity(strong ? 0.66 : 0.44), L.ink.opacity(strong ? 0.76 : 0.54))
        case .reportRail: return Paint.ink3.swatch(look)
        }
    }
}

// MARK: - Type

/// The app's type: IBM Plex Sans and IBM Plex Mono, with digits of one width so a number that
/// changes moves nothing beside it.
@MainActor
enum Plex {
    typealias Size = DesignTokens.FontSize

    static func sans(_ size: CGFloat = Size.body, _ weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        tabular(RavineFonts.nsFont(size: size, weight: weight), italic: italic)
    }

    /// Mono reads larger than sans: beside sans text it is set 1pt smaller.
    static func mono(_ size: CGFloat = Size.body - 1, _ weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        tabular(RavineFonts.monoNSFont(size: size, weight: weight), italic: italic)
    }

    private struct Key: Hashable {
        let font: NSFont
        let italic: Bool
    }

    private static var known: [Key: NSFont] = [:]

    /// Plex has digits of one width as it is. The system font, which stands in for it when it is
    /// missing, has them only when asked (`tnum`).
    private static func tabular(_ font: NSFont, italic: Bool) -> NSFont {
        let key = Key(font: font, italic: italic)
        if let known = known[key] { return known }
        let feature: [NSFontDescriptor.FeatureKey: Int] = [
            .typeIdentifier: kNumberSpacingType, .selectorIdentifier: kMonospacedNumbersSelector,
        ]
        let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: [feature]])
        let even = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        let made = italic ? RavineFonts.slanted(even) : even
        known[key] = made
        return made
    }
}
