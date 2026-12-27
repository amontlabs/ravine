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
    /// Whether a click beside the panel may close it now. Always when nil.
    var canDismiss: (@MainActor () -> Bool)?
}

/// The layer over the window that holds the one panel or list that floats. With none open it is not
/// there for a click, and the view of a panel that closed is gone at once: what fades is a picture on a
/// bare layer, which no click can reach.
final class OverlayHost: Pane {
    /// What it holds, as `ShellState` names it.
    private(set) var shown: ShellOverlay = .none
    private(set) var plate: FloatingCard?
    private var panel: OverlayPanel? { didSet { redraw() } }
    /// A click beside the panel, which may close it.
    var onBackdropClick: @MainActor () -> Void = {}

    override func updateLayer() { layer?.backgroundColor = backdrop }

    private var backdrop: CGColor? { panel?.dims == true ? CGColor(gray: 0, alpha: look.isDark ? 0.30 : 0.12) : nil }

    override func hitTest(_ point: NSPoint) -> NSView? { plate == nil ? nil : super.hitTest(point) }

    /// A click the panel left alone comes here too, from the view it landed on.
    override func mouseDown(with event: NSEvent) {
        guard let superview, hitTest(superview.convert(event.locationInWindow, from: nil)) === self, panel?.canDismiss?() != false else { return }
        onBackdropClick()
    }

    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    /// What is under the backdrop does not scroll.
    override func scrollWheel(with event: NSEvent) {}

    /// Shows `panel` as `overlay`, in place of what showed, and gives it the keyboard.
    func show(_ overlay: ShellOverlay, _ panel: OverlayPanel) {
        hide(animated: false)
        let plate = FloatingCard(panel.view)
        plate.setGroup(panel.id, label: panel.title)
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
        (self.plate, self.panel, shown) = (plate, panel, overlay)
        window?.makeFirstResponder(panel.focus ?? panel.view)
        KeyViewLoop.refresh(in: window)
        plate.layer?.appear(from: CATransform3DMakeTranslation(0, -3, 0), seconds: DesignTokens.Motion.selectSeconds)
    }

    /// Takes away what shows. The keyboard is the window's when this returns. A panel that gives its place to
    /// another leaves nothing to fade under it.
    func hide(animated: Bool = true) {
        guard let plate else { return }
        if animated { layer?.fadeOut(pictureOf: plate, over: backdrop, seconds: DesignTokens.Motion.selectSeconds) }
        (self.plate, panel, shown) = (nil, nil, .none)
        let hostWindow = window
        hostWindow?.takeKeyboardBack()
        plate.removeFromSuperview()
        KeyViewLoop.refresh(in: hostWindow)
    }
}
