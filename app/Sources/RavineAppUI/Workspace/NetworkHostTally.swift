import Foundation
import RavineAppCore
import RavineClient

/// What the `host_reached` facts of a span say of each host: how often it was reached and how
/// much went each way, and how often it was refused.
enum NetworkHostTally {
    struct Entry: Equatable, Identifiable {
        let host: String
        var reaches = 0
        var refused = 0
        /// Connections that neither reached the host nor were refused.
        var failed = 0
        var bytesOut: UInt64 = 0
        var bytesIn: UInt64 = 0
        /// How many of the connections have no count of their bytes: those Ravine reads say it when they end.
        var uncounted = 0
        /// The host's lines, oldest first.
        var lines: [RecordLine] = []

        var id: String { host }
    }

    /// Most reached first, then most refused, then by name.
    static func of(_ lines: [RecordLine]) -> [Entry] {
        var byHost: [String: Entry] = [:]
        // A boundary-terminated TLS connection emits both `way: "ended"` (open) and `way: "closed"`
        // (close with byte counts) for the same connection id. Deduplicate them so one connection
        // is counted as one reach, while a lone `closed` (opened before the span) still counts (B20i).
        // Each computer numbers its connections from one, and again each time it starts.
        struct Begun: Hashable {
            let computer: RecordScope
            let id: UInt64
        }
        var begun: [String: Set<Begun>] = [:]
        var endedNoId: [String: Int] = [:]
        for line in lines where line.kind == .hostReached && line.is == .fact {
            guard let host = line.reachedHost else { continue }
            var entry = byHost[host] ?? Entry(host: host)
            switch line.hostOutcome {
            case .refused: entry.refused += 1
            case .failed: entry.failed += 1
            case .reached:
                let way = line.fields["way"]?.stringValue
                if way == "ended" {
                    entry.reaches += 1
                    if let cid = line.fields["id"]?.uint64Value {
                        // One of the same number that never ended is another, cut with its helper.
                        if !begun[host, default: []].insert(Begun(computer: line.computer, id: cid)).inserted { entry.uncounted += 1 }
                    } else {
                        endedNoId[host, default: 0] += 1
                    }
                } else if way == "closed" {
                    let matchedOpen: Bool
                    if let cid = line.fields["id"]?.uint64Value {
                        matchedOpen = begun[host]?.remove(Begun(computer: line.computer, id: cid)) != nil
                    } else if let open = endedNoId[host], open > 0 {
                        endedNoId[host] = open - 1
                        matchedOpen = true
                    } else {
                        matchedOpen = false
                    }
                    if !matchedOpen {
                        entry.reaches += 1
                    }
                    entry.bytesOut &+= line.fields["bytes_out"]?.uint64Value ?? 0
                    entry.bytesIn &+= line.fields["bytes_in"]?.uint64Value ?? 0
                } else {
                    entry.reaches += 1
                    entry.bytesOut &+= line.fields["bytes_out"]?.uint64Value ?? 0
                    entry.bytesIn &+= line.fields["bytes_in"]?.uint64Value ?? 0
                }
            }
            entry.lines.append(line)
            byHost[host] = entry
        }
        for host in byHost.keys { byHost[host]!.uncounted += (begun[host]?.count ?? 0) + (endedNoId[host] ?? 0) }
        return byHost.values.sorted { ($0.reaches, $0.refused, $1.host) > ($1.reaches, $1.refused, $0.host) }
    }

    /// What a line says of its connection. One Ravine reads has a line when it begins and one when it ends.
    static func word(_ line: RecordLine) -> String {
        switch line.hostOutcome {
        case .refused: return "refused"
        case .failed(let why): return RecordLineWords.plain(why)
        case .reached: return line.fields["way"]?.stringValue == "closed" ? "ended" : "reached"
        }
    }

    static func filter(_ entries: [Entry], query: String) -> [Entry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return entries }
        return entries.filter { RecordPhrase.finds(q, inName: $0.host) }
    }
}

/// The columns of one host, each a lower bound written `≥` when the span may lack lines, or while a
/// connection goes on for its bytes. No refusal is `—`, and so are bytes nothing says yet.
struct NetworkColumns: Equatable {
    let reaches: String
    let bytesOut: String
    let bytesIn: String
    let refused: String

    static let reachesWidth: CGFloat = 72
    static let bytesWidth: CGFloat = 86
    static let refusedWidth: CGFloat = 72
}

extension NetworkColumns {
    init(_ entry: NetworkHostTally.Entry, whole: SpanWholeness) {
        /// What the connections counted moved: a lower bound while others go on, and nothing known when it is none.
        func bytes(_ n: UInt64) -> String {
            if entry.uncounted == 0 { return whole.bytes(n) }
            return n == 0 ? "—" : "≥\(ByteText.of(n))"
        }
        self.init(
            reaches: whole.count(entry.reaches), bytesOut: bytes(entry.bytesOut), bytesIn: bytes(entry.bytesIn),
            refused: entry.refused == 0 ? "—" : whole.count(entry.refused))
    }
}
