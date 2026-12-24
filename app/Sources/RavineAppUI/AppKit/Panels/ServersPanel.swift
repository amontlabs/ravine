import AppKit
import Observation
import RavineAppCore
import RavineClient

/// One page of the Servers panel: what it says, scrolled when it is long, over the bar of what it does.
final class ServersPage: Pane {
    let body = Stack.column(spacing: 8)
    let foot = PanelFoot()

    /// `top` stays in view over what scrolls.
    init(top: NSView? = nil, x: CGFloat = 14, y: CGFloat = 12) {
        super.init()
        let box = Pane()
        box.pin(body, x: x, y: y)
        let parts: [NSView?] = [top, top == nil ? nil : OpticalDivider(), PanelScroll(box, minHeight: 132), foot]
        pin(Stack.column(parts.compactMap { $0 }, spacing: 0))
    }
}

/// The Servers panel (File, Servers…): the list of servers, one server's state and upkeep, the steps
/// that add one, and what this Mac offers (SSH and the `ravine` command).
final class ServersPanel: PanelPane {
    private typealias Copy = DesignCopy.Onboarding
    private typealias ID = RavineAccessibilityID
    static let width: CGFloat = 500

    /// How the window shows it.
    static func panel(_ model: ShellModel) -> OverlayPanel {
        OverlayPanel(view: ServersPanel(model), title: Copy.hostsTitle, id: ID.panelHosts, width: width, top: 52, dims: false)
    }

    /// What the person opened or asked on the page of one server.
    @MainActor @Observable final class Asks {
        var growOpen = false
        var growSize = ""
        /// The server whose removal waits for an answer.
        var remove: String?
        var removeError: String?
        var isUninstalling = false
        /// The servers whose update was asked for here and has not ended.
        var updating: Set<String> = []
    }

    let asks = Asks()
    let add: AppKitAddServerView
    let thisMac: AppKitThisMacView
    let growSize = OpticalField("200", id: ID.panelHostsGrowSize, label: "New size in GiB", face: .mono, compact: true)
    private let header = PanelHead(Copy.hostsTitle, closeID: ID.panelHostsClose, back: (Copy.back, ID.panelHostsBack))
    private let pages = Stack.column(spacing: 0)
    private let list = ServersPage(x: 5, y: 5), server = ServersPage()
    private let growRow: NSView

    init(_ model: ShellModel) {
        add = AppKitAddServerView(model)
        thisMac = AppKitThisMacView(model)
        growSize.fix(width: 88)
        growRow = Stack.row([OpticalLabel("New size in GiB", .ink2, size: Plex.Size.small), growSize, panelGap()])
        super.init(model)
        pin(Stack.column([header, OpticalDivider(), pages], spacing: 0))
        header.back?.onPress = { [weak self] in self?.model.shell.serversRoute = .list }
        header.close.onPress = { [weak self] in self?.model.shell.close(.hosts) }
        growSize.onChange = { [weak self] in self?.asks.growSize = $0 }
    }

    /// The page shown: the list in place of a server that is no longer on it.
    var route: ServersPanelRoute {
        let asked = model.shell.serversRoute
        if case .server(let name) = asked, !model.fleet.remoteHosts.contains(where: { $0.name == name }) { return .list }
        return asked
    }

    override func update() {
        let route = route
        header.showsBack = route != .list
        header.back?.isEnabled = !asks.isUninstalling
        header.close.isEnabled = !asks.isUninstalling
        switch route {
        case .list:
            header.title.text = Copy.hostsTitle
            showList()
            pages.show([.kept("list", list)])
        case .server(let name):
            header.title.text = name
            if let host = model.fleet.remoteHosts.first(where: { $0.name == name }) { show(host) }
            pages.show([.kept("server", server)])
        case .add:
            header.title.text = Copy.addHost
            pages.show([.kept("add", add)])
        case .thisMac:
            header.title.text = Copy.thisMac
            pages.show([.kept("thisMac", thisMac)])
        }
    }

    override func mounted(_ isMounted: Bool) {
        let shell = model.shell
        guard isMounted else { return shell.clearInlineOverlayEscape(for: .panel(.hosts)) }
        shell.registerInlineOverlayEscape(for: .panel(.hosts)) { [weak self] in self?.escape() ?? false }
    }

    /// Escape answers a question first, then goes back to the list: whether it did either.
    func escape() -> Bool {
        if asks.isUninstalling { return true }
        if asks.remove != nil {
            asks.remove = nil
            return true
        }
        guard route != .list else { return false }
        model.shell.serversRoute = .list
        return true
    }

