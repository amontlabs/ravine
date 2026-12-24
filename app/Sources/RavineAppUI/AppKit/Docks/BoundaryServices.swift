import AppKit
import RavineAppCore
import RavineClient

/// The services of your Mac this computer is granted, or of the server it runs on
/// (`host-service-channel`): each grant as one line, what decides its calls under it, and a form to add
/// one. A grant is off until you confirm it.
final class BoundaryServices: BoundarySection {
    private let title: DockTitle
    private let none: OpticalLabel
    private let lines = Stack.column(spacing: 0)
    private let ghosts = DockGhosts()
    private let port = OpticalField(
        DesignCopy.Hosts.servicePort, id: RavineAccessibilityID.boundaryServicePort, face: .mono).leavingOnEscape()
    private let name = OpticalField(
        DesignCopy.Hosts.serviceName, id: RavineAccessibilityID.boundaryServiceName, face: .mono).leavingOnEscape()
    private let add = OpticalButton(DesignCopy.Hosts.serviceAdd, id: RavineAccessibilityID.boundaryServiceAdd)
    private let form: Stack
    private let confirm = GrantConfirm(id: RavineAccessibilityID.boundaryServiceGrant)
    private let notice = DockNotice()

    /// The grant the form asks you to confirm: nothing is sent until you do.
    private var asked: ServiceGrantDraft? { didSet { needsUpdateConstraints = true } }
    /// Why the form was not sent, before any call was made.
    private var problem: String? { didSet { needsUpdateConstraints = true } }
    private var opened: UInt16? { didSet { needsUpdateConstraints = true } }

    override init(_ source: BoundarySource) {
        title = DockTitle(ServiceCopy.on(source.store.host, DesignCopy.Hosts.serviceTitle))
        none = OpticalLabel(ServiceCopy.on(source.store.host, DesignCopy.Hosts.serviceNone), .ink3, size: Plex.Size.small, lines: 0)
        form = Stack.filled([port, name, add])
        super.init(source)
        port.fix(width: 72)
        confirm.words.setAccessibilityIdentifier(RavineAccessibilityID.boundaryServiceConfirm)
        [title, none, lines, ghosts, form, confirm, notice].forEach(content.addArrangedSubview)
        for field in [port, name] { field.onChange = { [weak self] _ in self?.problem = nil } }
    }

    private struct Service: Identifiable {
        let view: ServiceView
        var id: UInt16 { view.grant.port }
    }

    override func show(_ computer: ComputerRow, _ history: String?) {
        let store = source.store, isLive = source.isLive, underWay = source.ghosts(of: computer), rules = store.projection?.rules ?? []
        let views = ServiceView.of(computer: computer, rules: rules), granted = Set(views.map(\.grant.port))
        title.count = views.count
        lines.sync(views.map(Service.init), make: { ServiceLine($0.view.grant, store: store) }, update: { line, item in
            let port = item.view.grant.port
            line.show(item.view, of: computer, history, isOpen: opened == port, isRevoking: underWay.revokingServices.contains(port)) {
                [weak self] in self?.opened = self?.opened == port ? nil : port
            }
        })
        // A grant not in the row yet, and a revoke whose grant already left it.
        ghosts.ghosts = underWay.granting.filter { !granted.contains($0.port) }.map {
            .init(progress: DesignCopy.Progress.grantService, subject: "\($0.name) 127.0.0.1:\($0.port)")
        } + underWay.revokingServices.filter { !granted.contains($0) }.map {
            .init(progress: DesignCopy.Progress.revokeService, subject: "127.0.0.1:\($0)")
        } + (underWay.elsewhere.contains(.revokeService) ? [.init(progress: DesignCopy.Progress.revokeService)] : [])
        none.isHidden = !views.isEmpty || !ghosts.ghosts.isEmpty

        form.setShown(asked == nil)
        add.isEnabled = isLive && !port.text.isEmpty && !name.text.isEmpty
        let ask: @MainActor () -> Void = { [weak self] in self?.ask(computer, granted: granted) }
        (port.onSubmit, name.onSubmit, add.onPress) = (ask, ask, ask)
        confirm.setShown(asked != nil)
        if let asked {
            let key = ActionKey.service(computer: computer.id, port: asked.port)
            let sentence = CopyTemplate.fill(
                ServiceCopy.on(store.host, DesignCopy.Hosts.serviceConfirm), ["computer": computer.name, "port": String(asked.port)])
            confirm.show(
                "\(sentence) (\(asked.name))", port: asked.port, kept: ServiceRulesKept.kept(rules, computer: computer.id, port: asked.port),
                isBusy: store.actions[key] != nil, isLive: isLive, onCancel: { [weak self] in self?.asked = nil }
            ) { [weak self] in
                self?.granted(asked, store.submit(
                    .grantService(computer: computer.id, port: asked.port, name: asked.name), history: history))
            }
        }
        notice.text = problem ?? asked.flatMap { store.lastProblem(.service(computer: computer.id, port: $0.port)) }
    }

