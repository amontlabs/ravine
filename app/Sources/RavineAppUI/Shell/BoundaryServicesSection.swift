import RavineAppCore
import RavineClient
import SwiftUI

/// The services of your Mac this computer is granted, in the Boundary dock (`host-service-channel`):
/// each grant as one line (its name, `127.0.0.1:<port>`, how many rules it has, and a menu to revoke
/// it), what its calls are decided by (All calls, or only the calls its rules allow), and a form to add
/// one. A grant is off until you confirm it; a revoke or a grant under way shows as a dashed row.
struct BoundaryServicesSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let ghosts: BoundaryGhosts

    @State private var portText = ""
    @State private var nameText = ""
    /// The grant the form asks you to confirm: nothing is sent until you do.
    @State private var confirming: ServiceGrantDraft?
    /// Why the form was not sent, in its own words, before any call was made.
    @State private var formProblem: String?
    @State private var expanded: UInt16?
    @Environment(\.palette) private var palette

    var body: some View {
        let views = ServiceView.of(computer: computer, rules: store.projection?.rules ?? [])
        let live = store.connectionState.isLive
        let history = store.projection?.history
        let granted = Set(views.map(\.grant.port))
        // A grant not in the row yet, and a revoke whose grant already left it: dashed rows.
        let granting = ghosts.granting.filter { !granted.contains($0.port) }
        let revokedAway = ghosts.revokingServices.filter { !granted.contains($0) }
        VStack(alignment: .leading, spacing: 6) {
            BoundarySectionTitle(DesignCopy.Hosts.serviceTitle, count: views.count)
            VStack(alignment: .leading, spacing: 0) {
                if views.isEmpty && granting.isEmpty && revokedAway.isEmpty {
                    Text(DesignCopy.Hosts.serviceNone)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .padding(.vertical, 2)
                }
                ForEach(views, id: \.grant.port) { view in
                    ServiceRows(
                        store: store, computer: computer, view: view, live: live,
                        history: history, isOpen: expanded == view.grant.port,
                        revoking: ghosts.revokingServices.contains(view.grant.port)
                    ) {
                        expanded = expanded == view.grant.port ? nil : view.grant.port
                    }
                }
                ForEach(granting, id: \.port) { g in
                    GhostPendingRow(progress: DesignCopy.Progress.grantService, subject: "\(g.name) 127.0.0.1:\(g.port)")
                        .padding(.top, 2)
                }
                ForEach(revokedAway, id: \.self) { port in
                    GhostPendingRow(progress: DesignCopy.Progress.revokeService, subject: "127.0.0.1:\(port)")
                        .padding(.top, 2)
                }
            }
            form(live: live, granted: granted, history: history)
        }
        .onChange(of: computer.id) {
            confirming = nil
            formProblem = nil
            expanded = nil
        }
        .onChange(of: confirming) { oldValue, newValue in
            if oldValue == nil, newValue != nil {
                ShellState.releaseDismissedPanelFocus()
                ShellState.releaseOrphanedResponder()
                Task { @MainActor in ShellState.releaseOrphanedResponder() }
            }
        }
    }

    // MARK: The form

    @ViewBuilder
    private func form(live: Bool, granted: Set<UInt16>, history: String?) -> some View {
        if let draft = confirming {
            let key = ActionKey.service(computer: computer.id, port: draft.port)
            VStack(alignment: .trailing, spacing: 6) {
                Text(confirmation(draft))
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(RavineAccessibilityID.boundaryServiceConfirm)
                HStack(spacing: 6) {
                    ActionButton(title: DesignCopy.Hosts.serviceCancel, role: .secondary, size: .compact) {
                        confirming = nil
                    }
                    ActionButton(
                        title: DesignCopy.Hosts.serviceGrant, role: .primary, size: .compact,
                        isBusy: store.actions[key] != nil
                    ) {
                        grant(draft, history: history)
                    }
                    .disabled(!live)
                    .accessibilityIdentifier(RavineAccessibilityID.boundaryServiceGrant)
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous).fill(palette.e1))
        } else {
            HStack(spacing: 6) {
                RavineTextField(
                    placeholder: DesignCopy.Hosts.servicePort, text: $portText, compact: false, monospaced: true,
                    blurOnEscape: true, accessibilityIdentifier: RavineAccessibilityID.boundaryServicePort
                ) { ask(granted: granted) }
                    .frame(width: 84)
                RavineTextField(
                    placeholder: DesignCopy.Hosts.serviceName, text: $nameText, compact: false, monospaced: true,
                    blurOnEscape: true, accessibilityIdentifier: RavineAccessibilityID.boundaryServiceName
                ) { ask(granted: granted) }
                ActionButton(title: DesignCopy.Hosts.serviceAdd, role: .secondary, size: .regular) {
                    ask(granted: granted)
                }
                .disabled(!live || portText.isEmpty || nameText.isEmpty)
                .accessibilityIdentifier(RavineAccessibilityID.boundaryServiceAdd)
            }
            .onDisappear { ShellState.releaseOrphanedResponder() }
            .onChange(of: portText) { formProblem = nil }
            .onChange(of: nameText) { formProblem = nil }
            if let formProblem {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: formProblem, tone: .alert)
            }
        }
        if let draft = confirming, let problem = store.lastProblem(.service(computer: computer.id, port: draft.port)) {
            WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
        }
    }

    /// `Let dev-box reach port 11434 on this Mac (ollama)`.
    private func confirmation(_ draft: ServiceGrantDraft) -> String {
        ServiceCopy.fill(DesignCopy.Hosts.serviceConfirm, ["computer": computer.name, "port": String(draft.port)])
            + " (\(draft.name))"
    }

    /// Reads the form; the grant waits for your confirmation, whatever the form holds.
    private func ask(granted: Set<UInt16>) {
        let name = nameText.trimmingCharacters(in: .whitespaces).lowercased()
        guard let port = ServicePort.parse(portText) else {
            formProblem = "Refused: the port is a number from 1024 to 65535"
            return
        }
        guard ServiceName.isValid(name) else {
            formProblem = "Refused: the name is 1 to 32 of a-z, 0-9 and -, starting with a letter"
            return
        }
        guard !granted.contains(port) else {
            formProblem = "Refused: port \(port) is granted already"
            return
        }
        guard computer.services.count < ServiceCopy.servicesMax else {
            formProblem = "Refused: a computer is granted at most \(ServiceCopy.servicesMax) services"
            return
        }
        formProblem = nil
        confirming = ServiceGrantDraft(port: port, name: name)
    }

    private func grant(_ draft: ServiceGrantDraft, history: String?) {
        let submission = store.submit(
            .grantService(computer: computer.id, port: draft.port, name: draft.name), history: history)
        if case .started = submission {
            confirming = nil
            portText = ""
            nameText = ""
            expanded = draft.port
        } else if case .notStarted(let why) = submission, let text = why.text {
            formProblem = text
            confirming = nil
        }
    }
}

