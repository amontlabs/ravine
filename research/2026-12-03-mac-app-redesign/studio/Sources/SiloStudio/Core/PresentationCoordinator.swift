import AppKit
import Foundation
import Observation

// MARK: - Surface Ownership (S3 & S4)

public enum PaletteMode: Equatable, Sendable {
    case command
    case peerTarget(UInt64)
    case historyFilter
    case recordFilter(UInt64)
}

public enum DialogRoute: Equatable, Sendable {
    case newComputer
    case forkComputer(sourceId: UInt64, initialCheckpoint: UInt64?)
    case saveNamedCheckpoint(computerId: UInt64)
    case addSecret
    case confirm(DestructiveIntent, historyEpoch: UInt64)
}

public enum ActiveModal: Equatable, Sendable {
    case none
    case palette(PaletteMode)
    case dialog(DialogRoute)
}

/// Single window-level presentation, focus, G-chord, and Escape unwind coordinator.
@MainActor @Observable
public final class PresentationCoordinator {
    // Persistent Layout State
    public var sidebarVisible: Bool = true
    public var sidebarWidth: CGFloat = 204
    public var recordInspectorVisible: Bool = true
    public var recordInspectorWidth: CGFloat = 376
    public var searchBarActive: Bool = false
    public var searchFocusTrigger: Int = 0
    public var isSystemPanelActive: Bool = false
    public var windowWidth: CGFloat = 1280
    public var isFullScreen: Bool = false
    public var trafficLightTrailingInset: CGFloat = 78
    public var timelineZoomScale: CGFloat = 1.0
    public var spineZoomScale: CGFloat = 1.0

    // Modal Ownership (max 1 of Palette or Dialog)
    public private(set) var modal: ActiveModal = .none
    public var activeDragCancel: (() -> Void)?
    public var timelineAnchorCancel: (() -> Void)?

    // G-chord State Machine
    public private(set) var awaitingGChord: Bool = false
    @ObservationIgnored private var gChordTask: Task<Void, Never>?

    // Weak unwrapped firstResponder saved before opening S3/S4
    @ObservationIgnored private weak var savedResponder: NSView?
    @ObservationIgnored private weak var mainWindow: NSWindow?
    @ObservationIgnored private var keyMonitor: Any?

    public init() {}

    public func attach(window: NSWindow, store: StudioStore) {
        mainWindow = window
        installKeyMonitor(store: store)
    }

    public var isStageInteractive: Bool {
        modal == .none && !isSystemPanelActive
    }

    // MARK: - Modal Control

    public func openPalette(_ mode: PaletteMode = .command) {
        guard !isSystemPanelActive else { return }
        if case .dialog = modal { return }
        if modal == .none { saveCurrentResponder() }
        cancelGChord()
        modal = .palette(mode)
    }

    public func togglePalette(_ mode: PaletteMode = .command) {
        if case .palette(let current) = modal, current == mode {
            dismissModal()
        } else {
            openPalette(mode)
        }
    }

    public func openDialog(_ dialog: DialogRoute) {
        guard !isSystemPanelActive else { return }
        if case .dialog = modal { return }
        if modal == .none { saveCurrentResponder() }
        cancelGChord()
        modal = .dialog(dialog)
    }

    public func requestDestructive(_ intent: DestructiveIntent, store: StudioStore) {
        openDialog(.confirm(intent, historyEpoch: store.historyEpoch))
    }

    public func dismissModal() {
        guard modal != .none else { return }
        modal = .none
        restoreSavedResponder()
    }

    public func toggleSidebar() {
        sidebarVisible.toggle()
    }

    public func toggleRecordInspector() {
        recordInspectorVisible.toggle()
        if recordInspectorVisible && windowWidth < 1120 && sidebarVisible {
            sidebarVisible = false
        }
    }

    public func focusSearch() {
        guard modal == .none && !isSystemPanelActive else { return }
        searchBarActive = true
        searchFocusTrigger += 1
    }

    public func focusSearch(for store: StudioStore) {
        guard modal == .none && !isSystemPanelActive else { return }
        let supportsSearch: Bool = {
            switch store.route {
            case .overview: return store.overviewMode == .history
            case .computer: return true
            case .computerSettings, .secrets: return false
            }
        }()
        guard supportsSearch else { return }
        searchBarActive = true
        searchFocusTrigger += 1
    }

    // MARK: - G-Chord State Machine (1.0s timeout, IME-safe, silent invalid cancel)

