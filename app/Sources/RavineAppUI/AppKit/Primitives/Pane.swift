import AppKit
import Observation

/// A view that draws itself, and does so again when its look, its screen or its place in a window
/// changes.
class DrawnView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        // Increase Contrast and Reduce Motion change no appearance the app set itself.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(viewDidChangeEffectiveAppearance),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    isolated deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    func redraw() { needsDisplay = true }
    /// Whether another size is another drawing.
    var isDrawnToSize: Bool { true }

    override func setFrameSize(_ size: NSSize) {
        let isNew = size != frame.size
        super.setFrameSize(size)
        if isNew, isDrawnToSize { redraw() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        redraw()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redraw()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        redraw()
    }

    override func viewDidHide() {
        super.viewDidHide()
        redraw()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        redraw()
    }
}

extension NSView {
    /// Whether something in the view may move by itself: it is where it can be seen, and the person did not
    /// ask for less motion.
    var mayMove: Bool {
        window != nil && !isHiddenOrHasHiddenAncestor && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Asks for `mouseEntered` and `mouseExited`, and what else `more` names.
    func followPointer(_ more: NSTrackingArea.Options = [], when: NSTrackingArea.Options = .activeInActiveApp) {
        addTrackingArea(NSTrackingArea(rect: .zero, options: more.union([.mouseEnteredAndExited, .inVisibleRect, when]), owner: self))
    }
}

/// A view that is built once and kept. `update()` writes what the model says into the subviews, and
/// AppKit calls it again when something `@Observable` it read has changed: it tracks what
/// `updateConstraints()` and `updateLayer()` read, so nothing here subscribes to anything.
///
/// A subclass builds its subviews in `init`, reads its model in `update()` and nowhere else, and
/// sets `needsUpdateConstraints` when a plain property that `update()` reads has changed.
@MainActor
class Pane: DrawnView {
    /// The color behind the content, or nil for none.
    var background: Paint? {
        didSet { if background != oldValue { needsDisplay = true } }
    }

    init(background: Paint? = nil) {
        self.background = background
        super.init(frame: .zero)
    }

    /// `content` on a plate of its own.
    convenience init(_ content: NSView, on style: Plate.Style = .flat(.e1), x: CGFloat = 8, y: CGFloat = 8) {
        self.init()
        pin(PlateView(style))
        pin(content, x: x, y: y)
    }

    /// Writes what the model says into the subviews. It changes no model.
    func update() {}
    /// Closes what Escape closes here. Whether there was something: else the key goes on to what is around.
    func takeEscape() -> Bool { false }

    override class var requiresConstraintBasedLayout: Bool { true }
    override var isFlipped: Bool { true }
    override var isDrawnToSize: Bool { false }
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

    override func keyDown(with event: NSEvent) {
        if !Key.isEscape(event) || !takeEscape() { super.keyDown(with: event) }
    }

    /// Escape typed in a field that has no use for it.
    override func cancelOperation(_ sender: Any?) {
        if !takeEscape() { nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender) }
    }
}

/// A pane that also acts: `update()` writes what it shows, and `follow()` is what it does when
/// something changes, for as long as it is in a window.
class FollowingPane: Pane {
    private var follows: [Task<Void, Never>] = []

    /// What the pane does when something changes (`followValue`, `followTask`).
    func follow() -> [Task<Void, Never>] { [] }
    /// The pane came into a window, or left it.
    func mounted(_ isMounted: Bool) {}

    isolated deinit { follows.forEach { $0.cancel() } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        follows.forEach { $0.cancel() }
        follows = window == nil ? [] : follow()
        mounted(window != nil)
        needsUpdateConstraints = true
    }
}

// MARK: - Following a value

/// Calls `act` with what `read` gives, then again on the main actor each time that changed, with the
/// value before it, until the task is cancelled. For what a change does; what a change shows is
/// written in `Pane.update`.
@MainActor
func followValue<Value: Equatable>(
    _ read: @escaping @MainActor () -> Value, _ act: @escaping @MainActor (_ before: Value?, _ now: Value) -> Void
) -> Task<Void, Never> {
    Task { @MainActor in
        var last: Value?
        while !Task.isCancelled {
            let (changes, changed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            let value = withObservationTracking(read) { changed.yield() }
            if value != last {
                act(last, value)
                last = value
            }
            for await _ in changes { break }
        }
    }
}

/// Runs `work` for each new value of `read`, and ends the run for the value before, until it is cancelled.
@MainActor
func followTask<Key: Equatable>(
    _ read: @escaping @MainActor () -> Key, _ work: @escaping @MainActor (Key) async -> Void
) -> Task<Void, Never> {
    Task { @MainActor in
        var run: Task<Void, Never>?
        let follow = followValue(read) { _, key in
            run?.cancel()
            run = Task { await work(key) }
        }
        await withTaskCancellationHandler { await follow.value } onCancel: { follow.cancel() }
        run?.cancel()
    }
}

/// Something shown for a moment, such as that a text was copied. Shown again, its time starts again.
@MainActor
final class Moment {
    private var ends: Task<Void, Never>?

    isolated deinit { ends?.cancel() }

    func show(for time: Duration = .milliseconds(1300), _ start: () -> Void, then end: @escaping @MainActor () -> Void) {
        ends?.cancel()
        start()
        ends = Task { if (try? await Task.sleep(for: time)) != nil { end() } }
    }
}
