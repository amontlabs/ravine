import Foundation
import Testing

@testable import RavineAppUI

// The identifiers tools and tests find the shell's controls by: each names one control and uses
// Ravine's prefix.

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

    @Test @MainActor func theShellOpensTogglesAndClosesAPanel() {
        let shell = ShellState()
        #expect(shell.panel == nil)

        shell.toggleSwitcher()
        shell.open(.newComputer)
        #expect(shell.panel == .newComputer)
        #expect(!shell.showsSwitcher)

        shell.toggle(.jumpTo)
        #expect(shell.panel == .jumpTo)
        shell.toggle(.jumpTo)
        #expect(shell.panel == nil)

        shell.toggleSwitcher()
        shell.toggle(.newComputer)
        #expect(shell.panel == .newComputer)
        #expect(!shell.showsSwitcher)

        shell.close()
        #expect(shell.panel == nil)
    }
}
