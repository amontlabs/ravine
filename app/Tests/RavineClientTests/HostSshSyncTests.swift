import Foundation
import Testing

@testable import RavineClient

@Suite struct HostSshSyncTests {
    /// What a sync keeps of a server is a folder with a file for each computer whose host key it gave.
    @Test func theComputersWithAHostKeyAreThoseWithAFile() throws {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-keyed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        let kept = data.appendingPathComponent("ssh/remote/devbox")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        for name in ["entries", "id_ed25519-cert.pub", "3.known_hosts", "18446744073709551615.known_hosts", "x.known_hosts", "4.known_hosts.new"] {
            try Data().write(to: kept.appendingPathComponent(name))
        }
        #expect(keyedComputers(dataDirectory: data.path, hostName: "devbox") == [3, .max])
        #expect(keyedComputers(dataDirectory: data.path, hostName: "mini") == [])
    }
}