    override func follow() -> [Task<Void, Never>] {
        [followShell { [model] in model.shell.serversRoute } _: { [weak self] _, route in
            guard let self else { return }
            let fleet = self.model.fleet
            (self.asks.growOpen, self.asks.growSize, self.asks.remove, self.asks.removeError) = (false, "", nil, nil)
            self.growSize.text = ""
            if route != .list { self.model.shell.serversFeedback = nil }
            // A server added before is done with: the steps start again for the next one.
            if route == .add, case .live = fleet.addServerStage { fleet.resetAddServer() }
        }]
    }

    // MARK: The list

    /// The file the app and `ravine` keep the servers in.
    private static let listPath = (HostRegistry(dataDirectory: RavinePaths.defaultDataDirectory()).fileURL.path as NSString)
        .abbreviatingWithTildeInPath

    private func showList() {
        let fleet = model.fleet, shell = model.shell, hasNone = fleet.remoteHosts.isEmpty
        var rows = [PanelBlock("this-mac") {
            ServerRow(id: ID.panelHostsThisMac, mark: .lit, said: "Connected", name: Copy.thisMac) { shell.serversRoute = .thisMac }
        }]
        for host in fleet.remoteHosts {
            let reach = fleet.reachability(of: host.id), badge = fleet.badge(of: host.id)
            let paint: Paint = badge != reach.badge() ? .amberText : Self.paint(reach)
            let update = Self.updateTitle(fleet, host.id), isBusy = asks.updating.contains(host.name)
            let id = "server.\(host.name).\(host.sshTarget).\(badge).\(paint).\(reach.connectionMark).\(update ?? "").\(isBusy)"
            rows.append(PanelBlock(id) { [weak self] in
                let row = ServerRow(
                    id: nil, mark: Self.mark(reach), said: badge, name: host.name, target: host.sshTarget, badge: (badge, paint)
                ) { shell.serversRoute = .server(host.name) }
                guard let self, let update else { return row }
                return Stack.row([row, self.updateButton(update, host.name, isBusy: isBusy)], spacing: 6)
            })
        }
        var blocks = [PanelBlock.group("rows", rows, spacing: 1, x: 0, y: 0)]
        if let problem = ServersListView.problem(fleet.registryError, path: Self.listPath) {
            blocks.append(.group("problem", [.note(.amber, problem.text, detail: problem.fix)], x: 5, y: 0))
        }
        if let feedback = shell.serversFeedback {
            blocks.append(PanelBlock("feedback.\(feedback)") {
                let note = NoteBox(.ok, feedback)
                let dismiss = OpticalButton(symbol: "xmark", style: .subtle, compact: true, tip: "Dismiss") { shell.serversFeedback = nil }
                let box = Pane()
                box.pin(Stack.row([note, dismiss]), x: 5)
                return box
            })
        }
        if ServersListView.saysNoServer(fleet) {
            blocks.append(PanelBlock("empty") {
                let label = OpticalLabel(Copy.hostsEmpty, .ink3, lines: 0)
                label.alignment = .center
                let box = Pane()
                box.pin(label, x: 9, y: 28)
                return box
            })
        }
        list.body.show(blocks)
        list.foot.row.show([PanelBlock("add.\(hasNone)") {
            OpticalButton(Copy.addHost, symbol: "plus", style: hasNone ? .primary : .raised, compact: true, id: ID.panelHostsAddServer) {
                if case .live = fleet.addServerStage { fleet.resetAddServer() }
                shell.serversRoute = .add
            }
        }, .gap])
    }

    static func mark(_ reach: HostReachability) -> StatusDot.Mark {
        switch reach.connectionMark {
        case .connected: .lit
        case .connecting: .turning
        case .disconnected: .slashed
        }
    }

    static func paint(_ reach: HostReachability) -> Paint {
        switch reach {
        case .live, .connecting: .ink3
        case .updating, .updateMacApp, .noSharedProtocol, .otherEngine: .amberText
        case .offline, .updateFailed: .carmine
        }
    }

    /// `Finish` or `Try again` while this Mac can try an update of the server; nil when there is none
    /// to try, or none that this Mac can make.
    static func updateTitle(_ fleet: FleetStore, _ host: HostID) -> String? {
        let reach = fleet.reachability(of: host)
        if case .updating = reach { return nil }
        if !reach.isLive, fleet.cutUpdates.contains(host) { return "Finish" }
        if case .updateFailed(_, _, let needs, _) = reach { return needs.map { $0.command != nil } ?? true ? "Try again" : nil }
        return fleet.failedUpdates[host]?.canTryAgain == true ? "Try again" : nil
    }

    /// It is busy from the press until the end is known: the server is asked for its version first.
    private func updateButton(_ title: String, _ name: String, isBusy: Bool) -> OpticalButton {
        let button = OpticalButton(title, compact: true, label: "\(title): update Ravine on \(name)") { [weak self] in
            self?.asks.updating.insert(name)
            Task { [weak self] in
                await self?.model.fleet.updateServer(name)
                self?.asks.updating.remove(name)
            }
        }
        button.isBusy = isBusy
        return button
    }

