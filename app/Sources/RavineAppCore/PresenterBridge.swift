import Dispatch
import Foundation
import Observation
import RavineClient

/// What asking for several actions in order did.
public enum SequenceSubmission: Equatable, Sendable {
    case started(SequenceID)
    case notStarted(NotStarted)
}

/// Every engine the app follows, through the one presenter of `libravine_client` that follows them all
/// (`RavinePresenter` in `ravine_client.h`). It holds no logic of its own: the presenter connects, reads,
/// orders the calls and says how each ended, and this says so to the views, in the types they draw.
///
/// Nothing is asked on a timer. The presenter's descriptor wakes the main queue when something moved on, and
/// only what did is read again: the fleet, the state and the actions into the properties below, and for the
/// rest a number, which every read of it touches. A view that reads through this is therefore drawn again when
/// what it read is another, and never otherwise.
///
/// Every action is held to the history of the state shown as it is asked (`NoCrossHistoryMutation`), whoever
/// asks for it: numbers name other things once an engine was rebuilt.
@MainActor
@Observable
public final class PresenterBridge {
    /// Every host followed, or that was.
    public private(set) var fleet = PresenterFleet.empty
    /// The state of the host shown; nil before the first.
    public private(set) var projection: RavineProjection?
    /// The actions of the host shown.
    public private(set) var actions = ActionStates()
    /// The sequences, the copies, the operations that failed and the jobs of the host shown.
    public private(set) var activity = PresenterActions.none
    /// What `show` said last.
    public private(set) var view = PresenterView()
    /// The number of the host it shows. Every read of that host touches this and not `view`, which is another with
    /// each line looked at: no view is drawn again for that alone.
    private var shown: UInt32 = 0
    /// Why the last read of one of the four above failed: what that one holds is what was read before. It stands until
    /// that one is read again.
    public private(set) var readError: RavineError?
    public private(set) var isClosed = false
    /// Why this Mac's engine does not answer yet, as the last try to start it said. The presenter knows only
    /// that nobody answers.
    public internal(set) var localStartError: RavineError?

    /// How many times each of these moved on: what is read of them on demand is another since.
    public private(set) var recordVersion: UInt64 = 0
    /// `recordVersion` without the times it moved on for a view this app showed, which changes no record.
    public private(set) var recordContentVersion: UInt64 = 0
    public private(set) var historyVersion: UInt64 = 0
    public private(set) var auxVersion: UInt64 = 0
    /// How many times the state, and the actions, of any host moved on: what is read of a host that is not
    /// shown is another since.
    private var stateVersion: UInt64 = 0
    private var actionsVersion: UInt64 = 0
    /// How many views were shown: the presenter moves the records on once for each.
    @ObservationIgnored private var viewsShown: UInt64 = 0
    @ObservationIgnored private let recordPages = RecordPages()
    /// Who wants the records of every running computer read on (`readRecords`).
    @ObservationIgnored private var recordReaders: Set<UUID> = []
    /// What was last read of the hosts that are not shown, each with the count it was read at.
    @ObservationIgnored private var statesElsewhere: [UInt32: (version: UInt64, state: RavineProjection?)] = [:]
    @ObservationIgnored private var actionsElsewhere: [UInt32: (version: UInt64, states: ActionStates)] = [:]

    @ObservationIgnored let handle: any PresenterClient
    /// The number the presenter gave each host followed, and how it is reached. One followed again has another.
    private var followed: [HostID: (number: UInt32, config: PresenterHostConfig)]
    /// What `readError` is of: each topic whose last read failed.
    @ObservationIgnored private var readErrors: [PresenterTopics: RavineError] = [:]
    /// Who waits for a job, by its number: each looks whether it is over, and is let go of once it is.
    @ObservationIgnored private var waiting: [UInt64: (_ closed: Bool) -> Bool] = [:]
    /// Told of each topic as it is read again, for the tests of what is read.
    @ObservationIgnored var readObserver: ((PresenterTopics) -> Void)?
    /// Called as another view is about to be shown, for the tests of one that cannot be.
    @ObservationIgnored var beforeShow: (() throws(RavineError) -> Void)?

    // -----------------------------------------------------------------------------------------
    // The hosts
    // -----------------------------------------------------------------------------------------

    /// Follows `hosts` from now on, each by its own connection: one listed twice by one, as it is listed first.
    public convenience init(hosts: [(id: HostID, config: PresenterHostConfig)]) throws(RavineError) {
        var unique: [(id: HostID, config: PresenterHostConfig)] = []
        var seen: Set<HostID> = []
        for host in hosts where seen.insert(host.id).inserted { unique.append(host) }
        let handle = try PresenterHandle.open(hosts: unique.map(\.config))
        try self.init(client: handle, hosts: unique)
    }