/// A grant the form asks you to confirm.
struct ServiceGrantDraft: Equatable {
    let port: UInt16
    let name: String
}

/// Words with a place in them, filled in.
enum ServiceCopy {
    static let servicesMax = 8

    /// `fill("Let {computer} reach port {port}", ["computer": "dev-box", "port": "1"])`.
    static func fill(_ template: String, _ values: [String: String]) -> String {
        var out = template
        for (key, value) in values { out = out.replacingOccurrences(of: "{\(key)}", with: value) }
        return out
    }

    /// `1 rule`, `3 rules`.
    static func rulesCount(_ n: Int) -> String {
        n == 1 ? DesignCopy.Hosts.serviceRulesOne : fill(DesignCopy.Hosts.serviceRulesMany, ["n": String(n)])
    }

    static func actionWord(_ action: RuleAction) -> String {
        switch action {
        case .allow: DesignCopy.Hosts.serviceActionAllow
        case .hold: DesignCopy.Hosts.serviceActionHold
        case .deny: DesignCopy.Hosts.serviceActionDeny
        }
    }

    static func opWord(_ op: FieldOp) -> String {
        switch op {
        case .equals: DesignCopy.Hosts.serviceOpEquals
        case .prefix: DesignCopy.Hosts.serviceOpPrefix
        case .suffix: DesignCopy.Hosts.serviceOpSuffix
        }
    }

