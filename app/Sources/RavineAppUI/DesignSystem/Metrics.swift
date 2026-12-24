import CoreGraphics

enum Metrics {
    static let regularHeight: CGFloat = 26
    static let compactHeight: CGFloat = 22
    static let lensHeaderHeight: CGFloat = 30

    static let spineNowWidth: CGFloat = DesignTokens.Layout.spineNowWidth
    static let lensbarHeight: CGFloat = DesignTokens.Layout.lensbarHeight
    static let narrowBreakpoint: CGFloat = DesignTokens.Layout.narrowBreakpoint

    static let focusRingWidth: CGFloat = 1.5
    static let disabledOpacity: Double = 0.40

    static func controlHeight(compact: Bool) -> CGFloat {
        compact ? compactHeight : regularHeight
    }
}

/// The one curve of the app's animations, `DesignTokens.Motion.easeCubic`. None bounces and nothing scales
/// on press.
enum Motion {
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
