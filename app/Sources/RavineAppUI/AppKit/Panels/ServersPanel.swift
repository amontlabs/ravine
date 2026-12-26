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
        let parts: [NSView?] = [top, top == nil ? nil : OpticalDivider(), OpticalScroll(box, least: 132), foot]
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
        let view = ServersPanel(model)
        // An uninstall that is under way says how it ends here.
        return OverlayPanel(view: view, title: Copy.hostsTitle, id: ID.panelHosts, width: width, top: 52, dims: false) {
            [weak view] in view?.asks.isUninstalling != true
        }
    }

    /// What the person opened or asked on the page of one server.
    @MainActor @Observable final class Asks {
        /// The server whose store is made larger, and the size typed for it.
        var growing: String?
        var growSize = ""
        /// The server whose removal waits for an answer.
        var remove: String?
        var removeError: String?
        var isUninstalling = false
        /// The server is being taken off the list.
        var isRemoving = false
        var isBusy: Bool { isUninstalling || isRemoving }
        /// The servers whose update was asked for here and has not ended.
        var updating: Set<String> = []
    }

    let asks = Asks()
    let add: AddServerView
    let thisMac: ThisMacView
    let growSize = OpticalField("200", id: ID.panelHostsGrowSize, label: "New size in GiB", face: .mono, compact: true)
    private let header = PanelHead(Copy.hostsTitle, closeID: ID.panelHostsClose, back: (Copy.back, ID.panelHostsBack))
    private let pages = Stack.column(spacing: 0)
    private let list = ServersPage(x: 5, y: 5), server = ServersPage()
    private let growRow: NSView

    init(_ model: ShellModel) {
        add = AddServerView(model)
        thisMac = ThisMacView(model)
        growSize.fix(width: 88)
        growRow = Stack.bar([OpticalLabel("New size in GiB", .ink2, size: Plex.Size.small), growSize])
        super.init(model)
        pin(Stack.column([header, OpticalDivider(), pages], spacing: 0))
        header.back?.onPress = { [asks] in if !asks.isUninstalling { model.shell.serversRoute = .list } }
        header.close.onPress = { [asks] in if !asks.isUninstalling { model.shell.close(.hosts) } }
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
        if window != nil { KeyViewLoop.refresh(in: window) }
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
        [followValue { [model] in model.shell.serversRoute } _: { [weak self] _, route in
            guard let self else { return }
            let fleet = self.model.fleet
            (self.asks.growing, self.asks.growSize, self.asks.remove, self.asks.removeError) = (nil, "", nil, nil)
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
        var rows = [PanelBlock("this-mac", make: { ServerRow(id: ID.panelHostsThisMac) }, update: { row in
            row.show(.lit, "Connected", name: Copy.thisMac)
            row.onPress = { shell.serversRoute = .thisMac }
        })]
        for host in fleet.remoteHosts {
            let reach = fleet.reachability(of: host.id), badge = fleet.badge(of: host.id)
            let row = PanelBlock("server", make: { ServerRow(id: nil) }, update: { row in
                row.show(
                    .init(reach.connectionMark), badge, name: host.name, target: host.sshTarget,
                    badge: badge != reach.badge() ? .amberText : Self.paint(reach))
                row.onPress = { shell.serversRoute = .server(host.name) }
            })
            rows.append(.row("server.\(host.name)", [row] + (Self.updateTitle(fleet, host.id).map { [updateButton($0, host.name)] } ?? []), spacing: 6))
        }
        var blocks = [PanelBlock.group("rows", rows, spacing: 1, x: 0, y: 0)]
        if let problem = ServersPanel.problem(fleet.registryError, path: Self.listPath) {
            blocks.append(.group("problem", [.note(.attention, problem.text, detail: problem.fix)], x: 5, y: 0))
        }
        if let feedback = shell.serversFeedback {
            blocks.append(.group("feedback", [.row("feedback", [
                .note(.ok, feedback), .button(symbol: "xmark", .subtle, label: "Dismiss", tip: "Dismiss") { shell.serversFeedback = nil },
            ])], x: 5, y: 0))
        }
        if ServersPanel.saysNoServer(fleet) {
            blocks.append(PanelBlock("empty") {
                let label = OpticalLabel(Copy.hostsEmpty, .ink3, lines: 0)
                label.alignment = .center
                let box = Pane()
                box.pin(label, x: 9, y: 28)
                return box
            })
        }
        list.body.show(blocks)
        list.foot.row.show([.button(Copy.addHost, symbol: "plus", hasNone ? .primary : .raised, id: ID.panelHostsAddServer) {
            if case .live = fleet.addServerStage { fleet.resetAddServer() }
            shell.serversRoute = .add
        }, .gap])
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
    private func updateButton(_ title: String, _ name: String) -> PanelBlock {
        .button(title, label: "\(title): update Ravine on \(name)", isBusy: asks.updating.contains(name)) { [asks, fleet = model.fleet] in
            guard asks.updating.insert(name).inserted else { return }
            Task {
                await fleet.updateServer(name)
                asks.updating.remove(name)
            }
        }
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
                let said = OpticalLabel(value, paint, face: face, size: face == .mono ? Plex.Size.caption : Plex.Size.small, lines: 0).spreading()
                said.isSelectable = face == .mono
                let parts: [NSView?] = [title, mark.map { StatusDot($0, label: value) }, said]
                let row = Stack.filled(parts.compactMap { $0 }, spacing: 10)
                row.alignment = mark == nil ? .firstBaseline : .centerY
                return row
            }
        }

        var blocks = [pair("Status", reach.badge(), mark: .init(reach.connectionMark)), pair(Copy.rowAddress, host.sshTarget, face: .mono)]
        if let system = OnboardingCopy.systemDisplay(os: host.os, arch: host.arch) { blocks.append(pair(Copy.rowSystem, system)) }
        if let version = OnboardingCopy.versionDisplay(for: host, fleet: fleet) {
            blocks.append(pair(Copy.rowRavine, version.text, version.isAmber ? .amberText : .ink, face: .mono))
        }
        blocks.append(pair(Copy.rowSecrets, fill(isLinux ? Copy.secretsRoot : Copy.secretsKeychain, ["host": name])))
        blocks.append(pair(Copy.rowAccess, fill(Copy.accessNote, ["target": host.sshTarget])))
        if case .offline = reach { blocks.append(.text(fill(Copy.outsideRavineHint, ["target": host.sshTarget]))) }

        func failed(_ from: String?, _ to: String, _ needs: ServerNeed?, _ why: ServerInstallResult?) -> [PanelBlock] {
            let note = OnboardingCopy.updateFailedNote(hostName: name, from: from, to: to, needs: needs, why: why, isLive: reach.isLive)
            return [PanelBlock.note(.attention, note)] + ((needs?.command ?? why?.journalCommand).map { [PanelBlock.command($0)] } ?? [])
        }
        switch reach {
        case .updating(_, let to): blocks.append(.note(.busy, fill(Copy.updatingNote, ["host": name, "version": to])))
        case .updateMacApp(let local, let remote):
            blocks.append(.note(.attention, OnboardingCopy.updateMacAppNote(hostName: name, localVersion: local, remoteVersion: remote)))
        case .noSharedProtocol(let local): blocks.append(.note(.attention, OnboardingCopy.noSharedProtocolNote(hostName: name, localVersion: local)))
        case .otherEngine(let version): blocks.append(.note(.attention, OnboardingCopy.otherEngineNote(hostName: name, version: version)))
        case .updateFailed(let from, let to, let needs, let why): blocks += failed(from, to, needs, why)
        case .live, .connecting, .offline:
            if fleet.cutUpdates.contains(host.id) {
                blocks.append(.note(.attention, OnboardingCopy.cutUpdateNote(hostName: name)))
            } else if let last = fleet.failedUpdates[host.id] {
                blocks += failed(last.from, last.to, last.needs, last.why)
            }
        }
        if let title = Self.updateTitle(fleet, host.id) {
            blocks.append(.row("update", [updateButton(title, name), .gap]))
        }
        if let syncError = fleet.sshSyncErrors[host.id] { blocks.append(.note(.attention, syncError)) }

        if isLinux, asks.growing == name, let command = fleet.storeGrowCommand(for: host.id, size: asks.growSize) {
            blocks += [.line, .heading(Copy.growStore), .kept("growSize", growRow), .text(Copy.growStoreWhy), .command(command)]
        }
        if isAsking {
            var says: [PanelBlock] = asks.isUninstalling
                ? [.state(.busy, fill(Copy.uninstalling, ["host": name]))]
                : [.text(fill(Copy.removeHostAsk, ["host": name]), .ink, size: Plex.Size.body, weight: .semibold),
                   .text(fill(Copy.removeHostWhy, ["host": name]))]
            if let error = asks.removeError { says.append(.text(error, .carmine)) }
            blocks.append(.group("removal", says, x: 12, y: 10, on: .edged(.e2, .line)))
        }
        server.body.show(blocks)

        var foot: [PanelBlock] = [.gap]
        if isAsking, !asks.isUninstalling {
            let isFree = !asks.isRemoving
            foot = [.button(Copy.cancel, .subtle, isEnabled: isFree) { (asks.remove, asks.removeError) = (nil, nil) }, .gap]
            foot.append(.button(Copy.removeFromMac, id: ID.panelHostsRemoveFromMac, isBusy: asks.isRemoving) { [weak self] in self?.removeFromMac(name) })
            if isLinux {
                foot.append(.button(Copy.removeAndUninstall, .carmine, id: ID.panelHostsUninstall, isEnabled: isFree) { [weak self] in self?.uninstall(host) })
            }
        } else if !isAsking {
            if isLinux, fleet.storeGrowCommand(for: host.id) != nil {
                foot.insert(.button(Copy.growStore, symbol: "externaldrive", .subtle, id: ID.panelHostsGrowStore) {
                    asks.growing = asks.growing == name ? nil : name
                }, at: 0)
            }
            foot.append(.button(Copy.removeHost, .subtle, id: ID.panelHostsRemove) { (asks.removeError, asks.remove) = (nil, name) })
        }
        server.foot.row.show(foot)
    }

    /// Takes the server off this Mac's list, and leaves Ravine and its computers on it.
    private func removeFromMac(_ name: String) {
        guard !asks.isBusy else { return }
        (asks.removeError, asks.isRemoving) = (nil, true)
        Task { [asks, model] in
            defer { asks.isRemoving = false }
            do {
                try await model.fleet.removeHost(name)
                if asks.remove == name { asks.remove = nil }
                model.shell.serverRemoved(name, feedback: nil)
            } catch {
                if asks.remove == name { asks.removeError = error.localizedDescription }
            }
        }
    }

    /// Removes Ravine's programs and service on the server, then takes it off the list. What it says is
    /// about the question that is still open: one closed since, or of another server, is told nothing.
    private func uninstall(_ host: HostEntry) {
        guard !asks.isBusy else { return }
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
final class ServerRow: RowButton {
    private let mark = StatusDot(.lit, label: ""), name = OpticalLabel("", weight: .semibold).holding(.defaultHigh)
    private let place = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.caption, cut: .byTruncatingMiddle)
    private let badge = OpticalLabel("", face: .mono, size: Plex.Size.caption).holding(.defaultHigh)

    init(id: String?) {
        super.init([mark, name, place, Stack.gap(), badge, Glyph("chevron.right", size: 10, weight: .semibold, .ink3)], id: id, height: 36)
    }

    /// `said` is written at the end in `paint`, or read from the mark alone when that is nil.
    func show(_ mark: StatusDot.Mark, _ said: String, name: String, target: String? = nil, badge paint: Paint? = nil) {
        self.mark.show(mark, label: said)
        self.name.text = name
        place.say(target)
        badge.say(paint == nil ? nil : said)
        if let paint { badge.paint = paint }
        setAccessibilityLabel(paint == nil ? name : "\(name), \(said)")
    }
}

// MARK: - The list of servers

extension ServersPanel {
    /// What is wrong with the list of servers itself, `hosts.json` at `path`.
    struct ListProblem: Equatable {
        let text: String
        let fix: String
    }

    /// What `error` keeps from being read or saved, and what the person can do about it.
    static func problem(_ error: HostRegistryError?, path: String) -> ListProblem? {
        guard let error else { return nil }
        let said = error.errorDescription ?? ""
        let why = said.hasSuffix(".") ? String(said.dropLast()) : said
        if case .unreadable = error {
            return ListProblem(
                text: DesignCopy.Onboarding.listUnread,
                fix: CopyTemplate.fill(DesignCopy.Onboarding.listUnreadFix, ["why": why, "path": path]))
        }
        return ListProblem(
            text: DesignCopy.Onboarding.listUnsaved,
            fix: CopyTemplate.fill(
                DesignCopy.Onboarding.listUnsavedFix, ["why": why, "folder": (path as NSString).deletingLastPathComponent]))
    }

    /// Whether the list is empty because no server was added: one that cannot be read may name some.
    static func saysNoServer(_ fleet: FleetStore) -> Bool {
        if case .unreadable = fleet.registryError { return false }
        return fleet.remoteHosts.isEmpty
    }
}
