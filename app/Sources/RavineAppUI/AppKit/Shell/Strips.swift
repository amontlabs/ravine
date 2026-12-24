import AppKit
import RavineAppCore
import RavineClient

// The strips between the top bar and the stage. Each takes no room while it has nothing to say.

/// Draws the line under a strip's row and the edge at its start, which it returns.
@MainActor @discardableResult
private func dress(_ row: ShellPane, edge: Palette.Token) -> ShellBlock {
    let bar = ShellBlock(edge, width: 2)
    bar.translatesAutoresizingMaskIntoConstraints = false
    row.addSubview(bar)
    NSLayoutConstraint.activate([
        bar.leadingAnchor.constraint(equalTo: row.leadingAnchor), bar.topAnchor.constraint(equalTo: row.topAnchor),
        bar.bottomAnchor.constraint(equalTo: row.bottomAnchor),
    ])
    ShellBlock.underline(row)
    return bar
}

// MARK: - Health

/// What is wrong with the engine, with the record or with the computer on screen, and what can be done.
struct HealthRow: Equatable {
    enum Tone { case neutral, attention, bad }
    enum Act: Equatable {
        case working, reconnect, checkEngineRecord, checkRecord(UInt64)
        case show(line: UInt64, of: UInt64)
        case resume(UInt64)
    }

    var tone: Tone = .neutral
    var lead = ""
    var rest = ""
    var act: Act?
    var actTitle = ""

    /// Every row there is a reason for now, the connection first.
    @MainActor static func rows(_ model: ShellModel) -> [HealthRow] {
        let store = model.store
        guard store.projection != nil else { return [] }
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
                lead: "Outcome unknown:", rest: ShellHealthStrip.unknownSummary(first, more: unknown.count - 1, store: store)))
        }
        if let pin = store.engineIntegrityFailure {
            rows.append(damage(
                ShellHealthStrip.engineVerifyText(pin), pin, checking: store.engineRecordVerify.isLoading, check: .checkEngineRecord))
        }
        guard let id = store.activeComputerId else { return rows }
        if let pin = store.feed(id).verifyFailure {
            rows.append(damage(
                ShellHealthStrip.verifyText(pin), pin, of: id, checking: store.recordVerifyByComputer[id]?.isLoading == true,
                check: .checkRecord(id)))
        }
        if let (ancestor, pin) = store.damagedAncestor(of: id) {
            let name = store.computerName(ancestor) ?? "computer #\(ancestor)"
            rows.append(damage(
                ShellHealthStrip.ancestorVerifyText(name: name, pin: pin), pin,
                of: store.projection?.computer(ancestor) == nil ? nil : ancestor,
                checking: store.recordVerifyByComputer[ancestor]?.isLoading == true, check: .checkRecord(ancestor)))
        }
        if let computer = store.projection?.computer(id), computer.state == .paused, let cause = computer.pauseCause {
            rows.append(HealthRow(
                tone: .attention, rest: UserText.paused(computer.name, for: cause, on: model.host),
                act: store.computerIsHeld(id) ? .working : .resume(id), actTitle: UserAction.Kind.resume.title))
        }
        return rows
    }

    /// Damage found in a record: a way to the damaged line of `computer` when it is known, else a way to
    /// look again.
    private static func damage(
        _ says: (lead: String, why: String?), _ pin: VerifyPin, of computer: UInt64? = nil, checking: Bool, check: Act
    ) -> HealthRow {
        var row = HealthRow(tone: pin.couldNotCheck ? .attention : .bad, lead: says.lead, rest: says.why ?? "")
        if let seq = pin.seq {
            row.act = computer.map { .show(line: seq, of: $0) }
            row.actTitle = "Show"
        } else {
            row.act = checking ? .working : check
            row.actTitle = pin.couldNotCheck ? "Try again" : "Recheck"
        }
        return row
    }

    @MainActor func perform(_ model: ShellModel) {
        let store = model.store
        switch act {
        case .reconnect: store.reconnectNow()
        case .checkEngineRecord: Task { await store.verifyEngineRecord() }
        case .checkRecord(let id): Task { await store.verifyRecord(computer: id) }
        case .show(let line, let id):
            if store.activeComputerId != id { store.openComputer(id) }
            model.shell.requestRecordNavigation(computer: id, action: .jump(line))
            store.selectLens(.record, computer: id)
        case .resume(let id): store.submit(.resume(computer: id), history: store.projection?.history)
        case .working, nil: break
        }
    }
}

