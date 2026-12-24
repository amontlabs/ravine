import AppKit
import RavineAppCore

/// The servers beside the stage: This Mac, then each server by name, with whether it is reached and the
/// computers last seen on it. One not reached stays listed, its computers dimmed. The window shows it
/// once a remote server is registered.
final class HostSidebar: ShellPane {
    static let width: CGFloat = 208

    private let rows = NSStackView(down: [], spacing: 1, insets: NSEdgeInsets(top: 10, left: 6, bottom: 10, right: 6))
    private let manage = ShellButton(.flat, id: RavineAccessibilityID.hostSidebarManage)
    private let waiting = ShellTag()
    /// A row of a server, or of one of its computers.
    private enum Row: Hashable { case server(HostID), computer(FleetComputerRef) }
    private var buttons = ShellRows<Row, ShellButton>()

    init(_ model: ShellModel) {
        super.init(model, fill: .e2)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(RavineAccessibilityID.hostSidebar)
        setAccessibilityLabel(DesignCopy.Onboarding.hostsTitle)
        manage.say(DesignCopy.Onboarding.hostsTitle, symbol: "server.rack")
        manage.onPress = { model.shell.openServers(.list) }

        let scroll = ShellScroll(rows, cap: 100_000)
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        let foot = NSStackView(across: [manage, NSView(), waiting], spacing: 8)
        foot.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        let edge = ShellBlock(.line, width: 1)
        for view in [scroll, foot, edge] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(lessThanOrEqualTo: foot.topAnchor),
            foot.bottomAnchor.constraint(equalTo: bottomAnchor),
            foot.heightAnchor.constraint(equalToConstant: 36),
            edge.topAnchor.constraint(equalTo: topAnchor),
            edge.bottomAnchor.constraint(equalTo: bottomAnchor),
            edge.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        for view in [scroll, foot] {
            view.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
            view.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        }
    }

    override func refresh() {
        let fleet = model.fleet, groups = fleet.groups
        let listed = groups.flatMap { [Row.server($0.host)] + $0.computers.map { .computer($0.ref) } }
        rows.arrange(buttons.keep(listed) { row in ShellButton(.row) { [weak self] in self?.open(row) } })
        for group in groups {
            buttons[.server(group.host)].map { show(group, on: $0) }
            for row in group.computers { buttons[.computer(row.ref)].map { show(row, on: $0) } }
        }
        let count = MenuBarWaiting(fleet: fleet).count
        waiting.isHidden = count == 0
        waiting.pieces = [.tag("\(count) waiting", .shell(.amber), wash: .shell(.amberWash))]
        waiting.explain("\(count) held requests and sign-in links across all servers")
    }

    private func open(_ row: Row) {
        switch row {
        case .server(let host):
            model.fleet.select(host: host)
            model.fleet.store(for: host)?.showOverview()
        case .computer(let ref): model.fleet.open(ref)
        }
    }

    private func show(_ group: FleetHostGroup, on button: ShellButton) {
        let badge = group.reachability.badge()
        let ink: Palette.Token = switch group.reachability {
        case .live, .connecting: .ink3
        case .updating, .updateMacApp, .noSharedProtocol, .otherEngine: .amberText
        case .offline, .updateFailed: .crimsonText
        }
        button.pieces = [
            .connection(group.reachability.connectionMark),
            .text(group.displayName, .ravine(.small, weight: .semibold), .shell(.ink)), .gap,
            .text(badge, .ravineMono(.caption), .shell(ink), limit: 110, cut: .byTruncatingHead),
        ]
        button.isOn = model.host == group.host && model.store.activeComputerId == nil
        button.toolTip = group.sshTarget.map { "ssh \($0)" } ?? group.displayName
        button.setAccessibilityLabel("\(group.displayName), \(badge)")
    }

    private func show(_ row: FleetComputerRow, on button: ShellButton) {
        button.pieces = [
            .space(4), .computer(row.state), .text(row.name, .ravineMono(.small), .shell(.ink)), .gap,
        ] + (row.waitingAsks > 0 ? [.tag("\(row.waitingAsks)", .shell(.amber), wash: .shell(.amberWash))] : [])
        button.isOn = model.host == row.ref.host && model.store.activeComputerId == row.ref.computer
        button.alphaValue = row.actionsEnabled ? 1 : 0.5
        button.toolTip = row.qualifiedName
        button.setAccessibilityLabel(row.spokenLabel)
    }
}
