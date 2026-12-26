import AppKit
import Foundation
import Observation
import RavineAppCore
import RavineClient

extension ActiveView {
    var dockHost: DockHost {
        switch self {
        case .overview: .overview
        case .computer(let id): .computer(id)
        }
    }
}

extension WindowState {
    /// Which dock host is currently valid for `projection`, or `nil` before any projection.
    func dockHost(in projection: RavineProjection?) -> DockHost? {
        visibleDockHost(in: projection)?.dockHost
    }
}

extension ConnectionState {
    /// The mark of the connection to the engine.
    var connectionMark: EngineConnection {
        switch self {
        case .live: .connected
        case .syncing, .resyncing: .connecting
        case .disconnected: .disconnected
        }
    }
}

extension PresenterBridge {
    /// The mark of the connection to `host` (or the host shown).
    func connectionMark(on host: HostID? = nil) -> EngineConnection {
        connectionState(on: host).connectionMark
    }

    /// The mark of the connection to the host shown.
    var connectionMark: EngineConnection { connectionMark(on: nil) }

    /// The name of a computer the engine's state holds or held in this history, including one
    /// dropped before the app started (from `historyNames` when known).
    func computerName(_ id: UInt64, historyNames: [UInt64: String], on host: HostID? = nil) -> String? {
        computerName(id, on: host) ?? historyNames[id]
    }
}

/// Observable clock bumped whenever an aperture's `nextChangeNs` passes so aperture views redraw
/// without timer polling.
@MainActor @Observable
final class ApertureClock {
    private(set) var tick: UInt64 = 0

    func advance() { tick &+= 1 }
}

@MainActor
enum FleetFollow {
    static let pollSeconds: Double = 4
    static let clock = ApertureClock()
    private static var activeFollowers: [ObjectIdentifier: Set<UUID>] = [:]

    /// Keeps `pollsFleet` enabled on `bridge` while `isShown` holds and `host` is live, until
    /// cancelled. Multiple concurrent callers (e.g. main window + menu bar deck) share
    /// reference-counted polling without switching `bridge.shownHost`.
    static func follow(
        bridge: PresenterBridge,
        window: WindowState,
        host: HostID? = nil,
        while isShown: @MainActor () -> Bool
    ) async {
        let token = UUID()
        let bridgeKey = ObjectIdentifier(bridge)
        let target = host ?? window.host
        func syncPolling(_ wanted: Bool) {
            if wanted {
                activeFollowers[bridgeKey, default: []].insert(token)
            } else {
                activeFollowers[bridgeKey]?.remove(token)
                if activeFollowers[bridgeKey]?.isEmpty == true {
                    activeFollowers.removeValue(forKey: bridgeKey)
                }
            }
            let shouldPoll = !(activeFollowers[bridgeKey]?.isEmpty ?? true)
            if window.pollsFleet != shouldPoll { window.pollsFleet = shouldPoll }
            var view = bridge.view
            if view.pollsFleet != shouldPoll, let shown = bridge.shownHost {
                view.pollsFleet = shouldPoll
                try? bridge.show(view, on: shown)
            }
        }
        defer { syncPolling(false) }
        while !Task.isCancelled && bridge.connectionState(on: target).isLive {
            syncPolling(isShown())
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

    static func apertureClockKey(
        bridge: PresenterBridge,
        on host: HostID? = nil,
        nowNs: Int64 = GrainBenchClock.nowNs()
    ) -> [ClockEntry] {
        _ = clock.tick
        let resolved = host ?? bridge.shownHost
        let computers = resolved.flatMap { bridge.host($0)?.summary.computers } ?? bridge.fleetSummary.computers
        return computers.map { computer in
            let next = try? bridge.stratumCounts(computer: computer.id, nowNs: nowNs, on: resolved).nextChangeNs
            return ClockEntry(id: computer.id, nextChangeNs: next)
        }
    }

    static func nextApertureChange(
        bridge: PresenterBridge,
        on host: HostID? = nil,
        nowNs: Int64 = GrainBenchClock.nowNs()
    ) -> Int64? {
        let resolved = host ?? bridge.shownHost
        let computers = resolved.flatMap { bridge.host($0)?.summary.computers } ?? bridge.fleetSummary.computers
        return computers.compactMap { computer in
            try? bridge.stratumCounts(computer: computer.id, nowNs: nowNs, on: resolved).nextChangeNs
        }.min()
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
