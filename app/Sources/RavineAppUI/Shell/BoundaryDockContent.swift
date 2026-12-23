import RavineAppCore
import RavineClient
import SwiftUI

/// The boundary of one computer in the 360pt right dock, as the engine has it now whatever span
/// the workspace shows: its network mode, its host list (which hosts it may reach in limited
/// mode and which ones the boundary reads), the hosts it was seen reaching or refused, its ports
/// and its attached secrets. A change sent and not done yet shows as a
/// dashed ghost knob or row; what the engine holds moves only when the engine says so.
struct BoundaryDockContent: View {
    let store: RavineStore
    let shell: ShellState
    let computer: ComputerRow

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The row as the engine has it now: the dock stays open while the computer changes.
        let row = store.projection?.computer(computer.id) ?? computer
        let ports = (store.projection?.ports ?? []).filter { $0.computer == row.id }.sorted { $0.guestPort < $1.guestPort }
        let ghosts = BoundaryGhosts(
            actions: store.actions.underWay, computer: row.id, ports: ports, operations: store.projection?.operations ?? [])
        let held = store.computerIsHeld(row.id)
        let highlightedHost = shell.highlightedBoundaryHost(for: row.id)

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("Boundary")
                        .font(.ravine(.body, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(row.name)
                        .font(RavineFonts.monoFont(size: 12))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                IconButton(symbol: "xmark", title: "Close (B)", compact: true) {
                    shell.closeDock(for: .computer(row.id))
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: Metrics.lensbarHeight)
            .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !store.connectionState.isLive {
                            WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
                        } else if held {
                            WorkspaceNotice(symbol: "hourglass", text: store.computerBusyTitle(row), tone: .attention)
                        }
                        BoundaryModeSection(store: store, computer: row, ghosts: ghosts, held: held)
                        if row.networkMode == .limited {
                            BoundaryAskUnlistedSection(store: store, computer: row)
                        }
                        BoundaryHostsSection(
                            store: store, computer: row, ghosts: ghosts, highlightedHost: highlightedHost)
                        BoundaryServicesSection(store: store, computer: row, ghosts: ghosts)
                        BoundarySeenSection(
                            store: store, computer: row, highlightedHost: highlightedHost)
                        BoundaryPortsSection(store: store, computer: row, ports: ports, ghosts: ghosts)
                        BoundarySecretsSection(store: store, computer: row, ghosts: ghosts) {
                            shell.openDock(.secrets(returnToBoundary: true), for: .computer(row.id))
                        }
                        BoundaryExtensionsSection(store: store, computer: row) {
                            shell.open(.extensions)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 12)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 20)
                }
                .workspaceHardScrollTop()
                .task(id: highlightedHost) {
                    guard let host = highlightedHost else { return }
                    try? await Task.sleep(for: .milliseconds(30))
                    guard !Task.isCancelled else { return }
                    if reduceMotion {
                        proxy.scrollTo("host:\(host)", anchor: nil)
                    } else {
                        withAnimation(Motion.select) {
                            proxy.scrollTo("host:\(host)", anchor: nil)
                        }
                    }
                }
            }
        }
        .background(palette.e2)
        .task(id: WorkspaceReload(id: computer.id, store: store)) {
            guard store.connectionState.isLive else { return }
            await store.loadHosts(computer: computer.id)
            // The presets and the extensions section read the engine's list; a list read before
            // is shown at once and kept fresh by its events.
            if store.extensionList.answer == nil { await store.loadExtensions() }
        }
    }
}

// MARK: - What is under way

/// The changes of one computer's boundary that were sent and are not done, read from the
/// actions under way: what each asked, never what the engine holds. A secret shows by its
/// number and the variable it is to be read under, never by its value.
struct BoundaryGhosts: Equatable {
    struct OpenPort: Equatable {
        let guestPort: UInt16
        let kind: PortKind
    }

    struct Attach: Equatable {
        let secretId: UInt64
        let envVar: String
    }

    /// The mode asked, while it is under way.
    var mode: NetworkMode?
    /// What makes the boundary narrower and was not asked here, but with the command or before the app was
    /// opened. The engine tells its kind, and not the host or the secret.
    var elsewhere: Set<OperationKind> = []
    /// The mode change may or may not have been carried out.
    var modeIsUnknown = false
    var allowing: [String] = []
    var revoking: [String] = []
    /// The hosts being revoked by taking back the rule that let them through.
    var revokedByRule: [String] = []
    var reading: [String] = []
    var unreading: [String] = []
    var opening: [OpenPort] = []
    var closing: [UInt16] = []
    var preGranting: [ClosedRange<UInt16>] = []
    var attaching: [Attach] = []
    var detaching: [UInt64] = []
    /// A grant of a service under way, by its port and the label asked.
    var granting: [Granting] = []
    /// A revoke of a service under way, by its port.
    var revokingServices: [UInt16] = []

    struct Granting: Equatable {
        let port: UInt16
        let name: String
    }

    init() {}

    /// A host change under way that shows as a pending row of the host list.
    struct PendingHost: Hashable {
        let progress: String
        /// Nil for a change that was not asked here.
        let host: String?
    }

    /// The pending rows under the host list: a host being allowed or read that is not on the
    /// list yet; a host being unread that left it, as unread takes the host off the read list
    /// when it is called, and stays shown until the helper confirms; and a host being revoked, which
    /// leaves it in the same way. One still listed shows the change on its own row.
    func pendingHostRows(listed: Set<String>) -> [PendingHost] {
        allowing.filter { !listed.contains($0) }.map { PendingHost(progress: DesignCopy.Progress.allow, host: $0) }
            + reading.filter { !listed.contains($0) }.map { PendingHost(progress: DesignCopy.Progress.read, host: $0) }
            + unreading.filter { !listed.contains($0) }.map { PendingHost(progress: DesignCopy.Progress.unread, host: $0) }
            + Set(revoking + revokedByRule).subtracting(listed).sorted().map { PendingHost(progress: DesignCopy.Progress.revoke, host: $0) }
            + (elsewhere.contains(.unreadHost) ? [PendingHost(progress: DesignCopy.Progress.unread, host: nil)] : [])
            + (elsewhere.contains(.revokeHost) ? [PendingHost(progress: DesignCopy.Progress.revoke, host: nil)] : [])
    }

    /// The mode the control shows as on its way. One asked elsewhere shows on the knob: the engine puts a
    /// narrower mode there at the call, and does not tell where a wider one goes.
    func pendingMode(on mode: NetworkMode) -> NetworkMode? { self.mode ?? (elsewhere.contains(.setMode) ? mode : nil) }

