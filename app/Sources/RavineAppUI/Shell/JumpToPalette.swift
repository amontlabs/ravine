import Foundation
import RavineAppCore
import RavineClient

/// One place Jump to can go, or one thing it can do.
struct JumpItem: Identifiable {
    enum Section: String, CaseIterable {
        case receipt = "Receipt"
        case goTo = "Go to"
        case computers = "Computers"
        case checkpoints = "Checkpoints"
        case actions = "Actions"
    }

    let id: String
    let title: String
    var section: Section
    var computer: FleetComputerSummary?
    var detail: String?
    var shortcut: String?
    var isDisabled: Bool = false
    /// Offered only once the person types.
    var searchOnly: Bool = false
    /// A destructive action: picking it asks for confirmation before running.
    var confirm: DestructiveConfirmation?
    let run: @MainActor () -> Void
}

/// What the Jump to panel lists for what is typed, and which row Return opens.
@MainActor
enum JumpToPalette {
    static let rowHeight: CGFloat = 32

    static let sectionHeight: CGFloat = 24

    static let listPadding: CGFloat = 5

    static let maxListHeight: CGFloat = 330

    /// Taller list cap for the floating Jump to panel so Go to, Computers, Checkpoints and Actions
    /// all fit cleanly above the fold on open.
    static let panelMaxListHeight: CGFloat = 460

    /// Computes a list height that ends on a whole row (never cutting through row text and never
    /// ending on a section heading), bounded by `maxHeight`.
    static func snappedListHeight(sectionHeaders: [Bool], maxHeight: CGFloat = maxListHeight) -> CGFloat {
        guard !sectionHeaders.isEmpty else { return rowHeight + 2 * listPadding }
        var total: CGFloat = listPadding
        var lastFit: CGFloat = 0
        for hasHeader in sectionHeaders {
            if hasHeader { total += sectionHeight }
            total += rowHeight
            if total + listPadding <= maxHeight {
                lastFit = total + listPadding
            }
        }
        if total + listPadding <= maxHeight {
            return total + listPadding
        }
        return lastFit > 0 ? lastFit : maxHeight
    }

    /// Number of rows that fall below `maxHeight` when the list overflows its viewport.
    static func hiddenRowCount(sectionHeaders: [Bool], maxHeight: CGFloat = panelMaxListHeight) -> Int {
        guard !sectionHeaders.isEmpty else { return 0 }
        var total: CGFloat = listPadding
        var visible = 0
        for hasHeader in sectionHeaders {
            if hasHeader { total += sectionHeight }
            total += rowHeight
            if total + listPadding <= maxHeight {
                visible += 1
            } else {
                break
            }
        }
        return max(0, sectionHeaders.count - visible)
    }

    /// The row Return opens: the one picked, else the place that matches `query` best, the first of those
    /// that match alike. An action is picked only when no place matches, and an implicit selection never
    /// picks a disabled item or asks for a destructive action.
    static func picked(in items: [JumpItem], id: String?, query: String) -> String? {
        if let id, items.contains(where: { $0.id == id }) { return id }
        let offered = items.filter { $0.confirm == nil && !$0.isDisabled }
        let needle = Self.needle(query)
        let places = offered.filter { $0.section != .actions }
        guard !needle.isEmpty, places.first?.section != .receipt else { return (offered.first ?? items.first)?.id }
        let scored = places.enumerated().map { (id: $0.element.id, score: Self.score(needle, of: $0.element) ?? 0, at: $0.offset) }
        let best = scored.max { a, b in a.score != b.score ? a.score < b.score : a.at > b.at }
        return (best?.id ?? offered.first?.id) ?? items.first?.id
    }

