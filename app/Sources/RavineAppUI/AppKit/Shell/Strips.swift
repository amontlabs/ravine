import AppKit
import RavineAppCore
import RavineClient

// The strips between the top bar and the stage. Each takes no room while it has nothing to say.

// MARK: - Health

/// What is wrong with the engine, with the record or with the computer on screen, and what can be done.
struct HealthRow: Hashable, Identifiable {
    enum Tone: Hashable { case neutral, attention, bad }
    /// One that names a computer names the history it was shown in too: another numbers its computers alike.
    enum Act: Hashable {
        case working, reconnect, checkEngineRecord, checkRecord(UInt64)
        case show(line: UInt64, of: UInt64, history: String?)
        case resume(UInt64, history: String?)
    }

    var tone: Tone = .neutral
    var lead = ""
    var rest = ""
    var act: Act?
    var actTitle = ""
    var id: Self { self }

    /// Every row there is a reason for now, the connection first.
    @MainActor static func rows(_ model: ShellModel) -> [HealthRow] {
        let store = model.store
        guard let history = store.projection?.history else { return [] }
        var rows: [HealthRow] = []
        let unknown = store.actions.underWay.filter(\.isUnknown)
        let unknownSaysIt = store.connectionState == .resyncing(reason: .outcomeUnknown) && !unknown.isEmpty
        if !store.connectionState.isConnected {
            rows.append(HealthRow(
                lead: "Not connected to Ravine's engine.", rest: "Actions are off until it answers. Trying again.",
                act: .reconnect, actTitle: "Reconnect now"))
        } else if !store.connectionState.isLive, !unknownSaysIt {
            rows.append(HealthRow(rest: store.connectionState.userMessage, act: .working))
        } else if store.fleetSummary.recorderState == .stopped {
            let last = store.engineStatus.value.map { " Last line written: event \(WorkbenchFormat.number($0.recorderAckedSeq))." }
            rows.append(HealthRow(
                tone: .bad, lead: "The recorder stopped.", rest: "What computers do now is not recorded.\(last ?? "")"))
        }
        if let first = unknown.first {
            rows.append(HealthRow(
                lead: "Outcome unknown:", rest: HealthStrip.unknownSummary(first, more: unknown.count - 1, store: store)))
        }

        /// Damage found in a record: a way to the damaged line of `computer` when it is known, else a way to
        /// look again.
        func damage(_ says: (lead: String, why: String?), _ pin: VerifyPin, of computer: UInt64? = nil, checking: Bool, check: Act) {
            var row = HealthRow(tone: pin.couldNotCheck ? .attention : .bad, lead: says.lead, rest: says.why ?? "")
            if let seq = pin.seq {
                row.act = computer.map { .show(line: seq, of: $0, history: history) }
                row.actTitle = "Show"
            } else {
                row.act = checking ? .working : check
                row.actTitle = pin.couldNotCheck ? "Try again" : "Recheck"
            }
            rows.append(row)
        }
        func isChecking(_ id: UInt64) -> Bool { store.recordVerifyByComputer[id]?.isLoading == true }
        if let pin = store.engineIntegrityFailure {
            damage(HealthStrip.engineVerifyText(pin), pin, checking: store.engineRecordVerify.isLoading, check: .checkEngineRecord)
        }
        guard let id = store.activeComputerId else { return rows }
        if let pin = store.feed(id).verifyFailure {
            damage(HealthStrip.verifyText(pin), pin, of: id, checking: isChecking(id), check: .checkRecord(id))
        }
        if let (ancestor, pin) = store.damagedAncestor(of: id) {
            let name = store.computerName(ancestor) ?? "computer #\(ancestor)"
            damage(
                HealthStrip.ancestorVerifyText(name: name, pin: pin), pin, of: store.projection?.computer(ancestor)?.id,
                checking: isChecking(ancestor), check: .checkRecord(ancestor))
        }
        if let computer = store.projection?.computer(id), computer.state == .paused, let cause = computer.pauseCause {
            rows.append(HealthRow(
                tone: .attention, rest: UserText.paused(computer.name, for: cause, on: model.host),
                act: store.computerIsHeld(id) ? .working : .resume(id, history: history), actTitle: UserAction.Kind.resume.title))
        }
        return rows
    }

