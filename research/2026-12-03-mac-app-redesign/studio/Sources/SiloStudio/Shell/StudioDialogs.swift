import AppKit
import SwiftUI

/// Single modal host for surface S4 (`SiloDialog`).
///
/// Renders one opaque, centered dialog over a light scrim. Never nested, never glass.
public struct StudioDialogHost: View {
    public let route: DialogRoute
    public let store: StudioStore
    public let coordinator: PresentationCoordinator

    public init(route: DialogRoute, store: StudioStore, coordinator: PresentationCoordinator) {
        self.route = route
        self.store = store
        self.coordinator = coordinator
    }

    public var body: some View {
        switch route {
        case .newComputer:
            NewComputerDialog(store: store, coordinator: coordinator)
        case .forkComputer(let sourceId, let initialCheckpoint):
            ForkComputerDialog(
                sourceId: sourceId,
                initialCheckpoint: initialCheckpoint,
                store: store,
                coordinator: coordinator
            )
        case .saveNamedCheckpoint(let computerId):
            SaveNamedCheckpointDialog(
                computerId: computerId,
                store: store,
                coordinator: coordinator
            )
        case .addSecret:
            AddSecretDialog(store: store, coordinator: coordinator)
        case .confirm(let intent, let historyEpoch):
            ConfirmDialog(
                intent: intent,
                historyEpoch: historyEpoch,
                store: store,
                coordinator: coordinator
            )
        }
    }
}

// MARK: - Shared Opaque Dialog Shell

@MainActor
private final class DialogDismissToken {
    var isDismissed = false
}

private struct SiloDialogShell<BodyContent: View, FooterLeading: View, FooterActions: View>: View {
    let title: String
    let subtitle: String?
    let width: CGFloat
    let canScrimDismiss: Bool
    let onDismiss: @MainActor () -> Void
    @ViewBuilder let bodyContent: () -> BodyContent
    @ViewBuilder let footerLeading: () -> FooterLeading
    @ViewBuilder let footerActions: () -> FooterActions

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let maxAllowedWidth = max(280, proxy.size.width - Space.xl * 2)
            let resolvedWidth = min(width, maxAllowedWidth)

            ZStack {
                palette.scrim
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if canScrimDismiss {
                            onDismiss()
                        }
                    }

                VStack(alignment: .leading, spacing: Space.none) {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text(title)
                            .studioFont(.pageTitle)
                            .foregroundStyle(palette.ink)
                            .accessibilityAddTraits(.isHeader)

                        if let subtitle {
                            Text(subtitle)
                                .studioFont(.monoMeta)
                                .foregroundStyle(palette.ink2)
                        }
                    }
                    .padding(.horizontal, Space.xl)
                    .padding(.top, Space.xl)
                    .padding(.bottom, Space.lg)

                    bodyContent()
                        .padding(.horizontal, Space.xl)
                        .padding(.bottom, Space.xl)

                    Hairline()

                    HStack(spacing: Space.sm) {
                        footerLeading()
                        Spacer(minLength: Space.sm)
                        footerActions()
                    }
                    .padding(.horizontal, Space.xl)
                    .padding(.vertical, Space.md)
                }
                .frame(width: resolvedWidth, alignment: .leading)
                .studioElevated(cornerRadius: Radius.modal)
                .transition(modalTransition)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }

    private var modalTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .opacity.combined(with: .scale(scale: 0.985))
    }
}

private struct DialogFieldSection<Content: View>: View {
    let heading: String
    let helper: String?
    let content: Content

    @Environment(\.palette) private var palette

    init(_ heading: String, helper: String? = nil, @ViewBuilder content: () -> Content) {
        self.heading = heading
        self.helper = helper
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(heading)
                .studioFont(.meta, weight: .medium)
                .foregroundStyle(palette.ink2)

            content

            if let helper {
                Text(helper)
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Space.xxs)
            }
        }
    }
}

private struct DialogErrorBanner: View {
    let message: String

    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
        HStack(alignment: .top, spacing: Space.sm) {
            StudioIcon("exclamationmark.circle", size: .sm)
                .foregroundStyle(palette.crimson)
                .padding(.top, Space.xxs)

            Text(message)
                .studioFont(.meta)
                .foregroundStyle(palette.crimsonText)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
        .background(shape.fill(palette.crimsonWash))
        .overlay(shape.strokeBorder(palette.crimson.opacity(0.30), lineWidth: pixel))
    }
}