    static func needle(_ query: String) -> String { query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// The rows for what was typed. `receipt` is the one two checkpoints typed as `#12 #15` name, which
    /// stands in for the checkpoints themselves.
    static func matching(_ needle: String, in items: [JumpItem], receipt: JumpItem?) -> [JumpItem] {
        var out = [receipt].compactMap { $0 }
        if needle.isEmpty { return out + items.filter { !$0.searchOnly } }
        let all = items.filter { receipt == nil || $0.section != .checkpoints }
        let words = needle.split(whereSeparator: \.isWhitespace)
        func holdsWords(_ item: JumpItem) -> Bool {
            let text = haystack(item)
            return words.allSatisfy { text.contains($0) }
        }
        // Letters scattered over a row are a match only when no row holds the words typed.
        let someHold = all.contains(where: holdsWords)

        // Preserve workbench section order while scoring matches within each section so places
        // to go stay ahead of mutating actions even while filtering.
        for section in JumpItem.Section.allCases where section != .receipt {
            let sectionItems = all.filter { $0.section == section }
            let scored = sectionItems
                .compactMap { item -> (JumpItem, Int)? in
                    if someHold, !holdsWords(item) { return nil }
                    return score(needle, of: item).map { (item, $0) }
                }
                .enumerated()
                .sorted { a, b in a.element.1 != b.element.1 ? a.element.1 > b.element.1 : a.offset < b.offset }
                .map(\.element.0)
            if section == .checkpoints {
                out.append(contentsOf: scored.prefix(24))
            } else {
                out.append(contentsOf: scored)
            }
        }
        return out
    }

    /// How well `item` matches; most of all one named exactly so.
    private static func score(_ needle: String, of item: JumpItem) -> Int? {
        fuzzyScore(needle, in: haystack(item)).map { $0 + (item.title.lowercased() == needle ? 100 : 0) }
    }

    /// Whether every word of `needle` is found in `haystack` with its letters in order, and how
    /// well: letters that follow each other, and that start a word, count more. `nil` when a
    /// word is not found.
    static func fuzzyScore(_ needle: String, in haystack: String) -> Int? {
        var total = 0
        let text = Array(haystack)
        for word in needle.split(whereSeparator: \.isWhitespace) {
            var score = 0
            var at = text.startIndex
            var previous: Int?
            for letter in word {
                guard let found = text[at...].firstIndex(of: letter) else { return nil }
                score += 1
                if let previous, previous + 1 == found { score += 3 }
                if found == 0 || !(text[found - 1].isLetter || text[found - 1].isNumber) { score += 2 }
                previous = found
                at = found + 1
            }
            if haystack.contains(String(word)) { score += 10 }
            total += score
        }
        return total
    }

    private static func haystack(_ item: JumpItem) -> String {
        [item.title, item.detail ?? ""].joined(separator: " ").lowercased()
    }

    /// Parses two positive checkpoint numbers written as `#A #B` (optionally separated by `->`, `→`, `-`, or `..`)
    /// into a `ReceiptSpan(from: A, to: B)`.
    static func parseReceiptSpan(_ query: String) -> ReceiptSpan? {
        let cleaned = query
            .replacingOccurrences(of: "→", with: " ")
            .replacingOccurrences(of: "->", with: " ")
            .replacingOccurrences(of: "..", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        let tokens = cleaned.split(whereSeparator: \.isWhitespace)
        guard tokens.count == 2 else { return nil }
        var numbers: [UInt64] = []
        for token in tokens {
            guard token.hasPrefix("#"),
                  let value = UInt64(token.dropFirst()),
                  value > 0
            else { return nil }
            numbers.append(value)
        }
        let span = ReceiptSpan(from: numbers[0], to: numbers[1])
        return span.isValid ? span : nil
    }

    /// What two checkpoints named as `#A #B` are: the receipt of one computer, or why there is none.
    enum NamedReceipt: Equatable {
        case receipt(FleetComputerSummary, ReceiptSpan)
        case unmade(ReceiptSpan, why: String)
    }

    static func namedReceipt(_ query: String, in bridge: PresenterBridge, window: WindowState, on host: HostID? = nil) -> NamedReceipt? {
        guard let parsed = parseReceiptSpan(query), let first = parsed.from else { return nil }
        let from = min(first, parsed.to)
        let to = max(first, parsed.to)
        let span = ReceiptSpan(from: from, to: to)
        let targetHost = host ?? window.host
        func holds(_ computer: FleetComputerSummary) -> Bool {
            (try? bridge.kept(.checkpoints(computer: computer.id), on: targetHost).value)?.contains { $0.id == to } == true
        }
        let computers = (bridge.host(targetHost)?.summary ?? bridge.fleetSummary).computers
        guard let owner = computers.first(where: { $0.id == window.activeComputerId && holds($0) }) ?? computers.first(where: holds)
        else { return .unmade(span, why: noOwner(of: to, in: bridge, on: targetHost)) }
        // What the app cannot tell is for the engine, which says so when there is no such receipt.
        func readComputer(_ id: UInt64) -> ReceiptWay.Computer {
            let row = bridge.projection?.computer(id)
            let checkpoints = (try? bridge.kept(.checkpoints(computer: id), on: targetHost).value) ?? []
            return ReceiptWay.Computer(id: id, forkedAt: row?.parentCheckpoint, checkpoints: checkpoints, at: row?.lastCheckpoint)
        }
        let way = ReceiptWay(readComputer(owner.id), ancestors: bridge.forkAncestors(of: owner.id, on: targetHost).map(readComputer))
        guard way.isOnTheWay(from, to: to) != false else {
            return .unmade(span, why: "#\(from) is not on the way to #\(to)")
        }
        return .receipt(owner, span)
    }

    /// Why no computer is found for checkpoint `to`.
    static func noOwner(of to: UInt64, in bridge: PresenterBridge, on host: HostID? = nil) -> String {
        let reads = checkpointReads(in: bridge, on: host)
        if reads.reading > 0 { return "reading checkpoints…" }
        return reads.failed > 0 ? "checkpoints could not be read" : "no checkpoint #\(to)"
    }

    /// What an empty list says. Checkpoints still being read, or that could not be read, may
    /// hold a match, so the list says so instead of that nothing matches.
    static func nothingMatches(reading: Int, failed: Int) -> String {
        func computers(_ n: Int) -> String { n == 1 ? "1 computer" : "\(n) computers" }
        var parts: [String] = []
        if reading > 0 { parts.append("Checkpoints of \(computers(reading)) are still being read.") }
        if failed > 0 { parts.append("Checkpoints of \(computers(failed)) could not be read.") }
        guard !parts.isEmpty else { return "Nothing matches." }
        let lead = reading > 0 ? "No match yet." : "Nothing matches."
        return ([lead] + parts).joined(separator: " ")
    }

    static func checkpointReads(in bridge: PresenterBridge, on host: HostID? = nil) -> (reading: Int, failed: Int) {
        let targetHost = host ?? bridge.shownHost
        let computers = targetHost.flatMap { bridge.host($0)?.summary.computers } ?? bridge.fleetSummary.computers
        let isConnected = bridge.connectionState(on: targetHost).isConnected
        var reading = 0
        var failed = 0
        for computer in computers {
            let state = try? bridge.kept(.checkpoints(computer: computer.id), on: targetHost)
            if state?.isLoading == true {
                reading += 1
            } else if state?.error != nil || state?.unsupportedReason != nil {
                failed += 1
            } else if state?.value == nil {
                // Not asked for yet: it is as the palette opens, while there is an engine to ask.
                if isConnected { reading += 1 } else { failed += 1 }
            }
        }
        return (reading, failed)
    }

    /// `web · 14:02`, with the day before the time of one taken on another.
    static func checkpointDetail(_ row: CheckpointRow, of computer: String, nowNs: Int64 = GrainBenchClock.nowNs()) -> String {
        "\(computer) · \(WorkbenchFormat.moment(ns: row.createdAtNs, nowNs: nowNs, seconds: false))"
    }

    struct ServerGoToSpec: Equatable {
        let id: String
        let title: String
        let detail: String?
        let route: ServersPanelRoute
    }

    static func serverGoToSpecs(fleet: FleetStore) -> [ServerGoToSpec] {
        var specs: [ServerGoToSpec] = [
            ServerGoToSpec(
                id: "servers-list",
                title: DesignCopy.Onboarding.hostsTitle,
                detail: nil,
                route: .list),
            ServerGoToSpec(
                id: "servers-add",
                title: DesignCopy.Onboarding.addHost,
                detail: nil,
                route: .add),
            ServerGoToSpec(
                id: "servers-this-mac",
                title: DesignCopy.Onboarding.thisMac,
                detail: nil,
                route: .thisMac),
        ]
        if !fleet.isCheckingLocalSsh, !fleet.localSshInclude.isEnabled {
            specs.append(ServerGoToSpec(
                id: "servers-enable-ssh",
                title: DesignCopy.Onboarding.enableSsh,
                detail: DesignCopy.Onboarding.thisMac,
                route: .thisMac))
        }
        if !fleet.isCheckingCliLink, fleet.cliLinkState.status != .linked {
            specs.append(ServerGoToSpec(
                id: "servers-install-cli",
                title: DesignCopy.Onboarding.installCli,
                detail: DesignCopy.Onboarding.thisMac,
                route: .thisMac))
        }
        return specs
    }
}
