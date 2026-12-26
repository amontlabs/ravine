import AppKit
import RavineAppCore
import RavineClient

// Files imported from your Mac (`files-imported-from-your-mac`): what to copy, where it lands, and the
// one line that tells how the copy ended.

/// What to copy from the Mac: the item chosen, cut in its middle, with the button that chooses it,
/// and, once one is chosen, the three switches, all off at first.
final class ImportSourceForm: Pane {
    private typealias Copy = DesignCopy.Imports

    var choice = ImportChoice() {
        didSet {
            guard choice != oldValue else { return }
            show()
            onChange?(choice)
        }
    }
    var onChange: (@MainActor (ImportChoice) -> Void)?
    /// Asks for one file or folder of the Mac: nil when the person chose none.
    var chooser: @MainActor () -> String? = ImportSourcePicker.choose
    var isEnabled = true { didSet { if isEnabled != oldValue { show() } } }

    let choose: OpticalButton
    let remove: OpticalButton
    /// The three switches, shown once an item is chosen.
    let options: Stack
    private let path = OpticalLabel("", size: Plex.Size.small, cut: .byTruncatingMiddle).spreading(1)
    private let switches: [(key: WritableKeyPath<ImportChoice, Bool>, knob: OpticalSwitch, words: OpticalLabel)]

    /// With `holdsOptions` false the switches are placed by what holds the form, under its own fields.
    init(ids: ImportFieldIDs, label: String? = nil, holdsOptions: Bool = true) {
        choose = OpticalButton(Copy.choose, id: ids.choose, tip: Copy.chooseWhy)
        remove = OpticalButton(symbol: "xmark", style: .subtle, compact: true, id: ids.remove, label: Copy.remove, tip: Copy.removeWhy)
        let all: [(WritableKeyPath<ImportChoice, Bool>, String, String, String)] = [
            (\.includeIgnored, Copy.ignored, Copy.ignoredWhy, ids.ignored), (\.includeEnv, Copy.env, Copy.envWhy, ids.env),
            (\.httpsRemotes, Copy.https, Copy.httpsWhy, ids.https),
        ]
        switches = all.map { key, title, why, id in
            (key, OpticalSwitch(label: title, id: id, tip: why), OpticalLabel(title, size: Plex.Size.small))
        }
        let pairs = switches.map { SwitchWords($0.knob, $0.words) }
        options = Stack.column([Stack.row([pairs[0], pairs[1]], spacing: 14).hug(), pairs[2]], spacing: 6, fills: false)
        super.init()
        let well = Pane()
        well.pin(PlateView(.recessed))
        well.pin(Stack.filled([path, remove], spacing: 4), x: 8)
        well.fix(height: Metrics.controlHeight(compact: false))
        let from = label.map { ImportSourceForm.fieldLabel($0) }
        let source = Stack.filled([from, well, choose].compactMap { $0 })
        pin(Stack.column(holdsOptions ? [source, options] : [source], spacing: 6))
        choose.onPress = { [weak self] in
            guard let self, let chosen = self.chooser() else { return }
            self.choice.choose(chosen)
        }
        remove.onPress = { [weak self] in self?.choice.clear() }
        for (key, knob, _) in switches { knob.onPress = { [weak self] in self?.choice[keyPath: key].toggle() } }
        show()
    }

    /// `From` and `To`, as wide as each other.
    static func fieldLabel(_ text: String) -> OpticalLabel {
        let label = OpticalLabel(text, .ink3, size: Plex.Size.small)
        label.fix(width: 34)
        return label
    }

    private func show() {
        let source = choice.source.map { ImportWording.source($0) }
        path.text = source ?? Copy.chooseWhy
        path.paint = source == nil ? .ink3 : .ink
        path.font = source == nil ? Plex.sans(Plex.Size.small) : Plex.mono(Plex.Size.small - 1)
        path.toolTip = source
        remove.setShown(source != nil && isEnabled)
        choose.title = source == nil ? Copy.choose : Copy.change
        choose.isEnabled = isEnabled
        options.setShown(source != nil)
        for (key, knob, words) in switches {
            knob.isOn = choice[keyPath: key]
            knob.isEnabled = isEnabled
            words.paint = knob.isOn ? .ink : .ink2
        }
    }
}

