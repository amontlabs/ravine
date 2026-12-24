import AppKit
import RavineAppCore
import RavineClient

/// The computer's one host list: each host allowed, by the list or by a rule, or read. Whether a host is
/// allowed counts only in limited mode. Reading is a switch of its own on every row, off unless the host
/// is marked read. In open mode the field adds a host with reading on; otherwise it allows the host.
final class BoundaryHosts: BoundarySection {
    private let title: DockTitle
    private let readColumn = OpticalLabel.heading(DesignCopy.Hosts.readColumn)
    private let none = OpticalLabel("", .ink3, size: Plex.Size.small)
    private let lines = Stack.column(spacing: 0), rules = Stack.column(spacing: 0)
    private let ghosts = DockGhosts()
    private let presets = DockPicker(DesignCopy.Presets.pick, label: DesignCopy.Presets.pick, width: 100)
    private let field = OpticalField("host.example.com", face: .mono).leavingOnEscape()
    private let allow = OpticalButton(DesignCopy.Hosts.allowHost), readHost = OpticalButton(DesignCopy.Hosts.readHost)
    private let warning = SignInWarning(cancel: DesignCopy.Presets.addUnread)
    private let notice = DockNotice(), presetNotice = DockNotice()
    private let presetForm = HostPresetForm()

    /// The host this form sent, until the field is edited again.
    private var sent: Submission?
    /// The form filled from a preset, and the steps it sent. Nothing is sent until the person adds it.
    private var draft: HostPresetDraft? { didSet { needsUpdateConstraints = true } }
    private var draftSent: SequenceID?
    /// The sign-in host whose switch was turned on, waiting for the warning to be confirmed
    /// (`google-sign-in-unread`).
    private var confirming: String? { didSet { needsUpdateConstraints = true } }

    override init(_ source: BoundarySource) {
        readColumn.setAccessibilityElement(false)
        // Over the switches, which stand before the button at the end of each row.
        let column = Stack.row([readColumn])
        column.edgeInsets.right = 26
        title = DockTitle(DesignCopy.Hosts.title, trailing: [column])
        super.init(source)
        [title, none, lines, rules, ghosts, Stack.filled([presets, field, allow, readHost]), warning, notice, presetForm, presetNotice]
            .forEach(content.addArrangedSubview)
        content.setCustomSpacing(0, after: lines)
        field.onChange = { [weak self] _ in
            self?.sent = nil
            self?.needsUpdateConstraints = true
        }
        presetForm.onChange = { [weak self] in self?.draft = $0 }
    }

    /// The row of `host`, to be scrolled to.
    func row(of host: String) -> NSView? {
        lines.arrangedSubviews.first { ($0 as? HostLine)?.host.map(BoundarySeenHost.bare) == host }
    }

    override func show(_ computer: ComputerRow, _ history: String?) {
        let store = source.store, isLive = source.isLive, underWay = source.ghosts(of: computer)
        let engineRules = store.projection?.rules ?? []
        let listed = BoundaryHostRow.rows(of: computer, rules: engineRules)
        let ruleRows = BoundaryRuleRow.rows(of: computer.id, rules: engineRules)
        let pointedAt = source.shell.highlightedBoundaryHost(for: computer.id)

        title.count = listed.count
        readColumn.isHidden = listed.isEmpty
        lines.sync(listed, make: { _ in HostLine() }, update: { line, row in
            line.show(
                row, of: computer, history, store: store, ghosts: underWay, isConfirming: confirming == row.host,
                isLit: pointedAt != nil && pointedAt == BoundarySeenHost.bare(row.host)
            ) { [weak self] in self?.confirming = $0 ? row.host : nil }
        })
        rules.sync(ruleRows, make: { _ in HostRuleLine() }, update: { $0.show($1, of: computer, history, store: store) })
        ghosts.ghosts = underWay.pendingHostRows(listed: Set(listed.map(\.host))).map { .init(progress: $0.progress, subject: $0.host) }
        none.text = computer.networkMode == .limited ? DesignCopy.Hosts.emptyLimited : DesignCopy.Hosts.empty
        none.isHidden = !(listed.isEmpty && ruleRows.isEmpty && ghosts.ghosts.isEmpty)
        showForm(computer, history, isLive)
        showPresets(computer, history, isLive)
    }

    // MARK: Adding a host