    // MARK: One server

    private func show(_ host: HostEntry) {
        let fleet = model.fleet, asks = asks, name = host.name, reach = fleet.reachability(of: host.id)
        let isLinux = fleet.platform(of: host.id) != .mac, isAsking = asks.remove == name
        func fill(_ template: String, _ values: [String: String]) -> String { CopyTemplate.fill(template, values) }
        func pair(_ key: String, _ value: String, _ paint: Paint = .ink, face: OpticalLabel.Face = .sans, mark: StatusDot.Mark? = nil) -> PanelBlock {
            PanelBlock("pair.\(key).\(value).\(paint).\(mark.map { "\($0)" } ?? "")") {
                let title = OpticalLabel(key, .ink3, size: Plex.Size.small)
                title.fix(width: 72)
                let said = OpticalLabel(value, paint, face: face, size: face == .mono ? Plex.Size.caption : Plex.Size.small, lines: 0)
                said.isSelectable = face == .mono
                said.setContentHuggingPriority(.init(200), for: .horizontal)
                let parts: [NSView?] = [title, mark.map { StatusDot($0, label: value) }, said]
                let row = Stack.row(parts.compactMap { $0 }, spacing: 10)
                row.alignment = mark == nil ? .firstBaseline : .centerY
                return row
            }
        }

        var blocks = [pair("Status", reach.badge(), mark: Self.mark(reach)), pair(Copy.rowAddress, host.sshTarget, face: .mono)]
        if let system = OnboardingCopy.systemDisplay(os: host.os, arch: host.arch) { blocks.append(pair(Copy.rowSystem, system)) }
        if let version = OnboardingCopy.versionDisplay(for: host, fleet: fleet) {
            blocks.append(pair(Copy.rowRavine, version.text, version.isAmber ? .amberText : .ink, face: .mono))
        }
        blocks.append(pair(Copy.rowSecrets, fill(isLinux ? Copy.secretsRoot : Copy.secretsKeychain, ["host": name])))
        blocks.append(pair(Copy.rowAccess, fill(Copy.accessNote, ["target": host.sshTarget])))
        if case .offline = reach { blocks.append(.text(fill(Copy.outsideRavineHint, ["target": host.sshTarget]))) }

        func failed(_ from: String?, _ to: String, _ needs: ServerNeed?, _ why: ServerInstallResult?) -> [PanelBlock] {
            let note = OnboardingCopy.updateFailedNote(hostName: name, from: from, to: to, needs: needs, why: why, isLive: reach.isLive)
            return [PanelBlock.note(.amber, note)] + ((needs?.command ?? why?.journalCommand).map { [PanelBlock.command($0)] } ?? [])
        }
        switch reach {
        case .updating(_, let to): blocks.append(.note(.busy, fill(Copy.updatingNote, ["host": name, "version": to])))
        case .updateMacApp(let local, let remote):
            blocks.append(.note(.amber, OnboardingCopy.updateMacAppNote(hostName: name, localVersion: local, remoteVersion: remote)))
        case .noSharedProtocol(let local): blocks.append(.note(.amber, OnboardingCopy.noSharedProtocolNote(hostName: name, localVersion: local)))
        case .otherEngine(let version): blocks.append(.note(.amber, OnboardingCopy.otherEngineNote(hostName: name, version: version)))
        case .updateFailed(let from, let to, let needs, let why): blocks += failed(from, to, needs, why)
        case .live, .connecting, .offline:
            if fleet.cutUpdates.contains(host.id) {
                blocks.append(.note(.amber, OnboardingCopy.cutUpdateNote(hostName: name)))
            } else if let last = fleet.failedUpdates[host.id] {
                blocks += failed(last.from, last.to, last.needs, last.why)
            }
        }
        if let title = Self.updateTitle(fleet, host.id) {
            let isBusy = asks.updating.contains(name)
            blocks.append(PanelBlock("update.\(title).\(isBusy)") { [weak self] in
                Stack.row([self?.updateButton(title, name, isBusy: isBusy), panelGap()].compactMap { $0 })
            })
        }
        if let syncError = fleet.sshSyncErrors[host.id] { blocks.append(.note(.amber, syncError)) }

        if isLinux, asks.growOpen, let command = fleet.storeGrowCommand(for: host.id, size: asks.growSize) {
            blocks += [.line, .heading(Copy.growStore), .kept("growSize", growRow), .text(Copy.growStoreWhy), .command(command)]
        }
        if isAsking {
            var says: [PanelBlock] = asks.isUninstalling
                ? [.state(.busy, fill(Copy.uninstalling, ["host": name]))]
                : [.text(fill(Copy.removeHostAsk, ["host": name]), .ink, size: Plex.Size.body, weight: .semibold),
                   .text(fill(Copy.removeHostWhy, ["host": name]))]
            if let error = asks.removeError { says.append(.text(error, .carmine)) }
            blocks.append(PanelBlock("removal.\(says.map(\.id).joined(separator: "|"))") {
                let column = Stack.column(spacing: 8)
                column.show(says)
                let box = BoxPane()
                box.pin(column, x: 12, y: 10)
                return box
            })
        }
        server.body.show(blocks)

        func button(_ title: String, _ style: OpticalButton.Style, _ id: String?, symbol: String? = nil, _ press: @escaping @MainActor () -> Void) -> PanelBlock {
            PanelBlock("button.\(title).\(name)") { OpticalButton(title, symbol: symbol, style: style, compact: true, id: id, onPress: press) }
        }
        var foot: [PanelBlock] = [.gap]
        if isAsking, !asks.isUninstalling {
            foot = [button(Copy.cancel, .subtle, nil) { (asks.remove, asks.removeError) = (nil, nil) }, .gap]
            foot.append(button(Copy.removeFromMac, .raised, ID.panelHostsRemoveFromMac) { [weak self] in self?.removeFromMac(name) })
            if isLinux {
                foot.append(button(Copy.removeAndUninstall, .carmine, ID.panelHostsUninstall) { [weak self] in self?.uninstall(host) })
            }
        } else if !isAsking {
            if isLinux, fleet.storeGrowCommand(for: host.id) != nil {
                foot.insert(button(Copy.growStore, .subtle, ID.panelHostsGrowStore, symbol: "externaldrive") { asks.growOpen.toggle() }, at: 0)
            }
            foot.append(button(Copy.removeHost, .subtle, ID.panelHostsRemove) { (asks.removeError, asks.remove) = (nil, name) })
        }
        server.foot.row.show(foot)
    }