/// A switch and its words, which a press turns it by too.
private final class SwitchWords: Pane {
    private let knob: OpticalSwitch

    init(_ knob: OpticalSwitch, _ words: OpticalLabel) {
        self.knob = knob
        super.init()
        pin(Stack.row([knob, words], spacing: 7).hug())
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { _ = knob.accessibilityPerformPress() }
    }
}

/// The import panel of a computer: what to copy, where it lands in the computer's home, and the three
/// switches. It closes once the import is sent; the computer's import line then tells the rest.
final class ImportPanel: FollowingPane {
    private typealias Copy = DesignCopy.Imports
    static let width: CGFloat = 380

    let form = ImportSourceForm(ids: .importPanel, label: DesignCopy.Imports.from, holdsOptions: false)
    let dest = OpticalField("", id: RavineAccessibilityID.panelImportDestField, label: DesignCopy.Imports.to, face: .mono)
    let submit = OpticalButton(DesignCopy.Imports.submit, style: .primary, id: RavineAccessibilityID.panelImportSubmit)
    private let problem = OpticalLabel("", .carmine, size: Plex.Size.caption, lines: 0)
    private let bridge: PresenterBridge
    private let host: HostID
    private let windowState: WindowState?
    private let computer: ComputerRow
    /// The history the computer was shown in when the panel opened: the import is sent in it or not at all.
    private let history: String?
    private let onClose: @MainActor () -> Void
    private var mine: Submission? { didSet { needsUpdateConstraints = true } }

    init(
        bridge: PresenterBridge, computer: ComputerRow, history: String?,
        host: HostID? = nil, window: WindowState? = nil, onClose: @escaping @MainActor () -> Void
    ) {
        self.bridge = bridge
        self.host = host ?? window?.host ?? bridge.shownHost ?? .local
        self.windowState = window
        self.computer = computer
        self.history = history
        self.onClose = onClose
        super.init(background: .e3)
        let home = OpticalLabel(Copy.home, .ink3, face: .mono, size: Plex.Size.small)
        let to = Stack.filled([ImportSourceForm.fieldLabel(Copy.to), home, dest])
        let column = Stack.column(
            [OpticalLabel.heading("\(Copy.title) · \(computer.name)"), form, to, problem, form.options, Stack.bar([], [submit])],
            spacing: 8)
        pin(column, x: 12, y: 12)
        fix(width: Self.width)
        setGroup(RavineAccessibilityID.panelImport)
        form.onChange = { [weak self] choice in
            guard let self else { return }
            // `choose` and `remove` are `OpticalButton`s (acceptsFirstResponder == false), so `dest`
            // can still hold keyboard focus when `choice` changes. Sync `dest` immediately and resign
            // focus before disabling when the source is cleared.
            if choice.source == nil { dest.blur() }
            syncDest(choice.dest)
            // What was refused was the choice before.
            if bridge.sent(mine, on: self.host)?.isBusy != true { mine = nil }
            needsUpdateConstraints = true
        }
        dest.onChange = { [weak self] in self?.form.choice.setDest($0) }
        dest.onSubmit = { [weak self] in self?.send() }
        submit.onPress = { [weak self] in self?.send() }
    }

    convenience init(
        bridge: PresenterBridge, window: WindowState, computer: ComputerRow, history: String?,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.init(bridge: bridge, computer: computer, history: history, host: window.host, window: window, onClose: onClose)
    }

    convenience init(
        bridge: PresenterBridge, host: HostID, computer: ComputerRow, history: String?,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.init(bridge: bridge, computer: computer, history: history, host: host, window: nil, onClose: onClose)
    }

    private func syncDest(_ text: String) {
        if dest.text != text { dest.text = text }
        if let editor = dest.input.currentEditor() as? NSTextView, editor.string != text {
            editor.string = text
        }
    }

    private var isSameHistory: Bool { bridge.projection?.history == history }

    /// The computer may stop, or go, while the panel is open.
    private var canImport: Bool {
        guard isSameHistory, form.choice.spec != nil, let computer = bridge.projection?.computer(computer.id) else { return false }
        return SpineImportOffer.isOpen(for: computer, in: bridge, on: host) && bridge.sent(mine, on: host)?.isBusy != true
    }

