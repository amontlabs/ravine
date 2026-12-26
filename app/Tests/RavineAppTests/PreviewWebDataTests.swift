import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// When the web data previews saved (cookies, sign-ins) is removed. The data stores are the
// test's: it answers each listing and each removal when it chooses.

@MainActor
private final class PreviewWebDataFixture {
    let folder: URL
    let registry: HostRegistry
    let backend: TestPresenterBackend
    let bridge: PresenterBridge
    let fleet: FleetStore
    private let hostIndices: [HostID: UInt32]

    init(remotes: [String] = ["devbox"]) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-webdata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        registry = HostRegistry(dataDirectory: folder.path)
        var entries: [HostEntry] = []
        for name in remotes {
            let entry = HostEntry(name: name, sshTarget: "me@\(name)")
            try registry.add(entry, nowNs: 1)
            entries.append(entry)
        }
        let hosts: [(HostID, PresenterHostConfig)] = [(.local, .local(dataDirectory: folder.path))]
            + entries.map { ($0.id, $0.presenterConfig) }
        var indices: [HostID: UInt32] = [:]
        for (i, pair) in hosts.enumerated() { indices[pair.0] = UInt32(i) }
        hostIndices = indices
        backend = TestPresenterBackend(hostNames: [nil] + remotes.map(Optional.some))
        bridge = try PresenterBridge(client: backend, hosts: hosts)
        // Start hosts unanswered (`history == nil`, `computers == nil`) until staged explicitly.
        for (host, idx) in indices {
            _ = host
            backend.modifyHost(idx) {
                $0.phase = .connecting
                $0.history = nil
                $0.computers = nil
                $0.projection = nil
            }
        }
        backend.bump(.fleet, notify: false)
        bridge.sync()
        fleet = FleetStore(
            bridge: bridge,
            registry: registry,
            userSshConfig: folder.appendingPathComponent("user_ssh_config").path,
            defaults: nil,
            cliLinkReader: FleetHarness.noCliLink)
        fleet.sync()
    }

    func stage(
        _ computers: [JSONValue] = [],
        ports: [JSONValue] = [],
        history: String,
        on host: HostID = .local,
        phase: PresenterHost.Phase = .live
    ) {
        let idx = hostIndices[host] ?? 0
        backend.stageProjection(
            PresenterTestWire.projection(history: history, computers: computers, ports: ports),
            host: idx, phase: phase, notify: false)
        fleet.sync()
    }

    func cleanUp() async {
        await fleet.stopRemoteHosts()
        try? await bridge.close()
        try? FileManager.default.removeItem(at: folder)
    }
}

@Suite(.serialized) @MainActor struct PreviewWebDataTests {
    let devbox = HostID.remote("devbox")
    let localHistory = PresenterTestWire.historyHex(1)
    let remoteHistory = PresenterTestWire.historyHex(2)

    @MainActor final class Stores {
        var ids: Set<UUID>
        private(set) var lists: [([UUID]) -> Void] = []
        private(set) var removals: [() -> Void] = []

        init(_ ids: Set<UUID>) { self.ids = ids }

        var windows: PreviewWindows {
            PreviewWindows(webData: .init(
                list: { self.lists.append($0) },
                remove: { id, reply in self.removals.append { self.ids.remove(id); reply() } }))
        }

        /// Answers the oldest listing with the ids there are now.
        func answerList() { if !lists.isEmpty { lists.removeFirst()(Array(ids)) } }
        func answerRemovals() {
            let asked = removals
            removals = []
            for removal in asked { removal() }
        }
        /// Answers everything asked until nothing is.
        func answerAll() { while !lists.isEmpty || !removals.isEmpty { answerList(); answerRemovals() } }
    }

    private func id(_ history: String, _ computer: UInt64) -> UUID {
        PortPreview.dataStoreID(history: history, computer: computer)
    }

    /// A window that notes what it may load and whether it was closed.
    @MainActor private final class NotedWindow: PreviewWindow {
        let proxy: UInt64
        private(set) var allowed: Set<PortPreview.Address>
        private(set) var isClosed = false

        init(_ target: PortPreview.Target) { (proxy, allowed) = (target.proxy, target.addresses) }

        func start() {}
        func allow(_ addresses: Set<PortPreview.Address>) { allowed = addresses }
        func load(_ url: URL, title: String) {}
        func bringForward() {}
        func closeWindow() { isClosed = true }
    }

