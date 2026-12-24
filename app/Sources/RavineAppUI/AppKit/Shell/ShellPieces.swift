import AppKit
import Observation
import RavineAppCore

// The small parts the window's bars, strips and lists are made of.

/// What every part of the window reads: the servers followed, the one shown and what floats.
@MainActor
final class ShellModel {
    let fleet: FleetStore
    let shell: ShellState

    init(fleet: FleetStore, shell: ShellState) {
        self.fleet = fleet
        self.shell = shell
    }

    /// The store of the server the window shows.
    var store: RavineStore { fleet.selectedStore }
    var host: HostID { fleet.selectedHost }
}

/// Calls `act` with what `read` gives, then again on the main actor each time that changed, with the
/// value before it, until the task is cancelled. For what a change does; what a change shows is
/// written in `ShellPane.refresh`.
@MainActor
func followShell<Value: Equatable>(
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

// MARK: - Color and type

extension NSColor {
    /// A color of the app that follows the appearance and the contrast of the view it is drawn in.
    static func shell(_ token: Palette.Token) -> NSColor { shellColors[token] ?? .labelColor }

    private static let shellColors: [Palette.Token: NSColor] = Dictionary(
        uniqueKeysWithValues: Palette.Token.allCases.map { token in
            (token, NSColor(name: nil) { look in
                let match = look.bestMatch(from: [
                    .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
                ])
                return Palette(
                    scheme: match == .darkAqua || match == .accessibilityHighContrastDarkAqua ? .dark : .light,
                    highContrast: match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
                ).nsColor(token)
            })
        })
}

extension NSTextField {
    /// A label of `lines` lines, or of as many as its text takes for 0. It gives way before the
    /// controls beside it.
    static func shell(
        _ font: NSFont, _ ink: Palette.Token = .ink, lines: Int = 1, cut: NSLineBreakMode = .byTruncatingTail
    ) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = font
        label.textColor = .shell(ink)
        label.maximumNumberOfLines = lines
        label.lineBreakMode = lines == 1 ? cut : .byWordWrapping
        label.cell?.truncatesLastVisibleLine = lines > 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    /// Shows `text`, or nothing and no room for it when nil.
    func say(_ text: String?) {
        if isHidden != (text == nil) { isHidden = text == nil }
        if let text, stringValue != text { stringValue = text }
    }
}

// MARK: - Places

extension NSStackView {
    convenience init(across views: [NSView], spacing: CGFloat, align: NSLayoutConstraint.Attribute = .centerY) {
        self.init(views: views)
        self.spacing = spacing
        alignment = align
        orientation = .horizontal
        distribution = .fill
    }

    /// One under the other, each as wide as the stack.
    convenience init(down views: [NSView], spacing: CGFloat, insets: NSEdgeInsets = NSEdgeInsets()) {
        self.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        distribution = .fill
        // As high as its views: what is left of a place goes to the one view made to take it.
        setHuggingPriority(.defaultHigh, for: .vertical)
        self.spacing = spacing
        edgeInsets = insets
        for view in views { addAcross(view) }
    }

    func addAcross(_ view: NSView) {
        addArrangedSubview(view)
        spanAcross(view)
    }

    private func spanAcross(_ view: NSView) {
        // The stack says how wide, never what it holds.
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.widthAnchor.constraint(equalTo: widthAnchor, constant: -edgeInsets.left - edgeInsets.right).isActive = true
    }

    /// Shows `views` in this order, and keeps in place each one that is there already.
    func arrange(_ views: [NSView]) {
        guard arrangedSubviews != views else { return }
        for old in arrangedSubviews where !views.contains(old) { old.leaveShell() }
        for (index, view) in views.enumerated() where arrangedSubviews.dropFirst(index).first !== view {
            let isNew = view.superview !== self
            insertArrangedSubview(view, at: index)
            if isNew { spanAcross(view) }
        }
    }
}

extension NSView {
    func pinShell(in parent: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(self)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: parent.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -insets.bottom),
        ])
    }

    /// Takes the view out of its window. The keyboard goes back to the window first when it was in the
    /// view, so it is never left on a view that is gone.
    func leaveShell() {
        if let window, let holder = window.firstResponder as? NSView, holder.isDescendant(of: self) {
            window.takeKeyboardBack()
        }
        removeFromSuperview()
    }
}

