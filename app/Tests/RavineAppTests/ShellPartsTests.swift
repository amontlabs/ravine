import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// Small rules of the shell's panels: the copy they fill, what they fall back to when what was
// picked is gone, and what they say of a read that failed.

@Suite(.serialized) @MainActor struct ShellPartsTests {
    let devbox = HostID.remote("devbox")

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

    @Test func jumpToSaysWhenCheckpointsCouldNotBeRead() async throws {
        let h = Harness()
        try await h.start()
        let id = try await h.setUpComputer("worker")
        h.engine.locked { h.engine.failNextRead["checkpoints:\(id)"] = .failed(.recordBehind, message: "") }
        await h.store.loadCheckpoints(computer: id)
        #expect(h.store.checkpointsByComputer[id]?.error != nil)
        #expect(JumpToPalette.noOwner(of: 9, in: h.store) == "checkpoints could not be read")

        let hosted = HostedView(JumpToPalette(store: h.store, shell: ShellState()))
        // Opening Jump to reads again what could not be read.
        #expect(await hosted.settle {
            let state = h.store.checkpointsByComputer[id]
            return state?.value != nil && state?.error == nil && state?.isLoading == false
        })
        hosted.close()
        #expect(JumpToPalette.noOwner(of: 9, in: h.store) == "no checkpoint #9")
        await h.stop()
    }

    @Test func aNewComputerGoesToTheServerShownOnceTheOnePickedIsGone() async throws {
        let h = try FleetHarness(remotes: ["devbox": .linux, "mini": .mac])
        h.fleet.select(host: devbox)
        #expect(NewComputerPanel.shownHost(picked: devbox, in: h.fleet) == devbox)
        try await h.fleet.removeHost("devbox")
        #expect(NewComputerPanel.shownHost(picked: devbox, in: h.fleet) == h.fleet.selectedHost)
        #expect(NewComputerPanel.shownHost(picked: .local, in: nil) == .local)
        await h.cleanUp()
    }

    @Test func theExtensionListMarksTheOneShownOnceTheOnePickedIsRemoved() {
        #expect(ExtensionsPanel.shownRow(selected: "b", rows: ["a", "b"]) == "b")
        #expect(ExtensionsPanel.shownRow(selected: "b", rows: ["a"]) == "a")
        #expect(ExtensionsPanel.shownRow(selected: nil, rows: ["a"]) == "a")
        #expect(ExtensionsPanel.shownRow(selected: "b", rows: []) == nil)
    }
}
