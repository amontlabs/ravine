import Foundation
import Testing

@testable import RavineAppUI

// The identifiers tools and tests find the shell's controls by: each names one control, all
// are Ravine's, and none uses a word Ravine does not write.

@Suite struct AccessibilityIdentifierTests {
    @Test func everyIdentifierIsOneOfAKind() {
        let ids = RavineAccessibilityID.allStatic
        #expect(Set(ids).count == ids.count, "an identifier is listed twice")
    }

    @Test func everyIdentifierIsRavines() {
        for id in RavineAccessibilityID.allStatic {
            #expect(id.hasPrefix("ravine."), "\(id)")
            #expect(!id.contains(" "), "\(id)")
        }
    }

    @Test func theSSHButtonAndDocksHaveStaticIdentifiers() {
        let ids = Set(RavineAccessibilityID.allStatic)
        #expect(ids.isSuperset(of: ["ravine.topBar.sshCopy", "ravine.dock.secrets", "ravine.dock.boundary"]))
    }

    @Test func noIdentifierUsesABannedWord() throws {
        let banned = try TerminologyTests.banned()
        for id in RavineAccessibilityID.allStatic {
            // The parts of "ravine.panel.secrets.nameField" read as "ravine panel secrets name Field".
            let words = id.replacingOccurrences(of: ".", with: " ")
                .replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            let found = TerminologyTests.offending(words, banned)
            #expect(found.isEmpty, "\(id) uses \(found)")
        }
    }

    @Test @MainActor func theShellOpensTogglesAndClosesAPanel() {
        let shell = ShellState()
        #expect(shell.panel == nil)

        shell.openSwitcher()
        shell.open(.newComputer)
        #expect(shell.panel == .newComputer)
        #expect(!shell.showsSwitcher)

        shell.toggle(.jumpTo)
        #expect(shell.panel == .jumpTo)
        shell.toggle(.jumpTo)
        #expect(shell.panel == nil)

        shell.openSwitcher()
        shell.toggle(.newComputer)
        #expect(shell.panel == .newComputer)
        #expect(!shell.showsSwitcher)

        shell.close()
        #expect(shell.panel == nil)
    }
}
