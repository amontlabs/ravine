import AppKit
import RavineAppCore
import RavineClient

extension RavineStore {
    /// The computer the window shows, if it shows one.
    var activeComputerId: UInt64? {
        if case .computer(let id) = activeView { return id }
        return nil
    }

    var visibleDockHost: DockHost? {
        guard let projection else { return nil }
        if let id = activeComputerId, projection.computer(id) != nil { return .computer(id) }
        return .overview
    }

    /// Every computer, in the order used by the Go menu and computer switcher.
    var peerComputers: [ComputerRow] {
        guard let p = projection else { return [] }
        let byId = Dictionary(p.computers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<UInt64>()
        var out = peerTabOrder.compactMap { id -> ComputerRow? in
            guard seen.insert(id).inserted else { return nil }
            return byId[id]
        }
        for c in p.computers where seen.insert(c.id).inserted { out.append(c) }
        return out
    }

    /// The mark of the connection to the engine.
    var connectionMark: EngineConnection {
        switch connectionState {
        case .live: .connected
        case .syncing, .resyncing: .connecting
        case .disconnected: .disconnected
        }
    }

    /// The name of a computer the engine's state holds or held in this history, also of one dropped
    /// before the app started, which only the record names.
    func computerName(_ id: UInt64) -> String? {
        projection?.computer(id)?.name ?? observedComputerNames[id] ?? historyComputerNames[id]
    }
}

@MainActor
enum FleetFollow {
    static let pollSeconds: Double = 4

    /// Reads what is new in the records of the computers of `store` that run, at once and every few
    /// seconds while `isShown`, until the task is cancelled or the engine is gone.
    static func follow(store: RavineStore, while isShown: @MainActor () -> Bool) async {
        while !Task.isCancelled && store.connectionState.isLive {
            if isShown() { await store.pollFleetRecords(activeOnly: true) }
            do { try await Task.sleep(for: .seconds(pollSeconds)) } catch { return }
        }
    }

    struct ClockEntry: Equatable {
        let id: UInt64
        let nextChangeNs: Int64?
    }

    static var isVisible: Bool {
        (RavineMainWindow.current ?? NSApp.mainWindow)?.occlusionState.contains(.visible) ?? false
    }

    static func apertureClockKey(store: RavineStore) -> [ClockEntry] {
        store.fleetSummary.computers.map {
            ClockEntry(id: $0.id, nextChangeNs: store.feed($0.id).aperture.nextChangeNs)
        }
    }

    static func nextApertureChange(store: RavineStore) -> Int64? {
        store.fleetSummary.computers.compactMap { store.feed($0.id).aperture.nextChangeNs }.min()
    }
}

/// Why there is no state of an engine to show yet.
enum EngineWait: Equatable {
    /// This Mac's engine is slow to start.
    case starting
    /// This Mac's engine does not run.
    case notRunning
    /// The server does not answer. Starting an engine on this Mac would change nothing.
    case outOfReach(String)
    case failed(String)

    static func of(_ error: RavineError?, on host: HostID) -> EngineWait {
        if error == .stillStarting { return .starting }
        switch error {
        case nil, .failed(.engineUnreachable, _)?: return host.isRemote ? .outOfReach(host.displayName) : .notRunning
        case let error?: return .failed(error.userMessage)
        }
    }
}
