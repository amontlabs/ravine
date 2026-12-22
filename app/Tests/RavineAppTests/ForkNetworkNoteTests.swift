import Foundation
import RavineClient
import Testing

@testable import RavineAppUI

// The line of the fork popover that says what the new computer's network starts with.

@Suite struct ForkNetworkNoteTests {
    @Test(arguments: [
        (NetworkMode.open, "The fork starts in limited mode with no hosts, rules, services or secrets."),
        (.limited, "The fork starts in limited mode with no hosts, rules, services or secrets."),
        (.closed, "The fork starts in closed mode with no hosts, rules, services or secrets."),
    ])
    func theNoteSaysWhatTheForkStartsWith(source: NetworkMode, note: String) {
        #expect(forkStartingNetworkNote(for: source) == note)
    }

    @Test func theWorkbenchShowsTheSameNotes() throws {
        let page = TerminologyTests.repository.appendingPathComponent("design/workbench/index.html")
        let html = try String(contentsOf: page, encoding: .utf8)
        for mode in NetworkMode.allCases {
            #expect(html.contains("'\(forkStartingNetworkNote(for: mode))'"), "\(mode)")
        }
    }
}