    /// Runs over any `PresenterClient` (a live `PresenterHandle` or an in-memory test double),
    /// with `hosts` numbered from `0` in order.
    public init(client: any PresenterClient, hosts: [(id: HostID, config: PresenterHostConfig)]) throws(RavineError) {
        var followed: [HostID: (number: UInt32, config: PresenterHostConfig)] = [:]
        var next: UInt32 = 0
        for host in hosts where followed[host.id] == nil {
            followed[host.id] = (next, host.config)
            next += 1
        }
        handle = client
        self.followed = followed
        try handle.watch(on: .main) { [weak self] versions in
            MainActor.assumeIsolated { self?.refresh(versions) }
        }
    }

    /// Runs over any `PresenterClient`, numbering `hosts` from `0` in order.
    public convenience init(client: any PresenterClient, hosts: [HostID] = [.local]) throws(RavineError) {
        try self.init(client: client, hosts: hosts.map { id in
            let config: PresenterHostConfig = switch id {
            case .local: .local(dataDirectory: "")
            case .remote(let name): .server(name: name, SSHEndpoint(sshTarget: name))
            }
            return (id, config)
        })
    }

    /// Follows the engine of this Mac at `dataDirectory`, and each of `servers`.
    public convenience init(dataDirectory: String, servers: [HostEntry]) throws(RavineError) {
        try self.init(hosts: [(.local, .local(dataDirectory: dataDirectory))] + servers.map { ($0.id, $0.presenterConfig) })
    }

    /// Follows one more, or reaches one followed by `config` from now on, on a new connection. Nothing is done for
    /// one reached so already. One that is shown and cannot be shown on the new connection is followed as before.
    public func follow(_ id: HostID, _ config: PresenterHostConfig) throws(RavineError) {
        try checkOpen()
        let before = followed[id]
        guard before?.config != config else { return }
        guard case .queued(let number) = try handle.act("follow_host", config.json) else { return }
        followed[id] = (UInt32(number), config)
        guard let before else { return }
        // What is shown of it is shown on.
        if before.number == shown {
            do throws(RavineError) { try show(view, on: id) } catch {
                followed[id] = before
                _ = try? handle.act(host: UInt32(number), "unfollow_host")
                throw error
            }
        }
        _ = try handle.act(host: before.number, "unfollow_host")
        forget(before.number)
    }

    /// Keeps nothing that was read of a host while it was not shown: its number is never given again.
    private func forget(_ number: UInt32) {
        statesElsewhere[number] = nil
        actionsElsewhere[number] = nil
    }

    /// Lets go of a host, and of all that was read of it. A window that showed it shows the first of the
    /// others, with no computer looked at, or nothing with none left. One that could not be let go of is followed still.
    public func unfollow(_ id: HostID) throws(RavineError) {
        try checkOpen()
        guard let before = followed[id] else { return }
        _ = try handle.act(host: before.number, "unfollow_host")
        followed[id] = nil
        forget(before.number)
        guard before.number == shown else { return }
        // The presenter keeps what it last read of a host it let go of.
        clearShown()
        try apply(PresenterView(host: followed.values.map(\.number).min() ?? 0, pollsFleet: view.pollsFleet))
    }

    private func checkOpen() throws(RavineError) {
        guard !isClosed else { throw .failed(.handleClosed, message: "the presenter is closed") }
    }

    public var hosts: [HostID] { followed.keys.sorted() }

    /// The host the window shows; nil when none is followed.
    public var shownHost: HostID? { followed.first { $0.value.number == shown }?.key }

    /// What the presenter says of `id`; nil for one it does not follow.
    public func host(_ id: HostID) -> PresenterHost? { followed[id].flatMap { said(of: $0.number) } }

    private func said(of number: UInt32) -> PresenterHost? { fleet.hosts.first { $0.index == number } }

    /// The computers of `id` as the presenter has them now, which may be shown only later.
    func computersNow(of id: HostID) -> [PresenterComputer] {
        guard let number = followed[id]?.number else { return [] }
        let now = (try? handle.fleet()) ?? fleet
        return now.hosts.first { $0.index == number }?.computers ?? []
    }

    /// The number of `id`, or of the host shown.
    private func number(_ id: HostID?) throws(RavineError) -> UInt32 {
        guard let id else { return shown }
        guard let number = followed[id]?.number else { throw .failed(.invalidArgument, message: "\(id.displayName) is not followed") }
        return number
    }

    /// The history of the state shown of a host: what an action asked for now was seen in.
    private func history(_ number: UInt32) -> String? {
        (number == shown ? projection?.history : nil) ?? said(of: number)?.history
    }

    // -----------------------------------------------------------------------------------------
    // What moved on
    // -----------------------------------------------------------------------------------------