private struct DialogNoticeBanner: View {
    let message: String

    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
        HStack(alignment: .top, spacing: Space.sm) {
            StudioIcon("info.circle", size: .sm)
                .foregroundStyle(palette.ink2)
                .padding(.top, Space.xxs)

            Text(message)
                .studioFont(.meta)
                .foregroundStyle(palette.ink2)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
        .background(shape.fill(palette.surfaceSubtle))
        .overlay(shape.strokeBorder(palette.line, lineWidth: pixel))
    }
}

// MARK: - 1. New Computer Dialog

private struct NewComputerDialog: View {
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @State private var name: String = ""
    @State private var networkMode: NetworkMode = .limited
    @State private var isBusy = false
    @State private var errorMessage: String?
    @State private var dismissToken = DialogDismissToken()

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isDirty: Bool {
        !trimmedName.isEmpty || networkMode != .limited
    }

    private var canSubmit: Bool {
        !isBusy && store.connection.isLive && !trimmedName.isEmpty
    }

    var body: some View {
        SiloDialogShell(
            title: "New computer",
            subtitle: nil,
            width: StudioMetrics.dialogFormWidth,
            canScrimDismiss: !isDirty && !isBusy,
            onDismiss: close
        ) {
            VStack(alignment: .leading, spacing: Space.lg) {
                DialogFieldSection("Name") {
                    SiloTextField(
                        placeholder: "e.g. api-refactor",
                        text: $name,
                        monospaced: true,
                        focusOnAppear: true,
                        onSubmit: submit
                    )
                    .disabled(isBusy)
                }

                DialogFieldSection("Network", helper: networkMode.summary) {
                    SiloSegmentedControl(
                        options: NetworkMode.allCases,
                        selection: $networkMode,
                        title: \.title,
                        compact: false
                    )
                    .disabled(isBusy)
                }

                if !store.connection.isLive {
                    DialogNoticeBanner(message: "Not connected to Silo's engine. Try again once connected.")
                }

                if let errorMessage {
                    DialogErrorBanner(message: errorMessage)
                }
            }
        } footerLeading: {
            EmptyView()
        } footerActions: {
            SiloButton(title: isBusy ? "Close" : "Cancel", role: .secondary, action: close)
            SiloButton(title: "Create", role: .primary, isBusy: isBusy, action: submit)
                .disabled(!canSubmit)
        }
        .onChange(of: name) { _, _ in
            if errorMessage != nil { errorMessage = nil }
        }
        .onDisappear {
            dismissToken.isDismissed = true
        }
    }

    private func close() {
        dismissToken.isDismissed = true
        coordinator.dismissModal()
    }

    private func submit() {
        guard canSubmit else { return }
        isBusy = true
        errorMessage = nil
        let targetName = trimmedName
        let chosenMode = networkMode
        let token = dismissToken

        Task {
            let result = await store.createComputer(name: targetName, networkMode: chosenMode)
            switch result {
            case .success(let peer):
                guard !token.isDismissed else { return }
                coordinator.dismissModal()
                store.openComputerLive(peer.id)
            case .failure(let message):
                guard !token.isDismissed else { return }
                isBusy = false
                errorMessage = message
            }
        }
    }
}

// MARK: - 2. Fork Computer Dialog

private struct ForkComputerDialog: View {
    let initialSourceId: UInt64
    let initialCheckpoint: UInt64?
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @State private var selectedSourceId: UInt64
    @State private var selectedCheckpointId: UInt64?
    @State private var name: String = ""
    @State private var isBusy = false
    @State private var errorMessage: String?
    @State private var dismissToken = DialogDismissToken()

    @Environment(\.palette) private var palette

    init(
        sourceId: UInt64,
        initialCheckpoint: UInt64?,
        store: StudioStore,
        coordinator: PresentationCoordinator
    ) {
        self.initialSourceId = sourceId
        self.initialCheckpoint = initialCheckpoint
        self.store = store
        self.coordinator = coordinator
        let resolvedSource = store.computer(sourceId)?.id ?? store.computers.first?.id ?? sourceId
        let resolvedCp = initialCheckpoint
            ?? store.computer(resolvedSource)?.lastCheckpoint
            ?? store.checkpoints(of: resolvedSource).last?.id
        self._selectedSourceId = State(initialValue: resolvedSource)
        self._selectedCheckpointId = State(initialValue: resolvedCp)
    }

    private var selectedSource: PeerComputer? {
        store.computer(selectedSourceId)
    }

    private var sourceCheckpoints: [CheckpointNode] {
        store.checkpoints(of: selectedSourceId).reversed()
    }

