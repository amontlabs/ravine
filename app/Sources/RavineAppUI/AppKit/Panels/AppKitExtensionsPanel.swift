import AppKit
import Observation
import RavineAppCore
import RavineClient
import UniformTypeIdentifiers

/// Every extension the engine holds (`import-then-install`): on the left the list, each with where it
/// stands on the computer picked; on the right the one picked, with every grant it brings, what
/// installing or enabling it would change on that computer, and the plain text of each file it is made
/// of. Importing a manifest changes no computer; installing and enabling confirm the digest shown.
final class AppKitExtensionsPanel: PanelPane {
    private typealias Copy = DesignCopy.Extensions
    private typealias ID = RavineAccessibilityID
    static let width: CGFloat = 880, height: CGFloat = 560

    /// How the window shows it.
    static func panel(_ model: ShellModel) -> OverlayPanel {
        OverlayPanel(view: AppKitExtensionsPanel(model), title: Copy.title, id: ID.panelExtensions, width: width, top: 56, dims: false)
    }

    /// What the person picked in the panel.
    @MainActor @Observable final class Picks {
        /// The computer picked; the one shown falls back to another when this one is dropped.
        var computer: UInt64?
        var row: String?
        var file = "manifest.json"
        /// The port of this Mac whose grant waits for a second press.
        var granting: UInt16?
    }

