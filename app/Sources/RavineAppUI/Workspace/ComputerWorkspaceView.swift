import AppKit
import RavineAppCore
import RavineClient
import SwiftUI

// MARK: - Measures

enum WorkspaceMetrics {
    static let barHeight: CGFloat = 36
    /// The strip that names the receipt the computer is open on.
    static let stripHeight: CGFloat = 28
    static let gutter: CGFloat = 16
    /// The bar under the workspace bar that holds a lens's own controls.
    static let subBarHeight: CGFloat = 36
    static let popoverWidth: CGFloat = 280
    /// How often the live record is read again while a running computer is shown. Lines written
    /// from outside the engine (model calls, files, hosts) come with no event, so only a read
    /// finds them.
    static let recordRefresh: Duration = .seconds(2)
}

// MARK: - Workspace

/// One computer's spine spans the lenses and the shared Boundary and Secrets dock.
struct ComputerWorkspaceView: View {
    let store: RavineStore
    let computerId: UInt64
    let onOpenSecrets: () -> Void

    @State private var width: CGFloat = 0
    @State private var navigation: RecorderNavigation?
    @State private var lastReceipt: ReceiptSpan?
    @State private var takeCheckpointTrigger: UUID?
    @State private var focusFilterTarget: FocusFilterTarget?
    @Environment(\.palette) private var palette
    @Environment(\.shellState) private var shell

    var body: some View {
        Group {
            if let computer = store.projection?.computer(computerId) {
                workspace(computer)
                    .id(computerId)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(palette.ink3)
                        .accessibilityHidden(true)
                    Text(store.projection == nil ? "Reading Ravine's state." : "This computer no longer exists.")
                        .font(.ravine(.body))
                        .foregroundStyle(palette.ink2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.canvas, ignoresSafeAreaEdges: [])
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task(id: WorkspaceReload(id: computerId, store: store)) {
            guard store.connectionState.isLive else { return }
            await store.loadCheckpoints(computer: computerId)
            // A fork's base checkpoint bounds its first receipt.
            guard let parent = store.projection?.computer(computerId)?.parentComputer,
                  store.projection?.computer(parent) != nil, store.checkpointsByComputer[parent]?.value == nil
            else { return }
            await store.loadCheckpoints(computer: parent)
        }
    }

    private func workspace(_ computer: ComputerRow) -> some View {
        let scope = store.scope(of: computerId)
        let lens = store.lens(of: computerId)
        let failure = store.feed(computerId).verifyFailure
        let host = DockHost.computer(computerId)
        let dock = shell?.dock(for: host)
        let receiptKey: ReceiptKey? = if case .receipt(let span) = scope {
            WorkspaceScoping.receiptKey(computer: computerId, span: span)
        } else {
            nil
        }
        return VStack(spacing: 0) {
            CheckpointSpineView(
                store: store, computer: computer, scope: scope, activeLens: lens,
                onJumpToLine: { navigateRecord(.jump($0)) },
                onFilterKind: { navigateRecord(.filter($0)) },
                takeCheckpointTrigger: takeCheckpointTrigger)
            if let failure {
                VerifyFailedStrip(pin: failure, store: store, computerId: computerId) { seq in
                    store.returnToLive(computer: computerId)
                    navigateRecord(.jump(seq))
                }
            }
            if let receiptKey {
                ReceiptNoticeBand(store: store, key: receiptKey)
            }
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    WorkspaceLensBar(
                        store: store, computer: computer, lens: lens, failure: failure,
                        boundaryOpen: dock == .boundary, toggleBoundary: { shell?.toggleBoundary(for: computerId) },
                        onOpenSecrets: onOpenSecrets)
                    Hairline()
                    WorkspaceLenses(
                        store: store, computerId: computerId, scope: scope, lens: lens, navigation: navigation,
                        focusFilterTarget: focusFilterTarget,
                        openBoundary: { shell?.openBoundary(for: computerId) })
                        .environment(\.workspaceSuppressesInspector, Self.suppressesInspector(width: width, dockOpen: dock != nil))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let shell, let dock {
                    DockColumn(host: host, content: dock) {
                        switch dock {
                        case .boundary:
                            BoundaryDockContent(store: store, shell: shell, computer: computer)
                        case .secrets(let returns):
                            SecretsDockContent(store: store, shell: shell, host: host,
                                               backToComputer: returns ? computer.name : nil)
                        }
                    }
                }
            }
        }
        .background {
            LensKeyMonitor(isOverlayOpen: { (shell?.overlay ?? .none) != .none }, perform: perform)
        }
        .onChange(of: shell?.pendingRecordNavigation?.id, initial: true) {
            guard let nav = shell?.consumeRecordNavigation(for: computerId) else { return }
            store.selectLens(.record, computer: computerId)
            switch nav.action {
            case .jump(let seq):
                navigation = RecorderNavigation(id: nav.id, action: .jump(seq))
            case .filter(let kind):
                navigation = RecorderNavigation(id: nav.id, action: .filter(kind))
            }
        }
        .onChange(of: scope, initial: true) {
            if case .receipt(let span) = scope { lastReceipt = span }
        }
        .onChange(of: store.epoch) { lastReceipt = nil }
        .onChange(of: lens) { focusFilterTarget = nil }
        .task(id: WorkspaceReload(id: receiptKey, store: store)) {
            guard case .receipt(let span) = scope, let receiptKey, store.connectionState.isLive else { return }
            await store.loadReceipt(receiptKey)
            await WorkspaceScoping.loadRecordsOfCut(store: store, computer: computerId, span: span)
        }
        .task(id: RecordFollow(
            computer: computerId, isLive: scope.isLive, connected: store.connectionState.isLive,
            epoch: store.epoch, stopped: computer.state == .stopped
        )) {
            await followRecord(live: scope.isLive && computer.state != .stopped)
        }
    }

    static func suppressesInspector(width: CGFloat, dockOpen: Bool) -> Bool {
        width > 0 && width < DesignTokens.Layout.narrowBreakpoint && dockOpen
    }

    static func receiptShortcutSpan(ownCheckpoints: [CheckpointRow], lastReceipt: ReceiptSpan?) -> ReceiptSpan? {
        if let lastReceipt { return lastReceipt }
        return ownCheckpoints.last.map { ReceiptSpan(endingAt: $0.id) }
    }

    static func receiptShortcutSpan(store: RavineStore, computerId: UInt64, lastReceipt: ReceiptSpan?) -> ReceiptSpan? {
        receiptShortcutSpan(
            ownCheckpoints: WorkspaceScoping.sortedCheckpoints(store: store, computer: computerId),
            lastReceipt: lastReceipt)
    }

    private func navigateRecord(_ action: RecorderNavigation.Action) {
        store.selectLens(.record, computer: computerId)
        navigation = RecorderNavigation(action: action)
    }

    private func perform(_ shortcut: WorkspaceShortcut) -> Bool {
        switch shortcut {
        case .lens(let lens):
            store.selectLens(lens, computer: computerId)
        case .boundary:
            guard let shell else { return false }
            shell.toggleBoundary(for: computerId)
        case .verify:
            verifyWorkspaceRecord(store, computer: computerId)
        case .receipt:
            if !store.scope(of: computerId).isLive {
                store.returnToLive(computer: computerId)
            } else if let span = Self.receiptShortcutSpan(store: store, computerId: computerId, lastReceipt: lastReceipt) {
                _ = store.openReceipt(computer: computerId, span: span)
            }
        case .takeCheckpoint:
            takeCheckpointTrigger = UUID()
        case .focusFilter:
            let lens = store.lens(of: computerId)
            guard lens != .traffic else { return false }
            focusFilterTarget = FocusFilterTarget(lens: lens)
        case .newest, .step:
            guard store.lens(of: computerId) == .record else { return false }
            if case .step(let direction) = shortcut { navigateRecord(.step(direction)) }
            else { navigateRecord(.newest) }
        }
        return true
    }

    private struct RecordFollow: Hashable {
        let computer: UInt64
        let isLive: Bool
        let connected: Bool
        let epoch: UInt64
        let stopped: Bool
    }

    /// Reads the lines written since the last read: once on appear (and once for a receipt or a
    /// stopped computer), and every few seconds while a running computer is shown live in a visible
    /// window. Nothing is read while the engine is not connected; a new connection starts it again.
    private func followRecord(live: Bool) async {
        guard store.connectionState.isLive else { return }
        await store.loadRecords(computer: computerId)
        guard live else { return }
        while !Task.isCancelled && store.connectionState.isLive {
            do { try await Task.sleep(for: WorkspaceMetrics.recordRefresh) } catch { return }
            guard !Task.isCancelled && store.connectionState.isLive else { return }
            let visible = (RavineMainWindow.current ?? NSApp.mainWindow)?.occlusionState.contains(.visible) ?? false
            if visible {
                await store.loadRecords(computer: computerId)
            }
        }
    }
}

/// Tags a keyboard `F` filter-focus request with the lens that was active when it fired, so a
/// mounted background lens (`FlightRecorderView`) never steals focus later on a lens switch.
struct FocusFilterTarget: Equatable, Sendable {
    let id: UUID
    let lens: ComputerLens

