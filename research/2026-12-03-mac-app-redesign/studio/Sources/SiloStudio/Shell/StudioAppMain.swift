import AppKit
import SwiftUI

// MARK: - Entry Point (Interactive App + Headless --snapshot-dir Capture)

@main
@MainActor
public enum SiloStudioMain {
    public static func main() {
        if let snapshotDir = parseSnapshotDirectory(from: CommandLine.arguments) {
            StudioSnapshotRunner.run(outputDirectory: snapshotDir)
        } else {
            SiloStudioApp.main()
        }
    }

    private static func parseSnapshotDirectory(from arguments: [String]) -> String? {
        var idx = 1
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--snapshot-dir", idx + 1 < arguments.count {
                return arguments[idx + 1]
            }
            if arg.hasPrefix("--snapshot-dir=") {
                let value = String(arg.dropFirst("--snapshot-dir=".count))
                return value.isEmpty ? nil : value
            }
            idx += 1
        }
        return nil
    }
}

// MARK: - Interactive SwiftUI Application

public struct SiloStudioApp: App {
    @NSApplicationDelegateAdaptor(StudioAppDelegate.self) private var appDelegate

    @State private var store = StudioStore(preset: .richFleet)
    @State private var coordinator = PresentationCoordinator()
    @State private var appearanceOverride: StudioAppearanceChoice = .system
    @State private var windowHolder = StudioWindowHolder()

    public init() {}

    public var body: some Scene {
        Window("Silo", id: "main") {
            StudioRootStage(
                store: store,
                coordinator: coordinator,
                appearanceOverride: $appearanceOverride
            )
            .frame(
                minWidth: StudioMetrics.windowMinSize.width,
                minHeight: StudioMetrics.windowMinSize.height
            )
            .background {
                WindowChromeAccessor(
                    store: store,
                    coordinator: coordinator,
                    appearanceOverride: appearanceOverride,
                    windowHolder: windowHolder
                )
            }
        }
        .defaultSize(
            width: StudioMetrics.windowDefaultSize.width,
            height: StudioMetrics.windowDefaultSize.height
        )
        .windowStyle(.hiddenTitleBar)
        .commands {
            appSettingsCommands
            fileCommands
            viewCommands
            goCommands
            computerCommands
            studioCommands
        }
    }

    // MARK: - App Settings (⌘,)

