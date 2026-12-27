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
    private let bridge: PresenterBridge
    private let windowState: WindowState?
    private let shell: ShellState
    private let host: DockHost
    private let explicitServer: HostID?
    private let isReadableByRoot: @MainActor () -> Bool

    private let back: OpticalButton
    private let count = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small)
    private let add = OpticalButton("Add", symbol: "plus", compact: true, id: RavineAccessibilityID.panelSecretsAdd)
    private let disclosure = OpticalLabel("", size: Plex.Size.small, lines: 0)
    private let disclosureBar = Pane(background: .amberWash)
    private let form: AddSecretForm
    private let reading = OpticalLabel("", .ink2, size: Plex.Size.small)
    private let readingRow: Stack
    private let none = OpticalLabel("No secrets yet.", .ink3, size: Plex.Size.small)
    private let lines = Stack.column(spacing: 0)
    private let ghosts = DockGhosts()

    /// The add form or one delete's confirmation, never both.
    private var mode = SecretsInlineMode.none { didSet { if mode != oldValue { needsUpdateConstraints = true } } }
    private var history = DockLast<String?>()

    private var server: HostID { explicitServer ?? windowState?.host ?? bridge.shownHost ?? .local }

    /// `returnsToBoundary` puts a way back to the boundary dock it was opened from. `isReadableByRoot` is
    /// whether root of the server the secrets are on can read them.
    init(
        bridge: PresenterBridge, window: WindowState? = nil, shell: ShellState, host: DockHost,
        server: HostID? = nil, returnsToBoundary: Bool = false,
        isReadableByRoot: @escaping @MainActor () -> Bool = { false }
    ) {
        self.bridge = bridge
        self.windowState = window
        self.shell = shell
        self.host = host
        self.explicitServer = server
        self.isReadableByRoot = isReadableByRoot
        let resolvedServer = server ?? window?.host ?? bridge.shownHost ?? .local
        back = OpticalButton("Boundary", symbol: "chevron.left", style: .subtle, compact: true, tip: "Back to Boundary") {
            shell.returnFromSecrets(for: host)
        }
        form = AddSecretForm(bridge, server: resolvedServer, window: window)
        readingRow = Stack.row([Spinner(size: 11), reading])
        super.init(background: .e2)
        setGroup(RavineAccessibilityID.dockSecrets, label: "Secrets")

        back.isHidden = !returnsToBoundary
        back.widthAnchor.constraint(lessThanOrEqualToConstant: 130).isActive = true
        let title = OpticalLabel("Secrets", weight: .semibold).holding()
        let close = OpticalButton(
            symbol: "xmark", style: .subtle, compact: true, id: RavineAccessibilityID.panelSecretsClose, tip: "Close"
        ) { shell.closeDock(for: host) }

        disclosure.setAccessibilityIdentifier(RavineAccessibilityID.secretsRootDisclosure)
        disclosureBar.pin(Stack.led(by: Glyph("exclamationmark.triangle", .amberText), [disclosure]), x: 14, y: 8)

        add.onPress = { [weak self] in self?.toggleAdd() }
        form.onEdit = { [weak self] in self?.needsUpdateConstraints = true }
        form.onCancel = { [weak self] in self?.closeAdd() }
        // The form stands over the list and does not scroll with it.
        layOut(
            header: Stack.bar([back, Stack.row([title, count], spacing: 6)], [add, close]), pinned: [disclosureBar, form],
            body: Stack.column([readingRow, none, lines, ghosts], spacing: 6))
    }

    convenience init(
        _ model: ShellModel, host: DockHost, returnsToBoundary: Bool = false,
        isReadableByRoot: @escaping @MainActor () -> Bool = { false }
    ) {
        self.init(
            bridge: model.bridge, window: model.window, shell: model.shell, host: host,
            server: model.host, returnsToBoundary: returnsToBoundary, isReadableByRoot: isReadableByRoot)
    }

    isolated deinit {
        PresenterDockAsks.clear(owner: self, bridge: bridge, window: windowState, host: server)
    }

    private struct Secret: Identifiable {
        let row: SecretRow
        var id: UInt64 { row.id }
    }

    override func update() {
        let server = server, state = bridge.projection, now = state?.history, secrets = state?.secrets ?? []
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
        disclosure.text = "Root on \(server.displayName) can read these secrets."

        form.setShown(mode.isAdding)
        if mode.isAdding { form.show(now) }

        readingRow.isHidden = state != nil
        reading.text = bridge.connectionState(on: server).userMessage
        lines.sync(secrets.map(Secret.init), make: { SecretLine($0.row, bridge: bridge, server: server, window: windowState) }, update: { line, item in
            line.onEdit = { [weak self] in self?.needsUpdateConstraints = true }
            line.show(item.row, now, isConfirming: mode.confirmingDelete == item.id) { [weak self] in
                self?.toggleDelete(item.id)
            }
        })
        ghosts.ghosts = bridge.actions.underWay.compactMap { action in
            SecretDockPendingRow(
                action: action, secretName: { id in secrets.first { $0.id == id }?.name },
                computerName: { id in bridge.computerName(id, on: server) }
            ).map { .init(progress: $0.progress, subject: $0.subject) }
        }
        none.isHidden = state == nil || !secrets.isEmpty || !ghosts.ghosts.isEmpty || mode.isAdding

        if window != nil {
            let asks: [PresenterAsk] = mode.isAdding ? [.secrets, .extensions] : [.secrets]
            PresenterDockAsks.set(asks, owner: self, bridge: bridge, window: windowState, host: server)
            KeyViewLoop.refresh(in: window)
        }
    }

    // MARK: What is open

    private func toggleAdd() {
        guard !mode.isAdding else { return closeAdd() }
        guard bridge.projection != nil else { return }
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

    /// Command-Return confirms the delete that is asked for, unless something over the dock has the keys.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.type == .keyDown, event.held == .command, Key.returns.contains(event.keyCode), !event.isARepeat,
              shell.overlay == .none, shell.pendingConfirmation == nil, window?.isCovered == false else { return false }
        return lines.arrangedSubviews.contains { ($0 as? SecretLine)?.confirmDelete() == true }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsUpdateConstraints = true
        if window == nil {
            shell.clearInlineDockEscape(for: host)
            PresenterDockAsks.clear(owner: self, bridge: bridge, window: windowState, host: server)
            form.clear()
        } else {
            shell.registerInlineDockEscape(for: host) { [weak self] in self?.escape() ?? false }
            let asks: [PresenterAsk] = mode.isAdding ? [.secrets, .extensions] : [.secrets]
            PresenterDockAsks.set(asks, owner: self, bridge: bridge, window: windowState, host: server)
        }
    }
}

