import AppKit
import Observation
import RavineAppCore
import RavineClient
import UniformTypeIdentifiers

/// Every extension the engine holds (`import-then-install`): on the left the list, each with where it
/// stands on the computer picked; on the right the one picked, with every grant it brings, what
/// installing or enabling it would change on that computer, and the plain text of each file it is made
/// of. Importing a manifest changes no computer; installing and enabling confirm the digest shown.
final class ExtensionsPanel: PanelPane {
    private typealias Copy = DesignCopy.Extensions
    private typealias ID = RavineAccessibilityID
    static let width: CGFloat = 880, height: CGFloat = 560

    /// How the window shows it.
    static func panel(_ model: ShellModel) -> OverlayPanel {
        OverlayPanel(view: ExtensionsPanel(model), title: Copy.title, id: ID.panelExtensions, width: width, top: 56, dims: false)
    }

    /// What the person picked in the panel.
    @MainActor @Observable final class Picks {
        /// The computer picked; the one shown falls back to another when this one is dropped.
        var computer = HistoryPick<UInt64>() { didSet { granting.set(nil, in: nil) } }
        var row: String? { didSet { granting.set(nil, in: nil) } }
        var file = "manifest.json"
        /// The port of this Mac whose grant waits for a second press, for the computer and the extension it was
        /// asked for.
        var granting = HistoryPick<UInt16>()
    }

