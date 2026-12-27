import Foundation
import RavineClient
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
        #expect(BoundaryPorts.offers(port(.forward), on: devbox).isEmpty)
        #expect(BoundaryPorts.place(port(.forward), on: devbox) == "Open on devbox, port 49152")
        #expect(BoundaryPorts.offers(port(.forward), on: .local) == [.copy, .browser, .preview])
        #expect(BoundaryPorts.place(port(.forward), on: .local) == "3000.c7.localhost:49152")
        for host in [HostID.local, devbox] {
            for kind in [PortKind.preview, .oneshotCallback] {
                #expect(BoundaryPorts.offers(port(kind), on: host).isEmpty)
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
        for (host, place) in [(HostID.local, "your Mac"), (devbox, "devbox")] {
            let hostIdx = try #require(h.sim.index(of: host))
            let history = PresenterTestWire.historyHex(UInt64(hostIdx + 1))
            let id: UInt64 = 1
            h.backend.stageProjection(PresenterTestWire.projection(
                history: history, seq: 2,
                computers: [PresenterTestWire.computerRow(id: id, name: "api", state: .stopped, networkMode: .limited)]),
                host: hostIdx)
            h.fleet.select(host: host)
            h.sync()

            h.sim.setNextFailCode(.unknownService, on: host)
            let sent = h.bridge.send(
                .revokeService(computer: id, port: 11434),
                on: host, window: h.fleet.window(for: host), history: history)
            h.sync()
            let why = "This computer is not granted that port on \(place)."
            #expect(h.bridge.lastProblem(.service(computer: id, port: 11434), on: host) == why)
            #expect(h.bridge.sent(sent, on: host)?.text == why)

            h.backend.stageActions(.members([
                "v": .int(10),
                "under_way": .array([]),
                "ended": .array([]),
                "sequences": .array([.members([
                    "id": .uint(77),
                    "steps": .uint(1),
                    "at": .uint(0),
                    "action": .uint(0),
                    "state": .string("stopped"),
                    "code": .int(Int64(RavineErrorCode.unknownService.rawCode)),
                ])]),
                "imports": .array([]),
                "failed": .array([]),
                "jobs": .array([]),
            ]), host: hostIdx)
            h.sync()
            #expect(h.bridge.text(of: h.bridge.sequence(SequenceID(value: 77)), on: host) == why)
        }
        await h.cleanUp()
    }

    /// A list of servers that cannot be read is no empty list: the panel says so, and what to do.
    @Test func aListOfServersThatCannotBeReadIsSaidInTheServersPanel() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-server-places-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        try registry.add(HostEntry(name: "devbox", sshTarget: "me@devbox"), nowNs: 1)
        var opened: [FleetStore] = []
        func makeFleet() throws -> FleetStore {
            let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
            let fleet = FleetStore(
                bridge: bridge, registry: registry,
                userSshConfig: folder.appendingPathComponent("user_ssh_config").path,
                cliLinkReader: FleetHarness.noCliLink)
            opened.append(fleet)
            return fleet
        }
        let path = "~/Ravine/hosts.json"
        #expect(ServersPanel.problem(try makeFleet().registryError, path: path) == nil)

        try Data("{".utf8).write(to: registry.fileURL)
        let broken = try makeFleet()
        #expect(broken.remoteHosts.isEmpty)
        #expect(!ServersPanel.saysNoServer(broken))
        let unread = try #require(ServersPanel.problem(broken.registryError, path: path))
        #expect(unread.text == "Ravine cannot read its list of servers.")
        #expect(unread.fix.contains(path))
        #expect(unread.fix.contains("open it again"))

        let unsaved = try #require(ServersPanel.problem(.writeFailed("The disk is full."), path: path))
        #expect(unsaved.text == "Ravine could not save its list of servers.")
        #expect(unsaved.fix.hasPrefix("hosts.json was not written: The disk is full. "))
        #expect(unsaved.fix.contains("~/Ravine"))

        try FileManager.default.removeItem(at: registry.fileURL)
        let none = try makeFleet()
        #expect(ServersPanel.saysNoServer(none))
        #expect(ServersPanel.problem(none.registryError, path: path) == nil)
        for fleet in opened {
            await fleet.stopRemoteHosts()
            try? await fleet.bridge.close()
        }
    }
}