    init(id: UUID = UUID(), lens: ComputerLens) {
        self.id = id
        self.lens = lens
    }

    func trigger(for targetLens: ComputerLens) -> UUID? {
        lens == targetLens ? id : nil
    }
}

extension EnvironmentValues {
    @Entry var workspaceSuppressesInspector: Bool = false
}

enum WorkspaceShortcut: Equatable {
    case lens(ComputerLens)
    case boundary, verify, receipt, takeCheckpoint, focusFilter, newest
    case step(Int)
}

/// A local monitor whose host view ties its lifetime and event routing to this workspace.
struct LensKeyMonitor: NSViewRepresentable {
    let isOverlayOpen: @MainActor () -> Bool
    let perform: @MainActor (WorkspaceShortcut) -> Bool

    static func resolve(
        keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags,
        isTextFocused: Bool = false, isOverlayOpen: Bool = false, hasPresentation: Bool = false
    ) -> WorkspaceShortcut? {
        guard !isTextFocused, !isOverlayOpen, !hasPresentation,
              modifiers.intersection([.command, .control, .option]).isEmpty else { return nil }
        switch keyCode {
        case 18: return .lens(.record)
        case 19: return .lens(.diff)
        case 20: return .lens(.network)
        case 21: return .lens(.traffic)
        default: break
        }
        guard !modifiers.contains(.shift) else { return nil }
        switch characters?.lowercased() {
        case "b": return .boundary
        case "v": return .verify
        case "r": return .receipt
        case "t": return .takeCheckpoint
        case "f": return .focusFilter
        case "g": return .newest
        case "j": return .step(1)
        case "k": return .step(-1)
        default: return nil
        }
    }

    func makeNSView(context: Context) -> Host { Host(frame: .zero) }

    func updateNSView(_ host: Host, context: Context) {
        host.handle = { event, window in
            let responder = window.firstResponder
            let shortcut = Self.resolve(
                keyCode: event.keyCode, characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags,
                isTextFocused: responder is NSText || responder is NSTextField,
                isOverlayOpen: isOverlayOpen(),
                hasPresentation: window.attachedSheet != nil || window.childWindows?.contains(where: \.isVisible) == true)
            guard let shortcut else { return false }
            return perform(shortcut)
        }
    }

    static func dismantleNSView(_ host: Host, coordinator: ()) {
        host.removeMonitor()
    }

    final class Host: NSView {
        fileprivate var handle: ((NSEvent, NSWindow) -> Bool)?
        nonisolated(unsafe) private var monitor: Any?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow, event.window === window,
                      self.handle?(event, window) == true else { return event }
                return nil
            }
        }

        fileprivate func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

/// What a one-shot read is keyed on: the thing read, and the connection it is read on. A read
/// the store dropped when the state was read again is asked again on the next connection.
struct WorkspaceReload<ID: Hashable>: Hashable {
    let id: ID
    let epoch: UInt64
    let isLive: Bool

    @MainActor
    init(id: ID, store: RavineStore) {
        self.id = id
        epoch = store.epoch
        isLive = store.connectionState.isLive
    }
}

/// The lens on show. The record stays in the window under the other lenses, so that coming back
/// to it finds the table where it was left.
private struct WorkspaceLenses: View {
    let store: RavineStore
    let computerId: UInt64
    let scope: ComputerScope
    let lens: ComputerLens
    let navigation: RecorderNavigation?
    let focusFilterTarget: FocusFilterTarget?
    let openBoundary: @MainActor () -> Void

    var body: some View {
        ZStack {
            FlightRecorderView(
                store: store, computerId: computerId, scope: scope, isActive: lens == .record,
                navigation: navigation, focusFilterTrigger: focusFilterTarget?.trigger(for: .record))
                .opacity(lens == .record ? 1 : 0)
                .allowsHitTesting(lens == .record)
                .disabled(lens != .record)
                .accessibilityHidden(lens != .record)
            switch lens {
            case .record:
                EmptyView()
            case .diff:
                DiffPaneView(
                    store: store, computerId: computerId, scope: scope,
                    focusFilterTrigger: focusFilterTarget?.trigger(for: .diff))
            case .network:
                NetworkLensView(
                    store: store, computerId: computerId, scope: scope,
                    focusFilterTrigger: focusFilterTarget?.trigger(for: .network), onOpenSettings: { openBoundary() })
            case .traffic:
                TrafficLensView(store: store, computerId: computerId, scope: scope)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Bar

private struct WorkspaceLensBar: View {
    let store: RavineStore
    let computer: ComputerRow
    let lens: ComputerLens
    let failure: VerifyPin?
    let boundaryOpen: Bool
    let toggleBoundary: () -> Void
    let onOpenSecrets: () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        let verify = store.recordVerifyByComputer[computer.id]
        let busy = verify?.isLoading == true
        HStack(spacing: 4) {
            ForEach(Array(ComputerLens.allCases.enumerated()), id: \.element) { index, option in
                Button {
                    store.selectLens(option, computer: computer.id)
                } label: {
                    HStack(spacing: 5) {
                        Text(option.title)
                        KeyCap(text: String(index + 1)).accessibilityHidden(true)
                    }
                }
                .buttonStyle(WorkspaceLensButtonStyle(active: lens == option))
                .accessibilityAddTraits(lens == option ? .isSelected : [])
            }
            Spacer(minLength: 4)
            ViewThatFits {
                WorkspaceBusyPill(store: store, computer: computer)
                EmptyView()
            }
            Button {
                verifyWorkspaceRecord(store, computer: computer.id)
            } label: {
                HStack(spacing: 5) {
                    if busy {
                        BusySpinner(size: 10, color: palette.ink2)
                    } else if failure != nil {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(palette.carmine)
                            .accessibilityHidden(true)
                    } else if verify?.value?.ok == true {
                        Image(systemName: "checkmark")
                            .foregroundStyle(palette.emeraldText)
                            .accessibilityHidden(true)
                    }
                    Text("Verify")
                    KeyCap(text: "V").accessibilityHidden(true)
                }
            }
            .buttonStyle(WorkspaceLensButtonStyle(active: false))
            .disabled(busy)
            .help(failure != nil ? "Record verification failed" : "Verify the record")
            .accessibilityValue(busy ? "Verifying" : failure != nil ? "Failed" : verify?.value?.ok == true ? "Intact" : "")
            Button(action: toggleBoundary) {
                HStack(spacing: 5) {
                    Text("Boundary")
                    Text(verbatim: "· \(computer.networkMode.title.lowercased())")
                        .foregroundStyle(palette.ink3)
                    KeyCap(text: "B").accessibilityHidden(true)
                }
            }
            .buttonStyle(WorkspaceLensButtonStyle(active: boundaryOpen))
            .help(computer.networkMode.summary)
            .accessibilityLabel("Boundary")
            .accessibilityValue(computer.networkMode.title)
            .accessibilityAddTraits(boundaryOpen ? .isSelected : [])
            ComputerActionsButton(store: store, computer: computer, onOpenSecrets: onOpenSecrets)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.barHeight)
        .background(palette.e0, ignoresSafeAreaEdges: [])
    }
}

private struct WorkspaceLensButtonStyle: ButtonStyle {
    let active: Bool

    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.ravine(.small, weight: .medium))
            .foregroundStyle(active ? palette.ink : palette.ink2)
            .padding(.horizontal, 6)
            .frame(height: 25)
            .fixedSize()
            .contentShape(Rectangle())
            .machined(active || configuration.isPressed ? .pressed : .button)
            .overlay { FocusRing(visible: isFocused, radius: Metrics.Radius.control) }
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
    }
}

@MainActor
private func verifyWorkspaceRecord(_ store: RavineStore, computer: UInt64) {
    guard store.recordVerifyByComputer[computer]?.isLoading != true else { return }
    Task { await store.verifyRecord(computer: computer) }
}

private struct VerifyFailedStrip: View {
    let pin: VerifyPin
    let store: RavineStore
    let computerId: UInt64
    let show: (UInt64) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(palette.carmine)
                .accessibilityHidden(true)
            Text(pin.message)
                .font(.ravine(.small, weight: .semibold))
                .foregroundStyle(palette.carmine)
                .lineLimit(1)
                .help(pin.message)
            Spacer(minLength: 0)
            if let seq = pin.seq {
                Button("Show") { show(seq) }
                    .buttonStyle(WorkspaceLensButtonStyle(active: false))
                    .accessibilityHint("Show line \(seq) in Record")
            }
            Button("Verify again") { verifyWorkspaceRecord(store, computer: computerId) }
                .buttonStyle(WorkspaceLensButtonStyle(active: false))
                .disabled(store.recordVerifyByComputer[computerId]?.isLoading == true)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: 32)
        .background(palette.carmineWash, ignoresSafeAreaEdges: [])
        .overlay(alignment: .leading) {
            Rectangle().fill(palette.carmine).frame(width: 2)
        }
    }
}