    private var typed: String { field.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func showForm(_ computer: ComputerRow, _ history: String?, _ isLive: Bool) {
        let store = source.store, reads = computer.networkMode == .open
        // The field is emptied once its host is on the list, and only if it still holds that host.
        if store.sent(sent)?.isDone == true, case .started(let id)? = sent, case .ended(let ended)? = store.actions[id],
           case .host(_, let host) = ended.key {
            if typed == host { field.text = "" }
            sent = nil
        }
        let own = store.sent(sent)
        let isBusy = own?.isBusy == true || store.actions[.host(computer: computer.id, host: typed)] != nil
        let warns = SubscriptionSignIn.warnsBeforeReading(typed, read: reads)
        let add: @MainActor (_ read: Bool, _ confirmed: Bool) -> Void = { [weak self] read, confirmed in
            guard let self, !isBusy, isLive, !typed.isEmpty else { return }
            if !confirmed, SubscriptionSignIn.warnsBeforeReading(typed, read: read) { return }
            let action: UserAction = read ? .readHost(computer: computer.id, host: typed) : .allowHost(computer: computer.id, host: typed)
            sent.record(store.submit(action, history: history))
            needsUpdateConstraints = true
        }
        for (button, isShown) in [(allow, !reads), (readHost, reads)] {
            button.isHidden = !isShown
            button.isBusy = isBusy
            button.isEnabled = isBusy || (isLive && !typed.isEmpty && !warns)
            button.onPress = { add(reads, false) }
        }
        field.onSubmit = { add(reads, false) }
        // A subscription's sign-in typed where adding reads it: said before anything is sent.
        warning.show(warns, isEnabled: isLive && !isBusy, onCancel: { add(false, true) }, onConfirm: { add(true, true) })
        notice.text = own?.text
    }

    private func showPresets(_ computer: ComputerRow, _ history: String?, _ isLive: Bool) {
        let store = source.store, list = store.extensionList
        let options = ExtensionPresets.hostOptions(list.value)
        presets.isEnabled = isLive
        presets.tip = options.isEmpty && !list.isLoading ? DesignCopy.Presets.none : DesignCopy.Presets.pickWhy
        presets.show(options.map { option in
            let hosts = "\(option.hosts.count) \(option.hosts.count == 1 ? "host" : "hosts")"
            return MenuSurface.Item(
                id: "preset.\(option.id)", title: option.name, detail: option.origin == .imported ? DesignCopy.Presets.imported : hosts,
                isChecked: draft?.presetId == option.id
            ) { [weak self] in
                self?.draftSent = nil
                self?.draft = HostPresetDraft(option: option, computer: computer)
            }
        }, standing: list.value == nil && list.isLoading ? DesignCopy.Presets.loading : nil)
        presetForm.show(draft, on: computer, isLive: isLive) { [weak self] in
            guard let self, let steps = draft?.steps(computer: computer), !steps.isEmpty else { return }
            draftSent = store.submitInOrder(steps, history: history)
            draft = nil
        }
        presetNotice.text = draftSent.flatMap { store.text(of: store.sequences[$0]) }
    }
}

// MARK: - Its rows

private final class HostLine: NSView {
    private(set) var host: String?
    private let name = OpticalLabel("", face: .mono, size: Plex.Size.small, cut: .byTruncatingMiddle)
    private let standing = OpticalLabel("", face: .mono, size: Plex.Size.small - 1, weight: .medium)
    private let allow = OpticalButton(DesignCopy.Hosts.allow, compact: true)
    private let read = OpticalSwitch(label: "")
    private let remove = DockRow.remove(tip: "Revoke")
    private let warning = SignInWarning(cancel: DesignCopy.Presets.keepUnread)
    private let notice = DockNotice()
    private let row: DockRow

