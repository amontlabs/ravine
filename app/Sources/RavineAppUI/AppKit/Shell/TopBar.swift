import AppKit
import RavineAppCore
import RavineClient

/// The top of the window: where you are, how to reach the computer by SSH, and the ways to the rest.
/// The bar itself is what a drag moves the window by. Its controls are its subviews, so a click on one
/// reaches it before the bar.
final class TopBar: ModelPane, NSPopoverDelegate {
    private typealias ID = RavineAccessibilityID

    let overview = OpticalButton(
        "Overview", style: .subtle, id: ID.topBarOverview, tip: "Overview (⌘1)", weight: .semibold, before: [BrandMarkView(side: 18)])
    let switcher: OpticalButton
    let waiting = OpticalButton("0", style: .waiting, compact: true, id: ID.topBarWaiting, label: "", before: [Dot(.amber)])
    let ssh: OpticalButton
    let newComputer = OpticalButton("New computer", symbol: "plus", id: ID.topBarNewComputer, tip: "New computer (⌘N)")
    let jumpTo: OpticalButton
    let secrets: OpticalButton
    private let aperture = ApertureView(side: DesignGeometry.Aperture.titlebarSize)
    private let into = Glyph("chevron.right", size: 9, .ink3), sshMark = Glyph("doc.on.doc", size: 10, .ink3)
    private let jumpKeys = OpticalKeyCap(DesignCopy.Shortcut.jumpTo)
    private let secretsKeys = OpticalKeyCap(DesignCopy.Shortcut.secrets)
    private let recorder = OpticalBadge("", .attention)
    private let light = CALayer()

    /// Every control, shown or not.
    var controls: [OpticalButton] { [overview, switcher, waiting, ssh, newComputer, jumpTo, secrets] }