/// Says that the computer is held: an operation or an action of it is under way, or it is
/// between two states. It goes when the engine's state shows the end, never before. Changes of
/// its hosts or ports do not hold it.
private struct WorkspaceBusyPill: View {
    let store: RavineStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let title {
            let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
            HStack(spacing: 5) {
                EngineBusyMark(connected: store.connectionState.isConnected, size: 9, color: palette.ink2)
                Text(title)
                    .font(.ravine(.caption, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(shape.fill(palette.hover))
            .overlay(shape.strokeBorder(palette.line, lineWidth: 1 / max(displayScale, 1)))
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
        }
    }

    private var title: String? {
        guard store.computerIsHeld(computer.id) else { return nil }
        return store.computerBusyTitle(computer)
    }
}

// MARK: Computer actions

private struct ComputerActionsButton: View {
    let store: RavineStore
    let computer: ComputerRow
    let onOpenSecrets: () -> Void

    @State private var isOpen = false
    @State private var showsFork = false
    @State private var forkHistory: String?
    @State private var confirming: DestructiveConfirmation?
    @Environment(\.palette) private var palette

    var body: some View {
        let history = store.projection?.history
        let summary = store.fleetSummary.computers.first { $0.id == computer.id }
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 5) {
                if let summary {
                    ShellAperture(store: store, computer: summary)
                } else {
                    Text(computer.state.title)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                }
                Image(systemName: "ellipsis")
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(WorkspaceLensButtonStyle(active: isOpen))
        .help("Computer actions")
        .accessibilityLabel("Computer actions")
        .accessibilityValue(computer.state.title)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            if let confirming {
                ComputerActionConfirmation(store: store, name: computer.name, confirmation: confirming) {
                    self.confirming = nil
                } onDone: {
                    isOpen = false
                }
                .machinedPopover()
                .presentationBackground(palette.e3)
            } else if showsFork {
                ComputerForkForm(
                    store: store, computer: computer, initialCheckpoint: computer.lastCheckpoint, history: forkHistory
                ) {
                    showsFork = false
                } onDone: {
                    isOpen = false
                }
                .machinedPopover()
                .presentationBackground(palette.e3)
            } else {
                WorkspacePopover(width: 232) {
                    WorkspacePopoverHeader(computer.name)
                    lifecycleRow("Start", symbol: "play.fill", enabled: computer.state == .stopped, action: .start(computer: computer.id))
                    lifecycleRow("Stop…", symbol: "stop.fill", enabled: computer.state.canStop, action: .stop(computer: computer.id))
                    lifecycleRow("Pause", symbol: "pause.fill", enabled: computer.state == .running, action: .pause(computer: computer.id))
                    lifecycleRow("Resume", symbol: "playpause.fill", enabled: computer.state == .paused, action: .resume(computer: computer.id))
                    WorkspaceMenuDivider()
                    Button {
                        forkHistory = history
                        showsFork = true
                    } label: {
                        WorkspaceMenuRowLabel(title: "Fork from checkpoint…", symbol: "arrow.triangle.branch", busy: false)
                    }
                    .workspaceMenuRow()
                    Button {
                        isOpen = false
                        onOpenSecrets()
                    } label: {
                        WorkspaceMenuRowLabel(title: "Secrets…", symbol: "key", busy: false)
                    }
                    .workspaceMenuRow()
                    WorkspaceMenuDivider()
                    lifecycleRow("Drop computer…", symbol: "trash", enabled: true, action: .drop(computer: computer.id))
                }
            }
        }
        .onChange(of: isOpen) { _, open in
            if !open {
                showsFork = false
                forkHistory = nil
                confirming = nil
            }
        }
    }

    private func lifecycleRow(_ title: String, symbol: String, enabled: Bool, action: UserAction) -> some View {
        let busy = store.underWay(.computer(computer.id), kind: action.kind) != nil
        let history = store.projection?.history
        return Button {
            if action.kind.isDestructive {
                confirming = DestructiveConfirmation(kind: action.kind, computer: computer.id, history: history)
            } else {
                isOpen = false
                store.submit(action, history: history)
            }
        } label: {
            WorkspaceMenuRowLabel(title: title, symbol: symbol, busy: busy)
                .foregroundStyle(action.kind == .drop ? palette.carmine : palette.ink)
        }
        .workspaceMenuRow()
        .disabled(!enabled || store.computerIsHeld(computer.id))
    }
}

/// What the last check of a record's chain of hashes says, as the workspace words it. A check
/// that failed to answer is said first: its state still holds the answer of an older check,
/// which no longer stands. The head read beside it is named only when it is the last line the
/// check covered.
enum RecordVerifyStatus: Equatable {
    case intact(text: String, help: String)
    case failed(text: String, help: String)
    /// The engine's reason is the text; the tooltip stays a short summary.
    case unsupported(text: String, help: String)
    case unreadable(text: String, help: String)

    /// Tooltips of a check that did not give an answer. Each is at most six words: the engine's
    /// own message, which can be long, is the line under the row.
    static let unsupportedHelp = "This engine cannot verify records"
    static let unreadableHelp = "The record could not be checked"

    static func of(_ verify: LoadState<RecordVerify>?, head: RecordHead?) -> RecordVerifyStatus? {
        guard let verify else { return nil }
        if let error = verify.error { return .unreadable(text: error.userMessage, help: unreadableHelp) }
        if let reason = verify.unsupportedReason { return .unsupported(text: reason, help: unsupportedHelp) }
        guard let result = verify.value else { return nil }
        if result.ok {
            let text = result.checkedLines == 1 ? "Intact · 1 line" : "Intact · \(result.checkedLines.formatted()) lines"
            let help = head.flatMap { $0.seq == result.checkedLines ? "Chain intact, head \($0.hash.prefix(12))…" : nil }
                ?? "Chain of hashes intact"
            return .intact(text: text, help: help)
        }
        return .failed(text: failureText(result), help: "Chain of hashes broken")
    }

