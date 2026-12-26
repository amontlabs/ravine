import Foundation
import RavineAppCore
import RavineClient

/// The changes of one computer's boundary that were sent and are not done, read from the
/// actions under way: what each asked, never what the engine holds. A secret shows by its
/// number and the variable it is to be read under, never by its value.
struct BoundaryGhosts: Equatable {
    struct OpenPort: Equatable {
        let guestPort: UInt16
        let kind: PortKind
    }

    struct Attach: Equatable {
        let secretId: UInt64
        let envVar: String
    }

    /// The mode asked, while it is under way.
    var mode: NetworkMode?
    /// What makes the boundary narrower and was not asked here, but with the command or before the app was
    /// opened. The engine tells its kind, and not the host or the secret.
    var elsewhere: Set<OperationKind> = []
    /// The mode change may or may not have been carried out.
    var modeIsUnknown = false
    var allowing: [String] = []
    var revoking: [String] = []
    /// The hosts being revoked by taking back the rule that let them through.
    var revokedByRule: [String] = []
    var reading: [String] = []
    var unreading: [String] = []
    var opening: [OpenPort] = []
    var closing: [UInt16] = []
    var preGranting: [ClosedRange<UInt16>] = []
    var attaching: [Attach] = []
    var detaching: [UInt64] = []
    /// A grant of a service under way, by its port and the label asked.
    var granting: [Granting] = []
    /// A revoke of a service under way, by its port.
    var revokingServices: [UInt16] = []

    struct Granting: Equatable {
        let port: UInt16
        let name: String
    }

    init() {}

    /// A host change under way that shows as a pending row of the host list.
    struct PendingHost: Hashable {
        let progress: String
        /// Nil for a change that was not asked here.
        let host: String?
    }

    /// The pending rows under the host list: a host being allowed or read that is not on the
    /// list yet; a host being unread that left it, as unread takes the host off the read list
    /// when it is called, and stays shown until the helper confirms; and a host being revoked, which
    /// leaves it in the same way. One still listed shows the change on its own row.
    func pendingHostRows(listed: Set<String>) -> [PendingHost] {
        allowing.filter { !listed.contains($0) }.map { PendingHost(progress: DesignCopy.Progress.allow, host: $0) }
            + reading.filter { !listed.contains($0) }.map { PendingHost(progress: DesignCopy.Progress.read, host: $0) }
            + unreading.filter { !listed.contains($0) }.map { PendingHost(progress: DesignCopy.Progress.unread, host: $0) }
            + Set(revoking + revokedByRule).subtracting(listed).sorted().map { PendingHost(progress: DesignCopy.Progress.revoke, host: $0) }
            + (elsewhere.contains(.unreadHost) ? [PendingHost(progress: DesignCopy.Progress.unread, host: nil)] : [])
            + (elsewhere.contains(.revokeHost) ? [PendingHost(progress: DesignCopy.Progress.revoke, host: nil)] : [])
    }

    /// The mode the control shows as on its way. One asked elsewhere shows on the knob: the engine puts a
    /// narrower mode there at the call, and does not tell where a wider one goes.
    func pendingMode(on mode: NetworkMode) -> NetworkMode? { self.mode ?? (elsewhere.contains(.setMode) ? mode : nil) }

    /// The secrets being taken from the computer that the engine lists on it no more: one still listed shows
    /// it on its own row.
    func pendingDetaches(attached: Set<UInt64>) -> [UInt64] { detaching.filter { !attached.contains($0) } }

