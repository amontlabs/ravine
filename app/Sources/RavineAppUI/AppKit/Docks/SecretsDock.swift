import AppKit
import RavineAppCore
import RavineClient

// The value of a secret is typed only into `SecretField`, and leaves it only as `SecretBytes`, straight
// into the action that sends it. Nothing here holds it as text. What a computer is shown is its
// placeholder, `ravine-secret-<id>`.
//
// The list changes only when the engine's state does (`app-shows-only-real-states`). What was sent and is
// not done is read from the store, so a dock closed and opened again shows the same.

/// Every secret the engine holds and what each is attached to, in the dock at the right of the window.
final class SecretsDock: Pane {
    private let store: RavineStore
    private let shell: ShellState
    private let host: DockHost
    private let isReadableByRoot: @MainActor () -> Bool

    private let back: OpticalButton
    private let count = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small)
    private let add = OpticalButton("Add", symbol: "plus", compact: true, id: RavineAccessibilityID.panelSecretsAdd)
    private let disclosure = OpticalLabel("", size: Plex.Size.small, lines: 0)
    private let disclosureBar = NSView()
    private let form: AddSecretForm
    private let reading = OpticalLabel("", .ink2, size: Plex.Size.small)
    private let readingRow: Stack
    private let none = OpticalLabel("No secrets yet.", .ink3, size: Plex.Size.small)
    private let lines = Stack.column(spacing: 0)
    private let ghosts = DockGhosts()

    /// The add form or one delete's confirmation, never both.
    private var mode = SecretsInlineMode.none { didSet { if mode != oldValue { needsUpdateConstraints = true } } }
    private var history = DockLast<String?>()
    private var reads = DockLast<WorkspaceReload<Bool>>()

    /// `returnsToBoundary` puts a way back to the boundary dock it was opened from. `isReadableByRoot` is
    /// whether root of the server the secrets are on can read them.
    init(
        store: RavineStore, shell: ShellState, host: DockHost, returnsToBoundary: Bool = false,
        isReadableByRoot: @escaping @MainActor () -> Bool = { false }
    ) {
        self.store = store
        self.shell = shell
        self.host = host
        self.isReadableByRoot = isReadableByRoot
        back = OpticalButton("Boundary", symbol: "chevron.left", style: .subtle, compact: true, tip: "Back to Boundary") {
            shell.returnFromSecrets(for: host)
        }
        form = AddSecretForm(store)
        readingRow = Stack.row([Spinner(size: 11), reading])
        super.init(background: .e2)
        setGroup(RavineAccessibilityID.dockSecrets, label: "Secrets")

        back.isHidden = !returnsToBoundary
        back.widthAnchor.constraint(lessThanOrEqualToConstant: 130).isActive = true
        let title = OpticalLabel("Secrets", weight: .semibold)
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        let close = OpticalButton(
            symbol: "xmark", style: .subtle, compact: true, id: RavineAccessibilityID.panelSecretsClose, tip: "Close"
        ) { shell.closeDock(for: host) }

        disclosure.setAccessibilityIdentifier(RavineAccessibilityID.secretsRootDisclosure)
        let warning = Stack.filled([DockLead(Glyph("exclamationmark.triangle", .amberText), height: 16), disclosure])
        warning.alignment = .top
        disclosureBar.pin(PlateView(.flat(.amberWash), radius: 0))
        disclosureBar.pin(warning, x: 14, y: 8)

        add.onPress = { [weak self] in self?.toggleAdd() }
        form.onEdit = { [weak self] in self?.needsUpdateConstraints = true }
        form.onCancel = { [weak self] in self?.closeAdd() }
        // The form stands over the list and does not scroll with it.
        layOut(
            header: Stack.bar([back, Stack.row([title, count], spacing: 6)], [add, close]), pinned: [disclosureBar, form],
            body: Stack.column([readingRow, none, lines, ghosts], spacing: 6))
    }

    private struct Secret: Identifiable {
        let row: SecretRow
        var id: UInt64 { row.id }
    }

    override func update() {
        let state = store.projection, now = state?.history, secrets = state?.secrets ?? []
        // A confirmation or a form of another history is about a secret that may no longer be the same.
        if history.isNew(now) {
            mode.historyChanged()
            if mode.isAdding { closeAdd() }
        }
        if mode.isAdding, form.isDone { closeAdd() }
        mode.keepOnly(secrets: Set(secrets.map(\.id)))

        if case .computer(let id) = host { back.title = state?.computer(id)?.name ?? "Boundary" }
        back.setAccessibilityLabel("Back to \(back.title) Boundary")
        count.text = "\(secrets.count)"
        add.isEnabled = state != nil
        add.isOn = mode.isAdding
        disclosureBar.isHidden = !isReadableByRoot()
        disclosure.text = "Root on \(store.host.displayName) can read these secrets."

        form.setShown(mode.isAdding)
        if mode.isAdding { form.show(now) }

        readingRow.isHidden = state != nil
        reading.text = store.connectionState.userMessage
        lines.sync(secrets.map(Secret.init), make: { SecretLine($0.row, store: store) }, update: { line, item in
            line.onEdit = { [weak self] in self?.needsUpdateConstraints = true }
            line.show(item.row, now, isConfirming: mode.confirmingDelete == item.id) { [weak self] in
                self?.toggleDelete(item.id)
            }
        })
        ghosts.ghosts = store.actions.underWay.compactMap { action in
            SecretDockPendingRow(
                action: action, secretName: { id in secrets.first { $0.id == id }?.name }, computerName: store.computerName
            ).map { .init(progress: $0.progress, subject: $0.subject) }
        }
        none.isHidden = state == nil || !secrets.isEmpty || !ghosts.ghosts.isEmpty || mode.isAdding

        // The secrets are read on each connection, and the templates of the form while it is open.
        let reload = WorkspaceReload(id: mode.isAdding, store: store)
        if window != nil, reads.isNew(reload), reload.isLive {
            Task { [store] in
                await store.loadSecrets()
                if reload.id { await store.loadExtensions() }
            }
        }
    }

    // MARK: What is open

    private func toggleAdd() {
        guard !mode.isAdding else { return closeAdd() }
        guard store.projection != nil else { return }
        mode = .adding
        AppTracer.shared.record(category: .panel, name: "panel.secrets.startAdd")
        update()
        layoutSubtreeIfNeeded()
        form.name.focus()
    }

    private func closeAdd() {
        mode.closeAdd()
        form.clear()
        AppTracer.shared.record(category: .panel, name: "panel.secrets.cancelAdd")
    }

    /// Asks to confirm the delete of secret `id`, or stops asking. The add form closes, and what was typed
    /// in it is wiped.
    private func toggleDelete(_ id: UInt64) {
        if mode.isAdding { closeAdd() }
        mode.toggleDelete(id)
    }

    /// Closes what is open in the dock. Whether something was: Escape then closes the dock itself.
    private func escape() -> Bool {
        let step = mode.escape()
        if step == .close { return false }
        if step == .cancelAdd { form.clear() }
        AppTracer.shared.record(category: .panel, name: "panel.escape.secrets", fields: ["step": step.rawValue])
        return true
    }

    /// Escape in the field of the value, which leaves the key to what is around it.
    override func cancelOperation(_ sender: Any?) { shell.unwindEscape(in: store) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsUpdateConstraints = true
        if window == nil {
            shell.clearInlineDockEscape(for: host)
            form.clear()
        } else {
            shell.registerInlineDockEscape(for: host) { [weak self] in self?.escape() ?? false }
        }
    }
}