    /// Reads the form. The grant waits for your confirmation, whatever the form holds.
    private func ask(_ computer: ComputerRow, granted: Set<UInt16>) {
        let typed = name.text.trimmingCharacters(in: .whitespaces).lowercased()
        guard let number = ServicePort.parse(port.text) else {
            return problem = "Refused: the port is a number from 1024 to 65535"
        }
        guard ServiceName.isValid(typed) else {
            return problem = "Refused: the name is 1 to 32 of a-z, 0-9 and -, starting with a letter"
        }
        guard !granted.contains(number) else { return problem = "Refused: port \(number) is granted already" }
        guard computer.services.count < ServiceCopy.servicesMax else {
            return problem = "Refused: a computer is granted at most \(ServiceCopy.servicesMax) services"
        }
        problem = nil
        asked = ServiceGrantDraft(port: number, name: typed)
    }

    private func granted(_ draft: ServiceGrantDraft, _ submission: Submission) {
        switch submission {
        case .started:
            asked = nil
            (port.text, name.text) = ("", "")
            opened = draft.port
        case .notStarted(let why):
            guard let text = why.text else { return }
            problem = text
            asked = nil
        }
    }
}

/// Asks to confirm the grant of a port, and says before it what decides its calls from the moment it is
/// granted: a rule outlives the grant it was made for, and an extension brings its own.
final class GrantConfirm: NSView {
    let words = OpticalLabel("", size: Plex.Size.small, lines: 0)
    private let kept = OpticalLabel("", size: Plex.Size.small, lines: 0)
    private let all = DockNotice(DesignCopy.Hosts.serviceAllCallsWarning, .attention)
    private let rules: Stack
    private let cancel = OpticalButton(DesignCopy.Hosts.serviceCancel, compact: true)
    private let grant: OpticalButton

    init(id: String) {
        grant = OpticalButton(DesignCopy.Hosts.serviceGrant, style: .primary, compact: true, id: id)
        rules = Stack.column([kept, all], spacing: 6)
        super.init(frame: .zero)
        pin(DockCard(Stack.column([words, rules, Stack.bar([], [cancel, grant], spacing: 6)], spacing: 6)))
        isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(
        _ sentence: String, port: UInt16, kept: (text: String, allCalls: Bool)?, isBusy: Bool, isLive: Bool,
        onCancel: @escaping @MainActor () -> Void, onGrant: @escaping @MainActor () -> Void
    ) {
        words.text = sentence
        rules.isHidden = kept == nil
        rules.setGroup("service.\(port).rulesKept")
        self.kept.text = kept?.text ?? ""
        all.isHidden = kept?.allCalls != true
        cancel.onPress = onCancel
        grant.isBusy = isBusy
        grant.isEnabled = isLive || isBusy
        grant.onPress = onGrant
    }
}

// MARK: - One service

/// One granted service: its line, with the menu that revokes it, and, open, what decides its calls.
private final class ServiceLine: NSView {
    private let store: RavineStore
    private let row: DockRow
    private let toggle: Pressable
    private let count = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small - 1)
    private let more: OpticalButton
    private let notice = DockNotice()
    private let detail: ServiceDetail

