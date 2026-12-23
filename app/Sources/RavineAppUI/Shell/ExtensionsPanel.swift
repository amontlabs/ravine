import RavineAppCore
import RavineClient
import SwiftUI
import UniformTypeIdentifiers

/// Every extension the engine holds (`import-then-install`): on the left the list, shipped ones
/// first, each with where it stands on the computer picked; on the right the one picked, with
/// every grant it brings, what installing or enabling it would change on that computer, and the
/// plain text of each file it is made of. Importing a manifest changes no computer; installing
/// and enabling confirm the digest of the inspection shown. Matches `extPanelHTML` in
/// `design/workbench/index.html`.
struct ExtensionsPanel: View {
    let store: RavineStore
    let onClose: @MainActor () -> Void

    /// The computer picked; `computer` is the one shown, which falls back when it is dropped.
    @State private var picked: UInt64?
    @State private var selected: String?
    @State private var file = "manifest.json"
    @State private var choosingFile = false
    @Environment(\.palette) private var palette

    static let width: CGFloat = 880
    static let height: CGFloat = 560

    init(store: RavineStore, computer: UInt64?, onClose: @escaping @MainActor () -> Void) {
        self.store = store
        self.onClose = onClose
        _picked = State(initialValue: computer ?? store.projection?.computers.first?.id)
    }

    /// The computer shown: the one picked while the state shown has it, else the first one, else
    /// none, so a dropped computer never leaves every row "Not installed".
    private var computer: UInt64? { Self.shown(picked: picked, computers: store.projection?.computers.map(\.id) ?? []) }

    static func shown(picked: UInt64?, computers: [UInt64]) -> UInt64? {
        if let picked, computers.contains(picked) { return picked }
        return computers.first
    }

    /// The extension shown, and marked in the list: the one selected while there is one, else the
    /// first.
    static func shownRow(selected: String?, rows: [String]) -> String? {
        if let selected, rows.contains(selected) { return selected }
        return rows.first
    }

    private var rows: [ExtensionCatalogRow] {
        ExtensionCatalog.rows(list: store.extensionList.value, projection: store.projection, computer: computer)
    }

