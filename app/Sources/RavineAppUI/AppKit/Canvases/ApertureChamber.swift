import AppKit

/// What an aperture's preview holds: the 96 point chamber, the line of the particle under the pointer,
/// and a row for each kind of line, which filters the record to it.
final class ApertureChamber: Pane {
    var onFilterKind: ((ApertureParticleKind) -> Void)?
    var onPointerInside: ((Bool) -> Void)?

    let aperture = ApertureView(side: DesignGeometry.Aperture.popoverSize)
    private(set) var model: ApertureModel
    private let name = OpticalLabel(weight: .semibold), state = OpticalLabel("", .ink2, face: .mono, size: 11.5, weight: .medium)
    private let period = OpticalLabel("", .ink3, size: 11.5)
    private let hint = OpticalLabel("", .ink3, size: 11), line = OpticalLabel("", face: .mono, size: 11, weight: .medium)
    private let well: Pane
    private let rows = ApertureParticleKind.allCases.map { ApertureKindRow($0) }

    init(_ model: ApertureModel) {
        self.model = model
        well = Pane(Stack.column([hint, line], spacing: 0), on: .recessed, x: 8, y: 5)
        super.init()
        well.fix(height: 26)
        for label in [hint, line] { label.heightAnchor.constraint(equalToConstant: 16).isActive = true }
        let words = Stack.column([name, state, period], spacing: 2), kinds = NSView()
        words.setCustomSpacing(3, after: name)
        // The fill of a row reaches past the text on both sides.
        kinds.pin(Stack.column(rows, spacing: 0), x: -8)
        pin(PlateView(.popover, radius: DesignTokens.Radius.popover))
        pin(Stack.column([Stack.filled([aperture, words], spacing: 12), well, kinds], spacing: 8), x: 12, y: 12)
        fix(width: 292)
        aperture.onHoverParticle = { [weak self] in self?.say($0) }
        for row in rows {
            row.onPress = { [weak self] in self?.onFilterKind?(row.kind) }
            row.onHover = { [weak self, weak row] in
                guard let row, let aperture = self?.aperture else { return }
                if row.pointer != nil { aperture.highlightKind = row.kind } else if aperture.highlightKind == row.kind { aperture.highlightKind = nil }
            }
        }
        followPointer()
        say(nil)
        show(model)
    }

    func show(_ model: ApertureModel) {
        self.model = model
        aperture.isInteractive = model.lifecycle == .running || model.isReceipt
        aperture.apply(model)
        name.text = model.computerName
        state.text = model.isReceipt
            ? ["Receipt", model.receiptSpanText ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            : "\(model.stateText) · \(model.boundaryMode.word)"
        period.text = model.isReceipt ? "Frozen span" : model.lifecycle == .running ? "Last 5 min" : "Inactive"
        for row in rows { row.show(model.count(of: row.kind), refused: row.kind == .host ? model.refusedCount : 0) }
        hint.text = model.particles.isEmpty ? "No recent recorded lines" : "Hover a particle to inspect line"
        well.isHidden = !aperture.isInteractive
        setFrameSize(fittingSize)
    }

    /// The line of the particle under the pointer, or what to do to read one.
    private func say(_ hit: ApertureParticleHit?) {
        line.say(hit?.text)
        hint.isHidden = hit != nil
        layoutSubtreeIfNeeded()
    }

    override func mouseEntered(with event: NSEvent) { onPointerInside?(true) }
    override func mouseExited(with event: NSEvent) { onPointerInside?(false) }
}

extension ApertureModel {
    /// What the computer is doing, in the words its state is written in.
    var stateText: String {
        stateWord ?? {
            switch lifecycle {
            case .running: DesignCopy.StateWord.running
            case .paused: DesignCopy.StateWord.paused
            case .stopped: DesignCopy.StateWord.stopped
            case .transitional: DesignCopy.StateWord.starting
            case .notObserved: DesignCopy.StateWord.notObserved
            }
        }()
    }

    /// The aperture in words, for VoiceOver.
    var spoken: String {
        var parts = [computerName, stateText, boundaryMode.word]
        if isWaiting { parts.append("waiting for you") }
        if refusedCount > 0 { parts.append("\(refusedCount) refused") }
        if hasRecentGap { parts.append(DesignCopy.EpistemicBadge.gap.lowercased()) }
        return parts.joined(separator: ", ")
    }
}

/// A kind of line and how many there are, which a press filters the record to.
private final class ApertureKindRow: RowButton {
    let kind: ApertureParticleKind
    private let title: String
    private let refusals = OpticalLabel("", .carmine, face: .mono, size: 12), total = OpticalLabel("", .ink2, face: .mono, size: 12)