    init(_ grant: ServiceGrant, store: RavineStore) {
        self.store = store
        toggle = Pressable(label: "\(grant.name), \(grant.address)", id: "service.\(grant.port)")
        let name = OpticalLabel(grant.name, weight: .medium)
        toggle.pin(Stack.filled([name, OpticalLabel(grant.address, .ink3, face: .mono, size: Plex.Size.small)], spacing: 8), y: 4)
        more = OpticalButton(
            symbol: "ellipsis", style: .subtle, compact: true, id: "service.\(grant.port).menu",
            label: "\(DesignCopy.Hosts.serviceMore) \(grant.name)", tip: DesignCopy.Hosts.serviceMore)
        more.setAccessibilityHelp(ServiceCopy.on(store.host, DesignCopy.Hosts.serviceRevokeWhy))
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        row = DockRow([toggle], [count, more])
        detail = ServiceDetail(grant.port, store: store)
        super.init(frame: .zero)
        pin(Stack.column([row, notice, detail], spacing: 4))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(
        _ view: ServiceView, of computer: ComputerRow, _ history: String?, isOpen: Bool, isRevoking: Bool,
        onToggle: @escaping @MainActor () -> Void
    ) {
        let store = store, port = view.grant.port, isLive = store.connectionState.isLive
        row.isLit = isOpen
        toggle.onPress = onToggle
        toggle.setAccessibilityValue(isOpen ? "open" : "closed")
        count.text = ServiceCopy.rulesCount(view.rulesCount)
        more.isBusy = isRevoking
        more.onPress = { [weak more] in
            guard let more else { return }
            MenuSurface.open([
                .init(id: "service.\(port).revoke", title: DesignCopy.Hosts.serviceRevoke, tone: .danger, isEnabled: isLive) {
                    store.submit(.revokeService(computer: computer.id, port: port), history: history)
                },
            ], from: more, label: more.accessibilityLabel() ?? "", minWidth: 140)
        }
        notice.text = store.lastProblem(.service(computer: computer.id, port: port))
        detail.setShown(isOpen)
        if isOpen { detail.show(view, of: computer, history) }
    }
}

/// What decides the calls to one service: all of them, or only those its rules allow, the rules, and a
/// form to add one.
private final class ServiceDetail: NSView {
    private let store: RavineStore
    private let port: UInt16
    private let all: DockChoice, only: DockChoice
    private let warning = DockNotice(DesignCopy.Hosts.serviceAllCallsWarning, .attention)
    private let confirm: OpticalButton
    private let confirmRow: Stack
    private let refuses = OpticalLabel(DesignCopy.Hosts.serviceNoRules, .ink3, size: Plex.Size.small, lines: 0)
    private let rules = Stack.column(spacing: 2)
    private let form: ServiceRuleForm
    /// All calls was chosen: its warning shows, and nothing is sent until you confirm it.
    private var isConfirming = false
    private var again: (@MainActor () -> Void)?

