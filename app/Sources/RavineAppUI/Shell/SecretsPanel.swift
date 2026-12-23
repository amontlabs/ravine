import RavineAppCore
import RavineClient
import SwiftUI

// A secret's value is typed only into `SecureSecretField` and leaves it only as `SecretBytes`,
// straight into the action that sends it. No view of this file holds it in a `String`, in
// `@State` or in a notice; what a computer is shown is its placeholder, `ravine-secret-<id>`.
//
// Each button that sends an action stays busy for as long as the store holds an action under
// way on its key, its outcome unknown included, read from `RavineStore.actions`: a panel closed and
// opened again shows the same. The list changes only when the engine's state does
// (`app-shows-only-real-states`). Why the last action on a key was not done is said beside it.

/// Secrets and their attachments on the current stage.
struct SecretsDockContent: View {
    let store: RavineStore
    let shell: ShellState
    let host: DockHost
    var backToComputer: String?

    @State private var secretHandle = SecretInputHandle()
    /// The add form or one delete's confirmation, never both.
    @State private var mode = SecretsInlineMode.none
    @State private var addHistory: String?
    @State private var newName = ""
    @State private var hostDraft = ""
    @State private var hosts: [String] = []
    /// The add the form sent, until the form is edited, cancelled or closed.
    @State private var mine: Submission?
    /// The secret template that filled the form, if one did: its name and hosts were put in the
    /// fields, which stay editable, and its variable and beginning are shown under them.
    /// It never holds a value.
    @State private var preset: SecretPresetOption?
    @FocusState private var addNameFocused: Bool
    @FocusState private var hostsFieldFocused: Bool
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var displayScale

    private var trimmedName: String {
        newName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The form's own add is under way: what it sent stays as it was.
    private var sendingOwn: Bool {
        store.sent(mine)?.isBusy == true
    }

    /// Busy too while an add of the same name is under way, sent from a form that was cancelled
    /// or a panel that has closed since.
    private var addBusy: Bool {
        sendingOwn || store.actions[.newSecret(name: trimmedName)] != nil
    }

    private var canAdd: Bool {
        store.connectionState.isLive && !addBusy && !trimmedName.isEmpty
            && !(hosts.isEmpty && Self.splitHosts(hostDraft).isEmpty) && !secretHandle.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
            ScrollView {
                FleetSecretsDisclosure()
                if mode.isAdding {
                    addForm
                    Hairline()
                }
                content
            }
            .workspaceHardScrollTop()
        }
        .background(palette.e2)
        .onAppear {
            secretHandle.onSubmit = { addSecret() }
            shell.registerInlineDockEscape(for: host) { handleInlineEscape() }
        }
        .task(id: store.connectionState.isLive) {
            if store.connectionState.isLive { await store.loadSecrets() }
        }
        .onDisappear {
            shell.clearInlineDockEscape(for: host)
            mine = nil
            secretHandle.onSubmit = nil
            secretHandle.clear()
        }
        .onChange(of: host) { oldHost, newHost in
            shell.clearInlineDockEscape(for: oldHost)
            shell.registerInlineDockEscape(for: newHost) { handleInlineEscape() }
        }
        .onExitCommand {
            if !handleInlineEscape() {
                shell.unwindEscape(in: store)
            }
        }
        .onChange(of: store.projection?.secrets) { _, _ in
            mode.keepOnly(secrets: Set(store.projection?.secrets.map(\.id) ?? []))
        }
        .onChange(of: store.projection?.history) { _, _ in
            mode.historyChanged()
            if mode.isAdding { cancelAdd() }
        }
        // Done once the state shown holds the secret: the form closes. Anything else leaves it
        // open with the name and hosts typed, and says why; the value left its field when it
        // was sent.
        .onChange(of: store.sent(mine)?.isDone == true) { _, done in
            if done { cancelAdd() }
        }
        // An edit of the form clears what it said of the add before.
        .onChange(of: newName) {
            if !sendingOwn { mine = nil }
            // A name edited away from the template's is no longer the template's: its variable
            // and beginning are not said under it.
            if !Self.keepsTemplate(preset, name: newName) { preset = nil }
        }
        .onChange(of: hosts) { if !sendingOwn { mine = nil } }
        .onChange(of: hostDraft) { if !sendingOwn { mine = nil } }
        .onChange(of: secretHandle.characterCount) { if !sendingOwn { mine = nil } }
        .onChange(of: mode) { oldMode, newMode in
            if (oldMode.isAdding && !newMode.isAdding) || (oldMode.confirmingDelete == nil && newMode.confirmingDelete != nil) {
                ShellState.releaseFocusOfClosedForm()
            }
        }
        .ravineAnimation(Motion.select, value: mode.isAdding)
    }