    @MainActor func perform(_ model: ShellModel) {
        let store = model.store
        switch act {
        case .reconnect: store.reconnectNow()
        case .checkEngineRecord: Task { await store.verifyEngineRecord() }
        case .checkRecord(let id): Task { await store.verifyRecord(computer: id) }
        case .show(let line, let id, let history):
            guard store.projection?.history == history else { return }
            if store.activeComputerId != id { store.openComputer(id) }
            model.shell.requestRecordNavigation(computer: id, action: .jump(line))
            store.selectLens(.record, computer: id)
        case .resume(let id, let history): store.submit(.resume(computer: id), history: history)
        case .working, nil: break
        }
    }
}

/// The rows of `HealthRow`. Damage to a record keeps its carmine row for as long as it is known.
final class HealthStrip: ModelPane {
    private let list = Stack.column(spacing: 0)

    init(_ model: ShellModel) {
        super.init(model)
        pin(list)
    }

    override func update() {
        let rows = HealthRow.rows(model)
        setShown(!rows.isEmpty)
        list.sync(rows, make: { [model] in Self.view($0, model) }, update: { _, _ in })
    }

    private static func view(_ row: HealthRow, _ model: ShellModel) -> NSView {
        let (fill, ink): (Paint, Paint) = switch row.tone {
        case .neutral: (.e2, .ink2)
        case .attention: (.amberWash, .amber)
        case .bad: (.carmineWash, .carmine)
        }
        let words = NSMutableAttributedString()
        for (text, weight) in [(row.lead, NSFont.Weight.semibold), (row.rest, .regular)] where !text.isEmpty {
            words.append(NSAttributedString(string: (words.length == 0 ? "" : " ") + text, attributes: [
                .font: Plex.sans(12.5, weight), .foregroundColor: Paint.ink.color,
            ]))
        }
        let said = OpticalLabel()
        said.attributedStringValue = words
        said.toolTip = words.string
        let isWorking = row.act == .working
        let act = row.act == nil || isWorking ? [] : [OpticalButton(row.actTitle, compact: true) { row.perform(model) }]
        let pane = Pane(background: fill)
        pane.pin(Stack.bar([isWorking ? Spinner(size: 11) : Dot(ink), said], act, spacing: 10), insets: NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 10))
        pane.fix(height: 28)
        pane.edgeBar(ink)
        pane.edgeLine(.bottom)
        return pane
    }
}

// MARK: - Confirmation

/// Asks before a computer is stopped, dropped or restored. It goes on its own once the computer can no
/// longer take the answer.
final class ConfirmStrip: ModelPane {
    private let question = OpticalLabel("", weight: .semibold).holding(.defaultHigh), consequence = OpticalLabel("", .ink2)
    private let keys = OpticalLabel("⌘↩", .invInk, face: .mono, size: 10.5, weight: .medium)
    private let cancel = OpticalButton("Cancel"), confirm: OpticalButton
    private lazy var edge = edgeBar(.ink2)

    init(_ model: ShellModel) {
        confirm = OpticalButton("Stop", style: .primary, after: [keys])
        super.init(model, background: .e2)
        pin(Stack.bar([question, consequence], [cancel, confirm], spacing: 10), insets: NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 10))
        fix(height: 40)
        edgeLine(.bottom)
        cancel.onPress = { model.shell.cancelConfirmation() }
        _ = edge
    }

    private var pending: DestructiveConfirmation? {
        model.shell.pendingConfirmation.flatMap { $0.holds(in: model.store) ? $0 : nil }
    }

    override func update() {
        let now = pending
        setShown(now != nil)
        guard let now else { return }
        let name = model.store.computerName(now.computer) ?? "computer #\(now.computer)", isDrop = now.kind == .drop
        let isRestore = now.kind == .restoreCheckpoint, verb = isRestore ? "Restore" : now.kind.title
        question.text = now.checkpoint.map { "Restore \(name) to #\($0)?" } ?? "\(verb) \(name)?"
        consequence.text = (now.kind.consequence ?? "") + (isRestore ? " Takes a before-restore checkpoint first." : "")
        background = isDrop ? .carmineWash : .e2
        edge.background = isDrop ? .carmine : .ink2
        confirm.title = verb
        confirm.style = isDrop ? .carmine : .primary
        keys.paint = isDrop ? .onDanger : .invInk
        // A press answers the question it was drawn for.
        confirm.onPress = { [model] in if model.shell.pendingConfirmation == now { Self.confirm(model) } }
    }

    /// Sends what is asked, if it can still be done. Whether something was asked.
    @discardableResult
    static func confirm(_ model: ShellModel) -> Bool {
        guard let asked = model.shell.pendingConfirmation, asked.holds(in: model.store) else { return false }
        model.shell.cancelConfirmation()
        asked.send(in: model.store)
        return true
    }

    override func follow() -> [Task<Void, Never>] {
        [followValue { [weak self] in self?.pending == nil } _: { [model] _, isGone in
            if isGone, model.shell.pendingConfirmation != nil { model.shell.cancelConfirmation() }
        }]
    }
}