    /// What a rule names, as a person reads it: `GET /api/tags`, or `POST /api/chat when model
    /// starts with llama3:`.
    static func phrase(_ rule: Rule) -> String {
        phrase(method: rule.method, path: rule.path, field: rule.field)
    }

    /// The same for the parts of a rule, as a manifest's rule has them.
    static func phrase(method: String, path: String, field: FieldMatch?) -> String {
        if method.isEmpty, path.isEmpty, field == nil { return DesignCopy.Hosts.serviceAllCalls.lowercased() }
        let target = [method, path].filter { !$0.isEmpty }.joined(separator: " ")
        var out = target.isEmpty ? "calls" : target
        if let field {
            out += " when \(field.key) \(opWord(field.op)) \(field.values.joined(separator: " or "))"
        }
        return out
    }
}

// MARK: - One service

/// One granted service: its line, and, open, what decides its calls.
private struct ServiceRows: View {
    let store: RavineStore
    let computer: ComputerRow
    let view: ServiceView
    let live: Bool
    /// The history the dock was drawn in: every call below is sent in it.
    let history: String?
    let isOpen: Bool
    let revoking: Bool
    let toggle: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        let grant = view.grant
        let key = ActionKey.service(computer: computer.id, port: grant.port)
        VStack(alignment: .leading, spacing: 0) {
            BoundaryRow(isLit: isOpen) {
                Button(action: toggle) {
                    HStack(spacing: 8) {
                        Text(grant.name)
                            .font(.ravine(.body, weight: .medium))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(verbatim: grant.address)
                            .font(RavineFonts.monoFont(size: 12))
                            .foregroundStyle(palette.ink3)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(grant.name), \(grant.address)")
                .accessibilityValue(isOpen ? "open" : "closed")
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("service.\(grant.port)")
            } trailing: {
                HStack(spacing: 8) {
                    Text(ServiceCopy.rulesCount(view.rulesCount))
                        .font(RavineFonts.monoFont(size: 11))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                    if revoking {
                        BusySpinner(size: 11, color: palette.ink3)
                            .frame(width: 22, height: 22)
                            .help(DesignCopy.Progress.revokeService)
                    } else {
                        Menu {
                            Button(DesignCopy.Hosts.serviceRevoke, role: .destructive) {
                                store.submit(
                                    .revokeService(computer: computer.id, port: grant.port), history: history)
                            }
                            .disabled(!live)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.ink3)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .menuStyle(.button)
                        .menuIndicator(.hidden)
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help(DesignCopy.Hosts.serviceRevokeWhy)
                        .accessibilityLabel("\(DesignCopy.Hosts.serviceMore) \(grant.name)")
                        .accessibilityIdentifier("service.\(grant.port).menu")
                    }
                }
            }
            if let problem = store.lastProblem(key) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
                    .padding(.top, 4)
            }
            if isOpen {
                ServiceDetail(store: store, computer: computer, view: view, live: live, history: history)
                    .padding(.top, 2)
                    .padding(.bottom, 8)
            }
        }
    }
}

/// What decides the calls to one service: All calls, or only the calls its rules allow, the rules,
/// and a form to add one.
private struct ServiceDetail: View {
    let store: RavineStore
    let computer: ComputerRow
    let view: ServiceView
    let live: Bool
    let history: String?

    @State private var draft = ServiceRuleDraft()
    @State private var valuesText = ""
    @State private var problem: String?
    /// All calls was chosen: its warning is shown and nothing is sent until you confirm it.
    @State private var confirmingAll = false
    @Environment(\.palette) private var palette