    init(_ port: UInt16, store: RavineStore) {
        self.store = store
        self.port = port
        all = DockChoice(DesignCopy.Hosts.serviceAllCalls, id: "service.\(port).all")
        only = DockChoice(DesignCopy.Hosts.serviceOnlyRules, id: "service.\(port).rules")
        warning.words.setAccessibilityIdentifier("service.\(port).warning")
        confirm = OpticalButton(DesignCopy.Hosts.serviceAllCalls, style: .primary, compact: true, id: "service.\(port).all.confirm")
        let cancel = OpticalButton(DesignCopy.Hosts.serviceCancel, compact: true)
        confirmRow = Stack.bar([], [cancel, confirm], spacing: 6)
        form = ServiceRuleForm(port, store: store)
        super.init(frame: .zero)
        pin(DockCard(Stack.column([
            Stack.column([all, only], spacing: 0), warning, confirmRow, refuses, rules, form,
        ], spacing: 8)))
        cancel.onPress = { [weak self] in self?.confirming(false) }
        isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private struct Listed: Identifiable {
        let rule: Rule
        var id: String { rule.id }
    }

    private func confirming(_ on: Bool) {
        isConfirming = on
        again?()
    }

    func show(_ view: ServiceView, of computer: ComputerRow, _ history: String?) {
        let store = store, port = port, isLive = store.connectionState.isLive, letsAll = view.allCalls
        again = { [weak self] in self?.show(view, of: computer, history) }
        if letsAll { isConfirming = false }
        let isAsking = isConfirming
        let isChanging = store.actions[.serviceRule(computer: computer.id, id: ServiceRuleText.allCallsId(port: port))] != nil
        all.isOn = letsAll || isAsking
        only.isOn = !letsAll && !isAsking
        (all.isBusy, only.isBusy) = (isChanging && !letsAll, isChanging && letsAll)
        (all.isEnabled, only.isEnabled) = (isLive, isLive)
        all.onPress = { [weak self] in if !letsAll { self?.confirming(true) } }
        only.onPress = { [weak self] in
            self?.confirming(false)
            guard letsAll else { return }
            let steps = view.rules.filter(\.isAllCalls).map { UserAction.removeServiceRule(computer: computer.id, id: $0.id) }
            store.submitInOrder(steps, history: history)
        }
        warning.isHidden = !letsAll && !isAsking
        confirmRow.setShown(isAsking)
        confirm.isEnabled = isLive
        confirm.onPress = { [weak self] in
            self?.confirming(false)
            store.submit(.addServiceRule(computer: computer.id, rule: ServiceRuleText.allCallsRule(port: port)), history: history)
        }
        refuses.isHidden = letsAll || !ServiceView.refusesEveryCall(view.limitingRules)
        rules.sync(view.limitingRules.map(Listed.init), make: { _ in ServiceRuleLine() }, update: { line, item in
            let rule = item.rule, key = ActionKey.serviceRule(computer: computer.id, id: rule.id)
            line.show(rule, isBusy: store.actions[key] != nil, isLive: isLive, problem: store.lastProblem(key)) {
                store.submit(.removeServiceRule(computer: computer.id, id: rule.id), history: history)
            }
        })
        form.setShown(!letsAll)
        form.show(for: computer, history)
    }
}

private final class ServiceRuleLine: NSView {
    private let badge = OpticalBadge("")
    private let calls = OpticalLabel("", face: .mono, size: Plex.Size.small, lines: 0)
    private let remove = DockRow.remove(tip: DesignCopy.Hosts.serviceRemoveRule)
    private let notice = DockNotice()

    init() {
        super.init(frame: .zero)
        calls.isSelectable = true
        calls.setContentHuggingPriority(.init(1), for: .horizontal)
        pin(Stack.column([Stack.filled([badge, calls, remove], spacing: 8), notice], spacing: 2))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ rule: Rule, isBusy: Bool, isLive: Bool, problem: String?, onRemove: @escaping @MainActor () -> Void) {
        badge.show(rule.action)
        calls.text = ServiceRuleText.callsPhrase(rule)
        remove.isBusy = isBusy
        remove.isEnabled = isLive || isBusy
        remove.setAccessibilityLabel("\(DesignCopy.Hosts.serviceRemoveRule) \(calls.text)")
        remove.onPress = onRemove
        notice.text = problem
    }
}

/// A rule as a person writes it: what it does, and the method, the path and a field of the body it is
/// about, any of them left out.
private final class ServiceRuleForm: NSView {
    private let store: RavineStore
    private let port: UInt16
    private let action = DockPicker("", label: "Action", compact: true), compare = DockPicker("", label: "Compare", compact: true)
    private let method = OpticalField("\(DesignCopy.Hosts.serviceMethod): GET", face: .mono, compact: true).leavingOnEscape()
    private let path = OpticalField("\(DesignCopy.Hosts.servicePath): /api/tags", face: .mono, compact: true).leavingOnEscape()
    private let key = OpticalField("\(DesignCopy.Hosts.serviceField): model", face: .mono, compact: true).leavingOnEscape()
    private let values = OpticalField(DesignCopy.Hosts.serviceValues, face: .mono, compact: true).leavingOnEscape()
    private let add: OpticalButton
    private let notice = DockNotice()
    /// What the two menus hold. What is typed stays in the fields.
    private var picked = ServiceRuleDraft()
    private var again: (@MainActor () -> Void)?