/// The rows of `HealthRow`. Damage to a record keeps its carmine row for as long as it is known.
final class HealthStrip: ShellPane {
    private let list = NSStackView(down: [], spacing: 0)
    private(set) var rows: [HealthRow] = []

    init(_ model: ShellModel) {
        super.init(model)
        list.pinShell(in: self)
    }

    override func refresh() {
        let now = HealthRow.rows(model)
        isHidden = now.isEmpty
        guard now != rows else { return }
        rows = now
        list.arrange(now.map(view))
    }

    private func view(_ row: HealthRow) -> NSView {
        let (fill, ink): (Palette.Token, Palette.Token) = switch row.tone {
        case .neutral: (.e2, .ink2)
        case .attention: (.amberWash, .amber)
        case .bad: (.carmineWash, .carmine)
        }
        let pane = ShellPane(model, fill: fill)
        let text = NSTextField.shell(RavineFonts.nsFont(size: 12.5))
        let words = NSMutableAttributedString(
            string: row.lead, attributes: [.font: RavineFonts.nsFont(size: 12.5, weight: .semibold)])
        words.append(NSAttributedString(
            string: (row.lead.isEmpty || row.rest.isEmpty ? "" : " ") + row.rest, attributes: [.font: RavineFonts.nsFont(size: 12.5)]))
        words.addAttribute(.foregroundColor, value: NSColor.shell(.ink), range: NSRange(location: 0, length: words.length))
        text.attributedStringValue = words
        text.toolTip = words.string
        var parts: [NSView] = [row.act == .working ? ShellSpinner() : ShellTag([.dot(.shell(ink))]), text, NSView()]
        if row.act != nil, row.act != .working {
            parts.append(ShellButton(.compact, row.actTitle) { [model] in row.perform(model) })
        }
        NSStackView(across: parts, spacing: 10)
            .pinShell(in: pane, insets: NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 10))
        pane.heightAnchor.constraint(equalToConstant: 28).isActive = true
        dress(pane, edge: ink)
        return pane
    }
}

// MARK: - Confirmation

/// Asks before a computer is stopped, dropped or restored. It goes on its own once the computer can no
/// longer take the answer.
final class ConfirmStrip: ShellPane {
    private let question = NSTextField.shell(.ravine(.body, weight: .semibold))
    private let consequence = NSTextField.shell(.ravine(.body), .ink2)
    private let answers = NSStackView(across: [], spacing: 10)
    private lazy var edge = dress(self, edge: .ink2)
    private var asked: DestructiveConfirmation?

    init(_ model: ShellModel) {
        super.init(model, fill: .e2)
        question.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        NSStackView(across: [question, consequence, NSView(), answers], spacing: 10)
            .pinShell(in: self, insets: NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 10))
        heightAnchor.constraint(equalToConstant: 40).isActive = true
        _ = edge
    }

    private var pending: DestructiveConfirmation? {
        model.shell.pendingConfirmation.flatMap { $0.holds(in: model.store) ? $0 : nil }
    }

    override func refresh() {
        let now = pending
        isHidden = now == nil
        guard let now, now != asked else { return }
        asked = now
        let name = model.store.computerName(now.computer) ?? "computer #\(now.computer)"
        let verb = now.kind == .restoreCheckpoint ? "Restore" : now.kind.title
        question.say(now.checkpoint.map { "Restore \(name) to #\($0)?" } ?? "\(verb) \(name)?")
        consequence.say(
            (now.kind.consequence ?? "") + (now.kind == .restoreCheckpoint ? " Takes a before-restore checkpoint first." : ""))
        fill = now.kind == .drop ? .carmineWash : .e2
        edge.token = now.kind == .drop ? .carmine : .ink2
        let confirm = ShellButton(now.kind == .drop ? .danger : .primary) { [model] in Self.confirm(model) }
        confirm.say(verb, after: [.text("⌘↩", RavineFonts.monoNSFont(size: 10.5, weight: .medium), confirm.look.ink)])
        answers.setViews([ShellButton(.raised, "Cancel") { [model] in model.shell.cancelConfirmation() }, confirm], in: .trailing)
    }

    /// Sends what is asked, if it can still be done. Whether something was asked.
    @discardableResult
    static func confirm(_ model: ShellModel) -> Bool {
        guard let asked = model.shell.pendingConfirmation, asked.holds(in: model.store) else { return false }
        model.shell.cancelConfirmation()
        asked.send(in: model.store)
        return true
    }

    override func startFollowing() -> [Task<Void, Never>] {
        [followShell { [weak self] in self?.pending == nil } _: { [model] _, isGone in
            if isGone, model.shell.pendingConfirmation != nil { model.shell.cancelConfirmation() }
        }]
    }
}