    var body: some View {
        let rows = rows
        FloatingPanelLayer(
            width: Self.width, onDismiss: onClose, accessibilityIdentifier: RavineAccessibilityID.panelExtensions,
            accessibilityTitle: DesignCopy.Extensions.title, topInset: 56, dimBackdrop: false
        ) {
            VStack(spacing: 0) {
                header(rows)
                Hairline()
                HStack(spacing: 0) {
                    ExtensionList(
                        store: store, rows: rows, selected: Self.shownRow(selected: selected, rows: rows.map(\.id)), onSelect: { id in
                            selected = id
                            file = "manifest.json"
                        })
                        .frame(width: 268)
                    Rectangle().fill(palette.line).frame(width: 1)
                    detail(rows)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: Self.height)
            .background(palette.e2)
        }
        .onAppear { AppKitTracerBridge.shared.notePanelMounted(.extensions, mounted: true) }
        .onDisappear {
            store.clearExtensionImport()
            AppKitTracerBridge.shared.notePanelMounted(.extensions, mounted: false)
        }
        // The list read before shows at once; it is read again each time the panel opens, and on
        // every connection, state read again or history changed, as the workspace's reads are.
        .task(id: WorkspaceReload(id: "extensions", store: store)) {
            guard store.connectionState.isLive else { return }
            await store.loadExtensions()
        }
        // The computer picked was dropped: the one shown in its place becomes the one picked.
        .onChange(of: computer) { _, shown in if picked != shown { picked = shown } }
        .onChange(of: store.extensionImport) { _, state in
            if case .imported(let id, _) = state { selected = id }
        }
        // The file is read off the main actor, never past the most the engine takes; a file not
        // read says why in the list's notice.
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url): Task { await store.importExtension(file: url) }
            case .failure(let error): store.noteImportUnreadable(error.localizedDescription)
            }
        }
    }

    private func header(_ rows: [ExtensionCatalogRow]) -> some View {
        let counts = ExtensionCatalog.counts(rows)
        let computers = store.projection?.computers ?? []
        return HStack(spacing: 8) {
            Text(DesignCopy.Extensions.title)
                .font(.ravine(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
                .accessibilityAddTraits(.isHeader)
            if store.extensionList.value != nil {
                Text(verbatim: Self.countsText(counts))
                    .font(RavineFonts.monoFont(size: 12))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(DesignCopy.Extensions.on)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
            MachinedMenuPicker(
                selection: Binding(get: { computer }, set: { picked = $0 }),
                items: computers.map { .init(value: $0.id, title: $0.name, detail: $0.networkMode.rawValue) },
                placeholder: "Computer", compact: false, maxWidth: 150, accessibilityTitle: DesignCopy.Extensions.pickComputer)
            ActionButton(
                title: DesignCopy.Extensions.importFile, role: .secondary, size: .regular,
                isBusy: store.extensionImport == .importing
            ) {
                choosingFile = true
            }
            .disabled(!store.connectionState.isLive)
            .help(DesignCopy.Extensions.importWhy)
            .accessibilityIdentifier(RavineAccessibilityID.panelExtensionsImport)
            IconButton(symbol: "xmark", title: "Close (esc)", compact: true) { onClose() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(RavineAccessibilityID.panelExtensionsClose)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: Metrics.lensbarHeight)
    }

    static func countsText(_ c: (shipped: Int, imported: Int, missing: Int, installed: Int)) -> String {
        var text = "\(c.shipped) \(DesignCopy.Extensions.shipped) · \(c.imported) \(DesignCopy.Extensions.importedOrigin)"
        if c.missing > 0 { text += " · \(c.missing) \(DesignCopy.Extensions.missing)" }
        return text
    }

    @ViewBuilder
    private func detail(_ rows: [ExtensionCatalogRow]) -> some View {
        let list = store.extensionList
        if list.value == nil, let error = list.error {
            ExtensionPlaceholder(title: DesignCopy.Extensions.notRead, detail: error.userMessage) {
                ActionButton(title: DesignCopy.Extensions.readAgain, role: .secondary, size: .compact) {
                    Task { await store.loadExtensions() }
                }
            }
        } else if list.value == nil {
            ExtensionDetailSkeleton()
        } else if rows.isEmpty {
            ExtensionPlaceholder(title: DesignCopy.Extensions.empty, detail: nil) {
                ActionButton(title: DesignCopy.Extensions.importFile, role: .secondary, size: .compact) { choosingFile = true }
            }
        } else {
            let shown = Self.shownRow(selected: selected, rows: rows.map(\.id))
            let row = rows.first { $0.id == shown } ?? rows[0]
            ExtensionDetail(store: store, row: row, computer: computer, file: $file)
                .id(row.id)
        }
    }
}

// MARK: - List

/// The left column: what the last import said, then every extension, each with its origin and
/// its place on the computer picked. Rows keep their places while the list is read.
private struct ExtensionList: View {
    let store: RavineStore
    let rows: [ExtensionCatalogRow]
    let selected: String?
    let onSelect: @MainActor (String) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                ExtensionImportNotice(state: store.extensionImport)
                if let list = store.extensionList.value, !list.store.loaded {
                    WorkspaceNotice(
                        symbol: "exclamationmark.triangle",
                        text: [DesignCopy.Extensions.storeRefused, list.store.refused].compactMap { $0 }.joined(separator: ": "),
                        tone: .attention)
                        .padding(6)
                }
                if store.extensionList.value == nil {
                    if store.extensionList.error == nil {
                        ForEach(0..<8, id: \.self) { i in
                            HStack {
                                SkeletonBar(width: CGFloat(90 + (i * 37) % 70))
                                Spacer(minLength: 0)
                                SkeletonBar(width: 56)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 30)
                        }
                        .accessibilityLabel(DesignCopy.Extensions.loading)
                    }
                } else {
                    ForEach(rows) { row in
                        ExtensionListRow(row: row, isSelected: row.id == selected) { onSelect(row.id) }
                    }
                }
            }
            .padding(6)
        }
    }
}

