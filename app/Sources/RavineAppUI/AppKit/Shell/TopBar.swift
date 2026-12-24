import AppKit
import RavineAppCore
import RavineClient

/// The top of the window: where you are, how to reach the computer by SSH, and the ways to the rest.
/// The bar itself is what a drag moves the window by. Its controls are its subviews, so a click on one
/// reaches it before the bar.
final class AppKitTopBar: ShellPane {
    let overview = ShellButton(.flat, id: RavineAccessibilityID.topBarOverview)
    let switcher = ShellButton(.flat, id: RavineAccessibilityID.topBarSwitcher)
    let waiting = ShellButton(.waiting, id: RavineAccessibilityID.topBarWaiting)
    let ssh = ShellButton(.raised, id: RavineAccessibilityID.topBarSshCopy)
    let newComputer = ShellButton(.raised, id: RavineAccessibilityID.topBarNewComputer)
    let jumpTo = ShellButton(.raised, id: RavineAccessibilityID.topBarJumpTo)
    let secrets = ShellButton(.raised, id: RavineAccessibilityID.topBarSecrets)
    private let into = ShellTag([.symbol("chevron.right", 9, .shell(.ink3))])
    private let recorder = ShellTag()

    /// Every control, shown or not.
    var controls: [ShellButton] { [overview, switcher, waiting, ssh, newComputer, jumpTo, secrets] }

    /// The SSH command was copied a moment ago.
    private var copied = false { didSet { needsUpdateConstraints = true } }
    private var copyEnds: Task<Void, Never>?
    private var sshSetup: NSPopover?

    init(_ model: ShellModel) {
        super.init(model, fill: .e2)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(RavineAccessibilityID.topBar)
        setAccessibilityLabel("Top bar")
        for view in [overview, into, switcher, waiting, ssh, recorder, newComputer, jumpTo, secrets] { addSubview(view) }
        ShellBlock.underline(self)
        heightAnchor.constraint(equalToConstant: DesignTokens.Layout.titlebarHeight).isActive = true

        let strong = RavineFonts.nsFont(size: DesignTokens.FontSize.body, weight: .semibold)
        overview.spacing = 7
        overview.pieces = [.mark(18), .text("Overview", strong, .shell(.ink))]
        overview.setAccessibilityLabel("Overview")
        overview.toolTip = "Overview (⌘1)"
        overview.onPress = { [weak self] in self?.showOverview() }
        switcher.spacing = 7
        switcher.setAccessibilityLabel("Switch computer")
        switcher.onPress = { model.shell.toggleSwitcher() }
        waiting.onPress = { [weak self] in self?.showOverview() }
        ssh.onPress = { [weak self] in self?.copyOrSetUpSsh() }
        newComputer.say("New computer", symbol: "plus")
        newComputer.toolTip = "New computer (⌘N)"
        newComputer.onPress = { model.shell.toggle(.newComputer) }
        jumpTo.setAccessibilityLabel("Jump to")
        jumpTo.toolTip = "Jump to (⌘K)"
        jumpTo.onPress = { model.shell.toggle(.jumpTo) }
        secrets.show(symbol: "key.horizontal", size: 12, words: "Secrets")
        secrets.toolTip = "Secrets (⌘5)"
        secrets.onPress = { model.shell.toggleSecrets(for: model.shell.currentDockHost(for: model.store)) }
    }

    // MARK: What it shows

    private var computer: FleetComputerSummary? {
        model.store.fleetSummary.computers.first { $0.id == model.store.activeComputerId }
    }

    private var narrow: Bool { bounds.width < DesignTokens.Layout.narrowBreakpoint }

    override func refresh() {
        let store = model.store, shell = model.shell, computer = computer
        for view in [into, switcher] { view.isHidden = computer == nil }
        newComputer.isHidden = computer != nil
        newComputer.isOn = shell.panel == .newComputer
        jumpTo.isOn = shell.panel == .jumpTo
        jumpTo.pieces = narrow
            ? [.symbol("magnifyingglass", 12, .shell(.ink))]
            : [
                .symbol("magnifyingglass", 11.5, .shell(.ink2)),
                .text("Jump to", RavineFonts.nsFont(size: 12.5, weight: .medium), .shell(.ink)),
                .tag(DesignCopy.Shortcut.jumpTo, .shell(.ink3)),
            ]
        secrets.isOn = shell.dock(for: shell.currentDockHost(for: store))?.isSecrets == true
        secrets.setAccessibilityValue("\(store.fleetSummary.secretCount)")
        showRecorder(store)
        showWaiting(store, computer)
        showSsh(computer)
        if let computer {
            let strong = RavineFonts.nsFont(size: DesignTokens.FontSize.body, weight: .semibold)
            switcher.pieces = [
                .aperture(ShellAperture.model(computer, waiting: nil, in: store)),
                .text(computer.name, strong, .shell(.ink), limit: 180), .symbol("chevron.down", 9, .shell(.ink3)),
            ]
            switcher.isOn = shell.showsSwitcher
            switcher.setAccessibilityValue(computer.name)
            switcher.toolTip = "\(computer.name) · \(computer.stateWord) · \(computer.networkMode.rawValue) · Switch computer"
        }
        needsLayout = true
    }

