import AppKit
import Observation
import RavineAppCore
import RavineClient

/// The four steps that add a server: its SSH address, a read-only check of what is there, the install
/// when one is needed, and the server live. Each step says what it found and offers the one thing to do
/// next; nothing is sent to the server before `Install and add`.
final class AddServerView: PanelPane {
    private typealias Copy = DesignCopy.Onboarding
    private typealias ID = RavineAccessibilityID

    /// Which lists of a plan are open.
    @MainActor @Observable final class Open {
        var checked = false
        var files = false
    }

    let target = OpticalField(Copy.targetPlaceholder, id: ID.panelHostsTargetField, label: Copy.targetField, face: .mono)
    let name = OpticalField("name", id: ID.panelHostsNameField, label: Copy.nameField, face: .mono)
    let dataDir = OpticalField(Copy.dataFolderPlaceholder, id: ID.panelHostsDataDirField, label: Copy.dataFolderField, face: .mono)
    private let open = Open()
    private let steps = StepBar([Copy.stepAddress, Copy.stepCheck, Copy.stepInstall, Copy.stepReady])
    private let page: ServersPage
    private let rows: [NSView]
    private let percent = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small)
    private let sendingTitle = OpticalLabel(weight: .semibold)
    private let sendingHead: NSView
    private let bar = ProgressBar(track: .e0)
    private let installs = [Copy.sendingPrograms, Copy.sendingRuntime, Copy.sendingStart].map { InstallStep($0) }
    private var task: Task<Void, Never>?

    init(_ model: ShellModel) {
        page = ServersPage(top: steps)
        rows = [(Copy.targetField, target), (Copy.nameField, name), (Copy.dataFolderField, dataDir)].map { title, field in
            Stack.column([OpticalLabel(title, .ink3, size: Plex.Size.caption), field], spacing: 5)
        }
        sendingHead = Stack.bar([Spinner(size: 13), sendingTitle], [percent], spacing: 10)
        super.init(model, background: nil)
        pin(page)
        bar.setAccessibilityElement(true)
        bar.setAccessibilityRole(.progressIndicator)
        bar.setAccessibilityLabel("Install progress")
        let fleet = model.fleet
        target.onChange = { fleet.addServerTarget = $0 }
        name.onChange = { fleet.addServerName = $0 }
        dataDir.onChange = { fleet.addServerDataDir = $0 }
        for field in [target, name, dataDir] { field.onSubmit = { [weak self] in self?.check() } }
    }

    isolated deinit { task?.cancel() }

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The name the server gets: the one typed, else the one its address gives.
    private var hostName: String {
        let typed = trimmed(model.fleet.addServerName)
        return typed.isEmpty ? HostRegistry.inferName(from: trimmed(model.fleet.addServerTarget)) : typed
    }

    override func update() {
        let fleet = model.fleet, stage = fleet.addServerStage
        steps.current = AddServerView.step(of: stage)
        target.text = fleet.addServerTarget
        name.text = fleet.addServerName
        dataDir.text = fleet.addServerDataDir
        let inferred = HostRegistry.inferName(from: trimmed(fleet.addServerTarget))
        name.placeholder = inferred.isEmpty ? "name" : inferred
        page.body.show(body(stage))
        page.foot.row.show(foot(stage))
    }

    override func mounted(_ isMounted: Bool) {
        guard !isMounted else {
            // The address is what is typed first: its field is there, with the keyboard, as the page shows.
            update()
            if model.fleet.addServerStage == .target { target.focus() }
            return
        }
        // A check or an install that nobody looks at is given up; what was typed stays.
        task?.cancel()
        task = nil
        switch model.fleet.addServerStage {
        case .checking, .sending: model.fleet.resetAddServer(clearDraft: false)
        default: break
        }
    }

    /// A name or a folder that is refused shows the fields it is typed in.
    override func follow() -> [Task<Void, Never>] {
        [followValue { [model] in model.fleet.addServerError } _: { [model] _, error in
            guard model.fleet.addServerStage == .target, let error, !error.localizedCaseInsensitiveContains("SSH destination") else { return }
            model.fleet.addServerShowOptions = true
        }]
    }

    // MARK: What each step says

    private func body(_ stage: AddServerStage) -> [PanelBlock] {
        let fleet = model.fleet, host = hostName, version = fleet.localVersion
        func fill(_ template: String, _ values: [String: String]) -> String { CopyTemplate.fill(template, values) }
        switch stage {
        case .target:
            let isOpen = fleet.addServerShowOptions
            let named: [PanelBlock] = isOpen || host.isEmpty ? [] : [.text(Copy.nameField, .ink3, lines: 1), .text(host, face: .mono, lines: 1)]
            let options = PanelBlock.row("options", [.fold(Copy.options, isOpen: isOpen) { fleet.addServerShowOptions.toggle() }, .gap] + named)
            let more = isOpen ? [PanelBlock.kept("name", rows[1]), .kept("dataDir", rows[2])] : []
            return [PanelBlock.kept("target", rows[0]), options] + more
        case .checking(let target):
            return [head(.busy, fill(Copy.checkingHost, ["target": target]))]
        case .planReady(let check):
            let lines = [fill(Copy.planReadyDetail, ["host": host, "version": version]), OnboardingCopy.dataFolder(check, hostName: host)]
            return [head(.ok, fill(Copy.planReadyTitle, ["host": host]), lines.compactMap { $0 })] + checked(check, warns: false) + files(check)
        case .planRoot(let check):
            let step = OnboardingCopy.rootStep(check, hostName: host, version: version)
            return [head(.attention, step.title, step.lines)] + (step.command.map { [PanelBlock.command($0)] } ?? []) + checked(check, warns: true)
        case .planInstalled(let check):
            let title = fill(Copy.planInstalledTitle, ["host": host, "version": check.installedVersion ?? version])
            return [head(.ok, title, [Copy.planInstalledDetail, OnboardingCopy.dataFolder(check, hostName: host)].compactMap { $0 })]
        case .versionMismatch(let check):
            let title = fill(Copy.planOtherVersionTitle, ["host": host, "remoteVersion": check.installedVersion ?? "?"])
            return [head(.attention, title, OnboardingCopy.updatePlan(check, hostName: host, version: version))]
        case .serverNewer(let check):
            let remote = check.installedVersion ?? "?"
            let newer = fill(Copy.hostNewer, ["host": host, "remoteVersion": remote, "localVersion": version])
            return [head(.attention, fill(Copy.planNewerTitle, ["host": host, "remoteVersion": remote]), [newer])]
        case .unsupportedPlatform(let os, let arch):
            let system = OnboardingCopy.systemDisplay(os: os, arch: arch) ?? "this system"
            guard ["darwin", "mac"].contains(os.lowercased()) else {
                return [head(.attention, "Unsupported system: \(system)", ["Automatic setup supports Linux x86_64 servers."])]
            }
            let how = "Automatic setup supports Linux x86_64 servers. Install Ravine on \(host) (\(system)), then check again."
            return [head(.attention, "Install Ravine on \(host) first", [how])]
        case .unreachable(let target):
            let lines = [fill(Copy.outsideRavineHint, ["target": target]), fleet.addServerError]
            return [head(.alert, fill(Copy.hostUnreachable, ["target": target]), lines.compactMap { $0 })]
        case .sending(let progress):
            return sending(progress, on: host)
        case .failHash(let file):
            return [head(.alert, Copy.failHashTitle, [fill(Copy.failHashDetail, ["file": file, "host": host])])]
        case .failStart(let journal, let said):
            let lines = [said, fill(Copy.failStartDetail, ["host": host]), journal.isEmpty ? fleet.addServerError : nil]
            let log = journal.isEmpty ? [] : [PanelBlock.command(journal)]
            return [head(.alert, fill(Copy.failStartTitle, ["host": host]), lines.compactMap { $0 })] + log
        case .leftAsIs(let title, let detail), .installUnknown(let title, let detail):
            return [head(.attention, title, detail.isEmpty ? [] : [detail])]
        case .failInstall(let title, let detail):
            return [head(.alert, title, detail.isEmpty ? [] : [detail])]
        case .live(let server):
            let isMac = fleet.addServerLastCheck?.platform == .mac || fleet.platform(of: .remote(server)) == .mac
            let detail = fill(isMac ? Copy.secretsKeychain : Copy.hostLiveDetail, ["host": server])
            return [head(.ok, fill(Copy.hostLiveTitle, ["host": server]), [detail])]
        }
    }

    /// What a step found, in one line under its mark, with what follows from it.
    private func head(_ tone: OpticalNotice.Tone, _ title: String, _ lines: [String] = []) -> PanelBlock {
        PanelBlock("head.\(tone).\(title).\(lines.joined(separator: "|"))") {
            let wash: Paint? = switch tone {
            case .neutral, .busy: nil
            case .ok: .emeraldWash
            case .attention: .amberWash
            case .alert: .carmineWash
            }
            let mark = Pane(background: wash)
            mark.layer?.cornerRadius = 10
            mark.fix(width: 20, height: 20)
            if let glyph = tone.mark(size: tone == .busy ? 13 : 10) { mark.center(glyph) }
            let words = [OpticalLabel(title, weight: .semibold, lines: 0)] + lines.map { OpticalLabel($0, .ink2, size: Plex.Size.small, lines: 0) }
            return Stack.led(by: mark, height: 20, [Stack.column(words, spacing: 4)], spacing: 10)
        }
    }

    /// A list of a plan that opens under its title: what was checked, or the files an install adds.
    private func list(
        _ title: String, meta: String, warns: Bool = false, isOpen: Bool, toggle: @escaping @MainActor () -> Void,
        rows: [(symbol: String, paint: Paint, text: String, detail: String?)]
    ) -> [PanelBlock] {
        let head = PanelBlock.row("list.\(title)", [
            .fold(title, isOpen: isOpen, toggle), .gap, .text(meta, warns ? .amberText : .ink3, size: Plex.Size.micro, face: .mono, lines: 1),
        ])
        let lines = rows.map { row in
            PanelBlock("line.\(row.symbol).\(row.text).\(row.detail ?? "")") {
                let mark = Glyph(row.symbol, size: 10, row.paint)
                mark.fix(width: 14)
                let detail = row.detail.map { OpticalLabel($0, .ink3, face: .mono, size: Plex.Size.micro) }
                return Stack.bar(
                    [mark, OpticalLabel(row.text, size: Plex.Size.small, cut: .byTruncatingMiddle)], [detail].compactMap { $0 }, spacing: 7)
            }
        }
        return isOpen ? [head, .group("list.\(title)", lines, spacing: 5, x: 18, y: 0)] : [head]
    }

    private func checked(_ check: ServerCheckResult, warns: Bool) -> [PanelBlock] {
        func said(_ detail: String, _ isOK: Bool, _ ok: String, _ not: String) -> String { detail.isEmpty ? (isOK ? ok : not) : detail }
        let all: [(isOK: Bool, what: String, detail: String)] = [
            (check.platform == .linux, [check.os, check.arch].filter { !$0.isEmpty }.joined(separator: " "), check.distro.isEmpty ? "Linux" : check.distro),
            (check.kvmOk, "/dev/kvm readable", said(check.kvmDetail, check.kvmOk, "ready", "/dev/kvm missing")),
            (check.cowOk, "Copy-on-write storage", said(check.cowDetail, check.cowOk, "ready", "unsupported")),
            (check.lingerOk, "User systemd linger", said(check.lingerDetail, check.lingerOk, "on", "off")),
        ]
        let ready = all.filter(\.isOK).count
        return list(
            Copy.planChecked, meta: "\(ready) of \(all.count) ready", warns: warns && ready < all.count, isOpen: open.checked,
            toggle: { [open] in open.checked.toggle() },
            rows: all.map { row in
                // What is missing is said in place of what was looked at.
                let amber = warns && !row.isOK
                return (
                    row.isOK ? "checkmark" : "exclamationmark.triangle", row.isOK ? .emeraldText : amber ? .amberText : .ink3,
                    amber ? row.detail : row.what, amber || row.detail.isEmpty ? nil : row.detail
                )
            })
    }

    private func files(_ check: ServerCheckResult) -> [PanelBlock] {
        let paths = check.installPaths
        let all = [(paths.libDir, "programs & VM runtime"), (paths.binLink, "link"), (paths.serviceUnit, "user service")]
        return list(
            Copy.planAdds, meta: "3 in your home folder", isOpen: open.files, toggle: { [open] in open.files.toggle() },
            rows: all.map { ("plus", .ink3, $0.0, $0.1) })
    }

    private func sending(_ progress: ServerInstallProgress, on host: String) -> [PanelBlock] {
        let fraction = AddServerView.progressFraction(for: progress), percent = Int((fraction * 100).rounded())
        let phases: [ServerInstallPhase] = [.programs, .runtime, .service], at = phases.firstIndex(of: progress.phase) ?? 0
        func megabytes(_ bytes: UInt64) -> Int { Int((Double(bytes) / 1_048_576).rounded()) }
        let sent = progress.phase == .runtime && progress.bytesTotal > 0
            ? "\(megabytes(progress.bytesSent)) / \(max(1, megabytes(progress.bytesTotal))) MB" : nil
        sendingTitle.text = CopyTemplate.fill(Copy.sendingTitle, ["host": host])
        self.percent.text = "\(percent)%"
        bar.fraction = fraction
        bar.setAccessibilityValue("\(percent)%")
        for (index, meta) in ["SHA-256", sent, nil].enumerated() {
            installs[index].show(index < at ? .done : index == at ? .current : .next, meta: meta)
        }
        return [PanelBlock.kept("sending", sendingHead), .kept("bar", bar)] + installs.enumerated().map { PanelBlock.kept("install.\($0)", $1) }
    }

    // MARK: What each step offers

    private func foot(_ stage: AddServerStage) -> [PanelBlock] {
        let fleet = model.fleet, isSending = fleet.addServerSubmitting
        func button(
            _ title: String, _ style: OpticalButton.Style = .primary, id: String? = nil, isEnabled: Bool = true, _ press: @escaping @MainActor () -> Void
        ) -> PanelBlock { .button(title, style, id: id, isEnabled: isEnabled, press) }
        /// The way back to the address, then the one thing to do from here.
        func plan(_ next: PanelBlock, canGoBack: Bool = true) -> [PanelBlock] {
            [button(Copy.editAddress, .subtle, isEnabled: canGoBack) { fleet.resetAddServer(clearDraft: false) }, .gap, next]
        }
        let cancel = button(Copy.cancel, .raised) { [weak self] in self?.cancel() }
        let again = { [weak self] (style: OpticalButton.Style) in button(Copy.checkAgain, style, id: ID.panelHostsCheckAgain) { self?.check() } }
        let install = { [weak self] (title: String) in
            button(title, id: ID.panelHostsInstallAndAdd, isEnabled: !isSending) { self?.install() }
        }
        switch stage {
        case .target:
            let says = fleet.addServerError.map { PanelBlock.text($0, .carmine) } ?? .text(Copy.checkChangesNothing, .ink3, lines: 1)
            let isEmpty = trimmed(fleet.addServerTarget).isEmpty
            return [says, .gap, button(Copy.checkHost, id: ID.panelHostsAdd, isEnabled: !isEmpty) { [weak self] in self?.check() }]
        case .checking: return [.text(Copy.checkChangesNothing, .ink3, lines: 1), .gap, cancel]
        case .planReady: return plan(install(Copy.installAndAdd), canGoBack: !isSending)
        case .planInstalled: return plan(install(Copy.addHostOnly), canGoBack: !isSending)
        case .versionMismatch: return plan(install(Copy.updateAndAdd), canGoBack: !isSending)
        case .planRoot, .unreachable, .failStart, .failInstall, .installUnknown: return plan(again(.primary))
        case .serverNewer, .unsupportedPlatform, .leftAsIs: return plan(again(.raised))
        case .sending: return [.gap, cancel]
        case .failHash: return plan(button(Copy.tryAgain, isEnabled: !isSending) { [weak self] in self?.install() })
        case .live(let server):
            let done = button(Copy.done, .raised) { [weak self] in
                self?.finish()
                self?.model.shell.serversRoute = .list
            }
            let opens = button(CopyTemplate.fill(Copy.openHost, ["host": server]), id: ID.panelHostsOpenHost) { [weak self] in
                self?.finish()
                let remote = HostID.remote(server)
                fleet.select(host: remote)
                let win = fleet.window(for: remote)
                win.showOverview()
                try? win.syncView(to: fleet.bridge, host: remote)
                self?.model.shell.close(.hosts)
            }
            return [.gap, done, opens]
        }
    }

    private var draft: (target: String, name: String, dataDir: String?) {
        let fleet = model.fleet, dataDir = trimmed(fleet.addServerDataDir)
        return (trimmed(fleet.addServerTarget), trimmed(fleet.addServerName), dataDir.isEmpty ? nil : dataDir)
    }

    /// Reads what is on the server, and changes nothing there.
    func check() {
        let draft = draft, fleet = model.fleet
        guard !draft.target.isEmpty else { return }
        task?.cancel()
        (open.checked, open.files) = (false, false)
        task = Task { _ = await fleet.checkServerForAdd(target: draft.target, name: draft.name, remoteDataDir: draft.dataDir) }
    }

    /// Installs, updates or only adds, as the plan shown says.
    func install() {
        let draft = draft, fleet = model.fleet
        guard !fleet.addServerSubmitting else { return }
        let check: ServerCheckResult? = switch fleet.addServerStage {
        case .planReady(let plan), .planInstalled(let plan), .versionMismatch(let plan): plan
        default: fleet.addServerLastCheck
        }
        guard let check else { return fleet.resetAddServer(clearDraft: false) }
        task?.cancel()
        task = Task { _ = await fleet.installAndAddServer(name: draft.name, target: draft.target, remoteDataDir: draft.dataDir, check: check) }
    }

    private func cancel() {
        task?.cancel()
        task = nil
        model.fleet.resetAddServer(clearDraft: false)
    }

    private func finish() {
        (open.checked, open.files) = (false, false)
        model.fleet.resetAddServer()
    }
}

