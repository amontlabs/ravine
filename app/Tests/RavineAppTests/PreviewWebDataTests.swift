import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// When the web data previews saved (cookies, sign-ins) is removed. The data stores are the
// test's: it answers each listing and each removal when it chooses.

@Suite(.serialized) @MainActor struct PreviewWebDataTests {
    let devbox = HostID.remote("devbox")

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

    private func id(_ engine: FakeEngine, _ computer: UInt64) -> UUID {
        PortPreview.dataStoreID(history: engine.currentProjection.history, computer: computer)
    }

    @Test func aServerThatHasNotAnsweredLosesNoWebData() async throws {
        let h = try FleetHarness()
        let remote = h.remote()
        let kept = id(remote, 1), gone = UUID()
        let stores = Stores([kept, gone])
        let windows = stores.windows
        // This Mac alone has given its state.
        h.fleet.local.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        windows.sync(fleet: h.fleet)
        stores.answerAll()
        #expect(stores.ids == [kept, gone])

        h.fleet.start()
        try await h.settle(devbox, remote, "devbox live")
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox, remote)
        let computer = try #require(remote.currentState.computers.first?.id)
        stores.ids.insert(id(remote, computer))
        windows.sync(fleet: h.fleet)
        stores.answerAll()
        #expect(stores.ids == [id(remote, computer)])
        await h.cleanUp()
    }

    @Test func aServerTakenOffTheListNoLongerHoldsBackTheRemoval() async throws {
        let h = try FleetHarness()
        let gone = UUID()
        let stores = Stores([gone])
        let windows = stores.windows
        h.fleet.local.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        windows.sync(fleet: h.fleet)
        stores.answerAll()
        #expect(stores.ids == [gone])
        try await h.fleet.removeHost("devbox")
        windows.sync(fleet: h.fleet)
        stores.answerAll()
        #expect(stores.ids.isEmpty)
        await h.cleanUp()
    }

    @Test func aListOfServersThatCannotBeReadRemovesNoWebData() async throws {
        let h = try FleetHarness()
        try Data("{".utf8).write(to: h.folder.appendingPathComponent("hosts.json"))
        let fleet = FleetStore(
            local: FleetHarness.store(of: h.localEngine), registry: h.registry,
            transportFactory: { FakeRemoteTransport(endpoint: $0.endpoint, engine: FakeEngine(), platform: nil) },
            userSshConfig: h.folder.appendingPathComponent("user_ssh_config").path,
            cliLinkReader: FleetHarness.noCliLink)
        #expect(fleet.registryError != nil)
        let stores = Stores([UUID()])
        let windows = stores.windows
        fleet.local.start()
        try await h.eventually("this Mac live") { fleet.local.connectionState == .live && fleet.local.projection != nil }
        windows.sync(fleet: fleet)
        stores.answerAll()
        #expect(stores.ids.count == 1)
        await fleet.stopRemoteHosts()
        await fleet.local.stop()
        await h.cleanUp()
    }

    @Test func aComputerMadeWhileTheRemovalLooksKeepsItsWebData() async throws {
        let h = try FleetHarness(remotes: [:])
        let stores = Stores([])
        let windows = stores.windows
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        windows.sync(fleet: h.fleet)
        // The computer is set up and previewed before WebKit answers the listing.
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local, h.localEngine)
        let computer = try #require(h.localEngine.currentState.computers.first?.id)
        let kept = id(h.localEngine, computer)
        stores.ids.insert(kept)
        windows.sync(fleet: h.fleet)
        stores.answerAll()
        #expect(stores.ids == [kept])
        await h.cleanUp()
    }

    @Test func aComputerDroppedWhileARemovalRunsLosesItsWebDataAfterIt() async throws {
        let h = try FleetHarness(remotes: [:])
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local, h.localEngine)
        let computer = try #require(h.localEngine.currentState.computers.first?.id)
        let stores = Stores([id(h.localEngine, computer), UUID()])
        let windows = stores.windows
        windows.sync(fleet: h.fleet)
        stores.answerList()
        try await h.run(.drop(computer: computer), on: .local, h.localEngine)
        // The last change of state there is: nothing syncs again after it.
        windows.sync(fleet: h.fleet)
        stores.answerAll()
        #expect(stores.ids.isEmpty)
        await h.cleanUp()
    }
}
