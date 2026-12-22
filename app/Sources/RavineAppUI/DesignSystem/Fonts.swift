import AppKit
import CoreText
import Synchronization
import SwiftUI

/// The app's typefaces: IBM Plex Sans and IBM Plex Mono, bundled with the app under the SIL Open
/// Font License (`Resources/Fonts/OFL.txt`) and registered for this process only. The families
/// are tried in the order of `DesignTokens.Fonts`, the same stacks the HTML workbench uses, so a
/// family that is missing falls back where the workbench falls back: to the system font.
enum RavineFonts {
    /// The resource bundle SwiftPM builds for this target.
    static let resourceBundleName = "Ravine_RavineAppUI.bundle"

    /// The PostScript names this process registered, empty when the fonts were not found.
    static var registeredNames: [String] { registration.names }

    /// Registers the bundled fonts once per process, from any thread. Later calls only read the
    /// result. True when at least one font was registered.
    @discardableResult
    static func registerIfNeeded() -> Bool { !registration.names.isEmpty }

    /// How far a slanted face leans when the family has no italic: the shear of the AppKit
    /// record's fallback for report text.
    static let obliqueness: CGFloat = 0.18

    /// Plex Sans at the nearest weight it has, or the system font.
    static func nsFont(size: CGFloat, weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        let font = font(families: DesignTokens.Fonts.sansFamilies, size: size, weight: weight, mono: false)
        return italic ? slanted(font) : font
    }

    /// Plex Mono at the nearest weight it has, or the monospaced system font.
    static func monoNSFont(size: CGFloat, weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        let font = font(families: DesignTokens.Fonts.monoFamilies, size: size, weight: weight, mono: true)
        return italic ? slanted(font) : font
    }

    /// SwiftUI's `.italic()` finds nothing to switch to in a family bundled without an italic,
    /// as Plex is here, and leaves the text upright. Text that must lean, such as a report's,
    /// asks for `italic: true` instead.
    static func font(size: CGFloat, weight: Font.Weight = .regular, italic: Bool = false) -> Font {
        Font(nsFont(size: size, weight: NSFont.Weight(weight), italic: italic) as CTFont)
    }

    static func monoFont(size: CGFloat, weight: Font.Weight = .regular, italic: Bool = false) -> Font {
        Font(monoNSFont(size: size, weight: NSFont.Weight(weight), italic: italic) as CTFont)
    }

    /// The italic face of `font` when its family has one, or `font` sheared by `obliqueness`.
    static func slanted(_ font: NSFont) -> NSFont {
        // Core Text may hand back a copy without the trait it was asked for: only a face that
        // says it is italic counts.
        if let italic = CTFontCreateCopyWithSymbolicTraits(font as CTFont, 0, nil, .traitItalic, .traitItalic),
            CTFontGetSymbolicTraits(italic).contains(.traitItalic)
        {
            return italic as NSFont
        }
        // The matrix is applied on top of the point size.
        var shear = CGAffineTransform(a: 1, b: 0, c: obliqueness, d: 1, tx: 0, ty: 0)
        return CTFontCreateWithFontDescriptor(font.fontDescriptor as CTFontDescriptor, font.pointSize, &shear) as NSFont
    }

    // MARK: Registration

    private struct Registration: Sendable {
        let names: [String]
    }

    /// A static `let` is initialized once, atomically, the first time it is read.
    private static let registration: Registration = {
        var names: [String] = []
        for url in bundledFontURLs() {
            let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] ?? []
            let faces = descriptors.compactMap { CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String }
            // A face already known to the process, from an earlier registration or installed on
            // the Mac, is used as it is.
            if !faces.isEmpty && faces.allSatisfy({ NSFont(name: $0, size: 12) != nil }) {
                names += faces
                continue
            }
            if CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) {
                names += faces
            }
        }
        return Registration(names: names)
    }()

    /// The font files of the resource bundle. The bundle is looked for beside the executable,
    /// in the app's resources and beside the code that is running (a test bundle), and never
    /// through `Bundle.module`, whose accessor stops the process when the bundle is missing.
    static func bundledFontURLs() -> [URL] {
        let fm = FileManager.default
        for bundleURL in candidateBundleURLs() where fm.fileExists(atPath: bundleURL.path) {
            guard let walker = fm.enumerator(at: bundleURL, includingPropertiesForKeys: nil) else { continue }
            let fonts = walker.compactMap { $0 as? URL }
                .filter { ["woff2", "woff", "otf", "ttf"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            if !fonts.isEmpty { return fonts }
        }
        return []
    }

    private final class Marker {}

    private static func candidateBundleURLs() -> [URL] {
        var places: [URL] = []
        if let resources = Bundle.main.resourceURL { places.append(resources) }
        places.append(Bundle.main.bundleURL)
        if let executable = Bundle.main.executableURL { places.append(executable.deletingLastPathComponent()) }
        let code = Bundle(for: Marker.self).bundleURL
        places += [code, code.deletingLastPathComponent()]
        return places.map { $0.appendingPathComponent(resourceBundleName) }
    }

    // MARK: Lookup

    /// The faces Plex has, by the weight each one stands for.
    private static let faces: [(weight: NSFont.Weight, name: String)] = [
        (.ultraLight, "Thin"), (.thin, "ExtraLight"), (.light, "Light"), (.regular, "Regular"),
        (.medium, "Medium"), (.semibold, "SemiBold"), (.bold, "Bold"),
    ]

    private struct Key: Hashable {
        let mono: Bool
        let weight: CGFloat
        let size: CGFloat
    }

    /// A font as every thread may hold it: an `NSFont` never changes once it is made.
    private struct Found: @unchecked Sendable {
        let font: NSFont
    }

    /// The font found for each family, weight and size: every text of every view asks for one each
    /// time it is drawn.
    private static let cache = Mutex<[Key: Found]>([:])

    private static func font(families: [String], size: CGFloat, weight: NSFont.Weight, mono: Bool) -> NSFont {
        let key = Key(mono: mono, weight: weight.rawValue, size: size)
        if let known = cache.withLock({ $0[key] }) { return known.font }
        registerIfNeeded()
        let found = Found(
            font: resolve(families: families, size: size, weight: weight)
                ?? (mono ? .monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)))
        cache.withLock { $0[key] = found }
        return found.font
    }

    /// The nearest face of the first family that is there, or nil for the system font.
    private static func resolve(families: [String], size: CGFloat, weight: NSFont.Weight) -> NSFont? {
        let ordered = faces.sorted { abs($0.weight.rawValue - weight.rawValue) < abs($1.weight.rawValue - weight.rawValue) }
        for family in families {
            if family == "system" { return nil }
            let prefix = family.replacingOccurrences(of: " ", with: "")
            for face in ordered {
                if let font = NSFont(name: "\(prefix)-\(face.name)", size: size) { return font }
            }
        }
        return nil
    }
}

extension NSFont.Weight {
    /// The AppKit weight of a SwiftUI weight.
    init(_ weight: Font.Weight) {
        switch weight {
        case .ultraLight: self = .ultraLight
        case .thin: self = .thin
        case .light: self = .light
        case .medium: self = .medium
        case .semibold: self = .semibold
        case .bold: self = .bold
        case .heavy: self = .heavy
        case .black: self = .black
        default: self = .regular
        }
    }
}