    private func showRecorder(_ store: RavineStore) {
        let fleet = store.fleetSummary
        recorder.isHidden = !(store.connectionState.isLive && fleet.recorderState == .behind && !fleet.computers.isEmpty)
        var words = "Recorder behind"
        if bounds.width >= DesignTokens.Layout.extraNarrowBreakpoint, let lag = fleet.recorderLag, lag > 0 {
            words += " · \(WorkbenchFormat.number(lag)) event\(lag == 1 ? "" : "s")"
        }
        recorder.pieces = [.tag(words, .shell(.amber), wash: .shell(.amberWash))]
        recorder.explain("\(words): newest events not yet written")
    }

    private func showWaiting(_ store: RavineStore, _ computer: FleetComputerSummary?) {
        let others = computer.map { PeerSwitcherLayer.othersWaiting(in: store, excluding: $0.id) } ?? 0
        waiting.isHidden = others == 0
        waiting.pieces = [
            .dot(.shell(.amber)),
            .text(narrow ? "\(others)" : "\(others) waiting", RavineFonts.nsFont(size: 11.5, weight: .medium), .shell(.amber)),
        ]
        let spoken = others == 1 ? "1 other computer needs you" : "\(others) other computers need you"
        waiting.toolTip = spoken
        waiting.setAccessibilityLabel(spoken)
    }

    // MARK: SSH

    /// The command that reaches the computer: what a click copies, and what it is once SSH is set up,
    /// while it is not.
    private var command: (whole: String, once: String, needsSetup: Bool)? {
        guard let computer, let alias = computer.sshAlias, SshInfo.validAlias(alias) else { return nil }
        let ref = FleetComputerRef(host: model.host, computer: computer.id)
        let once = model.fleet.sshCommandOnceEnabled(ref) ?? "ssh \(model.host.qualifiedName(alias))"
        return (model.fleet.sshCommand(ref) ?? once, once, !model.fleet.localSshInclude.isEnabled)
    }

    private func showSsh(_ computer: FleetComputerSummary?) {
        guard let computer, let command else { return ssh.isHidden = true }
        ssh.isHidden = false
        ssh.isEnabled = command.needsSetup || computer.state == .running
        ssh.isOn = sshSetup?.isShown == true
        let shown = command.needsSetup ? command.once : command.whole
        let mono = RavineFonts.monoNSFont(size: 12, weight: .medium)
        ssh.pieces = copied
            ? [.symbol("checkmark", 11, .shell(.emerald)), .text("Copied", mono, .shell(.ink))]
            : [
                .symbol("terminal", 11, .shell(.ink2)),
                .text(shown, mono, .shell(.ink), limit: shown.count > 44 ? 300 : .infinity, cut: .byTruncatingMiddle),
                .symbol(command.needsSetup ? "chevron.down" : "doc.on.doc", 10, .shell(.ink3)),
            ]
        ssh.toolTip = command.needsSetup ? DesignCopy.Onboarding.enableSsh
            : ssh.isEnabled ? "Copy the SSH command" : "Computer is not running"
        ssh.setAccessibilityLabel(
            command.needsSetup ? "\(DesignCopy.Onboarding.sshDetails), \(shown)" : "Copy SSH command, \(shown)")
    }