    var body: some View {
        let port = view.grant.port
        let allCalls = view.allCalls
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                choice(DesignCopy.Hosts.serviceAllCalls, selected: allCalls || confirmingAll, id: "service.\(port).all") {
                    if !allCalls { confirmingAll = true }
                }
                choice(DesignCopy.Hosts.serviceOnlyRules, selected: !allCalls && !confirmingAll, id: "service.\(port).rules") {
                    confirmingAll = false
                    guard allCalls else { return }
                    let steps = view.rules.filter(\.isAllCalls).map {
                        UserAction.removeServiceRule(computer: computer.id, id: $0.id)
                    }
                    _ = store.submitInOrder(steps, history: history)
                }
            }
            if allCalls || confirmingAll {
                WorkspaceNotice(
                    symbol: "exclamationmark.triangle", text: DesignCopy.Hosts.serviceAllCallsWarning, tone: .attention
                )
                .accessibilityIdentifier("service.\(port).warning")
            }
            if confirmingAll && !allCalls {
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    ActionButton(title: DesignCopy.Hosts.serviceCancel, role: .secondary, size: .compact) {
                        confirmingAll = false
                    }
                    ActionButton(title: DesignCopy.Hosts.serviceAllCalls, role: .primary, size: .compact) {
                        confirmingAll = false
                        store.submit(
                            .addServiceRule(computer: computer.id, rule: ServiceRuleText.allCallsRule(port: port)),
                            history: history)
                    }
                    .disabled(!live)
                    .accessibilityIdentifier("service.\(port).all.confirm")
                }
            }
            if !allCalls {
                let shown = view.limitingRules
                if ServiceView.refusesEveryCall(shown) {
                    Text(DesignCopy.Hosts.serviceNoRules)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(shown, id: \.id) { rule in
                    ruleRow(rule)
                }
                ruleForm(port: port, history: history)
            } else {
                ForEach(view.limitingRules, id: \.id) { rule in
                    ruleRow(rule)
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous).fill(palette.e1))
        .accessibilityElement(children: .contain)
    }

    private func choice(_ title: String, selected: Bool, id: String, action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 12))
                    .foregroundStyle(selected ? palette.clay : palette.ink3)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!live)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(id)
    }

    private func ruleRow(_ rule: Rule) -> some View {
        let key = ActionKey.serviceRule(computer: computer.id, id: rule.id)
        let underWay = store.actions[key]
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                RuleActionTag(action: rule.action)
                Text(ServiceCopy.phrase(rule))
                    .font(RavineFonts.monoFont(size: 12))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                if underWay != nil {
                    BusySpinner(size: 11, color: palette.ink3).frame(width: 22, height: 22)
                } else {
                    BoundaryRemoveButton(title: "\(DesignCopy.Hosts.serviceRemoveRule) \(ServiceCopy.phrase(rule))") {
                        store.submit(
                            .removeServiceRule(computer: computer.id, id: rule.id), history: history)
                    }
                    .disabled(!live)
                }
            }
            if let text = store.lastProblem(key) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func ruleForm(port: UInt16, history: String?) -> some View {
        let actions: [MachinedMenuPicker<RuleAction>.Item] = [RuleAction.allow, .hold, .deny].map {
            .init(value: $0, title: ServiceCopy.actionWord($0))
        }
        let ops: [MachinedMenuPicker<FieldOp>.Item] = FieldOp.allCases.map { .init(value: $0, title: ServiceCopy.opWord($0)) }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                MachinedMenuPicker(
                    selection: Binding<RuleAction?>(get: { draft.action }, set: { draft.action = $0 ?? .allow }), items: actions,
                    compact: true, accessibilityTitle: "Action")
                RavineTextField(
                    placeholder: "\(DesignCopy.Hosts.serviceMethod): GET", text: $draft.method, compact: true,
                    monospaced: true, blurOnEscape: true)
            }
            RavineTextField(
                placeholder: "\(DesignCopy.Hosts.servicePath): /api/tags", text: $draft.path, compact: true,
                monospaced: true, blurOnEscape: true)
            HStack(spacing: 6) {
                RavineTextField(
                    placeholder: "\(DesignCopy.Hosts.serviceField): model", text: $draft.fieldKey, compact: true,
                    monospaced: true, blurOnEscape: true)
                MachinedMenuPicker(
                    selection: Binding<FieldOp?>(get: { draft.fieldOp }, set: { draft.fieldOp = $0 ?? .equals }), items: ops,
                    compact: true, accessibilityTitle: "Compare")
            }
            RavineTextField(
                placeholder: DesignCopy.Hosts.serviceValues, text: $valuesText, compact: true, monospaced: true,
                blurOnEscape: true)
            HStack {
                Spacer(minLength: 0)
                ActionButton(title: DesignCopy.Hosts.serviceAddRule, role: .secondary, size: .compact, isBusy: ruleBusy) {
                    add(port: port, history: history)
                }
                .disabled(!live)
                .accessibilityIdentifier("service.\(port).addRule")
            }
            if let problem {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
            }
        }
        .onChange(of: valuesText) { problem = nil }
        .onChange(of: draft) { problem = nil }
    }

    private var ruleBusy: Bool {
        guard let rule = pending?.rule else { return false }
        return store.actions[.serviceRule(computer: computer.id, id: rule.id)] != nil
    }

    private var pending: (rule: Rule, text: String)? {
        var d = draft
        d.fieldValues = valuesText.split(separator: ",").map(String.init)
        return d.rule(port: view.grant.port).map { ($0, "") }
    }

    private func add(port: UInt16, history: String?) {
        var d = draft
        d.fieldValues = valuesText.split(separator: ",").map(String.init)
        guard let rule = d.rule(port: port) else {
            problem = d.problem.map { "Refused: " + $0.prefix(1).lowercased() + String($0.dropFirst()) }
            return
        }
        problem = nil
        let submission = store.submit(.addServiceRule(computer: computer.id, rule: rule), history: history)
        if case .started = submission {
            draft = ServiceRuleDraft()
            valuesText = ""
        } else if case .notStarted(let why) = submission {
            problem = why.text
        }
    }
}

