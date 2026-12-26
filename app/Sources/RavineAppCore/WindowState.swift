import Foundation
import Observation
import RavineClient

/// How a `PresenterView` update changes the inspected record line selection.
public enum RecordSelectionUpdate: Equatable, Sendable {
    case unchanged
    case none
    case line(UInt64)
}

/// View-local and per-host window state, cleanly decoupled from engine state (`PresenterBridge`).
///
/// Each host followed by `FleetStore` owns one `WindowState` holding navigation, per-computer lens
/// and receipt scope, peer tab ordering (persisted per engine history), History filters, toasts,
/// retry counter, extension-import UI state, and the `PresenterView` parameters synced to Zig.
@MainActor
@Observable
public final class WindowState {
    /// The host whose window state this represents (used for toast placement and view syncing).
    public let host: HostID

    // -----------------------------------------------------------------------------------------
    // Navigation & per-computer view choices
    // -----------------------------------------------------------------------------------------

    /// Which of the two levels is shown: Overview or a computer's workspace.
    public internal(set) var activeView: ActiveView = .overview {
        didSet {
            guard activeView != oldValue else { return }
            if selectedRecordSeq != nil { selectedRecordSeq = nil }
            if recordFilter != PresenterRecordFilter() { recordFilter = PresenterRecordFilter() }
            tracer?.record(category: .store, name: "window.activeView", fields: ["view": Self.traceName(activeView)])
        }
    }

    /// The computer shown in the workspace, or `nil` when on Overview.
    public var activeComputerId: UInt64? {
        if case .computer(let id) = activeView { return id }
        return nil
    }

    /// Which view can host a dock, based on the last reconciled projection (`nil` before any projection).
    public var visibleDockHost: ActiveView? {
        guard let present = presentComputers else { return nil }
        if let id = activeComputerId, present.contains(id) { return .computer(id) }
        return .overview
    }

    /// Which view can host a dock against an explicit `projection` (`nil` when `projection == nil`).
    public func visibleDockHost(in projection: RavineProjection?) -> ActiveView? {
        guard let projection else { return nil }
        if let id = activeComputerId, projection.computer(id) != nil { return .computer(id) }
        return .overview
    }

    /// The active Overview mode (Timeline vs History).
    public var overviewMode: OverviewMode = .timeline {
        didSet {
            guard overviewMode != oldValue else { return }
            tracer?.record(category: .store, name: "window.overviewMode", fields: ["mode": overviewMode.rawValue])
        }
    }

    public private(set) var scopeByComputer: [UInt64: ComputerScope] = [:]
    public private(set) var lensByComputer: [UInt64: ComputerLens] = [:]

    /// The order of peer computer tabs, persisted per engine history.
    public private(set) var peerTabOrder: [UInt64] = []

    // -----------------------------------------------------------------------------------------
    // Notices, History filters, retries & extension import
    // -----------------------------------------------------------------------------------------

    public private(set) var toasts = ToastQueue()

    /// History shows only this computer's entries when set.
    public var historyFilter: UInt64?
    /// History shows only entries of these display kinds when non-empty.
    public var historyKinds: Set<String> = []
    /// History shows only entries of these computer IDs when non-empty (cleared on history change).
    public var historyComputers: Set<UInt64> = []
    /// History shows only entries matching this text.
    public var historySearch: String = ""

    /// Incremented whenever the person asks to retry a failed read.
    public private(set) var triesAgain: UInt64 = 0

    /// UI state of the most recent extension manifest import initiated on this host.
    public private(set) var extensionImport: ExtensionImportState = .idle

    // -----------------------------------------------------------------------------------------
    // PresenterView inputs synced to Zig
    // -----------------------------------------------------------------------------------------

    /// Current Record lens filter pushed into `PresenterView`.
    public var recordFilter = PresenterRecordFilter()
    /// Currently inspected record line seq pushed into `PresenterView`.
    public var selectedRecordSeq: UInt64?
    /// Active dock asks kept up to date by the presenter while shown.
    public var activeDocks: [PresenterAsk] = []
    /// Currently visible extension panels kept folded by the presenter.
    public var visiblePanels: [PresenterView.Panel] = []