/// The steps of a flow in one line: those done ticked, the one under way filled, the rest numbered.
final class StepBar: Pane {
    var current = 0 { didSet { if current != oldValue { show() } } }
    private let marks: [(disc: Pane, number: OpticalLabel, tick: Glyph, title: OpticalLabel)]

    init(_ titles: [String]) {
        marks = titles.enumerated().map { index, title in
            (Pane(), OpticalLabel("\(index + 1)", face: .mono, size: 9.5, weight: .medium),
             Glyph("checkmark", size: 8.5, weight: .bold, .emeraldText), OpticalLabel(title, size: Plex.Size.caption).holding())
        }
        super.init()
        var views: [NSView] = [], lines: [NSView] = []
        for mark in marks {
            if !views.isEmpty {
                let line = OpticalDivider()
                line.setContentHuggingPriority(.init(1), for: .horizontal)
                lines.append(line)
                views.append(line)
            }
            mark.disc.layer?.cornerRadius = 8
            mark.disc.fix(width: 16, height: 16)
            mark.disc.center(mark.number)
            mark.disc.center(mark.tick)
            views.append(Stack.row([mark.disc, mark.title], spacing: 6).hug())
        }
        pin(Stack.filled(views, spacing: 8), x: 14)
        // The lines between the steps share what room is left.
        for line in lines.dropFirst() { line.widthAnchor.constraint(equalTo: lines[0].widthAnchor).isActive = true }
        fix(height: 32)
        show()
    }

