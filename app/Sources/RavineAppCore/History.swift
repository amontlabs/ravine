import Foundation
import RavineClient

extension RavineProjection {
    public func computer(_ id: UInt64) -> ComputerRow? {
        computers.first { $0.id == id }
    }

    public func operation(_ id: UInt64) -> OperationRow? {
        operations.first { $0.id == id }
    }
}

/// The kinds of change History lists (`first-screen-branching-timeline`).
public enum HistoryCategory: String, Hashable, Sendable, CaseIterable {
    case checkpoint
    case fork
    case restore
    /// A change of what can cross a computer's boundary: network mode, hosts, secrets, links,
    /// ports.
    case boundary
    /// A computer set up, started, stopped, paused or dropped.
    case lifecycle

    public var title: String {
        switch self {
        case .checkpoint: "Checkpoints"
        case .fork: "Forks"
        case .restore: "Restores"
        case .boundary: "Network and secrets"
        case .lifecycle: "Lifecycle"
        }
    }
}

/// A call that undoes or goes back past one entry of History. Each is a real call of the engine
/// that applies to the state shown now, in the history `history`; the store refuses it once the
/// engine has another.
public struct HistoryRevertAction: Hashable, Sendable {
    public enum Call: Hashable, Sendable {
        case restoreCheckpoint(computer: UInt64, checkpoint: UInt64)
        case revokeHost(computer: UInt64, host: String)
        case readHost(computer: UInt64, host: String)
        case unreadHost(computer: UInt64, host: String)
        case setNetworkMode(computer: UInt64, mode: NetworkMode)
        case detachSecret(secret: UInt64, computer: UInt64)
        case revokeService(computer: UInt64, port: UInt16)
    }

    public let history: String
    public let call: Call

    public init(history: String, call: Call) {
        self.history = history
        self.call = call
    }

    public var action: UserAction {
        switch call {
        case .restoreCheckpoint(let c, let cp): .restoreCheckpoint(computer: c, checkpoint: cp)
        case .revokeHost(let c, let host): .revokeHost(computer: c, host: host)
        case .readHost(let c, let host): .readHost(computer: c, host: host)
        case .unreadHost(let c, let host): .unreadHost(computer: c, host: host)
        case .setNetworkMode(let c, let mode): .setNetworkMode(computer: c, mode: mode)
        case .detachSecret(let s, let c): .detachSecret(secret: s, computer: c)
        case .revokeService(let c, let port): .revokeService(computer: c, port: port)
        }
    }

    public var title: String {
        switch call {
        case .restoreCheckpoint(_, let cp): "Restore #\(cp)"
        case .revokeHost: "Revoke"
        case .readHost: "Turn reading on"
        case .unreadHost: "Turn reading off"
        case .setNetworkMode(_, let mode): "Set back to \(mode.rawValue)"
        case .detachSecret: "Detach"
        case .revokeService: "Revoke"
        }
    }
}

/// Where an entry of History comes from.
public enum HistorySource: Hashable, Sendable {
    /// A line of the record of computer `of`, or of the engine's own when it is nil, which carries the time
    /// the recorder wrote it. Each record numbers its lines apart.
    case record(lineSeq: UInt64, of: UInt64?)
    /// An event `follow` delivered that no record line read yet holds. It has no time.
    case liveEvent
}

/// One entry of History: one event of the engine, as the record or `follow` gave it.
public struct HistoryEntry: Hashable, Sendable, Identifiable {
    /// The history and the event's number in it.
    public let id: String
    public let eventSeq: UInt64
    public let time: Date?
    public let computer: UInt64?
    public let category: HistoryCategory
    public let title: String
    public let kind: EpistemicKind
    public let source: HistorySource
    public let revert: HistoryRevertAction?
}

/// Builds History from what the app read: record lines, and the events `follow` delivered for
/// what no line read yet holds. Nothing in it is made up: each entry is one engine event, and an
/// event whose meaning is not certain from what was read makes no entry.
public enum HistoryBuilder {
    /// One engine event, from a record line or from `follow`.
    public struct Item: Sendable {
        let event: RavineEvent
        let eventSeq: UInt64
        /// nil for a line of the first version of the record, which names no history.
        let history: String?
        let time: Date?
        let timeNs: Int64?
        let scope: UInt64?
        let kind: EpistemicKind
        let source: HistorySource

        var recordLineSeq: UInt64? {
            if case .record(let seq, _) = source { return seq }
            return nil
        }

