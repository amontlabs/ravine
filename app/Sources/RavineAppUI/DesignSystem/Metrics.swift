import AppKit
import SwiftUI

enum Metrics {
    /// Corner radii, from `DesignTokens.Radius`. Every rounded shape is `.continuous`, the stroke
    /// as well as the fill.
    enum Radius {
        static let badge: CGFloat = DesignTokens.Radius.badge
        static let control: CGFloat = DesignTokens.Radius.control
        /// The button that holds a computer's aperture.
        static let apertureButton: CGFloat = DesignTokens.Radius.apertureButton
        /// A card or a region inset in the window.
        static let inset: CGFloat = DesignTokens.Radius.window
        static let window: CGFloat = DesignTokens.Radius.window
        /// A popover, a menu or a floating panel.
        static let floating: CGFloat = DesignTokens.Radius.popover
        static let popover: CGFloat = DesignTokens.Radius.popover
    }

    /// The text sizes of `DesignTokens.FontSize`. Mono text is set 1pt smaller than the sans
    /// beside it (`Font.ravineMono`).
    struct TextSize: RawRepresentable, Hashable, Sendable {
        let rawValue: CGFloat

        init(rawValue: CGFloat) {
            self.rawValue = rawValue
        }

        static let micro = TextSize(rawValue: DesignTokens.FontSize.micro)
        static let caption = TextSize(rawValue: DesignTokens.FontSize.caption)
        static let small = TextSize(rawValue: DesignTokens.FontSize.small)
        static let body = TextSize(rawValue: DesignTokens.FontSize.body)
        static let title = TextSize(rawValue: DesignTokens.FontSize.title)
        static let display = TextSize(rawValue: DesignTokens.FontSize.display)
    }

    static let regularHeight: CGFloat = 26
    static let compactHeight: CGFloat = 22
    /// List rows. A dotted rail tiles without a seam across rows when it is drawn with the row's
    /// phase (`EpistemicRailGeometry.dotRects(height:phase:)`).
    static let rowHeight: CGFloat = DesignTokens.Layout.rowHeight
    static let lensHeaderHeight: CGFloat = 30
    static let historyRowHeight: CGFloat = 30

    static let titlebarHeight: CGFloat = DesignTokens.Layout.titlebarHeight
    static let spineHeight: CGFloat = DesignTokens.Layout.spineHeight
    static let spineNowWidth: CGFloat = DesignTokens.Layout.spineNowWidth
    static let lensbarHeight: CGFloat = DesignTokens.Layout.lensbarHeight
    static let overviewLaneHeight: CGFloat = DesignTokens.Layout.overviewLaneHeight
    static let dockWidth: CGFloat = DesignTokens.Layout.dockWidth
    static let inspectorWidth: CGFloat = DesignTokens.Layout.inspectorWidth
    static let minWindowWidth: CGFloat = DesignTokens.Layout.minWindowWidth
    static let narrowBreakpoint: CGFloat = DesignTokens.Layout.narrowBreakpoint
    static let extraNarrowBreakpoint: CGFloat = DesignTokens.Layout.extraNarrowBreakpoint
    static let narrowDockBreakpoint: CGFloat = DesignTokens.Layout.narrowDockBreakpoint

    static let capsTracking: CGFloat = 0.7

    static let hoverDuration: Double = DesignTokens.Motion.hoverSeconds
    static let selectDuration: Double = DesignTokens.Motion.selectSeconds
    static let dockDuration: Double = DesignTokens.Motion.dockSeconds

    static let focusRingWidth: CGFloat = 1.5
    static let disabledOpacity: Double = 0.40

    static func controlHeight(compact: Bool) -> CGFloat {
        compact ? compactHeight : regularHeight
    }

    /// The text size of a control of that height.
    static func controlTextSize(compact: Bool) -> TextSize {
        compact ? .small : .body
    }
}

/// The animations of the app, all on the one curve of `DesignTokens.Motion.easeCubic`. None
/// bounces and nothing scales on press.
enum Motion {
    static var hover: Animation { ease(Metrics.hoverDuration) }
    static var select: Animation { ease(Metrics.selectDuration) }
    static var dock: Animation { ease(Metrics.dockDuration) }

    static func ease(_ duration: Double) -> Animation {
        let (c1x, c1y, c2x, c2y) = DesignTokens.Motion.easeCubic
        return .timingCurve(c1x, c1y, c2x, c2y, duration: duration)
    }

    /// The eased progress of `t` in `0...1`, for drawing done by hand.
    static func eased(_ t: Double) -> Double {
        let (c1x, c1y, c2x, c2y) = DesignTokens.Motion.easeCubic
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        let x = t
        // Solves the curve's x for its parameter by bisection, then reads y there.
        var lo = 0.0, hi = 1.0, u = x
        for _ in 0..<24 {
            u = (lo + hi) / 2
            let bx = 3 * (1 - u) * (1 - u) * u * c1x + 3 * (1 - u) * u * u * c2x + u * u * u
            if bx < x { lo = u } else { hi = u }
        }
        return 3 * (1 - u) * (1 - u) * u * c1y + 3 * (1 - u) * u * u * c2y + u * u * u
    }
}

/// Runs an animation only when the person has not asked for reduced motion.
private struct RavineAnimation<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

extension View {
    /// `animation(_:value:)` that stands still under Reduce Motion.
    func ravineAnimation<Value: Equatable>(_ animation: Animation, value: Value) -> some View {
        modifier(RavineAnimation(animation: animation, value: value))
    }
}

extension Font {
    /// Plex Sans at one of the app's sizes (`RavineFonts`). `italic` leans it even though Plex is
    /// bundled without an italic, where `.italic()` would not.
    static func ravine(_ size: Metrics.TextSize, weight: Font.Weight = .regular, italic: Bool = false) -> Font {
        RavineFonts.font(size: size.rawValue, weight: weight, italic: italic)
    }

    /// Plex Mono, 1pt smaller than the sans text of the same step.
    static func ravineMono(_ size: Metrics.TextSize, weight: Font.Weight = .regular, italic: Bool = false) -> Font {
        RavineFonts.monoFont(size: size.rawValue - 1, weight: weight, italic: italic)
    }
}

extension NSFont {
    static func ravine(_ size: Metrics.TextSize, weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        RavineFonts.nsFont(size: size.rawValue, weight: weight, italic: italic)
    }

    /// Mono, 1pt smaller than the sans text of the same step.
    static func ravineMono(_ size: Metrics.TextSize, weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        RavineFonts.monoNSFont(size: size.rawValue - 1, weight: weight, italic: italic)
    }
}