// MARK: - Adding a secret

/// The form that adds a secret: its name, the hosts it is sent to, and its value, which is never shown.
private final class AddSecretForm: Pane {
    var onEdit: (@MainActor () -> Void)?
    var onCancel: (@MainActor () -> Void)?

    let name = OpticalField("github", id: RavineAccessibilityID.panelSecretsNameField, label: "Name", face: .mono)
    private let store: RavineStore
    private let hosts = OpticalField("api.github.com", id: RavineAccessibilityID.panelSecretsHostsField, face: .mono)
    private let pills = DockPills(width: 236)
    private let value = SecretField(placeholder: "Paste the value", identifier: RavineAccessibilityID.panelSecretsValueField)
    private let presets = DockPicker(DesignCopy.Presets.pick, label: DesignCopy.Presets.pick, width: 112)
    private let hint = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.caption, lines: 0)
    private let severalLines = OpticalLabel(DesignCopy.Hosts.secretLines, .carmine, size: Plex.Size.small, lines: 0)
    private let said = OpticalLabel("", size: Plex.Size.small, lines: 0)
    private let submit = OpticalButton("Add secret", symbol: "plus", style: .primary, id: RavineAccessibilityID.panelSecretsSubmitAdd)

    /// The add the form sent, until the form is edited or closed.
    private var sent: Submission?
    /// The template that filled the form, if one did. It never holds a value.
    private var preset: SecretPresetOption?

    init(_ store: RavineStore) {
        self.store = store
        super.init(background: .e1)
        hint.isSelectable = true
        let plate = PlateView(.recessed), box = NSView()
        box.pin(plate)
        box.pin(Stack.filled([value]), x: 9, y: 4)
        box.fix(height: Metrics.regularHeight)
        let never = OpticalBadge("NEVER SHOWN")
        never.toolTip = "Never shown again"
        never.setContentHuggingPriority(.required, for: .horizontal)
        let cancel = OpticalButton("Cancel", id: RavineAccessibilityID.panelSecretsCancelAdd) { [weak self] in self?.onCancel?() }

        func row(_ title: String, _ views: [NSView]) -> Stack {
            let words = OpticalLabel(title, .ink3, size: Plex.Size.small)
            words.fix(width: 86)
            let row = Stack.filled([DockLead(words, height: Metrics.regularHeight), Stack.column(views, spacing: 4)], spacing: 10)
            row.alignment = .top
            return row
        }
        said.setContentHuggingPriority(.init(1), for: .horizontal)
        pin(Stack.column([
            DockTitle("Add secret", trailing: [presets]), row("Name", [name]), row("Allowed hosts", [pills, hosts, hint]),
            row("Secret value", [Stack.filled([box, never]), severalLines]), Stack.filled([said, cancel, submit]),
        ], spacing: 8), x: 14, y: 12)

        pills.onRemove = { [weak self] host in
            self?.pills.hosts.removeAll { $0 == host }
            self?.edited()
        }
        name.onChange = { [weak self] typed in
            // A name edited away from the template's is no longer the template's.
            if let self, !SecretsDockContent.keepsTemplate(preset, name: typed) { preset = nil }
            self?.edited()
        }
        name.onSubmit = { [weak self] in self?.hosts.focus() }
        hosts.onChange = { [weak self] typed in
            if typed.contains(where: { $0 == "," || $0.isWhitespace }) { self?.takeHosts() }
            self?.edited()
        }
        hosts.onSubmit = { [weak self] in
            self?.takeHosts()
            self?.edited()
        }
        hosts.onDeleteWhenEmpty = { [weak self] in
            _ = self?.pills.hosts.popLast()
            self?.edited()
        }
        value.onChange = { [weak self] in self?.edited() }
        value.onFocusChange = { plate.isRinged = $0 }
        isHidden = true
    }

    /// The secret the form sent is in the engine's state.
    var isDone: Bool { store.sent(sent)?.isDone == true }
    private var isSending: Bool { store.sent(sent)?.isBusy == true }
    private var typedName: String { name.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func edited() {
        if !isSending { sent = nil }
        onEdit?()
    }

    /// Hosts are typed one after the other, split by commas, spaces or new lines.
    private func takeHosts() {
        for host in SecretsDockContent.splitHosts(hosts.text) where !pills.hosts.contains(host) { pills.hosts.append(host) }
        hosts.text = ""
    }

    /// Empties the form. A secret already sent stays under way in the store, and the form no longer
    /// follows it.
    func clear() {
        (sent, preset) = (nil, nil)
        value.clear()
        (name.text, hosts.text, pills.hosts) = ("", "", [])
    }

    func show(_ history: String?) {
        let isSending = isSending, isLive = store.connectionState.isLive, own = store.sent(sent)
        // Busy too while an add of the same name is under way, sent from a form closed since.
        let isBusy = isSending || store.actions[.newSecret(name: typedName)] != nil
        (name.isEnabled, hosts.isEnabled, value.isEnabled) = (!isSending, !isSending, !isSending)
        showPresets(!isSending)
        severalLines.isHidden = !value.refusesLines

        let hasHosts = !pills.hosts.isEmpty || !SecretsDockContent.splitHosts(hosts.text).isEmpty
        submit.isBusy = isBusy
        submit.isEnabled = isBusy || (isLive && !typedName.isEmpty && hasHosts && !value.isEmpty)
        let send: @MainActor () -> Void = { [weak self] in self?.send(history) }
        submit.onPress = send
        value.onSubmit = send
        // What the add sent says comes first: its outcome may be unknown, which being told to connect
        // again would contradict.
        said.text = own?.text ?? (isLive ? "" : store.connectionState.userMessage)
        said.paint = own?.text == nil ? .ink2 : .carmine
    }

    /// `history` is the one the form was drawn in. Every check that can fail is made before the value
    /// leaves its field, the store's own among them: a value is taken only to be sent.
    private func send(_ history: String?) {
        takeHosts()
        let name = typedName
        guard let history, store.projection?.history == history, store.blocked(.newSecret(name: name)) == nil, !isSending,
              !name.isEmpty, !pills.hosts.isEmpty, !value.isEmpty, let bytes = value.takeSecretBytesAndClear()
        else { return onEdit?() ?? () }
        for field in [self.name, hosts] { field.blur() }
        sent.record(store.submit(.addSecret(name: name, allowedHosts: pills.hosts, value: bytes), history: history))
        onEdit?()
    }

    /// A template fills the name and the hosts. What was pasted as the value stays the person's.
    private func showPresets(_ isEnabled: Bool) {
        let list = store.extensionList
        presets.isEnabled = isEnabled
        presets.show(ExtensionPresets.secretOptions(list.value).map { option in
            .init(
                id: "preset.\(option.id)", title: option.template.template, detail: SecretsDockContent.presetDetail(option),
                isChecked: preset?.id == option.id
            ) { [weak self] in
                guard let self else { return }
                preset = option
                (name.text, hosts.text, pills.hosts) = (option.draft.name, "", option.draft.hosts)
                AppTracer.shared.record(category: .panel, name: "panel.secrets.preset")
                edited()
            }
        }, standing: list.value == nil && list.isLoading ? DesignCopy.Presets.loading : nil)
        hint.isHidden = preset == nil
        hint.text = preset.map { SecretsDockContent.templateHint($0.draft) } ?? ""
        value.placeholderAttributedString = NSAttributedString(
            string: preset?.draft.knownPrefix.map { "\($0)…" } ?? "Paste the value",
            attributes: [.foregroundColor: Paint.ink3.color, .font: Plex.sans()])
    }
}

