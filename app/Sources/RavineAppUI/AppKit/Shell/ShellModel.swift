import AppKit
import RavineAppCore
import RavineClient

/// What every part of the window reads: the servers followed, the one shown and what floats.
@MainActor
final class ShellModel {
    let fleet: FleetStore
    let shell: ShellState
    let tracer: AppKitTracer

    init(fleet: FleetStore, shell: ShellState, tracer: AppKitTracer = .shared) {
        self.fleet = fleet
        self.shell = shell
        self.tracer = tracer
    }

    /// The presenter bridge following every host.
    var bridge: PresenterBridge { fleet.bridge }
    /// The server the window currently shows.
    var host: HostID { fleet.selectedHost }
    /// The per-host window state of the server currently shown.
    var window: WindowState { fleet.selectedWindow }
    /// The presenter's fleet summary for the server currently shown.
    var hostState: PresenterHost? { fleet.hostState(for: host) }

    /// Closes the topmost thing Escape closes. Whether there was one.
    func unwind() -> Bool {
        let dockHost = shell.currentDockHost(for: window), before = shell.overlay
        let isOpened = window.activeComputerId.map { id in
            shell.isInspectorOpen(computer: id, lens: window.lens(of: id)) || !window.scope(of: id).isLive
        } ?? false
        guard before != .none || shell.pendingConfirmation != nil || shell.dock(for: dockHost) != nil || isOpened else { return false }
        shell.unwindEscape(bridge: bridge, window: window, host: host)
        tracer.noteEscape(before: before, after: shell.overlay)
        return true
    }
}

/// A part of the window over the model.
class ModelPane: FollowingPane {
    let model: ShellModel
    /// Called after each `update()`: what the pane shows may be another set of controls.
    var onUpdate: (() -> Void)?

    init(_ model: ShellModel, background: Paint? = nil) {
        self.model = model
        super.init(background: background)
    }

    override func updateConstraints() {
        super.updateConstraints()
        onUpdate?()
    }
}

/// Keeps the presenter polling records across the fleet while `isShown` holds, and advances
/// `FleetFollow.clock` when the next computer aperture on `host()` ages.
@MainActor
func followRecords(
    bridge: @escaping @MainActor () -> PresenterBridge,
    host: @escaping @MainActor () -> HostID = { .local },
    isShown: @escaping @MainActor () -> Bool
) -> [Task<Void, Never>] {
    struct Read: Equatable {
        let bridge: ObjectIdentifier
        let host: HostID
        let isLive: Bool
    }
    struct ClockRead: Equatable {
        let bridge: ObjectIdentifier
        let entries: [FleetFollow.ClockEntry]
    }
    return [
        followTask {
            let current = bridge(), h = host()
            return Read(bridge: ObjectIdentifier(current), host: h, isLive: current.connectionState(on: h).isLive)
        } _: { read in
            let current = bridge()
            await FleetFollow.follow(bridge: current, host: read.host, while: isShown)
        },
        followTask {
            let current = bridge()
            return ClockRead(
                bridge: ObjectIdentifier(current),
                entries: FleetFollow.apertureClockKey(bridge: current, on: host()))
        } _: { _ in
            let current = bridge()
            guard let next = FleetFollow.nextApertureChange(bridge: current, on: host()) else { return }
            let wait = max(0, TimelineAxis.span(GrainBenchClock.nowNs(), next)) / 1_000_000_000
            guard (try? await Task.sleep(for: .seconds(wait + 0.01))) != nil else { return }
            FleetFollow.clock.advance()
        },
    ]
}

// MARK: - Rows the shell lists

/// What needs the owner beside a computer's name in a list: what waits, a gap near the end of its record, and
/// damage to it.
final class PeerMarks: Pane {
    private let waiting = OpticalBadge("", .attention), gap = OpticalBadge("gap", .attention), damaged = OpticalBadge("!", .alert)

    init() {
        super.init()
        pin(Stack.row([waiting, gap, damaged], spacing: 6).hug())
    }

    /// Returns the marks in words.
    @discardableResult
    func show(_ computer: FleetComputerSummary?, in bridge: PresenterBridge, on host: HostID? = nil) -> [String] {
        let held = computer.map { bridge.heldRequests(on: host)[$0.id, default: $0.waitingAskCount] } ?? 0
        let links = computer?.waitingLinkCount ?? 0
        waiting.text = "\(held + links)"
        waiting.isHidden = held + links == 0
        gap.isHidden = computer?.hasRecentGap != true
        damaged.isHidden = computer?.hasVerifyFailure != true
        isHidden = waiting.isHidden && gap.isHidden && damaged.isHidden
        return [
            waiting.isHidden ? nil : WaitingWords.of(held: held, links: links),
            gap.isHidden ? nil : "Record gap near the end",
            damaged.isHidden ? nil : "Record damaged",
        ].compactMap { $0 }
    }
}

/// Controls of a row that programs in a computer can move or bring at any moment. They take a click
/// once the row stood where it is for `RowStanding.wait`, so a click lands on the row it was aimed at
/// or on none. The keyboard and VoiceOver answer the row they are on: they do not wait.
final class StandingControls: Pane {
    let row: Stack
    private var standing = RowStanding()
    private var wake: Task<Void, Never>?

    init(_ views: [NSView] = [], spacing: CGFloat = 6) {
        row = Stack.filled(views, spacing: spacing)
        super.init()
        pin(row)
        row.setHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
    }

    isolated deinit { wake?.cancel() }

    override func hitTest(_ point: NSPoint) -> NSView? { standing.takesClicks() ? super.hitTest(point) : nil }

    /// Whatever moves the row moves it by the frame of a view it is in, or by a scroll.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self)
        wake?.cancel()
        guard window != nil else { return }
        for view in sequence(first: self as NSView, next: \.superview) {
            view.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(mayHaveMoved), name: NSView.frameDidChangeNotification, object: view)
            guard view is NSClipView else { continue }
            view.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(mayHaveMoved), name: NSView.boundsDidChangeNotification, object: view)
        }
        mayHaveMoved()
        waitToStand()
    }

    @objc private func mayHaveMoved() {
        guard let content = window?.contentView else { return }
        // Counted from the top, which a window made taller or shorter leaves where it is.
        let middle = convert(NSPoint(x: bounds.midX, y: bounds.midY), to: content).y
        if standing.drawn(at: content.isFlipped ? middle : content.bounds.height - middle) { waitToStand() }
    }

    private func waitToStand() {
        alphaValue = Metrics.disabledOpacity
        wake?.cancel()
        wake = Task { [weak self] in
            guard let since = self?.standing.since else { return }
            do { try await Task.sleep(until: since + RowStanding.wait, clock: .continuous) } catch { return }
            self?.alphaValue = 1
        }
    }
}