    /// What a failed check says, in the menu and in the recorder alike.
    static func failureText(_ result: RecordVerify) -> String {
        result.firstBadSeq.map { "Failed at seq \($0)" } ?? "Record failed verification"
    }
}

/// Asks which checkpoint a new computer starts from, and its name. It stays open, busy, until
/// the fork is done; a refusal, a failure or an unknown outcome is said in the sheet.
private struct ComputerForkForm: View {
    let store: RavineStore
    let computer: ComputerRow
    let initialCheckpoint: UInt64?
    let history: String?
    let dismiss: () -> Void
    let onDone: () -> Void

    @State private var checkpoint: UInt64?
    @State private var name = ""
    /// The fork this form sent, until the name is edited again.
    @State private var mine: Submission?
    @Environment(\.palette) private var palette

    var body: some View {
        let sameHistory = store.projection?.history == history
        let state = store.checkpointsByComputer[computer.id]
        let checkpoints = Array(WorkspaceScoping.sortedCheckpoints(store: store, computer: computer.id).reversed())
        let valid = checkpoint.map { id in checkpoints.contains { $0.id == id } } ?? false
        let sent = store.sent(mine)
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "Fork \(computer.name)")
                .font(.ravine(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
            SectionHeader("From checkpoint")
            if state?.value == nil {
                if let reason = state?.unsupportedReason {
                    WorkspaceNotice(symbol: "info.circle", text: reason)
                } else if let error = state?.error {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                    ActionButton(title: "Try again", role: .secondary, size: .compact) {
                        Task { await store.loadCheckpoints(computer: computer.id) }
                    }
                } else {
                    WorkspaceLoadingLine(text: "Reading the checkpoints")
                }
            } else if checkpoints.isEmpty {
                WorkspaceNotice(symbol: "info.circle", text: "\(computer.name) has no checkpoint to fork from.")
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(checkpoints, id: \.id) { row in
                            Button {
                                checkpoint = row.id
                            } label: {
                                WorkspaceCheckpointLine(row: row, selected: checkpoint == row.id)
                            }
                            .workspaceMenuRow()
                            .accessibilityAddTraits(checkpoint == row.id ? .isSelected : [])
                        }
                    }
                }
                .frame(maxHeight: 200)
                .disabled(sent?.isBusy == true)
            }
            SectionHeader("New computer")
            RavineTextField(placeholder: "Name", text: $name, focusOnAppear: true, onSubmit: fork)
                .disabled(sent?.isBusy == true)
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            } else if !sameHistory {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: UserText.otherHistory, tone: .alert)
            } else if sent == nil, !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            }
            HStack(spacing: 8) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: "Fork", role: .primary, isBusy: busy, action: fork)
                    .disabled(!valid || trimmedName.isEmpty || !sameHistory || !store.connectionState.isLive)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { checkpoint = initialCheckpoint ?? checkpoints.first?.id }
        .onChange(of: sent?.isDone == true) { _, done in
            if done { onDone() }
        }
        .onChange(of: name) { if store.sent(mine)?.isBusy != true { mine = nil } }
        .onChange(of: checkpoint) { if store.sent(mine)?.isBusy != true { mine = nil } }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Busy while this form's fork is under way, or a fork of the same name sent from a form
    /// that has closed since.
    private var busy: Bool {
        store.sent(mine)?.isBusy == true || store.actions[.newComputer(name: trimmedName)] != nil
    }

    private func fork() {
        guard !busy, store.projection?.history == history, let checkpoint, !trimmedName.isEmpty,
              WorkspaceScoping.sortedCheckpoints(store: store, computer: computer.id).contains(where: { $0.id == checkpoint })
        else { return }
        mine.record(store.submit(
            .fork(computer: computer.id, checkpoint: checkpoint, name: trimmedName), history: history))
    }
}

/// Asks before a destructive change of a computer is sent, Stop or Drop, and says what it ends.
/// It sends the change only as it was asked, in the history it was asked in, while it can still
/// be sent. It stays open, busy, until the action is done; a refusal, a failure or an unknown
/// outcome is said in the form, never as an outcome the app cannot know.
private struct ComputerActionConfirmation: View {
    let store: RavineStore
    /// The computer's name when the form was opened.
    let name: String
    let confirmation: DestructiveConfirmation
    let dismiss: () -> Void
    let onDone: () -> Void

    /// The action this form sent.
    @State private var mine: Submission?
    @Environment(\.palette) private var palette

    var body: some View {
        let kind = confirmation.kind
        let sent = store.sent(mine)
        let busy = sent?.isBusy == true || store.underWay(.computer(confirmation.computer), kind: kind) != nil
        let holds = confirmation.holds(in: store)
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "\(kind.title) \(name)?")
                .font(.ravine(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let consequence = kind.consequence {
                Text(consequence)
                    .font(.ravine(.body))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            } else if !busy, !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            } else if !busy, store.projection?.history != confirmation.history {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: UserText.otherHistory, tone: .alert)
            }
            HStack(spacing: 8) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: kind.title, role: kind.isDestructive ? .destructive : .primary, isBusy: busy) {
                    guard !busy, confirmation.holds(in: store) else { return }
                    mine.record(confirmation.send(in: store))
                }
                .disabled(!busy && !holds)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onChange(of: sent?.isDone == true) { _, done in
            if done { onDone() }
        }
    }
}

// MARK: - Receipt notices

/// Shown under the spine only when a receipt failed to load, is unavailable, or omitted facts from
/// its summary. Healthy receipts carry no extra chrome below the spine: the spine owns scope,
/// actions, copy, export and return to live.
private struct ReceiptNoticeBand: View {
    let store: RavineStore
    let key: ReceiptKey

    @Environment(\.palette) private var palette

    var body: some View {
        if let notice = Self.notice(for: store.receiptDetailCache[key]) {
            VStack(spacing: 0) {
                WorkspaceNotice(symbol: notice.symbol, text: notice.text, tone: notice.tone)
                    .padding(.horizontal, WorkspaceMetrics.gutter - 6)
                    .background(palette.plane, ignoresSafeAreaEdges: [])
                Hairline()
            }
        }
    }

    static func notice(for state: LoadState<ReceiptDetail>?) -> (symbol: String, text: String, tone: WorkspaceNotice.Tone)? {
        if let detail = state?.value {
            let facts = WorkspaceReceiptFacts(ReceiptPresentation(detail: detail))
            if let leftOut = facts.leftOut {
                let text = leftOut == 1
                    ? "1 more fact was left out of this receipt summary. Export to read all."
                    : "\(leftOut) more facts were left out of this receipt summary. Export to read all."
                return ("square.and.arrow.up", text, .neutral)
            }
            return nil
        }
        if let reason = state?.unsupportedReason {
            return ("info.circle", reason, .neutral)
        }
        if let error = state?.error {
            return ("exclamationmark.triangle", WorkspaceScoping.receiptErrorText(error), .alert)
        }
        return nil
    }
}

// MARK: - The span a lens shows

/// The lines a lens shows: all of them live, or those of a receipt. A receipt holds the lines
/// after the line of its first checkpoint, up to and with the line of its last, as
/// `engine/src/receipts/export.zig` cuts them.
struct WorkspaceWindow: Hashable, Sendable {
    /// Exact bounds by line number, when the lines of both checkpoints are held.
    let afterSeq: UInt64?
    let throughSeq: UInt64?
    let bySeq: Bool
    /// Bounds by time otherwise: after `fromNs`, up to and with `toNs`.
    let fromNs: Int64?
    let toNs: Int64?
    /// False while the bounds of the receipt are not read yet: nothing is shown as in the
    /// receipt until they are.
    let isResolved: Bool
    /// For a receipt that starts on a computer this one was forked from: the lines of each
    /// computer on the way, oldest first, which come before this computer's own.
    var ancestors: [ReceiptCut.Segment] = []

