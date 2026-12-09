import CryptoKit
import Foundation
import Testing

@testable import RavineClient

/// `readExtensionManifest` reaches no engine and needs no started library, so these tests take
/// no `libraryGate`: they run beside the suites that start and stop the library, as the app
/// reads its presets whenever it likes.
@Suite struct ExtensionManifestReadingTests {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func shipped(_ id: String) throws -> Data {
        try Data(contentsOf: repository.appendingPathComponent("extensions/\(id)/manifest.json"))
    }

    static let acme = Data(
        """
        {"v":1,"kind":"declarative","id":"acme","name":"Acme API",
         "presets":{"hosts":["api.acme.dev","cdn.acme.dev"],"read":["api.acme.dev"]}}
        """.utf8)

    /// A shipped manifest is answered with every field in the header's order, and its digest is
    /// the SHA-256 of the bytes given.
    @Test func aShippedManifestIsAnsweredWithItsDigest() throws {
        let bytes = try Self.shipped("anthropic")
        guard case .manifest(let json) = try readExtensionManifest(bytes) else {
            Issue.record("anthropic was refused")
            return
        }
        let text = String(decoding: json, as: UTF8.self)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(text.hasPrefix("{\"v\":1,\"kind\":\"declarative\",\"id\":\"anthropic\",\"name\":\"Anthropic\","))
        #expect(text.contains(",\"digest\":\"\(digest)\",\"presets\":{\"hosts\":[\"api.anthropic.com\"],"))
        #expect(text.hasSuffix(",\"tools\":[]}"))
    }

    @Test func aRefusalNamesTheEnginesReasonAndPath() throws {
        let bad = Data(String(decoding: Self.acme, as: UTF8.self).replacingOccurrences(of: "cdn.acme.dev", with: "10.0.0.1").utf8)
        #expect(try readExtensionManifest(bad) == .refused(reason: "badHost", field: "presets.hosts[1]"))
        #expect(try readExtensionManifest(Data()) == .refused(reason: "notJson", field: ""))
        #expect(try readExtensionManifest(Data(repeating: 0x20, count: 64 * 1024 + 1)) == .refused(reason: "tooLarge", field: ""))
    }

    /// Many reads at once, from many threads, each answered whole, and every buffer taken back.
    @Test func readsFromManyThreadsAtOnceAreEachAnsweredWhole() async throws {
        let before = RavineLibrary.refusedFrees.load(ordering: .relaxed)
        let acme = Self.acme
        let answers = try await withThrowingTaskGroup(of: ExtensionManifestReading.self) { group in
            for _ in 0..<64 { group.addTask { try readExtensionManifest(acme) } }
            return try await group.reduce(into: [ExtensionManifestReading]()) { $0.append($1) }
        }
        #expect(answers.count == 64)
        #expect(Set(answers.map { "\($0)" }).count == 1)
        #expect(RavineLibrary.refusedFrees.load(ordering: .relaxed) == before)
    }
}