    private func refresh(_ versions: PresenterVersions) {
        guard !isClosed else { return }
        let dirty = versions.dirty
        if dirty.contains(.fleet) { take(.fleet, \.fleet) { (h) throws(RavineError) in try h.fleet() } }
        if dirty.contains(.projection) {
            stateVersion &+= 1
            readState()
        }
        // The answer to one holds the other.
        if !dirty.isDisjoint(with: [.actions, .jobs]) {
            actionsVersion &+= 1
            readActions()
        }
        if dirty.contains(.record) {
            let content = versions.record &- viewsShown
            if content != recordContentVersion { recordContentVersion = content }
            moveOn(.record, \.recordVersion, versions.record)
        }
        if dirty.contains(.history) { moveOn(.history, \.historyVersion, versions.history) }
        if dirty.contains(.aux) { moveOn(.aux, \.auxVersion, versions.aux) }
        if dirty.contains(.jobs) { settleJobs(closed: false) }
    }

    /// Whoever read what `topic` is of reads it again.
    private func moveOn(_ topic: PresenterTopics, _ path: ReferenceWritableKeyPath<PresenterBridge, UInt64>, _ version: UInt64) {
        self[keyPath: path] = version
        readObserver?(topic)
    }

    private func readState() {
        guard shownHost != nil else { return }
        let host = shown
        take(.projection, \.projection) { (h) throws(RavineError) in try h.projection(host: host) }
    }

    private func readActions() {
        guard shownHost != nil else { return }
        let host = shown
        let before = activity
        take(.actions, \.activity) { (h) throws(RavineError) in try h.actions(host: host) }
        guard activity.underWay != before.underWay || activity.ended != before.ended else { return }
        actions = ActionStates(activity)
    }

    /// Polls `handle` for any pending dirty topics and applies them synchronously on the main actor.
    public func sync() {
        guard !isClosed, let versions = try? handle.pollVersions(), !versions.dirty.isEmpty else { return }
        refresh(versions)
    }

    /// The connection state of `host`, or of the host shown.
    public func connectionState(on host: HostID? = nil) -> ConnectionState {
        guard let host = host ?? shownHost, let said = self.host(host)?.connectionState else { return .disconnected(lastError: nil) }
        guard host == .local, let localStartError, case .disconnected(let error) = said, error == nil || error?.code == .engineUnreachable
        else { return said }
        return .disconnected(lastError: localStartError)
    }

    /// The state of `host`, whether it is shown or not; nil before the first.
    public func projection(of host: HostID) -> RavineProjection? {
        guard let number = followed[host]?.number else { return nil }
        guard number != shown else { return projection }
        let version = stateVersion, kept = statesElsewhere[number]
        if let kept, kept.version == version { return kept.state }
        // Where it cannot be read, what was read before stands.
        let state: RavineProjection?
        do throws(RavineError) { state = try handle.projection(host: number) } catch { state = kept?.state }
        statesElsewhere[number] = (version, state)
        return state
    }

    /// The actions of `host`, whether it is shown or not.
    public func actions(of host: HostID) -> ActionStates {
        guard let number = followed[host]?.number else { return ActionStates() }
        guard number != shown else { return actions }
        let version = actionsVersion, kept = actionsElsewhere[number]
        if let kept, kept.version == version { return kept.states }
        let states = (try? handle.actions(host: number)).map(ActionStates.init) ?? kept?.states ?? ActionStates()
        actionsElsewhere[number] = (version, states)
        return states
    }

    /// The connection state of the host shown.
    public var connectionState: ConnectionState { connectionState(on: nil) }

    /// Summary of the host shown; empty while none is followed or live.
    public var fleetSummary: FleetSummary { shownHost.flatMap { host($0)?.summary } ?? .empty }

    /// The name of `computer` on `host` (or the shown host), if currently known.
    public func computerName(_ id: UInt64, on host: HostID? = nil) -> String? {
        let resolved = host ?? shownHost
        if resolved == shownHost, let name = projection?.computer(id)?.name { return name }
        return resolved.flatMap { self.host($0)?.computers?.first(where: { $0.id == id })?.name }
    }

    /// Shows what `read` gives, when it is another: a view is drawn again for no less.
    private func take<Value: Equatable>(
        _ topic: PresenterTopics, _ path: ReferenceWritableKeyPath<PresenterBridge, Value>, _ read: (any PresenterClient) throws(RavineError) -> Value
    ) {
        do throws(RavineError) {
            let next = try read(handle)
            if self[keyPath: path] != next { self[keyPath: path] = next }
            readErrors[topic] = nil
        } catch {
            readErrors[topic] = error
        }
        sayReadError()
        readObserver?(topic)
    }

    private func sayReadError() {
        let first = readErrors[.fleet] ?? readErrors[.projection] ?? readErrors[.actions]
        if readError != first { readError = first }
    }

    /// Nothing is shown of any host.
    private func clearShown() {
        projection = nil
        actions = ActionStates()
        activity = .none
        readErrors[.projection] = nil
        readErrors[.actions] = nil
        sayReadError()
    }