    static let live = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: true)
    static let unresolved = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: false)

    static func seq(after: UInt64?, through: UInt64) -> WorkspaceWindow {
        WorkspaceWindow(afterSeq: after, throughSeq: through, bySeq: true, fromNs: nil, toNs: nil, isResolved: true)
    }

    /// The window of a receipt cut from the records held: this computer's segment, and those
    /// of the computers above it.
    static func cut(_ cut: ReceiptCut) -> WorkspaceWindow? {
        guard let own = cut.segments.last else { return nil }
        var window = seq(after: own.afterSeq, through: own.throughSeq)
        window.ancestors = Array(cut.segments.dropLast())
        return window
    }

    static func time(from: Int64?, to: Int64) -> WorkspaceWindow {
        WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: from, toNs: to, isResolved: true)
    }

    var isLive: Bool { self == .live }

    func contains(_ line: RecordLine) -> Bool {
        guard isResolved else { return false }
        if bySeq {
            if let afterSeq, line.seq <= afterSeq { return false }
            if let throughSeq, line.seq > throughSeq { return false }
            return true
        }
        if let fromNs, line.timeNs <= fromNs { return false }
        if let toNs, line.timeNs > toNs { return false }
        return true
    }

    /// Whether lines of the window may lie before the oldest line held.
    func startsBefore(_ first: RecordLine) -> Bool {
        if isLive { return true }
        if bySeq { return (afterSeq ?? 0) + 1 < first.seq }
        guard let fromNs else { return true }
        return fromNs < first.timeNs
    }
}

/// Everything a lens needs to say what it shows of a span: the lines in it, whether the record
/// is read, and whether Ravine knows it misses something there.
struct WorkspaceSpan {
    let window: WorkspaceWindow
    /// This computer's record lines in the window, oldest first.
    let lines: [RecordLine]
    /// Every line of the span, oldest first: for a receipt that starts on a computer this one
    /// was forked from, the lines of each computer on the way, then this computer's.
    let receiptLines: [RecordLine]
    let state: LoadState<RecordLog>?
    /// Lines of the span lie before the 10,000 the app holds.
    let isCut: Bool
    /// Gap lines in the window, and gaps of the receipt read.
    let gapCount: Int
    /// The lines in the span the app cannot read, oldest first: shown apart from every kind.
    var unreadable: [PresentedUnreadableLine] = []
    /// How many facts the receipt read left out, when it left any out: the record shown may then
    /// lack what the receipt holds, so an empty list says nothing about what the record holds.
    let receiptLeftOut: Int?
    let isConnected: Bool
    /// The receipt shown, when the lens shows one.
    let receiptKey: ReceiptKey?
    /// The computers whose checkpoints and records bound the receipt: this one, and those it was
    /// forked from that are still there.
    let boundsComputers: [UInt64]
    /// While the bounds are not known: why, once nothing that could find them is being read.
    let boundsProblem: String?

    var isRead: Bool { state?.value != nil }
    var error: RavineError? { isRead ? nil : state?.error }
    var unsupportedReason: String? { isRead ? nil : state?.unsupportedReason }
}

/// Reads what a scope covers from what the store holds. Nothing here is made up: a time not read
/// yet leaves the window unresolved.
@MainActor
enum WorkspaceScoping {
    static func receiptKey(computer: UInt64, span: ReceiptSpan) -> ReceiptKey {
        if let from = span.from { return .between(computer: computer, from: from, to: span.to) }
        return .receipt(span.to)
    }

    /// A computer's checkpoints, oldest first.
    static func sortedCheckpoints(store: RavineStore, computer: UInt64) -> [CheckpointRow] {
        (store.checkpointsByComputer[computer]?.value ?? []).sorted { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }
    }

    /// A checkpoint of any computer read, such as the base checkpoint of a fork.
    static func checkpoint(_ id: UInt64, store: RavineStore) -> CheckpointRow? {
        for state in store.checkpointsByComputer.values {
            if let row = state.value?.first(where: { $0.id == id }) { return row }
        }
        return nil
    }

    /// The checkpoint before `id` on this computer, or the checkpoint a fork was made from when
    /// `id` is its first.
    static func previousCheckpoint(before id: UInt64, store: RavineStore, computer: UInt64) -> UInt64? {
        let list = sortedCheckpoints(store: store, computer: computer)
        if let index = list.firstIndex(where: { $0.id == id }), index > 0 { return list[index - 1].id }
        return store.projection?.computer(computer)?.parentCheckpoint
    }