    init(_ port: UInt16, store: RavineStore) {
        self.store = store
        self.port = port
        add = OpticalButton(DesignCopy.Hosts.serviceAddRule, compact: true, id: "service.\(port).addRule")
        super.init(frame: .zero)
        pin(Stack.column([
            Stack.filled([action, method]), path, Stack.filled([key, compare]), values, Stack.bar([], [add]), notice,
        ], spacing: 6))
        for field in [method, path, key, values] { field.onChange = { [weak self] _ in self?.edited() } }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func edited() {
        notice.text = nil
        again?()
    }

    private var draft: ServiceRuleDraft {
        var draft = picked
        (draft.method, draft.path, draft.fieldKey) = (method.text, path.text, key.text)
        draft.fieldValues = values.text.split(separator: ",").map(String.init)
        return draft
    }

    func show(for computer: ComputerRow, _ history: String?) {
        let store = store
        again = { [weak self] in self?.show(for: computer, history) }
        action.show([RuleAction.allow, .hold, .deny].map { choice in
            .init(id: "rule.\(choice.rawValue)", title: ServiceCopy.actionWord(choice), isChecked: choice == picked.action) { [weak self] in
                self?.picked.action = choice
                self?.edited()
            }
        })
        compare.show(FieldOp.allCases.map { choice in
            .init(id: "rule.\(choice.rawValue)", title: ServiceCopy.opWord(choice), isChecked: choice == picked.fieldOp) { [weak self] in
                self?.picked.fieldOp = choice
                self?.edited()
            }
        })
        add.isBusy = draft.rule(port: port).map { store.actions[.serviceRule(computer: computer.id, id: $0.id)] != nil } ?? false
        add.isEnabled = add.isBusy || store.connectionState.isLive
        add.onPress = { [weak self] in
            guard let self else { return }
            let filled = draft
            guard let rule = filled.rule(port: port) else {
                notice.text = filled.problem.map { "Refused: " + $0.prefix(1).lowercased() + String($0.dropFirst()) }
                return
            }
            switch store.submit(.addServiceRule(computer: computer.id, rule: rule), history: history) {
            case .started:
                picked = ServiceRuleDraft()
                for field in [method, path, key, values] { field.text = "" }
                edited()
            case .notStarted(let why): notice.text = why.text
            }
        }
    }
}

// MARK: - Extensions

/// The extensions installed on the computer, each with whether its rules are on, and the way to every
/// extension the engine holds.
final class BoundaryExtensions: BoundarySection {
    private let title: DockTitle
    private let none = OpticalLabel(DesignCopy.Hosts.empty, .ink3, size: Plex.Size.small)
    private let lines = Stack.column(spacing: 0)

    override init(_ source: BoundarySource) {
        title = DockTitle(DesignCopy.Extensions.title, trailing: [
            OpticalButton(
                DesignCopy.Extensions.openAll, style: .subtle, compact: true, id: RavineAccessibilityID.boundaryExtensionsOpen,
                tip: DesignCopy.Extensions.openWhy
            ) { source.shell.open(.extensions) },
        ])
        super.init(source)
        [title, none, lines].forEach(content.addArrangedSubview)
    }

    fileprivate struct Installed: Identifiable {
        let id: String, name: String
        var origin: ExtensionOrigin?
        let isEnabled: Bool
    }

    override func show(_ computer: ComputerRow, _ history: String?) {
        let store = source.store, list = store.extensionList.value
        // Before the engine's list is read, the rows of the state shown stand in, by id.
        let shown = list == nil
            ? (store.projection?.extensions(of: computer.id) ?? []).map { Installed(id: $0.id, name: $0.id, isEnabled: $0.enabled) }
            : ExtensionCatalog.rows(list: list, projection: store.projection, computer: computer.id)
                .filter { $0.status == .installed || $0.status == .disabled }
                .map { Installed(id: $0.id, name: $0.name, origin: $0.origin, isEnabled: $0.status == .installed) }
        title.count = shown.count
        none.isHidden = !shown.isEmpty
        lines.sync(shown, make: { _ in ExtensionLine() }, update: { line, item in
            line.show(item, presets: list?.servicePresets(of: item.id) ?? [], of: computer, history, store: store)
        })
    }
}

private final class ExtensionLine: NSView {
    private let name = OpticalLabel("", face: .mono, size: Plex.Size.small)
    private let origin = OpticalBadge("")
    private let standing = OpticalLabel("", face: .mono, size: Plex.Size.small - 1)
    private let presets = Stack.column(spacing: 6)

