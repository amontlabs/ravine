import AppKit
import RavineAppCore
import RavineClient

// The small parts the docks and the Settings window are made of.

// MARK: - Words

/// The title of a section, how many it lists, and what stands at its end.
final class DockTitle: Pane {
    private let counted = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.micro, weight: .medium)

    init(_ title: String, mark: NSView? = nil, trailing: [NSView] = []) {
        super.init()
        pin(Stack.bar([OpticalLabel.heading(title).holding(.defaultHigh), counted, mark].compactMap { $0 }, trailing))
        counted.isHidden = true
    }

    var count: Int? { didSet { counted.say(count.map(WorkbenchFormat.number)) } }
}

// MARK: - Rows

/// One line of a dock's list. It lights up under the pointer, and keeps a Clay edge while something
/// else in the window points at it.
final class DockRow: Pane {
    var isLit = false { didSet { if isLit != oldValue { show() } } }

    private let plate = PlateView(nil)
    private lazy var edge = edgeBar(.clay, x: -8, y: 5)
    private var isHovering = false { didSet { if isHovering != oldValue { show() } } }

    /// `high` is a row of two lines, as high as they are.
    init(_ leading: [NSView], _ trailing: [NSView] = [], high: Bool = false) {
        super.init()
        pin(plate, x: -8)
        let bar = Stack.bar(leading, trailing)
        // A button at the end lines up its symbol, not its plate, with the text above the list.
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
        pin(bar, x: -4, y: high ? 6 : 0)
        if high { heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true } else { fix(height: 30) }
        followPointer()
        show()
    }

    private func show() {
        plate.style = isLit || isHovering ? .flat(.e3) : nil
        edge.isHidden = !isLit
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isHovering = false
    }

    /// The small button that takes the row away. `label` names what it takes; `tip` says it short.
    static func remove(_ label: String = "", tip: String) -> OpticalButton {
        OpticalButton(symbol: "xmark", style: .subtle, compact: true, label: label, tip: tip)
    }
}

/// A change that was sent and is not done yet: dashes, a spinner, and what is under way. It never looks
/// like a row of what the engine holds.
final class DockGhost: Pane {
    private let progress = OpticalLabel("", .ink2, size: Plex.Size.small).holding(.defaultHigh)
    private let subject = OpticalLabel("", .ink2, face: .mono, size: Plex.Size.small - 1, cut: .byTruncatingMiddle)

    init() {
        super.init()
        pin(PlateView(.ghost), x: 0.5)
        pin(Stack.bar([Spinner(size: 11), progress, subject]), x: 8)
        fix(height: 30)
        setGroup(nil)
    }

    fileprivate func show(_ ghost: DockGhosts.Ghost) {
        progress.text = ghost.progress
        subject.text = ghost.subject ?? ""
        setAccessibilityLabel([ghost.progress, ghost.subject].compactMap { $0 }.joined(separator: ", "))
    }
}

/// The changes under way of one list, at its end.
final class DockGhosts: Pane {
    struct Ghost: Equatable {
        /// What is under way, from `DesignCopy.Progress`.
        let progress: String
        /// What it is done to, such as a host. Nil for a change not asked here, whose subject the engine
        /// does not tell.
        var subject: String?
    }

    private struct Place: Identifiable {
        let id: Int
        let ghost: Ghost
    }

    private let rows = Stack.column(spacing: 2)

    init() {
        super.init()
        pin(rows, y: 1)
        isHidden = true
    }

    /// A row holds nothing of its own, so it is known by its place.
    var ghosts: [Ghost] = [] {
        didSet {
            guard ghosts != oldValue else { return }
            rows.sync(ghosts.enumerated().map(Place.init), make: { _ in DockGhost() }, update: { $0.show($1.ghost) })
            isHidden = ghosts.isEmpty
        }
    }
}

// MARK: - Controls

