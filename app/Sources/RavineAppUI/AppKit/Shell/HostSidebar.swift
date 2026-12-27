import AppKit
import RavineAppCore

/// The servers beside the stage: This Mac, then each server by name, with whether it is reached and the
/// computers last seen on it. One not reached stays listed, its computers dimmed. The window shows it
/// once a remote server is registered.
final class HostSidebar: ModelPane {
    static let width: CGFloat = 208

    private let rows = Stack.column(spacing: 1)
    private let waiting = OpticalBadge("", .attention)

    /// A server, or one of its computers.
    private enum Item: Identifiable {
        case server(FleetHostGroup), computer(FleetComputerRow)

        var id: AnyHashable {
            switch self {
            case .server(let group): group.host
            case .computer(let row): row.ref
            }
        }
    }

    init(_ model: ShellModel) {
        super.init(model, background: .e2)
        setGroup(RavineAccessibilityID.hostSidebar, label: DesignCopy.Onboarding.hostsTitle)
        let manage = OpticalButton(DesignCopy.Onboarding.hostsTitle, symbol: "server.rack", style: .subtle, id: RavineAccessibilityID.hostSidebarManage) {
            model.shell.openServers(.list)
        }
        rows.edgeInsets = NSEdgeInsets(top: 10, left: 6, bottom: 10, right: 6)
        let foot = Stack.bar([manage], [waiting])
        foot.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        foot.fix(height: 36)
        let whole = Stack.column([OpticalScroll(rows, fills: true), foot], spacing: 0)
        whole.distribution = .fill
        pin(whole)
        edgeLine(.trailing)
        fix(width: Self.width)
    }

    override func update() {
        let fleet = model.fleet, opened = model.window.activeComputerId
        rows.sync(fleet.groups.flatMap { [Item.server($0)] + $0.computers.map(Item.computer) }, make: { item -> RowButton in
            switch item {
            case .server(let group): ServerPlace(group.reachability)
            case .computer: ComputerPlace()
            }
        }, update: { [model] row, item in
            switch item {
            case .server(let group):
                (row as? ServerPlace)?.show(group)
                row.isOn = model.host == group.host && opened == nil
                row.onPress = {
                    fleet.select(host: group.host)
                    let win = fleet.window(for: group.host)
                    win.showOverview()
                    try? win.syncView(to: fleet.bridge, host: group.host)
                }
            case .computer(let computer):
                (row as? ComputerPlace)?.show(computer)
                row.isOn = model.host == computer.ref.host && opened == computer.ref.computer
                row.onPress = { fleet.open(computer.ref) }
            }
        })
        let count = MenuBarWaiting(fleet: fleet).count
        waiting.isHidden = count == 0
        waiting.text = "\(count) waiting"
        waiting.toolTip = "\(count) held requests and sign-in links across all servers"
    }
}

private final class ServerPlace: RowButton {
    private let mark: StatusDot, name = OpticalLabel("", size: Plex.Size.small, weight: .semibold)
    private let badge = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.caption - 1, cut: .byTruncatingHead)

    init(_ reach: HostReachability) {
        mark = StatusDot(.init(reach.connectionMark), label: reach.connectionMark.title)
        badge.widthAnchor.constraint(lessThanOrEqualToConstant: 110).isActive = true
        super.init([mark, name, Stack.gap(), badge])
    }

    func show(_ group: FleetHostGroup) {
        let reach = group.reachability, said = reach.badge()
        mark.show(.init(reach.connectionMark), label: reach.connectionMark.title)
        name.text = group.displayName
        badge.text = said
        badge.paint = ServersPanel.paint(reach)
        toolTip = group.sshTarget.map { "ssh \($0)" } ?? group.displayName
        setAccessibilityLabel("\(group.displayName), \(said)")
    }
}

private final class ComputerPlace: RowButton {
    private let mark = StatusDot(.ring, label: ""), name = OpticalLabel("", face: .mono, size: Plex.Size.small - 1)
    private let waiting = OpticalBadge("", .attention)

    init() { super.init([mark, name, Stack.gap(), waiting], x: 19) }

    func show(_ row: FleetComputerRow) {
        mark.show(.init(row.state, isFollowed: row.actionsEnabled), label: row.state.title(row.pauseCause))
        name.text = row.name
        waiting.text = "\(row.waitingAsks)"
        waiting.isHidden = row.waitingAsks == 0
        toolTip = row.qualifiedName
        setAccessibilityLabel(row.spokenLabel)
        for view in [mark, name] as [NSView] { view.alphaValue = row.actionsEnabled ? 1 : 0.5 }
    }
}