private struct ExtensionListRow: View {
    let row: ExtensionCatalogRow
    let isSelected: Bool
    let onSelect: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Text(row.name)
                    .font(.ravine(.small, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if row.origin != .shipped { ExtensionOriginMark(origin: row.origin) }
                if let status = row.status {
                    Text(ExtensionStatusWord.text(status))
                        .font(RavineFonts.monoFont(size: 11))
                        .foregroundStyle(status == .installed ? palette.ink : status == .disabled ? palette.amberText : palette.ink3)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(shape.fill(isSelected || hovering ? palette.e3 : .clear))
            .overlay(alignment: .leading) {
                if isSelected {
                    Rectangle().fill(palette.clay).frame(width: 2).padding(.vertical, 5)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel("\(row.name), \(row.status.map(ExtensionStatusWord.text) ?? "")")
    }
}

enum ExtensionStatusWord {
    static func text(_ status: ExtensionStatus) -> String {
        switch status {
        case .installed: DesignCopy.Extensions.installed
        case .disabled: DesignCopy.Extensions.disabled
        case .notInstalled: DesignCopy.Extensions.notInstalled
        }
    }
}

/// What the last import said: kept, refused with the file, the line and what is wrong there, or
/// failed.
struct ExtensionImportNotice: View {
    let state: ExtensionImportState

    @Environment(\.palette) private var palette

    var body: some View {
        switch state {
        case .idle, .importing:
            EmptyView()
        case .imported:
            Text(DesignCopy.Extensions.imported)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(6)
        case .refused(let refusal):
            Text(verbatim: ExtensionImportNotice.refusalText(refusal))
                .font(RavineFonts.monoFont(size: 11.5))
                .foregroundStyle(palette.carmine)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(6)
                .accessibilityAddTraits(.isStaticText)
        case .failed(let error):
            Text(error.userMessage)
                .font(.ravine(.small))
                .foregroundStyle(palette.carmine)
                .fixedSize(horizontal: false, vertical: true)
                .padding(6)
        case .unreadable(let why):
            Text(verbatim: "\(DesignCopy.Extensions.unreadable): \(why)")
                .font(.ravine(.small))
                .foregroundStyle(palette.carmine)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(6)
        }
    }

    /// `Refused: messages.rvn, line 12: ...`, or, for a refusal with no words, the engine's reason
    /// and where, as it names them: `Refused: alreadyImported at id`.
    static func refusalText(_ r: ExtensionImportRefusal) -> String {
        if let about = r.about { return "\(DesignCopy.Extensions.refused): \(about)" }
        return r.field.isEmpty ? "\(DesignCopy.Extensions.refused): \(r.reason)" : "\(DesignCopy.Extensions.refused): \(r.reason) at \(r.field)"
    }
}

// MARK: - Detail

/// One extension: its name and origin, every grant, what installing or enabling it would change
/// on the computer picked, its files, and what it offers to do there.
private struct ExtensionDetail: View {
    let store: RavineStore
    let row: ExtensionCatalogRow
    let computer: UInt64?
    @Binding var file: String

    @Environment(\.palette) private var palette
    @Environment(\.fleetHost) private var fleetHost

    private var inspect: LoadState<ExtensionInspect>? {
        store.extensionInspect(id: row.id, computer: computer)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    title
                    if row.origin == .missing {
                        Text(DesignCopy.Extensions.missingWhy)
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink2)
                    } else {
                        if let about = row.about {
                            Text(about)
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let grants = inspect?.value?.grants ?? row.grants {
                            ExtensionGrantsView(grants: grants)
                        }
                        if let error = inspect?.error, inspect?.value != nil {
                            StaleNotice(text: "\(DesignCopy.Extensions.stale) · \(error.userMessage)") { readAgain() }
                        }
                        changes
                        servicePresetSteps
                        files
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
            Hairline()
            ExtensionActionsBar(store: store, row: row, computer: computer, inspect: inspect?.value)
        }
        // The inspection read before shows at once; it is read again whenever the extension or
        // the computer picked changes, on every connection, state read again or history changed,
        // and the store keeps it fresh from their events.
        .task(id: WorkspaceReload(id: ExtensionInspectKey(id: row.id, computer: computer), store: store)) {
            guard row.origin != .missing, store.connectionState.isLive else { return }
            await store.loadExtensionInspect(id: row.id, computer: computer)
        }
    }

    private func readAgain() {
        Task { await store.loadExtensionInspect(id: row.id, computer: computer) }
    }

    private var title: some View {
        HStack(spacing: 8) {
            Text(row.name)
                .font(.ravine(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
            Text(verbatim: row.id)
                .font(RavineFonts.monoFont(size: 12))
                .foregroundStyle(palette.ink3)
                .lineLimit(1)
                .textSelection(.enabled)
            ExtensionOriginMark(origin: row.origin)
            if row.origin != .missing {
                Text(DesignCopy.Extensions.noComputer)
                    .font(RavineFonts.monoFont(size: 9.5, weight: .medium))
                    .textCase(.uppercase)
                    .tracking(0.6)
                    .foregroundStyle(palette.ink3)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2.5)
                    .overlay {
                        RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                            .strokeBorder(palette.line2, lineWidth: 1)
                    }
                    .fixedSize()
            }
        }
    }

    /// The ports of your Mac its presets name, with the grant as a step of its own on the computer
    /// picked: shown whatever the plan says, and never part of enabling.
    @ViewBuilder
    private var servicePresetSteps: some View {
        let presets = (inspect?.value?.grants ?? row.grants)?.servicePresets ?? []
        if !presets.isEmpty, let id = computer, let target = store.projection?.computer(id) {
            VStack(alignment: .leading, spacing: 8) {
                ExtensionSectionTitle(title: DesignCopy.Extensions.services, detail: target.name)
                ServicePresetLines(store: store, computer: target, presets: presets, enabled: row.status == .installed)
                    .font(.ravine(.small))
            }
        }
    }

    @ViewBuilder
    private var changes: some View {
        VStack(alignment: .leading, spacing: 8) {
            ExtensionSectionTitle(
                title: DesignCopy.Extensions.changes, detail: computer.flatMap { store.projection?.computer($0)?.name })
            Group {
                if computer == nil {
                    Text(DesignCopy.Extensions.pickComputer).foregroundStyle(palette.ink3)
                } else if let plan = inspect?.value?.plan {
                    let lines = ExtensionPlanLines.lines(plan, on: fleetHost.host)
                    if lines.isEmpty {
                        Text(DesignCopy.Extensions.nothingChanges).foregroundStyle(palette.ink3)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(lines, id: \.self) { Text(verbatim: $0).foregroundStyle(palette.ink) }
                        }
                    }
                    // Reading a subscription's sign-in is warned of beside the change, before
                    // Install or Enable turns it on (`google-sign-in-unread`).
                    let signIn = SubscriptionSignIn.reads(in: plan)
                    if !signIn.isEmpty {
                        WorkspaceNotice(
                            symbol: "exclamationmark.triangle",
                            text: "\(DesignCopy.Presets.signInWarning) \(signIn.joined(separator: ", "))", tone: .attention)
                            .font(.ravine(.small))
                            .accessibilityIdentifier(RavineAccessibilityID.panelExtensionsSignInWarning)
                    }
                } else if let error = inspect?.error {
                    ReadFailure(text: error.userMessage) { readAgain() }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        SkeletonBar(width: 220)
                        SkeletonBar(width: 180)
                    }
                    .accessibilityLabel(DesignCopy.Extensions.loading)
                }
            }
            .font(RavineFonts.monoFont(size: 12))
            .padding(.leading, 132)
        }
    }

    @ViewBuilder
    private var files: some View {
        let shown = inspect?.value?.files ?? []
        VStack(alignment: .leading, spacing: 0) {
            ExtensionSectionTitle(title: DesignCopy.Extensions.files, detail: shown.isEmpty ? nil : "\(shown.count)")
                .padding(.bottom, 8)
            if shown.isEmpty, inspect?.value == nil, let error = inspect?.error {
                // Not read, and nothing read before: say so, never bars that wait forever.
                ReadFailure(text: error.userMessage) { readAgain() }
                    .font(RavineFonts.monoFont(size: 12))
            } else if shown.isEmpty, inspect?.value != nil {
                Text(DesignCopy.Extensions.none)
                    .font(RavineFonts.monoFont(size: 12))
                    .foregroundStyle(palette.ink3)
            } else if shown.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    SkeletonBar(width: 260)
                    SkeletonBar(width: 200)
                    SkeletonBar(width: 230)
                }
                .padding(10)
                .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
                .machinedRecess()
            } else {
                let current = shown.first { $0.name == file } ?? shown[0]
                HStack(spacing: 2) {
                    ForEach(shown, id: \.name) { f in
                        ExtensionFileTab(name: f.name, isSelected: f.name == current.name) { file = f.name }
                    }
                    Spacer(minLength: 0)
                }
                .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: current.text)
                        .font(RavineFonts.monoFont(size: 11.5))
                        .foregroundStyle(palette.ink2)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .fixedSize()
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(height: 240)
                .machinedRecess()
                .accessibilityLabel(current.name)
            }
        }
    }
}

