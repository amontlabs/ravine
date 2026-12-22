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
            NetworkMode.limited.summary(services: 1), NetworkMode.closed.summary(services: 2),
        ]
        for text in said {
            #expect(ServiceCopy.on(.local, text) == text)
            let onServer = ServiceCopy.on(devbox, text)
            #expect(!onServer.replacingOccurrences(of: "LAN or Mac", with: "").contains("Mac"), "\(onServer)")
            #expect(onServer.contains("devbox"), "\(onServer)")
        }
        #expect(ServiceCopy.on(devbox, DesignCopy.Hosts.serviceConfirm) == "Let {computer} reach port {port} on devbox")
        #expect(ServiceCopy.on(devbox, DesignCopy.Hosts.serviceTitle) == "Services on devbox")
        #expect(ServiceCopy.on(devbox, NetworkMode.closed.summary(services: 2)) == "No internet; 2 devbox services granted")
    }
}
