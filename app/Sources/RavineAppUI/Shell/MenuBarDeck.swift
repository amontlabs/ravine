import AppKit
import RavineAppCore
import RavineClient
import SwiftUI

/// The panel under the menu bar item: the connection, what waits for the owner (this Mac's
/// browser links with their two answers, then a line for each server with what else waits
/// there), every computer with what can be done to it without the window, and the way to the
/// window.
struct MenuBarDeck: View {
    let store: RavineStore
    let fleet: FleetStore
    let shell: ShellState
    /// Whether the panel is on screen: its view may outlive its closing.
    @State private var isShown: Bool

    @Environment(\.openWindow) private var openWindow
    @Environment(\.palette) private var palette

    init(store: RavineStore, fleet: FleetStore, shell: ShellState, isShown: Bool = false) {
        self.store = store
        self.fleet = fleet
        self.shell = shell
        _isShown = State(initialValue: isShown)
    }

    private static let width: CGFloat = 340
    private static let linkLimit = 4
    /// The most the links take together: the panel does not scroll, and the computers and Quit stand under them.
    private static let linksHeight: CGFloat = 300
    /// The most of a link written whole that shows at once.
    fileprivate static let linkHeight: CGFloat = 120
    private static let computerLimit = 8

    var body: some View {
        let peers = store.fleetSummary.computers
        let waiting = MenuBarWaiting(fleet: fleet)
        let links = waiting.links, places = waiting.places

        VStack(alignment: .leading, spacing: 0) {
            connection
            Hairline()

            if !links.isEmpty || !places.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader("Waiting for you", color: palette.amberText)
                    if !links.isEmpty {
                        CappedScroll(maxHeight: Self.linksHeight) {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(links.prefix(Self.linkLimit), id: \.id) { link in
                                    DeckLinkRow(store: store, link: link)
                                }
                            }
                        }
                    }
                    if links.count > Self.linkLimit {
                        Button("\(links.count - Self.linkLimit) more in Overview") { openOverview() }
                            .buttonStyle(.plain)
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink2)
                    }
                    ForEach(places) { place in
                        Button { openOverview(on: place.host) } label: {
                            HStack(spacing: 8) {
                                Text(verbatim: place.text)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink)
                        .help("Answer in Overview")
                    }
                }
                .padding(12)
                Hairline()
            }

            computers(peers, waiting: waiting)
            Hairline()

            HStack(spacing: 4) {
                ActionButton(title: "Overview", role: .ghost, size: .compact) { openOverview() }
                Spacer(minLength: 8)
                ActionButton(title: "Open Ravine", role: .ghost, size: .compact) {
                    RavineMainWindow.bringForward(openWindow)
                }
                ActionButton(title: "Quit Ravine", role: .ghost, size: .compact) {
                    NSApp.terminate(nil)
                }
            }
            .padding(6)
        }
        .frame(width: Self.width)
        .background(palette.e2)
        // The window reads the records of the server it shows, and only while it is on screen: what
        // this panel says of this Mac's computers is read, and ages, from here.
        .background { FleetApertureClockObserver(store: store) }
        .background { WindowShownReader { isShown = $0 } }
        .task(id: FleetPollKey(epoch: store.epoch, isLive: store.connectionState.isLive, isShown: isShown)) {
            guard isShown else { return }
            await FleetFollow.follow(store: store) { true }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.menuBarDeck)
        .accessibilityLabel("Ravine")
    }

    private var connection: some View {
        let disconnected: Bool = if case .disconnected = store.connectionState { true } else { false }

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ConnectionDot(connection: store.connectionMark)
                Text(store.connectionMark.title)
                    .font(.ravine(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 8)
                if disconnected {
                    ActionButton(title: "Reconnect now", symbol: "arrow.clockwise", size: .compact) {
                        store.reconnectNow()
                    }
                } else if !store.connectionState.isLive {
                    BusySpinner(size: 10, color: palette.ink2)
                }
            }
            if !store.connectionState.isLive {
                Text(store.connectionState.userMessage)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private func computers(_ peers: [FleetComputerSummary], waiting: MenuBarWaiting) -> some View {
        if store.projection == nil {
            Text("Ravine is waiting for the engine.")
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
                .padding(12)
        } else if peers.isEmpty {
            HStack {
                Text("No computers yet.")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 8)
                ActionButton(title: "New computer", symbol: "plus", size: .compact) {
                    fleet.select(host: .local)
                    RavineMainWindow.bringForward(openWindow)
                    shell.open(.newComputer)
                }
            }
            .padding(12)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Self.ordered(peers, held: waiting.held).prefix(Self.computerLimit), id: \.id) { computer in
                    DeckComputerRow(
                        store: store, computer: computer, held: waiting.held[computer.id, default: 0],
                        links: waiting.links.count { $0.computer == computer.id }
                    ) {
                        shell.close()
                        fleet.select(host: .local)
                        store.openComputer(computer.id)
                        RavineMainWindow.bringForward(openWindow)
                    }
                }
                if peers.count > Self.computerLimit {
                    Button("\(peers.count - Self.computerLimit) more in Overview") { openOverview() }
                        .buttonStyle(.plain)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .frame(height: Metrics.regularHeight)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 4)
        }
    }

    /// Those that need you first, each group in its own order: the panel lists only the first few,
    /// and may be all that is open.
    static func ordered(_ peers: [FleetComputerSummary], held: [UInt64: Int]) -> [FleetComputerSummary] {
        func needsYou(_ c: FleetComputerSummary) -> Bool {
            held[c.id, default: 0] > 0 || c.waitingLinkCount > 0 || c.pauseCause != nil
        }
        return peers.filter(needsYou) + peers.filter { !needsYou($0) }
    }

    private func openOverview(on host: HostID = .local) {
        shell.close()
        fleet.select(host: host)
        fleet.store(for: host)?.showOverview()
        RavineMainWindow.bringForward(openWindow)
    }
}