    /// The bounds of a receipt: from the lines of its checkpoints when they are held, as the
    /// engine cuts it, across the computers it was forked from; else from the engine's own times
    /// for it; else from its checkpoints' times.
    static func window(store: RavineStore, computer: UInt64, scope: ComputerScope) -> WorkspaceWindow {
        guard case .receipt(let span) = scope else { return .live }
        if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer, store: store), let window = WorkspaceWindow.cut(cut) {
            return window
        }
        if let summary = store.receiptDetailCache[receiptKey(computer: computer, span: span)]?.value?.summary {
            return .time(from: summary.from == nil ? nil : summary.startedNs, to: summary.endedNs)
        }
        guard let to = checkpoint(span.to, store: store) else { return .unresolved }
        guard let fromId = span.from ?? previousCheckpoint(before: span.to, store: store, computer: computer) else {
            return .time(from: nil, to: to.createdAtNs)
        }
        guard let from = checkpoint(fromId, store: store) else { return .unresolved }
        return .time(from: from.createdAtNs, to: to.createdAtNs)
    }

    /// Reads the records a receipt's cut needs and does not hold: those of the computers it was
    /// forked from, for a span that starts on one of them, dropped ones too, whose records the
    /// engine keeps. Each is asked for once: one that fails leaves the cut to the receipt's times.
    static func loadRecordsOfCut(store: RavineStore, computer: UInt64, span: ReceiptSpan) async {
        var asked = Set<UInt64>()
        while !Task.isCancelled, store.connectionState.isLive,
              case .needsRecord(let c) = ReceiptCut.of(span: span, computer: computer, store: store),
              asked.insert(c).inserted {
            await store.loadRecords(computer: c)
        }
    }

    /// `receiptShown`: the receipt strip is on screen and reads the receipt of `scope`. The Diff
    /// lens in Live bounds its two checkpoints the same way without one.
    static func span(store: RavineStore, computer: UInt64, scope: ComputerScope, receiptShown: Bool = true) -> WorkspaceSpan {
        let state = store.recordsByComputer[computer]
        let window = window(store: store, computer: computer, scope: scope)
        let all = state?.value?.lines ?? []
        let own = window.isLive ? all : all.filter(window.contains)
        let receiptLines = lines(store: store, computer: computer, window: window)
        var gaps = receiptLines.reduce(0) { $0 + (EpistemicClassifier.classify(recordLine: $1) == .gap ? 1 : 0) }
        var leftOut: Int?
        if case .receipt(let span) = scope,
           let presentation = store.receiptPresentation(receiptKey(computer: computer, span: span)) {
            let facts = WorkspaceReceiptFacts(presentation)
            // The receipt's gaps cover lines the app may not hold; the larger count stands.
            gaps = max(gaps, facts.gapCount)
            leftOut = facts.leftOut
        }
        let cut = isCut(
            own: state?.value, window: window,
            ancestors: window.ancestors.map { ($0, store.recordsByComputer[$0.computer]?.value) })
        var key: ReceiptKey?
        var boundsComputers = [computer]
        var problem: String?
        if case .receipt(let receiptSpan) = scope {
            let receiptKey = receiptKey(computer: computer, span: receiptSpan)
            key = receiptKey
            boundsComputers += ReceiptCut.ancestors(of: computer, store: store).filter { store.projection?.computer($0) != nil }
            if !window.isResolved {
                problem = boundsProblem(
                    store: store, key: receiptKey, computers: boundsComputers, record: state, receiptShown: receiptShown)
            }
        }
        var span = WorkspaceSpan(
            window: window, lines: own, receiptLines: receiptLines, state: state, isCut: cut, gapCount: gaps,
            receiptLeftOut: leftOut, isConnected: store.connectionState.isLive,
            receiptKey: key, boundsComputers: boundsComputers, boundsProblem: problem)
        span.unreadable = unreadable(store: store, computer: computer, window: window)
        return span
    }

    /// The lines of the window the app cannot read, oldest first, those of the computers on the
    /// way first, as `lines` orders the lines read.
    static func unreadable(store: RavineStore, computer: UInt64, window: WorkspaceWindow) -> [PresentedUnreadableLine] {
        guard window.isResolved else { return [] }
        func held(_ c: UInt64) -> RecordLog? { store.recordsByComputer[c]?.value }
        func shown(_ lines: [UnreadableRecordLine], _ c: UInt64) -> [PresentedUnreadableLine] {
            lines.map { PresentedUnreadableLine($0, scope: .computer(c)) }
        }
        guard let own = held(computer) else { return [] }
        if window.isLive { return shown(own.unreadable, computer) }
        let above = window.ancestors.flatMap { segment in
            shown(held(segment.computer)?.unreadable(after: segment.afterSeq, through: segment.throughSeq) ?? [], segment.computer)
        }
        let mine = window.bySeq
            ? own.unreadable(after: window.afterSeq, through: window.throughSeq)
            : own.unreadable(fromNs: window.fromNs, toNs: window.toNs)
        return above + shown(mine, computer)
    }

    /// Whether lines of the window may lie before the oldest line held, in this computer's
    /// record or in that of a computer on the way. A record cut to its bounds that holds no line
    /// the app can read, as when one line past 64 MiB took the place of all, may miss any line.
    static func isCut(
        own: RecordLog?, window: WorkspaceWindow, ancestors: [(segment: ReceiptCut.Segment, log: RecordLog?)]
    ) -> Bool {
        if let log = own, log.isTruncated, window.isResolved {
            guard let first = log.lines.first else { return true }
            if window.startsBefore(first) { return true }
        }
        for (segment, log) in ancestors {
            guard let log, log.isTruncated else { continue }
            guard let first = log.lines.first else { return true }
            if (segment.afterSeq ?? 0) + 1 < first.seq { return true }
        }
        return false
    }

    /// Why a receipt's bounds are not known, or nil while something that could give them is
    /// still being read: the receipt, the record, or the checkpoints of its computers.
    private static func boundsProblem(
        store: RavineStore, key: ReceiptKey, computers: [UInt64], record: LoadState<RecordLog>?, receiptShown: Bool
    ) -> String? {
        guard store.connectionState.isLive else { return store.connectionState.userMessage }
        let receipt = store.receiptDetailCache[key]
        if let error = receipt?.error { return receiptErrorText(error) }
        if let reason = receipt?.unsupportedReason { return reason }
        // Not asked yet counts as being read only when the strip is there to ask for it. Only a
        // first read counts: one read again after an answer or a failure is the live poll, every
        // two seconds, and counting it would make the alert come and go.
        let reading = (receipt == nil && receiptShown) || receipt?.isLoading == true
            || record.map(Self.isFirstRead) == true
            || computers.contains { store.checkpointsByComputer[$0].map(Self.isFirstRead) == true }
            || computers.contains { store.recordsByComputer[$0].map(Self.isFirstRead) == true }
        if reading { return nil }
        return "The bounds of this receipt are not known: Ravine has not read the checkpoints it names."
    }

    /// A read under way with no answer and no failure before it.
    private static func isFirstRead<Value>(_ state: LoadState<Value>) -> Bool {
        state.isLoading && state.value == nil && state.error == nil && state.unsupportedReason == nil
    }

    /// "From <computer>" for a line of another computer's record than `shown`, as a receipt that
    /// starts on a computer `shown` was forked from holds; nil for a line of `shown`'s own.
    static func otherComputer(_ line: RecordLine, shown: UInt64, store: RavineStore) -> String? {
        guard case .computer(let id) = line.computer, id != shown else { return nil }
        return "From \(store.observedComputerNames[id] ?? "computer \(id)")"
    }

    /// What the engine's refusal of a receipt means.
    static func receiptErrorText(_ error: RavineError) -> String {
        error.userMessage
    }

    /// The record lines the window holds, oldest first: for a receipt that starts on a computer
    /// this one was forked from, the lines of each computer on the way come first.
    static func lines(store: RavineStore, computer: UInt64, window: WorkspaceWindow) -> [RecordLine] {
        let all = store.recordsByComputer[computer]?.value?.lines ?? []
        if window.isLive { return all }
        let above = window.ancestors.flatMap { segment in
            (store.recordsByComputer[segment.computer]?.value?.lines ?? []).filter(segment.contains)
        }
        return above + all.filter(window.contains)
    }

    /// The versions of the records `lines` reads for the same window, in the same order: they
    /// change whenever those lines may, and reading them costs nothing per line.
    static func recordVersions(store: RavineStore, computer: UInt64, window: WorkspaceWindow) -> [UInt64] {
        let own = store.recordVersion(of: computer)
        if window.isLive { return [own] }
        return window.ancestors.map { store.recordVersion(of: $0.computer) } + [own]
    }
}

/// What a lens shows next to a span total when lines may be missing: `gap` only when Ravine
/// recorded a gap, and `partial` when lines are missing for another reason (older lines past the
/// app's limit, unreadable lines, or receipt facts left out).
enum SpanWholenessBadge: Equatable, Sendable {
    case gap
    case partial

    static func of(_ whole: SpanWholeness) -> SpanWholenessBadge? {
        if whole.gapCount > 0 { return .gap }
        if whole.mayLackLines { return .partial }
        return nil
    }

    var text: String {
        switch self {
        case .gap: "gap"
        case .partial: "partial"
        }
    }

    static func help(for whole: SpanWholeness) -> String? {
        switch of(whole) {
        case nil:
            return nil
        case .gap:
            return "Ravine missed part of this span, so this total may be short"
        case .partial:
            var parts: [String] = []
            if whole.isCut { parts.append("older lines are past what the app holds") }
            if whole.unreadableCount > 0 {
                parts.append(whole.unreadableCount == 1 ? "1 line is unreadable" : "\(whole.unreadableCount) lines are unreadable")
            }
            if whole.receiptLeftOut != nil { parts.append("some receipt facts were left out") }
            if parts.isEmpty { return "This total may be short" }
            return "Partial total: \(parts.joined(separator: "; "))"
        }
    }
}

/// The chip beside a span total: amber `gap` only for a recorded gap, neutral `partial` for any
/// other incompleteness.
struct SpanWholenessChip: View {
    let whole: SpanWholeness

    var body: some View {
        if let badge = SpanWholenessBadge.of(whole) {
            let help = SpanWholenessBadge.help(for: whole) ?? ""
            switch badge {
            case .gap:
                AlertChip(tone: .amber, text: badge.text)
                    .help(help)
            case .partial:
                StatusBadge(text: badge.text, tone: .neutral, mono: false)
                    .help(help)
            }
        }
    }
}

/// Says what may be missing from a span: a gap Ravine recorded, or lines older than those held.
struct WorkspaceSpanNotices: View {
    let span: WorkspaceSpan
    var unreadableReveal: RecordLineID?
    var unreadableAutoExpand: Bool = false
    var failure: VerifyPin?
    var computerId: UInt64?

    @Environment(\.palette) private var palette