/// One choice among a few that are read as sentences: a ring with a Clay dot in the one that holds, its
/// words, and a line under them.
final class DockChoice: Pressable {
    var isOn = false { didSet { if isOn != oldValue { show() } } }
    /// It was asked and is not in force yet.
    var isBusy = false { didSet { if isBusy != oldValue { show() } } }

    private let ring = CAShapeLayer(), dot = CAShapeLayer()
    private let spinner = Spinner(size: 11)
    private let isCard: Bool

    /// A `card` stands on a plate of its own, edged in Clay when it holds.
    init(_ title: String, why: String? = nil, id: String, card: Bool = false, onPress: (@MainActor () -> Void)? = nil) {
        isCard = card
        super.init(label: title, id: id)
        self.onPress = onPress
        let mark = NSView()
        mark.wantsLayer = true
        mark.fix(width: 14, height: 14)
        for (shape, inset) in [(ring, 0.75), (dot, 4)] {
            shape.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 14, height: 14).insetBy(dx: inset, dy: inset), transform: nil)
            shape.fillColor = nil
            mark.layer?.addSublayer(shape)
        }
        let words = OpticalLabel(title, size: card ? Plex.Size.body : Plex.Size.small, weight: card ? .medium : .regular, lines: 0)
        let more = why.map { OpticalLabel($0, .ink2, size: Plex.Size.small, lines: 0) }
        let said = Stack.column([words, more].compactMap { $0 }, spacing: 2)
        pin(Stack.led(by: mark, height: card ? 18 : 16, [said, spinner], spacing: card ? 10 : 8), x: card ? 10 : 0, y: card ? 8 : 4)
        setAccessibilityRole(.radioButton)
        setAccessibilityHelp(why)
        show()
    }

    override var takesPresses: Bool { super.takesPresses && !isBusy }

    private func show() {
        spinner.isHidden = !isBusy
        setAccessibilityValue(isOn ? 1 : 0)
        setAccessibilitySelected(isOn)
        needsDisplay = true
    }

    override func updateLayer() {
        super.updateLayer()
        ring.strokeColor = (isOn ? Paint.clay : .line2).color.cgColor
        ring.lineWidth = isOn ? 1.5 : 1
        dot.fillColor = isOn ? Paint.clay.color.cgColor : nil
        guard isCard else { return }
        plate.style = .flat(isOn ? .clayWash : phase == .rest ? .e2 : .e3)
        layer?.cornerRadius = DesignTokens.Radius.control
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = (isOn ? Paint.clay : .line).color.cgColor
    }
}

/// Hosts one after the other, a new line started where the next one does not fit.
final class DockPills: Pane {
    /// Takes a host out of the list. Set before the hosts are: a pill has its button only with it.
    var onRemove: (@MainActor (String) -> Void)?
    var hosts: [String] = [] { didSet { if hosts != oldValue { show() } } }

    private lazy var height = heightAnchor.constraint(equalToConstant: 20)

    init() {
        super.init()
        height.isActive = true
        isHidden = true
    }

    private func show() {
        subviews.forEach { $0.removeFromSuperview() }
        for host in hosts {
            addSubview(OpticalPill(host, removeLabel: "Remove \(host)", onRemove: onRemove.map { act in { @MainActor in act(host) } }))
        }
        isHidden = hosts.isEmpty
        needsLayout = true
    }

    override func layout() {
        super.layout()
        var place = NSPoint.zero
        for pill in subviews {
            let size = NSSize(width: min(pill.fittingSize.width, bounds.width), height: 20)
            if place.x > 0, place.x + size.width > bounds.width { place = NSPoint(x: 0, y: place.y + 24) }
            pill.frame = NSRect(origin: place, size: size)
            place.x += size.width + 4
        }
        if height.constant != place.y + 20 { height.constant = place.y + 20 }
    }
}

/// Remembers the last value given, to do something once each time it is another.
struct DockLast<Value: Equatable> {
    private var value: Value?

    /// Whether `next` is another value than the one before it.
    mutating func isNew(_ next: Value) -> Bool {
        guard next != value else { return false }
        value = next
        return true
    }
}