    /// The secrets being taken from the computer that the engine lists on it no more: one still listed shows
    /// it on its own row.
    func pendingDetaches(attached: Set<UInt64>) -> [UInt64] { detaching.filter { !attached.contains($0) } }

    /// `ports` are this computer's open ports: a close names its port by the engine's number,
    /// which only they tie to the computer. `operations` are the engine's, whoever asked for them.
    init(actions: [ActionUnderWay], computer: UInt64, ports: [PortRow], operations: [OperationRow] = []) {
        let portIds = Set(ports.filter { $0.computer == computer }.map(\.id))
        for action in actions {
            let ours: Bool = if case .port(let id) = action.key { portIds.contains(id) } else { action.key.computer == computer }
            guard ours, let intent = action.intent else { continue }
            switch intent {
            case .setNetworkMode(let mode):
                self.mode = mode
                modeIsUnknown = action.isUnknown
            case .allowHost(let host): allowing.append(host)
            case .revokeHost(let host): revoking.append(host)
            case .readHost(let host): reading.append(host)
            case .unreadHost(let host): unreading.append(host)
            case .openPort(let port, let kind): opening.append(OpenPort(guestPort: port, kind: kind))
            case .closePort(let port): closing.append(port)
            case .grantPorts(let first, let last): preGranting.append(first...last)
            case .attachSecret(let secret, let envVar): attaching.append(Attach(secretId: secret, envVar: envVar))
            case .detachSecret(let secret): detaching.append(secret)
            case .grantService(let port, let name): granting.append(Granting(port: port, name: name))
            case .revokeService(let port): revokingServices.append(port)
            case .removeServiceRule(_, let host): if let host { revokedByRule.append(host) }
            case .addServiceRule: continue
            // A pre-grant being removed shows on its own row, which is still listed.
            case .revokePorts, .addSecret, .deleteSecret, .setUpComputer, .forkComputer, .createCheckpoint, .restoreCheckpoint,
                 .lifecycle:
                continue
            }
        }
        let asked: [(OperationKind, Int)] = [
            (.setMode, mode == nil ? 0 : 1), (.revokeHost, revoking.count), (.unreadHost, unreading.count),
            (.detachSecret, detaching.count), (.revokeService, revokingServices.count),
        ]
        for (kind, own) in asked where operations.count(where: { $0.computer == computer && $0.kind == kind }) > own {
            elsewhere.insert(kind)
        }
    }
}

// MARK: - The host list

/// One host of a computer as its host list shows it: on the list of allowed hosts, let through
/// whole by a rule of the computer (Allow & add makes one), or read. The list and such a rule each
/// let the host through alone, so the row says it is allowed for either, and its x takes both back.
/// A rule that denies the host whole (Always deny makes one) wins over both: the row says the host
/// is always denied, and its x takes that rule back.
struct BoundaryHostRow: Equatable, Identifiable {
    let host: String
    /// On the computer's list of allowed hosts.
    var onList = false
    var isRead = false
    /// The ids of the rules that let the whole host through.
    var allowRules: [String] = []
    /// The ids of the rules that deny the whole host.
    var denyRules: [String] = []

    var id: String { host }
    var isDenied: Bool { !denyRules.isEmpty }
    var isAllowed: Bool { onList || !allowRules.isEmpty }

    /// The hosts of `computer` by name, from its row and the rules among `rules` that name one of
    /// them and nothing else.
    static func rows(of computer: ComputerRow, rules: [RuleRow]) -> [BoundaryHostRow] {
        var byHost: [String: BoundaryHostRow] = [:]
        for host in computer.hosts { byHost[host, default: BoundaryHostRow(host: host)].onList = true }
        for host in computer.readHosts { byHost[host, default: BoundaryHostRow(host: host)].isRead = true }
        for row in rules where row.computer == computer.id && row.rule.namesWholeHost {
            let host = row.rule.host
            switch row.rule.action {
            case .allow: byHost[host, default: BoundaryHostRow(host: host)].allowRules.append(row.rule.id)
            case .deny: byHost[host, default: BoundaryHostRow(host: host)].denyRules.append(row.rule.id)
            case .hold: break
            }
        }
        return byHost.values.sorted { $0.host < $1.host }
    }

    /// What its x sends, one step after the other: off the list, then each rule that lets it
    /// through; for a host denied, each rule that denies it, and what lets it through stays.
    func revoke(computer: UInt64) -> [UserAction] {
        if isDenied { return denyRules.map { .removeServiceRule(computer: computer, id: $0) } }
        return (onList ? [.revokeHost(computer: computer, host: host)] : [])
            + allowRules.map { .removeServiceRule(computer: computer, id: $0) }
    }
}

/// A rule of the computer's own that decides less than every request to its host, or holds them: on
/// some tools, a method or a path. It lists no host, and is shown on a row of its own to be seen and
/// taken back. Always deny of a model call held for its tool makes one, `ravine network add-rule` any.
/// The rules an extension brought go with the extension.
struct BoundaryRuleRow: Equatable, Identifiable {
    let rule: Rule

    var id: String { rule.id }