// MARK: - What waits for the owner

/// The sign-in links, then the requests held for an answer, of the computer on screen or of every one on
/// Overview. A program makes held requests come and go as fast as it likes: above a link they would move
/// it each time. Three show until the owner asks for all, in a third of the window at most.
final class WaitingStrip: ModelPane {
    /// One row of the strip: a line of a computer's ask, or a sign-in link.
    enum WaitingItem: Hashable, Identifiable {
        case held(AskLineRow)
        case link(LinkRow)

        var id: String {
            switch self {
            case .held(let row): "ask:\(row.computer):\(row.line)"
            case .link(let row): "link:\(row.id)"
            }
        }
    }

    private static let few = 3

    private let list = Stack.column(spacing: 0)
    private lazy var scroll = OpticalScroll(list, cap: 120)
    private let more = RowButton()
    private let moreMark = Glyph("chevron.down", size: 10), moreWords = OpticalLabel("", size: 12.5, weight: .medium)
    private var showsAll = false { didSet { needsUpdateConstraints = true } }

    /// Two servers number their computers and links alike.
    private struct Waiting: Identifiable {
        let host: HostID, item: WaitingStrip.WaitingItem
        var id: String { "\(host) \(item.id)" }
    }

    init(_ model: ShellModel) {
        super.init(model, background: .e1)
        more.pin(Stack.bar([moreMark, moreWords], spacing: 6), x: 9)
        pin(Stack.column([scroll, more], spacing: 0))
        more.onPress = { [weak self] in self?.showsAll.toggle() }
    }

    /// The most the strip takes of a window `height` high.
    var windowHeight: CGFloat = 0 { didSet { scroll.cap = max((windowHeight / 3).rounded(), 120) } }

    private var items: [WaitingStrip.WaitingItem] {
        let store = model.store
        guard let state = store.projection, !state.computers.isEmpty else { return [] }
        let isShown = { (id: UInt64) in store.activeComputerId.map { $0 == id } ?? true }
        return state.links.filter { isShown($0.computer) }.map { .link($0) } + state.askLines.filter { isShown($0.computer) }.map { .held($0) }
    }

    override func update() {
        let items = items, isLong = items.count > Self.few, isWhole = showsAll && isLong
        setShown(!items.isEmpty)
        list.sync((isWhole ? items : Array(items.prefix(Self.few))).map { Waiting(host: model.host, item: $0) }, make: { [model] waiting in
            if case .link = waiting.item { LinkWaitingRow(model) } else { HeldWaitingRow(model) }
        }, update: { (row: WaitingRow, waiting) in row.item = waiting.item })
        more.setShown(isLong)
        moreWords.text = isWhole ? "Show fewer" : "\(items.count - Self.few) more waiting"
        moreMark.symbol = isWhole ? "chevron.up" : "chevron.down"
        more.setAccessibilityLabel(moreWords.text)
    }

    /// The next requests that wait start as three again.
    override func follow() -> [Task<Void, Never>] {
        [followValue { [weak self] in self?.items.isEmpty != false } _: { [weak self] _, isEmpty in if isEmpty { self?.showsAll = false } }]
    }
}

