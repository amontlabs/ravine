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
        form = AttachForm(source.store, picks: "Secret", label: "Secret")
        super.init(source)
        [title, none, lines, ghosts, form].forEach(content.addArrangedSubview)
        form.onEdit = { [weak self] in self?.needsUpdateConstraints = true }
    }

    private struct Attached: Identifiable {
        let row: AttachmentRow
        var id: UInt64 { row.secret }
    }

    override func show(_ computer: ComputerRow, _ history: String?) {
        let store = source.store, underWay = source.ghosts(of: computer)
        let secrets = store.projection?.secrets ?? []
        let attachments = (store.projection?.attachments ?? []).filter { $0.computer == computer.id }
        let attached = Set(attachments.map(\.secret)), attaching = Set(underWay.attaching.map(\.secretId))
        let name = { (id: UInt64) in secrets.first { $0.id == id }?.name ?? "#\(id)" }

        title.count = attachments.count
        lines.sync(attachments.map(Attached.init), make: { _ in AttachmentLine() }, update: { line, item in
            let secret = item.row.secret, key = ActionKey.attachment(secret: secret, computer: computer.id)
            line.show(
                name(secret), item.row.envVar, isBusy: store.actions[key] != nil, isLive: source.isLive, problem: store.lastProblem(key)
            ) {
                store.submit(.detachSecret(secret: secret, computer: computer.id), history: history)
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
final class AttachmentLine: NSView {
    private let name = OpticalLabel("", face: .mono, size: Plex.Size.small, cut: .byTruncatingMiddle)
    private let variable = OpticalLabel("", face: .mono, size: Plex.Size.small, cut: .byTruncatingMiddle)
    private let detach = OpticalButton("Detach", style: .subtle, compact: true)
    private let notice = DockNotice()

    init() {
        super.init(frame: .zero)
        variable.isSelectable = true
        let arrow = OpticalLabel("→", .ink3, face: .mono, size: Plex.Size.caption)
        arrow.setContentCompressionResistancePriority(.required, for: .horizontal)
        pin(Stack.column([DockRow([Stack.row([name, arrow, variable], spacing: 5)], [detach]), notice], spacing: 0))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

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
final class AttachForm: NSView {
    struct Choice {
        let id: UInt64
        let title: String
        var detail: String?
    }

    /// Something was picked, ticked, typed or sent: the pane that holds the form writes it again.
    var onEdit: (@MainActor () -> Void)?
    /// Why the attach was not done, as the form says it.
    var problem: String? { notice.text }

    private let store: RavineStore
    private let picker: DockPicker
    private let variable = OpticalField("ENV_VAR", face: .mono).leavingOnEscape()
    private let attach = OpticalButton("Attach")
    private let row: Stack
    private let needs = AttachNeedsList()
    private let steps = DockGhosts()
    private let notice = DockNotice()

    /// What is picked, read only in the history it was picked in: the next one numbers others the same.
    private var picked = HistoryPick<UInt64>()
    /// The steps the form sent, until it is edited.
    private var sent: SequenceID?
    private var history = DockLast<String?>()

    init(_ store: RavineStore, picks: String, label: String) {
        self.store = store
        picker = DockPicker(picks, label: label, width: 112)
        row = Stack.filled([picker, variable, attach])
        super.init(frame: .zero)
        pin(Stack.column([steps, row, needs, notice], spacing: 6))
        variable.onChange = { [weak self] _ in self?.edited() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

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

    /// Whether the steps the form sent are under way.
    var isSending: Bool { sent.flatMap { store.sequences[$0] }?.isBusy == true }

    /// Lists `choices`. `isBusy` is for another attach under way that takes this one's place, and
    /// `isOffered` for whether there is something to attach. What was picked and typed stays until the
    /// secret is attached: a refusal leaves it to be corrected.
    func show(
        _ choices: [Choice], history: String?, hint: String, isBusy: Bool = false, isOffered: Bool = true,
        pair: (UInt64) -> (secret: SecretRow, computer: ComputerRow)?
    ) {
        let isBusy = isBusy || isSending
        let wasTaken = picked.value(in: history).map { id in !isBusy && !choices.contains { $0.id == id } } ?? false
        if self.history.isNew(history) || sent.flatMap({ store.sequences[$0] })?.isDone == true || wasTaken { clear() }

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
        needs.show(chosen.map { AttachNeeds(secret: $0.secret, computer: $0.computer, rules: store.projection?.rules ?? []) })
        variable.placeholder = hint
        picker.isEnabled = !isBusy
        variable.isEnabled = !isBusy
        attach.isBusy = isBusy
        attach.isEnabled = isBusy || (chosen != nil && !typed.isEmpty && store.connectionState.isLive)
        let send: @MainActor () -> Void = { [weak self] in
            guard let self, attach.takesPresses, let chosen else { return }
            variable.blur()
            sent = store.submitAttach(
                secret: chosen.secret.id, computer: chosen.computer.id, envVar: typed, allow: needs.allows, read: needs.reads,
                history: history)
            onEdit?()
        }
        attach.onPress = send
        variable.onSubmit = send

        let sequence = sent.flatMap { store.sequences[$0] }
        // What was ticked is sent first, one step at a time, in the place the secret will take.
        steps.ghosts = sequence?.current.flatMap {
            $0.kind == .attachSecret ? nil : [.init(progress: $0.kind.progressText, subject: $0.key.subject)]
        } ?? []
        notice.text = store.text(of: sequence)
        row.setShown(isOffered)
        if !isOffered { needs.isHidden = true }
        setShown(isOffered || !steps.isHidden || !notice.isHidden)
    }

    private var typed: String { variable.text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// What attaching needs that the computer does not have yet: a box for each thing to turn on, and a word
/// on a closed network. Every box starts unticked, and what is unticked is not turned on.
final class AttachNeedsList: NSView {
    private(set) var allows = false
    private(set) var reads = false
    private var needs: AttachNeeds?
    private let column = Stack.column(spacing: 6)

    init() {
        super.init(frame: .zero)
        pin(column)
        isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func untick() {
        (allows, reads, needs) = (false, false, nil)
    }

    func show(_ needs: AttachNeeds?) {
        isHidden = needs?.isEmpty ?? true
        guard needs != self.needs else { return }
        self.needs = needs
        column.arrangedSubviews.forEach { $0.removeFromSuperview() }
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
            let line = Stack.filled([DockLead(Glyph("lock", .amberText), height: 16), words], spacing: 8)
            line.alignment = .top
            column.addArrangedSubview(DockCard(line, .amberWash))
        }
    }
}