    /// The SSH command was copied a moment ago.
    private var isCopied = false { didSet { needsUpdateConstraints = true } }
    private let copied = Moment()
    private var sshSetup: NSPopover?
    private var isSshPopoverOpen = false { didSet { if isSshPopoverOpen != oldValue { needsUpdateConstraints = true } } }
    private lazy var start = overview.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 76)
    /// The width of the command while it says that it was copied, which moves nothing beside it.
    private lazy var kept = ssh.widthAnchor.constraint(equalToConstant: 0)

    init(_ model: ShellModel) {
        switcher = OpticalButton(
            " ", style: .subtle, id: ID.topBarSwitcher, label: "Switch computer", weight: .semibold, before: [aperture],
            after: [Glyph("chevron.down", size: 9, .ink3)])
        ssh = OpticalButton(" ", symbol: "terminal", id: ID.topBarSshCopy, label: "", face: .mono, cut: .byTruncatingMiddle, after: [sshMark])
        jumpTo = OpticalButton("Jump to", symbol: "magnifyingglass", id: ID.topBarJumpTo, label: "Jump to", tip: "Jump to (⌘K)", after: [jumpKeys])
        secrets = OpticalButton("Secrets", symbol: "key.horizontal", id: ID.topBarSecrets, label: "Secrets", tip: "Secrets (⌘5)", after: [secretsKeys])
        super.init(model, background: .e2)
        setGroup(ID.topBar, label: "Top bar")
        layer?.addSublayer(light)
        fix(height: DesignTokens.Layout.titlebarHeight)
        let left = Stack.row([overview, into, switcher, waiting, ssh], spacing: 6), right = Stack.row([recorder, newComputer, jumpTo, secrets], spacing: 6)
        for (side, view) in [(NSLayoutConstraint.Attribute.leading, left), (.trailing, right)] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
            if side == .trailing { view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10).isActive = true }
        }
        edgeLine(.bottom)
        // The name of a server's computer can be long: its command gives way first, then the name, and
        // neither ever to nothing.
        _ = ssh.words.holding(.init(100))
        _ = switcher.words.holding(.init(200))
        for button in [overview, waiting, newComputer, jumpTo, secrets] { _ = button.words.holding() }
        NSLayoutConstraint.activate([
            start, left.leadingAnchor.constraint(equalTo: overview.leadingAnchor), left.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -6),
            switcher.words.widthAnchor.constraint(lessThanOrEqualToConstant: 180), switcher.words.widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
            ssh.words.widthAnchor.constraint(lessThanOrEqualToConstant: 300), ssh.words.widthAnchor.constraint(greaterThanOrEqualToConstant: 60),
        ])

        overview.onPress = { [weak self] in self?.showOverview() }
        switcher.onPress = { model.shell.toggleSwitcher() }
        waiting.onPress = { [weak self] in self?.showOverview() }
        ssh.onPress = { [weak self] in self?.copyOrSetUpSsh() }
        newComputer.onPress = { model.shell.toggle(.newComputer) }
        jumpTo.onPress = { model.shell.toggle(.jumpTo) }
        secrets.onPress = { model.shell.toggleSecrets(for: model.shell.currentDockHost(for: model.window)) }
    }

    // MARK: What it shows

    private var computer: FleetComputerSummary? {
        model.bridge.fleetSummary.computers.first { $0.id == model.window.activeComputerId }
    }

    private var isNarrow: Bool { bounds.width < DesignTokens.Layout.narrowBreakpoint }

    /// What the bar shows goes by its width.
    override func setFrameSize(_ size: NSSize) {
        if size.width != frame.width { needsUpdateConstraints = true }
        super.setFrameSize(size)
    }

    override func update() {
        let bridge = model.bridge, window = model.window, shell = model.shell, computer = computer
        into.isHidden = computer == nil
        switcher.setShown(computer != nil)
        newComputer.setShown(computer == nil)
        newComputer.isOn = shell.panel == .newComputer
        jumpTo.isOn = shell.panel == .jumpTo
        jumpTo.title = isNarrow ? "" : "Jump to"
        jumpKeys.isHidden = isNarrow
        secrets.title = isNarrow ? "" : "Secrets"
        secretsKeys.isHidden = isNarrow
        secrets.isOn = shell.dock(for: shell.currentDockHost(for: window))?.isSecrets == true
        secrets.setAccessibilityValue("\(bridge.fleetSummary.secretCount)")
        showRecorder(bridge)
        showWaiting(bridge, computer)
        showSsh(computer)
        guard let computer else { return }
        aperture.apply(ShellAperture.model(computer, waiting: nil, in: bridge, on: model.host))
        switcher.title = computer.name
        switcher.isOn = shell.showsSwitcher
        switcher.setAccessibilityValue(computer.name)
        switcher.toolTip = "\(computer.name) · \(computer.stateWord) · \(computer.networkMode.rawValue) · Switch computer"
    }

    private func showRecorder(_ bridge: PresenterBridge) {
        let fleet = bridge.fleetSummary
        recorder.isHidden = !(bridge.connectionState(on: model.host).isLive && fleet.recorderState == .behind && !fleet.computers.isEmpty)
        var words = "Recorder behind"
        if bounds.width >= DesignTokens.Layout.extraNarrowBreakpoint, let lag = fleet.recorderLag, lag > 0 {
            words += " · \(WorkbenchFormat.number(lag)) event\(lag == 1 ? "" : "s")"
        }
        recorder.text = words
        recorder.toolTip = "\(words): newest events not yet written"
    }

    private func showWaiting(_ bridge: PresenterBridge, _ computer: FleetComputerSummary?) {
        let others = computer.map { Switcher.othersWaiting(in: bridge, excluding: $0.id, on: model.host) } ?? 0
        waiting.setShown(others > 0)
        waiting.title = isNarrow ? "\(others)" : "\(others) waiting"
        let spoken = others == 1 ? "1 other computer needs you" : "\(others) other computers need you"
        waiting.toolTip = spoken
        waiting.setAccessibilityLabel(spoken)
    }

    // MARK: SSH

    /// The command that reaches the computer: what a click copies, and what it is once SSH is set up,
    /// while it is not.
    private var command: (whole: String, once: String, needsSetup: Bool)? {
        guard let computer else { return nil }
        let ref = FleetComputerRef(host: model.host, computer: computer.id)
        guard let whole = model.fleet.sshCommand(ref),
              let once = model.fleet.sshCommandOnceEnabled(ref)
        else { return nil }
        return (whole, once, !model.fleet.localSshInclude.isEnabled)
    }

    private func showSsh(_ computer: FleetComputerSummary?) {
        let command = command
        ssh.setShown(command != nil)
        guard let computer, let command else { return }
        let shown = command.needsSetup ? command.once : command.whole
        ssh.isEnabled = command.needsSetup || computer.state == .running
        ssh.isOn = isSshPopoverOpen
        kept.isActive = isCopied
        ssh.title = isCopied ? "Copied" : shown
        ssh.glyph?.symbol = isCopied ? "checkmark" : "terminal"
        sshMark.isHidden = isCopied
        sshMark.symbol = command.needsSetup ? "chevron.down" : "doc.on.doc"
        ssh.toolTip = command.needsSetup ? DesignCopy.Onboarding.enableSsh
            : ssh.isEnabled ? "Copy the SSH command" : "Computer is not running"
        ssh.setAccessibilityLabel(
            command.needsSetup ? "\(DesignCopy.Onboarding.sshDetails), \(shown)" : "Copy SSH command, \(shown)")
    }

    private func copyOrSetUpSsh() {
        guard let command, let computer else { return }
        guard command.needsSetup else {
            Clipboard.copy(command.whole)
            if !isCopied { kept.constant = ssh.frame.width }
            return copied.show { isCopied = true } then: { [weak self] in self?.isCopied = false }
        }
        if let open = sshSetup, open.isShown { return open.close() }
        let popover = NSPopover(), content = NSViewController()
        content.view = SshSetupPane(model, computer: computer.name, once: command.once, now: command.whole)
        popover.contentViewController = content
        popover.behavior = .transient
        popover.delegate = self
        popover.show(relativeTo: ssh.bounds, of: ssh, preferredEdge: .maxY)
        (sshSetup, isSshPopoverOpen) = (popover, true)
        model.fleet.refreshLocalSshInclude()
    }

    func popoverDidClose(_ notification: Notification) { (sshSetup, isSshPopoverOpen) = (nil, false) }

    override func mounted(_ isMounted: Bool) { if !isMounted { sshSetup?.close() } }

    override func follow() -> [Task<Void, Never>] {
        struct Read: Equatable { let bridge: ObjectIdentifier, host: HostID, computer: UInt64?, isLive: Bool }
        return [followValue { [model] in
            Read(
                bridge: ObjectIdentifier(model.bridge), host: model.host, computer: model.window.activeComputerId,
                isLive: model.bridge.connectionState(on: model.host).isLive)
        } _: { [weak self] _, _ in
            guard let self else { return }
            isCopied = false
            sshSetup?.close()
        }]
    }

    private func showOverview() {
        model.shell.close()
        model.window.showOverview()
        try? model.window.syncView(to: model.bridge, host: model.host)
    }

    // MARK: Places and the drag

    /// The top bar starts after the traffic lights, whose place differs between versions of macOS.
    private var leading: CGFloat {
        guard let window, !window.styleMask.contains(.fullScreen) else { return 14 }
        guard let zoom = window.standardWindowButton(.zoomButton), zoom.window === window, !zoom.bounds.isEmpty else { return 76 }
        return ceil(convert(zoom.bounds, from: zoom).maxX) + 8
    }

    override func layout() {
        if start.constant != leading { start.constant = leading }
        super.layout()
        CATransaction.still { light.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1) }
    }

    /// The bar is cut from the block of the window: light falls on its top edge.
    override func updateLayer() {
        super.updateLayer()
        light.backgroundColor = look.shadow(.spec).first?.color.cgColor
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
private final class SshSetupPane: ModelPane {
    private typealias Copy = DesignCopy.Onboarding

    private let state = OpticalLabel("", weight: .medium), enable = OpticalButton(Copy.enableSsh, style: .primary)
    private let why = OpticalLabel("", .ink2, size: Plex.Size.small, lines: 0)
    private let line = OpticalLabel("", face: .mono, size: Plex.Size.small - 1, lines: 0).selectable().spreading()
    private let problem = OpticalLabel("", .amberText, size: Plex.Size.small, lines: 0)
    private let once: String
    private let now: String

    init(_ model: ShellModel, computer: String, once: String, now: String) {
        self.once = once
        self.now = now
        super.init(model, background: .e3)
        setGroup(RavineAccessibilityID.topBarSshPopover)
        enable.onPress = { model.fleet.enableLocalSsh() }
        let title = OpticalLabel("\(Copy.sshTitle) · \(computer)", .ink2, size: Plex.Size.small, weight: .semibold)
        pin(Stack.column([
            title, Stack.bar([state], [enable]), why, problem, Stack.filled([line, OpticalButton.copying { [line] in line.text }]),
        ], spacing: 10), x: 12, y: 12)
        fix(width: 340)
    }

    override func update() {
        let include = model.fleet.localSshInclude, isChecking = model.fleet.isCheckingLocalSsh
        enable.setShown(!isChecking && !include.isEnabled && !include.needsManualEdit)
        problem.say(ThisMacView.inlineErrorMessage(for: include) ?? model.fleet.localSetupError)
        let (stands, more, command): (String, String?, String) = isChecking ? (OnboardingCopy.checkingThisMac, nil, now)
            : include.isEnabled ? (Copy.sshEnabled, nil, once)
            : include.needsManualEdit ? (Copy.sshManualTitle, Copy.sshManualWhy, include.includeLine)
            : (Copy.sshAbsent, Copy.enableSshWhy + " " + Copy.sshFallback + ":", now)
        state.text = stands
        why.say(more)
        line.text = command
    }
}