// MARK: - What waits for the owner

/// The sign-in links, then the requests held for an answer, of the computer on screen or of every one on
/// Overview. A program makes held requests come and go as fast as it likes: above a link they would move
/// it each time. Three show until the owner asks for all, in a third of the window at most.
final class WaitingStrip: ShellPane {
    private static let few = 3

    private let list = NSStackView(down: [], spacing: 0)
    private lazy var scroll = ShellScroll(list, cap: 120)
    private let more = ShellButton(.row)
    private struct Key: Hashable { let host: HostID, item: String }
    private var rows = ShellRows<Key, WaitingRow>()
    private var showsAll = false { didSet { needsUpdateConstraints = true } }

    init(_ model: ShellModel) {
        super.init(model, fill: .e1)
        NSStackView(down: [scroll, more], spacing: 0).pinShell(in: self)
        more.onPress = { [weak self] in self?.showsAll.toggle() }
    }

    /// The most the strip takes of a window `height` high.
    var windowHeight: CGFloat = 0 { didSet { scroll.cap = max((windowHeight / 3).rounded(), 120) } }

    private var items: [ShellWaitingAsksStrip.WaitingItem] {
        let store = model.store
        guard let state = store.projection, !state.computers.isEmpty else { return [] }
        let isShown = { (id: UInt64) in store.activeComputerId.map { $0 == id } ?? true }
        return state.links.filter { isShown($0.computer) }.map { .link($0) } + state.askLines.filter { isShown($0.computer) }.map { .held($0) }
    }

    override func refresh() {
        let items = items, shown = showsAll ? items : Array(items.prefix(Self.few)), rest = items.count - shown.count
        isHidden = items.isEmpty
        if items.isEmpty, showsAll { showsAll = false }
        // Two servers number their computers and links alike.
        let asked = Dictionary(shown.map { (Key(host: model.host, item: $0.id), $0) }) { first, _ in first }
        list.arrange(rows.keep(shown.map { Key(host: model.host, item: $0.id) }) { key in
            if case .link = asked[key] { LinkWaitingRow(model) } else { HeldWaitingRow(model) }
        })
        for (key, item) in asked { rows[key]?.item = item }
        more.isHidden = items.count <= Self.few
        more.say(rest > 0 ? "\(rest) more waiting" : "Show fewer", symbol: rest > 0 ? "chevron.down" : "chevron.up")
    }
}

/// What the two kinds of row share: the name of the computer, what it asks, why the last answer was not
/// taken, and the answers, or the one under way in their place.
private class WaitingRow: ShellPane {
    var item: ShellWaitingAsksStrip.WaitingItem? { didSet { if item != oldValue { needsUpdateConstraints = true } } }

    let name = NSTextField.shell(.ravine(.body, weight: .semibold))
    let host = NSTextField.shell(RavineFonts.nsFont(size: 13.5, weight: .semibold), cut: .byTruncatingMiddle)
    let asks = NSTextField.shell(RavineFonts.monoNSFont(size: 12), .ink2)
    let tags = ShellTag()
    let problem = NSTextField.shell(RavineFonts.nsFont(size: 11.5), .carmine, lines: 2)
    let said = NSStackView(down: [], spacing: 1)
    let clock = NSTextField.shell(RavineFonts.monoNSFont(size: 11.5), .ink3)
    let controls = StandingControls(across: [], spacing: 6)
    private let working = NSTextField.shell(RavineFonts.nsFont(size: 12.5, weight: .medium), .ink2)
    private lazy var progress = NSStackView(across: [ShellSpinner(), working], spacing: 8)

