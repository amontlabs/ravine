import AppKit

/// The Ravine mark, an `r` whose hood holds a core apart: the hood in ink and the core in Clay, from
/// the paths of `DesignGeometry.BrandMark`.
final class BrandMarkView: NSView {
    let side: CGFloat
    /// Whether it stands where there is nothing yet, such as an empty list: its hood is then fainter.
    var isEmpty: Bool { didSet { if isEmpty != oldValue { needsDisplay = true } } }

    init(side: CGFloat = 16, isEmpty: Bool = false) {
        self.side = side
        self.isEmpty = isEmpty
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        // The name of the app is written beside it or on its window.
        setAccessibilityElement(false)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(contrastChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The paths' y runs down.
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let palette = palette(or: nil)
        for (path, token) in [
            (RavineLogoGeometry.outerPath(in: bounds), isEmpty ? Palette.Token.ink3 : .ink),
            (RavineLogoGeometry.innerPath(in: bounds), .clay),
        ] {
            ctx.addPath(path)
            ctx.setFillColor(palette.cgColor(token))
            ctx.fillPath()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    @objc private func contrastChanged() { needsDisplay = true }
}
