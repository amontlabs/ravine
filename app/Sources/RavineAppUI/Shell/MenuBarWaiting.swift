import Foundation
import RavineAppCore
import RavineClient

/// What the menu bar item says is waiting for the owner: the requests held and the links asked to
/// open, on every server reached. Nothing of a server not reached can be answered.
struct MenuBarWaiting: Equatable {
    /// What waits on one server that the panel under the menu bar item does not list one by one.
    struct Place: Equatable, Identifiable {
        let host: HostID
        let text: String
        var id: HostID { host }
    }

    let count: Int
    /// This Mac's links, which the panel lists one by one with their answers.
    let links: [LinkRow]
    /// This Mac's held requests, by computer.
    let held: [UInt64: Int]
    /// This Mac's held requests, and what waits on every other server. This Mac's links are not
    /// here: the panel lists each with its answers.
    let places: [Place]

    @MainActor
    init(fleet: FleetStore) {
        let bridge = fleet.bridge
        let localLinksAvailable = bridge.shownHost == .local
        var count = 0
        var places: [Place] = []
        for host in fleet.hosts where fleet.reachability(of: host).isLive {
            guard let hostState = bridge.host(host), hostState.history != nil else { continue }
            let summary = hostState.summary
            let links = (host == .local && localLinksAvailable)
                ? (bridge.projection?.links.count ?? summary.totalWaitingLinks)
                : summary.totalWaitingLinks
            let held = bridge.heldRequests(on: host).values.reduce(0, +)
            count += held + links
            let listedIndividually = host == .local && localLinksAvailable
            let words = WaitingWords.of(held: held, links: listedIndividually ? 0 : links)
            if !words.isEmpty { places.append(Place(host: host, text: "\(host.displayName): \(words)")) }
        }
        self.count = count
        self.places = places
        // The last state read stays shown when the engine goes: nothing in it can be answered.
        let answered = fleet.reachability(of: .local).isLive
        links = answered && localLinksAvailable ? (bridge.projection?.links ?? []) : []
        held = answered ? bridge.heldRequests(on: .local) : [:]
    }

    /// Beside the mark; nil while nothing waits.
    var badge: String? { count > 0 ? "\(count)" : nil }
    var accessibilityLabel: String { count > 0 ? "Ravine, \(count) waiting" : "Ravine" }
}

/// What waits for the owner, in words: `1 held request, 2 links`.
enum WaitingWords {
    static func of(held: Int, links: Int) -> String {
        var parts: [String] = []
        if held > 0 { parts.append(held == 1 ? "1 held request" : "\(held) held requests") }
        if links > 0 { parts.append(links == 1 ? "1 link" : "\(links) links") }
        return parts.joined(separator: ", ")
    }
}