    /// What of its host it decides: a tool the provider runs, or the start of a request; empty for all
    /// of it.
    var what: String {
        switch rule.tool {
        case .equals(let kind): kind
        case .versionedPrefix(let prefix): "\(prefix)…"
        case .any: DesignCopy.Hosts.everyTool
        case .none: [rule.method, rule.path].filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    static func rows(of computer: UInt64, rules: [RuleRow]) -> [BoundaryRuleRow] {
        rules.lazy.filter { $0.computer == computer }.map(\.rule)
            .filter { !$0.isServiceRule && $0.extension.isEmpty && !($0.namesWholeHost && $0.action != .hold) }
            .map(BoundaryRuleRow.init)
            .sorted { ($0.rule.host, $0.what, $0.id) < ($1.rule.host, $1.what, $1.id) }
    }
}

extension RavineStore {
    /// Whether one of `steps` is under way, or waits for the one before it.
    func isUnderWay(anyOf steps: [UserAction]) -> Bool {
        func matches(_ kind: UserAction.Kind, _ key: ActionKey) -> Bool { steps.contains { $0.kind == kind && $0.key == key } }
        return steps.contains { actions[$0.key]?.kind == $0.kind }
            || sequences.values.contains { $0.isBusy && zip($0.kinds, $0.keys).contains(where: matches) }
    }

    /// Why the last of `steps` that was not done was not, while none is under way.
    func lastProblem(of steps: [UserAction]) -> String? {
        steps.lazy.compactMap { self.lastProblem($0.key) }.first
    }
}

// MARK: - Seen and refused

/// A host the computer was seen reaching or was refused, and that is not allowed now: from the
/// engine's lists and from the `host_reached` facts of the record held.
struct BoundarySeenHost: Equatable, Identifiable {
    let host: String
    /// How often the record says it was refused or reached, counted as the Network lens does.
    var refused = 0
    var reached = 0
    /// The engine lists it as refused.
    var listedRefused = false
    /// The time of its first line in the record held.
    var firstSeenNs: Int64?

    var id: String { host }

    var isRefused: Bool { refused > 0 || listedRefused }

    /// `refused 3×`, `reached 2×`, both when it was both, or `refused` or `seen` when the record held has no
    /// line that says either.
    var summary: String {
        let counted = [reached > 0 ? "reached \(reached)×" : nil, refused > 0 ? "refused \(refused)×" : nil].compactMap { $0 }
        if !counted.isEmpty { return counted.joined(separator: " · ") }
        return listedRefused ? "refused" : "seen"
    }

    /// The hosts seen or refused and not in `allowed`, the one first seen last on top, then
    /// those the record held does not show, by name. A port written after the host is dropped:
    /// a host is allowed by its name.
    static func build(lists: HostLists?, lines: [RecordLine], allowed: [String]) -> [BoundarySeenHost] {
        let allowedSet = Set(allowed)
        var byHost: [String: BoundarySeenHost] = [:]
        // A connection refused before it named a host has only its address, which no list takes.
        for tally in NetworkHostTally.of(lines.filter { $0.fields["host"]?.stringValue?.isEmpty == false }) {
            let host = bare(tally.host)
            guard !allowedSet.contains(host) else { continue }
            var entry = byHost[host] ?? BoundarySeenHost(host: host)
            entry.refused += tally.refused
            entry.reached += tally.reaches
            entry.firstSeenNs = (tally.lines.map(\.timeNs) + [entry.firstSeenNs].compactMap { $0 }).min()
            byHost[host] = entry
        }
        for host in lists?.denied ?? [] where !allowedSet.contains(bare(host)) {
            byHost[bare(host), default: BoundarySeenHost(host: bare(host))].listedRefused = true
        }
        for host in lists?.seen ?? [] where !allowedSet.contains(bare(host)) && byHost[bare(host)] == nil {
            byHost[bare(host)] = BoundarySeenHost(host: bare(host))
        }
        return byHost.values.sorted { a, b in
            switch (a.firstSeenNs, b.firstSeenNs) {
            case (let x?, let y?) where x != y: x > y
            case (.some, nil): true
            case (nil, .some): false
            default: a.host < b.host
            }
        }
    }

    /// The hosts the engine left out of `lists` and that no line of the record held shows either, in words:
    /// `and 210 more reached, 3 more refused, in the record`. Nil when there are none. One host may be both
    /// reached and refused, so the two are not added up.
    static func leftOut(lists: HostLists?, lines: [RecordLine]) -> String? {
        guard let lists, lists.seenLeftOut > 0 || lists.deniedLeftOut > 0 else { return nil }
        let tallies = NetworkHostTally.of(lines.filter { $0.fields["host"]?.stringValue?.isEmpty == false })
        func rest(_ leftOut: UInt32, past listed: [String], _ shown: (NetworkHostTally.Entry) -> Bool) -> Int {
            max(0, Int(leftOut) - Set(tallies.filter(shown).map { bare($0.host) }).subtracting(listed.map(bare)).count)
        }
        let reached = rest(lists.seenLeftOut, past: lists.seen) { $0.reaches > 0 }
        let refused = rest(lists.deniedLeftOut, past: lists.denied) { $0.refused > 0 }
        let said = [reached > 0 ? "\(reached) more reached" : nil, refused > 0 ? "\(refused) more refused" : nil]
            .compactMap { $0 }
        return said.isEmpty ? nil : "and \(said.joined(separator: ", ")), in the record"
    }

    /// `api.example.com` of `api.example.com:443`.
    static func bare(_ host: String) -> String {
        guard let colon = host.lastIndex(of: ":"), !host[host.index(after: colon)...].isEmpty,
              host[host.index(after: colon)...].allSatisfy(\.isNumber),
              !host[..<colon].contains(":")
        else { return host }
        return String(host[..<colon])
    }
}

// MARK: - Sections & Rows

typealias BoundarySectionTitle = WorkbenchSectionTitle

/// A workbench `.hr` row inside the Boundary dock: hover `e3` bleed, optional `2pt` Clay left bar
/// when highlighted from the Network lens, single-line 30pt or two-line height.
struct BoundaryRow<Leading: View, Trailing: View>: View {
    var isLit: Bool = false
    var twoLine: Bool = false
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        HStack(spacing: 8) {
            leading
            Spacer(minLength: 6)
            trailing
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .padding(.vertical, twoLine ? 6 : 0)
        .frame(minHeight: 30)
        .frame(height: twoLine ? nil : 30)
        .background {
            shape.fill(isLit || hovering ? palette.e3 : .clear)
        }
        .overlay(alignment: .leading) {
            if isLit {
                Rectangle()
                    .fill(palette.clay)
                    .frame(width: 2)
                    .padding(.vertical, 5)
            }
        }
        .contentShape(shape)
        .padding(.horizontal, -8)
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
        .ravineAnimation(Motion.select, value: isLit)
    }
}

/// Compact 22×22pt inline `×` remove/close button matching `.hr .x` in the HTML workbench.
struct BoundaryRemoveButton: View {
    let title: String
    let action: @MainActor () -> Void

    @State private var hovering = false
    @State private var clicks = UUID()
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Button {
            if ClickSeries.takesEvent(by: clicks) { action() }
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(hovering && isEnabled ? palette.ink : palette.ink3)
                .frame(width: 22, height: 22)
                .background(shape.fill(hovering && isEnabled ? palette.e4 : .clear))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
        .help(title)
        .accessibilityLabel(title)
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
    }
}

private struct BoundaryModeSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let ghosts: BoundaryGhosts
    let held: Bool

    @Environment(\.fleetHost) private var fleetHost

    var body: some View {
        let key = ActionKey.networkMode(computer: computer.id)
        let change = store.actions[key]
        let history = store.projection?.history
        VStack(alignment: .leading, spacing: 8) {
            BoundarySectionTitle("Network mode")
            SegmentedGhostControl(
                options: [.closed, .limited, .open], active: computer.networkMode, pending: ghosts.pendingMode(on: computer.networkMode),
                title: \.rawValue, compact: false,
                pendingText: ghosts.modeIsUnknown ? "Outcome unknown" : DesignCopy.Progress.mode
            ) { mode in
                guard change == nil else { return }
                store.submit(.setNetworkMode(computer: computer.id, mode: mode), history: history)
            }
            .disabled(!store.connectionState.isLive || held)
            .help(ServiceCopy.on(fleetHost.host, computer.networkMode.summary(services: computer.services.count)))
            .accessibilityLabel("Network mode")
            ActionProblem(store.lastProblem(key))
        }
    }
}

/// Whether the limited computer holds a request to a host off its list for your answer rather
/// than refusing it at once. Shown only in limited mode: open reaches every host and closed none.
private struct BoundaryAskUnlistedSection: View {
    let store: RavineStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette

