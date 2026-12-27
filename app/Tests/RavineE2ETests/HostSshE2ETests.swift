import Darwin
import Foundation
import RavineClient
import RavineTestSupport
import Testing

extension RavineE2ETests {
    @Suite struct HostSsh {
        private static let program = "/Applications/Ravine.app/Contents/Helpers/ravine"

        /// Runs `ravine` on the data directory of `folder`, as the person does beside the app.
        private func ravine(_ folder: E2EFolder, _ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: try EngineKind.local.path())
                .deletingLastPathComponent().appendingPathComponent("ravine")
            process.arguments = arguments + ["--data", folder.data]
            process.environment = ["HOME": folder.root]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "ravine \(arguments.joined(separator: " "))")
        }

        /// What a sync of `devbox` keeps on this Mac: its listing and its entry.
        private func keepEntries(_ folder: E2EFolder) throws -> (listing: String, conf: String) {
            let ssh = folder.data + "/ssh", listing = ssh + "/remote/devbox/entries", conf = ssh + "/remote.conf"
            try FileManager.default.createDirectory(atPath: ssh + "/remote/devbox", withIntermediateDirectories: true)
            try "ravine-ssh-entries 1\n3 api ravine -\n".write(toFile: listing, atomically: true, encoding: .utf8)
            try "Host api.devbox\n".write(toFile: conf, atomically: true, encoding: .utf8)
            return (listing, conf)
        }

        private func drop(_ folder: E2EFolder) throws -> HostSshDropResult {
            try dropHostSsh(
                dataDirectory: folder.data, hostName: "devbox", ravinePath: Self.program,
                userSshConfig: folder.root + "/ssh-config")
        }

        /// The app drops a removed server's SSH entries some time after the removal, and they are
        /// kept by name: when `ravine` has registered a server under the name since, what is kept is
        /// the new server's and stays.
        @Test func aLateDropLeavesTheEntriesOfAServerRavineRegisteredSince() throws {
            let folder = try E2EFolder()
            defer { try? FileManager.default.removeItem(atPath: folder.root) }
            try ravine(folder, "server", "add", "devbox", "me@old")
            try ravine(folder, "server", "remove", "devbox")
            try ravine(folder, "server", "add", "devbox", "me@new")
            let kept = try keepEntries(folder)

            #expect(try drop(folder).ok)
            #expect(FileManager.default.fileExists(atPath: kept.listing))
            #expect(try String(contentsOfFile: kept.conf, encoding: .utf8) == "Host api.devbox\n")

            // The same when it is being registered as the drop begins: the list is read once its
            // lock is free, not before.
            let hosts = folder.data + "/hosts.json"
            let registered = try Data(contentsOf: URL(fileURLWithPath: hosts))
            try ravine(folder, "server", "remove", "devbox")
            _ = try keepEntries(folder)
            let lock = open(folder.data + "/.hosts.json.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            try #require(lock >= 0 && flock(lock, LOCK_EX) == 0)
            let ended = DispatchSemaphore(value: 0)
            let late = Thread {
                _ = try? self.drop(folder)
                ended.signal()
            }
            late.start()
            let waited = ended.wait(timeout: .now() + .milliseconds(300)) == .timedOut
            #expect(waited)
            try registered.write(to: URL(fileURLWithPath: hosts))
            close(lock)
            if waited { ended.wait() }
            #expect(FileManager.default.fileExists(atPath: kept.listing))

            // Nothing registered: what is kept goes.
            try Data(#"{"v":1,"hosts":[]}"#.utf8).write(to: URL(fileURLWithPath: hosts))
            #expect(try drop(folder).ok)
            #expect(!FileManager.default.fileExists(atPath: kept.listing))
            #expect(try !String(contentsOfFile: kept.conf, encoding: .utf8).contains("api.devbox"))
        }
    }
}
