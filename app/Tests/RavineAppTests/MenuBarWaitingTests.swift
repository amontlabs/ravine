import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The number beside the mark in the menu bar, and what VoiceOver reads for it.

@Suite(.serialized) @MainActor struct MenuBarWaitingTests {
    let devbox = HostID.remote("devbox")

    @Test func theMenuBarCountsHeldRequestsAndLinksOfEveryServer() async throws {
        let h = try FleetHarness()
        let remote = h.remote()
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.settle(devbox, remote, "devbox live")
        #expect(MenuBarWaiting(fleet: h.fleet).badge == nil)
        #expect(MenuBarWaiting(fleet: h.fleet).accessibilityLabel == "Ravine")
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local, h.localEngine)
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox, remote)
        let localId = try #require(h.localEngine.currentState.computers.first?.id)
        let remoteId = try #require(remote.currentState.computers.first?.id)

        // A link alone shows a number.
        _ = try #require(h.localEngine.requestLink(localId))
        try await h.settle(.local, h.localEngine, "the link of this Mac")
        #expect(MenuBarWaiting(fleet: h.fleet).badge == "1")

        _ = try #require(remote.requestLink(remoteId))
        _ = try #require(remote.requestLink(remoteId))
        _ = remote.holdRequest(remoteId, host: "registry.npmjs.org", path: "/left-pad")
        try await h.eventually("the held request of devbox") { h.fleet.pendingAsks.count == 1 }
        try await h.settle(devbox, remote, "the links of devbox")
        #expect(MenuBarWaiting(fleet: h.fleet).badge == "4")
        #expect(MenuBarWaiting(fleet: h.fleet).accessibilityLabel == "Ravine, 4 waiting")
        // The panel lists this Mac's links one by one, and says where the rest waits.
        #expect(MenuBarWaiting(fleet: h.fleet).places == [.init(host: devbox, text: "devbox: 1 held request, 2 links")])
        _ = h.localEngine.holdRequest(localId, host: "api.github.com")
        _ = h.localEngine.holdRequest(localId, host: "example.com", path: "/longer")
        try await h.eventually("the held requests of this Mac") { h.fleet.pendingAsks.count == 3 }
        #expect(MenuBarWaiting(fleet: h.fleet).places.map(\.text) == ["This Mac: 2 held requests", "devbox: 1 held request, 2 links"])
        #expect(MenuBarWaiting(fleet: h.fleet).badge == "6")

        // Nothing of a server not reached can be answered: neither its requests nor its links.
        remote.crash()
        try await h.eventually("devbox offline") { !h.fleet.reachability(of: devbox).isLive }
        #expect(MenuBarWaiting(fleet: h.fleet).badge == "3")
        #expect(MenuBarWaiting(fleet: h.fleet).places.map(\.host) == [.local])
        await h.cleanUp()
    }
}