    init(_ model: ShellModel) {
        super.init(model, fill: .e1)
        name.widthAnchor.constraint(equalToConstant: 104).isActive = true
        host.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        said.addAcross(NSStackView(across: [host, asks, tags, NSView()], spacing: 8))
        // The answers and the time keep their width: what is asked takes the rest.
        clock.setContentCompressionResistancePriority(.required, for: .horizontal)
        clock.setContentHuggingPriority(.required, for: .horizontal)
        controls.setHuggingPriority(.required, for: .horizontal)
        said.setHuggingPriority(.init(1), for: .horizontal)
        controls.addArrangedSubview(progress)
        NSStackView(across: [name, said, clock, controls], spacing: 12)
            .pinShell(in: self, insets: NSEdgeInsets(top: 7, left: 14, bottom: 7, right: 10))
        dress(self, edge: .amber)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        clock.isHidden = true
    }

    func show(problem why: String?, underWay: String?, buttons: [ShellButton]) {
        problem.say(why)
        working.say(underWay)
        progress.isHidden = underWay == nil
        for button in buttons { button.isHidden = underWay != nil }
    }
}

/// A request a computer held for an answer: its host, what was held, what holds it, and the answers.
private final class HeldWaitingRow: WaitingRow {
    private let status = NSTextField.shell(RavineFonts.nsFont(size: 11.5), .ink3, lines: 2)
    private var buttons: [String: ShellButton] = [:]

    override init(_ model: ShellModel) {
        super.init(model)
        said.addAcross(status)
        said.addAcross(problem)
    }

    override func refresh() {
        guard case .held(let row) = item else { return }
        let store = model.store, computer = store.projection?.computer(row.computer), live = store.connectionState.isLive
        // A call to a service on this Mac names its port and the label you gave it, and no host.
        let service = computer?.services.first { $0.port == row.service }.map { " (\($0.name))" } ?? ""
        let to = row.isServiceCall ? "127.0.0.1:\(row.service)\(service)" : row.destination
        name.say(computer?.name ?? "Computer #\(row.computer)")
        host.say(to)
        asks.say(row.isConnection ? "\(DesignCopy.Asks.connection) :\(row.port)" : "\(row.method) \(row.path)")
        tags.pieces = (row.copies > 1 ? [.tag("×\(row.copies)", .shell(.amberText))] : [])
            + (row.tool.isEmpty ? [] : [.tag(row.tool, .shell(.amberText))])
            + (row.rule.isEmpty ? [] : [.text("\(DesignCopy.Asks.rule) \(row.rule)", RavineFonts.monoNSFont(size: 11.5), .shell(.ink3), limit: 220)])
        let kinds = [
            row.copies > 1 ? "\(row.copies) copies of the same request" : nil,
            row.tool.isEmpty ? nil : "\(DesignCopy.Asks.tool) \(row.tool)", row.rule.isEmpty ? nil : DesignCopy.Asks.ruleWhy,
        ]
        tags.explain(kinds.compactMap { $0 }.joined(separator: ". "))
        let stands = switch row.status {
        case .held: DesignCopy.Asks.held
        case .notAnswered: DesignCopy.Asks.notAnswered
        case .answered: DesignCopy.Asks.answered
        }
        status.say(stands)
        let once = row.isServiceCall ? DesignCopy.Asks.serviceOnceOnly : DesignCopy.Asks.hostOnceOnly
        toolTip = AskAnswers.whole(row, from: to) + (row.isAnsweredOnce ? "\n\(once)" : "")
        setAccessibilityLabel("\(DesignCopy.Asks.title): \(to) from \(name.stringValue)")

        let history = store.projection?.history
        // An answer is given on the ask as it is drawn, and refused once the ask moved on.
        let revision = computer?.askRevision ?? row.revision
        var offered: [ShellButton] = []
        if row.mayBeSetAside {
            offered.append(button(row, "dismiss", DesignCopy.Asks.dismiss, DesignCopy.Asks.dismissWhy, enabled: live) {
                store.submit(.dismissAsk(computer: row.computer, fingerprint: row.fingerprint, line: row.line), history: history)
            })
        }
        for (action, why) in AskAnswers.offered(for: row) {
            offered.append(button(row, action.rawValue, action.title, why, enabled: live && row.awaitsAnswer) {
                store.submit(
                    .answerAsk(computer: row.computer, fingerprint: row.fingerprint, line: row.line, action: action, revision: revision),
                    history: history)
            })
        }
        for (key, old) in buttons where !offered.contains(old) {
            old.leaveShell()
            buttons[key] = nil
        }
        let key = ActionKey.askLine(computer: row.computer, line: row.line)
        show(problem: store.lastProblem(key), underWay: store.actions[key]?.kind.progressText, buttons: offered)
    }

