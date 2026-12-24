import AppKit
import RavineAppCore
import RavineClient

/// Every computer of the server shown, hung under the name of the one on screen: those that need the
/// owner first, then the ones being made, then the way to a new one. The arrows move, Return opens.
final class Switcher: ShellPane {
    static let width: CGFloat = 300
    private static let rowHeight = DesignTokens.Layout.rowHeight

    private let header = ShellTag()
    private let rows = NSStackView(down: [], spacing: 0)
    private let new = ShellButton(.row)
    private lazy var scroll = ShellScroll(rows, cap: 12 * Self.rowHeight)
    private var buttons = ShellRows<UInt64, ShellButton>()
    private var ghosts = ShellRows<Making, NSView>()
    /// The row the arrows are on.
    private(set) var cursor: SwitcherCursor? { didSet { if cursor != oldValue { needsUpdateConstraints = true } } }

    /// How the window shows it, its left edge at `x`.
    static func panel(_ model: ShellModel, at x: CGFloat) -> OverlayPanel {
        OverlayPanel(
            view: Switcher(model), title: "Computers", id: RavineAccessibilityID.switcherList, width: width,
            top: DesignTokens.Layout.titlebarHeight + 4, dims: false, hangsAt: x)
    }

    init(_ model: ShellModel) {
        super.init(model, fill: .e3)
        new.spacing = 9
        new.pieces = [
            .symbol("plus", 10, .shell(.ink2)), .text("New computer…", RavineFonts.nsFont(size: 12.5, weight: .medium), .shell(.ink)),
            .gap, .text("⌘N", RavineFonts.monoNSFont(size: 11), .shell(.ink3)),
        ]
        new.setAccessibilityLabel("New computer")
        new.onPress = { model.shell.open(.newComputer) }
        NSStackView(down: [header, scroll, ShellBlock(.line, height: 1), new], spacing: 4)
            .pinShell(in: self, insets: NSEdgeInsets(top: 8, left: 4, bottom: 4, right: 4))
        header.heightAnchor.constraint(equalToConstant: 18).isActive = true
        cursor = model.store.activeComputerId.map(SwitcherCursor.computer)
    }

    private var peers: [FleetComputerSummary] {
        PeerSwitcherLayer.orderedPeers(model.store.fleetSummary.computers, held: model.store.heldRequests)
    }

    override func refresh() {
        let store = model.store, peers = peers
        let caps = RavineFonts.nsFont(size: DesignTokens.FontSize.micro, weight: .semibold)
        header.pieces = [.space(3), .text("COMPUTERS", caps, .shell(.ink3)), .text("\(peers.count)", caps, .shell(.ink3))]
        // A computer dropped while the list shows leaves nothing for Return to open.
        cursor = cursor?.reconciled(with: peers.map(\.id))
        rows.arrange(buttons.keep(peers.map(\.id), make: row) + ghosts.keep(making, make: ghost))
        for computer in peers { buttons[computer.id].map { show(computer, on: $0, store) } }
        scroll.isHidden = rows.arrangedSubviews.isEmpty
        new.isOn = cursor == .newComputer
    }

    private func row(_ id: UInt64) -> ShellButton {
        let button = ShellButton(.row) { [weak self] in self?.open(id) }
        button.spacing = 9
        return button
    }

    private func show(_ computer: FleetComputerSummary, on button: ShellButton, _ store: RavineStore) {
        let isCurrent = computer.id == store.activeComputerId
        let held = store.heldRequests[computer.id, default: 0], waiting = held + computer.waitingLinkCount
        var pieces: [ShellPiece] = [
            .aperture(ShellAperture.model(computer, waiting: nil, in: store)),
            .text(computer.name, RavineFonts.nsFont(size: 12.5, weight: isCurrent ? .semibold : .medium), .shell(.ink)),
            .text("\(computer.stateWordBesideMark) · \(computer.networkMode.rawValue)", RavineFonts.monoNSFont(size: 11.5), .shell(.ink3)),
            .gap,
        ]
        var said = [computer.name, computer.stateWord, computer.networkMode.rawValue]
        if waiting > 0 {
            pieces.append(.tag("\(waiting)", .shell(.amber), wash: .shell(.amberWash)))
            said.append(WaitingWords.of(held: held, links: computer.waitingLinkCount))
        }
        if computer.hasRecentGap {
            pieces.append(.tag("gap", .shell(.amber)))
            said.append("Record gap near the end")
        }
        if computer.hasVerifyFailure {
            pieces.append(.tag("!", .shell(.carmine), wash: .shell(.carmineWash)))
            said.append("Record damaged")
        }
        button.pieces = pieces
        button.isOn = cursor == .computer(computer.id)
        button.toolTip = said.dropFirst().joined(separator: ", ")
        button.setAccessibilityLabel(said.joined(separator: ", "))
        button.setAccessibilitySelected(isCurrent)
    }

    // MARK: Computers being made

    private struct Making: Hashable {
        let action: ActionID, name: String, detail: String, progress: String
    }

    private var making: [Making] {
        model.store.actions.underWay.compactMap { action in
            switch action.intent {
            case .setUpComputer(let name, _):
                Making(action: action.id, name: name, detail: "new", progress: DesignCopy.Progress.setUp + "…")
            case .forkComputer(let source, let checkpoint, let name):
                Making(
                    action: action.id, name: name,
                    detail: "fork of \(model.store.computerName(source) ?? "#\(source)") #\(checkpoint)",
                    progress: DesignCopy.Progress.fork + "…")
            default: nil
            }
        }
    }

    private func ghost(_ making: Making) -> NSView {
        let name = NSTextField.shell(RavineFonts.nsFont(size: 12.5, weight: .medium), .ink2)
        let detail = NSTextField.shell(RavineFonts.monoNSFont(size: 11.5), .ink3)
        let progress = NSTextField.shell(RavineFonts.monoNSFont(size: 10.5), .ink3)
        for (label, text) in [(name, making.name), (detail, making.detail), (progress, making.progress)] { label.say(text) }
        name.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let row = GhostRow(across: [ShellSpinner(), name, detail, NSView(), progress], spacing: 9)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 9)
        row.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
        return row
    }

    // MARK: Keys

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let ids = peers.map(\.id)
        switch event.keyCode {
        case 125: move(1, ids)
        case 126: move(-1, ids)
        case 36, 76:
            switch cursor {
            case .computer(let id) where ids.contains(id): open(id)
            case .newComputer: model.shell.open(.newComputer)
            default: break
            }
        default: super.keyDown(with: event)
        }
    }

    private func move(_ delta: Int, _ ids: [UInt64]) {
        cursor = SwitcherCursor.move(cursor, delta: delta, in: ids)
        if case .computer(let id) = cursor, let button = buttons[id] { button.scrollToVisible(button.bounds) }
    }

    private func open(_ id: UInt64) {
        model.shell.closeSwitcher()
        model.store.openComputer(id)
    }
}

/// A computer that is not there yet: its outline is dashed until the engine has made it.
private final class GhostRow: NSStackView {
    override func draw(_ dirtyRect: NSRect) {
        let radius = DesignTokens.Radius.badge
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 2.5), xRadius: radius, yRadius: radius)
        outline.setLineDash([3, 2], count: 2, phase: 0)
        NSColor.shell(.ink3).setStroke()
        outline.stroke()
    }
}