    // -----------------------------------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------------------------------

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let peerTabOrderKey: String
    @ObservationIgnored private let tracer: AppTracer?
    /// Engine history last reconciled against, so history changes reset history-scoped UI state.
    @ObservationIgnored private var currentHistory: String?
    /// Present computer IDs from the last reconciled projection (`nil` before any projection).
    private var presentComputers: Set<UInt64>?
    /// Computers already notified for a disk pause in the current history, and which cause was shown.
    @ObservationIgnored private var pauseTold: [UInt64: PauseCause] = [:]

    public init(
        host: HostID = .local,
        defaults: UserDefaults? = nil,
        peerTabOrderKey: String = "ravine.peerTabOrder",
        tracer: AppTracer? = nil
    ) {
        self.host = host
        self.defaults = defaults
        self.peerTabOrderKey = peerTabOrderKey
        self.tracer = tracer
    }

    // -----------------------------------------------------------------------------------------
    // Projection reconciliation
    // -----------------------------------------------------------------------------------------

    /// Reconciles per-history UI state, peer tab order, active computer validity, and disk-pause
    /// toasts against `projection`. Call whenever the host's projection updates.
    public func reconcile(with projection: RavineProjection?) {
        guard let projection else {
            presentComputers = nil
            return
        }
        if currentHistory != projection.history {
            // What was said before the first state is about no computer of another history.
            if currentHistory != nil, !toasts.items.isEmpty { toasts = ToastQueue() }
            currentHistory = projection.history
            scopeByComputer = [:]
            lensByComputer = [:]
            historyFilter = nil
            historyComputers = []
            activeView = .overview
            recordFilter = PresenterRecordFilter()
            selectedRecordSeq = nil
            activeDocks = []
            visiblePanels = []
            if extensionImport != .importing { extensionImport = .idle }
            pauseTold = [:]
            peerTabOrder = savedPeerTabOrder(projection.history)
        }
        let present = Set(projection.computers.map(\.id))
        presentComputers = present
        syncPeerTabs(for: projection)
        if case .computer(let id) = activeView, !present.contains(id) {
            activeView = .overview
        }
        scopeByComputer = scopeByComputer.filter { present.contains($0.key) }
        lensByComputer = lensByComputer.filter { present.contains($0.key) }
        let prunedDocks = activeDocks.filter { ask in
            guard let computer = Self.targetComputer(of: ask) else { return true }
            return present.contains(computer)
        }
        if prunedDocks != activeDocks { activeDocks = prunedDocks }
        reconcilePauseToasts(projection)
    }

    private func reconcilePauseToasts(_ projection: RavineProjection) {
        toasts.keep { about in
            switch about {
            case .paused(let id): projection.computer(id)?.pauseCause != nil
            }
        }
        pauseTold = pauseTold.filter { projection.computer($0.key)?.pauseCause != nil }
        for computer in projection.computers {
            guard let cause = computer.pauseCause else { continue }
            if pauseTold[computer.id] != cause {
                pauseTold[computer.id] = cause
                toasts.push(
                    .warning, UserText.paused(computer.name, for: cause, on: host),
                    about: .paused(computer: computer.id))
            }
        }
    }

    private static func targetComputer(of ask: PresenterAsk) -> UInt64? {
        switch ask {
        case .checkpoints(let c),
             .hosts(let c),
             .sshInfo(let c),
             .recordHead(let c),
             .receipts(let c, _, _),
             .receipt(let c, _, _),
             .diff(let c, _, _),
             .panel(let c, _, _):
            return c
        case .extension(_, let c):
            return c
        case .secrets, .extensions, .panels:
            return nil
        }
    }

    // -----------------------------------------------------------------------------------------
    // Navigation
    // -----------------------------------------------------------------------------------------

    public func showOverview(_ mode: OverviewMode? = nil) {
        if let mode { overviewMode = mode }
        activeView = .overview
    }

    /// Opens `id`'s workspace in live mode. When `projection` is supplied, ignores IDs not in `projection`.
    public func openComputer(_ id: UInt64, in projection: RavineProjection? = nil) {
        if let projection, projection.computer(id) == nil { return }
        if scopeByComputer[id] != .live { scopeByComputer[id] = .live }
        activeView = .computer(id)
    }

