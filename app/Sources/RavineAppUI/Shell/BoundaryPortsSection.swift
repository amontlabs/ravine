import AppKit
import RavineAppCore
import RavineClient
import SwiftUI

/// The ports of one computer in the Boundary dock, as drawn in the workbench: the ports open to
/// your Mac with their address, what programs in the computer report they listen on (a report,
/// opened only by you or by a pre-grant you made), and the pre-grants.
///
/// A port of a server's computer is open on that server and nothing carries it to this Mac, where
/// its number is another program's: its row names the server, and offers no address to copy, no
/// browser and no preview.
struct BoundaryPortsSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let ports: [PortRow]
    let ghosts: BoundaryGhosts

    /// How many listeners show before "more".
    static let listenersShown = 5

    @State private var allListeners = false
    @State private var copied: UInt64?
    @State private var range = ""
    @State private var refusal: PortGrantInput.Refusal?
    /// The previews asked for here that wait for their forward or proxy to open.
    @State private var previews: [SequenceID: UInt16] = [:]
    @Environment(\.palette) private var palette
    @Environment(\.fleetHost) private var fleetHost

    var body: some View {
        let history = store.projection?.history
        let stopped = computer.state == .stopped
        let paused = computer.state == .paused
        let listeners = store.projection?.listeners(of: computer.id) ?? []
        let grants = store.projection?.portGrants(of: computer.id) ?? []
        let shownPorts = Self.order(ports)
        let unopened = listeners.filter { l in !ports.contains { $0.kind == .forward && $0.guestPort == l.port } }
        let shownListeners = allListeners ? unopened : Array(unopened.prefix(Self.listenersShown))
        let pendingOpens = ghosts.opening.filter { open in
            !ports.contains { $0.guestPort == open.guestPort && $0.kind == open.kind }
        }
        let live = store.connectionState.isLive

        VStack(alignment: .leading, spacing: 16) {
            // Open to your Mac.
            VStack(alignment: .leading, spacing: 6) {
                BoundarySectionTitle(DesignCopy.Ports.title, count: stopped ? 0 : ports.count)
                if stopped {
                    note(DesignCopy.Ports.stopped)
                } else {
                    if paused { note(DesignCopy.Ports.paused, warn: true) }
                    VStack(alignment: .leading, spacing: 0) {
                        if shownPorts.isEmpty && pendingOpens.isEmpty {
                            note(DesignCopy.Ports.none)
                        }
                        ForEach(shownPorts, id: \.id) { port in
                            portRow(port, listening: listeners.contains { $0.port == port.guestPort }, paused: paused,
                                    live: live, history: history)
                            ActionProblem(store.lastProblem(.port(port.id)), top: 4)
                        }
                        ForEach(pendingOpens, id: \.guestPort) { open in
                            GhostPendingRow(
                                progress: DesignCopy.Progress.openPort,
                                subject: open.kind == .preview ? DesignCopy.PortKindLabel.preview : "\(open.guestPort)")
                                .padding(.top, 2)
                        }
                    }
                }
            }

            // What the computer reports it listens on.
            if !stopped {
                VStack(alignment: .leading, spacing: 6) {
                    // The mark sits right after the count, as in the workbench.
                    HStack(spacing: 8) {
                        BoundarySectionTitle(DesignCopy.Ports.listening, count: unopened.count)
                            .fixedSize()
                        WorkbenchInlineTag(text: DesignCopy.Ports.unverified.uppercased(), style: .report)
                            .help(DesignCopy.Ports.unverifiedWhy)
                            .accessibilityLabel(DesignCopy.Ports.unverifiedWhy)
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        if unopened.isEmpty { note(DesignCopy.Ports.noneListening) }
                        ForEach(shownListeners, id: \.port) { listener in
                            listenerRow(listener, live: live, history: history)
                            ActionProblem(store.lastProblem(.newPort(computer: computer.id, guestPort: listener.port)), top: 4)
                        }
                    }
                    if unopened.count > Self.listenersShown {
                        Button(allListeners ? DesignCopy.Ports.fewer : "\(unopened.count - Self.listenersShown) \(DesignCopy.Ports.more)") {
                            allListeners.toggle()
                        }
                        .buttonStyle(ActionButtonStyle(role: .ghost, compact: true))
                        .focusEffectDisabled()
                    }
                }
            }

            // Pre-granted by you.
            VStack(alignment: .leading, spacing: 6) {
                BoundarySectionTitle(DesignCopy.Ports.preGranted, count: grants.count)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(grants, id: \.first) { grant in
                        let key = ActionKey.portGrant(computer: computer.id, first: grant.first, last: grant.last)
                        BoundaryRow {
                            Text(verbatim: Self.rangeText(grant.first, grant.last))
                                .font(RavineFonts.monoFont(size: 12))
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                        } trailing: {
                            if store.actions[key] != nil {
                                BusySpinner(size: 11, color: palette.ink3).frame(width: 22, height: 22)
                            } else {
                                BoundaryRemoveButton(title: "\(DesignCopy.Ports.preGrantRemove) \(Self.rangeText(grant.first, grant.last))") {
                                    store.submit(.revokePorts(computer: computer.id, first: grant.first, last: grant.last), history: history)
                                }
                                .disabled(!live)
                            }
                        }
                        ActionProblem(store.lastProblem(key), top: 4)
                    }
                    ForEach(ghosts.preGranting, id: \.self) { r in
                        if !grants.contains(where: { $0.first == r.lowerBound && $0.last == r.upperBound }) {
                            GhostPendingRow(progress: DesignCopy.Progress.grantPorts, subject: Self.rangeText(r.lowerBound, r.upperBound))
                                .padding(.top, 2)
                        }
                    }
                }
                HStack(spacing: 6) {
                    RavineTextField(
                        placeholder: DesignCopy.Ports.rangePlaceholder, text: $range, compact: false, monospaced: true,
                        blurOnEscape: true, accessibilityIdentifier: RavineAccessibilityID.boundaryPortsGrantField
                    ) {
                        grant(grants: grants, history: history)
                    }
                    .frame(maxWidth: .infinity)
                    ActionButton(title: DesignCopy.Ports.preGrant, role: .secondary, size: .regular) {
                        grant(grants: grants, history: history)
                    }
                    .fixedSize()
                    .help(DesignCopy.Ports.preGrantWhy)
                    .disabled(range.trimmingCharacters(in: .whitespaces).isEmpty || !live)
                }
                if let refusal {
                    let text = switch refusal {
                    case .notPorts: DesignCopy.Ports.refused
                    case .overlaps: DesignCopy.Ports.overlap
                    }
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
                }
            }
        }
        .onChange(of: range) { refusal = nil }
        .onChange(of: computer.id) { previews.removeAll() }
        .onChange(of: ObjectIdentifier(store)) { previews.removeAll() }
        .onChange(of: PreviewWatch(store: store, ids: Array(previews.keys))) { showReadyPreviews() }
        .resetCopyFlash($copied)
    }

    // MARK: Rows

    @ViewBuilder
    private func portRow(_ port: PortRow, listening: Bool, paused: Bool, live: Bool, history: String?) -> some View {
        let busy = store.actions[.port(port.id)] != nil || port.state != .open
        BoundaryRow(twoLine: port.kind == .forward) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if port.kind != .preview {
                        Text(verbatim: "\(port.guestPort)")
                            .font(RavineFonts.monoFont(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.ink)
                    }
                    switch port.kind {
                    case .preview:
                        mark(DesignCopy.PortKindLabel.preview, why: DesignCopy.Ports.proxyWhy, color: palette.ink)
                    case .oneshotCallback:
                        mark(DesignCopy.PortKindLabel.oneshot_callback, why: DesignCopy.Ports.callbackWhy)
                    case .forward:
                        switch port.grantedBy {
                        case .preGrant: mark(DesignCopy.Ports.byPreGrant, why: DesignCopy.Ports.byPreGrantWhy)
                        case .link: mark(DesignCopy.Ports.byLink, why: DesignCopy.Ports.byLinkWhy)
                        case .you: EmptyView()
                        }
                        if port.state == .open && !listening {
                            mark(DesignCopy.Ports.gone, why: DesignCopy.Ports.goneWhy, color: palette.amber)
                        }
                    }
                }
                if port.kind == .forward {
                    Text(verbatim: Self.place(port, on: fleetHost.host))
                        .font(RavineFonts.monoFont(size: 11))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(fleetHost.host.isRemote
                            ? CopyTemplate.fill(DesignCopy.Ports.onServerWhy, ["host": fleetHost.host.displayName]) : port.address)
                }
            }
        } trailing: {
            if busy {
                HStack(spacing: 6) {
                    Text(port.state == .opening ? DesignCopy.Progress.openPort : DesignCopy.Progress.closePort)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                    BusySpinner(size: 11, color: palette.ink3).frame(width: 22, height: 22)
                }
            } else {
                HStack(spacing: 0) {
                    let offers = Self.offers(port, on: fleetHost.host)
                    if offers.contains(.copy) {
                        IconButton(symbol: copied == port.id ? "checkmark" : "doc.on.doc",
                                   title: "\(DesignCopy.Ports.copy) \(port.guestPort)", compact: true) {
                            Clipboard.copy(port.address)
                            copied = port.id
                        }
                    }
                    if offers.contains(.browser) {
                        IconButton(symbol: "arrow.up.right.square",
                                   title: paused ? DesignCopy.Ports.paused : "\(DesignCopy.Ports.browser) \(port.guestPort)",
                                   compact: true) {
                            if let url = URL(string: port.address) { NSWorkspace.shared.open(url) }
                        }
                        .disabled(paused)
                    }
                    if offers.contains(.preview) {
                        previewButton(port.guestPort, paused: paused, live: live, history: history)
                    }
                    BoundaryRemoveButton(title: port.kind == .preview
                        ? "\(DesignCopy.Ports.close) \(DesignCopy.PortKindLabel.preview)"
                        : "\(DesignCopy.Ports.close) \(port.guestPort)") {
                        store.submit(.closePort(port: port.id), history: history)
                    }
                    .disabled(!live)
                }
            }
        }
        .opacity(port.state == .open ? 1 : 0.75)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.boundaryPort(port.kind == .preview ? 0 : port.guestPort))
    }

    @ViewBuilder
    private func listenerRow(_ listener: ListenerRow, live: Bool, history: String?) -> some View {
        let key = ActionKey.newPort(computer: computer.id, guestPort: listener.port)
        BoundaryRow {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: "\(listener.port)")
                    .font(RavineFonts.monoFont(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.ink)
                if listener.loopbackOnly {
                    mark(DesignCopy.Ports.loopback, why: DesignCopy.Ports.loopbackWhy)
                }
            }
        } trailing: {
            HStack(spacing: 2) {
                ActionButton(title: DesignCopy.Ports.open, role: .secondary, size: .compact, isBusy: store.actions[key] != nil) {
                    store.submit(.openPort(computer: computer.id, guestPort: listener.port, kind: .forward), history: history)
                }
                .help(fleetHost.host.isRemote
                    ? CopyTemplate.fill(DesignCopy.Ports.openOnServerWhy, ["host": fleetHost.host.displayName]) : DesignCopy.Ports.openWhy)
                .disabled(!live)
                if !fleetHost.host.isRemote {
                    previewButton(listener.port, paused: computer.state == .paused, live: live, history: history,
                                  why: DesignCopy.Ports.previewWhy)
                }
            }
        }
        // A report's rail: dotted, as every report is drawn.
        .overlay(alignment: .leading) {
            ReportRail()
                .stroke(palette.ink3, style: StrokeStyle(lineWidth: 2, dash: [2, 2]))
                .frame(width: 2)
                .padding(.vertical, 4)
                .offset(x: -8)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.boundaryListener(listener.port))
    }

    /// The preview's button of `guestPort`: under way, with no click, while what it needs is
    /// opening or closing, or while a preview asked for here waits for it.
    @ViewBuilder
    private func previewButton(_ guestPort: UInt16, paused: Bool, live: Bool, history: String?, why: String? = nil) -> some View {
        let busy = previews.values.contains(guestPort) || store.previewIsBusy(computer: computer.id, guestPort: guestPort)
        let title = paused ? DesignCopy.Ports.paused
            : busy ? DesignCopy.Ports.previewBusy
            : "\(DesignCopy.Ports.preview) \(guestPort)"
        IconButton(symbol: "eye", title: title, compact: true, isBusy: busy) {
            preview(guestPort, history: history)
        }
        .help(busy || paused ? title : why ?? title)
        .disabled(paused || !live)
    }

    private func mark(_ text: String, why: String, color: Color? = nil) -> some View {
        Text(text)
            .font(RavineFonts.monoFont(size: 11))
            .foregroundStyle(color ?? palette.ink3)
            .lineLimit(1)
            .fixedSize()
            .help(why)
            .accessibilityLabel(why)
    }

    private func note(_ text: String, warn: Bool = false) -> some View {
        Text(text)
            .font(.ravine(.small))
            .foregroundStyle(warn ? palette.amber : palette.ink3)
            .padding(.vertical, 4)
    }

    // MARK: Actions

    private func grant(grants: [PortRange], history: String?) {
        switch PortGrantInput.parse(range, grants: grants) {
        case .failure(let why):
            refusal = why
        case .success(let r):
            refusal = nil
            store.submit(.grantPorts(computer: computer.id, first: r.lowerBound, last: r.upperBound), history: history)
            range = ""
        }
    }

    /// Opens what the preview needs, then the preview window once its forward and the
    /// computer's preview proxy are open.
    private func preview(_ guestPort: UInt16, history: String?) {
        guard !previews.values.contains(guestPort), !store.previewIsBusy(computer: computer.id, guestPort: guestPort) else { return }
        let id = store.submitPreview(computer: computer.id, guestPort: guestPort, history: history)
        previews[id] = guestPort
        showReadyPreviews()
    }

    private func showReadyPreviews() {
        for (id, guestPort) in previews {
            guard let sequence = store.sequences[id] else {
                previews[id] = nil
                continue
            }
            if sequence.isBusy { continue }
            previews[id] = nil
            guard sequence.isDone, let p = store.projection,
                  let target = PortPreview.target(computer: computer.id, guestPort: guestPort, in: p)
            else { continue }
            PreviewWindows.shared.show(target, computerName: computer.name, store: store)
        }
    }

    // MARK: Text

    /// What the row of a port offers besides closing it.
    enum Offer: CaseIterable { case copy, browser, preview }

    nonisolated static func offers(_ port: PortRow, on host: HostID) -> [Offer] {
        port.kind == .forward && !host.isRemote ? Offer.allCases : []
    }

    /// Where a forward is open: its address on this Mac, or the server it is open on.
    nonisolated static func place(_ port: PortRow, on host: HostID) -> String {
        guard host.isRemote else { return shortAddress(port) }
        return CopyTemplate.fill(DesignCopy.Ports.onServer, ["host": host.displayName, "port": String(port.hostPort)])
    }

    /// The forwards first by port, the preview proxy next, the sign-in callbacks last.
    nonisolated static func order(_ ports: [PortRow]) -> [PortRow] {
        func rank(_ k: PortKind) -> Int {
            switch k {
            case .forward: 0
            case .preview: 1
            case .oneshotCallback: 2
            }
        }
        return ports.sorted { (rank($0.kind), $0.guestPort, $0.id) < (rank($1.kind), $1.guestPort, $1.id) }
    }

    /// `3000.c7.localhost:49152`: the address without its scheme, as the dock shows it.
    nonisolated static func shortAddress(_ port: PortRow) -> String {
        "\(port.guestPort).c\(port.computer).localhost:\(port.hostPort)"
    }

    nonisolated static func rangeText(_ first: UInt16, _ last: UInt16) -> String {
        first == last ? "\(first)" : "\(first)–\(last)"
    }
}

/// A vertical line down the middle of its frame: the dotted edge of a report's row.
private struct ReportRail: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        return p
    }
}

/// What a preview waits on: the store, the sequences asked for and the state shown.
private struct PreviewWatch: Equatable {
    let storeId: ObjectIdentifier
    let phases: [ActionSequence.Phase?]
    let seq: UInt64?

    @MainActor init(store: RavineStore, ids: [SequenceID]) {
        storeId = ObjectIdentifier(store)
        phases = ids.sorted().map { store.sequences[$0]?.phase }
        seq = store.projection?.seq
    }
}
