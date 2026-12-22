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
}