// MARK: - Adding a secret

/// The form that adds a secret: its name, the hosts it is sent to, and its value, which is never shown.
private final class AddSecretForm: Pane {
    var onEdit: (@MainActor () -> Void)?
    var onCancel: (@MainActor () -> Void)?

    let name = OpticalField("github", id: RavineAccessibilityID.panelSecretsNameField, label: "Name", face: .mono)
    private let bridge: PresenterBridge
    private let server: HostID
    private let windowState: WindowState?
    private let hosts = OpticalField("api.github.com", id: RavineAccessibilityID.panelSecretsHostsField, face: .mono)
    private let pills = DockPills()
    private let value = SecretField(placeholder: "Paste the value", identifier: RavineAccessibilityID.panelSecretsValueField)
    private let presets = OpticalPicker(DesignCopy.Presets.pick, label: DesignCopy.Presets.pick, width: 112)
    private let hint = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.caption, lines: 0)
    private let severalLines = OpticalLabel(DesignCopy.Hosts.secretLines, .carmine, size: Plex.Size.small, lines: 0)
    private let said = OpticalLabel("", size: Plex.Size.small, lines: 0).spreading(1)
    private let submit = OpticalButton("Add secret", symbol: "plus", style: .primary, id: RavineAccessibilityID.panelSecretsSubmitAdd)

    /// The add the form sent, until the form is edited or closed.
    private var sent: Submission?
    /// The template that filled the form, if one did. It never holds a value.
    private var preset: SecretPresetOption?

    init(_ bridge: PresenterBridge, server: HostID, window: WindowState?) {
        self.bridge = bridge
        self.server = server
        self.windowState = window
        super.init(background: .e1)
        hint.isSelectable = true
        let never = OpticalBadge("NEVER SHOWN", tip: "Never shown again"), box = SecretBox(value)
        never.setContentHuggingPriority(.required, for: .horizontal)
        let cancel = OpticalButton("Cancel", id: RavineAccessibilityID.panelSecretsCancelAdd) { [weak self] in self?.onCancel?() }

        func row(_ title: String, _ views: [NSView]) -> Stack {
            let words = OpticalLabel(title, .ink3, size: Plex.Size.small)
            words.fix(width: 86)
            return Stack.led(by: words, height: Metrics.regularHeight, [Stack.column(views, spacing: 4)], spacing: 10)
        }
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
            if let self, !SecretsDock.keepsTemplate(preset, name: typed) { preset = nil }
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
        isHidden = true
    }

    /// Escape in any of its fields closes the form, and what was typed is wiped.
    override func takeEscape() -> Bool {
        onCancel?()
        return true
    }

    /// The secret the form sent is in the engine's state.
    var isDone: Bool { bridge.sent(sent, on: server)?.isDone == true }
    private var isSending: Bool { bridge.sent(sent, on: server)?.isBusy == true }
    private var typedName: String { name.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func edited() {
        if !isSending { sent = nil }
        onEdit?()
    }

    /// Hosts are typed one after the other, split by commas, spaces or new lines.
    private func takeHosts() {
        for host in SecretsDock.splitHosts(hosts.text) where !pills.hosts.contains(host) { pills.hosts.append(host) }
        hosts.text = ""
    }

    /// Empties the form. A secret already sent stays under way in the presenter, and the form no longer
    /// follows it.
    func clear() {
        (sent, preset) = (nil, nil)
        value.clear()
        (name.text, hosts.text, pills.hosts) = ("", "", [])
    }

    func show(_ history: String?) {
        let isSending = isSending, isLive = bridge.connectionState(on: server).isLive, own = bridge.sent(sent, on: server)
        // Busy too while an add of the same name is under way, sent from a form closed since.
        let isBusy = isSending || bridge.actions[.newSecret(name: typedName)] != nil
        (name.isEnabled, hosts.isEnabled, value.isEnabled) = (!isSending, !isSending, !isSending)
        showPresets(!isSending)
        severalLines.isHidden = !value.refusesLines

        let hasHosts = !pills.hosts.isEmpty || !SecretsDock.splitHosts(hosts.text).isEmpty
        submit.isBusy = isBusy
        submit.isEnabled = isBusy || (isLive && !typedName.isEmpty && hasHosts && !value.isEmpty)
        let send: @MainActor () -> Void = { [weak self] in self?.send(history) }
        submit.onPress = send
        value.onSubmit = send
        // What the add sent says comes first: its outcome may be unknown, which being told to connect
        // again would contradict.
        said.text = own?.text ?? (isLive ? "" : bridge.connectionState(on: server).userMessage)
        said.paint = own?.text == nil ? .ink2 : .carmine
    }

    /// `history` is the one the form was drawn in. Every check that can fail is made before the value
    /// leaves its field, the presenter's own among them: a value is taken only to be sent.
    private func send(_ history: String?) {
        takeHosts()
        let name = typedName
        guard let history, bridge.projection?.history == history, bridge.blocked(.newSecret(name: name), on: server) == nil, !isSending,
              !name.isEmpty, !pills.hosts.isEmpty, !value.isEmpty, let bytes = value.takeSecretBytesAndClear()
        else { return onEdit?() ?? () }
        for field in [self.name, hosts] { field.blur() }
        sent.record(bridge.send(.addSecret(name: name, allowedHosts: pills.hosts, value: bytes), on: server, window: windowState, history: history))
        onEdit?()
    }

    /// A template fills the name and the hosts. What was pasted as the value stays the person's.
    private func showPresets(_ isEnabled: Bool) {
        let list = (try? bridge.kept(.extensions, on: server)) ?? LoadState()
        let options = ExtensionPresets.secretOptions(list.value)
        presets.isHidden = options.isEmpty
        presets.isEnabled = isEnabled
        presets.show(options.map { option in
            .init(
                id: "preset.\(option.id)", title: option.template.template, detail: SecretsDock.presetDetail(option),
                isChecked: preset?.id == option.id
            ) { [weak self] in
                guard let self else { return }
                preset = option
                (name.text, hosts.text, pills.hosts) = (option.draft.name, "", option.draft.hosts)
                AppTracer.shared.record(category: .panel, name: "panel.secrets.preset")
                edited()
            }
        }, standing: list.value == nil && list.isLoading ? DesignCopy.Presets.loading : nil)
        hint.say(preset.map { SecretsDock.templateHint($0.draft) })
        value.placeholderAttributedString = NSAttributedString(
            string: preset?.draft.knownPrefix.map { "\($0)…" } ?? "Paste the value",
            attributes: [.foregroundColor: Paint.ink3.color, .font: Plex.sans()])
    }
}