/// A browser link a program inside a computer asks to open, with its two answers. It reads the
/// answer from the store, as Overview's row does: both show the same answer under way, and why
/// the last one was not done is said under it, since the window that shows notices may be
/// closed.
private struct DeckLinkRow: View {
    let store: RavineStore
    let link: LinkRow

    @Environment(\.palette) private var palette

    var body: some View {
        let computer = store.projection?.computer(link.computer)
        // The same check as Overview's, so a lookalike host is never shown as the host.
        let host = LinkHost.plain(of: link.url)
        let live = store.connectionState.isLive
        let answer = LinkAnswer(store: store, link: link.id)
        let history = store.projection?.history

        HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(palette.amber)
                .frame(width: 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    StatusBadge(text: computer?.name ?? "Computer \(link.computer)")
                    if let host {
                        Text(verbatim: host)
                            .font(.ravineMono(.small, weight: .medium))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        StatusBadge(text: DesignCopy.EpistemicBadge.noPlainHost, tone: .attention, mono: false)
                    }
                    if let query = LinkHost.querySummary(of: link.url) {
                        Text(verbatim: "\(query.byteLength) B")
                            .font(.ravineMono(.micro))
                            .foregroundStyle(palette.ink3)
                            .lineLimit(1)
                    }
                }
                if let query = LinkHost.querySummary(of: link.url), !query.decoded.isEmpty {
                    Text(verbatim: query.decoded)
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .help(query.decoded)
                }
                if host == nil {
                    CappedScroll(maxHeight: MenuBarDeck.linkHeight) {
                        Text(verbatim: link.url)
                            .font(.ravineMono(.small))
                            .foregroundStyle(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .help(link.url)
                } else {
                    Text(verbatim: link.url)
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(link.url)
                }
                if let problem = answer.problem {
                    Text(problem)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.crimsonText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    ActionButton(title: "Deny", size: .compact, isBusy: answer.underWay == .denyLink) {
                        store.submit(.denyLink(link: link.id), history: history)
                    }
                    .disabled(answer.isDisabled(live: live))
                    ActionButton(
                        title: "Open in browser", role: host == nil ? .secondary : .amber, size: .compact,
                        isBusy: answer.underWay == .approveLink
                    ) {
                        store.submit(.approveLink(link: link.id), history: history)
                    }
                    .disabled(answer.isDisabled(live: live))
                }
                .clicksOnceStanding()
                .padding(.top, 2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }
}

/// One computer in the menu bar panel: its state, its name, its network mode, the actions its
/// state allows while the engine is connected, and a button that shows it in the window. A
/// destructive action asks in the row before anything is sent.
private struct DeckComputerRow: View {
    let store: RavineStore
    let computer: FleetComputerSummary
    /// How many of its requests and links wait for an answer that can be given now.
    let held: Int
    let links: Int
    let open: @MainActor () -> Void

    /// The destructive action that waits for a confirmation in this row.
    @State private var confirming: DestructiveConfirmation?
    @Environment(\.palette) private var palette

    var body: some View {
        let id = computer.id
        let busy = store.computerIsHeld(id)
        let asking = confirming.flatMap { $0.holds(in: store) ? $0 : nil }

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                HStack(spacing: 8) {
                    ShellAperture(store: store, computer: computer, waiting: held + links)
                    Text(computer.name)
                        .font(.ravine(.body, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    ComputerAlertChips(alerts: OverviewLaneAlerts(summary: computer, held: held, links: links).alerts)
                }
                Spacer(minLength: 8)
                HStack(spacing: 2) {
                    if busy {
                        EngineBusyMark(connected: store.connectionState.isConnected, size: 10, color: palette.ink2)
                            .frame(width: Metrics.compactHeight, height: Metrics.compactHeight)
                            .help(store.projection?.computer(id).map(store.computerBusyTitle) ?? "Changing computer")
                    } else if store.connectionState.isLive, asking == nil {
                        switch computer.state {
                        case .stopped:
                            action("play", .start(computer: id))
                        case .running:
                            action("pause", .pause(computer: id))
                        case .paused:
                            action("play", .resume(computer: id))
                        case .notObserved, .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
                            EmptyView()
                        }
                        if computer.state.canStop { action("stop", .stop(computer: id)) }
                    }
                    IconButton(symbol: "macwindow", title: "Open in window", compact: true) { open() }
                }
                // The computers change place as their programs ask for something.
                .clicksOnceStanding()
            }
            .frame(height: Metrics.regularHeight)
            if let asking {
                confirmation(asking)
            } else if let problem = store.lastProblem(.computer(id)) {
                // Why the last change of its state was not done: the window that shows notices
                // may be closed.
                Text(problem)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.crimsonText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 4)
            } else if computer.pauseCause != nil {
                // Nobody asked for this pause, and the window that shows its notice may be closed.
                Text(computer.stateWord)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .padding(.bottom, 4)
            }
        }
        // A confirmation goes once the computer can no longer take it: it changed state, is
        // held, or the engine has another history.
        .onChange(of: asking == nil) { _, gone in
            if gone { confirming = nil }
        }
    }

    private func action(_ symbol: String, _ action: UserAction) -> some View {
        let history = store.projection?.history
        return IconButton(symbol: symbol, title: "\(action.kind.title) \(computer.name)", compact: true) {
            if action.kind.isDestructive {
                confirming = DestructiveConfirmation(kind: action.kind, computer: computer.id, history: history)
            } else {
                store.submit(action, history: history)
            }
        }
    }

    private func confirmation(_ asking: DestructiveConfirmation) -> some View {
        HStack(spacing: 6) {
            Text(asking.kind.consequence ?? "\(asking.kind.title) \(computer.name)?")
                .font(.ravine(.small))
                .foregroundStyle(palette.crimsonText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            ActionButton(title: "Cancel", size: .compact) { confirming = nil }
                .keyboardShortcut(.cancelAction)
            ActionButton(title: asking.kind.title, role: .destructive, size: .compact) {
                confirming = nil
                guard asking.holds(in: store) else { return }
                asking.send(in: store)
            }
        }
        .clicksOnceStanding()
        .padding(.bottom, 4)
    }
}

/// Tells each time the window it is in comes on screen, and each time it goes.
private struct WindowShownReader: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> Reader { Reader(onChange: onChange) }
    func updateNSView(_ view: Reader, context: Context) { view.onChange = onChange }

    final class Reader: NSView {
        var onChange: @MainActor (Bool) -> Void
        private var last = false

        init(onChange: @escaping @MainActor (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            guard let window else { return }
            NotificationCenter.default.addObserver(
                self, selector: #selector(tell), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            tell()
        }

        @objc private func tell() {
            let shown = window?.occlusionState.contains(.visible) ?? false
            guard shown != last else { return }
            last = shown
            // Not from inside the pass that puts the view in its window.
            Task { @MainActor [onChange] in onChange(shown) }
        }
    }
}
