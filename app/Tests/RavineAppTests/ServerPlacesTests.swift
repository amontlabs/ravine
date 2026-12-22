import Foundation
import RavineClient
import SwiftUI
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// A port, a path or a program of a server is never shown, opened or sent as this Mac's.

@Suite @MainActor struct ServerPlacesTests {
    let devbox = HostID.remote("devbox")

    private func port(_ kind: PortKind) -> PortRow {
        PortRow(id: 9, computer: 7, guestPort: kind == .preview ? 0 : 3000, hostPort: 49152, kind: kind, state: .open, grantedBy: .you)
    }

    @Test func aPortOfAServerIsNeitherCopiedNorOpenedNorPreviewedHere() {
        #expect(BoundaryPortsSection.offers(port(.forward), on: devbox).isEmpty)
        #expect(BoundaryPortsSection.place(port(.forward), on: devbox) == "Open on devbox, port 49152")
        #expect(BoundaryPortsSection.offers(port(.forward), on: .local) == [.copy, .browser, .preview])
        #expect(BoundaryPortsSection.place(port(.forward), on: .local) == "3000.c7.localhost:49152")
        for host in [HostID.local, devbox] {
            for kind in [PortKind.preview, .oneshotCallback] {
                #expect(BoundaryPortsSection.offers(port(kind), on: host).isEmpty)
            }
        }
    }

    /// The engine of a server reads the path it is given on its own disk, where it is another file.
    @Test func aPathOfThisMacIsNotSentToAServer() {
        #expect(NewComputerPanel.takesCopyIn(on: .local))
        #expect(!NewComputerPanel.takesCopyIn(on: devbox))
    }

    /// A grant on a server opens a port of that server: what is confirmed names it.
    @Test func aServiceOfAServerIsNamedAsTheServers() {
        let said = [
            DesignCopy.Hosts.serviceTitle, DesignCopy.Hosts.serviceNone, DesignCopy.Hosts.serviceConfirm,
            DesignCopy.Hosts.serviceRevokeWhy, DesignCopy.Extensions.servicePreset, DesignCopy.Extensions.serviceGrantStep,
            NetworkMode.open.summary(services: 0), NetworkMode.limited.summary(services: 1), NetworkMode.closed.summary(services: 2),
        ]
        for text in said {
            #expect(ServiceCopy.on(.local, text) == text)
            let onServer = ServiceCopy.on(devbox, text)
            #expect(!onServer.contains("Mac"), "\(onServer)")
            #expect(onServer.contains("devbox"), "\(onServer)")
        }
        #expect(ServiceCopy.on(devbox, DesignCopy.Hosts.serviceConfirm) == "Let {computer} reach port {port} on devbox")
        #expect(ServiceCopy.on(devbox, DesignCopy.Hosts.serviceTitle) == "Services on devbox")
        #expect(ServiceCopy.on(devbox, NetworkMode.closed.summary(services: 2)) == "No internet; 2 devbox services granted")
        #expect(ServiceCopy.on(devbox, NetworkMode.open.summary) == "Public internet; no LAN or devbox")
    }

    /// Why an action was not done, beside its control and in the form that sent it.
    @Test func whyAnActionOnAServerWasNotDoneNamesTheServer() async throws {
        let h = try FleetHarness()
        let remote = h.remote()
        h.fleet.start()
        for (host, engine, place) in [(HostID.local, h.localEngine, "your Mac"), (devbox, remote, "devbox")] {
            try await h.settle(host, engine, "\(host) live")
            try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: host, engine)
            let id = try #require(engine.currentState.computers.first?.id)
            let store = h.store(host)
            let sent = store.submit(.revokeService(computer: id, port: 11434))
            try await h.eventually("refused") { store.lastProblem(.service(computer: id, port: 11434)) != nil }
            let why = "This computer is not granted that port on \(place)."
            #expect(store.lastProblem(.service(computer: id, port: 11434)) == why)
            #expect(store.sent(sent)?.text == why)

            let steps = store.submitInOrder([.revokeService(computer: id, port: 11434)])
            try await h.eventually("the steps stopped") { store.text(of: store.sequences[steps]) != nil }
            #expect(store.text(of: store.sequences[steps]) == why)
        }
        await h.cleanUp()
    }

    /// A list of servers that cannot be read is no empty list: the panel says so, and what to do.
    @Test func aListOfServersThatCannotBeReadIsSaidInTheServersPanel() async throws {
        let h = try FleetHarness()
        func fleet() -> FleetStore {
            FleetStore(
                local: FleetHarness.store(of: h.localEngine), registry: h.registry,
                transportFactory: { FakeRemoteTransport(endpoint: $0.endpoint, engine: FakeEngine(), platform: nil) },
                userSshConfig: h.folder.appendingPathComponent("user_ssh_config").path,
                cliLinkReader: FleetHarness.noCliLink)
        }
        let path = "~/Ravine/hosts.json"
        #expect(ServersListView.problem(fleet().registryError, path: path) == nil)

        try Data("{".utf8).write(to: h.registry.fileURL)
        let broken = fleet()
        #expect(broken.remoteHosts.isEmpty)
        #expect(!ServersListView.saysNoServer(broken))
        let unread = try #require(ServersListView.problem(broken.registryError, path: path))
        #expect(unread.text == "Ravine cannot read its list of servers.")
        #expect(unread.fix.contains(path))
        #expect(unread.fix.contains("open it again"))

        let unsaved = try #require(ServersListView.problem(.writeFailed("The disk is full."), path: path))
        #expect(unsaved.text == "Ravine could not save its list of servers.")
        #expect(unsaved.fix.hasPrefix("hosts.json was not written: The disk is full. "))
        #expect(unsaved.fix.contains("~/Ravine"))

        try FileManager.default.removeItem(at: h.registry.fileURL)
        let none = fleet()
        #expect(ServersListView.saysNoServer(none))
        #expect(ServersListView.problem(none.registryError, path: path) == nil)
        await h.cleanUp()
    }
}