    /// Opens a receipt span on `id`. Returns `false` when the span is invalid or `id` is absent from `projection`.
    @discardableResult
    public func openReceipt(
        for id: UInt64, from: UInt64? = nil, to: UInt64, title: String? = nil, in projection: RavineProjection? = nil
    ) -> Bool {
        let span = from.map { ReceiptSpan(from: $0, to: to, title: title) } ?? ReceiptSpan(endingAt: to, title: title)
        return openReceipt(computer: id, span: span, in: projection)
    }

    @discardableResult
    public func openReceipt(computer id: UInt64, span: ReceiptSpan, in projection: RavineProjection? = nil) -> Bool {
        guard span.isValid else { return false }
        if let projection, projection.computer(id) == nil { return false }
        let target = ComputerScope.receipt(span)
        if scopeByComputer[id] != target { scopeByComputer[id] = target }
        activeView = .computer(id)
        return true
    }

    public func returnToLive(for id: UInt64, in projection: RavineProjection? = nil) {
        if let projection, projection.computer(id) == nil { return }
        if scopeByComputer[id] != .live { scopeByComputer[id] = .live }
    }

    public func returnToLive(computer id: UInt64, in projection: RavineProjection? = nil) {
        returnToLive(for: id, in: projection)
    }

    public func scope(of id: UInt64) -> ComputerScope { scopeByComputer[id] ?? .live }

    public func selectLens(_ lens: ComputerLens, for id: UInt64, in projection: RavineProjection? = nil) {
        if let projection, projection.computer(id) == nil { return }
        if lensByComputer[id] != lens { lensByComputer[id] = lens }
    }

    public func selectLens(_ lens: ComputerLens, computer id: UInt64, in projection: RavineProjection? = nil) {
        selectLens(lens, for: id, in: projection)
    }

    public func lens(of id: UInt64) -> ComputerLens { lensByComputer[id] ?? .record }

    // -----------------------------------------------------------------------------------------
    // Peer tabs
    // -----------------------------------------------------------------------------------------