    // -----------------------------------------------------------------------------------------
    // Showing
    // -----------------------------------------------------------------------------------------

    /// Says what the window shows from now on, of `host`, or of the one shown: all of it is read, and kept up to
    /// date while it is shown. Said again, the same is nothing new.
    public func show(_ next: PresenterView, on host: HostID? = nil) throws(RavineError) {
        try checkOpen()
        var next = next
        next.host = try number(host)
        next.pollsFleet = next.pollsFleet || !recordReaders.isEmpty
        if next != view { try apply(next) }
    }

    /// Has the records of every running computer read on while `reader` wants them, whatever is shown. They are
    /// read until no reader does.
    public func readRecords(_ isWanted: Bool, for reader: UUID) {
        if isWanted { recordReaders.insert(reader) } else { recordReaders.remove(reader) }
        var next = view
        next.pollsFleet = !recordReaders.isEmpty
        // A bridge that is closed reads nothing, and one that fails says so on the next view.
        if !isClosed, next != view { try? apply(next) }
    }

    private func apply(_ next: PresenterView) throws(RavineError) {
        try beforeShow?()
        try handle.show(next)
        viewsShown &+= 1
        // Its pages are the largest thing read: they go with the computer shown.
        if next.host != view.host || next.computer != view.computer { recordPages.forget() }
        view = next
        guard next.host != shown else { return }
        shown = next.host
        // Nothing of the host shown before is shown for this one, whose own may not have moved on.
        clearShown()
        readState()
        readActions()
    }

    /// Has so many more of the older lines of the record shown read.
    public func readOlder(lines: UInt32) throws(RavineError) {
        try checkOpen()
        _ = try handle.act(host: shown, "read_older", .members(["lines": .uint(UInt64(lines))]))
    }

    /// Has what is shown of `host` read again.
    public func readAgain(_ host: HostID? = nil) throws(RavineError) {
        try checkOpen()
        _ = try handle.act(host: number(host), "read_again")
    }

    /// Connects to `host` again now, without waiting for the next try.
    public func reconnect(_ host: HostID? = nil) throws(RavineError) {
        try checkOpen()
        _ = try handle.act(host: number(host), "reconnect")
    }

    /// Puts away a copy that ended.
    ///
    /// `history` is the one the computer was shown in: another numbers its computers alike.
    public func dismissImport(computer: UInt64, on host: HostID? = nil, history: String? = nil) throws(RavineError) {
        try checkOpen()
        let number = try number(host)
        if let current = self.history(number), let history, history != current {
            throw .failed(.historyChanged, message: "dismiss_import")
        }
        _ = try handle.act(host: number, history: history, "dismiss_import", .members(["computer": .uint(computer)]))
    }

    /// Retries an automatic integrity check of `computer`'s record (`nil` or `0` for the engine's own).
    /// Only for retrying a failed or unrun automatic check (`mac-app-design-v4`), never a manual button.
    ///
    /// It is held to `history`, or to that of the state shown.
    public func verifyRecord(computer: UInt64?, on host: HostID? = nil, history: String? = nil) throws(RavineError) {
        try checkOpen()
        let num = try number(host)
        guard let seen = history ?? self.history(num) else { throw .failed(.engineUnreachable, message: "verify_record") }
        try handle.verifyRecord(host: num, history: seen, computer: computer ?? 0)
    }

    /// Retries an automatic integrity check of the engine's own record.
    public func verifyEngineRecord(on host: HostID? = nil, history: String? = nil) throws(RavineError) {
        try verifyRecord(computer: nil, on: host, history: history)
    }

    /// The copies of the host shown, by computer.
    public var importsByComputer: [UInt64: ImportStatus] {
        Dictionary(activity.imports.compactMap { of in ImportStatus(of).map { (of.computer, $0) } }, uniquingKeysWith: { $1 })
    }

    // -----------------------------------------------------------------------------------------
    // Integrity, lineage & read wording
    // -----------------------------------------------------------------------------------------

    /// What the last check of the engine's own record found on `host` (or the shown host), if any.
    public func engineIntegrityFailure(on host: HostID? = nil) -> VerifyPin? {
        (host ?? shownHost).flatMap { self.host($0)?.check }.map(VerifyPin.init)
    }

    /// What the last check of `computer`'s record found on `host` (or the shown host), if any.
    public func verifyFailure(of computer: UInt64, on host: HostID? = nil) -> VerifyPin? {
        guard let resolved = host ?? shownHost else { return nil }
        if let check = self.host(resolved)?.computers?.first(where: { $0.id == computer })?.check {
            return VerifyPin(check)
        }
        if let meta = try? feedMeta(computer: computer, on: resolved), meta.isBad || meta.isUnchecked {
            return VerifyPin(
                seq: meta.badSeq,
                message: meta.isUnchecked
                    ? "Could not verify record"
                    : (meta.badSeq.map { "Failed at seq \($0)" } ?? "Record failed verification"),
                checkedLines: nil,
                couldNotCheck: meta.isUnchecked)
        }
        return nil
    }

