import AppKit

/// What decides the value of a color: Obsidian Graphite in the dark, Mineral Alabaster in the light,
/// and the stronger lines, fills and inks of the Mac's Increase Contrast setting.
typealias Look = Palette

/// Every color of the app's views.
typealias Paint = Palette.Token

extension Palette {
    static let all = [true, false].flatMap { dark in [false, true].map { Palette(isDark: dark, highContrast: $0) } }

    init(isDark: Bool, highContrast: Bool = false) { self.init(scheme: isDark ? .dark : .light, highContrast: highContrast) }

    /// An appearance the app sets itself does not say whether contrast is increased: the Mac does.
    init(_ appearance: NSAppearance) {
        self.init(
            isDark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
            highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }
}

extension NSView {
    /// The look the view is drawn in now.
    var look: Look { Look(effectiveAppearance) }
}

extension Palette.Token {
    /// Recorded JSON: a name, a string, a number, and `true`, `false` or `null`.
    static let jsonName = Self.synFn, jsonString = Self.synStr, jsonNumber = Self.synNum, jsonWord = Self.synKw

    /// Follows the appearance it is drawn in, so it is set once and never again. A `cgColor` does not: it
    /// is read where a view draws.
    var color: NSColor { Self.colors[self]! }

    private static let colors = Dictionary(uniqueKeysWithValues: allCases.map { paint in
        (paint, NSColor(name: nil) { Look($0).nsColor(paint) })
    })

    func swatch(_ look: Look) -> Swatch { look.swatch(self) }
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