/// What installing or enabling an extension would change on a computer, one line each, as the
/// engine's plan names it.
enum ExtensionPlanLines {
    static func lines(_ plan: ExtensionPlan, on host: HostID = .local) -> [String] {
        plan.hostsToAllow.map { "+ allow \($0)" } + plan.hostsToRead.map { "+ read \($0)" }
            + plan.servicesToReach.map { CopyTemplate.fill(ServiceCopy.on(host, DesignCopy.Extensions.servicePreset), ["port": String($0.port), "name": $0.name]) }
            + plan.rulesToAdd.map { "+ \($0.action.rawValue) \($0.id) \($0.service != 0 ? "on port \($0.service)" : "on \($0.host)")" }
            + plan.rulesReplaced.map { "~ \($0.id) \(DesignCopy.Extensions.replaces) its \($0.action.rawValue)" }
    }
}

/// Every grant of an extension, as the engine's grants list them (`rule-set-shows-grants`).
struct ExtensionGrantsView: View {
    let grants: ExtensionGrants

    @Environment(\.palette) private var palette
    @Environment(\.fleetHost) private var fleetHost

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ExtensionSectionTitle(title: DesignCopy.Extensions.grants, detail: nil)
            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                row(DesignCopy.Extensions.hostsToAllow) { list(grants.hostsToAllow) }
                row(DesignCopy.Extensions.hostsToRead) { list(grants.hostsToRead) }
                row(DesignCopy.Extensions.secretTemplates) {
                    if grants.secretTemplates.isEmpty {
                        none
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(grants.secretTemplates, id: \.template) { t in
                                Text(verbatim: Self.templateLine(t))
                            }
                        }
                    }
                }
                row(DesignCopy.Extensions.rules) {
                    if grants.rules.list.isEmpty {
                        none
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(grants.rules.list, id: \.id) { rule in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 8) {
                                        RuleActionTag(action: rule.action)
                                        Text(verbatim: Self.ruleWhat(rule))
                                            .lineLimit(1)
                                        Text(verbatim: Self.ruleWhere(rule))
                                            .foregroundStyle(palette.ink3)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    if let ask = rule.ask {
                                        Text(ask)
                                            .font(.ravine(.small))
                                            .foregroundStyle(palette.ink2)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
                row(DesignCopy.Extensions.services) {
                    list(grants.servicePresets.map {
                        CopyTemplate.fill(ServiceCopy.on(fleetHost.host, DesignCopy.Extensions.servicePreset), ["port": String($0.port), "name": $0.name])
                    })
                }
                row(DesignCopy.Extensions.decoders) { list(grants.decoders) }
                row(DesignCopy.Extensions.panels) { list(grants.panels) }
            }
        }
    }

    private func row<V: View>(_ key: String, @ViewBuilder value: () -> V) -> some View {
        GridRow {
            Text(key)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
                .lineLimit(1)
                .frame(width: 120, alignment: .leading)
            value()
                .font(RavineFonts.monoFont(size: 12))
                .foregroundStyle(palette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func list(_ items: [String]) -> some View {
        if items.isEmpty { none } else { Text(verbatim: items.joined(separator: ", ")).fixedSize(horizontal: false, vertical: true) }
    }

    private var none: some View {
        Text(DesignCopy.Extensions.none).foregroundStyle(palette.ink3)
    }

    /// `anthropic-api-key → ANTHROPIC_API_KEY · sk-ant-…`, without the places the template names
    /// (`SecretsDockContent.templateHint`). The manifest's own text, shown under it, has them.
    nonisolated static func templateLine(_ t: ExtensionSecretTemplate) -> String {
        var line = "\(t.template) → \(t.envVar)"
        if !t.knownPrefix.isEmpty { line += " · \(t.knownPrefix)…" }
        return line
    }

    /// What a rule decides: the call of a service (method, path, field of the body) or the tools of
    /// a model call to a host.
    nonisolated static func ruleWhat(_ rule: ExtensionRuleGrant) -> String {
        rule.service != 0 ? ServiceRuleText.callsPhrase(method: rule.method, path: rule.path, field: rule.field) : matchText(rule.match)
    }

    /// Where it decides it: a port of your Mac, or a host.
    nonisolated static func ruleWhere(_ rule: ExtensionRuleGrant) -> String {
        rule.service != 0 ? "on port \(rule.service)" : "on \(rule.host)"
    }

    /// The tools a rule matches: `web_fetch_…` for a beginning, the name for an exact one.
    nonisolated static func matchText(_ match: ToolMatch) -> String {
        switch match {
        case .any: "any tool"
        case .none: "no tool"
        case .equals(let name): name
        case .versionedPrefix(let prefix): "\(prefix)…"
        }
    }
}

/// `ALLOW`, `HOLD` or `DENY` in a small outlined tag: amber for a hold, carmine for a deny.
struct RuleActionTag: View {
    let action: RuleAction

    @Environment(\.palette) private var palette

    var body: some View {
        let color: Color = switch action {
        case .allow: palette.ink2
        case .hold: palette.amberText
        case .deny: palette.carmine
        }
        Text(action.rawValue)
            .font(RavineFonts.monoFont(size: 10, weight: .semibold))
            .textCase(.uppercase)
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                    .strokeBorder(action == .allow ? palette.line2 : color, lineWidth: 1)
            }
            .fixedSize()
    }
}

private struct ExtensionFileTab: View {
    let name: String
    let isSelected: Bool
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            Text(verbatim: name)
                .font(RavineFonts.monoFont(size: 12))
                .foregroundStyle(isSelected || hovering ? palette.ink : palette.ink3)
                .lineLimit(1)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .overlay(alignment: .bottom) {
                    if isSelected { Rectangle().fill(palette.clay).frame(height: 2) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
}

/// The foot of the detail: where the extension stands on the computer picked, and the actions it
/// offers there. Installing and enabling send the digest of the inspection shown, and are
/// offered only once it is read.
struct ExtensionActionsBar: View {
    let store: RavineStore
    let row: ExtensionCatalogRow
    let computer: UInt64?
    let inspect: ExtensionInspect?

    @Environment(\.palette) private var palette

    var body: some View {
        let live = store.connectionState.isLive
        let history = store.projection?.history
        let onKey = computer.map { ActionKey.extensionOn(computer: $0, id: row.id) }
        let removeKey = ActionKey.extension(id: row.id)
        let underWay = onKey.flatMap { store.actions[$0] } ?? store.actions[removeKey]
        let problem = onKey.flatMap { Self.problem(store, $0) } ?? Self.problem(store, removeKey)
        HStack(spacing: 6) {
            if let computer, let status = row.status {
                HStack(spacing: 4) {
                    Text(DesignCopy.Extensions.on)
                    Text(verbatim: store.projection?.computer(computer)?.name ?? "#\(computer)")
                        .foregroundStyle(palette.ink)
                    Text(verbatim: "· \(ExtensionStatusWord.text(status))")
                }
                .font(RavineFonts.monoFont(size: 12))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
            }
            if let problem {
                Text(problem)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.carmine)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if let underWay {
                HStack(spacing: 8) {
                    BusySpinner(size: 11, color: palette.ink2)
                    Text(underWay.kind.progressText)
                        .font(.ravine(.small, weight: .medium))
                        .foregroundStyle(palette.ink2)
                }
            } else {
                ForEach(row.offers, id: \.self) { offer in
                    let action = computer.flatMap {
                        ExtensionCatalog.action(offer, id: row.id, computer: $0, shownDigest: inspect?.digest)
                    } ?? (offer == .remove ? .removeExtension(id: row.id) : nil)
                    ActionButton(
                        title: Self.title(offer), role: offer == .install || offer == .enable ? .primary : .secondary,
                        size: .regular
                    ) {
                        if let action { store.submit(action, history: history) }
                    }
                    .disabled(!live || action == nil)
                    .help(Self.why(offer))
                    .accessibilityIdentifier("ravine.panel.extensions.\(offer.rawValue)")
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 47)
        // A refusal that the manifest changed since it was shown asks for the inspection again.
        .onChange(of: problem) { _, text in
            guard text != nil, row.origin != .missing else { return }
            Task { await store.loadExtensionInspect(id: row.id, computer: computer) }
        }
    }

    /// Why the last action on `key` stopped: a manifest changed since it was shown says to read it
    /// again, in the panel's own words.
    static func problem(_ store: RavineStore, _ key: ActionKey) -> String? {
        guard let text = store.lastProblem(key) else { return nil }
        if case .refused(let error)? = store.actions.lastEnd(key)?.end, error.code == .changedSinceShown {
            return DesignCopy.Extensions.changedSinceShown
        }
        return text
    }

    static func title(_ offer: ExtensionLifecycle) -> String {
        switch offer {
        case .install: DesignCopy.Extensions.install
        case .enable: DesignCopy.Extensions.enable
        case .disable: DesignCopy.Extensions.disable
        case .remove: DesignCopy.Extensions.remove
        }
    }

    static func why(_ offer: ExtensionLifecycle) -> String {
        switch offer {
        case .install: DesignCopy.Extensions.installWhy
        case .enable: DesignCopy.Extensions.enableWhy
        case .disable: DesignCopy.Extensions.disableWhy
        case .remove: DesignCopy.Extensions.removeWhy
        }
    }
}

// MARK: - Parts

private typealias ExtensionSectionTitle = WorkbenchSectionTitle

/// A value read before, kept in place while reading it again failed: why, and a way to read it
/// again.
struct StaleNotice: View {
    let text: String
    let onRetry: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.amberText)
                .accessibilityHidden(true)
            Text(text)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            ActionButton(title: DesignCopy.Extensions.readAgain, role: .secondary, size: .compact, action: onRetry)
        }
        .accessibilityElement(children: .contain)
    }
}

/// A read that failed with nothing read before: why, and a way to read it again.
private struct ReadFailure: View {
    let text: String
    let onRetry: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Text(text)
                .foregroundStyle(palette.carmine)
                .fixedSize(horizontal: false, vertical: true)
            ActionButton(title: DesignCopy.Extensions.readAgain, role: .secondary, size: .compact, action: onRetry)
        }
    }
}

/// A bar in the exact place of text still being read.
struct SkeletonBar: View {
    var width: CGFloat?
    var height: CGFloat = 9

    @Environment(\.palette) private var palette

    var body: some View {
        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
            .fill(palette.e4.opacity(0.7))
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
            .accessibilityHidden(true)
    }
}

/// The detail while the list is first read: bars where the name, the grants and the actions go.
private struct ExtensionDetailSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SkeletonBar(width: 160, height: 12)
            SkeletonBar(width: 360)
            ForEach(0..<6, id: \.self) { _ in
                HStack(spacing: 12) {
                    SkeletonBar(width: 110)
                    SkeletonBar()
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DesignCopy.Extensions.loading)
    }
}

private struct ExtensionPlaceholder<Action: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder let action: Action

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.ravine(.body, weight: .medium))
                .foregroundStyle(palette.ink2)
            if let detail {
                Text(detail)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
                    .multilineTextAlignment(.center)
            }
            action
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