    override func update() {
        let choice = form.choice, sent = bridge.sent(mine, on: host)
        dest.isEnabled = choice.source != nil
        syncDest(choice.dest)
        problem.say(isSameHistory
            ? choice.destProblem.map(ImportWording.destProblem) ?? (sent?.isBusy == true ? nil : sent?.text) : UserText.otherHistory)
        submit.isBusy = sent?.isBusy == true
        submit.isEnabled = canImport || submit.isBusy
    }

    /// Under way or already ended: the computer's import line shows the rest.
    override func follow() -> [Task<Void, Never>] {
        [followValue { [bridge, computer] in bridge.importsByComputer[computer.id] } _: { [weak self] _, status in
            guard let self, importPanelCloses(status: status, sent: self.bridge.sent(self.mine, on: self.host) != nil) else { return }
            self.onClose()
        }]
    }

    private func send() {
        guard canImport, let spec = form.choice.spec else { return }
        mine.record(bridge.send(.importFiles(computer: computer.id, spec: spec), on: host, window: windowState, history: history))
    }

    override var acceptsFirstResponder: Bool { true }
    override func takeEscape() -> Bool {
        onClose()
        return true
    }
}

/// A computer's latest import in one line under its spine: the copy under way, what the Mac sent and
/// left behind once the computer reports it in place, or why nothing was placed.
final class ImportLineView: Pane {
    private typealias Copy = DesignCopy.Imports
    private let row = Stack.filled([], spacing: 10)
    private let hide: OpticalButton

    init(onHide: @escaping @MainActor () -> Void) {
        hide = OpticalButton(
            symbol: "xmark", style: .subtle, compact: true, id: RavineAccessibilityID.importLineHide, label: Copy.dismiss,
            tip: Copy.dismissWhy, onPress: onHide)
        super.init(background: .e1)
        pin(row, x: 12)
        edgeLine(.bottom)
        fix(height: 32)
        setGroup(RavineAccessibilityID.importLine)
    }

    /// Shows where the import stands.
    func show(_ status: ImportStatus) {
        func mark(_ symbol: String, _ paint: Paint) -> PanelBlock { PanelBlock("mark.\(symbol)") { Glyph(symbol, size: 10, weight: .semibold, paint) } }
        func said(_ text: String, _ paint: Paint = .ink, cut: NSLineBreakMode = .byTruncatingTail, why: String? = nil) -> PanelBlock {
            PanelBlock("said.\(paint).\(text)") {
                let label = OpticalLabel(text, paint, size: Plex.Size.small, cut: cut)
                label.toolTip = why ?? text
                return label
            }
        }
        func chips(_ chips: [ImportWording.Chip]) -> [PanelBlock] {
            chips.map { chip in
                PanelBlock("chip.\(chip.text)") {
                    let badge = OpticalBadge(chip.text, chip.warn ? .attention : .neutral, face: .sans, tip: chip.help)
                    badge.setAccessibilityHelp(chip.help)
                    return badge
                }
            }
        }
        let dot = said("·", .ink3), unknown = mark("questionmark", .amberText), end: [PanelBlock] = [.gap, .kept("hide", hide)]
        switch status {
        case .copying: row.show([PanelBlock("spinner") { Spinner(size: 11) }, said(Copy.copying, .ink2), .gap])
        case .unseen: row.show([unknown, said(Copy.unseen, cut: .byTruncatingMiddle)] + end)
        case .ended(let ended):
            let report = ImportReport(ended)
            if let failure = ImportWording.failure(report) {
                let isUnknown = report.outcome == .unknown
                row.show([isUnknown ? unknown : mark("xmark", .carmine), said(failure, cut: .byTruncatingMiddle)] + end)
                return
            }
            var blocks = [mark("checkmark", .emeraldText), said(ImportWording.dest(report.spec), cut: .byTruncatingMiddle)]
            blocks.append(said(Copy.inPlace, .ink2, why: Copy.inPlaceWhy))
            if let summary = report.summary { blocks += [dot, said(ImportWording.sent(summary), .ink2, why: Copy.sentWhy)] }
            let left = ImportWording.left(report), notes = ImportWording.notes(report)
            if !left.isEmpty { blocks += [dot, said(Copy.leftOnMac, .ink3)] + chips(left) }
            if !notes.isEmpty { blocks += [dot] + chips(notes) }
            row.show(blocks + end)
        }
    }
}