    /// The window of a preview stays open when the app goes on to show another server. It loads what its
    /// computer has open there, and closes with its proxy.
    @Test(arguments: [PortState.closing, nil]) func aPreviewFollowsItsServerWhileAnotherIsShown(_ proxyEnds: PortState?) async throws {
        let f = try PreviewWebDataFixture()
        let web = PresenterTestWire.computerRow(id: 1, name: "web", state: .running)
        func port(_ id: UInt64, _ guest: UInt16, _ kind: PortKind = .forward, _ state: PortState = .open) -> JSONValue {
            PresenterTestWire.portRow(id: id, computer: 1, guestPort: guest, hostPort: 41_000 + UInt16(id), kind: kind, state: state)
        }
        f.stage([web], history: localHistory)
        f.stage([web], ports: [port(1, 0, .preview), port(2, 3000)], history: remoteHistory, on: devbox)
        f.fleet.select(host: devbox)
        f.fleet.sync()
        let shown = try #require(f.bridge.projection)
        #expect(f.bridge.shownHost == devbox && shown.history == remoteHistory)
        let target = try #require(PortPreview.target(computer: 1, guestPort: 3000, in: shown))
        var made: [NotedWindow] = []
        let windows = PreviewWindows(webData: .init(list: { _ in }, remove: { _, _ in })) { target, _, _, _ in
            made.append(NotedWindow(target))
            return made.last!
        }
        windows.show(target, key: nil, computerName: "web", bridge: f.bridge, host: devbox, window: f.fleet.window(for: devbox))
        let window = try #require(made.first)

        f.fleet.select(host: .local)
        f.fleet.sync()
        windows.sync(fleet: f.fleet)
        #expect(f.bridge.shownHost == .local && !window.isClosed)
        #expect(window.allowed.map(\.guestPort) == [3000])

        let before = PreviewKeep(host: devbox, bridge: f.bridge)
        f.stage([web], ports: [port(1, 0, .preview), port(3, 5173)], history: remoteHistory, on: devbox)
        #expect(PreviewKeep(host: devbox, bridge: f.bridge) != before, "what tells the app to look again")
        windows.sync(fleet: f.fleet)
        #expect(!window.isClosed && window.allowed.map(\.guestPort) == [5173])

        f.stage([web], ports: proxyEnds.map { [port(1, 0, .preview, $0)] } ?? [], history: remoteHistory, on: devbox)
        windows.sync(fleet: f.fleet)
        #expect(window.isClosed)
        await f.cleanUp()
    }

    @Test func aServerThatHasNotAnsweredLosesNoWebData() async throws {
        let f = try PreviewWebDataFixture()
        let kept = id(remoteHistory, 1), gone = UUID()
        let stores = Stores([kept, gone])
        let windows = stores.windows

        // This Mac alone has given its state; devbox has not answered yet.
        f.stage([], history: localHistory, on: .local)
        windows.sync(fleet: f.fleet)
        stores.answerAll()
        #expect(stores.ids == [kept, gone])

        // Once devbox answers with computer #1, stale UUID is removed while computer #1's data stays.
        f.stage([PresenterTestWire.computerRow(id: 1, name: "api", state: .stopped)], history: remoteHistory, on: devbox)
        windows.sync(fleet: f.fleet)
        stores.answerAll()
        #expect(stores.ids == [kept])
        await f.cleanUp()
    }

    @Test func aServerTakenOffTheListNoLongerHoldsBackTheRemoval() async throws {
        let f = try PreviewWebDataFixture()
        let gone = UUID()
        let stores = Stores([gone])
        let windows = stores.windows
        f.stage([], history: localHistory, on: .local)
        windows.sync(fleet: f.fleet)
        stores.answerAll()
        #expect(stores.ids == [gone])

        try await f.fleet.removeHost("devbox")
        windows.sync(fleet: f.fleet)
        stores.answerAll()
        #expect(stores.ids.isEmpty)
        await f.cleanUp()
    }

    @Test func aListOfServersThatCannotBeReadRemovesNoWebData() async throws {
        let f = try PreviewWebDataFixture(remotes: [])
        try Data("{".utf8).write(to: f.folder.appendingPathComponent("hosts.json"))
        let corruptHarness = try PresenterHarness(hosts: [.local])
        corruptHarness.stageProjection(PresenterTestWire.projection(history: localHistory), on: .local)
        let fleet = FleetStore(
            bridge: corruptHarness.bridge,
            registry: f.registry,
            userSshConfig: f.folder.appendingPathComponent("user_ssh_config").path,
            defaults: nil,
            cliLinkReader: FleetHarness.noCliLink)
        fleet.sync()
        #expect(fleet.registryError != nil)

        let stores = Stores([UUID()])
        let windows = stores.windows
        windows.sync(fleet: fleet)
        stores.answerAll()
        #expect(stores.ids.count == 1)
        await fleet.stopRemoteHosts()
        await corruptHarness.close()
        await f.cleanUp()
    }

    @Test func aComputerMadeWhileTheRemovalLooksKeepsItsWebData() async throws {
        let f = try PreviewWebDataFixture(remotes: [])
        let stores = Stores([])
        let windows = stores.windows
        f.stage([], history: localHistory, on: .local)
        windows.sync(fleet: f.fleet)

        // The computer is set up and previewed before WebKit answers the listing.
        f.stage([PresenterTestWire.computerRow(id: 1, name: "api", state: .stopped)], history: localHistory, on: .local)
        let kept = id(localHistory, 1)
        stores.ids.insert(kept)
        windows.sync(fleet: f.fleet)
        stores.answerAll()
        #expect(stores.ids == [kept])
        await f.cleanUp()
    }

    @Test func aComputerDroppedWhileARemovalRunsLosesItsWebDataAfterIt() async throws {
        let f = try PreviewWebDataFixture(remotes: [])
        f.stage([PresenterTestWire.computerRow(id: 1, name: "api", state: .stopped)], history: localHistory, on: .local)
        let stores = Stores([id(localHistory, 1), UUID()])
        let windows = stores.windows
        windows.sync(fleet: f.fleet)
        stores.answerList()

        // Drop computer #1 while removal of the earlier stale UUID is still in flight.
        f.stage([], history: localHistory, on: .local)
        windows.sync(fleet: f.fleet)
        stores.answerAll()
        #expect(stores.ids.isEmpty)
        await f.cleanUp()
    }
}