/// The recess around the field of a value: a press anywhere in it puts the keyboard in the field.
private final class SecretBox: Pane {
    private let value: SecretField

    init(_ value: SecretField) {
        self.value = value
        super.init()
        let plate = PlateView(.recessed)
        pin(plate)
        pin(Stack.filled([value]), x: 9, y: 4)
        fix(height: Metrics.regularHeight)
        value.onFocusChange = { plate.isRinged = $0 }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { value.focus() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .iBeam) }
}

// MARK: - One secret

/// One secret: its placeholder to copy, the hosts it is sent to, the computers it is attached to, and the
/// form that attaches it to one more.
private final class SecretLine: Pane {
    var onEdit: (@MainActor () -> Void)? { didSet { attach.onEdit = onEdit } }

    private let bridge: PresenterBridge
    private let server: HostID
    private let windowState: WindowState?
    private let name = OpticalLabel("", face: .mono, size: Plex.Size.small + 0.5, weight: .semibold, cut: .byTruncatingMiddle)
    private let placeholder = OpticalLabel("", .ink2, face: .mono, size: Plex.Size.small - 1, cut: .byTruncatingMiddle)
    private let copy: Pressable
    private let trash = OpticalButton(symbol: "trash", style: .subtle, compact: true, tip: "Delete secret")
    private let sentTo: Stack
    private let hosts = DockPills()
    private let lost = OpticalLabel("", .amberText, size: Plex.Size.small, lines: 0)
    private let attachments = Stack.column(spacing: 0)
    private let attach: AttachForm
    private let notice = OpticalNotice()
    private let question = OpticalLabel("", size: Plex.Size.small, lines: 0).spreading(1)
    private let cancel = OpticalButton("Cancel", compact: true), delete = OpticalButton("Delete", style: .carmine, compact: true)
    private let confirm: Pane
    private let copying = Moment()