    private func button(
        _ row: AskLineRow, _ key: String, _ words: String, _ why: String, enabled: Bool, _ press: @escaping @MainActor () -> Void
    ) -> ShellButton {
        let button = buttons[key] ?? {
            let new = ShellButton(.raised, words, id: "ask.\(row.line).\(key)")
            controls.addArrangedSubview(new)
            buttons[key] = new
            return new
        }()
        button.toolTip = why
        button.isEnabled = enabled
        button.onPress = press
        return button
    }
}

/// A link a program asks to open, whole to read before it is opened: its host only when it names one
/// plainly, and its query decoded.
private final class LinkWaitingRow: WaitingRow {
    private static let tall: CGFloat = 120

    private let query = NSTextField.shell(RavineFonts.monoNSFont(size: 11.5), .ink2, lines: 2)
    private let url = NSTextField.shell(RavineFonts.monoNSFont(size: 11.5), .ink2)
    private lazy var queryScroll = ShellScroll(query, cap: Self.tall)
    private lazy var urlScroll = ShellScroll(url, cap: Self.tall)
    private let expand = ShellButton(.small)
    private let remote = NSTextField.shell(RavineFonts.nsFont(size: 11.5), .ink2, lines: 0)
    private let deny = ShellButton(.raised, "Deny")
    private let open = ShellButton(.primary)
    private var isWhole = false { didSet { needsUpdateConstraints = true } }
    private var askedAt: String?
    /// The two clocks when the row was made: the Mac may sleep after.
    private let seen = (wall: GrainBenchClock.nowNs(), awake: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))

    override init(_ model: ShellModel) {
        super.init(model)
        for label in [query, url] { label.isSelectable = true }
        said.addAcross(queryScroll)
        said.addAcross(NSStackView(across: [urlScroll, expand], spacing: 4, align: .top))
        said.addAcross(remote)
        said.addAcross(problem)
        controls.addArrangedSubview(deny)
        controls.addArrangedSubview(open)
        open.say("Open in browser", symbol: "arrow.up.right.square")
        expand.onPress = { [weak self] in self?.isWhole.toggle() }
    }

    override func refresh() {
        guard case .link(let link) = item else { return }
        let store = model.store, plain = LinkHost.plain(of: link.url), summary = LinkHost.querySummary(of: link.url)
        let whole = isWhole || plain == nil
        name.say(store.projection?.computer(link.computer)?.name ?? "Computer #\(link.computer)")
        host.say(plain)
        let numbers = [link.callbackPort.map { "callback :\($0)" }, summary.map { "query · \($0.byteLength) B" }].compactMap { $0 }
        asks.say(numbers.isEmpty ? nil : numbers.joined(separator: "  "))
        tags.pieces = plain == nil ? [.tag(DesignCopy.EpistemicBadge.noPlainHost, .shell(.amberText))] : []
        tags.isHidden = plain != nil
        tags.explain("Link hides its host")
        queryScroll.isHidden = summary?.decoded.isEmpty != false
        query.maximumNumberOfLines = whole ? 0 : 2
        query.say(summary?.decoded ?? "")
        url.maximumNumberOfLines = whole ? 0 : 1
        url.lineBreakMode = whole ? .byCharWrapping : .byTruncatingTail
        url.say(link.url)
        expand.isHidden = plain == nil
        expand.show(symbol: isWhole ? "chevron.down" : "chevron.right", size: 9, words: isWhole ? "Hide the full link" : "Show the full link")
        // The engine opens a link on its own machine, which for a server is not this Mac.
        remote.say(model.host.isRemote ? "Ravine cannot open a link from \(model.host.displayName) on this Mac yet." : nil)
        clock.say((window?.frame.width ?? 0) < DesignTokens.Layout.narrowBreakpoint ? nil : asked(link))
        setAccessibilityLabel("Link from \(name.stringValue)")

        let answer = LinkAnswer(store: store, link: link.id), history = store.projection?.history
        deny.onPress = { store.submit(.denyLink(link: link.id), history: history) }
        open.onPress = { store.submit(.approveLink(link: link.id), history: history) }
        open.toolTip = plain == nil ? "Read the whole link first" : "Open in browser"
        for button in [deny, open] { button.isEnabled = !answer.isDisabled(live: store.connectionState.isLive) }
        show(problem: answer.problem, underWay: answer.underWay?.progressText, buttons: [deny, open])
        if model.host.isRemote { open.isHidden = true }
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
