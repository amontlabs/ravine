import AppKit
import RavineAppCore
import RavineClient

/// The secrets attached to the computer, each with the variable it is read under, and the form that
/// attaches one more.
final class BoundarySecrets: BoundarySection {
    private let title: DockTitle
    private let none = OpticalLabel(DesignCopy.Hosts.empty, .ink3, size: Plex.Size.small)
    private let lines = Stack.column(spacing: 0)
    private let ghosts = DockGhosts()
    private let form: AttachForm

    override init(_ source: BoundarySource) {
        let all = OpticalButton("All secrets", style: .subtle, compact: true) {
            source.shell.openDock(.secrets(returnToBoundary: true), for: .computer(source.id))
        }
        title = DockTitle("Secrets attached", trailing: [Stack.row([all, OpticalKeyCap(DesignCopy.Shortcut.secrets)], spacing: 4)])
        form = AttachForm(source.bridge, host: source.host, window: source.window, picks: "Secret", label: "Secret")
        super.init(source)
        [title, none, lines, ghosts, form].forEach(content.addArrangedSubview)
        form.onEdit = { [weak self] in self?.needsUpdateConstraints = true }
    }

    private struct Attached: Identifiable {
        let row: AttachmentRow
        var id: UInt64 { row.secret }
    }

    override func show(_ computer: ComputerRow, _ history: String?) {
        let bridge = source.bridge, host = source.host, window = source.window, underWay = source.ghosts(of: computer)
        let secrets = bridge.projection?.secrets ?? []
        let attachments = (bridge.projection?.attachments ?? []).filter { $0.computer == computer.id }
        let attached = Set(attachments.map(\.secret)), attaching = Set(underWay.attaching.map(\.secretId))
        let name = { (id: UInt64) in secrets.first { $0.id == id }?.name ?? "#\(id)" }

        title.count = attachments.count
        lines.sync(attachments.map(Attached.init), make: { _ in AttachmentLine() }, update: { line, item in
            let secret = item.row.secret, key = ActionKey.attachment(secret: secret, computer: computer.id)
            line.show(
                name(secret), item.row.envVar, isBusy: bridge.actions[key] != nil, isLive: source.isLive, problem: bridge.lastProblem(key, on: host)
            ) {
                bridge.send(.detachSecret(secret: secret, computer: computer.id), on: host, window: window, history: history)
            }
        })
        // The engine takes a secret off the list at the call, before it is taken from the computer.
        ghosts.ghosts = underWay.attaching.filter { !attached.contains($0.secretId) }.map {
            .init(progress: DesignCopy.Progress.attach, subject: "\(name($0.secretId)) → \($0.envVar)")
        } + underWay.pendingDetaches(attached: attached).map {
            .init(progress: DesignCopy.Progress.detach, subject: name($0))
        } + (underWay.elsewhere.contains(.detachSecret) ? [.init(progress: DesignCopy.Progress.detach)] : [])
        none.isHidden = !attachments.isEmpty || !ghosts.ghosts.isEmpty

        let free = secrets.filter { !attached.contains($0.id) && !attaching.contains($0.id) }.sorted { $0.name < $1.name }
        form.show(
            free.map { .init(id: $0.id, title: $0.name, detail: $0.hosts.first) }, history: history, hint: "ENV_VAR",
            isOffered: !free.isEmpty
        ) { id in free.first { $0.id == id }.map { ($0, computer) } }
    }
}

// MARK: - Attaching, in both docks

/// One attachment: what it joins, `name → VARIABLE`, and the button that undoes it.
final class AttachmentLine: Pane {
    private let name = OpticalLabel("", face: .mono, size: Plex.Size.small, cut: .byTruncatingMiddle)
    private let variable = OpticalLabel("", face: .mono, size: Plex.Size.small, cut: .byTruncatingMiddle)
    private let detach = OpticalButton("Detach", style: .subtle, compact: true)
    private let notice = OpticalNotice()

    init() {
        super.init()
        variable.isSelectable = true
        let arrow = OpticalLabel("→", .ink3, face: .mono, size: Plex.Size.caption).holding()
        pin(Stack.column([DockRow([Stack.row([name, arrow, variable], spacing: 5)], [detach]), notice], spacing: 0))
    }

    func show(
        _ name: String, _ variable: String, isBusy: Bool, isLive: Bool, problem: String?, onDetach: @escaping @MainActor () -> Void
    ) {
        self.name.text = name
        self.variable.text = variable
        detach.isBusy = isBusy
        detach.isEnabled = isLive || isBusy
        detach.onPress = onDetach
        notice.text = problem
    }
}

/// Attaches a secret to a computer. The dock the form stands in gives one of the two, and the other is
/// picked in the form.
final class AttachForm: Pane {
    struct Choice {
        let id: UInt64
        let title: String
        var detail: String?
    }

    /// Something was picked, ticked, typed or sent: the pane that holds the form writes it again.
    var onEdit: (@MainActor () -> Void)?
    /// Why the attach was not done, as the form says it.
    var problem: String? { notice.text }

    private let bridge: PresenterBridge
    private let host: HostID
    private let windowState: WindowState?
    private let picker: OpticalPicker
    private let variable = OpticalField("ENV_VAR", face: .mono, compact: true).leavingOnEscape()
    private let attach = OpticalButton("Attach", compact: true)
    private let row: Stack
    private let needs = AttachNeedsList()
    private let steps = DockGhosts()
    private let notice = OpticalNotice()

    /// What is picked, read only in the history it was picked in: the next one numbers others the same.
    private var picked = HistoryPick<UInt64>()
    /// The steps the form sent, until it is edited.
    private var sent: SequenceSubmission?
    private var history = DockLast<String?>()