// MARK: - One secret

/// One secret: its placeholder to copy, the hosts it is sent to, the computers it is attached to, and the
/// form that attaches it to one more.
private final class SecretLine: NSView {
    var onEdit: (@MainActor () -> Void)? { didSet { attach.onEdit = onEdit } }

    private let store: RavineStore
    private let name = OpticalLabel("", face: .mono, size: Plex.Size.small + 0.5, weight: .semibold, cut: .byTruncatingMiddle)
    private let placeholder = OpticalLabel("", .ink2, face: .mono, size: Plex.Size.small - 1, cut: .byTruncatingMiddle)
    private let copy: Pressable
    private let trash = OpticalButton(symbol: "trash", style: .subtle, compact: true, tip: "Delete secret")
    private let sentTo: Stack
    private let hosts = DockPills(width: 300)
    private let lost = OpticalLabel("", .amberText, size: Plex.Size.small, lines: 0)
    private let attachments = Stack.column(spacing: 0)
    private let attach: AttachForm
    private let notice = DockNotice()
    private let question = OpticalLabel("", size: Plex.Size.small, lines: 0)
    private let cancel = OpticalButton("Cancel", compact: true), delete = OpticalButton("Delete", style: .carmine, compact: true)
    private let confirm: DockCard
    private var copying: Task<Void, Never>?