    /// `ports` are this computer's open ports: a close names its port by the engine's number,
    /// which only they tie to the computer. `operations` are the engine's, whoever asked for them.
    init(actions: [ActionUnderWay], computer: UInt64, ports: [PortRow], operations: [OperationRow] = []) {
        let portIds = Set(ports.filter { $0.computer == computer }.map(\.id))
        for action in actions {
            let ours: Bool = if case .port(let id) = action.key { portIds.contains(id) } else { action.key.computer == computer }
            guard ours, let intent = action.intent else { continue }
            switch intent {
            case .setNetworkMode(let mode):
                self.mode = mode
                modeIsUnknown = action.isUnknown
            case .allowHost(let host): allowing.append(host)
            case .revokeHost(let host): revoking.append(host)
            case .readHost(let host): reading.append(host)
            case .unreadHost(let host): unreading.append(host)
            case .openPort(let port, let kind): opening.append(OpenPort(guestPort: port, kind: kind))
            case .closePort(let port): closing.append(port)
            case .grantPorts(let first, let last): preGranting.append(first...last)
            case .attachSecret(let secret, let envVar): attaching.append(Attach(secretId: secret, envVar: envVar))
            case .detachSecret(let secret): detaching.append(secret)
            case .grantService(let port, let name): granting.append(Granting(port: port, name: name))
            case .revokeService(let port): revokingServices.append(port)
            case .removeServiceRule(_, let host): if let host { revokedByRule.append(host) }
            case .addServiceRule: continue
            // A pre-grant being removed shows on its own row, which is still listed.
            case .revokePorts, .addSecret, .deleteSecret, .setUpComputer, .forkComputer, .createCheckpoint, .restoreCheckpoint,
                 .lifecycle:
                continue
            }
        }
        let asked: [(OperationKind, Int)] = [
            (.setMode, mode == nil ? 0 : 1), (.revokeHost, revoking.count), (.unreadHost, unreading.count),
            (.detachSecret, detaching.count), (.revokeService, revokingServices.count),
        ]
        for (kind, own) in asked where operations.count(where: { $0.computer == computer && $0.kind == kind }) > own {
            elsewhere.insert(kind)
        }
    }
}

/// One host of a computer as its host list shows it: on the list of allowed hosts, let through
/// whole by a rule of the computer (Allow & add makes one), or read. The list and such a rule each
/// let the host through alone, so the row says it is allowed for either, and its x takes both back.
/// A rule that denies the host whole (Always deny makes one) wins over both: the row says the host
/// is always denied, and its x takes that rule back.
struct BoundaryHostRow: Equatable, Identifiable {
    let host: String
    /// On the computer's list of allowed hosts.
    var onList = false
    var isRead = false
    /// The ids of the rules that let the whole host through.
    var allowRules: [String] = []
    /// The ids of the rules that deny the whole host.
    var denyRules: [String] = []

    var id: String { host }
    var isDenied: Bool { !denyRules.isEmpty }
    var isAllowed: Bool { onList || !allowRules.isEmpty }

    /// The hosts of `computer` by name, from its row and the rules among `rules` that name one of
    /// them and nothing else.
    static func rows(of computer: ComputerRow, rules: [RuleRow]) -> [BoundaryHostRow] {
        var byHost: [String: BoundaryHostRow] = [:]
        for host in computer.hosts { byHost[host, default: BoundaryHostRow(host: host)].onList = true }
        for host in computer.readHosts { byHost[host, default: BoundaryHostRow(host: host)].isRead = true }
        for row in rules where row.computer == computer.id && row.rule.namesWholeHost {
            let host = row.rule.host
            switch row.rule.action {
            case .allow: byHost[host, default: BoundaryHostRow(host: host)].allowRules.append(row.rule.id)
            case .deny: byHost[host, default: BoundaryHostRow(host: host)].denyRules.append(row.rule.id)
            case .hold: break
            }
        }
        return byHost.values.sorted { $0.host < $1.host }
    }

    /// What its x sends, one step after the other: off the list, then each rule that lets it
    /// through; for a host denied, each rule that denies it, and what lets it through stays.
    func revoke(computer: UInt64) -> [UserAction] {
        if isDenied { return denyRules.map { .removeServiceRule(computer: computer, id: $0) } }
        return (onList ? [.revokeHost(computer: computer, host: host)] : [])
            + allowRules.map { .removeServiceRule(computer: computer, id: $0) }
    }
}

/// A rule of the computer's own that decides less than every request to its host, or holds them: on
/// some tools, a method or a path. It lists no host, and is shown on a row of its own to be seen and
/// taken back. Always deny of a model call held for its tool makes one, `ravine network add-rule` any.
/// The rules an extension brought go with the extension.
struct BoundaryRuleRow: Equatable, Identifiable {
    let rule: Rule

    var id: String { rule.id }