    @CommandsBuilder
    private var appSettingsCommands: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Computer Settings…") {
                if case .computerSettings = store.route {
                    store.closeComputerSettings()
                } else if let id = store.activeComputerId {
                    store.openComputerSettings(id)
                }
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(isStageBlocked || store.activeComputerId == nil)
        }
    }

    // MARK: - File Menu

    @CommandsBuilder
    private var fileCommands: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Computer…") {
                coordinator.openDialog(.newComputer)
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(isStageBlocked || !store.connection.isLive)

            Button("Fork Computer…") {
                if let targetId = defaultForkSourceId {
                    let cp = store.scope(of: targetId).receiptSpan?.to ?? store.computer(targetId)?.lastCheckpoint
                    coordinator.openDialog(.forkComputer(sourceId: targetId, initialCheckpoint: cp))
                }
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(isStageBlocked || !store.connection.isLive || defaultForkSourceId == nil)

            Divider()

            Button("Save Checkpoint") {
                if let id = store.activeComputerId {
                    Task { _ = await store.saveCheckpoint(computer: id) }
                }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(isStageBlocked || !canSaveCheckpoint)

            Button("Save Named Checkpoint…") {
                if let id = store.activeComputerId {
                    coordinator.openDialog(.saveNamedCheckpoint(computerId: id))
                }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(isStageBlocked || !canSaveCheckpoint)

            Divider()

            Button("Copy Receipt Markdown") {
                if let id = store.activeComputerId {
                    Task { await store.copyReceiptMarkdown(computer: id) }
                }
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(isStageBlocked || !isActiveComputerInReceipt)

            Button("Export Receipt…") {
                if let id = store.activeComputerId {
                    StudioReceiptExporter.exportMarkdown(
                        computerId: id,
                        store: store,
                        coordinator: coordinator
                    )
                }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(isStageBlocked || !isActiveComputerInReceipt)
        }
    }

    // MARK: - View Menu

    @CommandsBuilder
    private var viewCommands: some Commands {
        CommandGroup(replacing: .sidebar) {
            Button(coordinator.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") {
                withStudioAnimation(.move) {
                    coordinator.toggleSidebar()
                }
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(isStageBlocked)

            Button(coordinator.recordInspectorVisible ? "Hide Inspector" : "Show Inspector") {
                withStudioAnimation(.move) {
                    coordinator.toggleRecordInspector()
                }
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(isStageBlocked || !isActiveComputerOnRecord)

            Divider()

            Button("Filter…") {
                if store.route == .overview && store.overviewMode == .history {
                    coordinator.openPalette(.historyFilter)
                } else if let id = store.activeComputerId, store.lens(of: id) == .record {
                    coordinator.openPalette(.recordFilter(id))
                }
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(isStageBlocked || !canFilterActiveView)

            Button("Search") {
                coordinator.focusSearch(for: store)
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(isStageBlocked || !canSearchActiveView)

            Button("Next Gap") {
                if let id = store.activeComputerId {
                    store.jumpToNextGap(computer: id, forward: true)
                }
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(isStageBlocked || store.activeComputerId == nil)

            Button("Previous Gap") {
                if let id = store.activeComputerId {
                    store.jumpToNextGap(computer: id, forward: false)
                }
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(isStageBlocked || store.activeComputerId == nil)

            Divider()

            Button("Fit Timeline") {
                withStudioAnimation(.move) {
                    coordinator.timelineZoomScale = 1.0
                    coordinator.spineZoomScale = 1.0
                }
            }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(isStageBlocked)

            Divider()

            Menu("Appearance") {
                ForEach(StudioAppearanceChoice.allCases) { choice in
                    Toggle(
                        choice.title,
                        isOn: Binding(
                            get: { appearanceOverride == choice },
                            set: { if $0 { appearanceOverride = choice } }
                        )
                    )
                }
            }
        }
    }

    // MARK: - Go Menu

    @CommandsBuilder
    private var goCommands: some Commands {
        CommandMenu("Go") {
            Button("Command Palette…") {
                coordinator.togglePalette(.command)
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(isDialogOrPanelOpen)

            Divider()

            Button("Back") {
                store.goBack()
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
            .disabled(isStageBlocked || !store.canGoBack)

            Button("Forward") {
                store.goForward()
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
            .disabled(isStageBlocked || !store.canGoForward)

            Divider()

            Button("Overview") {
                store.showOverview(.timeline)
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(isStageBlocked)

            Button("History") {
                store.showOverview(.history)
            }
            .disabled(isStageBlocked)

            Button("Secrets") {
                store.showSecrets()
            }
            .disabled(isStageBlocked)

            if !store.computers.isEmpty {
                Divider()

                ForEach(Array(store.computers.prefix(8).enumerated()), id: \.element.id) { index, peer in
                    Button(peer.name) {
                        store.selectComputer(peer.id)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 2)")), modifiers: .command)
                    .disabled(isStageBlocked)
                }
            }

            Divider()

            Button("Previous Computer") {
                stepPeer(delta: -1)
            }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(isStageBlocked || store.computers.isEmpty)

            Button("Next Computer") {
                stepPeer(delta: 1)
            }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(isStageBlocked || store.computers.isEmpty)

            Button("Previous Checkpoint") {
                if let id = store.activeComputerId {
                    store.stepCheckpoint(computer: id, delta: -1)
                }
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            .disabled(isStageBlocked || store.activeComputerId == nil)

            Button("Next Checkpoint") {
                if let id = store.activeComputerId {
                    store.stepCheckpoint(computer: id, delta: 1)
                }
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            .disabled(isStageBlocked || store.activeComputerId == nil)

            Button("Return to Live") {
                if let id = store.activeComputerId {
                    store.returnToLive(computer: id)
                }
            }
            .keyboardShortcut("l", modifiers: .command)
            .disabled(isStageBlocked || !isActiveComputerInReceipt)

            Divider()

            Button("Reconnect Now") {
                Task { await store.reconnectNow() }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(isStageBlocked || store.connection.isLive)
        }
    }

    // MARK: - Computer Menu

    @CommandsBuilder
    private var computerCommands: some Commands {
        CommandMenu("Computer") {
            let peer = activePeer
            let busy = peer.map { store.busyComputerIds.contains($0.id) } ?? false
            let canMutate = !isStageBlocked
                && peer != nil
                && store.connection.isLive
                && !busy
                && !(peer?.state.isTransitional ?? true)

            Button("Start") {
                if let peer { Task { await store.startComputer(peer.id) } }
            }
            .disabled(!(canMutate && peer?.state == .stopped))

            Button("Pause") {
                if let peer { Task { await store.pauseComputer(peer.id) } }
            }
            .disabled(!(canMutate && peer?.state == .running))

            Button("Resume") {
                if let peer { Task { await store.resumeComputer(peer.id) } }
            }
            .disabled(!(canMutate && peer?.state == .paused))

            Button("Stop…") {
                if let peer {
                    coordinator.requestDestructive(.stopComputer(id: peer.id, name: peer.name), store: store)
                }
            }
            .disabled(!(canMutate && (peer?.state.canStop ?? false)))

            Divider()

            Menu("Network Mode") {
                ForEach(NetworkMode.allCases) { mode in
                    Toggle(
                        isOn: Binding(
                            get: { peer?.networkMode == mode },
                            set: { isSelected in
                                guard isSelected, let peer else { return }
                                Task { await store.setNetworkMode(computer: peer.id, mode: mode) }
                            }
                        )
                    ) {
                        Text(mode.title)
                        Text(mode.summary)
                    }
                    .disabled(isStageBlocked || peer == nil || !store.connection.isLive || busy)
                }
            }
            .disabled(isStageBlocked || peer == nil)

            Button("Copy SSH Command") {
                if let peer { Task { await store.copySSH(computer: peer.id) } }
            }
            .disabled(isStageBlocked || peer == nil)

            Button("Verify Record") {
                if let peer { Task { await store.verifyRecord(computer: peer.id) } }
            }
            .disabled(isStageBlocked || peer == nil || !store.connection.isLive)

            Divider()

            Button("Drop…") {
                if let peer {
                    coordinator.requestDestructive(.dropComputer(id: peer.id, name: peer.name), store: store)
                }
            }
            .disabled(isStageBlocked || peer == nil || !store.connection.isLive || busy)
        }
    }

    // MARK: - Studio Menu

    @CommandsBuilder
    private var studioCommands: some Commands {
        CommandMenu("Studio") {
            Menu("Presets") {
                ForEach(StudioPreset.allCases) { preset in
                    Toggle(
                        preset.title,
                        isOn: Binding(
                            get: { store.preset == preset },
                            set: { _ in
                                coordinator.dismissModal()
                                store.loadPreset(preset)
                            }
                        )
                    )
                }
            }

            Menu("Simulated Latency") {
                ForEach(SimulatedLatency.allCases) { latency in
                    Toggle(
                        latency.title,
                        isOn: Binding(
                            get: { store.simulatedLatency == latency },
                            set: { if $0 { store.simulatedLatency = latency } }
                        )
                    )
                }
            }

            Divider()

            Button("Resize Window to 960 × 620") {
                windowHolder.resize(to: StudioMetrics.windowMinSize)
            }

            Button("Resize Window to 1280 × 780") {
                windowHolder.resize(to: StudioMetrics.windowDefaultSize)
            }

            Divider()

            if store.connection.isLive {
                Button("Simulate Disconnect") {
                    store.simulateDisconnect()
                }
            } else {
                Button("Reconnect Now") {
                    Task { await store.reconnectNow() }
                }
            }

            Divider()

            Button("Trigger Undo Toast Demo") {
                if let first = store.computers.first {
                    store.pushToast(
                        .success,
                        "Allowed api.stripe.com on \(first.name).",
                        undoTitle: "Undo",
                        undoAction: .revokeHost(computer: first.id, host: "api.stripe.com")
                    )
                } else {
                    store.pushToast(.info, "Create a computer first to try an Undo notice.")
                }
            }
        }
    }

    // MARK: - Command Enablement Helpers

    private var isStageBlocked: Bool {
        !coordinator.isStageInteractive
    }

    private var isDialogOrPanelOpen: Bool {
        if case .dialog = coordinator.modal { return true }
        return coordinator.isSystemPanelActive
    }

    private var activePeer: PeerComputer? {
        store.activeComputerId.flatMap { store.computer($0) }
    }

    private var defaultForkSourceId: UInt64? {
        if let id = store.activeComputerId, !store.checkpoints(of: id).isEmpty {
            return id
        }
        return store.computers.first { !store.checkpoints(of: $0.id).isEmpty }?.id
    }

    private var isActiveComputerInReceipt: Bool {
        guard let id = store.activeComputerId else { return false }
        return !store.scope(of: id).isLive
    }

    private var isActiveComputerOnRecord: Bool {
        guard case .computer(let id) = store.route else { return false }
        return store.lens(of: id) == .record
    }

    private var canSaveCheckpoint: Bool {
        guard let id = store.activeComputerId else { return false }
        return store.connection.isLive
            && store.scope(of: id).isLive
            && !store.busyComputerIds.contains(id)
    }

    private var canFilterActiveView: Bool {
        if store.route == .overview && store.overviewMode == .history { return true }
        if case .computer(let id) = store.route, store.lens(of: id) == .record { return true }
        return false
    }

    private var canSearchActiveView: Bool {
        switch store.route {
        case .overview: store.overviewMode == .history
        case .computer: true
        case .computerSettings, .secrets: false
        }
    }

    private func stepPeer(delta: Int) {
        let peers = store.computers
        guard !peers.isEmpty else { return }
        if let activeId = store.activeComputerId,
           let idx = peers.firstIndex(where: { $0.id == activeId }) {
            let nextIdx = (idx + delta + peers.count) % peers.count
            store.selectComputer(peers[nextIdx].id)
        } else {
            let target = delta > 0 ? peers.first! : peers.last!
            store.selectComputer(target.id)
        }
    }
}

// MARK: - App Delegate

@MainActor
public final class StudioAppDelegate: NSObject, NSApplicationDelegate {
    public func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        KeyboardFocusTracker.shared.install()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

// MARK: - Window Holder & Chrome Accessor

@MainActor
private final class StudioWindowHolder {
    weak var window: NSWindow?

    func resize(to size: CGSize) {
        guard let window else { return }
        var frame = window.frame
        let targetFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
        // Keep the top-leading corner anchored while resizing.
        let topY = frame.maxY
        frame.size = targetFrameSize
        frame.origin.y = topY - targetFrameSize.height
        window.setFrame(frame, display: true, animate: true)
    }
}

private struct WindowChromeAccessor: NSViewRepresentable {
    let store: StudioStore
    let coordinator: PresentationCoordinator
    let appearanceOverride: StudioAppearanceChoice
    let windowHolder: StudioWindowHolder

    func makeCoordinator() -> Observer {
        Observer()
    }

    func makeNSView(context: Context) -> WindowChromeProbeView {
        let view = WindowChromeProbeView()
        let observer = context.coordinator
        let initialAppearance = appearanceOverride
        view.setAccessibilityElement(false)
        view.onAttach = { [weak store, weak coordinator, weak windowHolder] window in
            guard let store, let coordinator else { return }
            windowHolder?.window = window
            observer.attach(
                window: window,
                store: store,
                coordinator: coordinator,
                appearance: initialAppearance
            )
        }
        return view
    }

    func updateNSView(_ view: WindowChromeProbeView, context: Context) {
        context.coordinator.applyAppearance(appearanceOverride)
        if let window = view.window {
            windowHolder.window = window
            context.coordinator.measureWindow(window, coordinator: coordinator)
        }
    }

    static func dismantleNSView(_ view: WindowChromeProbeView, coordinator: Observer) {
        view.onAttach = nil
        coordinator.detach()
    }

    @MainActor
    final class Observer {
        private weak var attachedWindow: NSWindow?
        private var tokens: [NSObjectProtocol] = []

        func attach(
            window: NSWindow,
            store: StudioStore,
            coordinator: PresentationCoordinator,
            appearance: StudioAppearanceChoice
        ) {
            if attachedWindow === window {
                applyAppearance(appearance)
                measureWindow(window, coordinator: coordinator)
                return
            }

            detach()
            attachedWindow = window

            NSWindow.allowsAutomaticWindowTabbing = false
            window.tabbingMode = .disallowed
            window.minSize = StudioMetrics.windowMinSize
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            window.isMovableByWindowBackground = false
            window.appearance = appearance.nsAppearance

            StudioMenuTracking.onChange = { [weak coordinator] isOpen in
                coordinator?.isSystemPanelActive = isOpen
            }
            KeyboardFocusTracker.shared.install()
            coordinator.attach(window: window, store: store)

            measureWindow(window, coordinator: coordinator)

            let names: [Notification.Name] = [
                NSWindow.didResizeNotification,
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification,
                NSWindow.didChangeBackingPropertiesNotification,
            ]
            for name in names {
                let token = NotificationCenter.default.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self, weak window, weak coordinator] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window, let coordinator else { return }
                        self.measureWindow(window, coordinator: coordinator)
                    }
                }
                tokens.append(token)
            }
        }

        func applyAppearance(_ appearance: StudioAppearanceChoice) {
            attachedWindow?.appearance = appearance.nsAppearance
        }

        func measureWindow(_ window: NSWindow, coordinator: PresentationCoordinator) {
            let width = window.contentLayoutRect.width
            if abs(coordinator.windowWidth - width) > 0.5 {
                coordinator.windowWidth = width
            }

            let fullScreen = window.styleMask.contains(.fullScreen)
            if coordinator.isFullScreen != fullScreen {
                coordinator.isFullScreen = fullScreen
            }

            let inset: CGFloat
            if fullScreen {
                inset = 0
            } else if let zoom = window.standardWindowButton(.zoomButton) {
                let rectInWindow = zoom.convert(zoom.bounds, to: nil)
                let measured = rectInWindow.maxX + 12
                inset = measured > 40 ? measured : 78
            } else {
                inset = 78
            }

            if abs(coordinator.trafficLightTrailingInset - inset) > 0.5 {
                coordinator.trafficLightTrailingInset = inset
            }
        }

        func detach() {
            for token in tokens {
                NotificationCenter.default.removeObserver(token)
            }
            tokens.removeAll()
            attachedWindow = nil
        }
    }
}

final class WindowChromeProbeView: NSView {
    var onAttach: (@MainActor (NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        onAttach?(window)
    }
}

// MARK: - Headless Retina 2x Snapshot Runner (--snapshot-dir)

@MainActor
private enum StudioSnapshotRunner {
    private static var activeDelegate: SnapshotAppDelegate?

    struct Spec {
        let filename: String
        let size: CGSize
        let appearance: StudioAppearanceChoice
        let preset: StudioPreset
        let configure: @MainActor (StudioStore, PresentationCoordinator) -> Void
    }

    static func run(outputDirectory: String) {
        let app = NSApplication.shared
        NSWindow.allowsAutomaticWindowTabbing = false
        app.setActivationPolicy(.accessory)

        let delegate = SnapshotAppDelegate(outputDirectory: outputDirectory)
        activeDelegate = delegate
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    private final class SnapshotWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    @MainActor
    final class SnapshotAppDelegate: NSObject, NSApplicationDelegate {
        let outputDirectory: String

        init(outputDirectory: String) {
            self.outputDirectory = outputDirectory
        }

        func applicationDidFinishLaunching(_ notification: Notification) {
            Task { @MainActor in
                await captureAll(into: outputDirectory)
                NSApp.terminate(nil)
            }
        }

        private func captureAll(into directory: String) async {
            let fm = FileManager.default
            do {
                try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
            } catch {
                fputs("SiloStudio snapshot error: failed to create \(directory): \(error)\n", stderr)
                return
            }

            let specs = allSpecs()
            for (index, spec) in specs.enumerated() {
                let url = URL(fileURLWithPath: directory).appendingPathComponent(spec.filename)
                let ok = await capture(spec: spec, to: url)
                let status = ok ? "OK" : "FAIL"
                print("[\(index + 1)/\(specs.count)] \(status) \(spec.filename)")
                fflush(stdout)
            }
        }

        private static let pinnedNow = Date(timeIntervalSince1970: 1796342400)

        private func capture(spec: Spec, to url: URL) async -> Bool {
            let store = StudioStore(preset: spec.preset, now: Self.pinnedNow)
            let coordinator = PresentationCoordinator()
            coordinator.windowWidth = spec.size.width
            coordinator.isFullScreen = false
            coordinator.trafficLightTrailingInset = 78
            coordinator.sidebarVisible = true
            spec.configure(store, coordinator)

            let scheme: ColorScheme = spec.appearance == .light ? .light : .dark
            let palette = StudioPalette(scheme: scheme)

            let rootView = StudioRootStage(
                store: store,
                coordinator: coordinator,
                appearanceOverride: .constant(spec.appearance)
            )
            .frame(width: spec.size.width, height: spec.size.height)
            .environment(\.displayScale, 2.0)

            let window = SnapshotWindow(
                contentRect: NSRect(
                    x: -spec.size.width - 400,
                    y: 100,
                    width: spec.size.width,
                    height: spec.size.height
                ),
                styleMask: [.borderless, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = spec.appearance.nsAppearance
            window.isOpaque = true
            window.hasShadow = false
            window.backgroundColor = palette.nsCanvas

            let hostingView = NSHostingView(rootView: rootView)
            hostingView.frame = NSRect(origin: .zero, size: spec.size)
            hostingView.wantsLayer = true
            hostingView.appearance = spec.appearance.nsAppearance
            window.contentView = hostingView
            window.setContentSize(spec.size)

            // Realize offscreen window so SwiftUI and AppKit NSTableView/NSTextField lay out fully.
            window.orderBack(nil)
            window.layoutIfNeeded()
            hostingView.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(180))

            window.layoutIfNeeded()
            hostingView.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(70))

            let pixelWidth = Int(spec.size.width * 2)
            let pixelHeight = Int(spec.size.height * 2)
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelWidth,
                pixelsHigh: pixelHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                window.orderOut(nil)
                window.close()
                return false
            }
            rep.size = spec.size

            hostingView.cacheDisplay(in: hostingView.bounds, to: rep)

            window.orderOut(nil)
            window.close()

            guard hasNonEmptyBitmap(rep) else {
                fputs("SiloStudio snapshot error: empty bitmap for \(spec.filename)\n", stderr)
                return false
            }

            let outputRep = rep.retagging(with: .sRGB) ?? rep
            guard let pngData = outputRep.representation(using: .png, properties: [:]) else {
                return false
            }

            do {
                try pngData.write(to: url, options: .atomic)
                return true
            } catch {
                fputs("SiloStudio snapshot error writing \(url.path): \(error)\n", stderr)
                return false
            }
        }

        private func hasNonEmptyBitmap(_ rep: NSBitmapImageRep) -> Bool {
            guard let data = rep.bitmapData else { return false }
            let byteCount = rep.bytesPerRow * rep.pixelsHigh
            guard byteCount > 0 else { return false }
            let buffer = UnsafeBufferPointer(start: data, count: byteCount)
            for byte in buffer where byte != 0 {
                return true
            }
            return false
        }

        private func allSpecs() -> [Spec] {
            let full = CGSize(width: 1280, height: 780)
            let compact = CGSize(width: 960, height: 620)

            return [
                Spec(
                    filename: "01-overview-timeline-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, _ in
                    store.showOverview(.timeline)
                },
                Spec(
                    filename: "02-overview-timeline-light-1280.png",
                    size: full,
                    appearance: .light,
                    preset: .richFleet
                ) { store, _ in
                    store.showOverview(.timeline)
                },
                Spec(
                    filename: "03-overview-history-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, _ in
                    store.showOverview(.history)
                },
                Spec(
                    filename: "04-workspace-live-record-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, coordinator in
                    store.openComputerLive(1)
                    store.selectLens(.record, computer: 1)
                    store.selectedRecordIdByComputer[1] = "r-107"
                    coordinator.recordInspectorVisible = true
                },
                Spec(
                    filename: "05-workspace-receipt-record-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, coordinator in
                    store.openReceipt(computer: 2, span: ReceiptSpan(from: 12, to: 23))
                    store.selectLens(.record, computer: 2)
                    coordinator.recordInspectorVisible = true
                },
                Spec(
                    filename: "06-workspace-receipt-960.png",
                    size: compact,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, coordinator in
                    store.openReceipt(computer: 2, span: ReceiptSpan(from: 12, to: 23))
                    store.selectLens(.record, computer: 2)
                    coordinator.sidebarVisible = true
                    coordinator.recordInspectorVisible = false
                },
                Spec(
                    filename: "07-workspace-diff-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, _ in
                    store.openComputerLive(1)
                    store.selectLens(.diff, computer: 1)
                    store.selectedDiffPathByComputer[1] = "src/auth/oauth_token.rs"
                },
                Spec(
                    filename: "08-workspace-network-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, _ in
                    store.openComputerLive(1)
                    store.selectLens(.network, computer: 1)
                },
                Spec(
                    filename: "09-workspace-traffic-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, _ in
                    store.openComputerLive(1)
                    store.selectLens(.traffic, computer: 1)
                    store.selectedTrafficIdByComputer[1] = "r-101"
                },
                Spec(
                    filename: "10-workspace-audit-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, _ in
                    store.openComputerLive(1)
                    store.selectLens(.audit, computer: 1)
                },
                Spec(
                    filename: "11-computer-settings-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, _ in
                    store.openComputerSettings(1)
                },
                Spec(
                    filename: "12-secrets-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, _ in
                    store.selectedSecretId = 1
                    store.showSecrets()
                },
                Spec(
                    filename: "13-command-palette-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, coordinator in
                    store.openComputerLive(1)
                    store.selectLens(.record, computer: 1)
                    coordinator.openPalette(.command)
                },
                Spec(
                    filename: "14-filter-mode-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, coordinator in
                    store.openComputerLive(1)
                    store.selectLens(.record, computer: 1)
                    store.recordDomainsByComputer[1] = [.tool]
                    coordinator.openPalette(.recordFilter(1))
                },
                Spec(
                    filename: "15-confirm-dialog-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .richFleet
                ) { store, coordinator in
                    store.openReceipt(computer: 2, span: ReceiptSpan(from: 12, to: 23))
                    store.selectLens(.record, computer: 2)
                    coordinator.requestDestructive(
                        .restoreCheckpoint(computerId: 2, computerName: "fix-auth", checkpoint: 23),
                        store: store
                    )
                },
                Spec(
                    filename: "16-offline-waiting-dark-1280.png",
                    size: full,
                    appearance: .dark,
                    preset: .offline
                ) { _, _ in },
                Spec(
                    filename: "17-workspace-live-record-light-1280.png",
                    size: full,
                    appearance: .light,
                    preset: .richFleet
                ) { store, coordinator in
                    store.openComputerLive(1)
                    store.selectLens(.record, computer: 1)
                    store.selectedRecordIdByComputer[1] = "r-107"
                    coordinator.recordInspectorVisible = true
                },
                Spec(
                    filename: "18-workspace-receipt-light-1280.png",
                    size: full,
                    appearance: .light,
                    preset: .richFleet
                ) { store, coordinator in
                    store.openReceipt(computer: 2, span: ReceiptSpan(from: 12, to: 23))
                    store.selectLens(.record, computer: 2)
                    coordinator.recordInspectorVisible = true
                },
                Spec(
                    filename: "19-computer-settings-light-1280.png",
                    size: full,
                    appearance: .light,
                    preset: .richFleet
                ) { store, _ in
                    store.openComputerSettings(1)
                },
                Spec(
                    filename: "20-confirm-dialog-light-1280.png",
                    size: full,
                    appearance: .light,
                    preset: .richFleet
                ) { store, coordinator in
                    store.openReceipt(computer: 2, span: ReceiptSpan(from: 12, to: 23))
                    store.selectLens(.record, computer: 2)
                    coordinator.requestDestructive(
                        .restoreCheckpoint(computerId: 2, computerName: "fix-auth", checkpoint: 23),
                        store: store
                    )
                },
            ]
        }
    }
}