    var body: some View {
        let key = ActionKey.askUnlisted(computer: computer.id)
        let underWay = store.actions[key]
        let history = store.projection?.history
        VStack(alignment: .leading, spacing: 4) {
            BoundaryRow(twoLine: true) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(DesignCopy.Asks.toggle)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink)
                    Text(DesignCopy.Asks.toggleWhy)
                        .font(RavineFonts.font(size: 11.5))
                        .foregroundStyle(palette.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } trailing: {
                if let underWay {
                    BusySpinner(size: 11, color: palette.ink3)
                        .frame(width: 26, height: 16)
                        .help(underWay.kind.progressText)
                } else {
                    BoundarySwitch(
                        isOn: computer.askUnlisted, help: DesignCopy.Asks.toggleLimitedOnly, label: DesignCopy.Asks.toggle
                    ) {
                        store.submit(.setAskUnlisted(computer: computer.id, on: !computer.askUnlisted), history: history)
                    }
                    .disabled(!store.connectionState.isLive)
                    .accessibilityIdentifier("boundary.askUnlisted")
                }
            }
            ActionProblem(store.lastProblem(key))
        }
    }
}

/// The computer's one host list: each host allowed, by the list or by a rule, or read. Whether a
/// host is allowed counts only in limited mode, where a host that is read but not allowed says so
/// and is not reached. Reading is a switch of its own on every row, off unless the host is marked
/// read, in every mode. In open mode the field adds a host with reading on; otherwise it allows
/// the host.
private struct BoundaryHostsSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let ghosts: BoundaryGhosts
    let highlightedHost: String?

    @State private var newHost = ""
    /// The host this form sent, until the field is edited again.
    @State private var mine: Submission?
    /// The form filled from a preset: nothing is sent until the person adds it.
    @State private var draft: HostPresetDraft?
    /// The steps the preset's form sent, one after the other.
    @State private var draftSent: SequenceID?
    /// The sign-in host whose `Read traffic` switch was turned on, waiting for the warning to be
    /// confirmed before reading is sent (`google-sign-in-unread`).
    @State private var confirmingRead: String?
    @Environment(\.palette) private var palette

    var body: some View {
        let rules = store.projection?.rules ?? []
        let listed = BoundaryHostRow.rows(of: computer, rules: rules)
        let ruleRows = BoundaryRuleRow.rows(of: computer.id, rules: rules)
        let limited = computer.networkMode == .limited
        let closed = computer.networkMode == .closed
        let addsRead = computer.networkMode == .open
        let live = store.connectionState.isLive
        let history = store.projection?.history
        let sent = store.sent(mine)
        let pendingRows = ghosts.pendingHostRows(listed: Set(listed.map(\.host)))
        VStack(alignment: .leading, spacing: 6) {
            BoundarySectionTitle(title: DesignCopy.Hosts.title, count: listed.count) {
                if !listed.isEmpty {
                    // The column the switches sit in, above them.
                    Text(DesignCopy.Hosts.readColumn)
                        .font(RavineFonts.font(size: 10.5, weight: .medium))
                        .textCase(.uppercase)
                        .tracking(0.95)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .padding(.trailing, 26)
                        .accessibilityHidden(true)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                if listed.isEmpty && ruleRows.isEmpty && pendingRows.isEmpty {
                    Text(limited ? DesignCopy.Hosts.emptyLimited : DesignCopy.Hosts.empty)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .padding(.vertical, 2)
                }
                ForEach(listed) { row in
                    let host = row.host
                    let key = ActionKey.host(computer: computer.id, host: host)
                    let underWay = store.actions[key]
                    let bare = BoundarySeenHost.bare(host)
                    let lit = highlightedHost != nil && highlightedHost == bare
                    let isAllowed = row.isAllowed
                    let isRead = row.isRead
                    let revoke = row.revoke(computer: computer.id)
                    BoundaryRow(isLit: lit) {
                        Text(host)
                            .font(RavineFonts.monoFont(size: 12))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    } trailing: {
                        HStack(spacing: 8) {
                            if row.isDenied {
                                // Before the list and the switch: neither lets a request through.
                                Text(DesignCopy.Hosts.alwaysDenied)
                                    .font(RavineFonts.monoFont(size: 11, weight: .medium))
                                    .foregroundStyle(palette.carmine)
                                    .lineLimit(1)
                            } else if limited && !isAllowed {
                                Text(DesignCopy.Hosts.notAllowed)
                                    .font(RavineFonts.monoFont(size: 11))
                                    .foregroundStyle(palette.amberText)
                                    .lineLimit(1)
                                if underWay?.kind == .allowHost {
                                    BusySpinner(size: 11, color: palette.ink3)
                                        .frame(width: 22, height: 22)
                                } else {
                                    ActionButton(title: DesignCopy.Hosts.allow, role: .secondary, size: .compact) {
                                        store.submit(.allowHost(computer: computer.id, host: host), history: history)
                                    }
                                    .disabled(!live || underWay != nil)
                                }
                            }
                            if let underWay, underWay.kind == .readHost || underWay.kind == .unreadHost {
                                BusySpinner(size: 11, color: palette.ink3)
                                    .frame(width: 26, height: 16)
                                    .help(underWay.kind.progressText)
                            } else {
                                ReadTrafficSwitch(isOn: isRead || confirmingRead == host, host: host, closed: closed) {
                                    if isRead {
                                        store.submit(.unreadHost(computer: computer.id, host: host), history: history)
                                    } else if confirmingRead == host {
                                        confirmingRead = nil
                                    } else if SubscriptionSignIn.warnsBeforeReading(host, read: true) {
                                        // A subscription's sign-in: warned of, and read only once confirmed.
                                        confirmingRead = host
                                    } else {
                                        store.submit(.readHost(computer: computer.id, host: host), history: history)
                                    }
                                }
                                .disabled(!live || underWay != nil || closed)
                            }
                            if ghosts.revoking.contains(host) || ghosts.revokedByRule.contains(host) {
                                // The row stays for what else lists it.
                                BusySpinner(size: 11, color: palette.ink3)
                                    .frame(width: 22, height: 22)
                                    .help(DesignCopy.Progress.revoke)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel(DesignCopy.Progress.revoke)
                            } else if revoke.isEmpty {
                                Color.clear.frame(width: 22, height: 22)
                            } else if store.isUnderWay(anyOf: revoke) {
                                BusySpinner(size: 11, color: palette.ink3)
                                    .frame(width: 22, height: 22)
                            } else {
                                BoundaryRemoveButton(
                                    title: row.isDenied
                                        ? CopyTemplate.fill(DesignCopy.Hosts.removeDeny, ["what": host]) : "Revoke \(host)"
                                ) {
                                    store.submitInOrder(revoke, history: history)
                                }
                                .disabled(!live || underWay != nil)
                            }
                        }
                    }
                    .id("host:\(bare)")
                    if confirmingRead == host, !isRead {
                        SignInReadWarning(
                            cancelTitle: DesignCopy.Presets.keepUnread, onCancel: { confirmingRead = nil },
                            onConfirm: {
                                confirmingRead = nil
                                store.submit(.readHost(computer: computer.id, host: host), history: history)
                            })
                            .disabled(!live)
                            .padding(.top, 4)
                    }
                    ActionProblem(store.lastProblem(key) ?? store.lastProblem(of: revoke), top: 4)
                }
                ForEach(ruleRows) { row in
                    ruleRow(row, live: live, history: history)
                }
                ForEach(pendingRows, id: \.self) { row in
                    GhostPendingRow(progress: row.progress, subject: row.host)
                        .padding(.top, 2)
                }
            }
            HStack(spacing: 6) {
                PresetChooser(
                    options: ExtensionPresets.hostOptions(store.extensionList.value).map {
                        .init(
                            value: $0.id, title: $0.name,
                            detail: $0.origin == .imported
                                ? DesignCopy.Presets.imported : "\($0.hosts.count) \($0.hosts.count == 1 ? "host" : "hosts")")
                    },
                    loading: store.extensionList.value == nil && store.extensionList.isLoading,
                    selection: draft?.presetId
                ) { id in
                    guard let option = ExtensionPresets.hostOptions(store.extensionList.value).first(where: { $0.id == id }) else { return }
                    draft = HostPresetDraft(option: option, computer: computer)
                }
                .disabled(!live)
                RavineTextField(placeholder: "host.example.com", text: $newHost, compact: false, monospaced: true, blurOnEscape: true) {
                    add(history: history, read: addsRead)
                }
                ActionButton(
                    title: addsRead ? DesignCopy.Hosts.readHost : DesignCopy.Hosts.allowHost, role: .secondary,
                    size: .regular, isBusy: busy
                ) {
                    add(history: history, read: addsRead)
                }
                .disabled(trimmed.isEmpty || !live || addWarns)
            }
            // A subscription's sign-in typed where adding reads it: warned of before anything is
            // sent, with the choice to add it unread or read it anyway.
            if addWarns {
                SignInReadWarning(
                    cancelTitle: DesignCopy.Presets.addUnread, onCancel: { add(history: history, read: false, confirmed: true) },
                    onConfirm: { add(history: history, read: true, confirmed: true) })
                    .disabled(!live || busy)
            }
            ActionProblem(sent?.text)
            if let draft {
                HostPresetDraftView(
                    draft: Binding(get: { draft }, set: { self.draft = $0 }), computer: computer, live: live,
                    onClear: { self.draft = nil },
                    onAdd: {
                        let steps = draft.steps(computer: computer)
                        guard !steps.isEmpty else { return }
                        draftSent = store.submitInOrder(steps, history: history)
                        self.draft = nil
                    })
            }
            ActionProblem(draftProblem)
        }
        // The preset's form, and a warning waiting, belong to the computer they were for.
        .onChange(of: computer.id) { draft = nil; draftSent = nil; confirmingRead = nil }
        // The field is cleared once the host is on the list, and only if it still holds that
        // host; on a refusal it keeps the text.
        .onChange(of: sent?.isDone == true) { _, done in
            guard done, case .started(let id)? = mine, case .ended(let ended)? = store.actions[id],
                  case .host(_, let host) = ended.key
            else { return }
            if trimmed == host { newHost = "" }
            mine = nil
        }
        .onChange(of: newHost) { mine = nil }
    }

    /// A rule as the rules of a service are shown: what it does, to what, and an x.
    @ViewBuilder
    private func ruleRow(_ row: BoundaryRuleRow, live: Bool, history: String?) -> some View {
        let key = ActionKey.serviceRule(computer: computer.id, id: row.rule.id)
        let whole = [row.rule.host, row.what].filter { !$0.isEmpty }.joined(separator: " ")
        BoundaryRow {
            HStack(spacing: 6) {
                RuleActionTag(action: row.rule.action)
                Text(row.rule.host)
                    .foregroundStyle(palette.ink)
                    .truncationMode(.middle)
                Text(row.what)
                    .foregroundStyle(palette.ink3)
                    .truncationMode(.tail)
            }
            .font(RavineFonts.monoFont(size: 12))
            .lineLimit(1)
            .help(whole)
            .accessibilityElement(children: .combine)
        } trailing: {
            if store.actions[key] != nil {
                BusySpinner(size: 11, color: palette.ink3)
                    .frame(width: 22, height: 22)
            } else {
                BoundaryRemoveButton(title: "\(DesignCopy.Hosts.serviceRemoveRule) \(row.rule.action.rawValue) \(whole)") {
                    store.submit(.removeServiceRule(computer: computer.id, id: row.rule.id), history: history)
                }
                .disabled(!live)
            }
        }
        ActionProblem(store.lastProblem(key), top: 4)
    }

    private var trimmed: String { newHost.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The host typed carries a subscription's sign-in and adding it would read it.
    private var addWarns: Bool {
        SubscriptionSignIn.warnsBeforeReading(trimmed, read: computer.networkMode == .open)
    }

    /// Why the steps the preset's form sent stopped, if they did.
    private var draftProblem: String? {
        draftSent.flatMap { store.text(of: store.sequences[$0]) }
    }

    /// Busy while this form's host is being added, or the host typed is being changed.
    private var busy: Bool {
        store.sent(mine)?.isBusy == true || store.actions[.host(computer: computer.id, host: trimmed)] != nil
    }

    /// Adds the host typed. Reading a subscription's sign-in waits for the warning's choice.
    private func add(history: String?, read: Bool, confirmed: Bool = false) {
        guard !busy, !trimmed.isEmpty else { return }
        if !confirmed, SubscriptionSignIn.warnsBeforeReading(trimmed, read: read) { return }
        let action: UserAction = read
            ? .readHost(computer: computer.id, host: trimmed)
            : .allowHost(computer: computer.id, host: trimmed)
        mine.record(store.submit(action, history: history))
    }
}

private struct BoundarySeenSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let highlightedHost: String?

    @State private var cache = BoundarySeenCache()
    @Environment(\.palette) private var palette

    private static let freshWindowNs: Int64 = 10 * 60 * 1_000_000_000

    var body: some View {
        let lists = store.hostsByComputer[computer.id]
        let feed = store.feed(computer.id)
        // A host with a row of its own in the host list is not "not on the list".
        let (seen, leftOut) = cache.entries(
            computerId: computer.id, logVersion: feed.logVersion,
            lists: lists?.value, lines: feed.log.lines,
            listed: BoundaryHostRow.rows(of: computer, rules: store.projection?.rules ?? []).map(\.host))
        let history = store.projection?.history
        let nowNs = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
        let referenceNs: Int64 = if let latest = feed.log.lines.last?.timeNs {
            abs(nowNs - latest) < 3_600_000_000_000 ? max(nowNs, latest) : latest
        } else {
            nowNs
        }
        VStack(alignment: .leading, spacing: 6) {
            BoundarySectionTitle(title: "Seen, not on the list") {
                if lists?.isLoading == true {
                    BusySpinner(size: 10, color: palette.ink3)
                }
            }
            // A read that failed is said, even over the lists an older read left: those may no
            // longer stand.
            if let error = lists?.error {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: store.readText(error), tone: .alert)
                ActionButton(title: "Try again", role: .secondary, size: .compact) {
                    Task { await store.loadHosts(computer: computer.id) }
                }
                .disabled(!store.connectionState.isLive || lists?.isLoading == true)
            }
            if let reason = lists?.unsupportedReason {
                WorkspaceNotice(symbol: "info.circle", text: reason)
            } else if lists?.value == nil, lists?.error == nil, seen.isEmpty {
                if store.connectionState.isLive {
                    WorkspaceLoadingLine(text: "Reading the hosts")
                } else {
                    Text("None read")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                }
            } else if seen.isEmpty {
                Text("None")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(seen) { entry in
                    let key = ActionKey.host(computer: computer.id, host: entry.host)
                    let lit = highlightedHost != nil && highlightedHost == entry.host
                    let fresh: Bool = if let first = entry.firstSeenNs {
                        referenceNs >= first && (referenceNs - first) < Self.freshWindowNs
                    } else {
                        false
                    }
                    BoundaryRow(isLit: lit, twoLine: true) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.host)
                                .font(RavineFonts.monoFont(size: 12))
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            HStack(spacing: 0) {
                                Text(entry.summary)
                                    .font(RavineFonts.monoFont(size: 11, weight: entry.isRefused ? .medium : .regular))
                                    .foregroundStyle(entry.isRefused ? palette.carmine : palette.ink3)
                                if fresh, let first = entry.firstSeenNs {
                                    Text(verbatim: " · ")
                                        .font(RavineFonts.monoFont(size: 11))
                                        .foregroundStyle(palette.ink3)
                                    Text(verbatim: "first seen \(WorkbenchFormat.clock(ns: first))")
                                        .font(RavineFonts.monoFont(size: 11))
                                        .foregroundStyle(palette.amber)
                                }
                            }
                            .lineLimit(1)
                        }
                    } trailing: {
                        HStack(spacing: 8) {
                            if fresh, let first = entry.firstSeenNs {
                                Circle()
                                    .fill(palette.amber)
                                    .frame(width: 6, height: 6)
                                    .help("First seen \(WorkbenchFormat.clock(ns: first))")
                                    .accessibilityHidden(true)
                            }
                            if store.actions[key] != nil {
                                BusySpinner(size: 11, color: palette.ink3)
                                    .frame(width: 22, height: 22)
                            } else {
                                ActionButton(title: "Allow", role: .secondary, size: .compact) {
                                    store.submit(.allowHost(computer: computer.id, host: entry.host), history: history)
                                }
                                .disabled(!store.connectionState.isLive)
                            }
                        }
                    }
                    .id("host:\(entry.host)")
                    ActionProblem(store.lastProblem(key), top: 4)
                }
            }
            if let leftOut {
                Text(verbatim: leftOut)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

@MainActor
private final class BoundarySeenCache {
    private struct Key: Equatable {
        let computerId: UInt64
        let logVersion: UInt64
        let lists: HostLists?
        let listed: [String]
    }

    private var cachedKey: Key?
    private var cachedEntries: (hosts: [BoundarySeenHost], leftOut: String?) = ([], nil)

    func entries(
        computerId: UInt64, logVersion: UInt64, lists: HostLists?, lines: [RecordLine],
        listed: [String]
    ) -> (hosts: [BoundarySeenHost], leftOut: String?) {
        let key = Key(computerId: computerId, logVersion: logVersion, lists: lists, listed: listed)
        if cachedKey == key { return cachedEntries }
        let next = (
            BoundarySeenHost.build(lists: lists, lines: lines, allowed: listed),
            BoundarySeenHost.leftOut(lists: lists, lines: lines))
        cachedKey = key
        cachedEntries = next
        return next
    }
}

private struct BoundarySecretsSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let ghosts: BoundaryGhosts
    let onAllSecrets: @MainActor () -> Void

    @State private var picked = HistoryPick<UInt64>()
    @State private var envVar = ""
    /// What the person ticked of what attaching needs. Both start unticked.
    @State private var allowTicked = false
    @State private var readTicked = false
    /// The steps this form sent, until the form is edited again.
    @State private var mine: SequenceID?
    @Environment(\.palette) private var palette

    var body: some View {
        let secrets = store.projection?.secrets ?? []
        let attachments = (store.projection?.attachments ?? []).filter { $0.computer == computer.id }
        let attachedIds = Set(attachments.map(\.secret))
        let pendingIds = Set(ghosts.attaching.map(\.secretId))
        let detaching = ghosts.pendingDetaches(attached: attachedIds)
        let detachedElsewhere = ghosts.elsewhere.contains(.detachSecret)
        let free = secrets.filter { !attachedIds.contains($0.id) && !pendingIds.contains($0.id) }.sorted { $0.name < $1.name }
        let history = store.projection?.history
        let chosen = pick(in: free, history: history)
        let sent = mine.flatMap { store.sequences[$0] }
        let needs = chosen.flatMap { id in secrets.first { $0.id == id } }.map { AttachNeeds(secret: $0, computer: computer, rules: store.projection?.rules ?? []) }
        let name: (UInt64) -> String = { id in secrets.first { $0.id == id }?.name ?? "#\(id)" }
        VStack(alignment: .leading, spacing: 6) {
            BoundarySectionTitle(title: "Secrets attached", count: attachments.count) {
                Button(action: onAllSecrets) {
                    HStack(spacing: 4) {
                        Text("All secrets")
                        KeyCap(text: DesignCopy.Shortcut.secrets)
                    }
                }
                .buttonStyle(ActionButtonStyle(role: .ghost, compact: true))
                .focusEffectDisabled()
            }
            VStack(alignment: .leading, spacing: 0) {
                if attachments.isEmpty && ghosts.attaching.isEmpty && detaching.isEmpty && !detachedElsewhere {
                    Text("None")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .padding(.vertical, 2)
                }
                ForEach(attachments, id: \.secret) { attachment in
                    let key = ActionKey.attachment(secret: attachment.secret, computer: computer.id)
                    BoundaryRow {
                        HStack(spacing: 5) {
                            Text(name(attachment.secret))
                                .font(RavineFonts.monoFont(size: 12))
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(verbatim: "→")
                                .font(RavineFonts.monoFont(size: 11.5))
                                .foregroundStyle(palette.ink3)
                            Text(attachment.envVar)
                                .font(RavineFonts.monoFont(size: 12))
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    } trailing: {
                        ActionButton(title: "Detach", role: .ghost, size: .compact, isBusy: store.actions[key] != nil) {
                            store.submit(.detachSecret(secret: attachment.secret, computer: computer.id), history: history)
                        }
                        .disabled(!store.connectionState.isLive)
                    }
                    ActionProblem(store.lastProblem(key), top: 4)
                }
                ForEach(ghosts.attaching.filter { !attachedIds.contains($0.secretId) }, id: \.secretId) { attach in
                    GhostPendingRow(progress: DesignCopy.Progress.attach, subject: "\(name(attach.secretId)) → \(attach.envVar)")
                        .padding(.top, 2)
                }
                // The engine takes it off the list at the call, before it is taken from the computer.
                ForEach(detaching, id: \.self) { secret in
                    GhostPendingRow(progress: DesignCopy.Progress.detach, subject: name(secret))
                        .padding(.top, 2)
                }
                if detachedElsewhere {
                    GhostPendingRow(progress: DesignCopy.Progress.detach)
                        .padding(.top, 2)
                }
                // The steps before the attach: what is under way of them, in the place the
                // secret will take.
                if let step = sent?.current, step.kind != .attachSecret {
                    GhostPendingRow(progress: step.kind.progressText, subject: step.key.subject ?? "")
                        .padding(.top, 2)
                }
            }
            if !free.isEmpty {
                HStack(spacing: 6) {
                    MachinedMenuPicker(
                        selection: Binding(
                            get: { picked.value(in: history) },
                            set: { picked.set($0, in: history) }
                        ),
                        items: free.map { .init(value: $0.id, title: $0.name, detail: $0.hosts.first) },
                        placeholder: "Secret", compact: false, maxWidth: 112, accessibilityTitle: "Secret")
                    RavineTextField(placeholder: "ENV_VAR", text: $envVar, compact: false, monospaced: true, blurOnEscape: true) {
                        attach(free: free, history: history)
                    }
                    ActionButton(title: "Attach", role: .secondary, size: .regular, isBusy: sent?.isBusy == true) {
                        attach(free: free, history: history)
                    }
                    .disabled(chosen == nil || trimmed.isEmpty || !store.connectionState.isLive)
                }
                if let needs {
                    AttachNeedsBlock(needs: needs, allow: $allowTicked, read: $readTicked)
                }
            }
            ActionProblem(store.text(of: sent))
        }
        // The form is cleared once the secret is attached; on a refusal it keeps what it holds.
        .onChange(of: sent?.isDone == true) { _, done in
            guard done else { return }
            clear(history: history)
        }
        .onChange(of: history) { clear(history: history) }
        .onChange(of: picked.value(in: history)) {
            mine = nil
            allowTicked = false
            readTicked = false
        }
        .onChange(of: envVar) { mine = nil }
    }

    private func clear(history: String?) {
        picked.set(nil, in: history)
        envVar = ""
        allowTicked = false
        readTicked = false
        mine = nil
    }

    private var trimmed: String { envVar.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The secret picked, while it can still be attached here.
    private func pick(in free: [SecretRow], history: String?) -> UInt64? {
        picked.value(in: history).flatMap { id in free.contains { $0.id == id } ? id : nil }
    }

    /// Sends what was ticked, then the attach, one at a time (`RavineStore.submitAttach`): an
    /// attach the engine would refuse sends nothing and says why.
    private func attach(free: [SecretRow], history: String?) {
        guard mine.flatMap({ store.sequences[$0] })?.isBusy != true, let secret = pick(in: free, history: history),
              !trimmed.isEmpty
        else { return }
        mine = store.submitAttach(
            secret: secret, computer: computer.id, envVar: trimmed, allow: allowTicked, read: readTicked, history: history)
    }
}

// MARK: - Presets

/// The `Presets` picker beside a form: the extensions whose presets fill it. Picking one fills
/// the form; nothing is sent.
struct PresetChooser: View {
    let options: [MachinedMenuPicker<String>.Item]
    /// The engine's list is being read and none was read before.
    var loading = false
    let selection: String?
    let onPick: @MainActor (String) -> Void

    var body: some View {
        MachinedMenuPicker(
            selection: Binding(get: { selection }, set: { value in if let value { onPick(value) } }),
            items: options, placeholder: loading ? DesignCopy.Presets.loading : DesignCopy.Presets.pick, compact: false,
            maxWidth: 112, accessibilityTitle: DesignCopy.Presets.pick
        )
        .disabled(options.isEmpty)
        .help(options.isEmpty && !loading ? DesignCopy.Presets.none : DesignCopy.Presets.pickWhy)
    }
}

/// The Add Host form filled from a preset: one row per host, with its `Read traffic` switch and a
/// button to leave it out, a warning when a subscription's sign-in would be read, and the button
/// that sends it.
private struct HostPresetDraftView: View {
    @Binding var draft: HostPresetDraft
    let computer: ComputerRow
    let live: Bool
    let onClear: @MainActor () -> Void
    let onAdd: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        let closed = computer.networkMode == .closed
        let steps = draft.steps(computer: computer)
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(draft.rows) { row in
                    BoundaryRow {
                        Text(row.host)
                            .font(RavineFonts.monoFont(size: 12))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } trailing: {
                        HStack(spacing: 8) {
                            if HostPresetDraft.allowed(row.host, on: computer) {
                                Text(DesignCopy.Presets.listed)
                                    .font(RavineFonts.monoFont(size: 11))
                                    .foregroundStyle(palette.ink3)
                                    .lineLimit(1)
                            }
                            ReadTrafficSwitch(isOn: row.read, host: row.host, closed: closed) {
                                draft.setRead(row.host, !row.read)
                            }
                            .disabled(closed)
                            BoundaryRemoveButton(title: "Leave out \(row.host)") {
                                draft.remove(row.host)
                                if draft.rows.isEmpty { onClear() }
                            }
                        }
                    }
                }
            }
            if draft.warns {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: DesignCopy.Presets.signInWarning, tone: .attention)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                ActionButton(title: DesignCopy.Presets.clear, role: .secondary, size: .regular, action: onClear)
                ActionButton(title: DesignCopy.Presets.addHosts, role: .primary, size: .regular, action: onAdd)
                    .disabled(steps.isEmpty || !live)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous).fill(palette.e1)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous).strokeBorder(palette.line, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(DesignCopy.Presets.pick): \(draft.presetName)")
    }
}

