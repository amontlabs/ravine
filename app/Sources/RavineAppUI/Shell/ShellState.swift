import AppKit
import RavineAppCore
import SwiftUI

/// Which subview of the Servers panel (`ShellPanel.hosts`) is shown.
public enum ServersPanelRoute: Equatable, Sendable {
    case list
    case server(String)
    case add
    case thisMac
}

/// The floating panels of the window. One shows at a time.
enum ShellPanel: Hashable, Sendable {
    case newComputer
    case jumpTo
    /// Every extension the engine holds: inspect, import, install, disable, enable, remove.
    case extensions
    /// The servers the app follows: list, one server, Add server, and This Mac.
    case hosts
}

/// What floats over the stage: nothing, the list of every computer, or one panel. One value
/// holds it, so a panel and the list can never show together.
enum ShellOverlay: Equatable, Sendable {
    case none
    /// The list of every computer, hung under the computer breadcrumb.
    case switcher
    case panel(ShellPanel)
}

enum DockHost: Hashable, Sendable {
    case overview
    case computer(UInt64)
}

enum DockContent: Hashable, Sendable {
    case boundary
    case secrets(returnToBoundary: Bool)

    var isSecrets: Bool {
        if case .secrets = self { return true }
        return false
    }
}

enum PendingRecordAction: Equatable, Sendable {
    case jump(UInt64)
    case filter(ApertureParticleKind)
}

struct PendingRecordNavigation: Equatable, Sendable {
    let id: UUID
    let computer: UInt64
    let action: PendingRecordAction
}

/// The floating overlay and each stage's dock have independent lifetimes.
@MainActor @Observable
final class ShellState {
    private(set) var overlay: ShellOverlay = .none
    public var serversRoute: ServersPanelRoute = .list
    /// What the last uninstall said, shown over the list of servers until it is closed. It is here and
    /// not in the panel: taking off the server the window shows makes the window anew, panel and all.
    var serversFeedback: String?
    private(set) var docks: [DockHost: DockContent] = [:]
    private(set) var pendingRecordNavigation: PendingRecordNavigation?
    /// Inline confirmation strip under the titlebar for Stop, Drop, or Restore.
    private(set) var pendingConfirmation: DestructiveConfirmation?
    /// Per-(computer, lens) inspector open state. Defaults: closed for Record, open for Diff/Network/Traffic.
    private var inspectorOpenByKey: [InspectorKey: Bool] = [:]
    /// Host highlighted in the Boundary dock (e.g. picked from the Network lens).
    private var highlightedBoundaryHosts: [UInt64: String] = [:]
    /// Where the computer breadcrumb is, in the shell's coordinate space.
    var switcherAnchor: CGRect = .zero
    /// Whether the active workspace window is below `Metrics.narrowDockBreakpoint` (where an
    /// open dock suppresses the lens inspector).
    @ObservationIgnored var isNarrowDock = false

    struct InspectorKey: Hashable, Sendable {
        let computer: UInt64
        let lens: ComputerLens
    }
    /// Optional inline escape handler registered by an active overlay (e.g. Jump to confirmation).
    @ObservationIgnored var inlineOverlayEscape: (@MainActor () -> Bool)? {
        didSet { inlineOverlayEscapeOwner = nil }
    }
    @ObservationIgnored private var inlineOverlayEscapeOwner: ShellOverlay?
    /// Optional inline escape handler registered by an active dock (e.g. Secrets add form or delete confirm).
    @ObservationIgnored var inlineDockEscape: (@MainActor () -> Bool)? {
        didSet { inlineDockEscapeOwner = nil }
    }
    @ObservationIgnored private var inlineDockEscapeOwner: DockHost?

    /// The panel that shows, if one does.
    var panel: ShellPanel? {
        if case .panel(let panel) = overlay { return panel }
        return nil
    }

    /// Whether the list of every computer shows.
    var showsSwitcher: Bool { overlay == .switcher }

    /// Shows `panel`, in place of whatever showed.
    func open(_ panel: ShellPanel) {
        set(.panel(panel), "shell.open")
    }

    /// Opens the Servers panel directly at `route`.
    public func openServers(_ route: ServersPanelRoute = .list) {
        serversRoute = route
        open(.hosts)
    }

