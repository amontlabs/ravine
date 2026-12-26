import AppKit
import RavineAppCore
import RavineClient
import UniformTypeIdentifiers

// What opens under the controls of the spine: menus, and cards that hold a form or details. Each acts in the
// history it was opened in.

extension SpineView {
    /// Opens a menu under `control`, held down for as long as it is open, in the place of whatever was open.
    private func open(_ items: [MenuSurface.Item], under control: NSView, _ label: String, minWidth: CGFloat = 250) {
        while closePopovers() {}
        openMenu = MenuSurface.open(items, from: control, label: label, minWidth: minWidth) { (control as? OpticalButton)?.isOn = false }
        (control as? OpticalButton)?.isOn = openMenu != nil
    }

    private func open(_ content: NSView, under control: NSView, _ label: String, focus: NSView? = nil) {
        while closePopovers() {}
        card = AnchoredCard.open(content, from: control, id: "ravine.spine.card", label: label, focus: focus)
        card?.onClose = { [weak self] in self?.needsUpdateConstraints = true }
    }

    // MARK: The ends of the receipt

    /// The checkpoints the receipt can begin at, by the computer they are of, and those it can end at.
    func openEnds() {
        guard let row, let receipt, let model else { return }
        let history = history
        let from = model.activeSpan?.from, way = Set(model.way.way(to: receipt.to)), ends = Set(model.way.ends(from: from))
        func item(_ mark: OpticalSpineMark, _ id: String, isOn: Bool, _ span: ReceiptSpan) -> MenuSurface.Item {
            let name = mark.name.flatMap { $0.isEmpty ? nil : $0 } ?? mark.trigger.title.lowercased()
            return .init(
                id: "\(id).\(mark.id)", title: "#\(mark.id)", detail: "\(name) · \(WorkbenchFormat.moment(ns: mark.createdAtNs, seconds: false))",
                isChecked: isOn
            ) { [weak self] in self?.openReceipt(span, in: history) }
        }
        var items: [MenuSurface.Item] = [.heading("Start · on the way to #\(receipt.to)")]
        for stretch in model.lineage.reversed() {
            let marks = Array(model.marks.filter { $0.computerId == stretch.computerId && way.contains($0.id) }.reversed())
            guard let newest = marks.first, let oldest = marks.last else { continue }
            let range = marks.count > 1 ? "#\(oldest.id)–#\(newest.id)" : "#\(newest.id)"
            items.append(.heading("\(stretch.name) \(range)\(stretch.isOwn ? "" : " · came from")"))
            items += marks.map { item($0, "start", isOn: $0.id == from, ReceiptSpan(from: $0.id, to: receipt.to)) }
        }
        items += [.divider("ends"), .heading("End · \(row.name)")]
        items += model.marks.filter { $0.isOwn && ends.contains($0.id) }.map { mark in
            item(mark, "end", isOn: mark.id == receipt.to, from.map { ReceiptSpan(from: $0, to: mark.id) } ?? ReceiptSpan(endingAt: mark.id))
        }
        open(items, under: self.ends, "Receipt", minWidth: 270)
    }

    // MARK: Export

    func openExport() {
        guard let receipt else { return }
        let history = history, isOnline = bridge.connectionState(on: host).isLive
        // The engine writes a file on the disk of its own machine.
        let isHere = !host.isRemote, toFile = isOnline && isHere && !fileExport.isBusy
        func file(_ title: String, _ format: ExportFormat) -> MenuSurface.Item {
            .init(id: "export.\(format.rawValue)", title: title, symbol: "square.and.arrow.down", isEnabled: toFile) { [weak self] in
                self?.saveExport(format, receipt, history)
            }
        }
        var items: [MenuSurface.Item] = [
            .init(
                id: "copy.markdown", title: "Copy as Markdown", symbol: "doc.on.doc", shortcut: "⌘⇧C", isEnabled: isOnline && !receiptCopy.isCopying
            ) { [weak self] in self?.copyReceipt(receipt, history) },
            .divider("files"), file("Export Markdown…", .markdown), file("Export JSONL…", .jsonl), file("Export bundle…", .bundle),
        ]
        if !isHere { items.append(.init(id: "why", title: UserText.exportOnServer, isEnabled: false)) }
        if let copyError { items += [.divider("error"), .init(id: "error", title: copyError, tone: .danger, isEnabled: false)] }
        open(items, under: export, "Export")
    }