        var key: String {
            if let history { return "\(history):\(eventSeq)" }
            // A line of the first version names no history; its number counts within its
            // computer's record only.
            if case .record(let line, _) = source { return "line:\(scope.map { "c\($0)" } ?? "engine"):\(line)" }
            return "event:\(eventSeq)"
        }
    }

    /// The items of record lines: only facts that are engine events. Decoding them is the
    /// costly part: call it off the main actor, when the record is read.
    public static func recordItems(_ lines: [RecordLine]) -> [Item] {
        let decoder = RecordEventDecoder()
        return lines.compactMap { recordItem($0, using: decoder) }
    }

    static func recordItem(_ line: RecordLine, using decoder: RecordEventDecoder) -> Item? {
        guard case .engineEvent(let eventSeq, let history) = line.source,
              let event = try? decoder.decode(line)
        else { return nil }
        var scope: UInt64?
        if case .computer(let id) = line.computer { scope = id }
        return Item(
            event: event, eventSeq: eventSeq, history: history, time: line.time, timeNs: line.timeNs,
            scope: scope, kind: EpistemicClassifier.classify(recordLine: line), source: .record(lineSeq: line.seq, of: scope))
    }

    /// `names` holds the name of every computer seen in this history, dropped ones too.
    /// Entries come newest first: the shown history's in the engine's order, and before them,
    /// oldest at the end, what the record holds of earlier histories, by time.
    /// The computers are of `host`, which the entries name where they speak of its ports or files.
    /// `completeComputers` are those whose record was read whole: every event naming them is in
    /// `recordItems`.
    public static func build(
        recordItems: [Item], liveEvents: [EventRecord], projection: RavineProjection?, names: [UInt64: String],
        completeComputers: Set<UInt64> = [], host: HostID = .local
    ) -> [HistoryEntry] {
        let current = projection?.history
        var seen = Set<String>()
        var mine: [Item] = []
        var older: [Item] = []
        for item in recordItems where seen.insert(item.key).inserted {
            if item.history != nil, item.history == current { mine.append(item) } else { older.append(item) }
        }
        if let current {
            for record in liveEvents {
                let item = Item(
                    event: record.event, eventSeq: record.seq, history: current, time: nil, timeNs: nil,
                    scope: nil, kind: .fact, source: .liveEvent)
                if seen.insert(item.key).inserted { mine.append(item) }
            }
        }
        // The engine's order is its event numbers; the clock may step, so it comes second.
        mine.sort { ($0.eventSeq, $0.timeNs ?? .max) < ($1.eventSeq, $1.timeNs ?? .max) }
        older.sort { ($0.timeNs ?? 0, $0.eventSeq) < ($1.timeNs ?? 0, $1.eventSeq) }

        var entries: [HistoryEntry] = []
        // Earlier histories: each walked on its own, offering no revert.
        var groups: [String: [Item]] = [:]
        var groupOrder: [String] = []
        for item in older {
            let g = item.history ?? "-"
            if groups[g] == nil { groupOrder.append(g) }
            groups[g, default: []].append(item)
        }
        for g in groupOrder {
            var walk = Walk(projection: nil, names: [:], host: host)
            for item in groups[g] ?? [] {
                if let e = walk.entry(for: item) { entries.append(e) }
            }
        }
        var walk = Walk(projection: projection, names: names, host: host)
        var previous: UInt64?
        for item in mine {
            // Events are missing before this one: what was known of a computer whose record is
            // not read whole may have changed unseen.
            if let previous, item.eventSeq > previous + 1 { walk.forget(except: completeComputers) }
            previous = item.eventSeq
            if let e = walk.entry(for: item) { entries.append(e) }
        }
        return entries.reversed()
    }

    /// Walks one history's events oldest first, keeping what an entry's text and revert need.
    struct Walk {
        let projection: RavineProjection?
        let host: HostID
        var names: [UInt64: String]
        var secretNames: [UInt64: String] = [:]
        var modes: [UInt64: NetworkMode] = [:]
        var states: [UInt64: ComputerState] = [:]
        var ports: [UInt64: Port] = [:]

        /// The yes each line of an ask was given last, until a request is held on it again or it ends.
        var yeses: [UInt32: (computer: UInt64, answer: AskAction)] = [:]
        /// The lines of asks told held: no other line gets the number of one, on any computer.
        var heldLines: Set<UInt32> = []

        /// A port asked for. `isOpen` is nil when events are missing since.
        struct Port {
            let computer: UInt64
            let guestPort: UInt16
            var isOpen: Bool?
        }

