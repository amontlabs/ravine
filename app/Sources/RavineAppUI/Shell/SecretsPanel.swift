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
    @FocusState private var addNameFocused: Bool
    @Environment(\.palette) private var palette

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
            Hairline()
            ScrollView {
                if mode.isAdding {
                    addForm
                    Hairline()
                }
                content
            }
        }
        .onAppear {
            secretHandle.onSubmit = { addSecret() }
            shell.registerInlineDockEscape(for: host) { handleInlineEscape() }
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
        .onChange(of: newName) { if !sendingOwn { mine = nil } }
        .onChange(of: hosts) { if !sendingOwn { mine = nil } }
        .onChange(of: hostDraft) { if !sendingOwn { mine = nil } }
        .onChange(of: secretHandle.characterCount) { if !sendingOwn { mine = nil } }
        .ravineAnimation(Motion.select, value: mode.isAdding)
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 8) {
            if let backToComputer {
                Button {
                    shell.returnFromSecrets(for: host)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                        Text(backToComputer)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .buttonStyle(ShellPillStyle())
                .help("Back to Boundary")
                .accessibilityLabel("Back to \(backToComputer) Boundary")
            }
            Text("Secrets")
                .font(.ravine(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            ActionButton(title: "Add", symbol: "plus", size: .compact) {
                if mode.isAdding { cancelAdd() } else { startAdd() }
            }
            .disabled(store.projection == nil)
            .accessibilityIdentifier(RavineAccessibilityID.panelSecretsAdd)
            IconButton(symbol: "xmark", title: "Close", compact: true) {
                shell.closeDock(for: host)
            }
            .accessibilityIdentifier(RavineAccessibilityID.panelSecretsClose)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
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
                        .font(.ravine(.body))
                        .foregroundStyle(palette.ink2)
                }
                .padding(12)
            } else if secrets.isEmpty, pending.isEmpty, !mode.isAdding {
                Text("No secrets yet.")
                    .font(.ravine(.body))
                    .foregroundStyle(palette.ink2)
                    .padding(12)
            }
            ForEach(secrets, id: \.id) { secret in
                SecretRowView(
                    store: store, secret: secret, isConfirmingDelete: mode.confirmingDelete == secret.id,
                    onToggleDelete: { toggleDelete(secret.id) }, onCancelDelete: { mode.cancelDelete(of: secret.id) })
                Hairline().padding(.horizontal, 12)
            }
            if !pending.isEmpty {
                VStack(spacing: 6) {
                    ForEach(pending) { row in
                        GhostPendingRow(progress: row.progress, subject: row.subject)
                    }
                }
                .padding(12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                field("Name") {
                    FieldShell(isFocused: addNameFocused) {
                        ZStack(alignment: .leading) {
                            if newName.isEmpty {
                                Text("github")
                                    .foregroundStyle(palette.ink3)
                                    .lineLimit(1)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                            TextField("", text: $newName)
                                .textFieldStyle(.plain)
                                .foregroundStyle(palette.ink)
                                .tint(palette.ink)
                                .focused($addNameFocused)
                                .accessibilityLabel("github")
                                .accessibilityIdentifier(RavineAccessibilityID.panelSecretsNameField)
                        }
                        .font(.ravineMono(Metrics.controlTextSize(compact: false)))
                    }
                    .onTapGesture { addNameFocused = true }
                }
                field("Value", caption: "NEVER SHOWN") {
                    SecureSecretField(
                        handle: secretHandle, placeholder: "Paste or type the value",
                        accessibilityIdentifier: RavineAccessibilityID.panelSecretsValueField)
                }
            }
            .disabled(sendingOwn)
            field("Allowed hosts") {
                VStack(alignment: .leading, spacing: 6) {
                    RavineTextField(
                        placeholder: "api.github.com", text: $hostDraft, monospaced: true,
                        accessibilityIdentifier: RavineAccessibilityID.panelSecretsHostsField, onSubmit: commitHostDraft)
                    .onChange(of: hostDraft) { _, draft in
                        if draft.contains(where: { $0 == "," || $0.isWhitespace }) { commitHostDraft() }
                    }
                    let draftHosts = Self.splitHosts(hostDraft)
                    var seen = Set<String>()
                    let preview = (hosts + draftHosts).filter { seen.insert($0).inserted }
                    if !preview.isEmpty {
                        FlowLayout(spacing: 4) {
                            ForEach(preview, id: \.self) { host in
                                MachinedHostChip(host: host, onRemove: {
                                    hosts.removeAll { $0 == host }
                                    hostDraft = draftHosts.filter { $0 != host }.joined(separator: ", ")
                                }, removeTitle: "Remove \(host)")
                            }
                        }
                    }
                }
            }
            .disabled(sendingOwn)
            HStack(spacing: 8) {
                // What the add sent says first: why it was not done, or that its outcome is not
                // known yet, which asking to try again once connected would contradict.
                if let text = store.sent(mine)?.text {
                    Text(text)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.crimsonText)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !store.connectionState.isLive {
                    // Checked before anything is taken from the field, so the value typed stays.
                    Text(store.connectionState.userMessage)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", size: .compact) { cancelAdd() }
                    .accessibilityIdentifier(RavineAccessibilityID.panelSecretsCancelAdd)
                ActionButton(title: "Save", role: .primary, size: .compact, isBusy: addBusy) {
                    addSecret()
                }
                .disabled(!canAdd && !addBusy)
                .accessibilityIdentifier(RavineAccessibilityID.panelSecretsSubmitAdd)
            }
        }
        .padding(16)
        .background(palette.e1)
        .onAppear {
            addNameFocused = true
        }
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            addNameFocused = true
        }
    }

    private func field<Content: View>(
        _ title: String, caption: String? = nil, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: title) {
                if let caption {
                    Text(caption)
                        .font(.ravine(.micro, weight: .medium))
                        .tracking(Metrics.capsTracking)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                }
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

private struct SecretRowView: View {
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

    /// The attach of this secret under way, to any computer: the attach row sends one at a time.
    private var attachBusy: Bool {
        store.actions.underWay.contains { action in
            guard action.kind == .attachSecret, case .attachment(let s, _) = action.key else { return false }
            return s == secret.id
        }
    }

    /// Why the last attach, detach or delete of this secret was not done.
    private var problem: String? {
        if let text = store.lastProblem(.secret(secret.id)) { return text }
        for computer in store.peerComputers.map(\.id) + attachments.map(\.computer) {
            if let text = store.lastProblem(.attachment(secret: secret.id, computer: computer)) { return text }
        }
        return nil
    }

    var body: some View {
        let attached = Set(attachments.map(\.computer))
        let free = store.peerComputers.filter { !attached.contains($0.id) }
        // The history this row is drawn in: what it picks and sends names things of it only.
        let history = store.projection?.history

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "key.horizontal")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .accessibilityHidden(true)
                Text(secret.name)
                    .font(.ravineMono(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                ShellCopyPill(text: "ravine-secret-\(secret.id)", symbol: "doc.on.doc", title: "Copy placeholder")
                IconButton(symbol: "trash", title: "Delete secret", compact: true, isOn: isConfirmingDelete) {
                    onToggleDelete()
                }
                .disabled(deleteBusy || !live)
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Sent only to")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize()
                FlowLayout(spacing: 4) {
                    ForEach(secret.hosts, id: \.self) { host in
                        MachinedHostChip(host: host)
                    }
                }
            }

            if !attachments.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(attachments, id: \.computer) { attachment in
                        attachmentRow(attachment, history: history)
                    }
                }
            }

            if !free.isEmpty, !isConfirmingDelete {
                attachRow(free, history: history)
            }

            if let problem {
                Text(problem)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.crimsonText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isConfirmingDelete {
                deleteConfirmation(history: history)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .ravineAnimation(Motion.select, value: isConfirmingDelete)
        .onChange(of: history) {
            attachTo.set(nil, in: history)
            envVar = ""
        }
        .onChange(of: free.map(\.id)) { _, ids in
            // The picked computer is no longer free: the engine's state now shows it attached.
            if let picked = attachTo.value(in: history), !ids.contains(picked) {
                attachTo.set(nil, in: history)
                envVar = ""
            }
        }
    }

    private func attachmentRow(_ attachment: AttachmentRow, history: String?) -> some View {
        let computer = store.fleetSummary.computers.first { $0.id == attachment.computer }
        let fallbackName = store.projection?.computer(attachment.computer)?.name

        return HStack(spacing: 8) {
            if let computer {
                ShellAperture(store: store, computer: computer)
            }
            Text(computer?.name ?? fallbackName ?? "Computer \(attachment.computer)")
                .font(.ravine(.small, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "arrow.right")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(palette.ink2)
                .accessibilityHidden(true)
            Text(attachment.envVar)
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            ActionButton(title: "Detach", size: .compact, isBusy: attachmentBusy(attachment.computer)) {
                detach(computer: attachment.computer, history: history)
            }
            .disabled(!live && !attachmentBusy(attachment.computer))
        }
        .frame(height: Metrics.rowHeight + 4)
        .accessibilityElement(children: .contain)
    }

    private func attachRow(_ free: [ComputerRow], history: String?) -> some View {
        let env = envVar.trimmingCharacters(in: .whitespacesAndNewlines)
        let picked = attachTo.value(in: history)

        return HStack(spacing: 6) {
            MachinedMenuPicker(
                selection: Binding(get: { picked }, set: { attachTo.set($0, in: history) }),
                items: free.map { .init(value: $0.id, title: $0.name) },
                placeholder: "Computer", compact: true, maxWidth: 132, accessibilityTitle: "Attach to computer"
            )
            .disabled(attachBusy)
            RavineTextField(placeholder: "ENV_VAR", text: $envVar, compact: true, monospaced: true) {
                attach(history: history)
            }
            .frame(minWidth: 72)
            .disabled(attachBusy)
            ActionButton(title: "Attach", size: .compact, isBusy: attachBusy) { attach(history: history) }
                .disabled(!attachBusy && (picked == nil || env.isEmpty || !live))
        }
    }

    private func deleteConfirmation(history: String?) -> some View {
        let kind = UserAction.Kind.deleteSecret
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let suffix = kind.consequence.map { " \($0)" } ?? ""

        return HStack(spacing: 8) {
            Text("Delete secret \(Text(secret.name).font(.ravineMono(.small, weight: .semibold)))?\(suffix)")
                .font(.ravine(.small))
                .foregroundStyle(palette.crimsonText)
                .lineLimit(2)
            Spacer(minLength: 8)
            ActionButton(title: "Cancel", size: .compact) { onCancelDelete() }
                .disabled(deleteBusy)
            ActionButton(
                title: "Delete", role: kind.isDestructive ? .destructive : .primary, size: .compact, isBusy: deleteBusy
            ) { delete(history: history) }
                .disabled(!deleteBusy && !live)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(shape.fill(palette.crimsonWash))
    }

    // MARK: Actions

    /// Attaches the secret to the computer picked in `history`, the one the form was drawn in.
    /// The form keeps what was typed until the engine's state shows the attachment.
    private func attach(history: String?) {
        let env = envVar.trimmingCharacters(in: .whitespacesAndNewlines)
        guard live, let computer = attachTo.value(in: history), !env.isEmpty, !attachBusy else { return }
        store.submit(.attachSecret(secret: secret.id, computer: computer, envVar: env), history: history)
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