    /// Server `name` was taken off the list, with `feedback` to show there when it was uninstalled too.
    /// Nothing to a panel closed since.
    func serverRemoved(_ name: String, feedback: String?) {
        guard panel == .hosts else { return }
        serversFeedback = feedback
        if serversRoute == .server(name) { serversRoute = .list }
    }

    /// Shows `panel`, or closes it when it is the one that shows.
    func toggle(_ panel: ShellPanel) {
        set(self.panel == panel ? .none : .panel(panel), "shell.toggle")
    }

    /// Shows the list of every computer, in place of whatever showed.
    func openSwitcher() {
        set(.switcher, "shell.openSwitcher")
    }

    /// Shows the list of every computer, or closes it when it shows.
    func toggleSwitcher() {
        set(showsSwitcher ? .none : .switcher, "shell.toggleSwitcher")
    }

    /// Closes whatever shows: a panel or the list.
    func close() {
        set(.none, "shell.close")
    }

    /// Closes `panel` if it is the one that shows, and nothing else: a panel that closes itself
    /// late never closes another that opened since.
    func close(_ panel: ShellPanel) {
        guard self.panel == panel else { return }
        set(.none, "shell.closePanel")
    }

    /// Closes the list of every computer if it shows, and nothing else.
    func closeSwitcher() {
        guard showsSwitcher else { return }
        set(.none, "shell.closeSwitcher")
    }

    func dock(for host: DockHost) -> DockContent? { docks[host] }

    func openDock(_ content: DockContent, for host: DockHost) {
        setDock(content, for: host)
    }

    func toggleDock(_ content: DockContent, for host: DockHost) {
        if content.isSecrets {
            if dock(for: host)?.isSecrets == true {
                returnFromSecrets(for: host)
            } else {
                openDock(content, for: host)
            }
        } else {
            setDock(dock(for: host) == content ? nil : content, for: host)
        }
    }

    func closeDock(for host: DockHost) {
        setDock(nil, for: host)
    }

    func toggleSecrets(for host: DockHost, returnToBoundary: Bool = false) {
        toggleDock(.secrets(returnToBoundary: returnToBoundary || dock(for: host) == .boundary), for: host)
    }

    func returnFromSecrets(for host: DockHost) {
        guard case .secrets(let returns)? = dock(for: host) else { return }
        setDock(returns ? .boundary : nil, for: host)
    }

    func openBoundary(for computerId: UInt64) {
        openDock(.boundary, for: .computer(computerId))
    }

    func openBoundary(for computerId: UInt64, highlightingHost host: String?) {
        highlightedBoundaryHosts[computerId] = host.map(BoundarySeenHost.bare)
        openDock(.boundary, for: .computer(computerId))
    }

    func toggleBoundary(for computerId: UInt64) {
        toggleDock(.boundary, for: .computer(computerId))
    }

    func highlightedBoundaryHost(for computerId: UInt64) -> String? {
        highlightedBoundaryHosts[computerId]
    }

    func highlightBoundaryHost(_ host: String?, for computerId: UInt64) {
        highlightedBoundaryHosts[computerId] = host.map(BoundarySeenHost.bare)
    }

    func askConfirmation(_ confirmation: DestructiveConfirmation) {
        pendingConfirmation = confirmation
    }

    func cancelConfirmation() {
        pendingConfirmation = nil
    }

    func isInspectorOpen(computer: UInt64, lens: ComputerLens) -> Bool {
        inspectorOpenByKey[InspectorKey(computer: computer, lens: lens)] ?? (lens != .record)
    }

    func setInspectorOpen(_ open: Bool, computer: UInt64, lens: ComputerLens, narrowDock: Bool = false) {
        inspectorOpenByKey[InspectorKey(computer: computer, lens: lens)] = open
        if open && narrowDock && dock(for: .computer(computer)) != nil {
            closeDock(for: .computer(computer))
        }
    }

    func toggleInspector(computer: UInt64, lens: ComputerLens, narrowDock: Bool) {
        if narrowDock, dock(for: .computer(computer)) != nil {
            closeDock(for: .computer(computer))
            if !isInspectorOpen(computer: computer, lens: lens) {
                inspectorOpenByKey[InspectorKey(computer: computer, lens: lens)] = true
            }
            return
        }
        let next = !isInspectorOpen(computer: computer, lens: lens)
        inspectorOpenByKey[InspectorKey(computer: computer, lens: lens)] = next
    }