    private func copyOrSetUpSsh() {
        guard let command, let computer else { return }
        guard command.needsSetup else {
            Clipboard.copy(command.whole)
            copied = true
            copyEnds?.cancel()
            copyEnds = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1200))
                if !Task.isCancelled { self?.copied = false }
            }
            return
        }
        if let open = sshSetup, open.isShown { return open.close() }
        let popover = NSPopover(), content = NSViewController()
        content.view = SshSetupPane(model, computer: computer.name, once: command.once, now: command.whole)
        popover.contentViewController = content
        popover.behavior = .transient
        popover.show(relativeTo: ssh.bounds, of: ssh, preferredEdge: .maxY)
        sshSetup = popover
        model.fleet.refreshLocalSshInclude()
    }

    override func startFollowing() -> [Task<Void, Never>] {
        struct Read: Equatable { let store: ObjectIdentifier, computer: UInt64?, isLive: Bool }
        return [followShell { [model] in
            Read(store: ObjectIdentifier(model.store), computer: model.store.activeComputerId, isLive: model.store.connectionState.isLive)
        } _: { [weak self] _, now in
            guard let self else { return }
            copied = false
            sshSetup?.close()
            guard let id = now.computer, now.isLive, computer?.sshAlias == nil else { return }
            Task { [store = model.store] in await store.loadSshInfo(computer: id) }
        }]
    }

    private func showOverview() {
        model.shell.close()
        model.store.showOverview()
    }

    // MARK: Places and the drag

    /// The top bar starts after the traffic lights, whose place differs between versions of macOS.
    private var leading: CGFloat {
        guard let window, !window.styleMask.contains(.fullScreen) else { return 14 }
        guard let zoom = window.standardWindowButton(.zoomButton), zoom.window === window, !zoom.bounds.isEmpty else { return 76 }
        return ceil(convert(zoom.bounds, from: zoom).maxX) + 8
    }

    override func layout() {
        super.layout()
        func put(_ view: NSView, at x: CGFloat, width: CGFloat) {
            let height = view.intrinsicContentSize.height
            view.frame = NSRect(x: x, y: ((bounds.height - height) / 2).rounded(), width: width, height: height)
        }
        var right = bounds.width - 10
        for view in [secrets, jumpTo, newComputer, recorder] where !view.isHidden {
            let width = view === secrets ? 28 : view.intrinsicContentSize.width
            right -= width
            put(view, at: right, width: width)
            right -= 6
        }
        var left = leading
        for view in [overview, into, switcher, waiting, ssh] where !view.isHidden {
            // The name of a server's computer can be long: its command gives way to the other controls.
            let width = min(view.intrinsicContentSize.width, max(right - left, 0))
            put(view, at: left, width: width)
            left += width + 6
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Moves the window; a double click does what System Settings chose for a title bar.
    override func mouseDown(with event: NSEvent) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        guard event.clickCount == 2 else { return window.performDrag(with: event) }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "None": break
        case "Minimize": window.performMiniaturize(nil)
        default: window.performZoom(nil)
        }
    }
}

/// Under the SSH button until `ssh` knows Ravine's computers: how to make it so, and the command that
/// works without.
private final class SshSetupPane: ShellPane {
    private let state = NSTextField.shell(.ravine(.body, weight: .medium))
    private let enable = ShellButton(.primary, DesignCopy.Onboarding.enableSsh)
    private let why = NSTextField.shell(.ravine(.small), .ink2, lines: 0)
    private let line = NSTextField.shell(.ravineMono(.small), lines: 0)
    private let copy = ShellButton(.compact, DesignCopy.Onboarding.copy)
    private let problem = NSTextField.shell(.ravine(.small), .amberText, lines: 0)
    private let once: String
    private let now: String

    init(_ model: ShellModel, computer: String, once: String, now: String) {
        self.once = once
        self.now = now
        super.init(model, fill: .e3)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(RavineAccessibilityID.topBarSshPopover)
        let title = NSTextField.shell(.ravine(.small, weight: .semibold), .ink2)
        title.say("\(DesignCopy.Onboarding.sshTitle) · \(computer)")
        line.isSelectable = true
        enable.onPress = { model.fleet.enableLocalSsh() }
        copy.onPress = { [weak self] in self.map { Clipboard.copy($0.line.stringValue) } }
        let head = NSStackView(across: [state, NSView(), enable], spacing: 8)
        let command = NSStackView(across: [line, NSView(), copy], spacing: 8)
        NSStackView(down: [title, head, why, problem, command], spacing: 10)
            .pinShell(in: self, insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12))
        widthAnchor.constraint(equalToConstant: 340).isActive = true
    }

    override func refresh() {
        let include = model.fleet.localSshInclude, checking = model.fleet.isCheckingLocalSsh
        enable.isHidden = checking || include.isEnabled || include.needsManualEdit
        problem.say(SshEnableSection.inlineErrorMessage(for: include) ?? model.fleet.localSetupError)
        if checking {
            state.say(OnboardingCopy.checkingThisMac)
            why.say(nil)
            line.say(now)
        } else if include.isEnabled {
            state.say(DesignCopy.Onboarding.sshEnabled)
            why.say(nil)
            line.say(once)
        } else if include.needsManualEdit {
            state.say(DesignCopy.Onboarding.sshManualTitle)
            why.say(DesignCopy.Onboarding.sshManualWhy)
            line.say(include.includeLine)
        } else {
            state.say(DesignCopy.Onboarding.sshAbsent)
            why.say(DesignCopy.Onboarding.enableSshWhy + " " + DesignCopy.Onboarding.sshFallback + ":")
            line.say(now)
        }
    }
}