    /// Computers of `projection`, ordered by `peerTabOrder` with any unordered computers appended.
    public func peerComputers(in projection: RavineProjection?) -> [ComputerRow] {
        guard let projection else { return [] }
        let byId = Dictionary(projection.computers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<UInt64>()
        var out = peerTabOrder.compactMap { id -> ComputerRow? in
            guard seen.insert(id).inserted else { return nil }
            return byId[id]
        }
        for c in projection.computers where seen.insert(c.id).inserted { out.append(c) }
        return out
    }

    /// Computers of a fleet host summary, ordered by `peerTabOrder` with any unordered computers appended.
    public func peerComputers(in host: PresenterHost?) -> [PresenterComputer] {
        guard let computers = host?.computers else { return [] }
        let byId = Dictionary(computers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<UInt64>()
        var out = peerTabOrder.compactMap { id -> PresenterComputer? in
            guard seen.insert(id).inserted else { return nil }
            return byId[id]
        }
        for c in computers where seen.insert(c.id).inserted { out.append(c) }
        return out
    }

    /// Moves the tabs at `offsets` to before `toOffset`, counted before any is moved.
    public func movePeerTab(fromOffsets offsets: IndexSet, toOffset: Int) {
        let valid = offsets.filter { $0 >= 0 && $0 < peerTabOrder.count }
        guard !valid.isEmpty else { return }
        let moving = valid.map { peerTabOrder[$0] }
        var rest = peerTabOrder.enumerated().filter { !valid.contains($0.offset) }.map(\.element)
        let target = toOffset - valid.filter { $0 < toOffset }.count
        rest.insert(contentsOf: moving, at: min(max(target, 0), rest.count))
        setPeerTabOrder(rest)
    }

    /// Moves tab `id` to just before tab `before`, or to the end when `before` is nil.
    public func movePeerTab(id: UInt64, before: UInt64?) {
        guard id != before, peerTabOrder.contains(id) else { return }
        var order = peerTabOrder.filter { $0 != id }
        let at = before.flatMap { b in order.firstIndex(of: b) } ?? order.count
        order.insert(id, at: at)
        setPeerTabOrder(order)
    }

    private func tabKey(_ history: String) -> String { "\(peerTabOrderKey).\(history)" }

    private func savedPeerTabOrder(_ history: String) -> [UInt64] {
        let saved = (defaults?.array(forKey: tabKey(history)) as? [NSNumber])?.map(\.uint64Value) ?? []
        var seen = Set<UInt64>()
        return saved.filter { seen.insert($0).inserted }
    }

    private func syncPeerTabs(for projection: RavineProjection) {
        let present = Set(projection.computers.map(\.id))
        var seen = Set<UInt64>()
        var order = peerTabOrder.filter { present.contains($0) && seen.insert($0).inserted }
        for c in projection.computers where seen.insert(c.id).inserted { order.append(c.id) }
        setPeerTabOrder(order)
    }

    private func setPeerTabOrder(_ order: [UInt64]) {
        guard order != peerTabOrder else { return }
        peerTabOrder = order
        if let history = currentHistory {
            defaults?.set(order.map { NSNumber(value: $0) }, forKey: tabKey(history))
        }
    }

    // -----------------------------------------------------------------------------------------
    // Toasts, retries & extension import
    // -----------------------------------------------------------------------------------------

    @discardableResult
    public func pushToast(
        _ kind: ToastItem.Kind, _ message: String, detail: ToastItem.CopyableDetail? = nil, about: ToastItem.Subject? = nil
    ) -> UInt64 {
        toasts.push(kind, message, detail: detail, about: about)
    }

    public func dismissToast(_ id: UInt64) { toasts.dismiss(id) }

    public func previewFailed(_ error: RavineError) {
        toasts.push(.error, host.placed(ActionEnd.refused(error).text ?? error.userMessage))
    }

    public func recipeFailed(computer: String, recipe: String, _ why: String) {
        toasts.push(.error, UserText.recipeFailed(computer, from: recipe, why))
    }

    public func tryAgain() { triesAgain += 1 }

    public func setExtensionImport(_ state: ExtensionImportState) {
        extensionImport = state
    }

    public func noteImportUnreadable(_ why: String) {
        if extensionImport != .importing { extensionImport = .unreadable(why) }
    }

    public func clearExtensionImport() {
        if extensionImport != .importing { extensionImport = .idle }
    }

    /// Imports an in-memory extension manifest through `bridge` and tracks UI progress in `extensionImport`.
    @discardableResult
    public func importExtension(manifest: Data, via bridge: PresenterBridge, on host: HostID? = nil) async -> ExtensionImportState {
        let target = host ?? self.host
        guard bridge.connectionState(on: target).isLive else {
            let error = RavineError.failed(.engineUnreachable, message: "")
            extensionImport = .failed(error)
            toasts.push(.warning, UserText.notConnectedForAction)
            return extensionImport
        }
        guard extensionImport != .importing else { return extensionImport }
        extensionImport = .importing
        return await performExtensionImport(manifest, path: "", via: bridge, on: target)
    }

    /// Reads a manifest file off the main actor, checks companion files, and imports it through `bridge`.
    @discardableResult
    public func importExtension(file url: URL, via bridge: PresenterBridge, on host: HostID? = nil) async -> ExtensionImportState {
        guard extensionImport != .importing else { return extensionImport }
        extensionImport = .importing
        switch await ManifestFile.read(url) {
        case .success(let data):
            let target = host ?? self.host
            guard bridge.connectionState(on: target).isLive else {
                let error = RavineError.failed(.engineUnreachable, message: "")
                extensionImport = .failed(error)
                toasts.push(.warning, UserText.notConnectedForAction)
                return extensionImport
            }
            return await performExtensionImport(data, path: url.path, via: bridge, on: target)
        case .failure(.tooLarge):
            extensionImport = .refused(
                ExtensionImportRefusal(code: .manifestRefused, reason: "tooLarge", field: "")
                    .explained(path: url.path, manifest: Data()))
        case .failure(.unreadable(let why)):
            extensionImport = .unreadable(why)
        }
        return extensionImport
    }

    private func performExtensionImport(
        _ manifest: Data, path: String, via bridge: PresenterBridge, on target: HostID
    ) async -> ExtensionImportState {
        let fileRefusal: ExtensionImportRefusal? = if path.isEmpty {
            refusedExtensionFile(path: path, manifest: manifest)
        } else {
            await Task.detached(priority: .userInitiated) {
                refusedExtensionFile(path: path, manifest: manifest)
            }.value
        }
        if let refused = fileRefusal {
            extensionImport = .refused(refused)
            return extensionImport
        }
        do throws(RavineError) {
            switch try await bridge.importExtension(manifest: manifest, on: target) {
            case .imported(let id, let digest):
                extensionImport = .imported(id: id, digest: digest)
            case .refused(let refusal):
                let explained = path.isEmpty
                    ? refusal.explained(path: path, manifest: manifest)
                    : await Task.detached(priority: .userInitiated) {
                        refusal.explained(path: path, manifest: manifest)
                    }.value
                extensionImport = .refused(explained)
            }
        } catch {
            extensionImport = .failed(error)
        }
        return extensionImport
    }

    // -----------------------------------------------------------------------------------------
    // Syncing PresenterView into Zig
    // -----------------------------------------------------------------------------------------

    /// Sets or clears the currently inspected record line sequence number.
    public func selectRecordLine(_ seq: UInt64?) {
        if selectedRecordSeq != seq { selectedRecordSeq = seq }
    }

    /// Builds the `PresenterView` matching this window's current state (with optional per-field overrides).
    public func presenterView(
        record: PresenterRecordFilter? = nil,
        selected: RecordSelectionUpdate = .unchanged,
        docks: [PresenterAsk]? = nil,
        visiblePanels: [PresenterView.Panel]? = nil
    ) -> PresenterView {
        let computer = activeComputerId
        let lens: PresenterView.Lens = computer.map { PresenterView.Lens(lens(of: $0)) } ?? .record
        let scope: PresenterView.Scope? = computer.flatMap { id in
            if case .receipt(let span) = self.scope(of: id) { PresenterView.Scope(span) } else { nil }
        }
        let resolvedSelected: UInt64? = switch selected {
        case .unchanged: selectedRecordSeq
        case .none: nil
        case .line(let seq): seq
        }
        return PresenterView(
            host: 0,
            computer: computer,
            lens: lens,
            scope: scope,
            record: computer == nil ? PresenterRecordFilter() : (record ?? recordFilter).clamped(),
            selected: computer == nil ? nil : resolvedSelected,
            docks: docks ?? activeDocks,
            visiblePanels: visiblePanels ?? self.visiblePanels)
    }

    /// Updates any supplied view parameters and pushes the resulting `PresenterView` into `bridge`.
    /// Leaves local window state unchanged if `bridge.show` fails.
    public func syncView(
        to bridge: PresenterBridge,
        host: HostID? = nil,
        record: PresenterRecordFilter? = nil,
        selected: RecordSelectionUpdate = .unchanged,
        docks: [PresenterAsk]? = nil,
        visiblePanels: [PresenterView.Panel]? = nil
    ) throws(RavineError) {
        let nextRecord = record?.clamped()
        let view = presenterView(
            record: nextRecord,
            selected: selected,
            docks: docks,
            visiblePanels: visiblePanels)
        try bridge.show(view, on: host ?? self.host)
        if let nextRecord {
            recordFilter = nextRecord
        } else if activeComputerId != nil {
            let bounded = recordFilter.clamped()
            if bounded != recordFilter { recordFilter = bounded }
        }
        switch selected {
        case .unchanged: break
        case .none: selectedRecordSeq = nil
        case .line(let seq): selectedRecordSeq = seq
        }
        if let docks { activeDocks = docks }
        if let visiblePanels { self.visiblePanels = visiblePanels }
    }

    private static func traceName(_ view: ActiveView) -> String {
        switch view {
        case .overview: "overview"
        case .computer(let id): "computer:\(id)"
        }
    }
}