        init(projection: RavineProjection?, names: [UInt64: String], host: HostID) {
            self.projection = projection
            self.host = host
            self.names = names
            for s in projection?.secrets ?? [] { secretNames[s.id] = s.name }
        }

        /// Forgets what was known of each computer but those in `keep`.
        mutating func forget(except keep: Set<UInt64>) {
            states = states.filter { keep.contains($0.key) }
            modes = modes.filter { keep.contains($0.key) }
            // A request may have been held in between.
            yeses = yeses.filter { keep.contains($0.value.computer) }
            for (id, port) in ports where port.isOpen == false && !keep.contains(port.computer) { ports[id]!.isOpen = nil }
        }

        /// The yes the Deny of `row` takes back, noting what `row` says of its line. To use up a yes that no
        /// request came for, the engine puts a Deny in the line of its own; it takes no second answer of
        /// yours on one line unless a request was held on it in between.
        private mutating func takenBack(by row: AskLineRow) -> AskAction? {
            let yes = yeses.removeValue(forKey: row.line)?.answer
            guard row.status == .answered, let answer = row.answer else { return nil }
            if answer == .allowOnce || answer == .allowAndAdd { yeses[row.line] = (row.computer, answer) }
            return answer == .deny ? yes : nil
        }

        func name(_ c: UInt64) -> String { names[c] ?? "computer #\(c)" }
        func secretName(_ s: UInt64) -> String { secretNames[s] ?? "secret \(s)" }

        /// The computer as shown now, when it can take a call: no operation holds it and it is
        /// in a settled state.
        func settled(_ c: UInt64) -> ComputerRow? {
            guard let row = projection?.computer(c), row.op == nil,
                  [.stopped, .running, .paused].contains(row.state)
            else { return nil }
            return row
        }

        func revert(_ call: HistoryRevertAction.Call) -> HistoryRevertAction? {
            projection.map { HistoryRevertAction(history: $0.history, call: call) }
        }