extension NSWindow {
    /// Gives the keyboard to the window itself, also from a field that refuses to end its editing.
    func takeKeyboardBack() {
        if !makeFirstResponder(self) { endEditing(for: nil) }
    }
}

/// The views of a list, each made once and kept for as long as its id is listed.
@MainActor
struct ShellRows<ID: Hashable, Row: NSView> {
    private var views: [ID: Row] = [:]

    /// The view of each of `ids`, in their order. An id listed twice, as a broken server may, has one.
    mutating func keep(_ ids: some Sequence<ID>, make: (ID) -> Row) -> [Row] {
        var kept: [ID: Row] = [:], order: [Row] = []
        for id in ids where kept[id] == nil {
            let row = views[id] ?? make(id)
            kept[id] = row
            order.append(row)
        }
        views = kept
        return order
    }

    subscript(id: ID) -> Row? { views[id] }
}

/// A block of one color: a hairline, or the edge of a row.
final class ShellBlock: NSView {
    var token: Palette.Token { didSet { if token != oldValue { needsDisplay = true } } }

    init(_ token: Palette.Token, width: CGFloat? = nil, height: CGFloat? = nil) {
        self.token = token
        super.init(frame: .zero)
        if let width { widthAnchor.constraint(equalToConstant: width).isActive = true }
        if let height { heightAnchor.constraint(equalToConstant: height).isActive = true }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = NSColor.shell(token).cgColor }

    /// A line of one pixel under `view`, over what it shows.
    static func underline(_ view: NSView) {
        let line = ShellBlock(.line)
        line.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            line.heightAnchor.constraint(equalToConstant: 1 / view.pixelScale),
        ])
    }
}

/// A part of the window over the model. AppKit follows what `refresh` reads of it and runs `refresh`
/// again before the next frame once any of it changed. Out of a window it does nothing.
class ShellPane: NSView {
    let model: ShellModel
    /// The color under the pane; none when nil.
    var fill: Palette.Token? { didSet { if fill != oldValue { needsDisplay = true } } }
    private var follows: [Task<Void, Never>] = []

    init(_ model: ShellModel, fill: Palette.Token? = nil) {
        self.model = model
        self.fill = fill
        super.init(frame: .zero)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// Writes what the pane shows.
    func refresh() {}
    /// What the pane does when something changes, while it is in a window (`followShell`).
    func startFollowing() -> [Task<Void, Never>] { [] }

    override var isFlipped: Bool { true }
    override class var requiresConstraintBasedLayout: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = fill.map { NSColor.shell($0).cgColor } }

    override func updateConstraints() {
        refresh()
        super.updateConstraints()
    }

    /// What a pane shows can go by its width.
    override func setFrameSize(_ size: NSSize) {
        if size.width != frame.width { needsUpdateConstraints = true }
        super.setFrameSize(size)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for task in follows { task.cancel() }
        follows = window == nil ? [] : startFollowing()
        needsUpdateConstraints = true
    }
}

/// Scrolls `document`, and is as high as it up to `cap`.
final class ShellScroll: NSScrollView {
    var cap: CGFloat { didSet { if cap != oldValue { limit.constant = cap } } }
    private lazy var limit = heightAnchor.constraint(lessThanOrEqualToConstant: cap)

    init(_ document: NSView, cap: CGFloat) {
        self.cap = cap
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        let holder = FlippedHolder()
        document.pinShell(in: holder)
        holder.translatesAutoresizingMaskIntoConstraints = false
        documentView = holder
        let whole = heightAnchor.constraint(equalTo: holder.heightAnchor)
        whole.priority = .defaultHigh
        NSLayoutConstraint.activate([
            holder.topAnchor.constraint(equalTo: contentView.topAnchor),
            holder.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            holder.widthAnchor.constraint(equalTo: contentView.widthAnchor),
            whole, limit,
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    private final class FlippedHolder: NSView { override var isFlipped: Bool { true } }
}