    func currentDockHost(for store: RavineStore) -> DockHost {
        store.activeComputerId.map(DockHost.computer) ?? .overview
    }

    func showSecrets(for host: DockHost) {
        let current = dock(for: host)
        if current?.isSecrets == true { return }
        openDock(.secrets(returnToBoundary: current == .boundary), for: host)
    }

    func requestRecordNavigation(computer: UInt64, action: PendingRecordAction) {
        pendingRecordNavigation = PendingRecordNavigation(id: UUID(), computer: computer, action: action)
    }

    func consumeRecordNavigation(for computer: UInt64) -> PendingRecordNavigation? {
        guard let pending = pendingRecordNavigation, pending.computer == computer else { return nil }
        pendingRecordNavigation = nil
        return pending
    }

    func registerInlineOverlayEscape(for target: ShellOverlay, handler: @escaping @MainActor () -> Bool) {
        inlineOverlayEscape = handler
        inlineOverlayEscapeOwner = target
    }

    func clearInlineOverlayEscape(for target: ShellOverlay) {
        guard inlineOverlayEscapeOwner == target else { return }
        inlineOverlayEscape = nil
    }

    func registerInlineDockEscape(for host: DockHost, handler: @escaping @MainActor () -> Bool) {
        inlineDockEscape = handler
        inlineDockEscapeOwner = host
    }

    func clearInlineDockEscape(for host: DockHost) {
        guard inlineDockEscapeOwner == host else { return }
        inlineDockEscape = nil
    }

    func retainComputerDocks(in ids: Set<UInt64>) {
        for host in docks.keys {
            if case .computer(let id) = host, !ids.contains(id) {
                setDock(nil, for: host, preservingLiveResponder: true)
            }
        }
        for key in inspectorOpenByKey.keys where !ids.contains(key.computer) {
            inspectorOpenByKey.removeValue(forKey: key)
        }
        for id in highlightedBoundaryHosts.keys where !ids.contains(id) {
            highlightedBoundaryHosts.removeValue(forKey: id)
        }
        if let pending = pendingConfirmation, !ids.contains(pending.computer) {
            pendingConfirmation = nil
        }
        if let pending = pendingRecordNavigation, !ids.contains(pending.computer) {
            pendingRecordNavigation = nil
        }
    }

    func unwindEscape(in store: RavineStore) {
        let host = currentDockHost(for: store)
        let before = overlay
        let dockBefore = dock(for: host)
        let inlineOverlayOwnedHere = inlineOverlayEscapeOwner == nil || inlineOverlayEscapeOwner == before
        let inlineOwnedHere = inlineDockEscapeOwner == nil || (dockBefore != nil && inlineDockEscapeOwner == host)
        if before != .none {
            if inlineOverlayOwnedHere, inlineOverlayEscape?() == true {
                // Handled inline inside the active overlay (e.g. cancelled confirmation in Jump to).
            } else {
                close()
            }
        } else if pendingConfirmation != nil {
            pendingConfirmation = nil
        } else if inlineOwnedHere, inlineDockEscape?() == true {
            // Handled inline inside the active dock (e.g. cancelled delete confirm or add form).
        } else if case .secrets(returnToBoundary: true) = dockBefore {
            returnFromSecrets(for: host)
        } else if case .secrets(returnToBoundary: false) = dockBefore {
            closeDock(for: host)
        } else if case .computer(let id) = host, isInspectorOpen(computer: id, lens: store.lens(of: id)),
                  !(dockBefore != nil && isNarrowDock) {
            setInspectorOpen(false, computer: id, lens: store.lens(of: id))
        } else if dockBefore != nil {
            closeDock(for: host)
        } else if case .computer(let id) = host, !store.scope(of: id).isLive {
            store.returnToLive(computer: id)
        }
        AppKitTracerBridge.shared.noteEscape("panel.escape", fields: [
            "before": before.traceName, "after": overlay.traceName,
            "dockBefore": dockBefore?.traceName ?? "none", "dockAfter": dock(for: host)?.traceName ?? "none",
        ])
    }

