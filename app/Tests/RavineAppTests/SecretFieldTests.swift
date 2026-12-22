import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// What a secret's field takes of what is pasted in it, as `ravine secrets add` does: one newline at
// the end is not part of the value, and a value is one line. The pasteboard is the test's own.

@Suite(.serialized) @MainActor struct SecretFieldTests {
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

    /// `ravine` asks for a value at a prompt, which takes one line, unless it is told to read
    /// standard input, and takes no secret without a host.
    @Test func theRefusalNamesTheCommandThatKeepsSeveralLines() {
        #expect(SecretsDockContent.linesRefused.contains("several lines"))
        #expect(SecretsDockContent.linesCommand(on: .local) == "ravine secrets add <name> --host <host> --value-stdin < <file>")
        #expect(SecretsDockContent.linesCommand(on: .remote("devbox"))
            == "ravine secrets add <name> --server devbox --host <host> --value-stdin < <file>")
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