    let picks = Picks()
    /// Asks for a manifest on this Mac: nil when the person chose none.
    var chooseFile: @MainActor () -> URL? = {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }
    let computers = PanelPicker<UInt64>(label: Copy.pickComputer, id: nil, placeholder: "Computer")
    let importFile = OpticalButton(Copy.importFile, id: ID.panelExtensionsImport, tip: Copy.importWhy)
    private let header: PanelHead
    private let counts = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small)
    private let list = Stack.column(spacing: 1), detail = Stack.column(spacing: 8), actions = PanelFoot()
    private let file = FileText()

    init(_ model: ShellModel) {
        header = PanelHead(
            Copy.title, closeID: ID.panelExtensionsClose, beside: [counts],
            trailing: [OpticalLabel(Copy.on, .ink3, size: Plex.Size.small), computers, importFile], height: DesignTokens.Layout.lensbarHeight)
        super.init(model, background: .e2)
        picks.computer = model.store.activeComputerId ?? model.store.projection?.computers.first?.id
        computers.fix(width: 150)
        let listBox = Pane(), detailBox = Pane()
        listBox.pin(list, x: 6, y: 6)
        detailBox.pin(detail, x: 16, y: 12)
        let left = PanelScroll(listBox, fills: true)
        left.fix(width: 268)
        let right = Stack.column([PanelScroll(detailBox, fills: true), actions], spacing: 0)
        let body = Stack.row([left, OpticalDivider(vertical: true), right], spacing: 0)
        for side in [left, right] { side.heightAnchor.constraint(equalTo: body.heightAnchor).isActive = true }
        pin(Stack.column([header, OpticalDivider(), body], spacing: 0))
        // The window may be lower than the panel is high.
        let high = heightAnchor.constraint(equalToConstant: Self.height)
        high.priority = .defaultHigh
        high.isActive = true
        header.close.onPress = { [weak self] in self?.model.shell.close(.extensions) }
        computers.onPick = { [picks] in picks.computer = $0 }
        importFile.onPress = { [weak self] in self?.importManifest() }
    }

    // MARK: What it shows

    /// The computer shown: the one picked while the state shown has it, else the first one, else none, so
    /// a dropped computer never leaves every row `Not installed`.
    var computer: UInt64? { ExtensionsPanel.shown(picked: picks.computer, computers: model.store.projection?.computers.map(\.id) ?? []) }

    var rows: [ExtensionCatalogRow] {
        ExtensionCatalog.rows(list: model.store.extensionList.value, projection: model.store.projection, computer: computer)
    }

    /// The extension shown, and marked in the list: the one picked while there is one, else the first.
    var shown: ExtensionCatalogRow? {
        let rows = rows, id = ExtensionsPanel.shownRow(selected: picks.row, rows: rows.map(\.id))
        return rows.first { $0.id == id }
    }

    override func update() {
        let store = model.store, read = store.extensionList, rows = rows, computer = computer, shown = shown
        // An action is sent in the history the panel was written in.
        let history = store.projection?.history
        counts.text = read.value == nil ? "" : ExtensionsPanel.countsText(ExtensionCatalog.counts(rows))
        computers.show((store.projection?.computers ?? []).map { .init(value: $0.id, title: $0.name, detail: $0.networkMode.rawValue) }, selected: computer)
        importFile.isBusy = store.extensionImport == .importing
        importFile.isEnabled = store.connectionState.isLive || importFile.isBusy

        var listed: [PanelBlock] = notice(store.extensionImport).map { [$0] } ?? []
        if let value = read.value, !value.store.loaded {
            listed.append(.note(.amber, [Copy.storeRefused, value.store.refused].compactMap { $0 }.joined(separator: ": ")))
        }
        if read.value == nil, read.error == nil {
            listed.append(.reading(Copy.loading, widths: (0..<8).map { CGFloat(90 + ($0 * 37) % 70) }, rowHeight: 30))
        } else if read.value != nil {
            listed += rows.map { row in
                let isPicked = row.id == shown?.id
                return PanelBlock("row.\(row.id).\(row.name).\(row.origin).\(row.status?.rawValue ?? "").\(isPicked)") { [picks] in
                    ExtensionCatalogRowView(row, isPicked: isPicked) { (picks.row, picks.file) = (row.id, "manifest.json") }
                }
            }
        }
        list.show(listed)

        if read.value == nil, let error = read.error {
            detail.show([placeholder(Copy.notRead, error.userMessage, Copy.readAgain) { Task { await store.loadExtensions() } }])
            actions.isHidden = true
        } else if read.value == nil {
            detail.show([.reading(Copy.loading, widths: [160, 360, 300, 320, 280, 340, 260])])
            actions.isHidden = true
        } else if let shown {
            detail.show(described(shown, on: computer, history: history))
            actions.row.show(offered(shown, on: computer, history: history))
            actions.isHidden = false
        } else {
            detail.show([placeholder(Copy.empty, nil, Copy.importFile) { [weak self] in self?.importManifest() }])
            actions.isHidden = true
        }
    }

    /// What the last import said: kept, refused with the file, the line and what is wrong there, or failed.
    private func notice(_ state: ExtensionImportState) -> PanelBlock? {
        switch state {
        case .idle, .importing: nil
        case .imported: .text(Copy.imported)
        case .refused(let refusal): .text(ExtensionImportNotice.refusalText(refusal), .carmine, size: Plex.Size.caption, face: .mono, selects: true)
        case .failed(let error): .text(error.userMessage, .carmine)
        case .unreadable(let why): .text("\(Copy.unreadable): \(why)", .carmine, selects: true)
        }
    }

    private func placeholder(_ title: String, _ more: String?, _ action: String, _ press: @escaping @MainActor () -> Void) -> PanelBlock {
        PanelBlock("placeholder.\(title).\(more ?? "")") {
            let words: [NSView?] = [
                OpticalLabel(title, .ink2, weight: .medium), more.map { OpticalLabel($0, .ink3, size: Plex.Size.small, lines: 0) },
                OpticalButton(action, compact: true, onPress: press),
            ]
            let column = Stack.column(words.compactMap { $0 }, spacing: 8, fills: false)
            column.alignment = .centerX
            let box = Pane()
            box.center(column)
            box.fix(height: 200)
            return box
        }
    }

    // MARK: One extension

    private func tag(_ text: String, _ tone: OpticalBadge.Tone = .neutral, why: String? = nil) -> OpticalBadge {
        let badge = OpticalBadge(text.uppercased(), tone)
        badge.toolTip = why
        return badge
    }

    /// The title of a part of the detail, with what it is about beside it.
    private func title(_ text: String, _ about: String? = nil) -> PanelBlock {
        PanelBlock("title.\(text).\(about ?? "")") {
            let box = Pane()
            let parts: [NSView?] = [OpticalLabel.heading(text), about.map { OpticalLabel($0, .ink3, face: .mono, size: Plex.Size.micro) }, panelGap()]
            box.pin(Stack.row(parts.compactMap { $0 }), y: 3)
            return box
        }
    }

    /// A value read before, or not read at all, with why and the way to read it again.
    private func unread(_ text: String, isStale: Bool, _ row: ExtensionCatalogRow, _ computer: UInt64?) -> PanelBlock {
        let store = model.store
        return PanelBlock("unread.\(text).\(isStale)") {
            let said = OpticalLabel(text, isStale ? .ink3 : .carmine, size: Plex.Size.small, lines: 2)
            said.setContentHuggingPriority(.init(200), for: .horizontal)
            let again = OpticalButton(Copy.readAgain, compact: true) { Task { await store.loadExtensionInspect(id: row.id, computer: computer) } }
            let parts: [NSView?] = [isStale ? PanelTone.amber.mark(size: 10) : nil, said, again]
            return Stack.row(parts.compactMap { $0 })
        }
    }

    private func described(_ row: ExtensionCatalogRow, on computer: UInt64?, history: String?) -> [PanelBlock] {
        let store = model.store, inspect = store.extensionInspect(id: row.id, computer: computer), isMissing = row.origin == .missing
        var blocks = [PanelBlock("name.\(row.id).\(row.name).\(row.origin)") { [weak self] in
            let name = OpticalLabel(row.name, weight: .semibold), id = OpticalLabel(row.id, .ink3, face: .mono, size: Plex.Size.small)
            id.isSelectable = true
            let origin = self?.tag(ExtensionOriginMark.word(row.origin), isMissing ? .attention : .neutral, why: isMissing ? Copy.missingWhy : nil)
            let parts: [NSView?] = [name, id, origin, isMissing ? nil : self?.tag(Copy.noComputer), panelGap()]
            return Stack.row(parts.compactMap { $0 })
        }]
        guard !isMissing else { return blocks + [.text(Copy.missingWhy)] }
        if let about = row.about { blocks.append(.text(about)) }
        if let grants = inspect?.value?.grants ?? row.grants { blocks += [title(Copy.grants)] + granted(grants, on: store.host) }
        if let error = inspect?.error, inspect?.value != nil {
            blocks.append(unread("\(Copy.stale) · \(error.userMessage)", isStale: true, row, computer))
        }

        let target = computer.flatMap { store.projection?.computer($0) }
        blocks.append(title(Copy.changes, target?.name))
        var changes: [PanelBlock]
        if computer == nil {
            changes = [.text(Copy.pickComputer, .ink3, face: .mono)]
        } else if let plan = inspect?.value?.plan {
            let lines = ExtensionPlanLines.lines(plan, on: store.host)
            changes = lines.isEmpty ? [.text(Copy.nothingChanges, .ink3, face: .mono)] : lines.map { .text($0, .ink, face: .mono, selects: true) }
            // Reading a subscription's sign-in is warned of beside the change, before it is turned on.
            let signIn = SubscriptionSignIn.reads(in: plan)
            if !signIn.isEmpty {
                changes.append(PanelBlock("signIn.\(signIn)") {
                    let note = NoteBox(.amber, "\(DesignCopy.Presets.signInWarning) \(signIn.joined(separator: ", "))")
                    note.setAccessibilityElement(true)
                    note.setAccessibilityIdentifier(ID.panelExtensionsSignInWarning)
                    return note
                })
            }
        } else if let error = inspect?.error {
            changes = [unread(error.userMessage, isStale: false, row, computer)]
        } else {
            changes = [.reading(Copy.loading, widths: [220, 180])]
        }
        blocks.append(.group("changes", changes, spacing: 2, x: 0, y: 0))

        let presets = (inspect?.value?.grants ?? row.grants)?.servicePresets ?? []
        if !presets.isEmpty, let target {
            blocks += [title(Copy.services, target.name)] + services(presets, on: target, isEnabled: row.status == .installed, history: history)
        }

        let files = inspect?.value?.files ?? []
        blocks.append(title(Copy.files, files.isEmpty ? nil : "\(files.count)"))
        if files.isEmpty, inspect?.value == nil, let error = inspect?.error {
            // Not read, and nothing read before: say so, never bars that wait forever.
            blocks.append(unread(error.userMessage, isStale: false, row, computer))
        } else if files.isEmpty {
            blocks.append(inspect?.value == nil ? .reading(Copy.loading, widths: [260, 200, 230]) : .text(Copy.none, .ink3, face: .mono))
        } else {
            let current = files.first { $0.name == picks.file } ?? files[0]
            blocks.append(PanelBlock("tabs.\(files.map(\.name)).\(current.name)") { [picks] in
                let tabs = files.map { file -> NSView in
                    let tab = OpticalButton(file.name, style: .subtle, compact: true) { picks.file = file.name }
                    tab.isOn = file.name == current.name
                    return tab
                }
                return Stack.row(tabs + [panelGap()], spacing: 2)
            })
            file.show(current)
            blocks.append(.kept("file", file))
        }
        return blocks
    }

    /// Every grant of an extension, as the engine's grants list them (`rule-set-shows-grants`).
    private func granted(_ grants: ExtensionGrants, on host: HostID) -> [PanelBlock] {
        func said(_ text: String, _ paint: Paint = .ink) -> NSView {
            let label = OpticalLabel(text, paint, face: .mono, size: Plex.Size.small, lines: 0)
            label.isSelectable = true
            label.setContentHuggingPriority(.init(200), for: .horizontal)
            return label
        }
        /// A grant by its name, with every value of it: `lines` say what the views show.
        func pair(_ key: String, _ lines: [String], _ views: @escaping @MainActor () -> [NSView]) -> PanelBlock {
            PanelBlock("grant.\(key).\(lines)") {
                let name = OpticalLabel(key, .ink3, size: Plex.Size.small)
                name.fix(width: 120)
                let row = Stack.row([name, Stack.column(lines.isEmpty ? [said(Copy.none, .ink3)] : views(), spacing: 4)], spacing: 12)
                row.alignment = .top
                return row
            }
        }
        func all(_ key: String, _ items: [String]) -> PanelBlock { pair(key, items) { [said(items.joined(separator: ", "))] } }
        let rules = grants.rules.list, templates = grants.secretTemplates.map(ExtensionGrantsView.templateLine)
        let ports = grants.servicePresets.map {
            CopyTemplate.fill(ServiceCopy.on(host, Copy.servicePreset), ["port": String($0.port), "name": $0.name])
        }
        // One rule, whole however long it is: what it does, to what and where, and what it asks.
        let ruled = pair(Copy.rules, rules.map { "\($0.id) \($0.action.rawValue) \(ExtensionGrantsView.ruleWhat($0)) \($0.ask ?? "")" }) { [weak self] in
            rules.map { rule -> NSView in
                let tone: OpticalBadge.Tone = rule.action == .allow ? .neutral : rule.action == .hold ? .attention : .alert
                let what = said("\(ExtensionGrantsView.ruleWhat(rule))  \(ExtensionGrantsView.ruleWhere(rule))")
                let parts: [NSView?] = [self?.tag(rule.action.rawValue, tone), what]
                let line = Stack.row(parts.compactMap { $0 })
                line.alignment = .top
                let ask = rule.ask.map { OpticalLabel($0, .ink2, size: Plex.Size.small, lines: 0) }
                return ask.map { Stack.column([line, $0], spacing: 2) } ?? line
            }
        }
        return [
            all(Copy.hostsToAllow, grants.hostsToAllow), all(Copy.hostsToRead, grants.hostsToRead),
            pair(Copy.secretTemplates, templates) { templates.map { said($0) } }, ruled, all(Copy.services, ports),
            all(Copy.decoders, grants.decoders), all(Copy.panels, grants.panels),
        ]
    }

    /// The ports of your Mac its presets name, with the grant as a step of its own on the computer
    /// picked: shown whatever the plan says, and never part of enabling.
    private func services(_ presets: [ExtensionServicePreset], on computer: ComputerRow, isEnabled: Bool, history: String?) -> [PanelBlock] {
        let store = model.store, picks = picks, isLive = store.connectionState.isLive
        return presets.flatMap { preset -> [PanelBlock] in
            let port = preset.port, key = ActionKey.service(computer: computer.id, port: port), isBusy = store.actions[key] != nil
            let places = ["port": String(port), "name": preset.name, "computer": computer.name]
            var blocks = [PanelBlock.text(CopyTemplate.fill(ServiceCopy.on(store.host, Copy.servicePreset), places), .ink)]
            if computer.services.contains(where: { $0.port == port }) {
                blocks.append(.text(Copy.serviceGrantedAlready, .ink3, size: Plex.Size.caption, face: .mono))
            } else if isEnabled, picks.granting == port {
                blocks.append(.text(Copy.serviceGrantStepWhy, .ink3))
                // A rule outlives the grant it was made for: what decides the calls is said before the grant.
                if let kept = ServiceRulesKept.kept(store.projection?.rules ?? [], computer: computer.id, port: port) {
                    blocks.append(.text(kept.text, .ink))
                    if kept.allCalls { blocks.append(.note(.amber, DesignCopy.Hosts.serviceAllCallsWarning)) }
                }
                blocks.append(PanelBlock("grant.\(computer.id).\(port).\(history ?? "").\(isLive).\(isBusy)") {
                    let cancel = OpticalButton(DesignCopy.Hosts.serviceCancel, compact: true) { picks.granting = nil }
                    let grant = OpticalButton(DesignCopy.Hosts.serviceGrant, style: .primary, compact: true, id: "service.preset.\(port).grant") {
                        picks.granting = nil
                        store.submit(.grantService(computer: computer.id, port: port, name: ServicePresetLines.grantName(preset)), history: history)
                    }
                    (grant.isBusy, grant.isEnabled) = (isBusy, isLive)
                    return Stack.row([panelGap(), cancel, grant], spacing: 6)
                })
            } else if isEnabled {
                blocks.append(PanelBlock("step.\(computer.id).\(port).\(isLive).\(isBusy)") {
                    let step = OpticalButton(
                        CopyTemplate.fill(ServiceCopy.on(store.host, Copy.serviceGrantStep), places), compact: true, id: "service.preset.\(port)"
                    ) { picks.granting = port }
                    (step.isBusy, step.isEnabled) = (isBusy, isLive)
                    return Stack.row([step, panelGap()])
                })
            }
            if let problem = store.lastProblem(key) { blocks.append(.note(.bad, problem)) }
            return blocks
        }
    }

    /// The foot of the detail: where the extension stands on the computer picked, and what it offers
    /// there. Installing and enabling send the digest of the inspection shown, once it is read.
    private func offered(_ row: ExtensionCatalogRow, on computer: UInt64?, history: String?) -> [PanelBlock] {
        let store = model.store, isLive = store.connectionState.isLive, digest = store.extensionInspect(id: row.id, computer: computer)?.value?.digest
        let onKey = computer.map { ActionKey.extensionOn(computer: $0, id: row.id) }, removeKey = ActionKey.extension(id: row.id)
        var blocks: [PanelBlock] = []
        if let computer, let status = row.status {
            let name = store.projection?.computer(computer)?.name ?? "#\(computer)"
            blocks.append(.text("\(Copy.on) \(name) · \(ExtensionStatusWord.text(status))", .ink2, face: .mono, lines: 1))
        }
        if let problem = problem(row, on: computer) { blocks.append(.text(problem, .carmine, lines: 2)) }
        blocks.append(.gap)
        if let underWay = onKey.flatMap({ store.actions[$0] }) ?? store.actions[removeKey] {
            let text = underWay.kind.progressText
            return blocks + [PanelBlock("underWay.\(text)") { Stack.row([Spinner(size: 11), OpticalLabel(text, .ink2, size: Plex.Size.small, weight: .medium)]) }]
        }
        return blocks + row.offers.map { offer in
            let action = computer.flatMap { ExtensionCatalog.action(offer, id: row.id, computer: $0, shownDigest: digest) }
                ?? (offer == .remove ? .removeExtension(id: row.id) : nil)
            let isOffered = isLive && action != nil
            let on = computer.map { "\($0)" } ?? ""
            return PanelBlock("offer.\(row.id).\(offer.rawValue).\(on).\(digest ?? "").\(history ?? "").\(isOffered)") {
                let isMain = offer == .install || offer == .enable
                let button = OpticalButton(
                    ExtensionActionsBar.title(offer), style: isMain ? .primary : .raised, id: "\(ID.panelExtensions).\(offer.rawValue)"
                ) { if let action { store.submit(action, history: history) } }
                button.isEnabled = isOffered
                // What it changes is told whole, also where it takes more than a tooltip's six words.
                button.toolTip = ExtensionActionsBar.why(offer)
                button.setAccessibilityHelp(ExtensionActionsBar.why(offer))
                return button
            }
        }
    }

    /// Why the last action on the extension stopped, on the computer picked or on its manifest.
    private func problem(_ row: ExtensionCatalogRow, on computer: UInt64?) -> String? {
        computer.flatMap { ExtensionActionsBar.problem(model.store, .extensionOn(computer: $0, id: row.id)) }
            ?? ExtensionActionsBar.problem(model.store, .extension(id: row.id))
    }

    // MARK: What it does

    override func mounted(_ isMounted: Bool) { if !isMounted { model.store.clearExtensionImport() } }

    /// The list and the inspection read before show at once. They are read again each time the panel
    /// opens, when the extension or the computer picked changes, and on every connection, state read
    /// again or history changed.
    override func follow() -> [Task<Void, Never>] {
        struct Inspected: Equatable {
            let reload: WorkspaceReload<ExtensionInspectKey>
            let isMissing: Bool
        }
        func inspect(_ key: ExtensionInspectKey, in store: RavineStore) {
            guard store.connectionState.isLive else { return }
            Task { await store.loadExtensionInspect(id: key.id, computer: key.computer) }
        }
        return [
            followShell { [model] in WorkspaceReload(id: "extensions", store: model.store) } _: { [model] _, _ in
                guard model.store.connectionState.isLive else { return }
                Task { await model.store.loadExtensions() }
            },
            // The computer picked was dropped: the one shown in its place becomes the one picked.
            followShell { [weak self] in self?.computer } _: { [weak self] _, shown in
                if let self, self.picks.computer != shown { self.picks.computer = shown }
            },
            followShell { [model] in model.store.extensionImport } _: { [picks] _, state in
                if case .imported(let id, _) = state { picks.row = id }
            },
            followShell { [weak self] () -> Inspected? in
                guard let self, let row = self.shown else { return nil }
                let key = ExtensionInspectKey(id: row.id, computer: self.computer)
                return Inspected(reload: WorkspaceReload(id: key, store: self.model.store), isMissing: row.origin == .missing)
            } _: { [model] _, shown in
                if let shown, !shown.isMissing { inspect(shown.reload.id, in: model.store) }
            },
            // A refusal that the manifest changed since it was shown asks for the inspection again.
            followShell { [weak self] in self.flatMap { panel in panel.shown.flatMap { panel.problem($0, on: panel.computer) } } } _: {
                [weak self] _, problem in
                guard let self, problem != nil, let row = self.shown, row.origin != .missing else { return }
                inspect(ExtensionInspectKey(id: row.id, computer: self.computer), in: self.model.store)
            },
        ]
    }

    /// The file is read off the main actor, never past the most the engine takes; one not read says why.
    private func importManifest() {
        guard let url = chooseFile() else { return }
        let store = model.store
        Task { _ = await store.importExtension(file: url) }
    }
}