    var body: some View {
        if span.gapCount > 0 || span.isCut || !span.unreadable.isEmpty {
            VStack(spacing: 0) {
                if !span.unreadable.isEmpty {
                    UnreadableLinesNotice(
                        lines: span.unreadable, reveal: unreadableReveal, autoExpand: unreadableAutoExpand,
                        failedFrom: failure?.seq, computerId: computerId)
                }
                if span.gapCount > 0 {
                    HStack(spacing: 8) {
                        EpistemicRail(kind: .gap, alert: false)
                            .frame(height: 18)
                        StatusBadge(text: "RECORD GAP", tone: .attention, mono: false)
                        Text("Ravine missed part of this span, so this list may be incomplete.")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .frame(minHeight: Metrics.rowHeight + 4)
                    .background(palette.amberWash)
                    .accessibilityElement(children: .combine)
                }
                if span.isCut {
                    HStack(spacing: 8) {
                        Image(systemName: "scissors")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.ink3)
                            .frame(width: EpistemicRailGeometry.width)
                            .accessibilityHidden(true)
                        Text("Older lines are past what the app holds: \(RecordLog.limitText).")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .frame(minHeight: Metrics.rowHeight + 4)
                    .background(palette.plane)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// The lines of a span the app cannot read, apart from every kind: how many there are, and when
/// opened, each one's number and its bytes, escaped.
struct UnreadableLinesNotice: View {
    let lines: [PresentedUnreadableLine]
    var reveal: RecordLineID?
    var autoExpand: Bool = false
    var failedFrom: UInt64?
    var computerId: UInt64?

    @State private var isOpen = false
    @Environment(\.palette) private var palette

    private var expanded: Bool { autoExpand || isOpen }

    var body: some View {
        let spec = EpistemicVisualSpec.of(.unreadable)
        VStack(alignment: .leading, spacing: 0) {
            if autoExpand {
                headerRow(spec: spec, showChevron: false)
                    .frame(minHeight: Metrics.rowHeight + 4)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(spec.accessibilityText(summary))
            } else {
                Button {
                    isOpen.toggle()
                } label: {
                    headerRow(spec: spec, showChevron: true)
                }
                .buttonStyle(.plain)
                .frame(minHeight: Metrics.rowHeight + 4)
                .accessibilityLabel(spec.accessibilityText(summary))
                .accessibilityHint(expanded ? "Hides the lines" : "Shows each line as stored")
            }
            if expanded {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(lines.reversed()) { line in
                                unreadableRow(line, spec: spec)
                                    .id(line.id)
                            }
                        }
                        .padding(.bottom, autoExpand ? 10 : 4)
                    }
                    .frame(maxHeight: autoExpand ? .infinity : 160)
                    .onChange(of: reveal, initial: true) {
                        guard let reveal, let line = lines.first(where: { $0.scope == reveal.scope && $0.line.seq == reveal.seq })
                        else { return }
                        reader.scrollTo(line.id)
                    }
                }
            }
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(maxHeight: autoExpand ? .infinity : nil, alignment: .top)
        .background(palette.plane)
        .onChange(of: reveal, initial: true) {
            if reveal != nil { isOpen = true }
        }
    }

    private func headerRow(spec: EpistemicVisualSpec, showChevron: Bool) -> some View {
        HStack(spacing: 8) {
            EpistemicRail(kind: .unreadable, alert: false)
                .frame(height: 18)
            if let badge = spec.badgeText {
                StatusBadge(text: badge, tone: .neutral, mono: false)
            }
            Text(summary)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(2)
            Spacer(minLength: 0)
            if showChevron {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }

    private func unreadableRow(_ line: PresentedUnreadableLine, spec: EpistemicVisualSpec) -> some View {
        let tampered = computerId.map { line.scope == .computer($0) } == true &&
            line.line.seq.map { RecordIntegrity.isTampered(seq: $0, failedFrom: failedFrom) } == true
        return HStack(spacing: 8) {
            EpistemicRail(kind: .unreadable, tampered: tampered)
            VStack(alignment: .leading, spacing: 2) {
                Text(line.place)
                    .font(.ravine(.small))
                    .foregroundStyle(tampered ? palette.carmine : palette.ink2)
                Text(line.text)
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink)
                    .lineLimit(6)
                    .textSelection(.enabled)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spec.accessibilityText("\(line.place), \(line.spokenText)"))
    }

    private var summary: String {
        lines.count == 1 ? "\(PresentedUnreadableLine.title)." : "\(lines.count) lines this app cannot read."
    }
}

/// The record's own state, when it is not read: reading, not connected, unsupported, or failed
/// with a way to read it again. Nil when the record is read.
struct WorkspaceRecordState: View {
    let store: RavineStore
    let computerId: UInt64
    let span: WorkspaceSpan

    var body: some View {
        if let reason = span.unsupportedReason {
            WorkspaceNotice(symbol: "info.circle", text: reason)
        } else if let error = span.error {
            VStack(spacing: 8) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                ActionButton(title: "Try again", role: .secondary, size: .compact) {
                    Task { await store.loadRecords(computer: computerId, full: true) }
                }
            }
        } else if !span.isRead && !span.isConnected {
            WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
        } else if !span.isRead {
            WorkspaceLoadingLine(text: "Reading the record")
        } else if !span.window.isResolved {
            if let problem = span.boundsProblem {
                VStack(spacing: 8) {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
                    if span.isConnected {
                        ActionButton(title: "Try again", role: .secondary, size: .compact) {
                            Task {
                                if let key = span.receiptKey { await store.loadReceipt(key) }
                                for computer in span.boundsComputers { await store.loadCheckpoints(computer: computer) }
                            }
                        }
                    }
                }
            } else {
                WorkspaceLoadingLine(text: "Reading the bounds of this receipt")
            }
        }
    }

    /// Whether this view shows anything: the record is not read or the receipt not bounded.
    static func blocks(_ span: WorkspaceSpan) -> Bool {
        !span.isRead || !span.window.isResolved
    }
}

// MARK: - Actions

@MainActor
enum WorkspacePasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

@MainActor
enum WorkspaceFormat {
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("d MMM HH:mm")
        return f
    }()

    private static let dayOnlyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("d MMM")
        return f
    }()

    /// `14:02:11.204`, in the Mac's time zone.
    static func clock(_ date: Date) -> String { clockFormatter.string(from: date) }

    static func date(ns: Int64) -> Date { Date(timeIntervalSince1970: Double(ns) / 1_000_000_000) }

    static func day(ns: Int64) -> String { dayFormatter.string(from: date(ns: ns)) }

    /// Local date and wall-clock time to the millisecond (`7 Dec · 14:02:11.204`), matching the
    /// record list's local clock.
    static func localTimestamp(ns: Int64) -> String {
        "\(dayOnlyFormatter.string(from: date(ns: ns))) · \(RecorderModel.clock(ns: ns))"
    }

    static func bytes(_ n: UInt64) -> String { ByteText.of(n) }

    /// `#12 · before restore · 4 Dec 14:02`, with the checkpoint's name when it has one.
    static func checkpointLine(_ row: CheckpointRow) -> String {
        var parts = ["#\(row.id)"]
        if let name = row.label, !name.isEmpty { parts.append(name) }
        parts.append(row.trigger.workspaceTitle.lowercased())
        parts.append(day(ns: row.createdAtNs))
        return parts.joined(separator: " · ")
    }
}

// MARK: - Controls of the workspace

/// An opaque raised surface for the workspace's menus.
struct WorkspacePopover<Content: View>: View {
    var width: CGFloat = WorkspaceMetrics.popoverWidth
    @ViewBuilder var content: Content

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 2) { content }
            .padding(8)
            .frame(width: width, alignment: .leading)
            .machinedPopover()
            .presentationBackground(palette.e3)
    }
}

/// A compact filter field for the lenses that can be focused on demand when the `F` shortcut
/// fires. Shares `FieldShell` and visuals with `RavineTextField`.
struct WorkspaceFilterField: View {
    let placeholder: String
    @Binding var text: String
    var monospaced: Bool = false
    var symbol: String? = "magnifyingglass"
    var focusTrigger: UUID? = nil

    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette

    private var font: Font {
        let size = Metrics.controlTextSize(compact: true)
        return monospaced ? .ravineMono(size) : .ravine(size)
    }

