import AppKit

/// A view that is built once and kept. `update()` writes what the model says into the subviews, and
/// AppKit calls it again when something `@Observable` it read has changed: it tracks what
/// `updateConstraints()` and `updateLayer()` read, so nothing here subscribes to anything.
///
/// A subclass builds its subviews in `init`, reads its model in `update()` and nowhere else, and
/// sets `needsUpdateConstraints` when a plain property that `update()` reads has changed.
@MainActor
class Pane: NSView {
    /// The color behind the content, or nil for none.
    var background: Paint? {
        didSet { if background != oldValue { needsDisplay = true } }
    }

    init(background: Paint? = nil) {
        self.background = background
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Writes what the model says into the subviews. It changes no model.
    func update() {}

    override class var requiresConstraintBasedLayout: Bool { true }
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateConstraints() {
        update()
        super.updateConstraints()
    }

    /// Layer colors are fixed when they are set, so they are set here, where the view's own
    /// appearance is the current one.
    override func updateLayer() {
        layer?.backgroundColor = background?.color.cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