    /// What of its host it decides: a tool the provider runs, or the start of a request; empty for all
    /// of it.
    var what: String {
        switch rule.tool {
        case .equals(let kind): kind
        case .versionedPrefix(let prefix): "\(prefix)…"
        case .any: DesignCopy.Hosts.everyTool
        case .none: [rule.method, rule.path].filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    static func rows(of computer: UInt64, rules: [RuleRow]) -> [BoundaryRuleRow] {
        rules.lazy.filter { $0.computer == computer }.map(\.rule)
            .filter { !$0.isServiceRule && $0.extension.isEmpty && !($0.namesWholeHost && $0.action != .hold) }
            .map(BoundaryRuleRow.init)
            .sorted { ($0.rule.host, $0.what, $0.id) < ($1.rule.host, $1.what, $1.id) }
    }
}

extension PresenterBridge {
    /// Whether one of `steps` is under way, or `sequence` is still running through them.
    func isUnderWay(anyOf steps: [UserAction], sequence: SequenceSubmission? = nil) -> Bool {
        if case .started(let id) = sequence, self.sequence(id)?.state == .running { return true }
        return steps.contains { actions[$0.key]?.kind == $0.kind }
    }

    /// Why the last of `steps` that was not done was not, while none is under way.
    func lastProblem(of steps: [UserAction], on host: HostID? = nil) -> String? {
        steps.lazy.compactMap { self.lastProblem($0.key, on: host) }.first
    }

    /// Sends `action` held to `history` (returning `.notStarted` without sending when `history`
    /// no longer matches the host's current history, and pushing a warning toast into `window`).
    @discardableResult
    func send(_ action: UserAction, on host: HostID? = nil, window: WindowState? = nil, history: String?) -> Submission {
        let target = host ?? shownHost ?? .local
        let currentHistory = (target == shownHost ? projection?.history : nil) ?? self.host(target)?.history
        if let history, let currentHistory, history != currentHistory {
            action.discard()
            window?.pushToast(.warning, UserText.otherHistory)
            return .notStarted(.otherHistory)
        }
        do throws(RavineError) {
            let result = try act(action, on: host, history: history)
            noteNotStarted(result, window: window)
            return result
        } catch {
            if error.code == .historyChanged {
                window?.pushToast(.warning, UserText.otherHistory)
                return .notStarted(.otherHistory)
            }
            window?.pushToast(.error, target.placed(error.userMessage))
            return .notStarted(.notConnected)
        }
    }

    /// Sends `steps` in order, held to `history`.
    @discardableResult
    func send(inOrder steps: [UserAction], on host: HostID? = nil, window: WindowState? = nil, history: String?) -> SequenceSubmission {
        let target = host ?? shownHost ?? .local
        let currentHistory = (target == shownHost ? projection?.history : nil) ?? self.host(target)?.history
        if let history, let currentHistory, history != currentHistory {
            for step in steps { step.discard() }
            window?.pushToast(.warning, UserText.otherHistory)
            return .notStarted(.otherHistory)
        }
        do throws(RavineError) {
            let result = try act(inOrder: steps, on: host, history: history)
            noteNotStarted(result, window: window)
            return result
        } catch {
            if error.code == .historyChanged {
                window?.pushToast(.warning, UserText.otherHistory)
                return .notStarted(.otherHistory)
            }
            window?.pushToast(.error, target.placed(error.userMessage))
            return .notStarted(.notConnected)
        }
    }

    /// Attaches `secret` to `computer` under `envVar`, checking client-side preconditions before
    /// sending any host-allow or host-read steps.
    @discardableResult
    func sendAttach(
        secret: UInt64, computer: UInt64, envVar: String, allow: Bool, read: Bool,
        on host: HostID? = nil, window: WindowState? = nil, history: String?
    ) -> SequenceSubmission {
        let target = host ?? shownHost ?? .local
        let currentHistory = (target == shownHost ? projection?.history : nil) ?? self.host(target)?.history
        if let history, let currentHistory, history != currentHistory {
            window?.pushToast(.warning, UserText.otherHistory)
            return .notStarted(.otherHistory)
        }
        if target == shownHost, let projection,
           let refusal = AttachNeeds.refusal(secret: secret, computer: computer, envVar: envVar, in: projection)
        {
            return .notStarted(.attachRefused(refusal))
        }
        do throws(RavineError) {
            let result = try attach(
                secret: secret, computer: computer, envVar: envVar, allow: allow, read: read,
                on: host, history: history)
            noteNotStarted(result, window: window)
            return result
        } catch {
            if error.code == .historyChanged {
                window?.pushToast(.warning, UserText.otherHistory)
                return .notStarted(.otherHistory)
            }
            window?.pushToast(.error, target.placed(error.userMessage))
            return .notStarted(.notConnected)
        }
    }

    private func noteNotStarted(_ result: Submission, window: WindowState?) {
        guard case .notStarted(let why) = result else { return }
        switch why {
        case .otherHistory: window?.pushToast(.warning, UserText.otherHistory)
        case .notConnected: window?.pushToast(.warning, UserText.notConnectedForAction)
        case .alreadyUnderWay, .secretValueInUse, .attachRefused: break
        }
    }

    private func noteNotStarted(_ result: SequenceSubmission, window: WindowState?) {
        guard case .notStarted(let why) = result else { return }
        switch why {
        case .otherHistory: window?.pushToast(.warning, UserText.otherHistory)
        case .notConnected: window?.pushToast(.warning, UserText.notConnectedForAction)
        case .alreadyUnderWay, .secretValueInUse, .attachRefused: break
        }
    }
}

/// A host the computer was seen reaching or was refused, and that is not allowed now: from the
/// engine's lists and from the `host_reached` facts of the record held.
struct BoundarySeenHost: Equatable, Identifiable {
    let host: String
    /// How often the record says it was refused or reached, counted as the Network lens does.
    var refused = 0
    var reached = 0
    /// The engine lists it as refused.
    var listedRefused = false
    /// The time of its first line in the record held.
    var firstSeenNs: Int64?

    var id: String { host }

    var isRefused: Bool { refused > 0 || listedRefused }

    /// `refused 3×`, `reached 2×`, both when it was both, or `refused` or `seen` when the record held has no
    /// line that says either.
    var summary: String {
        let counted = [reached > 0 ? "reached \(reached)×" : nil, refused > 0 ? "refused \(refused)×" : nil].compactMap { $0 }
        if !counted.isEmpty { return counted.joined(separator: " · ") }
        return listedRefused ? "refused" : "seen"
    }

    /// The hosts seen or refused and not in `allowed`, the one first seen last on top, then
    /// those the record held does not show, by name. A port written after the host is dropped:
    /// a host is allowed by its name.
    static func build(lists: HostLists?, lines: [RecordLine], allowed: [String]) -> [BoundarySeenHost] {
        let allowedSet = Set(allowed)
        var byHost: [String: BoundarySeenHost] = [:]
        // A connection refused before it named a host has only its address, which no list takes.
        for tally in NetworkHostTally.of(lines.filter { $0.fields["host"]?.stringValue?.isEmpty == false }) {
            let host = bare(tally.host)
            guard !allowedSet.contains(host) else { continue }
            var entry = byHost[host] ?? BoundarySeenHost(host: host)
            entry.refused += tally.refused
            entry.reached += tally.reaches
            entry.firstSeenNs = (tally.lines.map(\.timeNs) + [entry.firstSeenNs].compactMap { $0 }).min()
            byHost[host] = entry
        }
        for host in lists?.denied ?? [] where !allowedSet.contains(bare(host)) {
            byHost[bare(host), default: BoundarySeenHost(host: bare(host))].listedRefused = true
        }
        for host in lists?.seen ?? [] where !allowedSet.contains(bare(host)) && byHost[bare(host)] == nil {
            byHost[bare(host)] = BoundarySeenHost(host: bare(host))
        }
        return byHost.values.sorted { a, b in
            switch (a.firstSeenNs, b.firstSeenNs) {
            case (let x?, let y?) where x != y: x > y
            case (.some, nil): true
            case (nil, .some): false
            default: a.host < b.host
            }
        }
    }

    /// The hosts the engine left out of `lists` and that no line of the record held shows either, in words:
    /// `and 210 more reached, 3 more refused, in the record`. Nil when there are none. One host may be both
    /// reached and refused, so the two are not added up.
    static func leftOut(lists: HostLists?, lines: [RecordLine]) -> String? {
        guard let lists, lists.seenLeftOut > 0 || lists.deniedLeftOut > 0 else { return nil }
        let tallies = NetworkHostTally.of(lines.filter { $0.fields["host"]?.stringValue?.isEmpty == false })
        func rest(_ leftOut: UInt32, past listed: [String], _ shown: (NetworkHostTally.Entry) -> Bool) -> Int {
            max(0, Int(leftOut) - Set(tallies.filter(shown).map { bare($0.host) }).subtracting(listed.map(bare)).count)
        }
        let reached = rest(lists.seenLeftOut, past: lists.seen) { $0.reaches > 0 }
        let refused = rest(lists.deniedLeftOut, past: lists.denied) { $0.refused > 0 }
        let said = [reached > 0 ? "\(reached) more reached" : nil, refused > 0 ? "\(refused) more refused" : nil]
            .compactMap { $0 }
        return said.isEmpty ? nil : "and \(said.joined(separator: ", ")), in the record"
    }

    /// `api.example.com` of `api.example.com:443`.
    static func bare(_ host: String) -> String {
        guard let colon = host.lastIndex(of: ":"), !host[host.index(after: colon)...].isEmpty,
              host[host.index(after: colon)...].allSatisfy(\.isNumber),
              !host[..<colon].contains(":")
        else { return host }
        return String(host[..<colon])
    }
}