    var body: some View {
        FieldShell(compact: true, symbol: symbol, isFocused: focused) {
            ZStack(alignment: .leading) {
                if text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused($focused)
                    .accessibilityLabel(placeholder)
            }
            .font(font)
            if !text.isEmpty {
                IconButton(symbol: "xmark.circle.fill", title: "Clear", compact: true) {
                    text = ""
                    focused = true
                }
            }
        }
        .onTapGesture { focused = true }
        .onChange(of: focusTrigger) { _, trigger in
            if trigger != nil { focused = true }
        }
    }
}

extension View {
    /// The same raised surface used by the workspace menus.
    func workspaceSheetSurface() -> some View {
        modifier(WorkspaceSheetSurface())
    }

    /// On macOS 26, a hard top edge for a scroll view that runs under an opaque bar or hairline,
    /// in place of the soft fade, which would blur rows into the bar.
    @ViewBuilder
    func workspaceHardScrollTop() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            self
        }
    }
}

private struct WorkspaceSheetSurface: ViewModifier {
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        content.presentationBackground(palette.e3)
    }
}

/// The title at the top of a workspace popover. It lines up with the text of the rows under it,
/// stands clear of the popover's top corners, and a long name loses its middle, never its ends.
struct WorkspacePopoverHeader: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        SectionHeader(title)
            .truncationMode(.middle)
            .padding(.horizontal, 6)
            .padding(.top, 4)
            .padding(.bottom, 2)
    }
}

extension View {
    /// A row of a workspace popover, with the family's hover, press and focus ring.
    func workspaceMenuRow(height: CGFloat = 26) -> some View {
        buttonStyle(WorkspaceMenuRowStyle(height: height)).focusEffectDisabled()
    }
}

/// A row of a workspace popover: full width, hover fill, one line.
struct WorkspaceMenuRowStyle: ButtonStyle {
    var height: CGFloat = 26

    func makeBody(configuration: Configuration) -> some View {
        WorkspaceMenuRowBody(configuration: configuration, height: height)
    }
}

private struct WorkspaceMenuRowBody: View {
    let configuration: ButtonStyleConfiguration
    let height: CGFloat

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    /// On macOS 26 the corners follow the popover's own, so a row at the top or the bottom keeps
    /// an even margin to the glass edge.
    private var rowShape: AnyShape {
        if #available(macOS 26, *) {
            return AnyShape(ConcentricRectangle(corners: .concentric(minimum: .fixed(Metrics.Radius.control)), isUniform: true))
        }
        return AnyShape(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
    }

    var body: some View {
        let shape = rowShape
        configuration.label
            .font(.ravine(.body))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .frame(minHeight: height)
            .background(shape.fill(configuration.isPressed ? palette.activeFill : (hovering && isEnabled ? palette.hover : .clear)))
            .overlay { FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control) }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
            .onHover { hovering = $0 }
            .ravineAnimation(Motion.hover, value: hovering)
    }
}

struct WorkspaceMenuRowLabel: View {
    let title: String
    let symbol: String
    let busy: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(title)
            Spacer(minLength: 8)
            if busy { BusySpinner(size: 10) }
        }
    }
}

struct WorkspaceMenuDivider: View {
    var body: some View {
        Hairline().padding(.vertical, 3).padding(.horizontal, 6)
    }
}

/// One checkpoint on one line: number, name, how it was taken and when.
struct WorkspaceCheckpointLine: View {
    let row: CheckpointRow
    var selected: Bool = false
    var mark: String?
    var markTone: StatusBadge.Tone = .attention

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(selected ? palette.ink : palette.ink3)
                .accessibilityHidden(true)
            Text(verbatim: "#\(row.id)")
                .font(.ravineMono(.body, weight: .medium))
                .foregroundStyle(palette.ink)
            if let name = row.label, !name.isEmpty {
                Text(name)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Text(row.trigger.workspaceTitle)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
            Spacer(minLength: 8)
            if let mark {
                StatusBadge(text: mark, tone: markTone, mono: false)
            }
            Text(WorkspaceFormat.day(ns: row.createdAtNs))
                .font(.ravine(.small))
                .monospacedDigit()
                .foregroundStyle(palette.ink2)
        }
    }
}

/// A short notice in a lens or a popover: a symbol and one or two lines of text.
struct WorkspaceNotice: View {
    enum Tone { case neutral, alert, attention }

    let symbol: String
    let text: String
    var tone: Tone = .neutral

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text)
                .font(.ravine(.small))
                .foregroundStyle(tone == .neutral ? palette.ink2 : color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var color: Color {
        switch tone {
        case .neutral: palette.ink3
        case .alert: palette.crimsonText
        case .attention: palette.amberText
        }
    }
}

/// A spinner and what is being read, in the place the answer will take.
struct WorkspaceLoadingLine: View {
    let text: String

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            BusySpinner(size: 10, color: palette.ink2)
            Text(text)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Names and values in two aligned columns.
struct WorkspaceFactGrid: View {
    struct Row {
        let key: String
        let value: String
        var help: String? = nil
    }

    let items: [Row]

    init(rows: [(String, String)]) {
        self.items = rows.map { Row(key: $0.0, value: $0.1) }
    }

    init(items: [Row]) {
        self.items = items
    }

    @Environment(\.palette) private var palette

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.key)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                    if let help = row.help {
                        valueText(row.value).help(help)
                    } else {
                        valueText(row.value)
                    }
                }
            }
        }
    }

    private func valueText(_ value: String) -> some View {
        Text(value)
            .font(.ravineMono(.body))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }
}

/// A record line as stored, pretty-printed and colored as JSON. The colored lines are made once
/// for each line and palette and kept, so a redraw of the view around it, such as a Copy button
/// turning to Copied, never parses or colors the JSON again.
struct WorkspaceRecordedJSON: View {
    let line: RecordLine
    var font: Font = .ravineMono(.body)

    @State private var cache = WorkspaceJSONCache()
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(cache.lines(of: line, palette: palette).enumerated()), id: \.offset) { _, text in
                Text(text)
                    .font(font)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The colored lines of the last record line shown. A class, so that filling it while the body
/// is read changes no state of the view.
final class WorkspaceJSONCache {
    private var raw: String?
    private var palette: Palette?
    private var rendered: [AttributedString] = []

    @MainActor
    func lines(of line: RecordLine, palette: Palette) -> [AttributedString] {
        if raw != line.raw || self.palette != palette {
            rendered = WorkspaceRecordText.prettyLines(line).map { CodeSyntax.render($0, language: .json, palette: palette) }
            raw = line.raw
            self.palette = palette
        }
        return rendered
    }
}

// MARK: - Words

extension CheckpointTrigger {
    var workspaceTitle: String {
        switch self {
        case .asked: "Asked"
        case .scheduled: "Scheduled"
        case .beforeRestore: "Before restore"
        case .beforeDrop: "Before drop"
        }
    }
}

extension ReceiptFactKind {
    var workspaceTitle: String {
        switch self {
        case .modelCall: "Model"
        case .toolCall: "Tool"
        case .fileChange: "File"
        case .hostReached: "Host"
        case .gap: "Gap"
        }
    }
}

extension OperationKind {
    var workspaceBusyTitle: String {
        switch self {
        case .setup: "Setting up"
        case .start: "Starting"
        case .stop: "Stopping"
        case .pause: "Pausing"
        case .resume: "Resuming"
        case .drop: "Dropping"
        case .setMode: "Changing network mode"
        case .allowHost: "Allowing host"
        case .revokeHost: "Revoking host"
        case .attachSecret: "Attaching secret"
        case .detachSecret: "Detaching secret"
        case .deleteSecret: "Deleting secret"
        case .createCheckpoint: "Taking checkpoint"
        case .restoreCheckpoint: "Restoring checkpoint"
        case .fork: "Forking"
        case .openLink: "Opening link"
        case .openPort: "Opening port"
        case .closePort: "Closing port"
        }
    }
}