    /// Fork ancestors of `computer`, nearest first, stepping through the host's projection.
    public func forkAncestors(of computer: UInt64, on host: HostID? = nil) -> [UInt64] {
        guard let p = (host ?? shownHost).flatMap({ projection(of: $0) }) else { return [] }
        var out: [UInt64] = []
        var seen: Set<UInt64> = [computer]
        var at = computer
        while let parent = p.computer(at)?.parentComputer, seen.insert(parent).inserted {
            out.append(parent)
            at = parent
        }
        return out
    }

    /// The nearest fork ancestor of `computer` (present or dropped) whose record has a confirmed
    /// integrity failure, if any.
    public func damagedAncestor(of computer: UInt64, on host: HostID? = nil) -> (computer: UInt64, pin: VerifyPin)? {
        guard let resolved = host ?? shownHost, let hostState = self.host(resolved) else { return nil }
        if let row = hostState.computers?.first(where: { $0.id == computer }), let above = row.damagedAbove, above != computer {
            if let ancestorRow = hostState.computers?.first(where: { $0.id == above }),
               let check = ancestorRow.check, !check.isUnchecked
            {
                return (above, VerifyPin(check))
            }
            if let meta = try? feedMeta(computer: above, on: resolved), meta.isBad {
                return (above, VerifyPin(
                    seq: meta.badSeq,
                    message: meta.badSeq.map { "Failed at seq \($0)" } ?? "Record failed verification",
                    checkedLines: nil, couldNotCheck: false))
            }
            return (above, VerifyPin(seq: nil, message: "Record failed verification", checkedLines: nil, couldNotCheck: false))
        }
        for ancestor in forkAncestors(of: computer, on: resolved) {
            if let check = hostState.computers?.first(where: { $0.id == ancestor })?.check, !check.isUnchecked {
                return (ancestor, VerifyPin(check))
            }
        }
        return nil
    }

    /// The secrets of `host` (or the shown host) whose value the engine no longer has, as on a new Mac.
    public func secretsWithoutValue(on host: HostID? = nil) -> [SecretRow] {
        guard let list = try? kept(.secrets, on: host).value else { return [] }
        let missing = Set(list.filter { $0.valueMissing == true }.map(\.id))
        guard !missing.isEmpty else { return [] }
        let secrets = (host ?? shownHost).flatMap { projection(of: $0) }?.secrets ?? []
        return secrets.filter { missing.contains($0.id) }
    }

    /// Why a read failed, for the person. The engine shows no text while it lacks the value of a secret, so
    /// each such secret is named with the way out.
    public func readText(_ error: RavineError, on host: HostID? = nil) -> String {
        let lost = secretsWithoutValue(on: host)
        guard error.code == .notAllowed, !lost.isEmpty else { return error.readMessage }
        return UserText.secretValueLost(lost.map(\.name))
    }

    /// What the person reads of `ended`: nil for `done`. A sign-in refused for its port names the port, while
    /// the state shown holds the link.
    public func text(of ended: ActionEnded, on host: HostID? = nil) -> String? {
        let code: RavineErrorCode? = switch ended.end {
        case .refused(let error): error.code
        case .failed(let code): code
        case .done, .unknown: nil
        }
        if ended.kind == .approveLink, code == .portBusy, case .link(let id) = ended.key {
            let links = (host ?? shownHost).flatMap { projection(of: $0) }?.links
            return UserText.signInPortBusy(links?.first { $0.id == id }?.callbackPort)
        }
        return ended.text
    }

    /// Why an action on `key` would send nothing on `host` (or the shown host) now.
    public func blocked(_ key: ActionKey, on host: HostID? = nil) -> NotStarted? {
        guard connectionState(on: host).isLive else { return .notConnected }
        guard let resolved = host ?? shownHost, projection(of: resolved) != nil else { return .notConnected }
        return actions(of: resolved)[key].map { .alreadyUnderWay($0.id) }
    }

    /// Whether computer `id` on `host` (or the shown host) is held by an in-flight action, operation, or
    /// transitional state.
    public func computerIsHeld(_ id: UInt64, on host: HostID? = nil) -> Bool {
        guard let host = host ?? shownHost else { return false }
        if actions(of: host)[.computer(id)] != nil { return true }
        guard let computer = projection(of: host)?.computer(id) else { return false }
        return computer.op != nil || computer.state.isTransitional
    }