        mutating func entry(for item: Item) -> HistoryEntry? {
            func make(_ category: HistoryCategory, _ computer: UInt64?, _ title: String, _ revert: HistoryRevertAction? = nil) -> HistoryEntry {
                HistoryEntry(
                    id: item.key, eventSeq: item.eventSeq, time: item.time, computer: computer ?? item.scope,
                    category: category, title: title, kind: item.kind, source: item.source, revert: revert)
            }
            switch item.event {
            case .computerAdded(let e):
                names[e.computer] = e.name
                modes[e.computer] = e.networkMode
                states[e.computer] = e.state
                if let cp = e.parentCheckpoint {
                    return make(.fork, e.computer, "Forked \(e.name) from checkpoint #\(cp)")
                }
                return make(.lifecycle, e.computer, "Set up \(e.name)")
            case .computerDropped(let c):
                let before = states.removeValue(forKey: c)
                if before == .settingUp { return make(.lifecycle, c, "Setup failed for \(name(c))") }
                return make(.lifecycle, c, "Dropped \(name(c))")
            case .computerState(let c, let state, let cause):
                let before = states[c]
                states[c] = state
                // Nothing is said of a state whose state before is not known, or that follows
                // a restore, which its own entry covers.
                guard let before, before != .restoring else { return nil }
                switch (before, state) {
                case (.starting, .running): return make(.lifecycle, c, "Started \(name(c))")
                case (.resuming, .running): return make(.lifecycle, c, "Resumed \(name(c))")
                case (.pausing, .paused): return make(.lifecycle, c, "Paused \(name(c))")
                // Nobody asked for it: its disk was full or failed, or a pause came too late for
                // its answer.
                case (.running, .paused): return make(.lifecycle, c, "Paused \(name(c))\(cause.map { ": \(UserText.why($0))" } ?? "")")
                case (.stopping, .stopped): return make(.lifecycle, c, "Stopped \(name(c))")
                // Nobody asked for it, and why is not known: a crash, a power-off inside it, the machine
                // under it restarted.
                case (.running, .stopped), (.paused, .stopped), (.pausing, .stopped), (.resuming, .stopped),
                     (.notObserved, .stopped):
                    return make(.lifecycle, c, "\(name(c)) stopped")
                case (_, .notObserved): return make(.lifecycle, c, "Lost sight of \(name(c))")
                default: return nil
                }
            case .computerCheckpoint(let e):
                let row = settled(e.computer)
                if e.taken {
                    let named = e.label.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
                    let back = row.flatMap { $0.lastCheckpoint == e.checkpoint ? nil : revert(.restoreCheckpoint(computer: e.computer, checkpoint: e.checkpoint)) }
                    return make(.checkpoint, e.computer, "Checkpoint #\(e.checkpoint) of \(name(e.computer))\(named)", back)
                }
                var back: HistoryRevertAction?
                if let parent = e.parent, parent != e.checkpoint, let row, row.lastCheckpoint != parent {
                    back = revert(.restoreCheckpoint(computer: e.computer, checkpoint: parent))
                }
                return make(.restore, e.computer, "Restored \(name(e.computer)) to checkpoint #\(e.checkpoint)", back)
            case .networkMode(let c, let mode):
                let before = modes[c]
                modes[c] = mode
                var back: HistoryRevertAction?
                if let before, before != mode, let row = settled(c), row.networkMode != before {
                    back = revert(.setNetworkMode(computer: c, mode: before))
                }
                return make(.boundary, c, "Set the network of \(name(c)) to \(mode.rawValue)", back)
            case .hostAllowed(let c, let host):
                let still = projection?.computer(c)?.hosts.contains(host) ?? false
                return make(.boundary, c, "Allowed \(host) on \(name(c))", still ? revert(.revokeHost(computer: c, host: host)) : nil)
            case .hostRevoked(let c, let host):
                return make(.boundary, c, "Revoked \(host) on \(name(c))")
            case .hostRead(let c, let host):
                let still = projection?.computer(c)?.readHosts.contains(host) ?? false
                return make(
                    .boundary, c, "Turned reading on for \(host) on \(name(c))",
                    still ? revert(.unreadHost(computer: c, host: host)) : nil)
            case .hostUnread(let c, let host):
                let present = projection?.computer(c) != nil
                let unread = present && !(projection?.computer(c)?.readHosts.contains(host) ?? true)
                return make(
                    .boundary, c, "Turned reading off for \(host) on \(name(c))",
                    unread ? revert(.readHost(computer: c, host: host)) : nil)
            case .secretAdded(let s, let n):
                secretNames[s] = n
                return make(.boundary, nil, "Added secret \(n)")
            case .secretDeleted(let s):
                return make(.boundary, nil, "Deleted secret \(secretName(s))")
            case .secretAttached(let row):
                let attached = projection?.attachments.contains(row) ?? false
                let present = projection?.computer(row.computer) != nil
                return make(
                    .boundary, row.computer, "Gave secret \(secretName(row.secret)) to \(name(row.computer)) as \(row.envVar)",
                    attached && present ? revert(.detachSecret(secret: row.secret, computer: row.computer)) : nil)
            case .secretDetached(let s, let c):
                return make(.boundary, c, "Took secret \(secretName(s)) back from \(name(c))")
            case .linkResolved(_, let outcome, let computer):
                switch outcome {
                case .approved: return make(.boundary, computer, "Approved a browser sign-in link")
                case .denied: return make(.boundary, computer, "Denied a browser sign-in link")
                case .expired, .cancelled: return nil
                }
            case .portOpening(let row):
                // Only asked for: another program can hold the port.
                ports[row.id] = Port(computer: row.computer, guestPort: row.guestPort, isOpen: false)
                return nil
            case .portState(let p, let state, _):
                guard state == .open, let port = ports[p], port.isOpen != true else { return nil }
                ports[p]!.isOpen = true
                let what = port.guestPort == 0 ? "the preview" : "port \(port.guestPort)"
                return make(.boundary, port.computer, "Opened \(what) of \(name(port.computer))")
            case .portClosed(let p, let computer):
                guard let port = ports.removeValue(forKey: p) else { return make(.boundary, computer, "Closed a port of \(name(computer))") }
                if port.isOpen == false {
                    let what = port.guestPort == 0 ? "The preview" : "Port \(port.guestPort)"
                    return make(.boundary, port.computer, "\(what) of \(name(port.computer)) did not open")
                }
                let what = port.guestPort == 0 ? "the preview" : "port \(port.guestPort)"
                return make(.boundary, port.computer, "Closed \(what) of \(name(port.computer))")
            case .serviceGranted(let c, let grant):
                let still = projection?.computer(c)?.services.contains(grant) ?? false
                return make(
                    .boundary, c, "Let \(name(c)) reach port \(grant.port) on \(host.placed("this Mac")), as \(grant.name)",
                    still ? revert(.revokeService(computer: c, port: grant.port)) : nil)
            case .serviceRevoked(let c, let port):
                return make(.boundary, c, "Took back port \(port) of \(host.placed("this Mac")) from \(name(c))")
            case .portGranted(let range):
                return make(.boundary, range.computer, "Pre-granted \(range.text) of \(name(range.computer))")
            case .portRevoked(let range):
                return make(.boundary, range.computer, "Removed the pre-grant of \(range.text) of \(name(range.computer))")
            case .ruleAdded(let row):
                // The port is not on the computer, but on its host.
                let of = row.rule.isServiceRule ? "for" : "on"
                return make(.boundary, row.computer, "Added a rule that \(row.rule.action.verb) \(row.rule.matched(on: host)) \(of) \(name(row.computer))")
            case .ruleRemoved(let c, let id):
                return make(.boundary, c, "Removed rule \(id) of \(name(c))")
            case .askUnlisted(let c, let on):
                return make(.boundary, c, on ? "Turned asking on unlisted hosts on for \(name(c))" : "Turned asking on unlisted hosts off for \(name(c))")
            case .askLine(let row) where row.isServiceCall:
                let takenBack = takenBack(by: row)
                switch row.status {
                case .held where heldLines.insert(row.line).inserted:
                    return make(.boundary, row.computer, "Held a call to port \(row.service) on \(host.placed("this Mac")) for \(name(row.computer)) for your answer")
                case .answered:
                    guard let answer = row.answer else { return nil }
                    return make(.boundary, row.computer, "\(takenBack.map { "Took back \($0.title)" } ?? answer.title) for a call to port \(row.service) on \(host.placed("this Mac")) for \(name(row.computer))")
                case .held, .notAnswered:
                    return nil
                }
            case .askLine(let row):
                let takenBack = takenBack(by: row)
                // A line is told once when it is first held, with all the copies that came by then, and
                // once when it is answered; the copies that come later and the steps between are not.
                switch row.status {
                case .held where heldLines.insert(row.line).inserted:
                    return make(.boundary, row.computer, "Held a request to \(row.destination) on \(name(row.computer)) for your answer")
                case .answered:
                    guard let answer = row.answer else { return nil }
                    // An answer that adds a rule is about the host, whatever port was asked for.
                    let place = switch takenBack ?? answer {
                    case .allowAndAdd, .alwaysDeny: row.host
                    case .allowOnce, .deny: row.destination
                    }
                    return make(.boundary, row.computer, "\(takenBack.map { "Took back \($0.title)" } ?? answer.title) for \(place) on \(name(row.computer))")
                case .held, .notAnswered:
                    return nil
                }
            case .sessionRegistered, .sessionEvicted, .callRefused, .secretHost, .linkRequested,
                 .operationStarted, .operationFinished, .computerEpochs, .askLineClosed, .extensionRow, .extensionRowRemoved,
                 .listenersChanged:
                return nil
            case .filesImported(let e):
                let dest = "~/\(e.spec.dest)"
                switch e.outcome {
                case .done: return make(.lifecycle, e.computer, "Copied from \(host.placed("your Mac")) into \(name(e.computer)) at \(dest)")
                case .failed(.outcomeUnknown): return make(.lifecycle, e.computer, "Copy into \(name(e.computer)) at \(dest) not known to be in place")
                case .failed: return make(.lifecycle, e.computer, "Copy into \(name(e.computer)) at \(dest) placed nothing")
                }
            }
        }
    }
}

extension RavineEvent {
    /// Whether this event can create a History entry, update History Walk state, or change revert
    /// availability (`Walk.settled` checks `row.op == nil`, so operation start/finish affect it).
    var affectsHistory: Bool {
        switch self {
        case .computerAdded, .computerDropped, .computerState, .computerCheckpoint, .networkMode,
             .hostAllowed, .hostRevoked, .hostRead, .hostUnread,
             .secretAdded, .secretDeleted, .secretAttached, .secretDetached,
             .portOpening, .portClosed, .serviceGranted, .serviceRevoked,
             .portGranted, .portRevoked, .ruleAdded, .ruleRemoved, .askUnlisted,
             .filesImported, .operationStarted, .operationFinished:
            true
        case .linkResolved(_, let outcome, _):
            outcome == .approved || outcome == .denied
        case .portState(_, let state, _):
            state == .open
        case .askLine(let row):
            row.status == .held || (row.status == .answered && row.answer != nil)
        case .sessionRegistered, .sessionEvicted, .callRefused, .secretHost, .linkRequested,
             .computerEpochs, .askLineClosed, .extensionRow, .extensionRowRemoved,
             .listenersChanged:
            false
        }
    }
}