    private func show() {
        for (index, mark) in marks.enumerated() {
            mark.tick.isHidden = index >= current
            mark.number.isHidden = index < current
            mark.number.paint = index == current ? .invInk : .ink3
            mark.title.paint = index == current ? .ink : index < current ? .ink2 : .ink3
            mark.disc.background = index == current ? .inv : nil
        }
        setAccessibilityLabel("Step \(current + 1) of \(marks.count)")
        needsDisplay = true
    }

    override func updateLayer() {
        super.updateLayer()
        for (index, mark) in marks.enumerated() {
            mark.disc.layer?.borderWidth = index == current ? 0 : 1
            mark.disc.layer?.borderColor = (index < current ? Paint.emerald.color.withAlphaComponent(0.45) : Paint.line2.color).cgColor
        }
    }
}

/// One part of an install: ticked once sent, turning while it is, a dot before.
final class InstallStep: Pane {
    enum State { case done, current, next }
    private let tick = Glyph("checkmark", size: 10.5, weight: .semibold, .emeraldText), spinner = Spinner(size: 11)
    private let dot = Glyph("circle.fill", size: 4, .ink3), title: OpticalLabel
    private let meta = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.micro)

    init(_ text: String) {
        title = OpticalLabel(text, size: Plex.Size.small)
        super.init()
        let mark = Pane()
        mark.fix(width: 14, height: 14)
        for view in [tick, spinner, dot] { mark.center(view) }
        pin(Stack.bar([mark, title], [meta], spacing: 7))
    }

    func show(_ state: State, meta text: String?) {
        tick.isHidden = state != .done
        spinner.isHidden = state != .current
        dot.isHidden = state != .next
        title.paint = state == .next ? .ink3 : .ink
        meta.text = state == .next ? "" : text ?? ""
    }
}

// MARK: - How far it is

extension AddServerView {
    /// The step of the bar `stage` stands on: Install only once something is sent to the server.
    static func step(of stage: AddServerStage) -> Int {
        switch stage {
        case .target: 0
        case .checking, .planReady, .planRoot, .planInstalled, .versionMismatch, .serverNewer,
             .unsupportedPlatform, .leftAsIs, .unreachable: 1
        case .sending, .failHash, .failStart, .failInstall, .installUnknown: 2
        case .live: 3
        }
    }

    static func progressFraction(for progress: ServerInstallProgress) -> Double {
        let ratio: Double = progress.bytesTotal > 0
            ? min(1, max(0, Double(progress.bytesSent) / Double(progress.bytesTotal)))
            : 0
        switch progress.phase {
        case .programs: return 0.30 * ratio
        case .runtime: return 0.30 + 0.60 * ratio
        case .service: return 0.95
        }
    }
}