    private var selectedCheckpointNode: CheckpointNode? {
        guard let selectedCheckpointId else { return nil }
        return sourceCheckpoints.first { $0.id == selectedCheckpointId }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isDirty: Bool {
        !trimmedName.isEmpty
    }

    private var canSubmit: Bool {
        !isBusy && store.connection.isLive && selectedSource != nil && selectedCheckpointId != nil && !trimmedName.isEmpty
    }

    var body: some View {
        let sourceName = selectedSource?.name ?? store.computerName(selectedSourceId)

        SiloDialogShell(
            title: "Fork computer",
            subtitle: nil,
            width: StudioMetrics.dialogFormWidth,
            canScrimDismiss: !isDirty && !isBusy,
            onDismiss: close
        ) {
            VStack(alignment: .leading, spacing: Space.lg) {
                DialogFieldSection("From computer") {
                    SiloMenuButton(
                        title: "Choose source computer",
                        chrome: .bordered,
                        compact: false,
                        items: sourceComputerItems
                    ) {
                        HStack(spacing: Space.sm) {
                            if let selectedSource {
                                ComputerStatusMark(state: selectedSource.state)
                            }
                            Text(sourceName)
                                .studioFont(.mono)
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: Space.sm)
                            StudioIcon("chevron.up.chevron.down", size: .xs)
                                .foregroundStyle(palette.ink3)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .disabled(isBusy || store.computers.isEmpty)
                }

                DialogFieldSection("Checkpoint") {
                    if sourceCheckpoints.isEmpty {
                        DialogNoticeBanner(message: "Save a checkpoint on \(sourceName) before forking.")
                    } else {
                        SiloMenuButton(
                            title: "Choose checkpoint",
                            chrome: .bordered,
                            compact: false,
                            items: checkpointItems
                        ) {
                            HStack(spacing: Space.sm) {
                                Text(checkpointTitle(selectedCheckpointNode))
                                    .studioFont(.mono)
                                    .foregroundStyle(palette.ink)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: Space.sm)
                                StudioIcon("chevron.up.chevron.down", size: .xs)
                                    .foregroundStyle(palette.ink3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .disabled(isBusy)
                    }
                }

                DialogFieldSection("New name") {
                    SiloTextField(
                        placeholder: "e.g. \(sourceName)-try",
                        text: $name,
                        monospaced: true,
                        focusOnAppear: true,
                        onSubmit: submit
                    )
                    .disabled(isBusy)
                }

                if !store.connection.isLive {
                    DialogNoticeBanner(message: "Not connected to Silo's engine. Try again once connected.")
                }

                if let errorMessage {
                    DialogErrorBanner(message: errorMessage)
                }
            }
        } footerLeading: {
            EmptyView()
        } footerActions: {
            SiloButton(title: isBusy ? "Close" : "Cancel", role: .secondary, action: close)
            SiloButton(title: "Fork", role: .primary, isBusy: isBusy, action: submit)
                .disabled(!canSubmit)
        }
        .onChange(of: name) { _, _ in
            if errorMessage != nil { errorMessage = nil }
        }
        .onDisappear {
            dismissToken.isDismissed = true
        }
    }

    private func checkpointTitle(_ node: CheckpointNode?) -> String {
        guard let node else { return "Select checkpoint" }
        if let cpName = node.name, !cpName.isEmpty {
            return "#\(node.id) · \(cpName)"
        }
        return "#\(node.id)"
    }

    private func sourceComputerItems() -> [StudioMenuItem] {
        store.computers.map { peer in
            let cpCount = store.checkpoints(of: peer.id).count
            let subtitle = cpCount == 0
                ? "No checkpoints yet"
                : (cpCount == 1 ? "1 checkpoint" : "\(cpCount) checkpoints")
            return .action(
                title: peer.name,
                subtitle: subtitle,
                checked: peer.id == selectedSourceId,
                disabled: cpCount == 0
            ) {
                selectedSourceId = peer.id
                selectedCheckpointId = peer.lastCheckpoint ?? store.checkpoints(of: peer.id).last?.id
                errorMessage = nil
            }
        }
    }

    private func checkpointItems() -> [StudioMenuItem] {
        sourceCheckpoints.map { node in
            let title = checkpointTitle(node)
            let subtitle = node.isEarlierBranch
                ? "Earlier branch · \(node.trigger.title)"
                : node.trigger.title
            return .action(
                title: title,
                subtitle: subtitle,
                checked: node.id == selectedCheckpointId
            ) {
                selectedCheckpointId = node.id
                errorMessage = nil
            }
        }
    }

    private func close() {
        dismissToken.isDismissed = true
        coordinator.dismissModal()
    }

    private func submit() {
        guard canSubmit, let checkpointId = selectedCheckpointId else { return }
        isBusy = true
        errorMessage = nil
        let targetName = trimmedName
        let source = selectedSourceId
        let token = dismissToken

        Task {
            let result = await store.forkComputer(sourceId: source, checkpointId: checkpointId, name: targetName)
            switch result {
            case .success(let peer):
                guard !token.isDismissed else { return }
                coordinator.dismissModal()
                store.openComputerLive(peer.id)
            case .failure(let message):
                guard !token.isDismissed else { return }
                isBusy = false
                errorMessage = message
            }
        }
    }
}

// MARK: - 3. Save Named Checkpoint Dialog

private struct SaveNamedCheckpointDialog: View {
    let computerId: UInt64
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @State private var name: String = ""
    @State private var isBusy = false
    @State private var errorMessage: String?
    @State private var dismissToken = DialogDismissToken()

    private var isDirty: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSubmit: Bool {
        !isBusy && store.connection.isLive && store.computer(computerId) != nil
    }

    var body: some View {
        SiloDialogShell(
            title: "Save checkpoint",
            subtitle: store.computerName(computerId),
            width: StudioMetrics.dialogFormWidth,
            canScrimDismiss: !isDirty && !isBusy,
            onDismiss: close
        ) {
            VStack(alignment: .leading, spacing: Space.lg) {
                DialogFieldSection("Name (optional)", helper: "Leave empty for a numbered checkpoint.") {
                    SiloTextField(
                        placeholder: "e.g. before oauth",
                        text: $name,
                        focusOnAppear: true,
                        onSubmit: submit
                    )
                    .disabled(isBusy)
                }

                if !store.connection.isLive {
                    DialogNoticeBanner(message: "Not connected to Silo's engine. Try again once connected.")
                }

                if let errorMessage {
                    DialogErrorBanner(message: errorMessage)
                }
            }
        } footerLeading: {
            EmptyView()
        } footerActions: {
            SiloButton(title: isBusy ? "Close" : "Cancel", role: .secondary, action: close)
            SiloButton(title: "Save checkpoint", role: .primary, isBusy: isBusy, action: submit)
                .disabled(!canSubmit)
        }
        .onDisappear {
            dismissToken.isDismissed = true
        }
    }

    private func close() {
        dismissToken.isDismissed = true
        coordinator.dismissModal()
    }

    private func submit() {
        guard canSubmit else { return }
        isBusy = true
        errorMessage = nil
        let targetName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = dismissToken

        Task {
            let result = await store.saveCheckpoint(
                computer: computerId,
                name: targetName.isEmpty ? nil : targetName
            )
            switch result {
            case .success:
                guard !token.isDismissed else { return }
                coordinator.dismissModal()
            case .failure(let message):
                guard !token.isDismissed else { return }
                isBusy = false
                errorMessage = message
            }
        }
    }
}

// MARK: - 4. Add Secret Dialog

private struct AddSecretDialog: View {
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @State private var name: String = ""
    @State private var secretValue: String = ""
    @State private var hostDraft: String = ""
    @State private var hosts: [String] = []
    @State private var isBusy = false
    @State private var errorMessage: String?
    @State private var reenterValuePrompt = false
    @State private var dismissToken = DialogDismissToken()

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedDraft: String {
        hostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isDirty: Bool {
        !trimmedName.isEmpty || !secretValue.isEmpty || !hosts.isEmpty || !trimmedDraft.isEmpty
    }

    private var hasAnyHost: Bool {
        !hosts.isEmpty || !trimmedDraft.isEmpty
    }

    private var canSubmit: Bool {
        !isBusy && store.connection.isLive && !trimmedName.isEmpty && !secretValue.isEmpty && hasAnyHost
    }

    var body: some View {
        SiloDialogShell(
            title: "Add secret",
            subtitle: nil,
            width: StudioMetrics.dialogFormWidth,
            canScrimDismiss: !isDirty && !isBusy,
            onDismiss: close
        ) {
            VStack(alignment: .leading, spacing: Space.lg) {
                DialogFieldSection("Name") {
                    SiloTextField(
                        placeholder: "e.g. github",
                        text: $name,
                        monospaced: true,
                        focusOnAppear: true,
                        onSubmit: submitIfReady
                    )
                    .disabled(isBusy)
                }

                DialogFieldSection(
                    "Value",
                    helper: reenterValuePrompt
                        ? "The value was cleared when sent. Enter it again before retrying."
                        : nil
                ) {
                    SecureSecretField(
                        text: $secretValue,
                        placeholder: reenterValuePrompt ? "Enter secret value again" : "Paste secret value",
                        onSubmit: submitIfReady
                    )
                    .disabled(isBusy)
                }

                DialogFieldSection(
                    "Sent only to",
                    helper: hosts.isEmpty
                        ? "Computers get a placeholder. The value is sent only to these hosts."
                        : nil
                ) {
                    VStack(alignment: .leading, spacing: Space.sm) {
                        HStack(spacing: Space.xs) {
                            SiloTextField(
                                placeholder: "api.github.com",
                                text: $hostDraft,
                                monospaced: true,
                                onSubmit: handleHostReturn
                            )
                            .disabled(isBusy)

                            SiloButton(
                                title: "Add",
                                role: .secondary,
                                size: .regular
                            ) {
                                commitHostDraft()
                            }
                            .disabled(isBusy || trimmedDraft.isEmpty)
                        }

                        if !hosts.isEmpty {
                            DialogChipFlow(spacing: Space.xs) {
                                ForEach(hosts, id: \.self) { host in
                                    SiloFilterChip(title: host) {
                                        removeHost(host)
                                    }
                                    .disabled(isBusy)
                                }
                            }
                            .studioAnimation(.tactile, value: hosts)
                        }
                    }
                }

                if !store.connection.isLive {
                    DialogNoticeBanner(message: "Not connected to Silo's engine. Try again once connected.")
                }

                if let errorMessage {
                    DialogErrorBanner(message: errorMessage)
                }
            }
        } footerLeading: {
            EmptyView()
        } footerActions: {
            SiloButton(title: isBusy ? "Close" : "Cancel", role: .secondary, action: close)
            SiloButton(title: "Add secret", role: .primary, isBusy: isBusy, action: submit)
                .disabled(!canSubmit)
        }
        .onChange(of: name) { _, _ in
            if errorMessage != nil { errorMessage = nil }
        }
        .onChange(of: secretValue) { _, newValue in
            if !newValue.isEmpty {
                reenterValuePrompt = false
                if errorMessage != nil { errorMessage = nil }
            }
        }
        .onDisappear {
            secretValue = ""
            dismissToken.isDismissed = true
        }
    }

    private func handleHostReturn() {
        // Return in the host input commits a chip first before submitting the form.
        if !trimmedDraft.isEmpty {
            commitHostDraft()
        } else {
            submitIfReady()
        }
    }

    private func commitHostDraft() {
        let pieces = hostDraft
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { normalizeHost(String($0)) }
            .filter { !$0.isEmpty }
        guard !pieces.isEmpty else {
            hostDraft = ""
            return
        }
        for host in pieces where !hosts.contains(host) {
            hosts.append(host)
        }
        hostDraft = ""
        errorMessage = nil
    }

    private func normalizeHost(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["https://", "http://"] {
            if value.hasPrefix(prefix) {
                value.removeFirst(prefix.count)
            }
        }
        if let slash = value.firstIndex(of: "/") {
            value = String(value[..<slash])
        }
        return value
    }

    private func removeHost(_ host: String) {
        hosts.removeAll { $0 == host }
    }

    private func submitIfReady() {
        if canSubmit {
            submit()
        }
    }

    private func close() {
        secretValue = ""
        dismissToken.isDismissed = true
        coordinator.dismissModal()
    }

    private func submit() {
        if !trimmedDraft.isEmpty {
            commitHostDraft()
        }
        guard !isBusy, store.connection.isLive else { return }
        guard !trimmedName.isEmpty else {
            errorMessage = "Enter a name for the secret."
            return
        }
        guard !secretValue.isEmpty else {
            errorMessage = "Enter a value for the secret."
            return
        }
        guard !hosts.isEmpty else {
            errorMessage = "A secret needs at least one host under Sent only to."
            return
        }

        isBusy = true
        errorMessage = nil
        let targetName = trimmedName
        let targetHosts = hosts
        let token = dismissToken

        // Wipe the secret from view state immediately on send.
        secretValue = ""

        Task {
            let result = await store.addSecret(name: targetName, hosts: targetHosts)
            switch result {
            case .success:
                guard !token.isDismissed else { return }
                coordinator.dismissModal()
            case .failure(let message):
                guard !token.isDismissed else { return }
                isBusy = false
                errorMessage = message
                reenterValuePrompt = true
            }
        }
    }
}

/// Wrapping horizontal layout for host chips in `AddSecretDialog`.
private struct DialogChipFlow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: proposal.width ?? x, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + spacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

// MARK: - 5. Destructive Confirmation Dialog + AppKit KeyFocusSink

private struct ConfirmDialog: View {
    let intent: DestructiveIntent
    let historyEpoch: UInt64
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @State private var isBusy = false
    @State private var errorMessage: String?
    @State private var dismissToken = DialogDismissToken()

    @Environment(\.palette) private var palette

    private var isStale: Bool {
        historyEpoch != store.historyEpoch
    }

    private var canConfirm: Bool {
        !isBusy && !isStale && store.connection.isLive
    }

    var body: some View {
        SiloDialogShell(
            title: intent.title,
            subtitle: nil,
            width: StudioMetrics.dialogConfirmWidth,
            canScrimDismiss: !isBusy,
            onDismiss: close
        ) {
            VStack(alignment: .leading, spacing: Space.md) {
                Text(intent.consequence)
                    .studioFont(.body)
                    .foregroundStyle(palette.ink2)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)

                if isStale {
                    DialogNoticeBanner(message: "The engine's state was rebuilt since this opened. Nothing changed.")
                } else if !store.connection.isLive {
                    DialogNoticeBanner(message: "Not connected to Silo's engine. Try again once connected.")
                }

                if let errorMessage {
                    DialogErrorBanner(message: errorMessage)
                }
            }
            .background {
                ConfirmKeyFocusSink(
                    onConfirm: {
                        if canConfirm { confirm() }
                    },
                    onCancel: close
                )
            }
        } footerLeading: {
            if canConfirm {
                HStack(spacing: Space.xs) {
                    SiloKeycap(text: "⌘↩")
                    Text("to confirm")
                        .studioFont(.meta)
                        .foregroundStyle(palette.ink3)
                }
            }
        } footerActions: {
            SiloButton(title: isBusy ? "Close" : "Cancel", role: .secondary, action: close)
            SiloButton(title: intent.verbTitle, role: .destructive, isBusy: isBusy, action: confirm)
                .disabled(!canConfirm)
        }
        .onDisappear {
            dismissToken.isDismissed = true
        }
    }

    private func close() {
        dismissToken.isDismissed = true
        coordinator.dismissModal()
    }

    private func confirm() {
        guard canConfirm else { return }
        isBusy = true
        errorMessage = nil
        let token = dismissToken
        let confirmed = ConfirmedDestructiveAction(
            confirmedByDialog: intent,
            historyEpoch: historyEpoch
        )

        Task {
            let result = await store.executeDestructive(confirmed)
            switch result {
            case .success:
                guard !token.isDismissed else { return }
                coordinator.dismissModal()
            case .failure(let message):
                guard !token.isDismissed else { return }
                isBusy = false
                errorMessage = message
            }
        }
    }
}

/// Real AppKit responder mounted by `ConfirmDialog` so keys never leak to the background stage.
///
/// Bare `Return` is swallowed so accidental Enter never triggers Stop/Restore/Drop/Delete;
/// `⌘↩` confirms and `Esc` cancels.
private struct ConfirmKeyFocusSink: NSViewRepresentable {
    let onConfirm: @MainActor () -> Void
    let onCancel: @MainActor () -> Void

    func makeNSView(context: Context) -> ConfirmKeyFocusSinkView {
        let view = ConfirmKeyFocusSinkView()
        view.setAccessibilityElement(false)
        view.onConfirm = onConfirm
        view.onCancel = onCancel
        return view
    }

    func updateNSView(_ view: ConfirmKeyFocusSinkView, context: Context) {
        view.onConfirm = onConfirm
        view.onCancel = onCancel
    }
}

final class ConfirmKeyFocusSinkView: NSView {
    var onConfirm: (@MainActor () -> Void)?
    var onCancel: (@MainActor () -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        Task { @MainActor [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self || window?.isKeyWindow == true else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if (event.keyCode == 36 || event.keyCode == 76) && mods == .command {
            onConfirm?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53 && mods.isEmpty {
            onCancel?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if mods == .command {
                onConfirm?()
            }
            // Swallow bare Return silently so destructive actions require ⌘↩ or click.
            return
        }
        if mods.isEmpty {
            return
        }
        super.keyDown(with: event)
    }
}