    // MARK: Parts

    private var header: some View {
        let count = store.projection?.secrets.count ?? 0
        return HStack(spacing: 8) {
            if let backToComputer {
                SecretsBackButton(title: backToComputer) {
                    shell.returnFromSecrets(for: host)
                }
                .help("Back to Boundary")
                .accessibilityLabel("Back to \(backToComputer) Boundary")
            }
            HStack(spacing: 6) {
                Text("Secrets")
                    .font(.ravine(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: "\(count)")
                    .font(RavineFonts.monoFont(size: 12))
                    .foregroundStyle(palette.ink3)
            }
            Spacer(minLength: 4)
            ActionButton(title: "Add", symbol: "plus", role: .secondary, size: .compact) {
                if mode.isAdding { cancelAdd() } else { startAdd() }
            }
            .disabled(store.projection == nil)
            .accessibilityIdentifier(RavineAccessibilityID.panelSecretsAdd)
            IconButton(symbol: "xmark", title: "Close", compact: true) {
                shell.closeDock(for: host)
            }
            .accessibilityIdentifier(RavineAccessibilityID.panelSecretsClose)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: Metrics.lensbarHeight)
    }

    private var content: some View {
        let projection = store.projection
        let secrets = projection?.secrets ?? []
        let pending = store.actions.underWay.compactMap { action in
            SecretDockPendingRow(action: action, secretName: { id in secrets.first { $0.id == id }?.name },
                                computerName: store.computerName)
        }

        return LazyVStack(alignment: .leading, spacing: 0) {
            if projection == nil {
                HStack(spacing: 8) {
                    BusySpinner(size: 11, color: palette.ink2)
                    Text(store.connectionState.userMessage)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            } else if secrets.isEmpty, pending.isEmpty, !mode.isAdding {
                Text("No secrets yet.")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            }
            ForEach(secrets, id: \.id) { secret in
                SecretRowView(
                    store: store, secret: secret, isConfirmingDelete: mode.confirmingDelete == secret.id,
                    onToggleDelete: { toggleDelete(secret.id) }, onCancelDelete: { mode.cancelDelete(of: secret.id) })
                Hairline().padding(.horizontal, 14)
            }
            if !pending.isEmpty {
                VStack(spacing: 6) {
                    ForEach(pending) { row in
                        GhostPendingRow(progress: row.progress, subject: row.subject)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 12)
    }

    private var addForm: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let options = ExtensionPresets.secretOptions(store.extensionList.value)
        return VStack(alignment: .leading, spacing: 10) {
            WorkbenchSectionTitle(title: "Add secret") {
                PresetChooser(
                    options: options.map { .init(value: $0.id, title: $0.template.template, detail: Self.presetDetail($0)) },
                    loading: store.extensionList.value == nil && store.extensionList.isLoading,
                    selection: preset?.id
                ) { id in
                    guard let option = options.first(where: { $0.id == id }) else { return }
                    fill(from: option)
                }
                .disabled(sendingOwn)
            }

            VStack(alignment: .leading, spacing: 6) {
                formRow("Name") {
                    RavineTextField(
                        placeholder: "github",
                        text: $newName,
                        fontSize: 12,
                        monospaced: true,
                        externalFocus: $addNameFocused,
                        accessibilityIdentifier: RavineAccessibilityID.panelSecretsNameField
                    ) {
                        hostsFieldFocused = true
                    }
                }

                formRow("Allowed hosts", alignment: .top) {
                    VStack(alignment: .leading, spacing: 0) {
                        FlowLayout(spacing: 4) {
                            ForEach(hosts, id: \.self) { host in
                                MachinedHostChip(host: host, onRemove: {
                                    hosts.removeAll { $0 == host }
                                }, removeTitle: "Remove \(host)")
                            }
                            ZStack(alignment: .leading) {
                                if hosts.isEmpty && hostDraft.isEmpty {
                                    Text("api.github.com")
                                        .foregroundStyle(palette.ink3)
                                        .lineLimit(1)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                                TextField("", text: $hostDraft)
                                    .textFieldStyle(.plain)
                                    .foregroundStyle(palette.ink)
                                    .tint(palette.ink)
                                    .focused($hostsFieldFocused)
                                    .onSubmit { commitHostDraft() }
                                    .onKeyPress(.delete, phases: .down) { _ in
                                        if hostDraft.isEmpty, !hosts.isEmpty {
                                            hosts.removeLast()
                                            return .handled
                                        }
                                        return .ignored
                                    }
                                    .accessibilityLabel("api.github.com")
                                    .accessibilityIdentifier(RavineAccessibilityID.panelSecretsHostsField)
                            }
                            .font(RavineFonts.monoFont(size: 12))
                            .padding(.leading, 4)
                            .frame(minWidth: hosts.isEmpty ? 120 : 68, minHeight: 20, alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .frame(minHeight: Metrics.regularHeight, alignment: .leading)
                    .machinedRecess()
                    .overlay {
                        if hostsFieldFocused {
                            shape.strokeBorder(palette.clay, lineWidth: Metrics.focusRingWidth)
                        } else if palette.highContrast {
                            shape.strokeBorder(palette.lineStrong, lineWidth: 1 / max(displayScale, 1))
                        }
                    }
                    .contentShape(shape)
                    .onTapGesture { hostsFieldFocused = true }
                    .onChange(of: hostDraft) { _, draft in
                        if draft.contains(where: { $0 == "," || $0.isWhitespace }) { commitHostDraft() }
                    }
                }

                if let draft = preset?.draft {
                    formRow("") {
                        Text(verbatim: Self.templateHint(draft))
                            .font(RavineFonts.monoFont(size: 11.5))
                            .foregroundStyle(palette.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }

                formRow("Secret value") {
                    HStack(spacing: 6) {
                        SecureSecretField(
                            handle: secretHandle, placeholder: preset?.draft.knownPrefix.map { "\($0)…" } ?? "Paste the value",
                            compact: false,
                            accessibilityIdentifier: RavineAccessibilityID.panelSecretsValueField)
                        Text("Never shown")
                            .font(RavineFonts.monoFont(size: 9.5, weight: .medium))
                            .textCase(.uppercase)
                            .tracking(0.6)
                            .foregroundStyle(palette.ink3)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3.5)
                            .overlay {
                                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                                    .strokeBorder(palette.line2, lineWidth: 1)
                            }
                            .fixedSize()
                            .help("Never shown again")
                    }
                }
                if secretHandle.refusesLines {
                    formRow("") {
                        Text(DesignCopy.Hosts.secretLines)
                            .font(.ravine(.small))
                            .foregroundStyle(palette.carmine)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .disabled(sendingOwn)

            HStack(spacing: 6) {
                // What the add sent says first: why it was not done, or that its outcome is not
                // known yet, which asking to try again once connected would contradict.
                if let text = store.sent(mine)?.text {
                    Text(text)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.carmine)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !store.connectionState.isLive {
                    // Checked before anything is taken from the field, so the value typed stays.
                    Text(store.connectionState.userMessage)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                ActionButton(title: "Cancel", size: .regular) { cancelAdd() }
                    .accessibilityIdentifier(RavineAccessibilityID.panelSecretsCancelAdd)
                ActionButton(title: "Add secret", symbol: "plus", role: .primary, size: .regular, isBusy: addBusy) {
                    addSecret()
                }
                .disabled(!canAdd && !addBusy)
                .accessibilityIdentifier(RavineAccessibilityID.panelSecretsSubmitAdd)
            }
            .padding(.top, 2)
        }
        .padding(14)
        .background(palette.e1)
        .onAppear {
            addNameFocused = true
        }
        .onDisappear {
            ShellState.releaseOrphanedResponder()
        }
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            addNameFocused = true
        }
        // The templates come from the engine's list: one read before shows at once. It is read
        // again on every connection, state read again or history changed.
        .task(id: WorkspaceReload(id: "extensions", store: store)) {
            guard store.connectionState.isLive else { return }
            await store.loadExtensions()
        }
    }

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

    /// Fills the name and the hosts from a template. The value field is left as it is: a
    /// template holds no value, and what was pasted stays the person's.
    private func fill(from option: SecretPresetOption) {
        let draft = option.draft
        preset = option
        newName = draft.name
        hosts = draft.hosts
        hostDraft = ""
        AppTracer.shared.record(category: .panel, name: "panel.secrets.preset")
    }

    private func formRow<Content: View>(
        _ title: String, alignment: VerticalAlignment = .center, @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: alignment, spacing: 10) {
            Text(title)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
                .lineLimit(1)
                .frame(width: 86, alignment: .leading)
                .padding(.top, alignment == .top ? 5 : 0)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Actions

    private func handleInlineEscape() -> Bool {
        switch mode.escape() {
        case .cancelDelete:
            AppKitTracerBridge.shared.noteEscape("panel.escape.secrets", fields: ["step": "cancelDelete"])
            return true
        case .cancelAdd:
            clearAddForm()
            AppKitTracerBridge.shared.noteEscape("panel.escape.secrets", fields: ["step": "cancelAdd"])
            return true
        case .close:
            return false
        }
    }

    /// Opens the add form, which closes a delete's confirmation.
    private func startAdd() {
        guard let history = store.projection?.history else { return }
        ShellState.releaseDismissedPanelFocus()
        addHistory = history
        mode = .adding
        AppTracer.shared.record(category: .panel, name: "panel.secrets.startAdd")
    }

    private func cancelAdd() {
        mode.closeAdd()
        clearAddForm()
    }

    /// Asks to confirm the delete of secret `id`, or stops asking. The add form closes, and what
    /// was typed in it is wiped.
    private func toggleDelete(_ id: UInt64) {
        let wasAdding = mode.isAdding
        mode.toggleDelete(id)
        if wasAdding { clearAddForm() }
    }

    /// Empties the form. A secret already sent stays under way in the store; the form no longer
    /// follows it, and a new form with the same name is busy until it ends.
    private func clearAddForm() {
        mine = nil
        addHistory = nil
        secretHandle.clear()
        newName = ""
        hostDraft = ""
        hosts = []
        preset = nil
        AppTracer.shared.record(category: .panel, name: "panel.secrets.cancelAdd")
    }

    /// Hosts are typed one after the other, split by commas, spaces or new lines.
    static func splitHosts(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { $0.lowercased() }
    }

    private func commitHostDraft() {
        for host in Self.splitHosts(hostDraft) where !hosts.contains(host) {
            hosts.append(host)
        }
        hostDraft = ""
    }

    private func addSecret() {
        commitHostDraft()
        let name = trimmedName
        // Every check that can fail is made before the value leaves the field, the store's own
        // among them: a value is taken only to be sent.
        guard let addHistory, store.projection?.history == addHistory,
              store.blocked(.newSecret(name: name)) == nil, !sendingOwn, !name.isEmpty, !hosts.isEmpty,
              !secretHandle.isEmpty, let value = secretHandle.takeSecretBytesAndClear()
        else { return }
        mine.record(store.submit(.addSecret(name: name, allowedHosts: hosts, value: value), history: addHistory))
    }
}

/// Compact header back-crumb matching `.back` in `design/workbench/index.html`.
private struct SecretsBackButton: View {
    let title: String
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(RavineFonts.font(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(hovering ? palette.ink : palette.ink2)
            .padding(.leading, 3)
            .padding(.trailing, 6)
            .frame(height: 24)
            .background(shape.fill(hovering ? palette.e3 : .clear))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
    }
}

// MARK: - What shows inline

/// What the Secrets panel shows inline, one at a time: nothing, the form to add a secret, or the
/// confirmation of one secret's delete. Opening one closes the other.
enum SecretsInlineMode: Equatable {
    case none
    case adding
    case confirmingDelete(UInt64)

    /// What Escape did, as the trace names it.
    enum EscapeStep: String {
        case cancelDelete, cancelAdd, close
    }

    var isAdding: Bool { self == .adding }

    /// The secret whose delete waits for a confirmation.
    var confirmingDelete: UInt64? {
        if case .confirmingDelete(let id) = self { return id }
        return nil
    }

    mutating func toggleAdd() {
        self = isAdding ? .none : .adding
    }

    mutating func closeAdd() {
        if isAdding { self = .none }
    }

    mutating func toggleDelete(_ id: UInt64) {
        self = confirmingDelete == id ? .none : .confirmingDelete(id)
    }

    mutating func cancelDelete(of id: UInt64) {
        if confirmingDelete == id { self = .none }
    }

    /// Closes what is open; with nothing open, Escape closes the panel.
    mutating func escape() -> EscapeStep {
        switch self {
        case .confirmingDelete:
            self = .none
            return .cancelDelete
        case .adding:
            self = .none
            return .cancelAdd
        case .none:
            return .close
        }
    }

    /// A confirmation goes with its secret.
    mutating func keepOnly(secrets: Set<UInt64>) {
        if let id = confirmingDelete, !secrets.contains(id) { self = .none }
    }

    /// A confirmation asked in another history is for a secret that may no longer be the same.
    mutating func historyChanged() {
        if confirmingDelete != nil { self = .none }
    }
}

// MARK: - One secret

struct SecretRowView: View {
    let store: RavineStore
    let secret: SecretRow
    /// Whether this secret's delete waits for a confirmation.
    let isConfirmingDelete: Bool
    let onToggleDelete: @MainActor () -> Void
    let onCancelDelete: @MainActor () -> Void

    /// The computer picked to attach the secret to. The row stays across a new history whose
    /// secret has the same number, and its pick would name another computer there: it is read
    /// only in the history it was made in.
    @State private var attachTo = HistoryPick<UInt64>()
    @State private var envVar = ""
    /// What the person ticked of what attaching to the computer picked needs. Both start
    /// unticked, and again each time another computer is picked.
    @State private var allowTicked = false
    @State private var readTicked = false
    /// The steps the attach row sent, until another computer is picked.
    @State private var sequence: SequenceID?
    @State private var copiedPlaceholder = false
    @State private var copyToken: UInt64 = 0

    @Environment(\.palette) private var palette

    private var attachments: [AttachmentRow] {
        store.projection?.attachments.filter { $0.secret == secret.id } ?? []
    }

    private var live: Bool { store.connectionState.isLive }
    private var deleteBusy: Bool { store.actions[.secret(secret.id)] != nil }

    /// Whether an attach or a detach of this secret to `computer` is under way.
    private func attachmentBusy(_ computer: UInt64) -> Bool {
        store.actions[.attachment(secret: secret.id, computer: computer)] != nil
    }

    /// The attach of this secret under way, to any computer, or a step sent before it: the
    /// attach row sends one at a time.
    private var attachBusy: Bool {
        if sequence.flatMap({ store.sequences[$0] })?.isBusy == true { return true }
        return store.actions.underWay.contains { action in
            guard action.kind == .attachSecret, case .attachment(let s, _) = action.key else { return false }
            return s == secret.id
        }
    }

    /// Why the last attach, detach or delete of this secret was not done.
    private var problem: String? {
        if let text = store.text(of: sequence.flatMap { store.sequences[$0] }) { return text }
        if let text = store.lastProblem(.secret(secret.id)) { return text }
        for computer in store.peerComputers.map(\.id) + attachments.map(\.computer) {
            if let text = store.lastProblem(.attachment(secret: secret.id, computer: computer)) { return text }
        }
        return nil
    }

    /// The ENV_VAR this secret is most often read under, or `NAME_KEY` when not yet attached.
    private var suggestedEnvVar: String {
        var counts: [String: Int] = [:]
        for attachment in attachments {
            counts[attachment.envVar, default: 0] += 1
        }
        if let best = counts.max(by: { a, b in
            a.value == b.value ? a.key > b.key : a.value < b.value
        }) {
            return best.key
        }
        // A secret named after a template is read under the template's variable.
        if let env = ExtensionPresets.envVar(forSecretNamed: secret.name, in: store.extensionList.value) { return env }
        return Self.envVar(named: secret.name)
    }

    /// `STRIPE_KEY` of a secret named `stripe`: a variable the engine takes (`AttachNeeds.validEnvVar`),
    /// whatever the name starts with and however long it is.
    static func envVar(named name: String) -> String {
        let suffix = "_KEY"
        let letters = name.uppercased().map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : "_"
        }
        let start = letters.first?.isNumber == false ? "" : "_"
        return (start + String(letters)).prefix(AttachNeeds.envVarMax - suffix.count) + suffix
    }

    var body: some View {
        let attached = Set(attachments.map(\.computer))
        let free = store.peerComputers.filter { !attached.contains($0.id) }
        // The history this row is drawn in: what it picks and sends names things of it only.
        let history = store.projection?.history
        let placeholder = String(format: "ravine-secret-%016llx", secret.id)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "key.horizontal")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .accessibilityHidden(true)
                Text(secret.name)
                    .font(RavineFonts.monoFont(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                WidthLockedCopyButton(
                    copied: copiedPlaceholder,
                    help: "Copy placeholder",
                    accessibilityTitle: "Copy placeholder, \(placeholder)",
                    style: .recessedPlaceholder
                ) {
                    Clipboard.copy(placeholder)
                    copiedPlaceholder = true
                    copyToken &+= 1
                } idleContent: {
                    HStack(spacing: 5) {
                        Text(placeholder)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: 166)
                }
                if deleteBusy {
                    HStack(spacing: 5) {
                        BusySpinner(size: 10, color: palette.ink2)
                        Text(DesignCopy.Progress.deleteSecret)
                            .font(.ravine(.caption))
                            .foregroundStyle(palette.ink2)
                            .lineLimit(1)
                    }
                } else {
                    IconButton(symbol: "trash", title: "Delete secret", compact: true, isOn: isConfirmingDelete) {
                        onToggleDelete()
                    }
                    .disabled(!live)
                    .accessibilityLabel("Delete \(secret.name)")
                }
            }

            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "shield")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .accessibilityHidden(true)
                FlowLayout(spacing: 4) {
                    ForEach(secret.hosts, id: \.self) { host in
                        MachinedHostChip(host: host)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Sent only to \(secret.hosts.joined(separator: ", "))")

            if store.secretsWithoutValue.contains(secret) {
                Text(verbatim: UserText.secretValueLost([secret.name]))
                    .font(.ravine(.small))
                    .foregroundStyle(palette.amberText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !attachments.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(attachments, id: \.computer) { attachment in
                        SecretAttachmentRow(
                            computerName: store.projection?.computer(attachment.computer)?.name
                                ?? store.fleetSummary.computers.first { $0.id == attachment.computer }?.name
                                ?? "Computer \(attachment.computer)",
                            envVar: attachment.envVar,
                            isBusy: attachmentBusy(attachment.computer),
                            live: live
                        ) {
                            detach(computer: attachment.computer, history: history)
                        }
                    }
                }
            }

            if let step = sequence.flatMap({ store.sequences[$0] })?.current, step.kind != .attachSecret {
                GhostPendingRow(progress: step.kind.progressText, subject: step.key.subject ?? "")
            }

            if !free.isEmpty, !isConfirmingDelete {
                attachRow(free, history: history)
                    .onDisappear { ShellState.releaseOrphanedResponder() }
                if let computer = attachTo.value(in: history).flatMap({ id in free.first { $0.id == id } }) {
                    AttachNeedsBlock(
                        needs: AttachNeeds(secret: secret, computer: computer, rules: store.projection?.rules ?? []),
                        allow: $allowTicked, read: $readTicked)
                }
            }

            if let problem {
                Text(problem)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.carmine)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isConfirmingDelete {
                deleteConfirmation(history: history)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .ravineAnimation(Motion.select, value: isConfirmingDelete)
        .resetCopyFlash($copiedPlaceholder, token: copyToken, after: .seconds(1.5))
        .onChange(of: history) {
            attachTo.set(nil, in: history)
            envVar = ""
        }
        .onChange(of: attachTo.value(in: history)) {
            allowTicked = false
            readTicked = false
            if sequence.flatMap({ store.sequences[$0] })?.isBusy != true { sequence = nil }
        }
        .onChange(of: envVar) {
            if sequence.flatMap({ store.sequences[$0] })?.isBusy != true { sequence = nil }
        }
        .onChange(of: free.map(\.id)) { _, ids in
            // The picked computer is no longer free: the engine's state now shows it attached.
            if let picked = attachTo.value(in: history), !ids.contains(picked) {
                attachTo.set(nil, in: history)
                envVar = ""
            }
        }
    }

    private func attachRow(_ free: [ComputerRow], history: String?) -> some View {
        let env = envVar.trimmingCharacters(in: .whitespacesAndNewlines)
        let picked = attachTo.value(in: history)

        return HStack(spacing: 6) {
            MachinedMenuPicker(
                selection: Binding(get: { picked }, set: { attachTo.set($0, in: history) }),
                items: free.map {
                    .init(value: $0.id, title: $0.name, detail: $0.state == .running ? nil : $0.state.title($0.pauseCause))
                },
                placeholder: "Computer", compact: false, maxWidth: 118, accessibilityTitle: "Attach to computer"
            )
            .disabled(attachBusy)
            RavineTextField(placeholder: suggestedEnvVar, text: $envVar, compact: false, monospaced: true, blurOnEscape: true) {
                attach(history: history)
            }
            .frame(minWidth: 72)
            .disabled(attachBusy)
            ActionButton(title: "Attach", role: .secondary, size: .regular, isBusy: attachBusy) {
                attach(history: history)
            }
            .disabled(!attachBusy && (picked == nil || env.isEmpty || !live))
        }
    }

    private func deleteConfirmation(history: String?) -> some View {
        let kind = UserAction.Kind.deleteSecret
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let suffix = kind.consequence.map { " \($0)" } ?? ""

        return HStack(spacing: 8) {
            Text("Delete secret \(Text(secret.name).font(RavineFonts.monoFont(size: 12, weight: .semibold)))?\(suffix)")
                .font(.ravine(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(2)
            Spacer(minLength: 6)
            ActionButton(title: "Cancel", size: .compact) { onCancelDelete() }
                .disabled(deleteBusy)
            ActionButton(
                title: "Delete", role: kind.isDestructive ? .destructive : .primary, size: .compact, isBusy: deleteBusy
            ) { delete(history: history) }
                .disabled(!deleteBusy && !live)
                .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(shape.fill(palette.carmineWash))
    }

    // MARK: Actions

    /// Attaches the secret to the computer picked in `history`, the one the form was drawn in.
    /// The form keeps what was typed until the engine's state shows the attachment.
    /// What was ticked is sent first, one step at a time, then the attach
    /// (`RavineStore.submitAttach`); an attach the engine would refuse sends nothing and says why.
    private func attach(history: String?) {
        let env = envVar.trimmingCharacters(in: .whitespacesAndNewlines)
        guard live, let computer = attachTo.value(in: history), !env.isEmpty, !attachBusy else { return }
        sequence = store.submitAttach(
            secret: secret.id, computer: computer, envVar: env, allow: allowTicked, read: readTicked, history: history)
    }

    private func detach(computer: UInt64, history: String?) {
        guard live, !attachmentBusy(computer) else { return }
        store.submit(.detachSecret(secret: secret.id, computer: computer), history: history)
    }

    private func delete(history: String?) {
        guard live, !deleteBusy else { return }
        store.submit(.deleteSecret(secret: secret.id), history: history)
    }
}

private struct SecretAttachmentRow: View {
    let computerName: String
    let envVar: String
    let isBusy: Bool
    let live: Bool
    let onDetach: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        HStack(spacing: 6) {
            WidthCap(max: 120) {
                Text(computerName)
                    .font(RavineFonts.font(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Text(verbatim: "→")
                .font(RavineFonts.monoFont(size: 12))
                .foregroundStyle(palette.ink3)
            Text(envVar)
                .font(RavineFonts.monoFont(size: 12))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 6)
            ActionButton(title: "Detach", role: .ghost, size: .compact, isBusy: isBusy) {
                onDetach()
            }
            .disabled(!live && !isBusy)
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(height: Metrics.rowHeight)
        .background(shape.fill(hovering ? palette.e3 : .clear))
        .contentShape(shape)
        .padding(.horizontal, -8)
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Pending secret changes

struct SecretDockPendingRow: Equatable, Identifiable {
    let id: ActionID
    let progress: String
    let subject: String

    init?(
        action: ActionUnderWay, secretName: (UInt64) -> String?, computerName: (UInt64) -> String?
    ) {
        id = action.id
        switch action.intent {
        case .addSecret(let name, _):
            progress = action.isUnknown ? "Outcome unknown" : DesignCopy.Progress.addSecret
            subject = name
        case .deleteSecret(let secret):
            progress = action.isUnknown ? "Outcome unknown" : DesignCopy.Progress.deleteSecret
            subject = secretName(secret) ?? "#\(secret)"
        case .attachSecret(let secret, let envVar):
            guard case .attachment(_, let computer) = action.key else { return nil }
            progress = action.isUnknown ? "Outcome unknown" : DesignCopy.Progress.attach
            subject = "\(secretName(secret) ?? "#\(secret)") · \(computerName(computer) ?? "#\(computer)") · \(envVar)"
        case .detachSecret(let secret):
            guard case .attachment(_, let computer) = action.key else { return nil }
            progress = action.isUnknown ? "Outcome unknown" : DesignCopy.Progress.detach
            subject = "\(secretName(secret) ?? "#\(secret)") · \(computerName(computer) ?? "#\(computer)")"
        default:
            return nil
        }
    }
}

/// Lays its views out in rows, starting a new row when the next view does not fit.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = Self.size(of: subviews[index], within: bounds.width)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2), anchor: .topLeading,
                    proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    /// A child's own size, no wider than the row: one wider than the row is offered the row's
    /// width, and shortens its text if it can.
    private static func size(of subview: LayoutSubview, within width: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard width.isFinite, ideal.width > width else { return ideal }
        let fitted = subview.sizeThatFits(ProposedViewSize(width: max(width, 0), height: ideal.height))
        return CGSize(width: min(fitted.width, width), height: fitted.height)
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = Self.size(of: subviews[index], within: width)
            let needed = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if needed > width, !row.indices.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}