    init(_ bridge: PresenterBridge, host: HostID, window: WindowState?, picks: String, label: String) {
        self.bridge = bridge
        self.host = host
        self.windowState = window
        picker = OpticalPicker(picks, label: label, width: 112, compact: true)
        row = Stack.filled([picker, variable, attach])
        super.init()
        pin(Stack.column([steps, row, needs, notice], spacing: 6))
        variable.onChange = { [weak self] _ in self?.edited() }
    }

    private func edited() {
        sent = nil
        onEdit?()
    }

    private func clear() {
        picked.set(nil, in: nil)
        needs.untick()
        variable.text = ""
        sent = nil
    }

    private var activeSequence: PresenterSequence? {
        if case .started(let id) = sent { return bridge.sequence(id) }
        return nil
    }

    /// Whether the steps the form sent are under way.
    var isSending: Bool { activeSequence?.state == .running }

    /// Lists `choices`. `isBusy` is for another attach under way that takes this one's place, and
    /// `isOffered` for whether there is something to attach. What was picked and typed stays until the
    /// secret is attached: a refusal leaves it to be corrected.
    func show(
        _ choices: [Choice], history: String?, hint: String, isBusy: Bool = false, isOffered: Bool = true,
        pair: (UInt64) -> (secret: SecretRow, computer: ComputerRow)?
    ) {
        let isBusy = isBusy || isSending
        let wasTaken = picked.value(in: history).map { id in !isBusy && !choices.contains { $0.id == id } } ?? false
        if self.history.isNew(history) || activeSequence?.state == .done || wasTaken { clear() }

        let chosen = picked.value(in: history).flatMap(pair)
        picker.show(choices.map { choice in
            MenuSurface.Item(
                id: "attach.\(choice.id)", title: choice.title, detail: choice.detail,
                isChecked: picked.value(in: history) == choice.id
            ) { [weak self] in
                self?.picked.set(choice.id, in: history)
                self?.needs.untick()
                self?.edited()
            }
        })
        needs.show(chosen.map { AttachNeeds(secret: $0.secret, computer: $0.computer, rules: bridge.projection?.rules ?? []) })
        variable.placeholder = hint
        picker.isEnabled = !isBusy
        variable.isEnabled = !isBusy
        attach.isBusy = isBusy
        attach.isEnabled = isBusy || (chosen != nil && !typed.isEmpty && bridge.connectionState(on: host).isLive)
        let send: @MainActor () -> Void = { [weak self] in
            guard let self, attach.takesPresses, let chosen else { return }
            variable.blur()
            sent = bridge.sendAttach(
                secret: chosen.secret.id, computer: chosen.computer.id, envVar: typed, allow: needs.allows, read: needs.reads,
                on: host, window: windowState, history: history)
            onEdit?()
        }
        attach.onPress = send
        variable.onSubmit = send

        let sequence = activeSequence
        // What was ticked is sent first, one step at a time, in the place the secret will take.
        if sequence?.state == .running, let actionId = sequence?.action,
           case .underWay(let current)? = bridge.actions[ActionID(value: actionId)], current.kind != .attachSecret
        {
            steps.ghosts = [.init(progress: current.kind.progressText, subject: current.key.subject)]
        } else {
            steps.ghosts = []
        }
        notice.text = bridge.text(of: sent, on: host)
        row.setShown(isOffered)
        if !isOffered { needs.setShown(false) }
        setShown(isOffered || !steps.ghosts.isEmpty || notice.text != nil)
    }

    private var typed: String { variable.text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// What attaching needs that the computer does not have yet: a box for each thing to turn on, and a word
/// on a closed network. Every box starts unticked, and what is unticked is not turned on.
final class AttachNeedsList: Pane {
    private(set) var allows = false
    private(set) var reads = false
    private var needs: AttachNeeds?
    private let column = Stack.column(spacing: 6)

    init() {
        super.init()
        pin(column)
        isHidden = true
    }

    func untick() {
        (allows, reads, needs) = (false, false, nil)
    }

    func show(_ needs: AttachNeeds?) {
        setShown(needs?.isEmpty == false)
        guard needs != self.needs else { return }
        self.needs = needs
        // A box that comes back, as when the network mode went to open and back, comes back unticked.
        if needs?.allow.isEmpty != false { allows = false }
        if needs?.read.isEmpty != false { reads = false }
        column.arrangedSubviews.forEach { $0.leaveShell() }
        guard let needs else { return }
        func box(_ title: String, _ hosts: [String], why: String, _ ticked: ReferenceWritableKeyPath<AttachNeedsList, Bool>) {
            guard !hosts.isEmpty else { return }
            let box = OpticalCheck("\(title) \(hosts.joined(separator: ", "))", why: why, isOn: self[keyPath: ticked])
            box.onPress = { [weak self, weak box] in
                self?[keyPath: ticked].toggle()
                box?.isOn.toggle()
            }
            column.addArrangedSubview(box)
        }
        box(DesignCopy.Hosts.attachAllow, needs.allow, why: DesignCopy.Hosts.attachAllowWhy, \.allows)
        box(DesignCopy.Hosts.attachRead, needs.read, why: DesignCopy.Hosts.attachReadWhy, \.reads)
        if needs.closed {
            let words = OpticalLabel(DesignCopy.Hosts.attachClosed, size: Plex.Size.small, lines: 0)
            column.addArrangedSubview(Pane(Stack.led(by: Glyph("lock", .amberText), [words]), on: .flat(.amberWash)))
        }
    }
}