    init() {
        name.isSelectable = true
        standing.setContentCompressionResistancePriority(.required, for: .horizontal)
        // The button keeps its place when there is nothing to revoke, so the switches stay in one column.
        let place = NSView()
        place.fix(width: Metrics.compactHeight, height: Metrics.compactHeight)
        place.pin(remove)
        row = DockRow([name], [standing, allow, read, place])
        super.init(frame: .zero)
        pin(Stack.column([row, warning, notice], spacing: 0))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(
        _ row: BoundaryHostRow, of computer: ComputerRow, _ history: String?, store: RavineStore, ghosts: BoundaryGhosts,
        isConfirming: Bool, isLit: Bool, confirm: @escaping @MainActor (Bool) -> Void
    ) {
        let host = row.host, c = computer.id, key = ActionKey.host(computer: c, host: host)
        let underWay = store.actions[key]?.kind, isLive = store.connectionState.isLive, isClosed = computer.networkMode == .closed
        self.host = host
        self.row.isLit = isLit
        name.text = host

        // Said before the list and the switch: neither lets a request to a denied host through.
        let isLeftOut = computer.networkMode == .limited && !row.isAllowed && !row.isDenied
        standing.text = row.isDenied ? DesignCopy.Hosts.alwaysDenied : DesignCopy.Hosts.notAllowed
        standing.paint = row.isDenied ? .carmine : .amberText
        standing.isHidden = !row.isDenied && !isLeftOut
        allow.isHidden = !isLeftOut
        allow.isBusy = underWay == .allowHost
        allow.isEnabled = isLive && (underWay == nil || allow.isBusy)
        allow.onPress = { store.submit(.allowHost(computer: c, host: host), history: history) }

        // No traffic leaves a closed computer to be read, whatever is stored for the host.
        let isRead = row.isRead, isAsking = isConfirming && !isRead
        read.isOn = (isRead || isAsking) && !isClosed
        read.pending = underWay == .readHost ? true : underWay == .unreadHost ? false : nil
        read.isEnabled = isLive && !isClosed && (underWay == nil || read.pending != nil)
        read.tip = isClosed ? DesignCopy.Hosts.readClosed : DesignCopy.Hosts.readColumn
        read.setAccessibilityLabel("\(DesignCopy.Hosts.readToggle) \(host)")
        let turnOn: @MainActor () -> Void = { store.submit(.readHost(computer: c, host: host), history: history) }
        read.onPress = {
            if isRead {
                store.submit(.unreadHost(computer: c, host: host), history: history)
            } else if isAsking {
                confirm(false)
            } else if SubscriptionSignIn.warnsBeforeReading(host, read: true) {
                confirm(true)
            } else {
                turnOn()
            }
        }
        warning.show(isAsking, isEnabled: isLive, onCancel: { confirm(false) }, onConfirm: {
            confirm(false)
            turnOn()
        })

        let steps = row.revoke(computer: c)
        let isRevoking = ghosts.revoking.contains(host) || ghosts.revokedByRule.contains(host)
        remove.isBusy = isRevoking || store.isUnderWay(anyOf: steps)
        remove.isHidden = steps.isEmpty && !remove.isBusy
        remove.isEnabled = remove.isBusy || (isLive && underWay == nil && !steps.isEmpty)
        let undoes = row.isDenied ? CopyTemplate.fill(DesignCopy.Hosts.removeDeny, ["what": host]) : "Revoke \(host)"
        remove.setAccessibilityLabel(isRevoking ? DesignCopy.Progress.revoke : undoes)
        remove.onPress = { store.submitInOrder(steps, history: history) }
        notice.text = store.lastProblem(key) ?? store.lastProblem(of: steps)
    }
}

/// A rule as the rules of a service are shown: what it does, to what, and a button to take it back.
private final class HostRuleLine: NSView {
    private let badge = OpticalBadge("")
    private let host = OpticalLabel("", face: .mono, size: Plex.Size.small, cut: .byTruncatingMiddle)
    private let what = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small)
    private let remove = DockRow.remove(tip: DesignCopy.Hosts.serviceRemoveRule)
    private let notice = DockNotice()

    init() {
        super.init(frame: .zero)
        pin(Stack.column([DockRow([Stack.row([badge, host, what], spacing: 6)], [remove]), notice], spacing: 0))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ row: BoundaryRuleRow, of computer: ComputerRow, _ history: String?, store: RavineStore) {
        let key = ActionKey.serviceRule(computer: computer.id, id: row.id)
        let whole = [row.rule.host, row.what].filter { !$0.isEmpty }.joined(separator: " ")
        badge.show(row.rule.action)
        host.text = row.rule.host
        what.text = row.what
        toolTip = whole
        remove.isBusy = store.actions[key] != nil
        remove.isEnabled = remove.isBusy || store.connectionState.isLive
        remove.setAccessibilityLabel("\(DesignCopy.Hosts.serviceRemoveRule) \(row.rule.action.rawValue) \(whole)")
        remove.onPress = { store.submit(.removeServiceRule(computer: computer.id, id: row.id), history: history) }
        notice.text = store.lastProblem(key)
    }
}

extension OpticalBadge {
    /// `ALLOW`, `HOLD` or `DENY`: amber for a hold, carmine for a deny.
    func show(_ action: RuleAction) {
        text = action.rawValue.uppercased()
        tone = switch action {
        case .allow: .neutral
        case .hold: .attention
        case .deny: .alert
        }
    }
}

/// The warning before reading a subscription's sign-in (`google-sign-in-unread`), with the way out and
/// the way to read it anyway. Nothing is sent until one is pressed.
private final class SignInWarning: NSView {
    private let cancel: OpticalButton
    private let confirm = OpticalButton(DesignCopy.Presets.readAnyway, compact: true)

