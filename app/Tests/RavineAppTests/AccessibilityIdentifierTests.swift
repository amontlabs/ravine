import Foundation
import Testing

@testable import RavineAppUI

// The identifiers tools and tests find the shell's controls by: each names one control, all
// are Ravine's, and none uses a word Ravine does not write.

@Suite struct AccessibilityIdentifierTests {
    @Test func everyIdentifierIsOneOfAKind() {
        let ids = RavineAccessibilityID.allStatic
        #expect(ids.count == 26)
        #expect(Set(ids).count == ids.count, "an identifier is listed twice")
    }

    @Test func everyIdentifierIsRavines() {
        for id in RavineAccessibilityID.allStatic + [RavineAccessibilityID.topBarTab(7)] {
            #expect(id.hasPrefix("ravine."), "\(id)")
            #expect(!id.contains(" "), "\(id)")
        }
    }

    @Test func aTabIsNamedByItsComputer() {
        #expect(RavineAccessibilityID.topBarTab(42) == "ravine.topBar.tab.42")
        #expect(RavineAccessibilityID.topBarTab(1) != RavineAccessibilityID.topBarTab(2))
        #expect(!RavineAccessibilityID.allStatic.contains(RavineAccessibilityID.topBarTab(42)))
    }

    @Test func noIdentifierUsesABannedWord() throws {
        let banned = try TerminologyTests.banned()
        for id in RavineAccessibilityID.allStatic + [RavineAccessibilityID.topBarTab(42)] {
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
        shell.open(.secrets)
        #expect(shell.panel == .secrets)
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
