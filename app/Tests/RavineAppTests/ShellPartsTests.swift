import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// Small rules of the shell's panels: the copy they fill, what they fall back to when what was
// picked is gone, and what they say of a read that failed.

@Suite(.serialized) @MainActor struct ShellPartsTests {
    @Test func aValueWithAPlaceInItIsWrittenAsItIs() {
        for _ in 0..<50 {
            #expect(CopyTemplate.fill("{a} on {b}", ["a": "{b}", "b": "{a}"]) == "{b} on {a}")
        }
        #expect(CopyTemplate.fill("{port} is {name} ({port})", ["port": "11434", "name": "ollama"]) == "11434 is ollama (11434)")
        #expect(CopyTemplate.fill("{unknown} { {a", ["a": "x"]) == "{unknown} { {a")
        #expect(CopyTemplate.fill("{{a}}", ["a": "x"]) == "{x}")
        #expect(CopyTemplate.fill("", ["a": "x"]) == "")
    }

    @Test func theHostHighlightedInTheBoundaryIsTheOneItLists() {
        let shell = ShellState()
        for host in ["api.example.com:443", "api.example.com", "2001:db8::1", "::1", "x:", ""] {
            shell.openBoundary(for: 7, highlightingHost: host)
            #expect(shell.highlightedBoundaryHost(for: 7) == BoundarySeenHost.bare(host), "\(host)")
        }
    }
}