/// What the two kinds of row share: the name of the computer, what it asks, why the last answer was not
/// taken, and the answers, or the one under way in their place.
private class WaitingRow: ModelPane {
    var item: WaitingStrip.WaitingItem? { didSet { if item != oldValue { needsUpdateConstraints = true } } }

    let name = OpticalLabel("", weight: .semibold)
    let host = OpticalLabel("", size: 13.5, weight: .semibold, cut: .byTruncatingMiddle).holding(.defaultHigh)
    let asks = OpticalLabel("", .ink2, face: .mono, size: 12)
    let tags = Stack.row(spacing: 6)
    let problem = OpticalLabel("", .carmine, size: 11.5, lines: 2)
    let said = Stack.column(spacing: 1)
    let clock = OpticalLabel("", .ink3, face: .mono, size: 11.5).holding()
    let answers = Stack.row(spacing: 6)
    private let working = OpticalLabel("", .ink2, size: 12.5, weight: .medium)
    private lazy var progress = Stack.row([Spinner(size: 11), working])

    override init(_ model: ShellModel, background: Paint? = .e1) {
        super.init(model, background: background)
        name.fix(width: 104)
        said.addArrangedSubview(Stack.bar([host, asks, tags]))
        // The answers and the time keep their width: what is asked takes the rest.
        clock.setContentHuggingPriority(.required, for: .horizontal)
        said.setHuggingPriority(.init(1), for: .horizontal)
        clock.isHidden = true
        pin(Stack.filled([name, said, clock, StandingControls([progress, answers])], spacing: 12), insets: NSEdgeInsets(top: 7, left: 14, bottom: 7, right: 10))
        edgeBar(.amber)
        edgeLine(.bottom)
        setGroup(nil)
    }

    func show(problem why: String?, underWay: String?) {
        problem.say(why)
        working.say(underWay)
        progress.isHidden = underWay == nil
        answers.setShown(underWay == nil)
    }
}

/// A request a computer held for an answer: its host, what was held, what holds it, and the answers.
private final class HeldWaitingRow: WaitingRow {
    private let status = OpticalLabel("", .ink3, size: 11.5, lines: 2)

    private struct Tag: Identifiable {
        let id: String
        var isRule = false
    }
    private struct Offer: Identifiable {
        let id: String, title: String, why: String, isEnabled: Bool, press: @MainActor () -> Void
    }

    init(_ model: ShellModel) {
        super.init(model)
        for label in [status, problem] { said.addArrangedSubview(label) }
    }

