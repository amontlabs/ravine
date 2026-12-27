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

    private static var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // RavineAppTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
    }

    private static func swiftSourcesInRavineAppUIExcludingIDs() throws -> [(path: String, text: String)] {
        let uiRoot = appRoot.appendingPathComponent("Sources/RavineAppUI")
        let enumerator = try #require(FileManager.default.enumerator(at: uiRoot, includingPropertiesForKeys: nil))
        var files: [(String, String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            if url.lastPathComponent == "AccessibilityIDs.swift" { continue }
            files.append((url.path, try String(contentsOf: url, encoding: .utf8)))
        }
        return files
    }

    private static func declaredStaticIdentifiers() throws -> [(property: String, value: String)] {
        let source = try String(
            contentsOf: appRoot.appendingPathComponent("Sources/RavineAppUI/Shell/AccessibilityIDs.swift"),
            encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"static\s+let\s+(\w+)\s*=\s*"(ravine\.[^"]+)""#)
        let ns = source as NSString
        return regex.matches(in: source, range: NSRange(location: 0, length: ns.length)).map { match in
            (ns.substring(with: match.range(at: 1)), ns.substring(with: match.range(at: 2)))
        }
    }

    private static func documentedReadmeIdentifiers() throws -> [String] {
        let readme = try String(contentsOf: appRoot.appendingPathComponent("README.md"), encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"^\|\s*`(ravine\.[^`]+)`\s*\|"#, options: .anchorsMatchLines)
        let ns = readme as NSString
        return regex.matches(in: readme, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range(at: 1))
        }
    }

    private static func isReferenced(property: String?, value: String, in files: [(path: String, text: String)]) throws -> Bool {
        let escapedValue = NSRegularExpression.escapedPattern(for: value)
        let pattern: String = if let property {
            #"(?:RavineAccessibilityID|ID)\."# + NSRegularExpression.escapedPattern(for: property) + #"\b|""# + escapedValue + #"""#
        } else {
            #"""# + escapedValue + #"""#
        }
        let regex = try NSRegularExpression(pattern: pattern)
        return files.contains { _, text in
            let ns = text as NSString
            return regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
        }
    }

    /// Every LCU accessibility identifier documented in `app/README.md` is listed in
    /// `RavineAccessibilityID.allStatic` and wired into `app/Sources/RavineAppUI/`.
    @Test func everyIdentifierDocumentedInAppReadmeExistsInRavineAppUI() throws {
        let documented = try Self.documentedReadmeIdentifiers()
        #expect(documented.count >= 60, "expected the full LCU accessibility table in app/README.md")
        #expect(Set(documented).count == documented.count, "duplicate identifier documented in app/README.md")
        let staticSet = Set(RavineAccessibilityID.allStatic)
        let declaredByValue = Dictionary(uniqueKeysWithValues: try Self.declaredStaticIdentifiers().map { ($0.value, $0.property) })
        let files = try Self.swiftSourcesInRavineAppUIExcludingIDs()

        var missingFromStatic: [String] = []
        var missingFromViews: [String] = []
        for id in documented {
            if !staticSet.contains(id) { missingFromStatic.append(id) }
            if try !Self.isReferenced(property: declaredByValue[id], value: id, in: files) {
                missingFromViews.append(id)
            }
        }
        #expect(missingFromStatic.isEmpty, "README identifiers missing from RavineAccessibilityID.allStatic: \(missingFromStatic)")
        #expect(missingFromViews.isEmpty, "README identifiers missing from app/Sources/RavineAppUI/: \(missingFromViews)")
    }

    /// Every static `ravine.*` identifier declared in `AccessibilityIDs.swift` is included in
    /// `RavineAccessibilityID.allStatic` and referenced by a view in `app/Sources/RavineAppUI/`.
    @Test func everyDeclaredStaticIdentifierIsInAllStaticAndUsedInRavineAppUI() throws {
        let declared = try Self.declaredStaticIdentifiers()
        #expect(declared.count >= 90)
        let staticSet = Set(RavineAccessibilityID.allStatic)
        let files = try Self.swiftSourcesInRavineAppUIExcludingIDs()

        var missingFromStatic: [String] = []
        var unusedInViews: [String] = []
        for (property, value) in declared {
            if !staticSet.contains(value) { missingFromStatic.append("\(property) (\(value))") }
            if try !Self.isReferenced(property: property, value: value, in: files) {
                unusedInViews.append("\(property) (\(value))")
            }
        }
        #expect(missingFromStatic.isEmpty, "Declared identifiers missing from RavineAccessibilityID.allStatic: \(missingFromStatic)")
        #expect(unusedInViews.isEmpty, "Declared identifiers unused in app/Sources/RavineAppUI/: \(unusedInViews)")
    }
}