// MARK: - A preset that names a service

/// What a preset says of a port of your Mac, and the grant as a step of its own: enabling an
/// extension never grants it. The line is always shown; the step is offered once the extension is
/// enabled on the computer, and it asks you to confirm before anything is sent.
struct ServicePresetLines: View {
    let store: RavineStore
    let computer: ComputerRow
    let presets: [ExtensionServicePreset]
    /// Whether the extension is enabled on this computer: only then is the grant offered.
    let enabled: Bool

    @State private var confirming: UInt16?
    @Environment(\.palette) private var palette

    var body: some View {
        let live = store.connectionState.isLive
        let history = store.projection?.history
        VStack(alignment: .leading, spacing: 6) {
            ForEach(presets, id: \.port) { preset in
                let have = computer.services.contains { $0.port == preset.port }
                let key = ActionKey.service(computer: computer.id, port: preset.port)
                VStack(alignment: .leading, spacing: 4) {
                    Text(ServiceCopy.fill(DesignCopy.Extensions.servicePreset, ["port": String(preset.port), "name": preset.name]))
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if have {
                        Text(DesignCopy.Extensions.serviceGrantedAlready)
                            .font(RavineFonts.monoFont(size: 11))
                            .foregroundStyle(palette.ink3)
                    } else if enabled {
                        if confirming == preset.port {
                            Text(DesignCopy.Extensions.serviceGrantStepWhy)
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink3)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 6) {
                                Spacer(minLength: 0)
                                ActionButton(title: DesignCopy.Hosts.serviceCancel, role: .secondary, size: .compact) {
                                    confirming = nil
                                }
                                ActionButton(
                                    title: DesignCopy.Hosts.serviceGrant, role: .primary, size: .compact,
                                    isBusy: store.actions[key] != nil
                                ) {
                                    confirming = nil
                                    store.submit(
                                        .grantService(computer: computer.id, port: preset.port, name: preset.id), history: history)
                                }
                                .disabled(!live)
                                .accessibilityIdentifier("service.preset.\(preset.port).grant")
                            }
                        } else {
                            ActionButton(
                                title: ServiceCopy.fill(
                                    DesignCopy.Extensions.serviceGrantStep, ["computer": computer.name, "port": String(preset.port)]) + "\u{2026}",
                                role: .secondary, size: .compact, isBusy: store.actions[key] != nil
                            ) {
                                confirming = preset.port
                            }
                            .disabled(!live)
                            .accessibilityIdentifier("service.preset.\(preset.port)")
                        }
                    }
                    if let problem = store.lastProblem(key) {
                        WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
                    }
                }
            }
        }
        .onChange(of: computer.id) { confirming = nil }
    }
}