    init(_ secret: SecretRow, store: RavineStore) {
        self.store = store
        let written = String(format: "ravine-secret-%016llx", secret.id)
        placeholder.text = written
        copy = Pressable(label: "Copy placeholder, \(written)", id: nil, tip: "Copy placeholder", plate: .recessed)
        copy.pin(Stack.filled([placeholder, Glyph("doc.on.doc", size: 10)], spacing: 5), x: 7)
        copy.fix(width: 158, height: Metrics.compactHeight)
        sentTo = Stack.filled([DockLead(Glyph("shield"), height: 20), hosts])
        sentTo.alignment = .top
        attach = AttachForm(store, picks: "Computer", label: "Attach to computer")
        question.setContentHuggingPriority(.init(1), for: .horizontal)
        confirm = DockCard(Stack.filled([question, cancel, delete]), .carmineWash)
        super.init(frame: .zero)
        let head = Stack.filled([Glyph("key.horizontal"), name, copy, trash])
        name.setContentHuggingPriority(.init(1), for: .horizontal)
        pin(Stack.column([
            head, sentTo, lost, attachments, attach, notice, confirm, OpticalDivider(),
        ], spacing: 8), y: 5)
        copy.onPress = { [weak self] in self?.copied(written) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private struct Attached: Identifiable {
        let row: AttachmentRow
        var id: UInt64 { row.computer }
    }

    func show(_ secret: SecretRow, _ history: String?, isConfirming: Bool, onToggleDelete: @escaping @MainActor () -> Void) {
        let store = store, isLive = store.connectionState.isLive, isDeleting = store.actions[.secret(secret.id)] != nil
        let rows = store.projection?.attachments.filter { $0.secret == secret.id } ?? []
        name.text = secret.name
        trash.isOn = isConfirming
        trash.isBusy = isDeleting
        trash.isEnabled = isLive || isDeleting
        trash.setAccessibilityLabel(isDeleting ? DesignCopy.Progress.deleteSecret : "Delete \(secret.name)")
        trash.onPress = onToggleDelete
        hosts.hosts = secret.hosts
        sentTo.setGroup(nil, label: "Sent only to \(secret.hosts.joined(separator: ", "))")
        let isLost = store.secretsWithoutValue.contains(secret)
        lost.text = isLost ? UserText.secretValueLost([secret.name]) : ""
        lost.isHidden = !isLost

        attachments.isHidden = rows.isEmpty
        attachments.sync(rows.map(Attached.init), make: { _ in AttachmentLine() }, update: { line, item in
            let computer = item.row.computer, key = ActionKey.attachment(secret: secret.id, computer: computer)
            let named = store.projection?.computer(computer)?.name
                ?? store.fleetSummary.computers.first { $0.id == computer }?.name ?? "Computer \(computer)"
            line.show(named, item.row.envVar, isBusy: store.actions[key] != nil, isLive: isLive, problem: store.lastProblem(key)) {
                store.submit(.detachSecret(secret: secret.id, computer: computer), history: history)
            }
        })

        let attached = Set(rows.map(\.computer)), free = store.peerComputers.filter { !attached.contains($0.id) }
        // One attach of a secret at a time, whoever sent it.
        let isAttaching = store.actions.underWay.contains { action in
            guard action.kind == .attachSecret, case .attachment(let id, _) = action.key else { return false }
            return id == secret.id
        }
        attach.show(
            free.map { .init(id: $0.id, title: $0.name, detail: $0.state == .running ? nil : $0.state.title($0.pauseCause)) },
            history: history, hint: hint(for: secret, rows), isBusy: isAttaching, isOffered: !free.isEmpty && !isConfirming
        ) { id in free.first { $0.id == id }.map { (secret, $0) } }
        // The form says why its own attach was not done; one sent before it was drawn is said here.
        notice.text = store.lastProblem(.secret(secret.id)) ?? (attach.problem != nil ? nil : free.lazy.compactMap {
            store.lastProblem(.attachment(secret: secret.id, computer: $0.id))
        }.first)

        confirm.isHidden = !isConfirming
        question.text = ["Delete secret \(secret.name)?", UserAction.Kind.deleteSecret.consequence].compactMap { $0 }.joined(separator: " ")
        cancel.isEnabled = !isDeleting
        cancel.onPress = onToggleDelete
        delete.isBusy = isDeleting
        delete.isEnabled = isLive || isDeleting
        delete.onPress = { store.submit(.deleteSecret(secret: secret.id), history: history) }
    }

    /// The variable the secret is most often read under, else that of the template it is named after, else
    /// one made of its name.
    private func hint(for secret: SecretRow, _ rows: [AttachmentRow]) -> String {
        let counts = Dictionary(grouping: rows, by: \.envVar).mapValues(\.count)
        let most = counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
        return most ?? ExtensionPresets.envVar(forSecretNamed: secret.name, in: store.extensionList.value)
            ?? SecretRowView.envVar(named: secret.name)
    }

    /// Says for a moment that the placeholder was copied, in its place.
    private func copied(_ written: String) {
        Clipboard.copy(written)
        placeholder.text = "Copied"
        copying?.cancel()
        copying = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { self?.placeholder.text = written }
        }
    }

    /// Command Return confirms the delete that is asked for.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.type == .keyDown, !event.isARepeat, event.keyCode == 36 || event.keyCode == 76, modifiers == .command,
              !confirm.isHidden, !isHiddenOrHasHiddenAncestor else { return false }
        return delete.accessibilityPerformPress()
    }
}
