import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// What a secret's field takes of what is pasted in it, as `ravine secrets add` does: one newline at
// the end is not part of the value, and a value is one line. The pasteboard is the test's own.

@Suite(.serialized) @MainActor struct SecretFieldTests {
    /// A secret whose value the engine lost is named on its own row, and wherever a read is refused for it.
    @Test func aSecretWithoutItsValueIsNamed() async throws {
        let h = Harness()
        try await h.start()
        h.engine.autoFinish = true
        for name in ["github", "stripe"] {
            let value = SecretBytes(copying: Array("example-value".utf8))
            await h.store.submitAnswered(.addSecret(name: name, allowedHosts: ["api.example"], value: value))
        }
        await h.store.submitAnswered(.setUpComputer(name: "dev", networkMode: .limited))
        try await h.converge("set up")
        let c = try #require(h.store.projection?.computers.first?.id)
        let ids = try #require(h.store.projection?.secrets.map(\.id))
        let refused = RavineError.failed(.notAllowed, message: "")
        #expect(h.store.readText(refused) == refused.readMessage)

        h.engine.locked { h.engine.secretsWithoutValue = [ids[0]] }
        h.engine.failNextRead["hosts:\(c)"] = refused
        await h.store.loadHosts(computer: c)
        try await h.eventually("the engine asked which secret it is") { !h.store.secretsWithoutValue.isEmpty }
        let one = "Ravine no longer has the value of github. Delete it and add it again."
        #expect(h.store.hostsByComputer[c]?.error.map(h.store.readText) == one)
        let other = RavineError.failed(.logDamaged, message: "")
        #expect(h.store.readText(other) == other.userMessage)

        let hosted = HostedView(SecretsDockContent(store: h.store, shell: ShellState(), host: .overview), width: 360, height: 700)
        let named = await hosted.settle { hosted.reads(one) }
        #expect(named)
        #expect(!hosted.reads("the value of stripe"))
        hosted.close()

        h.engine.locked { h.engine.secretsWithoutValue = Set(ids) }
        await h.store.loadSecrets()
        #expect(h.store.readText(refused) == "Ravine no longer has the value of github and stripe. Delete them and add them again.")
        // One deleted is not named any more.
        await h.store.submitAnswered(.deleteSecret(secret: ids[1]))
        try await h.converge("deleted")
        #expect(h.store.readText(refused) == one)
        await h.stop()
    }

    /// Pastes `texts` one after the other and gives the value the field then holds.
    private func pasted(_ texts: String...) async throws -> (value: String?, refused: Bool) {
        let handle = SecretInputHandle()
        let hosted = HostedView(SecureSecretField(handle: handle, placeholder: "value"))
        defer { hosted.close() }
        await hosted.settle { hosted.field() != nil }
        let field = try #require(hosted.field())
        let editor = try #require(hosted.edit(field))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for text in texts {
            board.clearContents()
            board.setString(text, forType: .string)
            #expect(editor.readSelection(from: board, type: .string) || handle.refusesLines)
        }
        let refused = handle.refusesLines
        #expect(handle.isEmpty == (handle.characterCount == 0))
        guard let bytes = handle.takeSecretBytesAndClear() else { return (nil, refused) }
        defer { bytes.wipe() }
        return (String(decoding: bytes.withMutableBytes { Array($0) }, as: UTF8.self), refused)
    }

    @Test func aCopiedLinesNewlineIsNotPartOfTheValue() async throws {
        for end in ["", "\n", "\r\n", "\r"] {
            #expect(try await pasted("example-value\(end)").value == "example-value", "\(end.debugDescription)")
        }
    }

    @Test func onlyTheOneNewlineAtTheEndIsTakenAway() async throws {
        #expect(try await pasted(" two words \n").value == " two words ")
        #expect(try await pasted("first-half\n", "second-half\n").value == "first-halfsecond-half")
        #expect(try await pasted("\n").value == nil)
    }

    @Test func aValueOfSeveralLinesIsRefusedWholeAndSaysSo() async throws {
        for text in ["-----BEGIN-----\nabc\n-----END-----\n", "a\r\nb", "value\n\n", "a\u{2028}b"] {
            let taken = try await pasted(text)
            #expect(taken.value == nil, "\(text.debugDescription)")
            #expect(taken.refused, "\(text.debugDescription)")
        }
        // What is typed or pasted next takes the refusal away, and what was there before stays.
        let after = try await pasted("kept-", "a\nb", "value")
        #expect(after.value == "kept-value")
        #expect(!after.refused)
    }
}