/// One extension of the list: its name, where it comes from, and where it stands on the computer picked.
final class ExtensionCatalogRowView: Pressable {
    private let isPicked: Bool

    init(_ row: ExtensionCatalogRow, isPicked: Bool, onPress: @escaping @MainActor () -> Void) {
        self.isPicked = isPicked
        let status = row.status.map(ExtensionStatusWord.text)
        super.init(label: [row.name, status].compactMap { $0 }.joined(separator: ", "), id: nil)
        self.onPress = onPress
        let name = OpticalLabel(row.name, size: Plex.Size.small, weight: .medium)
        let origin = row.origin == .shipped ? nil : OpticalBadge(ExtensionOriginMark.word(row.origin).uppercased(), row.origin == .missing ? .attention : .neutral)
        let paint: Paint = row.status == .installed ? .ink : row.status == .disabled ? .amberText : .ink3
        let stands = status.map { OpticalLabel($0, paint, face: .mono, size: Plex.Size.caption) }
        stands?.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let parts: [NSView?] = [name, panelGap(), origin, stands]
        pin(Stack.row(parts.compactMap { $0 }), x: 8)
        fix(height: 30)
        setAccessibilitySelected(isPicked)
        guard isPicked else { return }
        // The crosshair of what is selected, in Clay.
        let bar = Pane(background: .clay)
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor), bar.widthAnchor.constraint(equalToConstant: 2),
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 5), bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])
    }

    override func updateLayer() {
        super.updateLayer()
        plate.style = isPicked || phase != .rest ? .flat(.e3) : nil
    }
}

/// The plain text of one file of an extension, as long and as wide as it is, to read and to copy.
final class FileText: Pane {
    private let text = OpticalLabel("", .ink2, face: .mono, size: Plex.Size.caption, lines: 0)
    private let scroll = NSScrollView()

    init() {
        super.init()
        text.isSelectable = true
        text.lineBreakMode = .byClipping
        text.translatesAutoresizingMaskIntoConstraints = false
        let holder = Holder()
        holder.translatesAutoresizingMaskIntoConstraints = false
        holder.pin(text, x: 10, y: 10)
        scroll.documentView = holder
        scroll.drawsBackground = false
        (scroll.hasVerticalScroller, scroll.hasHorizontalScroller, scroll.autohidesScrollers) = (true, true, true)
        NSLayoutConstraint.activate([
            holder.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            holder.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
        ])
        pin(PlateView(.recessed))
        pin(scroll)
        fix(height: 240)
    }

    func show(_ file: ExtensionFile) {
        text.text = file.text
        scroll.setAccessibilityLabel(file.name)
    }

    private final class Holder: NSView { override var isFlipped: Bool { true } }
}