    init(cancel title: String) {
        cancel = OpticalButton(title, compact: true)
        super.init(frame: .zero)
        pin(Stack.column([DockNotice(DesignCopy.Presets.signInWarning, .attention), Stack.bar([], [cancel, confirm], spacing: 6)], spacing: 4))
        isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ isShown: Bool, isEnabled: Bool, onCancel: @escaping @MainActor () -> Void, onConfirm: @escaping @MainActor () -> Void) {
        setShown(isShown)
        (cancel.isEnabled, confirm.isEnabled) = (isEnabled, isEnabled)
        (cancel.onPress, confirm.onPress) = (onCancel, onConfirm)
    }
}

/// The hosts of a preset before they are added: one row per host, with its `Read traffic` switch and a
/// button to leave it out, and a warning when a subscription's sign-in would be read.
private final class HostPresetForm: NSView {
    var onChange: (@MainActor (HostPresetDraft?) -> Void)?
    private let rows = Stack.column(spacing: 0)
    private let warning = DockNotice(nil, .attention)
    private let add = OpticalButton(DesignCopy.Presets.addHosts, style: .primary)

    init() {
        super.init(frame: .zero)
        let clear = OpticalButton(DesignCopy.Presets.clear) { [weak self] in self?.onChange?(nil) }
        pin(DockCard(Stack.column([rows, warning, Stack.bar([], [clear, add], spacing: 6)], spacing: 6)))
        setGroup(nil)
        isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private final class Row: NSView {
        let read = OpticalSwitch(label: ""), leaveOut = DockRow.remove(tip: "Leave out")
        let listed = OpticalLabel(DesignCopy.Presets.listed, .ink3, face: .mono, size: Plex.Size.small - 1)

        init(_ host: String) {
            super.init(frame: .zero)
            read.setAccessibilityLabel("\(DesignCopy.Hosts.readToggle) \(host)")
            leaveOut.setAccessibilityLabel("Leave out \(host)")
            let name = OpticalLabel(host, face: .mono, size: Plex.Size.small, cut: .byTruncatingMiddle)
            pin(DockRow([name], [listed, read, leaveOut]))
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    }

    func show(_ draft: HostPresetDraft?, on computer: ComputerRow, isLive: Bool, onAdd: @escaping @MainActor () -> Void) {
        setShown(draft != nil)
        guard let draft else { return }
        setAccessibilityLabel("\(DesignCopy.Presets.pick): \(draft.presetName)")
        let isClosed = computer.networkMode == .closed
        rows.sync(draft.rows, make: { Row($0.host) }, update: { view, row in
            view.listed.isHidden = !HostPresetDraft.allowed(row.host, on: computer)
            view.read.isOn = row.read && !isClosed
            view.read.isEnabled = !isClosed
            view.read.tip = isClosed ? DesignCopy.Hosts.readClosed : DesignCopy.Hosts.readColumn
            view.read.onPress = { [weak self] in
                var next = draft
                next.setRead(row.host, !row.read)
                self?.onChange?(next)
            }
            view.leaveOut.onPress = { [weak self] in
                var next = draft
                next.remove(row.host)
                self?.onChange?(next.rows.isEmpty ? nil : next)
            }
        })
        warning.text = draft.warns ? DesignCopy.Presets.signInWarning : nil
        add.isEnabled = isLive && !draft.steps(computer: computer).isEmpty
        add.onPress = onAdd
    }
}

// MARK: - Seen, not on the list

/// The hosts the computer was seen reaching or refused, from the engine's lists and from the record, that
/// have no row in the host list.
final class BoundarySeen: BoundarySection {
    private let spinner = Spinner(size: 10)
    private let failed = DockNotice(), unsupported = DockNotice(nil, .neutral, symbol: "info.circle")
    private let again = OpticalButton("Try again", compact: true)
    private let none = OpticalLabel("", .ink3, size: Plex.Size.small)
    private let lines = Stack.column(spacing: 0)
    private let leftOut = OpticalLabel("", .ink3, size: Plex.Size.small, lines: 0)

    /// What the list is built from. The record grows many times a second, and the list is built again only
    /// when one of these is another.
    private struct Made: Equatable {
        let log: UInt64
        let lists: HostLists?
        let listed: [String]
    }

    private var made = DockLast<Made>()
    private var hosts: [BoundarySeenHost] = []

    override init(_ source: BoundarySource) {
        super.init(source)
        again.onPress = { Task { await source.store.loadHosts(computer: source.id) } }
        [DockTitle("Seen, not on the list", trailing: [spinner]), failed, Stack.row([again]), unsupported, none, lines, leftOut]
            .forEach(content.addArrangedSubview)
    }

    func row(of host: String) -> NSView? { lines.arrangedSubviews.first { ($0 as? SeenLine)?.host == host } }

    override func show(_ computer: ComputerRow, _ history: String?) {
        let store = source.store, lists = store.hostsByComputer[computer.id], feed = store.feed(computer.id), log = feed.log.lines
        let listed = BoundaryHostRow.rows(of: computer, rules: store.projection?.rules ?? []).map(\.host)
        if made.isNew(Made(log: feed.logVersion, lists: lists?.value, listed: listed)) {
            hosts = BoundarySeenHost.build(lists: lists?.value, lines: log, allowed: listed)
            let more = BoundarySeenHost.leftOut(lists: lists?.value, lines: log)
            leftOut.text = more ?? ""
            leftOut.isHidden = more == nil
        }
        spinner.isHidden = lists?.isLoading != true
        // A read that failed is said even over the lists an older one left: they may no longer stand.
        failed.text = lists?.error.map(store.readText)
        again.superview?.isHidden = lists?.error == nil
        again.isEnabled = source.isLive && lists?.isLoading != true
        unsupported.text = lists?.unsupportedReason
        let isUnread = lists?.value == nil && lists?.error == nil
        none.text = !isUnread ? DesignCopy.Hosts.empty : source.isLive ? "Reading the hosts" : "None read"
        none.isHidden = !hosts.isEmpty || lists?.unsupportedReason != nil

        let clock = Int64(Date().timeIntervalSince1970 * 1_000_000_000), latest = log.last?.timeNs ?? clock
        // An old record is read as of its last line, so what it saw last is still told as new.
        let now = abs(clock - latest) < 3_600_000_000_000 ? max(clock, latest) : latest
        let pointedAt = source.shell.highlightedBoundaryHost(for: computer.id)
        lines.sync(hosts, make: { _ in SeenLine() }, update: { line, seen in
            let key = ActionKey.host(computer: computer.id, host: seen.host)
            line.show(
                seen, now: now, isLit: pointedAt == seen.host, isBusy: store.actions[key] != nil, isLive: source.isLive,
                problem: store.lastProblem(key)
            ) { store.submit(.allowHost(computer: computer.id, host: seen.host), history: history) }
        })
    }
}

private final class SeenLine: NSView {
    private(set) var host = ""
    private let name = OpticalLabel("", face: .mono, size: Plex.Size.small, cut: .byTruncatingMiddle)
    private let summary = OpticalLabel("", face: .mono, size: Plex.Size.small - 1)
    private let first = OpticalLabel("", .amberText, face: .mono, size: Plex.Size.small - 1)
    private let allow = OpticalButton(DesignCopy.Hosts.allow, compact: true)
    private let notice = DockNotice()
    private let row: DockRow
    private static let freshNs: Int64 = 10 * 60 * 1_000_000_000

    init() {
        name.isSelectable = true
        row = DockRow([Stack.column([name, Stack.row([summary, first], spacing: 6)], spacing: 2, fills: false)], [allow], high: true)
        super.init(frame: .zero)
        pin(Stack.column([row, notice], spacing: 0))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(
        _ seen: BoundarySeenHost, now: Int64, isLit: Bool, isBusy: Bool, isLive: Bool, problem: String?,
        onAllow: @escaping @MainActor () -> Void
    ) {
        host = seen.host
        row.isLit = isLit
        name.text = seen.host
        summary.text = seen.summary
        summary.paint = seen.isRefused ? .carmine : .ink3
        let fresh = seen.firstSeenNs.flatMap { now >= $0 && now - $0 < Self.freshNs ? $0 : nil }
        first.text = fresh.map { "first seen \(WorkbenchFormat.clock(ns: $0))" } ?? ""
        first.isHidden = fresh == nil
        allow.isBusy = isBusy
        allow.isEnabled = isLive || isBusy
        allow.onPress = onAllow
        notice.text = problem
    }
}