    override func update() {
        guard case .held(let row) = item else { return }
        let store = model.store, computer = store.projection?.computer(row.computer), live = store.connectionState.isLive
        // A call to a service on this Mac names its port and the label you gave it, and no host.
        let service = computer?.services.first { $0.port == row.service }.map { " (\($0.name))" } ?? ""
        let to = row.isServiceCall ? "127.0.0.1:\(row.service)\(service)" : row.destination
        name.text = computer?.name ?? "Computer #\(row.computer)"
        host.text = to
        asks.text = row.isConnection ? "\(DesignCopy.Asks.connection) :\(row.port)" : "\(row.method) \(row.path)"
        let shown = [
            row.copies > 1 ? Tag(id: "×\(row.copies)") : nil, row.tool.isEmpty ? nil : Tag(id: row.tool),
            row.rule.isEmpty ? nil : Tag(id: "\(DesignCopy.Asks.rule) \(row.rule)", isRule: true),
        ].compactMap { $0 }
        tags.sync(shown, make: { tag -> NSView in
            guard tag.isRule else { return OpticalBadge(tag.id, .attention) }
            let rule = OpticalLabel(tag.id, .ink3, face: .mono, size: 11.5)
            rule.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
            return rule
        }, update: { _, _ in })
        let kinds = [
            row.copies > 1 ? "\(row.copies) copies of the same request" : nil,
            row.tool.isEmpty ? nil : "\(DesignCopy.Asks.tool) \(row.tool)", row.rule.isEmpty ? nil : DesignCopy.Asks.ruleWhy,
        ].compactMap { $0 }.joined(separator: ". ")
        tags.toolTip = kinds
        tags.setGroup(nil, label: kinds)
        status.text = switch row.status {
        case .held: DesignCopy.Asks.held
        case .notAnswered: DesignCopy.Asks.notAnswered
        case .answered: DesignCopy.Asks.answered
        }
        let once = row.isServiceCall ? DesignCopy.Asks.serviceOnceOnly : DesignCopy.Asks.hostOnceOnly
        toolTip = AskAnswers.whole(row, from: to) + (row.isAnsweredOnce ? "\n\(once)" : "")
        setAccessibilityLabel("\(DesignCopy.Asks.title): \(to) from \(name.text)")

        let history = store.projection?.history
        // An answer is given on the ask as it is drawn, and refused once the ask moved on.
        let revision = computer?.askRevision ?? row.revision
        var offers: [Offer] = []
        if row.mayBeSetAside {
            offers.append(Offer(id: "dismiss", title: DesignCopy.Asks.dismiss, why: DesignCopy.Asks.dismissWhy, isEnabled: live) {
                store.submit(.dismissAsk(computer: row.computer, fingerprint: row.fingerprint, line: row.line), history: history)
            })
        }
        offers += AskAnswers.offered(for: row).map { action, why in
            Offer(id: action.rawValue, title: action.title, why: why, isEnabled: live && row.awaitsAnswer) {
                store.submit(
                    .answerAsk(computer: row.computer, fingerprint: row.fingerprint, line: row.line, action: action, revision: revision),
                    history: history)
            }
        }
        answers.sync(offers, make: { OpticalButton($0.title, id: "ask.\(row.line).\($0.id)") }, update: { button, offer in
            button.toolTip = offer.why
            button.isEnabled = offer.isEnabled
            button.onPress = offer.press
        })
        let key = ActionKey.askLine(computer: row.computer, line: row.line)
        show(problem: store.lastProblem(key), underWay: store.actions[key]?.kind.progressText)
    }
}

/// A link a program asks to open, whole to read before it is opened: its host only when it names one
/// plainly, and its query decoded.
private final class LinkWaitingRow: WaitingRow {
    private static let tall: CGFloat = 120