    init(_ secret: SecretRow, bridge: PresenterBridge, server: HostID, window: WindowState?) {
        self.bridge = bridge
        self.server = server
        self.windowState = window
        let written = String(format: "ravine-secret-%016llx", secret.id)
        placeholder.text = written
        _ = placeholder.holding(.defaultHigh)
        copy = Pressable(label: "Copy placeholder, \(written)", id: nil, tip: "Copy placeholder", plate: .recessed)
        copy.pin(Stack.filled([placeholder, Stack.gap(), Glyph("doc.on.doc", size: 10)], spacing: 6), x: 8)
        copy.fix(height: Metrics.compactHeight)
        sentTo = Stack.led(by: Glyph("shield"), height: 20, [hosts])
        attach = AttachForm(bridge, host: server, window: window, picks: "Computer", label: "Attach to computer")
        confirm = Pane(Stack.filled([question, cancel, delete]), on: .flat(.carmineWash))
        super.init()
        let head = Stack.filled([Glyph("key.horizontal"), name, trash])
        _ = name.spreading(1)
        pin(Stack.column([
            head, copy, sentTo, lost, attachments, attach, notice, confirm, OpticalDivider(),
        ], spacing: 6), y: 5)
        copy.onPress = { [weak self] in self?.copied(written) }
    }

    private struct Attached: Identifiable {
        let row: AttachmentRow
        var id: UInt64 { row.computer }
    }

    func show(_ secret: SecretRow, _ history: String?, isConfirming: Bool, onToggleDelete: @escaping @MainActor () -> Void) {
        let bridge = bridge, server = server, window = windowState
        let isLive = bridge.connectionState(on: server).isLive, isDeleting = bridge.actions[.secret(secret.id)] != nil
        let rows = bridge.projection?.attachments.filter { $0.secret == secret.id } ?? []
        name.text = secret.name
        trash.isOn = isConfirming
        trash.isBusy = isDeleting
        trash.isEnabled = isLive || isDeleting
        trash.setAccessibilityLabel(isDeleting ? DesignCopy.Progress.deleteSecret : "Delete \(secret.name)")
        trash.onPress = onToggleDelete
        hosts.hosts = secret.hosts
        sentTo.setGroup(nil, label: "Sent only to \(secret.hosts.joined(separator: ", "))")
        let isLost = bridge.secretsWithoutValue(on: server).contains(secret)
        lost.say(isLost ? UserText.secretValueLost([secret.name]) : nil)

        attachments.isHidden = rows.isEmpty
        attachments.sync(rows.map(Attached.init), make: { _ in AttachmentLine() }, update: { line, item in
            let computer = item.row.computer, key = ActionKey.attachment(secret: secret.id, computer: computer)
            let named = bridge.computerName(computer, on: server) ?? "Computer \(computer)"
            line.show(named, item.row.envVar, isBusy: bridge.actions[key] != nil, isLive: isLive, problem: bridge.lastProblem(key, on: server)) {
                bridge.send(.detachSecret(secret: secret.id, computer: computer), on: server, window: window, history: history)
            }
        })

        let peers = window?.peerComputers(in: bridge.projection) ?? bridge.projection?.computers ?? []
        let attached = Set(rows.map(\.computer)), free = peers.filter { !attached.contains($0.id) }
        // One attach of a secret at a time, whoever sent it.
        let isAttaching = bridge.actions.underWay.contains { action in
            guard action.kind == .attachSecret, case .attachment(let id, _) = action.key else { return false }
            return id == secret.id
        }
        attach.show(
            free.map { .init(id: $0.id, title: $0.name, detail: $0.state == .running ? nil : $0.state.title($0.pauseCause)) },
            history: history, hint: hint(for: secret, rows), isBusy: isAttaching, isOffered: !free.isEmpty && !isConfirming
        ) { id in free.first { $0.id == id }.map { (secret, $0) } }
        // The form says why its own attach was not done; one sent before it was drawn is said here.
        notice.text = bridge.lastProblem(.secret(secret.id), on: server) ?? (attach.problem != nil ? nil : free.lazy.compactMap {
            bridge.lastProblem(.attachment(secret: secret.id, computer: $0.id), on: server)
        }.first)

        confirm.setShown(isConfirming)
        question.text = ["Delete secret \(secret.name)?", UserAction.Kind.deleteSecret.consequence].compactMap { $0 }.joined(separator: " ")
        cancel.isEnabled = !isDeleting
        cancel.onPress = onToggleDelete
        delete.isBusy = isDeleting
        delete.isEnabled = isLive || isDeleting
        delete.onPress = { bridge.send(.deleteSecret(secret: secret.id), on: server, window: window, history: history) }
    }