    let picks = Picks()
    /// Asks for a manifest on this Mac: nil when the person chose none.
    var chooseFile: @MainActor () -> URL? = {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }
    let computers = OpticalPicker("Computer", label: Copy.pickComputer, width: 150)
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
        picks.computer.set(model.window.activeComputerId ?? model.bridge.projection?.computers.first?.id, in: model.bridge.projection?.history)
        let listBox = Pane(), detailBox = Pane()
        listBox.pin(list, x: 6, y: 6)
        detailBox.pin(detail, x: 16, y: 12)
        let left = OpticalScroll(listBox, fills: true), right = Stack.column([OpticalScroll(detailBox, fills: true), actions], spacing: 0)
        left.fix(width: 268)
        let body = Stack.filled([left, OpticalDivider(vertical: true), right], spacing: 0), whole = Stack.column([header, OpticalDivider(), body], spacing: 0)
        for side in [left, right] { side.heightAnchor.constraint(equalTo: body.heightAnchor).isActive = true }
        for column in [right, whole] { column.distribution = .fill }
        pin(whole)
        // The window may be lower than the panel is high.
        let high = heightAnchor.constraint(equalToConstant: Self.height)
        high.priority = .defaultHigh
        high.isActive = true
        header.close.onPress = { [weak self] in self?.model.shell.close(.extensions) }
        importFile.onPress = { [weak self] in self?.importManifest() }
    }

    isolated deinit {
        PresenterDockAsks.clear(owner: self, bridge: model.bridge, window: model.window, host: model.host)
    }

    // MARK: What it shows

    private func extensionList() -> LoadState<ExtensionList> {
        (try? model.bridge.kept(.extensions, on: model.host)) ?? LoadState()
    }

    private func extensionInspect(id: String, computer: UInt64?) -> LoadState<ExtensionInspect>? {
        try? model.bridge.kept(.extension(id: id, computer: computer), on: model.host)
    }

    /// The computer shown: the one picked while the state shown has it, else the first one, else none, so
    /// a dropped computer never leaves every row `Not installed`.
    var computer: UInt64? {
        let state = model.bridge.projection
        return Self.shown(picked: picks.computer.value(in: state?.history), computers: state?.computers.map(\.id) ?? [])
    }

    var rows: [ExtensionCatalogRow] {
        ExtensionCatalog.rows(list: extensionList().value, projection: model.bridge.projection, computer: computer)
    }

    /// The extension shown, and marked in the list: the one picked while there is one, else the first.
    var shown: ExtensionCatalogRow? {
        let rows = rows, id = Self.shownRow(selected: picks.row, rows: rows.map(\.id))
        return rows.first { $0.id == id }
    }

    private func syncAsks() {
        var asks: [PresenterAsk] = [.extensions]
        if let row = shown, row.origin != .missing {
            asks.append(.extension(id: row.id, computer: computer))
        }
        PresenterDockAsks.set(asks, owner: self, bridge: model.bridge, window: model.window, host: model.host)
    }

    override func update() {
        let bridge = model.bridge, win = model.window, host = model.host
        let read = extensionList(), rows = rows, computer = computer, shown = shown
        if window != nil { syncAsks() }
        // An action is sent in the history the panel was written in.
        let history = bridge.projection?.history
        counts.text = read.value == nil ? "" : Self.countsText(ExtensionCatalog.counts(rows))
        computers.show((bridge.projection?.computers ?? []).map { row in
            .init(id: "computer.\(row.id)", title: row.name, detail: row.networkMode.rawValue, isChecked: row.id == computer) { [picks] in
                picks.computer.set(row.id, in: history)
            }
        })
        let isImporting = win.extensionImport == .importing, canImport = bridge.connectionState(on: host).isLive && !isImporting
        importFile.isBusy = isImporting
        importFile.isEnabled = canImport || isImporting

        var listed: [PanelBlock] = notice(win.extensionImport).map { [$0] } ?? []
        if let value = read.value, !value.store.loaded {
            listed.append(.note(.attention, [Copy.storeRefused, value.store.refused].compactMap { $0 }.joined(separator: ": ")))
        }
        if read.value == nil, read.error == nil {
            listed.append(.reading(Copy.loading, widths: (0..<8).map { CGFloat(90 + ($0 * 37) % 70) }, rowHeight: 30))
        } else if read.value != nil {
            listed += rows.map { row in
                PanelBlock("row.\(row.id)", make: { ExtensionCatalogRowView() }, update: { [picks] view in
                    view.show(row, isPicked: row.id == shown?.id) { (picks.row, picks.file) = (row.id, "manifest.json") }
                })
            }
        }
        list.show(listed)

        if read.value == nil, let error = read.error {
            detail.show([Self.placeholder(Copy.notRead, detail: error.userMessage, Copy.readAgain) {
                win.tryAgain()
                try? bridge.readAgain(host)
            }])
            actions.setShown(false)
        } else if read.value == nil {
            detail.show([.reading(Copy.loading, widths: [160, 360, 300, 320, 280, 340, 260])])
            actions.setShown(false)
        } else if let shown {
            detail.show(described(shown, on: computer, history: history))
            actions.row.show(offered(shown, on: computer, history: history))
            actions.setShown(true)
        } else {
            detail.show([Self.placeholder(Copy.empty, Copy.importFile, isBusy: isImporting, isEnabled: canImport) { [weak self] in
                self?.importManifest()
            }])
            actions.setShown(false)
        }
    }

    /// What the last import said: kept, refused with the file, the line and what is wrong there, or failed.
    private func notice(_ state: ExtensionImportState) -> PanelBlock? {
        switch state {
        case .idle, .importing: nil
        case .imported: .text(Copy.imported)
        case .refused(let refusal): .text(Self.refusalText(refusal), .carmine, size: Plex.Size.caption, face: .mono, selects: true)
        case .failed(let error): .text(error.userMessage, .carmine)
        case .unreadable(let why): .text("\(Copy.unreadable): \(why)", .carmine, selects: true)
        }
    }

    private static func placeholder(
        _ title: String, detail: String? = nil, _ action: String, isBusy: Bool = false, isEnabled: Bool = true, _ press: @escaping @MainActor () -> Void
    ) -> PanelBlock {
        PanelBlock("placeholder.\(title).\(detail ?? "")") { () -> EmptyStateView in
            let said = EmptyStateView(title, detail: detail, actions: [OpticalButton(action, compact: true)])
            said.fix(height: 200)
            return said
        } update: { (said: EmptyStateView) in
            said.actions[0].isBusy = isBusy
            said.actions[0].isEnabled = isEnabled || isBusy
            said.actions[0].onPress = press
        }
    }

    // MARK: One extension

    private static func tag(_ text: String, _ tone: OpticalBadge.Tone = .neutral, why: String? = nil) -> OpticalBadge {
        OpticalBadge(text.uppercased(), tone, tip: why)
    }

    /// The title of a part of the detail, with what it is about beside it.
    private static func title(_ text: String, _ about: String? = nil) -> PanelBlock {
        PanelBlock("title.\(text).\(about ?? "")") {
            let box = Pane()
            box.pin(Stack.bar([OpticalLabel.heading(text), about.map { OpticalLabel($0, .ink3, face: .mono, size: Plex.Size.micro) }].compactMap { $0 }), y: 3)
            return box
        }
    }

    /// A value read before, or not read at all, with why and the way to read it again.
    private func unread(_ text: String, isStale: Bool, _ row: ExtensionCatalogRow, _ computer: UInt64?) -> PanelBlock {
        let mark = PanelBlock("stale") { OpticalNotice.Tone.attention.mark(size: 10) ?? NSView() }
        return .row("unread.\(text)", (isStale ? [mark] : []) + [
            .text(text, isStale ? .ink3 : .carmine, lines: 2),
            .button(Copy.readAgain) { [model] in
                model.window.tryAgain()
                try? model.bridge.readAgain(model.host)
            },
        ])
    }

    private func described(_ row: ExtensionCatalogRow, on computer: UInt64?, history: String?) -> [PanelBlock] {
        let bridge = model.bridge, host = model.host
        let inspect = extensionInspect(id: row.id, computer: computer), isMissing = row.origin == .missing
        let title = Self.title
        var blocks = [PanelBlock("name.\(row.id).\(row.name).\(row.origin)") {
            let origin = Self.tag(ExtensionOriginMark.word(row.origin), isMissing ? .attention : .neutral, why: isMissing ? Copy.missingWhy : nil)
            return Stack.bar([
                OpticalLabel(row.name, weight: .semibold), OpticalLabel(row.id, .ink3, face: .mono, size: Plex.Size.small).selectable(), origin,
            ] + (isMissing ? [] : [Self.tag(Copy.noComputer)]))
        }]
        guard !isMissing else { return blocks + [.text(Copy.missingWhy)] }
        if let about = row.about { blocks.append(.text(about)) }
        if let grants = inspect?.value?.grants ?? row.grants { blocks += [title(Copy.grants, nil)] + Self.granted(grants, on: host) }
        if let error = inspect?.error, inspect?.value != nil {
            blocks.append(unread("\(Copy.stale) · \(error.userMessage)", isStale: true, row, computer))
        }

        let target = computer.flatMap { bridge.projection?.computer($0) }
        blocks.append(title(Copy.changes, target?.name))
        var changes: [PanelBlock]
        if computer == nil {
            changes = [.text(Copy.pickComputer, .ink3, face: .mono)]
        } else if let plan = inspect?.value?.plan {
            let lines = ExtensionPlanLines.lines(plan, on: host)
            changes = lines.isEmpty ? [.text(Copy.nothingChanges, .ink3, face: .mono)] : lines.map { .text($0, .ink, face: .mono, selects: true) }
            // Reading a subscription's sign-in is warned of beside the change, before it is turned on.
            let signIn = SubscriptionSignIn.reads(in: plan)
            if !signIn.isEmpty {
                changes.append(PanelBlock("signIn.\(signIn)") {
                    let note = OpticalNotice("\(DesignCopy.Presets.signInWarning) \(signIn.joined(separator: ", "))", .attention, isBoxed: true)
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
            blocks.append(.row("tabs", files.map { [picks] file in
                .button(file.name, .subtle, isOn: file.name == current.name) { picks.file = file.name }
            } + [.gap], spacing: 2))
            file.show(current)
            blocks.append(.kept("file", file))
        }
        return blocks
    }

    /// Every grant of an extension, as the engine's grants list them (`rule-set-shows-grants`).
    private static func granted(_ grants: ExtensionGrants, on host: HostID) -> [PanelBlock] {
        func said(_ text: String, _ paint: Paint = .ink) -> NSView {
            OpticalLabel(text, paint, face: .mono, size: Plex.Size.small, lines: 0).spreading().selectable()
        }
        /// A grant by its name, with every value of it: `lines` say what the views show.
        func pair(_ key: String, _ lines: [String], _ views: @escaping @MainActor () -> [NSView]) -> PanelBlock {
            PanelBlock("grant.\(key).\(lines)") {
                let name = OpticalLabel(key, .ink3, size: Plex.Size.small)
                name.fix(width: 120)
                return Stack.led(by: name, [Stack.column(lines.isEmpty ? [said(Copy.none, .ink3)] : views(), spacing: 4)], spacing: 12)
            }
        }
        func all(_ key: String, _ items: [String]) -> PanelBlock { pair(key, items) { [said(items.joined(separator: ", "))] } }
        let rules = grants.rules.list, templates = grants.secretTemplates.map(Self.templateLine)
        let ports = grants.servicePresets.map {
            CopyTemplate.fill(ServiceCopy.on(host, Copy.servicePreset), ["port": String($0.port), "name": $0.name])
        }
        // One rule, whole however long it is: what it does, to what and where, and what it asks.
        let ruled = pair(Copy.rules, rules.map { "\($0.id) \($0.action.rawValue) \(Self.ruleWhat($0)) \($0.ask ?? "")" }) {
            rules.map { rule -> NSView in
                let tone: OpticalBadge.Tone = rule.action == .allow ? .neutral : rule.action == .hold ? .attention : .alert
                let what = said("\(Self.ruleWhat(rule))  \(Self.ruleWhere(rule))")
                let line = Stack.led(by: tag(rule.action.rawValue, tone), [what])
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
        let bridge = model.bridge, win = model.window, host = model.host, picks = picks, isLive = bridge.connectionState(on: host).isLive
        return presets.flatMap { preset -> [PanelBlock] in
            let port = preset.port, key = ActionKey.service(computer: computer.id, port: port), isBusy = bridge.actions[key] != nil
            let places = ["port": String(port), "name": preset.name, "computer": computer.name]
            var blocks = [PanelBlock.text(CopyTemplate.fill(ServiceCopy.on(host, Copy.servicePreset), places), .ink)]
            if computer.services.contains(where: { $0.port == port }) {
                blocks.append(.text(Copy.serviceGrantedAlready, .ink3, size: Plex.Size.caption, face: .mono))
            } else if isEnabled, picks.granting.value(in: history) == port {
                blocks.append(.text(Copy.serviceGrantStepWhy, .ink3))
                // A rule outlives the grant it was made for: what decides the calls is said before the grant.
                if let kept = ServiceRulesKept.kept(bridge.projection?.rules ?? [], computer: computer.id, port: port) {
                    blocks.append(.text(kept.text, .ink))
                    if kept.allCalls { blocks.append(.note(.attention, DesignCopy.Hosts.serviceAllCallsWarning)) }
                }
                blocks.append(.row("grant.\(port)", [
                    .gap, .button(DesignCopy.Hosts.serviceCancel) { picks.granting.set(nil, in: nil) },
                    .button(DesignCopy.Hosts.serviceGrant, .primary, id: "service.preset.\(port).grant", isBusy: isBusy, isEnabled: isLive) {
                        picks.granting.set(nil, in: nil)
                        bridge.send(.grantService(computer: computer.id, port: port, name: ServicePresetLines.grantName(preset)), on: host, window: win, history: history)
                    },
                ], spacing: 6))
            } else if isEnabled {
                let step = CopyTemplate.fill(ServiceCopy.on(host, Copy.serviceGrantStep), places)
                blocks.append(.row("step.\(port)", [.button(step, id: "service.preset.\(port)", isBusy: isBusy, isEnabled: isLive) {
                    picks.granting.set(port, in: history)
                }, .gap]))
            }
            if let problem = bridge.lastProblem(key, on: host) { blocks.append(.note(.alert, problem)) }
            return blocks
        }
    }

    /// The foot of the detail: where the extension stands on the computer picked, and what it offers
    /// there. Installing and enabling send the digest of the inspection shown, once it is read.
    private func offered(_ row: ExtensionCatalogRow, on computer: UInt64?, history: String?) -> [PanelBlock] {
        let bridge = model.bridge, win = model.window, host = model.host
        let isLive = bridge.connectionState(on: host).isLive, digest = extensionInspect(id: row.id, computer: computer)?.value?.digest
        let onKey = computer.map { ActionKey.extensionOn(computer: $0, id: row.id) }, removeKey = ActionKey.extension(id: row.id)
        var blocks: [PanelBlock] = []
        if let computer, let status = row.status {
            let name = bridge.projection?.computer(computer)?.name ?? "#\(computer)"
            blocks.append(.text("\(Copy.on) \(name) · \(ExtensionStatusWord.text(status))", .ink2, face: .mono, lines: 1))
        }
        if let problem = problem(row, on: computer) { blocks.append(.text(problem, .carmine, lines: 2)) }
        blocks.append(.gap)
        if let underWay = onKey.flatMap({ bridge.actions[$0] }) ?? bridge.actions[removeKey] {
            return blocks + [.busy(underWay.kind.progressText)]
        }
        return blocks + row.offers.map { offer in
            let action = computer.flatMap { ExtensionCatalog.action(offer, id: row.id, computer: $0, shownDigest: digest) }
                ?? (offer == .remove ? .removeExtension(id: row.id) : nil)
            let isMain = offer == .install || offer == .enable, button = PanelBlock.button(
                Self.offerTitle(offer), isMain ? .primary : .raised, id: "\(ID.panelExtensions).\(offer.rawValue)",
                isEnabled: isLive && action != nil
            ) { if let action { bridge.send(action, on: host, window: win, history: history) } }
            return PanelBlock(button.id, make: button.make) { view in
                button.update?(view)
                // What it changes is told whole, also where it takes more than a tooltip's six words.
                view.toolTip = Self.offerWhy(offer)
                view.setAccessibilityHelp(Self.offerWhy(offer))
            }
        }
    }

    /// Why the last action on the extension stopped, on the computer picked or on its manifest.
    private func problem(_ row: ExtensionCatalogRow, on computer: UInt64?) -> String? {
        computer.flatMap { Self.problem(model.bridge, .extensionOn(computer: $0, id: row.id), on: model.host) }
            ?? Self.problem(model.bridge, .extension(id: row.id), on: model.host)
    }

    // MARK: What it does

    override func mounted(_ isMounted: Bool) {
        guard isMounted else {
            model.shell.clearInlineOverlayEscape(for: .panel(.extensions))
            PresenterDockAsks.clear(owner: self, bridge: model.bridge, window: model.window, host: model.host)
            return model.window.clearExtensionImport()
        }
        syncAsks()
        // Escape takes back a grant that waits for its second press, then closes the panel.
        model.shell.registerInlineOverlayEscape(for: .panel(.extensions)) { [picks, model] in
            guard picks.granting.value(in: model.bridge.projection?.history) != nil else { return false }
            picks.granting.set(nil, in: nil)
            return true
        }
    }

    /// The list and the inspection read before show at once. They are kept up to date by the
    /// presenter via `docks` while the panel is open.
    override func follow() -> [Task<Void, Never>] {
        return [
            // The computer picked was dropped: the one shown in its place becomes the one picked.
            followValue { [weak self] in self?.computer } _: { [weak self] _, shown in
                guard let self else { return }
                let history = self.model.bridge.projection?.history
                if self.picks.computer.value(in: history) != shown { self.picks.computer.set(shown, in: history) }
            },
            followValue { [model] in model.window.extensionImport } _: { [picks] _, state in
                if case .imported(let id, _) = state { picks.row = id }
            },
            followValue { [weak self] () -> ExtensionInspectKey? in
                guard let self, let row = self.shown, row.origin != .missing else { return nil }
                return ExtensionInspectKey(id: row.id, computer: self.computer)
            } _: { [weak self] _, _ in
                self?.syncAsks()
            },
            // A refusal that the manifest changed since it was shown asks for the inspection again.
            followValue { [weak self] in self.flatMap { panel in panel.shown.flatMap { panel.problem($0, on: panel.computer) } } } _: {
                [weak self] _, problem in
                guard let self, problem != nil, let row = self.shown, row.origin != .missing else { return }
                try? self.model.bridge.readAgain(self.model.host)
            },
        ]
    }

    /// The file is read off the main actor, never past the most the engine takes; one not read says why.
    private func importManifest() {
        guard let url = chooseFile() else { return }
        let bridge = model.bridge, win = model.window, host = model.host
        Task { _ = await win.importExtension(file: url, via: bridge, on: host) }
    }
}

/// One extension of the list: its name, where it comes from, and where it stands on the computer picked.
final class ExtensionCatalogRowView: RowButton {
    private let name = OpticalLabel("", size: Plex.Size.small, weight: .medium), origin = OpticalBadge()
    private let stands = OpticalLabel("", face: .mono, size: Plex.Size.caption).holding(.defaultHigh)
    /// The crosshair of what is selected, in Clay.
    private lazy var crosshair = edgeBar(.clay, y: 5)

    init() { super.init([name, Stack.gap(), origin, stands], lit: .e3, height: 30, x: 8, spacing: 8) }

    func show(_ row: ExtensionCatalogRow, isPicked: Bool, onPress: @escaping @MainActor () -> Void) {
        let status = row.status.map(ExtensionStatusWord.text)
        self.onPress = onPress
        isOn = isPicked
        crosshair.isHidden = !isPicked
        name.text = row.name
        origin.isHidden = row.origin == .shipped
        origin.text = ExtensionOriginMark.word(row.origin).uppercased()
        origin.tone = row.origin == .missing ? .attention : .neutral
        stands.say(status)
        stands.paint = row.status == .installed ? .ink : row.status == .disabled ? .amberText : .ink3
        setAccessibilityLabel([row.name, status].compactMap { $0 }.joined(separator: ", "))
    }
}

/// The plain text of one file of an extension, as long and as wide as it is, to read and to copy.
final class FileText: Pane {
    private let text = OpticalLabel("", .ink2, face: .mono, size: Plex.Size.caption, lines: 0).selectable()
    private let scroll: OpticalScroll

    init() {
        let holder = Pane()
        holder.pin(text, x: 10, y: 10)
        holder.translatesAutoresizingMaskIntoConstraints = false
        scroll = OpticalScroll(over: holder)
        scroll.hasHorizontalScroller = true
        scroll.horizontalScrollElasticity = .automatic
        super.init()
        text.lineBreakMode = .byClipping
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
}

// MARK: - Its words

extension ExtensionsPanel {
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

    static func countsText(_ c: (shipped: Int, imported: Int, missing: Int, installed: Int)) -> String {
        var text = "\(c.shipped) \(DesignCopy.Extensions.shipped) · \(c.imported) \(DesignCopy.Extensions.importedOrigin)"
        if c.missing > 0 { text += " · \(c.missing) \(DesignCopy.Extensions.missing)" }
        return text
    }

    /// `Refused: messages.rvn, line 12: ...`, or, for a refusal with no words, the engine's reason
    /// and where, as it names them: `Refused: alreadyImported at id`.
    static func refusalText(_ r: ExtensionImportRefusal) -> String {
        if let about = r.about { return "\(DesignCopy.Extensions.refused): \(about)" }
        return r.field.isEmpty ? "\(DesignCopy.Extensions.refused): \(r.reason)" : "\(DesignCopy.Extensions.refused): \(r.reason) at \(r.field)"
    }

    /// `anthropic-api-key → ANTHROPIC_API_KEY · sk-ant-…`, without the places the template names
    /// (`SecretsDock.templateHint`). The manifest's own text, shown under it, has them.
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

    /// Why the last action on `key` stopped: a manifest changed since it was shown says to read it
    /// again, in the panel's own words.
    static func problem(_ bridge: PresenterBridge, _ key: ActionKey, on host: HostID? = nil) -> String? {
        guard let text = bridge.lastProblem(key, on: host) else { return nil }
        if case .refused(let error)? = bridge.actions.lastEnd(key)?.end, error.code == .changedSinceShown {
            return DesignCopy.Extensions.changedSinceShown
        }
        return text
    }

    static func offerTitle(_ offer: ExtensionLifecycle) -> String {
        switch offer {
        case .install: DesignCopy.Extensions.install
        case .enable: DesignCopy.Extensions.enable
        case .disable: DesignCopy.Extensions.disable
        case .remove: DesignCopy.Extensions.remove
        }
    }

    static func offerWhy(_ offer: ExtensionLifecycle) -> String {
        switch offer {
        case .install: DesignCopy.Extensions.installWhy
        case .enable: DesignCopy.Extensions.enableWhy
        case .disable: DesignCopy.Extensions.disableWhy
        case .remove: DesignCopy.Extensions.removeWhy
        }
    }
}