    /// The name and the kind of the file, then where it goes, in the Mac's own panel.
    static func askWhere(_ name: String, _ format: ExportFormat, _ window: NSWindow?, _ then: @escaping @MainActor (URL?) -> Void) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = name
        switch format {
        case .markdown: panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        case .jsonl: panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .json]
        case .bundle: break
        }
        guard let window else { return then(panel.runModal() == .OK ? panel.url : nil) }
        panel.beginSheetModal(for: window) { answer in
            MainActor.assumeIsolated { then(answer == .OK ? panel.url : nil) }
        }
    }

    // MARK: More

    func openMore() {
        guard let row else { return }
        let history = history, isOnline = bridge.connectionState(on: host).isLive, isFree = isOnline && !bridge.computerIsHeld(id)
        let ssh = SpineSshPresentation.resolve(bridge: bridge, computer: row, fleet: fleet, host: host)
        func ask(_ kind: UserAction.Kind) -> @MainActor () -> Void {
            { [shell, id] in shell.askConfirmation(DestructiveConfirmation(kind: kind, computer: id, history: history)) }
        }
        let canImport = SpineImportOffer.isOpen(for: row, in: bridge, on: host)
        let whyNot = NewComputerPanel.takesCopyIn(on: host) ? DesignCopy.Imports.openNotRunning : "Only for computers on this Mac"
        var items: [MenuSurface.Item] = [
            .init(
                id: "ssh.copy", title: "Copy SSH command", symbol: "terminal", detail: ssh.copyCommand == nil ? ssh.command : nil,
                isEnabled: row.state == .running && ssh.copyCommand != nil
            ) { [copyText] in if let command = ssh.copyCommand { copyText(command) } },
            .init(id: "ssh.details", title: "SSH details…", symbol: "doc.text") { [weak self] in self?.openSsh(row) },
            .init(
                id: RavineAccessibilityID.panelImportOpen, title: DesignCopy.Imports.open, symbol: "square.and.arrow.down",
                detail: canImport || row.state == .running && host == .local ? nil : whyNot, isEnabled: canImport
            ) { [weak self] in self?.openImport(row, history) },
            .divider("computer"),
        ]
        if receipt != nil {
            items.append(.init(id: "boundary", title: "Boundary", symbol: "rectangle.lefthalf.inset.filled", shortcut: "B") { [shell, id] in
                shell.toggleBoundary(for: id)
            })
        } else if let last = WorkspaceScoping.sortedCheckpoints(bridge: bridge, computer: id, on: host).last {
            items.append(.init(id: "fork", title: "Fork from #\(last.id)…", symbol: "arrow.triangle.branch", isEnabled: isOnline) { [weak self] in
                if let self { openFork(row, at: last.id, history, under: more) }
            })
        }
        if row.state == .stopped {
            items.append(.init(id: "start", title: "Start", symbol: "play.fill", isEnabled: isFree) { [weak self, id] in
                self?.submit(.start(computer: id), history: history)
            })
        } else {
            items.append(.init(id: "stop", title: "Stop…", symbol: "stop.fill", isEnabled: isFree && row.state.canStop, onPick: ask(.stop)))
        }
        items += [.divider("drop"), .init(
            id: "drop", title: "Drop…", symbol: "trash", tone: .danger, isEnabled: isFree && !row.state.isTransitional, onPick: ask(.drop))]
        open(items, under: more, "More")
    }

    // MARK: Cards

    func openFork(_ row: ComputerRow, at checkpoint: UInt64, _ history: String?, under control: OpticalButton) {
        let form = ForkForm(bridge, row, checkpoint, history, on: host)
        form.onForked = { [weak self] name in
            self?.card?.close()
            self?.note(forked: name, in: history)
        }
        open(form, under: control, "Fork", focus: form.name)
    }

    private func openSsh(_ row: ComputerRow) {
        open(SshDetails(bridge, windowState, row, fleet, host), under: more, "SSH")
    }

    private func openImport(_ row: ComputerRow, _ history: String?) {
        let panel = ImportPanel(bridge: bridge, computer: row, history: history, host: host, window: windowState) { [weak self] in
            self?.card?.close()
        }
        open(panel, under: more, DesignCopy.Imports.title, focus: panel.form.choose)
    }
}

/// Names a fork and makes it: from one checkpoint, in the history the form was opened in or not at all.
final class ForkForm: FollowingPane {
    /// The fork is made.
    var onForked: ((String) -> Void)?

    let name: OpticalField
    let submit = OpticalButton("Fork", symbol: "arrow.triangle.branch", style: .primary, id: "ravine.spine.fork.submit")
    let problem = OpticalLabel("", .carmine, size: Plex.Size.caption, lines: 0)
    private let bridge: PresenterBridge
    private let host: HostID
    private let computer: ComputerRow
    private let checkpoint: UInt64
    private let history: String?
    private var mine: Submission? { didSet { needsUpdateConstraints = true } }
    private var made: Task<Void, Never>?

    init(_ bridge: PresenterBridge, _ computer: ComputerRow, _ checkpoint: UInt64, _ history: String?, on host: HostID = .local) {
        (self.bridge, self.host, self.computer, self.checkpoint, self.history) = (bridge, host, computer, checkpoint, history)
        name = OpticalField("New computer name", id: "ravine.spine.fork.name")
        super.init(background: .e3)
        name.text = "\(computer.name)-\(checkpoint)"
        let note = OpticalLabel(forkStartingNetworkNote(for: computer.networkMode), .ink2, size: Plex.Size.small, lines: 0)
        pin(Stack.column([
            OpticalLabel.heading("Fork \(computer.name) from #\(checkpoint)"), Stack.filled([name, submit]), note, problem,
        ]), x: 12, y: 12)
        fix(width: 300)
        for label in [note, problem] { label.preferredMaxLayoutWidth = 276 }
        // A name changed after a refusal is another try.
        name.onChange = { [weak self] _ in
            guard let self else { return }
            if bridge.sent(mine, on: host)?.isBusy != true { mine = nil }
            needsUpdateConstraints = true
        }
        name.onSubmit = { [weak self] in self?.send() }
        submit.onPress = { [weak self] in self?.send() }
    }

