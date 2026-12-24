import AppKit
import QuartzCore

/// A panel as the part that owns it hands it to the window.
struct OverlayPanel {
    let view: NSView
    /// Takes the keyboard when the panel opens; the panel's view when nil.
    var focus: NSView?
    /// What VoiceOver calls the panel, and its accessibility identifier.
    let title: String
    let id: String
    let width: CGFloat
    /// Under the top edge of the window.
    var top: CGFloat = 64
    /// Darkens the window behind it.
    var dims = true
    /// The panel hangs from this place of the host, its left edge there while there is room.
    var hangsAt: CGFloat?
}

/// The layer over the window that holds the one panel or list that floats. With none open it is not
/// there for a click, and the view of a panel that closed is gone at once: what fades is a picture on a
/// bare layer, which no click can reach.
final class OverlayHost: NSView {
    /// What it holds, as `ShellState` names it.
    private(set) var shown: ShellOverlay = .none
    private(set) var plate: ShellPlate?
    private var dims = false { didSet { if dims != oldValue { needsDisplay = true } } }
    /// A click beside the panel.
    var onBackdropClick: @MainActor () -> Void = {}

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = dims ? backdrop : nil }

    private var backdrop: CGColor { CGColor(gray: 0, alpha: palette(or: nil).isDark ? 0.30 : 0.12) }

    override func hitTest(_ point: NSPoint) -> NSView? { plate == nil ? nil : super.hitTest(point) }

    /// A click the panel left alone comes here too, from the view it landed on.
    override func mouseDown(with event: NSEvent) {
        guard let superview, hitTest(superview.convert(event.locationInWindow, from: nil)) === self else { return }
        onBackdropClick()
    }

    /// What is under the backdrop does not scroll.
    override func scrollWheel(with event: NSEvent) {}

    /// Shows `panel` as `overlay`, in place of what showed, and gives it the keyboard.
    func show(_ overlay: ShellOverlay, _ panel: OverlayPanel) {
        hide()
        let plate = ShellPlate(panel.view)
        plate.setAccessibilityElement(true)
        plate.setAccessibilityRole(.group)
        plate.setAccessibilityIdentifier(panel.id)
        plate.setAccessibilityLabel(panel.title)
        plate.setAccessibilityModal(true)
        plate.translatesAutoresizingMaskIntoConstraints = false
        addSubview(plate)
        let width = plate.widthAnchor.constraint(equalToConstant: panel.width)
        width.priority = .required - 1
        let side = panel.hangsAt.map { plate.leadingAnchor.constraint(equalTo: leadingAnchor, constant: $0) }
            ?? plate.centerXAnchor.constraint(equalTo: centerXAnchor)
        side.priority = .defaultHigh
        let margin: CGFloat = panel.hangsAt == nil ? 20 : 8
        NSLayoutConstraint.activate([
            width, side,
            plate.topAnchor.constraint(equalTo: topAnchor, constant: panel.top),
            plate.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: margin),
            plate.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -margin),
            plate.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, multiplier: 0.75),
        ])
        self.plate = plate
        shown = overlay
        dims = panel.dims
        window?.makeFirstResponder(panel.focus ?? panel.view)
        plate.layer?.appear(from: CATransform3DMakeTranslation(0, -3, 0), seconds: DesignTokens.Motion.selectSeconds)
    }

    /// Takes away what shows. The keyboard is the window's when this returns.
    func hide() {
        guard let plate else { return }
        layer?.fadeOut(pictureOf: plate, over: dims ? backdrop : nil, seconds: DesignTokens.Motion.selectSeconds)
        self.plate = nil
        shown = .none
        dims = false
        window?.takeKeyboardBack()
        plate.removeFromSuperview()
    }
}

extension CALayer {
    private static var movesLittle: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    @MainActor private static var ease: CAMediaTimingFunction {
        let (a, b, c, d) = DesignTokens.Motion.easeCubic
        return CAMediaTimingFunction(controlPoints: Float(a), Float(b), Float(c), Float(d))
    }

    /// Comes in from `start`, where its place and its clicks already are the final ones.
    @MainActor func appear(from start: CATransform3D, seconds: Double) {
        guard !Self.movesLittle else { return }
        let fade = CABasicAnimation(keyPath: "opacity"), move = CABasicAnimation(keyPath: "transform")
        fade.fromValue = 0
        move.fromValue = start
        let both = CAAnimationGroup()
        both.animations = [fade, move]
        both.duration = seconds
        both.timingFunction = Self.ease
        add(both, forKey: "appear")
    }

    /// Leaves a picture of `view`, a subview of this layer's view, that fades out over `color`.
    @MainActor func fadeOut(pictureOf view: NSView, over color: CGColor?, seconds: Double) {
        guard !Self.movesLittle, view.window?.isVisible == true,
              let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: picture)
        let whole = CALayer(), image = CALayer()
        whole.frame = bounds
        whole.backgroundColor = color
        image.frame = view.frame
        image.contents = picture.cgImage
        whole.addSublayer(image)
        insertSublayer(whole, at: 0)
        CATransaction.begin()
        CATransaction.setCompletionBlock { whole.removeFromSuperlayer() }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = seconds
        fade.timingFunction = Self.ease
        whole.opacity = 0
        whole.add(fade, forKey: "fade")
        CATransaction.commit()
    }
}
