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
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let github: UInt64 = 1, stripe: UInt64 = 2
        let history = PresenterTestWire.historyHex(1)

        func stage(secrets: [(UInt64, String, Bool)], hostsCode: RavineErrorCode? = nil) {
            h.stageProjection(PresenterTestWire.projection(
                history: history,
                computers: [PresenterTestWire.computerRow(id: c, name: "dev", state: .stopped, networkMode: .limited)],
                secrets: secrets.map { PresenterTestWire.secretRow(id: $0.0, name: $0.1, hosts: ["api.example"]) }),
                sync: false)
            h.backend.stageSecrets(secrets.map {
                PresenterTestWire.secretSummary(id: $0.0, name: $0.1, allowedHosts: ["api.example"], valueMissing: $0.2)
            })
            if let hostsCode {
                h.backend.stageAux(.hosts(computer: c), isShown: true, code: hostsCode)
            }
            h.sync()
        }

        stage(secrets: [(github, "github", false), (stripe, "stripe", false)])
        let refused = RavineError.failed(.notAllowed, message: "")
        #expect(h.bridge.readText(refused) == refused.readMessage)

        stage(secrets: [(github, "github", true), (stripe, "stripe", false)], hostsCode: .notAllowed)
        #expect(!h.bridge.secretsWithoutValue().isEmpty)
        let one = "Ravine no longer has the value of github. Delete it and add it again."
        let hostState = try h.bridge.kept(.hosts(computer: c))
        #expect(hostState.error.map { h.bridge.readText($0) } == one)
        let other = RavineError.failed(.logDamaged, message: "")
        #expect(h.bridge.readText(other) == other.userMessage)

        let hosted = HostedView(SecretsDock(bridge: h.bridge, window: h.window, shell: ShellState(), host: .overview), width: 360, height: 700)
        let named = await hosted.settle { hosted.reads(one) }
        #expect(named)
        #expect(!hosted.reads("the value of stripe"))
        hosted.close()

        stage(secrets: [(github, "github", true), (stripe, "stripe", true)])
        #expect(h.bridge.readText(refused) == "Ravine no longer has the value of github and stripe. Delete them and add them again.")
        // One deleted is not named any more.
        stage(secrets: [(github, "github", true)])
        #expect(h.bridge.readText(refused) == one)
        await h.close()
    }

    /// Pastes `texts` one after the other and gives the value the field then holds.
    private func pasted(_ texts: String...) async throws -> (value: String?, refused: Bool) {
        let field = SecretField(placeholder: "value")
        let hosted = HostedView(field, fills: false)
        defer { hosted.close() }
        let editor = try #require(hosted.edit(field))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for text in texts {
            board.clearContents()
            board.setString(text, forType: .string)
            #expect(editor.readSelection(from: board, type: .string) || field.refusesLines)
        }
        let refused = field.refusesLines
        #expect(field.isEmpty == editor.string.isEmpty)
        guard let bytes = field.takeSecretBytesAndClear() else { return (nil, refused) }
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