    init() {
        super.init(frame: .zero)
        standing.setContentCompressionResistancePriority(.required, for: .horizontal)
        let whole = Stack.column([DockRow([name], [origin, standing]), presets], spacing: 0)
        pin(whole)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private struct Preset: Identifiable {
        let preset: ExtensionServicePreset
        var id: UInt16 { preset.port }
    }

    func show(
        _ item: BoundaryExtensions.Installed, presets named: [ExtensionServicePreset], of computer: ComputerRow, _ history: String?,
        store: RavineStore
    ) {
        name.text = item.name
        let isMissing = item.origin == .missing
        origin.isHidden = item.origin == nil || item.origin == .shipped
        origin.text = item.origin.map { ExtensionOriginMark.word($0).uppercased() } ?? ""
        origin.tone = isMissing ? .attention : .neutral
        origin.toolTip = isMissing ? DesignCopy.Extensions.missingWhy : nil
        standing.text = item.isEnabled ? DesignCopy.Extensions.installed : DesignCopy.Extensions.disabled
        standing.paint = item.isEnabled ? .ink3 : .amberText
        presets.isHidden = named.isEmpty
        presets.sync(named.map(Preset.init), make: { ServicePresetLine($0.preset.port) }, update: { line, item2 in
            line.show(item2.preset, isOffered: item.isEnabled, of: computer, history, store: store)
        })
    }
}

/// What a preset says of a port of your Mac, and the grant as a step of its own: enabling an extension
/// never grants it. The step is offered once the extension is enabled, and asks you to confirm.
private final class ServicePresetLine: NSView {
    private let words = OpticalLabel("", size: Plex.Size.small, lines: 0)
    private let have = OpticalLabel(DesignCopy.Extensions.serviceGrantedAlready, .ink3, face: .mono, size: Plex.Size.small - 1)
    private let step: OpticalButton
    private let confirm: GrantConfirm
    private let notice = DockNotice()
    private var isConfirming = false
    private var again: (@MainActor () -> Void)?

    init(_ port: UInt16) {
        step = OpticalButton(DesignCopy.Extensions.serviceGrantStep, compact: true, id: "service.preset.\(port)")
        confirm = GrantConfirm(id: "service.preset.\(port).grant")
        super.init(frame: .zero)
        pin(Stack.column([words, have, Stack.row([step]), confirm, notice], spacing: 4), y: 3)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func confirming(_ on: Bool) {
        isConfirming = on
        again?()
    }

    func show(
        _ preset: ExtensionServicePreset, isOffered: Bool, of computer: ComputerRow, _ history: String?, store: RavineStore
    ) {
        again = { [weak self] in self?.show(preset, isOffered: isOffered, of: computer, history, store: store) }
        let port = preset.port, key = ActionKey.service(computer: computer.id, port: port), isLive = store.connectionState.isLive
        let isGranted = computer.services.contains { $0.port == port }, isBusy = store.actions[key] != nil
        if isGranted || !isOffered { isConfirming = false }
        words.text = CopyTemplate.fill(
            ServiceCopy.on(store.host, DesignCopy.Extensions.servicePreset), ["port": String(port), "name": preset.name])
        have.isHidden = !isGranted
        step.title = CopyTemplate.fill(
            ServiceCopy.on(store.host, DesignCopy.Extensions.serviceGrantStep), ["computer": computer.name, "port": String(port)]) + "…"
        step.setAccessibilityLabel(step.title)
        step.superview?.isHidden = isGranted || !isOffered || isConfirming
        step.isBusy = isBusy
        step.isEnabled = isLive || isBusy
        step.onPress = { [weak self] in self?.confirming(true) }
        confirm.setShown(isConfirming)
        confirm.show(
            DesignCopy.Extensions.serviceGrantStepWhy, port: port,
            kept: ServiceRulesKept.kept(store.projection?.rules ?? [], computer: computer.id, port: port), isBusy: isBusy, isLive: isLive,
            onCancel: { [weak self] in self?.confirming(false) }
        ) { [weak self] in
            self?.confirming(false)
            store.submit(
                .grantService(computer: computer.id, port: port, name: ServicePresetLines.grantName(preset)), history: history)
        }
        notice.text = store.lastProblem(key)
    }
}