/// The warning before reading a subscription's sign-in (`google-sign-in-unread`), with the way out
/// and the way to read it anyway. Nothing is sent until one is pressed.
private struct SignInReadWarning: View {
    let cancelTitle: String
    let onCancel: @MainActor () -> Void
    let onConfirm: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            WorkspaceNotice(symbol: "exclamationmark.triangle", text: DesignCopy.Presets.signInWarning, tone: .attention)
            HStack(spacing: 6) {
                ActionButton(title: cancelTitle, role: .secondary, size: .compact, action: onCancel)
                ActionButton(title: DesignCopy.Presets.readAnyway, role: .secondary, size: .compact, action: onConfirm)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Extensions

/// The extensions installed on the computer, each with whether its rules are on, and the way to
/// every extension the engine holds.
private struct BoundaryExtensionsSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let openAll: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        let rows = ExtensionCatalog.rows(list: store.extensionList.value, projection: store.projection, computer: computer.id)
            .filter { $0.status == .installed || $0.status == .disabled }
        // Before the list is read, the rows of the state shown stand in, by id.
        let installed = store.projection?.extensions(of: computer.id) ?? []
        let shown: [(id: String, name: String, origin: ExtensionOrigin?, enabled: Bool)] = store.extensionList.value == nil
            ? installed.map { ($0.id, $0.id, nil, $0.enabled) }
            : rows.map { ($0.id, $0.name, $0.origin, $0.status == .installed) }
        VStack(alignment: .leading, spacing: 6) {
            BoundarySectionTitle(title: DesignCopy.Extensions.title, count: shown.count) {
                Button(action: openAll) {
                    Text(DesignCopy.Extensions.openAll)
                        .font(.ravine(.small, weight: .medium))
                        .foregroundStyle(palette.ink2)
                }
                .buttonStyle(.plain)
                .help(DesignCopy.Extensions.openWhy)
                .accessibilityIdentifier(RavineAccessibilityID.boundaryExtensionsOpen)
            }
            VStack(alignment: .leading, spacing: 0) {
                if shown.isEmpty {
                    Text(DesignCopy.Hosts.empty)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .padding(.vertical, 2)
                }
                ForEach(shown, id: \.id) { row in
                    BoundaryRow {
                        Text(row.name)
                            .font(RavineFonts.monoFont(size: 12))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                    } trailing: {
                        HStack(spacing: 8) {
                            if let origin = row.origin, origin != .shipped {
                                ExtensionOriginMark(origin: origin)
                            }
                            Text(row.enabled ? DesignCopy.Extensions.installed : DesignCopy.Extensions.disabled)
                                .font(RavineFonts.monoFont(size: 11))
                                .foregroundStyle(row.enabled ? palette.ink3 : palette.amberText)
                                .lineLimit(1)
                        }
                    }
                    // A preset that names a port of your Mac: its line, and the grant as a step of its own.
                    let presets = store.extensionList.value?.servicePresets(of: row.id) ?? []
                    if !presets.isEmpty {
                        ServicePresetLines(store: store, computer: computer, presets: presets, enabled: row.enabled)
                            .padding(.leading, 0)
                            .padding(.bottom, 6)
                    }
                }
            }
        }
    }
}

/// Where an extension comes from, as a small outlined mark: shipped, imported or missing.
struct ExtensionOriginMark: View {
    let origin: ExtensionOrigin

    @Environment(\.palette) private var palette

    var body: some View {
        let missing = origin == .missing
        let color = missing ? palette.amberText : palette.ink3
        Text(Self.word(origin))
            .font(RavineFonts.monoFont(size: 9.5, weight: .medium))
            .textCase(.uppercase)
            .tracking(0.6)
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                    .strokeBorder(missing ? color : palette.line2, lineWidth: 1)
            }
            .fixedSize()
            .help(missing ? DesignCopy.Extensions.missingWhy : Self.word(origin))
    }

    static func word(_ origin: ExtensionOrigin) -> String {
        switch origin {
        case .shipped: DesignCopy.Extensions.shipped
        case .imported: DesignCopy.Extensions.importedOrigin
        case .missing: DesignCopy.Extensions.missing
        }
    }
}