    /// Whether what previewing `guestPort` of `computer` needs is opening or closing now.
    public func previewIsBusy(computer: UInt64, guestPort: UInt16) -> Bool {
        guard let projection else { return false }
        return PortPreview.isBusy(computer: computer, guestPort: guestPort, in: projection, actions: actions)
    }

    // -----------------------------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------------------------

    /// Asks for `action`, in the history of the state shown, or in `history`. The value of a secret it holds is
    /// zeros once this returns or throws, whatever came of it.
    public func act(_ action: UserAction, on host: HostID? = nil, history: String? = nil) throws(RavineError) -> Submission {
        defer { action.discard() }
        switch try ask("call", action.engineCall, host, history, secret: action.secretValue) {
        case .success(let id): return .started(ActionID(value: id))
        case .failure(let why): return .notStarted(why.why)
        }
    }

    /// Sends a revert from History, held to the history it was offered in.
    public func submitRevert(_ revert: HistoryRevertAction, on host: HostID? = nil) throws(RavineError) -> Submission {
        try act(revert.action, on: host, history: revert.history)
    }

    /// Asks for `steps`, each once the one before it is done. None adds a secret, whose value only an action
    /// alone hands over.
    public func act(inOrder steps: [UserAction], on host: HostID? = nil, history: String? = nil) throws(RavineError) -> SequenceSubmission {
        defer { for step in steps { step.discard() } }
        guard steps.allSatisfy({ $0.secretValue == nil }) else {
            throw .failed(.invalidArgument, message: "a step of a sequence adds no secret")
        }
        return try asked("sequence", .array(steps.map(\.engineCall)), host, history)
    }

    /// Attaches a secret: its hosts the computer may not reach are allowed first with `allow`, and read with
    /// `read`.
    public func attach(
        secret: UInt64, computer: UInt64, envVar: String, allow: Bool, read: Bool, on host: HostID? = nil, history: String? = nil
    ) throws(RavineError) -> SequenceSubmission {
        try asked("attach", .members([
            "secret": .uint(secret), "computer": .uint(computer), "env_var": .string(envVar), "allows_hosts": .bool(allow), "reads_hosts": .bool(read),
        ]), host, history)
    }

    /// Opens what previewing `guestPort` of `computer` takes.
    public func preview(computer: UInt64, guestPort: UInt16, on host: HostID? = nil, history: String? = nil) throws(RavineError) -> SequenceSubmission {
        try asked("preview", .members(["computer": .uint(computer), "guest_port": .uint(UInt64(guestPort))]), host, history)
    }

    private func asked(_ kind: String, _ data: JSONValue, _ host: HostID?, _ history: String?) throws(RavineError) -> SequenceSubmission {
        switch try ask(kind, data, host, history) {
        case .success(let id): .started(SequenceID(value: id))
        case .failure(let why): .notStarted(why.why)
        }
    }

    private struct Refused: Error { let why: NotStarted }