    private let query = OpticalLabel("", .ink2, face: .mono, size: 11.5, lines: 2).selectable()
    private let url = OpticalLabel("", .ink2, face: .mono, size: 11.5).selectable()
    private let hidesHost = OpticalBadge(DesignCopy.EpistemicBadge.noPlainHost, .attention, tip: "Link hides its host")
    private lazy var queryScroll = OpticalScroll(query, cap: Self.tall)
    private let expand = OpticalButton(symbol: "chevron.right", style: .subtle, compact: true)
    private let remote = OpticalLabel("", .ink2, size: 11.5, lines: 0)
    private let deny = OpticalButton("Deny"), open = OpticalButton("Open in browser", symbol: "arrow.up.right.square", style: .primary)
    private var isWhole = false { didSet { needsUpdateConstraints = true } }
    private var askedAt: String?
    /// The two clocks when the row was made: the Mac may sleep after.
    private let seen = (wall: GrainBenchClock.nowNs(), awake: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))

    init(_ model: ShellModel) {
        super.init(model)
        tags.addArrangedSubview(hidesHost)
        let link = Stack.filled([OpticalScroll(url, cap: Self.tall), expand], spacing: 4)
        link.alignment = .top
        for view in [queryScroll, link, remote, problem] { said.addArrangedSubview(view) }
        for button in [deny, open] { answers.addArrangedSubview(button) }
        expand.onPress = { [weak self] in self?.isWhole.toggle() }
    }

    override func update() {
        guard case .link(let link) = item else { return }
        let store = model.store, plain = LinkHost.plain(of: link.url), summary = LinkHost.querySummary(of: link.url)
        let whole = isWhole || plain == nil
        name.text = store.projection?.computer(link.computer)?.name ?? "Computer #\(link.computer)"
        host.say(plain)
        let numbers = [link.callbackPort.map { "callback :\($0)" }, summary.map { "query · \($0.byteLength) B" }].compactMap { $0 }
        asks.say(numbers.isEmpty ? nil : numbers.joined(separator: "  "))
        tags.isHidden = plain != nil
        queryScroll.isHidden = summary?.decoded.isEmpty != false
        query.maximumNumberOfLines = whole ? 0 : 2
        query.text = summary?.decoded ?? ""
        url.maximumNumberOfLines = whole ? 0 : 1
        url.lineBreakMode = whole ? .byCharWrapping : .byTruncatingTail
        url.text = link.url
        expand.setShown(plain != nil)
        expand.glyph?.symbol = isWhole ? "chevron.down" : "chevron.right"
        expand.tip = isWhole ? "Hide the full link" : "Show the full link"
        expand.setAccessibilityLabel(expand.tip)
        // The engine opens a link on its own machine, which for a server is not this Mac.
        remote.say(model.host.isRemote ? "Ravine cannot open a link from \(model.host.displayName) on this Mac yet." : nil)
        clock.say((window?.frame.width ?? 0) < DesignTokens.Layout.narrowBreakpoint ? nil : asked(link))
        setAccessibilityLabel("Link from \(name.text)")

        let answer = LinkAnswer(store: store, link: link.id), history = store.projection?.history
        deny.onPress = { store.submit(.denyLink(link: link.id), history: history) }
        open.onPress = { store.submit(.approveLink(link: link.id), history: history) }
        open.tip = plain == nil ? "Read the whole link first" : "Open in browser"
        for button in [deny, open] { button.isEnabled = !answer.isDisabled(live: store.connectionState.isLive) }
        open.setShown(!model.host.isRemote)
        show(problem: answer.problem, underWay: answer.underWay?.progressText)
    }

    /// The time goes where the window is too narrow for it.
    override func setFrameSize(_ size: NSSize) {
        if size.width != frame.width { needsUpdateConstraints = true }
        super.setFrameSize(size)
    }

    /// When it was asked, by the line of the record that says so once it is read, and until then by
    /// this Mac's clock when the link is of this Mac.
    private func asked(_ link: LinkRow) -> String? {
        if let askedAt { return askedAt }
        for line in model.store.feed(link.computer).log.lines.reversed() where line.kind == .event(.linkRequested) {
            if case .linkRequested(let row) = try? line.engineEvent(), row.id == link.id {
                askedAt = "asked \(WorkbenchFormat.clock(ns: line.timeNs))"
                return askedAt
            }
        }
        guard model.host == .local, link.requestedAwakeNs > 0, link.requestedAwakeNs <= seen.awake else { return nil }
        return "asked \(WorkbenchFormat.clock(ns: seen.wall - Int64(clamping: seen.awake) + Int64(clamping: link.requestedAwakeNs)))"
    }
}

// MARK: - Its words

extension HealthStrip {
    static func unknownSummary(_ action: ActionUnderWay, more: Int, store: RavineStore) -> String {
        var what = action.kind.title
        if let subject = action.key.subject { what += " \(subject)" }
        if let computer = action.key.computer {
            what += " on \(store.computerName(computer) ?? "computer #\(computer)")"
        }
        let rest = more > 0 ? " and \(more) more" : ""
        return "\(what)\(rest). It shows here once the engine's state says how it ended."
    }

    /// What the strip says when integrity fails: the damaged line, or why the record could not be read.
    static func verifyText(_ pin: VerifyPin) -> (lead: String, why: String?) {
        if pin.couldNotCheck { return ("Could not check the record.", pin.message) }
        guard let seq = pin.seq else { return ("Record damaged.", pin.message) }
        return ("Record damaged at line \(WorkbenchFormat.number(seq))", nil)
    }

    static func engineVerifyText(_ pin: VerifyPin) -> (lead: String, why: String?) {
        if pin.couldNotCheck { return ("Could not check the engine record.", pin.message) }
        guard let seq = pin.seq else { return ("Engine record damaged.", pin.message) }
        return ("Engine record damaged at line \(WorkbenchFormat.number(seq))", nil)
    }

    static func ancestorVerifyText(name: String, pin: VerifyPin) -> (lead: String, why: String?) {
        guard let seq = pin.seq else {
            return ("The record of \(name), which this was forked from, is damaged.", pin.message)
        }
        return ("The record of \(name), which this was forked from, is damaged at line \(WorkbenchFormat.number(seq))", nil)
    }
}