    /// Takes the server off this Mac's list, and leaves Ravine and its computers on it.
    private func removeFromMac(_ name: String) {
        asks.removeError = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.model.fleet.removeHost(name)
                self.asks.remove = nil
                self.model.shell.serverRemoved(name, feedback: nil)
            } catch {
                self.asks.removeError = error.localizedDescription
            }
        }
    }

    /// Removes Ravine's programs and service on the server, then takes it off the list. What it says is
    /// about the question that is still open: one closed since, or of another server, is told nothing.
    private func uninstall(_ host: HostEntry) {
        guard !asks.isUninstalling else { return }
        let name = host.name
        (asks.removeError, asks.isUninstalling) = (nil, true)
        Task { [weak self] in
            guard let self else { return }
            defer { self.asks.isUninstalling = false }
            var problem: String?
            do {
                let result = try await self.model.fleet.uninstallAndRemoveHost(name)
                switch result.outcome {
                case .ok:
                    if self.asks.remove == name { self.asks.remove = nil }
                    let kept = result.keptDataDir.flatMap { $0.isEmpty ? nil : " Data folder left untouched: \($0)" } ?? ""
                    return self.model.shell.serverRemoved(name, feedback: "Uninstalled Ravine on \(name).\(kept)")
                case .unreachable: problem = CopyTemplate.fill(Copy.hostUnreachable, ["target": host.sshTarget])
                case .failed: problem = OnboardingCopy.uninstallFailure(result, hostName: name)
                }
            } catch let error as RavineError {
                problem = error.userMessage
            } catch {
                problem = error.localizedDescription
            }
            if self.asks.remove == name { self.asks.removeError = problem }
        }
    }
}

/// A row of the list of servers: how it stands, its name and where it is, and the way into its page.
final class ServerRow: Pressable {
    init(
        id: String?, mark: StatusDot.Mark, said: String, name: String, target: String? = nil, badge: (text: String, paint: Paint)? = nil,
        onPress: @escaping @MainActor () -> Void
    ) {
        super.init(label: badge == nil ? name : "\(name), \(said)", id: id)
        self.onPress = onPress
        let title = OpticalLabel(name, weight: .semibold)
        let place = target.map { OpticalLabel($0, .ink3, face: .mono, size: Plex.Size.caption, cut: .byTruncatingMiddle) }
        let state = badge.map { OpticalLabel($0.text, $0.paint, face: .mono, size: Plex.Size.caption) }
        for label in [title, state] { label?.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal) }
        let parts: [NSView?] = [
            StatusDot(mark, label: said), title, place, panelGap(), state, Glyph("chevron.right", size: 10, weight: .semibold, .ink3),
        ]
        pin(Stack.row(parts.compactMap { $0 }, spacing: 9), x: 9)
        fix(height: 36)
        setContentHuggingPriority(.init(1), for: .horizontal)
    }

    override func updateLayer() {
        super.updateLayer()
        plate.style = phase == .rest ? nil : .flat(.e4)
    }
}
