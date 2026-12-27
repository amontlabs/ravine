import AppKit
import RavineAppCore
import RavineClient

/// Every computer of the server shown, hung under the name of the one on screen: those that need the
/// owner first, then the ones being made, then the way to a new one. The arrows move, Return opens.
final class Switcher: ModelPane {
    static let width: CGFloat = 300

    private let count = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.micro, weight: .medium)
    private let peerRows = Stack.column(spacing: 0), madeRows = Stack.column(spacing: 0)
    private let new = RowButton([
        Glyph("plus", size: 10), OpticalLabel("New computer…", size: 12.5, weight: .medium), Stack.gap(), OpticalLabel("⌘N", .ink3, face: .mono, size: 11),
    ], label: "New computer")
    private lazy var scroll = OpticalScroll(Stack.column([peerRows, madeRows], spacing: 0), cap: 12 * DesignTokens.Layout.rowHeight)
    /// The row the arrows were put on.
    private var picked: SwitcherCursor? { didSet { if picked != oldValue { needsUpdateConstraints = true } } }

    /// How the window shows it, its left edge at `x`.
    static func panel(_ model: ShellModel, at x: CGFloat) -> OverlayPanel {
        OverlayPanel(
            view: Switcher(model), title: "Computers", id: RavineAccessibilityID.switcherList, width: width,
            top: DesignTokens.Layout.titlebarHeight + 4, dims: false, hangsAt: x)
    }

    init(_ model: ShellModel) {
        super.init(model, background: .e3)
        new.onPress = { model.shell.open(.newComputer) }
        let head = Stack.bar([OpticalLabel.heading("Computers"), count])
        head.edgeInsets = NSEdgeInsets(top: 0, left: 9, bottom: 0, right: 9)
        head.fix(height: 18)
        pin(Stack.column([head, scroll, OpticalDivider(), new], spacing: 4), insets: NSEdgeInsets(top: 8, left: 4, bottom: 4, right: 4))
        picked = model.window.activeComputerId.map(SwitcherCursor.computer)
    }

    private var peers: [FleetComputerSummary] {
        Switcher.orderedPeers(model.bridge.fleetSummary.computers, held: model.bridge.heldRequests(on: model.host))
    }

    /// The row the arrows are on. A computer dropped while the list shows leaves nothing for Return to open.
    var cursor: SwitcherCursor? { picked?.reconciled(with: peers.map(\.id)) }

    override func update() {
        let bridge = model.bridge, window = model.window, host = model.host, peers = peers, cursor = cursor
        count.text = "\(peers.count)"
        peerRows.sync(peers, make: { _ in PeerRow() }, update: { row, computer in
            row.show(computer, in: bridge, window: window, on: host)
            row.isOn = cursor == .computer(computer.id)
            row.onPress = { [weak self] in self?.open(computer.id) }
        })
        madeRows.sync(bridge.actions.underWay.compactMap { MadeRow.Made($0, in: bridge, on: host) }, make: { MadeRow($0) }, update: { _, _ in })
        scroll.isHidden = peers.isEmpty && madeRows.arrangedSubviews.isEmpty
        new.isOn = cursor == .newComputer
    }

    // MARK: Keys

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        guard event.isPlain else { return super.keyDown(with: event) }
        switch event.keyCode {
        case Key.down: move(1)
        case Key.up: move(-1)
        case _ where Key.press.contains(event.keyCode):
            guard !event.isARepeat else { return }
            switch cursor {
            case .computer(let id): open(id)
            case .newComputer: model.shell.open(.newComputer)
            case nil: break
            }
        default: super.keyDown(with: event)
        }
    }

    private func move(_ delta: Int) {
        let ids = peers.map(\.id)
        picked = SwitcherCursor.move(cursor, delta: delta, in: ids)
        guard case .computer(let id) = picked, let at = ids.firstIndex(of: id), peerRows.arrangedSubviews.indices.contains(at) else { return }
        let row = peerRows.arrangedSubviews[at]
        row.scrollToVisible(row.bounds)
    }

    private func open(_ id: UInt64) {
        model.shell.closeSwitcher()
        model.window.openComputer(id, in: model.bridge.projection)
        try? model.window.syncView(to: model.bridge, host: model.host)
    }
}