    public func beginGChord() {
        awaitingGChord = true
        gChordTask?.cancel()
        gChordTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.0))
            guard !Task.isCancelled else { return }
            self?.awaitingGChord = false
        }
    }

    public func cancelGChord() {
        gChordTask?.cancel()
        gChordTask = nil
        awaitingGChord = false
    }

    private func handleGChordKey(_ char: String, store: StudioStore) -> Bool {
        cancelGChord()
        switch char.lowercased() {
        case "o":
            store.showOverview(.timeline)
            return true
        case "h":
            store.showOverview(.history)
            return true
        case "s":
            store.showSecrets()
            return true
        case "r":
            if let id = store.activeComputerId { store.selectLens(.record, computer: id) }
            return true
        case "d":
            if let id = store.activeComputerId { store.selectLens(.diff, computer: id) }
            return true
        case "n":
            if let id = store.activeComputerId { store.selectLens(.network, computer: id) }
            return true
        case "m":
            if let id = store.activeComputerId { store.selectLens(.traffic, computer: id) }
            return true
        case "c":
            if let id = store.activeComputerId { store.openComputerSettings(id) }
            return true
        default:
            return true // Silent cancel without beep
        }
    }

    // MARK: - Deterministic 9-Step Escape Unwind Chain

    public func handleEscape(store: StudioStore) {
        // 1. Active pointer drag
        if let cancel = activeDragCancel {
            cancel()
            activeDragCancel = nil
            return
        }
        // 2. Active SiloDialog (S4) — always dismisses ahead of background anchors
        if case .dialog = modal {
            dismissModal()
            return
        }
        // 3. Active CommandPalette (S3)
        if case .palette(let mode) = modal {
            if case .peerTarget = mode {
                modal = .palette(.command)
            } else {
                dismissModal()
            }
            return
        }
        // 4. Active G-chord or Timeline anchor
        if awaitingGChord {
            cancelGChord()
            return
        }
        if let cancelAnchor = timelineAnchorCancel {
            cancelAnchor()
            timelineAnchorCancel = nil
            return
        }
        // 5. Focused editable text field (blur first so typed text in Settings/Search is never lost)
        if let win = mainWindow, let textView = win.firstResponder as? NSTextView, textView.isEditable {
            win.makeFirstResponder(win.contentView)
            return
        }
        // 6. ComputerSettingsPage → return to Workspace
        if case .computerSettings = store.route {
            store.closeComputerSettings()
            return
        }
        // 7. Active Search bar → clear & collapse
        if searchBarActive {
            if let id = store.activeComputerId {
                store.recordSearchByComputer[id] = ""
                store.lensSearchByComputer[id] = ""
            } else if store.route == .overview && store.overviewMode == .history {
                store.historySearch = ""
            }
            searchBarActive = false
            return
        }
        // 8. Selected row in History, Record, or Traffic → clear selection (never hides sticky Inspector!)
        if store.route == .overview && store.overviewMode == .history, store.selectedHistoryId != nil {
            store.selectedHistoryId = nil
            return
        }
        if let id = store.activeComputerId {
            if store.lens(of: id) == .traffic, store.selectedTrafficIdByComputer[id] != nil {
                store.selectedTrafficIdByComputer[id] = nil
                return
            }
            if store.selectedRecordIdByComputer[id] != nil {
                store.selectedRecordIdByComputer[id] = nil
            }
        }
        // Note: Esc intentionally does NOT exit Receipt mode; use ⌘L.
    }

    // MARK: - Safe FirstResponder Save / Restore

    private func saveCurrentResponder() {
        guard let win = mainWindow, let r = win.firstResponder as? NSView else {
            savedResponder = nil
            return
        }
        if let tv = r as? NSTextView, let delegateView = tv.delegate as? NSView {
            savedResponder = delegateView
        } else {
            savedResponder = r
        }
    }

    private func restoreSavedResponder() {
        guard let win = mainWindow else { return }
        if let target = savedResponder, target.window === win, !target.isHiddenOrHasHiddenAncestor {
            win.makeFirstResponder(target)
        } else {
            win.makeFirstResponder(win.contentView)
        }
        savedResponder = nil
    }

    // MARK: - Window-Level Key Dispatcher (AZERTY + QWERTY Safe)

    private func installKeyMonitor(store: StudioStore) {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak store] event in
            guard let self, let store else { return event }
            let handled = MainActor.assumeIsolated {
                self.intercept(event: event, store: store)
            }
            return handled ? nil : event
        }
    }

    private func intercept(event: NSEvent, store: StudioStore) -> Bool {
        guard let win = mainWindow, event.window === win else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Never hijack keys (including Esc) during IME / AZERTY dead-key composition!
        if let tv = win.firstResponder as? NSTextView, tv.isEditable, tv.hasMarkedText() {
            return false
        }

        // Esc always routes through our single unwind chain unless a native NSMenu/NSSavePanel owns it
        if event.keyCode == 53 && mods.isEmpty && !isSystemPanelActive {
            // Let Palette handle its own internal query-clear ONLY if the palette text field holds focus
            if case .palette = modal,
               let tv = win.firstResponder as? NSTextView, tv.isEditable {
                return false
            }
            handleEscape(store: store)
            return true
        }

        // Ignore bare letter keys while typing in an editable field, secret field, or modal
        if let tv = win.firstResponder as? NSTextView, tv.isEditable {
            return false
        }
        if win.firstResponder is NSSecureTextField { return false }
        if modal != .none || isSystemPanelActive { return false }

        // ⌘Z outside editable text fields triggers Undo on top sticky Toast
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "z" {
            if store.triggerTopUndo() { return true }
        }

        // Handle pending G-chord
        if awaitingGChord && mods.isEmpty {
            if let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
                return handleGChordKey(chars, store: store)
            }
        }

        // Bare letter shortcuts outside inputs (100% AZERTY + QWERTY safe)
        if mods.isEmpty, let ch = event.charactersIgnoringModifiers?.lowercased() {
            switch ch {
            case "g":
                beginGChord()
                return true
            case "f":
                if store.route == .overview && store.overviewMode == .history {
                    openPalette(.historyFilter)
                    return true
                } else if let id = store.activeComputerId, store.lens(of: id) == .record {
                    openPalette(.recordFilter(id))
                    return true
                }
            case "j", "k":
                let delta = ch == "j" ? 1 : -1
                if let id = store.activeComputerId, store.lens(of: id) == .record {
                    let rows = store.filteredRecords(for: id)
                    guard !rows.isEmpty else { return true }
                    let current = store.selectedRecordIdByComputer[id].flatMap { sel in rows.firstIndex { $0.id == sel } }
                    let next = current.map { min(max($0 + delta, 0), rows.count - 1) } ?? (delta > 0 ? 0 : rows.count - 1)
                    store.selectedRecordIdByComputer[id] = rows[next].id
                    store.scrollToRecordTrigger += 1
                    return true
                }
            default:
                break
            }
        }

        return false
    }
}
