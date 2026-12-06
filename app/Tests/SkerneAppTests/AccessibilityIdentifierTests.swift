import Foundation
import Testing

@testable import SkerneAppUI

// The identifiers tools and tests find the shell's controls by: each names one control, all
// are Skerne's, and none uses a word Skerne does not write.

@Suite struct AccessibilityIdentifierTests {
    @Test func everyIdentifierIsOneOfAKind() {
        let ids = SkerneAccessibilityID.allStatic
        #expect(ids.count == 26)
        #expect(Set(ids).count == ids.count, "an identifier is listed twice")
    }

    @Test func everyIdentifierIsSkernes() {
        for id in SkerneAccessibilityID.allStatic + [SkerneAccessibilityID.topBarTab(7)] {
            #expect(id.hasPrefix("skerne."), "\(id)")
            #expect(!id.contains(" "), "\(id)")
        }
    }

    @Test func aTabIsNamedByItsComputer() {
        #expect(SkerneAccessibilityID.topBarTab(42) == "skerne.topBar.tab.42")
        #expect(SkerneAccessibilityID.topBarTab(1) != SkerneAccessibilityID.topBarTab(2))
        #expect(!SkerneAccessibilityID.allStatic.contains(SkerneAccessibilityID.topBarTab(42)))
    }

    @Test func noIdentifierUsesABannedWord() throws {
        let banned = try TerminologyTests.banned()
        for id in SkerneAccessibilityID.allStatic + [SkerneAccessibilityID.topBarTab(42)] {
            // The parts of "skerne.panel.secrets.nameField" read as "skerne panel secrets name Field".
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
