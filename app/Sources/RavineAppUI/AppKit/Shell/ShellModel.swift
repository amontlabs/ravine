import AppKit
import RavineAppCore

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

    /// Closes the topmost thing Escape closes. Whether there was one.
    func unwind() -> Bool {
        let host = shell.currentDockHost(for: store), before = shell.overlay
        let isOpened = store.activeComputerId.map { id in
            shell.isInspectorOpen(computer: id, lens: store.lens(of: id)) || !store.scope(of: id).isLive
        } ?? false
        guard before != .none || shell.pendingConfirmation != nil || shell.dock(for: host) != nil || isOpened else { return false }
        shell.unwindEscape(in: store)
        AppKitTracer.shared.noteEscape(before: before, after: shell.overlay)
        return true
    }
}

/// A part of the window over the model.
class ModelPane: FollowingPane {
    let model: ShellModel

    init(_ model: ShellModel, background: Paint? = nil) {
        self.model = model
        super.init(background: background)
    }
}

/// Reads what is new in the records of the computers of `store` while `isShown`, and lets their apertures
/// age.
@MainActor
func followRecords(
    _ store: @escaping @MainActor () -> RavineStore, isShown: @escaping @MainActor () -> Bool
) -> [Task<Void, Never>] {
    struct Read: Equatable { let store: ObjectIdentifier, epoch: UInt64, isLive: Bool }
    return [
        followTask { Read(store: ObjectIdentifier(store()), epoch: store().epoch, isLive: store().connectionState.isLive) } _: { _ in
            await FleetFollow.follow(store: store(), while: isShown)
        },
        followTask { FleetFollow.apertureClockKey(store: store()) } _: { _ in
            let store = store()
            guard let next = FleetFollow.nextApertureChange(store: store) else { return }
            let wait = max(0, TimelineAxis.span(GrainBenchClock.nowNs(), next)) / 1_000_000_000
            guard (try? await Task.sleep(for: .seconds(wait + 0.01))) != nil else { return }
            let now = GrainBenchClock.nowNs()
            for computer in store.fleetSummary.computers where store.feed(computer.id).aperture.nextChangeNs.map({ $0 <= now }) == true {
                store.refreshApertureClock(computer: computer.id, nowNs: now)
            }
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
    func show(_ computer: FleetComputerSummary?, in store: RavineStore) -> [String] {
        let held = computer.map { store.heldRequests[$0.id, default: 0] } ?? 0, links = computer?.waitingLinkCount ?? 0
        waiting.text = "\(held + links)"
        waiting.isHidden = held + links == 0
        gap.isHidden = computer?.hasRecentGap != true
        damaged.isHidden = computer?.hasVerifyFailure != true
        isHidden = waiting.isHidden && gap.isHidden && damaged.isHidden
        return [
            waiting.isHidden ? nil : WaitingWords.of(held: held, links: links), gap.isHidden ? nil : "Record gap near the end",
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