    isolated deinit { made?.cancel() }
    override func mounted(_ isMounted: Bool) { if !isMounted { made?.cancel() } }

    private var wanted: String { name.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isBusy: Bool { bridge.sent(mine, on: host)?.isBusy == true || bridge.actions[.newComputer(name: wanted)] != nil }
    private var canFork: Bool { !wanted.isEmpty && bridge.projection?.history == history && bridge.connectionState(on: host).isLive && !isBusy }

    override func update() {
        let isSame = bridge.projection?.history == history
        submit.isBusy = isBusy
        submit.isEnabled = canFork || isBusy
        name.isEnabled = !isBusy
        problem.say(bridge.sent(mine, on: host)?.text ?? (isSame ? nil : UserText.otherHistory))
    }

    /// The fork is followed from here on, by the name it was sent with: the field can say another by the time
    /// it is made.
    private func send() {
        guard canFork else { return }
        let name = wanted
        let submission: Submission = (try? bridge.act(
            .fork(computer: computer.id, checkpoint: checkpoint, name: name), on: host, history: history)) ?? .notStarted(.notConnected)
        mine.record(submission)
        made?.cancel()
        made = followValue { [bridge, host, mine] in bridge.sent(mine, on: host)?.isDone == true } _: { [weak self] _, isDone in
            if isDone { self?.onForked?(name) }
        }
    }
}

/// How the computer is reached from a terminal, and a way to turn that on while it is off.
final class SshDetails: FollowingPane {
    private let bridge: PresenterBridge
    private let windowState: WindowState
    private let computer: ComputerRow
    private let fleet: FleetStore?
    private let host: HostID
    private let column = Stack.column(spacing: 8)
    private var addedSshAsk = false

    init(_ bridge: PresenterBridge, _ windowState: WindowState, _ computer: ComputerRow, _ fleet: FleetStore?, _ host: HostID) {
        (self.bridge, self.windowState, self.computer, self.fleet, self.host) = (bridge, windowState, computer, fleet, host)
        super.init(background: .e3)
        pin(column, x: 12, y: 12)
        fix(width: 360)
    }

    isolated deinit { removeSshAsk() }

    override func mounted(_ isMounted: Bool) {
        guard isMounted else { return removeSshAsk() }
        fleet?.refreshLocalSshInclude()
        addedSshAsk = true
        PresenterDockAsks.set([.sshInfo(computer: computer.id)], owner: self, bridge: bridge, window: windowState, host: host)
    }

    private func removeSshAsk() {
        guard addedSshAsk else { return }
        addedSshAsk = false
        PresenterDockAsks.clear(owner: self, bridge: bridge, window: windowState, host: host)
    }

    override func update() {
        typealias Copy = DesignCopy.Onboarding
        // It can start, stop or take another name while the card is open.
        let computer = bridge.projection?.computer(computer.id) ?? computer
        let said = SpineSshPresentation.resolve(bridge: bridge, computer: computer, fleet: fleet, host: host)
        var blocks: [PanelBlock] = [.heading("SSH · \(computer.name)")]
        blocks += [("alias", said.alias), ("user", said.user), ("config", said.configText), ("command", said.command)].map { name, value in
            PanelBlock("\(name) \(value)") {
                let label = OpticalLabel(name, .ink3, size: Plex.Size.small), text = OpticalLabel(value, face: .mono, size: Plex.Size.small - 1).selectable()
                label.fix(width: 86)
                text.toolTip = value
                return Stack.filled([label, text], spacing: 10)
            }
        }
        if let note = said.note { blocks.append(.text(note)) }
        if let fleet, !fleet.localSshInclude.isEnabled {
            let include = fleet.localSshInclude
            blocks.append(.line)
            if fleet.isCheckingLocalSsh {
                blocks.append(.state(.neutral, OnboardingCopy.checkingThisMac))
            } else if include.needsManualEdit {
                blocks += [.state(.attention, Copy.sshManualTitle), .text(Copy.sshManualWhy), .command(include.includeLine)]
            } else {
                let enable = PanelBlock.button(Copy.enableSsh, .primary, id: "ravine.spine.enableSsh") { fleet.enableLocalSsh() }
                blocks += [.state(.neutral, Copy.sshAbsent, enable), .text(Copy.enableSshWhy)]
            }
            if let error = ThisMacView.inlineErrorMessage(for: include) ?? fleet.localSetupError { blocks.append(.note(.attention, error)) }
        }
        column.show(blocks)
    }
}