    init(_ kind: ApertureParticleKind) {
        self.kind = kind
        title = switch kind {
        case .report: "Reports"
        case .gap: "Gaps"
        default: kind.title
        }
        super.init([OpticalLabel(title, size: 12.5), Stack.gap(), refusals.holding(), total.holding()], height: 26, x: 8, spacing: 4)
        tip = "Show \(title) in Record"
    }

    func show(_ count: Int, refused: Int) {
        total.text = WorkbenchFormat.number(count)
        total.paint = kind == .gap && count > 0 ? .amber : .ink2
        refusals.say(refused > 0 ? "(refused \(WorkbenchFormat.number(refused)))" : nil)
        setAccessibilityLabel("\(title), \(count)" + (refused > 0 ? ", \(refused) refused" : ""))
    }
}

// MARK: - Panel

/// The chamber in a panel over the window of its aperture, held whole inside that window. While it is
/// pinned a backdrop covers the window under it, so a press elsewhere closes it.
@MainActor
final class AperturePreview {
    let panel: NSPanel
    let chamber: ApertureChamber
    private weak var aperture: ApertureView?
    private var backdrop: PreviewBackdrop?
    var isPinned: Bool { backdrop != nil }

    /// The room of the plate's shadow around the chamber.
    private static let bleed: CGFloat = 48

    init(_ model: ApertureModel, beside aperture: ApertureView, in window: NSWindow) {
        self.aperture = aperture
        chamber = ApertureChamber(model)
        chamber.setFrameOrigin(NSPoint(x: Self.bleed, y: Self.bleed))
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = true
        panel.appearance = aperture.effectiveAppearance
        panel.level = window.level
        panel.setAccessibilityIdentifier("ravine.aperture.preview")
        panel.contentView = NSView()
        panel.contentView?.addSubview(chamber)
        place()
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
    }

    func show(_ model: ApertureModel) {
        chamber.show(model)
        place()
    }

    func pin(onPressElsewhere close: @escaping () -> Void) {
        guard backdrop == nil, let content = aperture?.window?.contentView else { return }
        let backdrop = PreviewBackdrop(frame: content.bounds)
        backdrop.autoresizingMask = [.width, .height]
        backdrop.aperture = aperture
        backdrop.onPress = close
        content.addSubview(backdrop)
        self.backdrop = backdrop
    }

    func close() {
        backdrop?.removeFromSuperview()
        backdrop = nil
        panel.parent?.removeChildWindow(panel)
        panel.close()
        panel.contentView = nil
    }

    /// Under the aperture where there is room, else over it.
    private func place() {
        guard let aperture, let window = aperture.window else { return }
        let size = chamber.frame.size, margin: CGFloat = 8, inside = window.frame.insetBy(dx: margin, dy: margin)
        let anchor = window.convertToScreen(aperture.convert(aperture.bounds, to: nil))
        let left = min(max(anchor.minX, inside.minX), inside.maxX - size.width)
        let under = anchor.minY - 4 - size.height
        let bottom = under >= inside.minY ? under : max(inside.minY, min(anchor.maxY + 4, inside.maxY - size.height))
        panel.setFrame(
            CGRect(origin: CGPoint(x: left.rounded(), y: bottom.rounded()), size: size).insetBy(dx: -Self.bleed, dy: -Self.bleed),
            display: true)
    }
}

/// Covers a window while a preview is pinned over it. A press closes the preview, then goes on to what it
/// hit; one on what is seen of the aperture is the aperture's.
final class PreviewBackdrop: NSView {
    fileprivate weak var aperture: NSView?
    fileprivate var onPress: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let aperture, let superview else { return super.hitTest(point) }
        let seen = aperture.visibleRect.intersection(aperture.bounds)
        return seen.contains(aperture.convert(point, from: superview)) ? nil : super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { passOn(event) }
    override func rightMouseDown(with event: NSEvent) { passOn(event) }

    private func passOn(_ event: NSEvent) {
        let window = window
        onPress?()
        window?.sendEvent(event)
    }
}