    /// Asks for `kind`, held to `history`, or to that of the state shown: the number it was given, or why nothing
    /// was sent. What the app has no word for is thrown.
    private func ask(
        _ kind: String, _ data: JSONValue, _ host: HostID?, _ history: String?, secret: SecretBytes? = nil
    ) throws(RavineError) -> Result<UInt64, Refused> {
        do throws(RavineError) {
            let number = try number(host)
            // With no state shown there is nothing the person can have seen, and nothing to hold the action to.
            guard let seen = history ?? self.history(number) else { return .failure(Refused(why: .notConnected)) }
            switch try handle.act(host: number, history: seen, kind, data, secret: secret) {
            case .queued(let number): return .success(number)
            case .underWay(let number): return .failure(Refused(why: .alreadyUnderWay(ActionID(value: number))))
            }
        } catch {
            switch error.code {
            case .engineUnreachable, .handleClosed: return .failure(Refused(why: .notConnected))
            case .historyChanged: return .failure(Refused(why: .otherHistory))
            default: throw error
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Jobs
    // -----------------------------------------------------------------------------------------

    /// What the open preview `port` asks for before it serves anyone. It goes to the caller alone: the memory it
    /// was read in is wiped, and nothing here keeps it.
    public func previewKey(port: UInt64, on host: HostID? = nil) async throws(RavineError) -> PreviewKey {
        try await job("preview_key", .members(["port": .uint(port)]), host, as: PreviewKey.self)
    }

    /// Exports a receipt as text, or to `destPath`.
    public func exportReceipt(
        _ receipt: ReceiptKey, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String? = nil, on host: HostID? = nil
    ) async throws(RavineError) -> ExportOutput {
        let target: JSONValue = switch receipt {
        case .receipt(let id): .of("by_id", .uint(id))
        case .between(let c, let from, let to): .of("between", .members(["computer": .uint(c), "from": .uint(from), "to": .uint(to)]))
        }
        return try await job("export_receipt", .members([
            "target": target, "format": .string(format.rawValue), "include_record": .bool(includeRecord), "include_diffs": .bool(includeDiffs),
            "dest_path": destPath.map(JSONValue.string),
        ]), host, as: ExportOutput.self)
    }

    /// Imports an extension: a manifest refused is an answer.
    public func importExtension(manifest: Data, on host: HostID? = nil) async throws(RavineError) -> ExtensionImportResult {
        guard let text = String(data: manifest, encoding: .utf8) else { throw .failed(.invalidInput, message: "the manifest is not UTF-8") }
        return try await job("import_extension", .members(["manifest": .string(text)]), host, as: ExtensionImportResult.self)
    }

    /// Asks an engine to stop.
    public func stopEngine(force: Bool, appManagedOnly: Bool, on host: HostID? = nil) async throws(RavineError) {
        let answer = try await answer(
            "stop_engine", .members(["force": .bool(force), "app_managed_only": .bool(appManagedOnly)]), host, as: PresenterNoAnswer.self)
        if let error = answer.error { throw error }
    }

    /// Has the function `op` of `ravine_client.h` done off the main actor, with its arguments by their names there:
    /// this Mac's own files, its settings and its servers. `activity.jobs` says how far one is.
    public func local<Answer: Decodable & Sendable>(
        _ op: String, _ args: [String: JSONValue], as type: Answer.Type
    ) async throws(RavineError) -> Answer {
        try await job("local", .members(["op": .string(op), "args": .object(args)]), nil, as: type)
    }

    private func job<Answer: Decodable & Sendable>(
        _ kind: String, _ data: JSONValue, _ host: HostID?, as type: Answer.Type
    ) async throws(RavineError) -> Answer {
        let answer = try await answer(kind, data, host, as: type)
        // One that failed may have answered all the same, as an import refused does.
        if let result = answer.result { return result }
        throw answer.error ?? .decodingFailed("\(kind) answered nothing")
    }

    private func answer<Answer: Decodable & Sendable>(
        _ kind: String, _ data: JSONValue, _ host: HostID?, as type: Answer.Type
    ) async throws(RavineError) -> PresenterJobAnswer<Answer> {
        // Nobody is told of a job once `close` told whoever waited.
        try checkOpen()
        let of = try number(host)
        let seen = history(of)
        // Only a job of this Mac is of no engine, and so of no history.
        guard kind == "local" || seen != nil else { throw .failed(.engineUnreachable, message: kind) }
        guard case .queued(let number) = try handle.act(host: of, history: seen, kind, data) else {
            throw .failed(.operationUnderWay, message: kind)
        }
        let settled: Result<PresenterJobAnswer<Answer>, RavineError> = await withCheckedContinuation { continuation in
            // It ends after this turn at the soonest for whoever listens: the wake that says so is not handled before.
            waiting[number] = { [handle] closed in
                if closed {
                    continuation.resume(returning: .failure(.failed(.handleClosed, message: "the presenter is closed")))
                    return true
                }
                let read = Result { () throws(RavineError) in try handle.jobResult(number, as: type) }
                if case .success(let answer) = read, answer.job.state != .ended { return false }
                continuation.resume(returning: read)
                return true
            }
        }
        return try settled.get()
    }

    private func settleJobs(closed: Bool) {
        for (id, isOver) in waiting where isOver(closed) { waiting[id] = nil }
    }

    // -----------------------------------------------------------------------------------------
    // Reading what is listed
    // -----------------------------------------------------------------------------------------

    public func recordRows(_ window: PresenterRecordWindow, on host: HostID? = nil) throws(RavineError) -> PresenterRecordPage {
        _ = recordVersion
        return try handle.recordRows(host: number(host), window)
    }

    /// The page `recordRows` gives, read again only when what it holds changed.
    public func recordPage(_ window: PresenterRecordWindow, on host: HostID? = nil) throws(RavineError) -> RecordPageRead {
        let version = recordContentVersion, number = try number(host)
        return try recordPages.page(.init(host: number, history: history(number), window: window), at: version) { (w) throws(RavineError) in
            try handle.recordRows(host: number, w)
        } logs: { computers in
            computers.map { (try? handle.feedMeta(host: number, computer: $0).logVersion) ?? 0 }
        }
    }

    /// One line, and what the matcher says of it.
    public func recordLine(computer: UInt64, seq: UInt64, sub: UInt64 = 0, on host: HostID? = nil) throws(RavineError) -> PresenterInspectedLine {
        _ = recordVersion
        return try handle.recordLine(host: number(host), computer: computer, seq: seq, sub: sub)
    }

    /// What the lines held say of `computer`'s files since its disk was last at a checkpoint.
    public func sinceCheckpoint(computer: UInt64, on host: HostID? = nil) throws(RavineError) -> PresenterSinceCheckpoint {
        _ = recordVersion
        return try handle.sinceCheckpoint(host: number(host), computer: computer)
    }

    /// When the last gaps of `computer`'s record were (nanoseconds since 1970, newest 4096 at most).
    public func grainGaps(computer: UInt64, on host: HostID? = nil) throws(RavineError) -> PresenterGrainGaps {
        _ = recordVersion
        return try handle.grainGaps(host: number(host), computer: computer)
    }

    public func historyRows(
        first: UInt32 = 0, count: UInt32, computers: Set<UInt64> = [], categories: Set<HistoryCategory> = [], search: String = "",
        on host: HostID? = nil
    ) throws(RavineError) -> PresenterHistoryPage {
        _ = historyVersion
        return try handle.historyRows(
            host: number(host), first: first, count: count, computers: computers.sorted(), categories: categories.map(\.rawValue).sorted(),
            search: search)
    }

    /// What the engine answered last to `of`, which is read while the window shows it.
    public func kept<Value: Equatable>(_ of: PresenterKeptAsk<Value>, on host: HostID? = nil) throws(RavineError) -> LoadState<Value> {
        _ = auxVersion
        return LoadState(try handle.kept(host: number(host), of))
    }

    public func diff(_ key: DiffKey, on host: HostID? = nil) throws(RavineError) -> LoadState<CheckpointDiff> {
        _ = auxVersion
        return LoadState(try handle.diff(host: number(host), computer: key.computer, from: key.from, to: key.to))
    }

    public func network(computer: UInt64, on host: HostID? = nil) throws(RavineError) -> LoadState<HostLists> {
        _ = auxVersion
        return LoadState(try handle.network(host: number(host), computer: computer))
    }

    public func traffic(on host: HostID? = nil) throws(RavineError) -> LoadState<PanelList> {
        _ = auxVersion
        return LoadState(try handle.traffic(host: number(host)))
    }

    // -----------------------------------------------------------------------------------------
    // Drawing
    // -----------------------------------------------------------------------------------------

    /// A bench of `columnCount` columns from `t0` to `t1`: of the whole record, or of the receipt `scope`.
    public func grainProject(
        computer: UInt64, scope: PresenterView.Scope? = nil, columnCount: Int, t0: Int64, t1: Int64, keepsLater: Bool = false,
        on host: HostID? = nil
    ) throws(RavineError) -> GrainProjection {
        _ = recordVersion
        return GrainProjection(try handle.grainProject(
            request: PresenterGrainRequest(
                host: number(host), computer: computer, fromNs: t0, toNs: t1, fromCheckpoint: scope?.from ?? 0, toCheckpoint: scope?.to ?? 0,
                keepsLater: keepsLater),
            capacity: columnCount))
    }

    /// What the aperture of a computer shows at `nowNs`.
    public func stratumCounts(computer: UInt64, nowNs: Int64, on host: HostID? = nil) throws(RavineError) -> StratumProfile {
        _ = recordVersion
        let (counts, particles) = try handle.stratumCounts(host: number(host), computer: computer, nowNs: nowNs)
        return StratumProfile(counts, particles)
    }

    /// What the aperture shows of a receipt.
    public func receiptAperture(computer: UInt64, scope: PresenterView.Scope, on host: HostID? = nil) throws(RavineError) -> ReceiptApertureSlots {
        _ = recordVersion
        let (counts, slots) = try handle.receiptAperture(host: number(host), computer: computer, from: scope.from ?? 0, to: scope.to)
        return ReceiptApertureSlots(counts, slots)
    }

    /// What is held of a computer's record.
    public func feedMeta(computer: UInt64, on host: HostID? = nil) throws(RavineError) -> PresenterFeedMeta {
        _ = recordVersion
        return try handle.feedMeta(host: number(host), computer: computer)
    }

    // -----------------------------------------------------------------------------------------
    // Closing
    // -----------------------------------------------------------------------------------------

    /// Follows nothing any more. Every call asked for is answered first, for at most `timeoutMs`, and with another
    /// mode than `detach` the engine of this Mac is stopped within it too: a failure says why it was not. The
    /// presenter is closed whatever it says, and a second close waits for the first and ends as it did.
    public func close(quitMode: PresenterQuitMode = .detach, timeoutMs: UInt32 = 1_000) async throws(RavineError) {
        isClosed = true
        // The presenter takes nothing more before this first waits: a job queued after `settleJobs` would be waited for
        // for ever.
        handle.beginClose(quitMode: quitMode, timeoutMs: timeoutMs)
        settleJobs(closed: true)
        try await handle.close(quitMode: quitMode, timeoutMs: timeoutMs)
    }

    /// The failure `code` names; nil for none.
    nonisolated static func failure(_ code: Int32) -> RavineError? {
        guard code != 0 else { return nil }
        let of = RavineErrorCode(rawCode: code)
        return .failed(of, message: of.engineName ?? "code \(code)")
    }
}