private final class PeerRow: RowButton {
    private let aperture = ApertureView(side: DesignGeometry.Aperture.titlebarSize)
    private let name = OpticalLabel("", size: 12.5, weight: .medium).holding(.defaultHigh)
    private let state = OpticalLabel("", .ink3, face: .mono, size: 11.5), marks = PeerMarks()

    init() { super.init([aperture, name, state, Stack.gap(), marks]) }

    func show(_ computer: FleetComputerSummary, in bridge: PresenterBridge, window: WindowState, on host: HostID) {
        aperture.apply(ShellAperture.model(computer, waiting: nil, in: bridge, on: host))
        name.text = computer.name
        name.font = Plex.sans(12.5, computer.id == window.activeComputerId ? .semibold : .medium)
        state.text = "\(computer.stateWordBesideMark) · \(computer.networkMode.rawValue)"
        let said = [computer.stateWord, computer.networkMode.rawValue] + marks.show(computer, in: bridge, on: host)
        toolTip = said.joined(separator: ", ")
        setAccessibilityLabel(([computer.name] + said).joined(separator: ", "))
    }
}

/// A computer that is not there yet: its outline is dashed until the engine has made it.
private final class MadeRow: Pane {
    struct Made: Identifiable {
        let id: ActionID, name: String, detail: String, progress: String

        @MainActor init?(_ action: ActionUnderWay, in bridge: PresenterBridge, on host: HostID) {
            id = action.id
            switch action.intent {
            case .setUpComputer(let name, _):
                (self.name, detail, progress) = (name, "new", DesignCopy.Progress.setUp + "…")
            case .forkComputer(let source, let checkpoint, let name):
                (self.name, progress) = (name, DesignCopy.Progress.fork + "…")
                detail = "fork of \(bridge.computerName(source, on: host) ?? "#\(source)") #\(checkpoint)"
            default: return nil
            }
        }
    }

    init(_ made: Made) {
        super.init()
        pin(PlateView(.ghost, radius: DesignTokens.Radius.badge), y: 2)
        pin(Stack.bar([
            Spinner(size: 11), OpticalLabel(made.name, .ink2, size: 12.5, weight: .medium).holding(.defaultHigh),
            OpticalLabel(made.detail, .ink3, face: .mono, size: 11.5),
        ], [OpticalLabel(made.progress, .ink3, face: .mono, size: 10.5)], spacing: 9), x: 9)
        fix(height: DesignTokens.Layout.rowHeight)
    }
}

// MARK: - What needs the owner

extension Switcher {
    /// Sorts computers needing attention (held requests, waiting links, recent end gap, failed verify) first
    /// while preserving relative order inside each group.
    static func orderedPeers(_ peers: [FleetComputerSummary], held: [UInt64: Int] = [:]) -> [FleetComputerSummary] {
        let flagged = peers.filter { isFlagged($0, held: held[$0.id, default: 0]) }
        let quiet = peers.filter { !isFlagged($0, held: held[$0.id, default: 0]) }
        return flagged + quiet
    }

    static func isFlagged(_ computer: FleetComputerSummary, held: Int = 0) -> Bool {
        held > 0 || computer.waitingLinkCount > 0 || computer.hasRecentGap || computer.hasVerifyFailure
    }

    /// How many computers other than `computer` have something that needs the person.
    static func othersWaiting(in bridge: PresenterBridge, excluding computer: UInt64, on host: HostID? = nil) -> Int {
        let held = bridge.heldRequests(on: host)
        let computers = host.flatMap { bridge.host($0)?.summary.computers } ?? bridge.fleetSummary.computers
        return computers.count { $0.id != computer && isFlagged($0, held: held[$0.id, default: 0]) }
    }
}