    /// The variable the secret is most often read under, else that of the template it is named after, else
    /// one made of its name.
    private func hint(for secret: SecretRow, _ rows: [AttachmentRow]) -> String {
        let counts = Dictionary(grouping: rows, by: \.envVar).mapValues(\.count)
        let most = counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
        let extList = try? bridge.kept(.extensions, on: server).value
        return most ?? ExtensionPresets.envVar(forSecretNamed: secret.name, in: extList)
            ?? SecretsDock.envVar(named: secret.name)
    }

    /// Says for a moment that the placeholder was copied, in its place.
    private func copied(_ written: String) {
        Clipboard.copy(written)
        copying.show { placeholder.text = "Copied" } then: { [weak self] in self?.placeholder.text = written }
    }

    /// Deletes the secret when that is asked here. Whether it was.
    func confirmDelete() -> Bool { !confirm.isHidden && delete.accessibilityPerformPress() }
}

// MARK: - What is typed

extension SecretsDock {
    /// The extension a template comes from, said to be imported when it is, before a name that the
    /// menu may cut and that the extension chose.
    static func presetDetail(_ option: SecretPresetOption) -> String {
        option.origin == .imported ? "\(DesignCopy.Presets.imported) · \(option.extensionName)" : option.extensionName
    }

    /// Whether the template that filled the form still names it: the name is the template's.
    static func keepsTemplate(_ preset: SecretPresetOption?, name: String) -> Bool {
        guard let preset else { return true }
        return name.trimmingCharacters(in: .whitespacesAndNewlines) == preset.template.template
    }

    /// `Read as ANTHROPIC_API_KEY · Begins with sk-ant-`. The template's places are left out: a secret
    /// has none of its own, and is swapped in at the same places of a request whatever its template.
    static func templateHint(_ draft: PresetSecretDraft) -> String {
        var text = "\(DesignCopy.Presets.envVar) \(draft.envVar)"
        if let prefix = draft.knownPrefix { text += " · \(DesignCopy.Presets.prefix) \(prefix)" }
        return text
    }

    /// Hosts are typed one after the other, split by commas, spaces or new lines.
    static func splitHosts(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { $0.lowercased() }
    }

    /// `STRIPE_KEY` of a secret named `stripe`: a variable the engine takes (`TextKind.envVar`),
    /// whatever the name starts with and however long it is. Names already ending in `_KEY`,
    /// `_TOKEN`, `_SECRET`, or `_PASSWORD` are not double-suffixed.
    static func envVar(named name: String) -> String {
        let letters = name.uppercased().map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : "_"
        }
        let start = letters.first?.isNumber == false ? "" : "_"
        let base = start + String(letters)
        let alreadySuffixed = ["_KEY", "_TOKEN", "_SECRET", "_PASSWORD"].contains { suffix in
            base.hasSuffix(suffix) && base.dropLast(suffix.count).contains { $0.isLetter || $0.isNumber }
        }
        if alreadySuffixed {
            return String(base.prefix(AttachNeeds.envVarMax))
        }
        let suffix = "_KEY"
        return base.prefix(AttachNeeds.envVarMax - suffix.count) + suffix
    }
}