    private func setDock(_ content: DockContent?, for host: DockHost, preservingLiveResponder: Bool = false) {
        let before = docks[host]
        let next: DockContent?
        switch (host, content) {
        case (.overview, .boundary?): return
        case (.overview, .secrets?): next = .secrets(returnToBoundary: false)
        default: next = content
        }
        guard before != next else { return }
        docks[host] = next
        if next == nil, case .computer(let id) = host {
            highlightedBoundaryHosts.removeValue(forKey: id)
        }
        if next == nil || (before?.isSecrets == true && next?.isSecrets != true) {
            Self.releaseDismissedPanelFocus(preservingLiveResponder: preservingLiveResponder || overlay != .none)
        }
        AppKitTracerBridge.shared.noteDockChanged(host: host, before: before, after: next)
    }

    private func set(_ next: ShellOverlay, _ name: String) {
        let before = overlay
        overlay = next
        if case .panel(.hosts) = before, next != .panel(.hosts) {
            serversRoute = .list
            serversFeedback = nil
        }
        let openingPanel: Bool = if case .panel = next { next != before } else { false }
        let closingPanel: Bool = if case .panel(let was) = before { next != .panel(was) } else { false }
        if openingPanel || closingPanel { Self.releaseDismissedPanelFocus() }
        AppKitTracerBridge.shared.noteShellChanged(name, before: before, shell: self)
    }

    /// Moves focus off a dismissing field editor. An overlay or another stage can already
    /// hold focus when a dock closes, in which case only an orphaned responder is released.
    static func releaseDismissedPanelFocus(
        in window: NSWindow? = RavineMainWindow.current, preservingLiveResponder: Bool = false
    ) {
        guard let window, let responder = window.firstResponder as? NSView,
              responder !== window.contentView
        else { return }
        let inWindowText = responder.window === window && (responder is NSTextView || responder is NSTextField)
        let isLive = Self.responderStatus(responder, in: window, requireVisibleChild: window.isVisible).isLive
        guard !isLive || (inWindowText && !preservingLiveResponder) else { return }
        if !window.makeFirstResponder(window.contentView) {
            window.makeFirstResponder(nil)
        }
    }

    /// The outgoing view may finish disappearing after another already took focus.
    static func releaseOrphanedResponder(in window: NSWindow? = RavineMainWindow.current) {
        releaseDismissedPanelFocus(in: window, preservingLiveResponder: true)
    }

    /// A form gives way to something else inside a dock that stays: its field lets the keyboard go
    /// now, and again on the next turn, once SwiftUI has taken the field away.
    static func releaseFocusOfClosedForm() {
        releaseDismissedPanelFocus()
        releaseOrphanedResponder()
        Task { @MainActor in releaseOrphanedResponder() }
    }

    /// Where `firstResponder` lives relative to `window`.
    struct ResponderStatus {
        let isLive: Bool
        let isChildWindow: Bool
        let allChildWindowsVisible: Bool
    }

    /// Checks whether `view` is visible and belongs to `window` or a chain of attached child
    /// windows (such as an open `NSPopover`'s `_NSPopoverWindow`, whose focused view macOS exposes
    /// on the parent window's `firstResponder`). Sheets attach via `sheetParent`, not `parent`, so
    /// they are excluded. When `requireVisibleChild` is true (i.e. `window` itself is shown; a
    /// miniaturised window hides its children too), every child window on the chain to `window`
    /// must be visible.
    static func responderStatus(_ view: NSView, in window: NSWindow, requireVisibleChild: Bool) -> ResponderStatus {
        guard let responderWindow = view.window else {
            return ResponderStatus(isLive: false, isChildWindow: false, allChildWindowsVisible: false)
        }
        let hidden = view.isHiddenOrHasHiddenAncestor
        if responderWindow === window {
            return ResponderStatus(isLive: !hidden, isChildWindow: false, allChildWindowsVisible: true)
        }
        var current: NSWindow? = responderWindow
        var allVisible = true
        var hops = 0
        while let w = current, hops < 32 {
            if w === window {
                let live = !hidden && (!requireVisibleChild || allVisible)
                return ResponderStatus(isLive: live, isChildWindow: true, allChildWindowsVisible: allVisible)
            }
            if !w.isVisible { allVisible = false }
            current = w.parent
            hops += 1
        }
        return ResponderStatus(isLive: false, isChildWindow: false, allChildWindowsVisible: false)
    }
}

private struct ShellStateKey: EnvironmentKey {
    static let defaultValue: ShellState? = nil
}

extension EnvironmentValues {
    var shellState: ShellState? {
        get { self[ShellStateKey.self] }
        set { self[ShellStateKey.self] = newValue }
    }
}
