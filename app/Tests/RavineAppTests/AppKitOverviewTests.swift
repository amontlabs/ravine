import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// Overview as AppKit has it: the real views over `TestPresenterBackend` + `PresenterBridge` +
// `WindowState`, in a window far from every screen, driven by the events AppKit would send.

/// A window that is seen and has the keyboard, whatever the Mac shows.
private final class SeenWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

@MainActor
private final class Screen {
    struct SimCheckpoint {
        let id: UInt64
        let createdAtNs: Int64
        let trigger: CheckpointTrigger
        let label: String?
        let parent: UInt64?
    }

    struct SimComputer {
        let id: UInt64
        var name: String
        var state: ComputerState
        var networkMode: NetworkMode
        var lastCheckpoint: UInt64?
        var parentComputer: UInt64?
        var parentCheckpoint: UInt64?
        var op: UInt64?
        var hosts: [String] = []
        var askRevision: UInt64 = 1
        var checkpoints: [SimCheckpoint] = []
    }

    struct SimAsk {
        let computer: UInt64
        let line: UInt32
        let host: String
        let path: String
        var status: AskLineStatus = .held
    }

    struct SimLink {
        let id: UInt64
        let computer: UInt64
        let url: String
    }

    struct SimHistory {
        let seq: UInt64
        let history: String
        let timeNs: Int64
        let computer: UInt64?
        let category: HistoryCategory
        let title: String
        let checkpointId: UInt64?
        let allowedHost: String?
    }

    struct PendingAction {
        let id: UInt64
        let action: UserAction
        let op: UInt64?
    }

    enum FinishOutcome {
        case done
        case failed(RavineErrorCode)
    }

    let h: PresenterHarness
    let shell = ShellState()
    let defaults: UserDefaults
    let view: OverviewView
    let window: NSWindow
    private let suite = "AppKitOverviewTests.\(UUID().uuidString)"

    private var historyNumber: UInt64 = 1
    private var projectionSeq: UInt64 = 1
    private var nextComputerId: UInt64 = 1
    private var nextCheckpointId: UInt64 = 1
    private var nextLinkId: UInt64 = 1
    private var nextAskLine: UInt32 = 1
    private var nextActionId: UInt64 = 1
    private var nextOpId: UInt64 = 1
    private var nextHistorySeq: UInt64 = 1
    private var clockNs: Int64 = GrainBenchClock.nowNs() - 20 * 60_000_000_000

    private var simComputers: [SimComputer] = []
    private var simAsks: [SimAsk] = []
    private var simLinks: [SimLink] = []
    private var simHistory: [SimHistory] = []
    private var historyNames: [UInt64: String] = [:]
    private var historyIsPartial = false
    private var pendingActions: [PendingAction] = []
    private var endedActions: [JSONValue] = []
    var autoFinish = false

    init(width: CGFloat = 1260, height: CGFloat = 720, dark: Bool = true) async throws {
        _ = NSApplication.shared
        h = try PresenterHarness()
        defaults = UserDefaults(suiteName: suite)!
        view = OverviewView(bridge: h.bridge, window: h.window, shell: shell, defaults: defaults)
        window = SeenWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = view
        window.orderFrontRegardless()
        installActHandler()
        publishAll(notify: false)
        draw()
    }

    var bridge: PresenterBridge { h.bridge }
    var windowState: WindowState { h.window }
    var backend: TestPresenterBackend { h.backend }
    var history: HistoryPane { view.history }
    var currentHistory: String { PresenterTestWire.historyHex(historyNumber) }

    func close() async {
        window.contentView = nil
        window.close()
        defaults.removePersistentDomain(forName: suite)
        await h.close()
    }

    private func installActHandler() {
        backend.setActHandler { [weak self] recorded, _ throws(RavineError) in
            guard recorded.kind == "call", let call = recorded.data, let action = UserAction(engineCall: call) else {
                return .queued(0)
            }
            let outcome: Result<PresenterActed, RavineError> = MainActor.assumeIsolated {
                guard let self else { return .failure(.failed(.handleClosed, message: "closed")) }
                return Result { () throws(RavineError) in
                    try self.handleCall(action, pinnedHistory: recorded.history)
                }
            }
            return try outcome.get()
        }
    }

    private func handleCall(_ action: UserAction, pinnedHistory: String?) throws(RavineError) -> PresenterActed {
        if action.namesByNumber, let pinnedHistory, pinnedHistory != currentHistory {
            throw .failed(.historyChanged, message: "history_changed")
        }
        let id = nextActionId
        nextActionId += 1
        let op: UInt64? = switch action.kind {
        case .start, .stop, .pause, .resume, .createCheckpoint, .restoreCheckpoint, .fork, .setUpComputer:
            { let v = nextOpId; nextOpId += 1; return v }()
        default:
            nil
        }
        if autoFinish {
            applyEffect(of: action)
            endedActions.append(Self.actionJSON(id: id, action: action, phase: "accepted", op: op, end: "done"))
            publishAll(notify: true)
        } else {
            pendingActions.append(PendingAction(id: id, action: action, op: op))
            publishAll(notify: true)
        }
        return .queued(id)
    }

    private static func actionJSON(
        id: UInt64,
        action: UserAction,
        phase: String,
        op: UInt64? = nil,
        end: String? = nil,
        code: RavineErrorCode? = nil
    ) -> JSONValue {
        .members([
            "id": .uint(id),
            "call": action.engineCall,
            "phase": .string(phase),
            "op": op.map(JSONValue.uint),
            "end": end.map(JSONValue.string),
            "code": code.map { .int(Int64($0.rawCode)) },
            "is_past": .bool(false),
        ])
    }

    private func applyEffect(of action: UserAction) {
        clockNs += 60_000_000_000
        let now = clockNs
        switch action {
        case .setUpComputer(let name, let mode):
            let id = nextComputerId
            nextComputerId += 1
            simComputers.append(SimComputer(id: id, name: name, state: .stopped, networkMode: mode))
            historyNames[id] = name
            appendHistory(timeNs: now, computer: id, category: .lifecycle, title: "Created \(name)")
        case .start(let cid):
            if let idx = simComputers.firstIndex(where: { $0.id == cid }) {
                simComputers[idx].state = .running
                appendHistory(timeNs: now, computer: cid, category: .lifecycle, title: "Started \(simComputers[idx].name)")
            }
        case .stop(let cid):
            if let idx = simComputers.firstIndex(where: { $0.id == cid }) {
                simComputers[idx].state = .stopped
                appendHistory(timeNs: now, computer: cid, category: .lifecycle, title: "Stopped \(simComputers[idx].name)")
            }
        case .pause(let cid):
            if let idx = simComputers.firstIndex(where: { $0.id == cid }) {
                simComputers[idx].state = .paused
                appendHistory(timeNs: now, computer: cid, category: .lifecycle, title: "Paused \(simComputers[idx].name)")
            }
        case .resume(let cid):
            if let idx = simComputers.firstIndex(where: { $0.id == cid }) {
                simComputers[idx].state = .running
                appendHistory(timeNs: now, computer: cid, category: .lifecycle, title: "Resumed \(simComputers[idx].name)")
            }
        case .createCheckpoint(let cid, let label):
            if let idx = simComputers.firstIndex(where: { $0.id == cid }) {
                let cpId = nextCheckpointId
                nextCheckpointId += 1
                let parent = simComputers[idx].lastCheckpoint
                simComputers[idx].checkpoints.append(
                    SimCheckpoint(id: cpId, createdAtNs: now, trigger: .asked, label: label, parent: parent))
                simComputers[idx].lastCheckpoint = cpId
                appendHistory(
                    timeNs: now, computer: cid, category: .checkpoint,
                    title: "Checkpoint #\(cpId) of \(simComputers[idx].name)", checkpointId: cpId)
            }
        case .restoreCheckpoint(let cid, let cpId):
            if let idx = simComputers.firstIndex(where: { $0.id == cid }) {
                simComputers[idx].lastCheckpoint = cpId
                appendHistory(
                    timeNs: now, computer: cid, category: .restore,
                    title: "Restored \(simComputers[idx].name) to checkpoint #\(cpId)")
            }
        case .fork(let source, let cpId, let name):
            let id = nextComputerId
            nextComputerId += 1
            let mode = simComputers.first { $0.id == source }?.networkMode ?? .limited
            simComputers.append(SimComputer(
                id: id, name: name, state: .stopped, networkMode: mode,
                lastCheckpoint: cpId, parentComputer: source, parentCheckpoint: cpId))
            historyNames[id] = name
            appendHistory(timeNs: now, computer: id, category: .fork, title: "Forked \(name) from #\(cpId)")
        case .allowHost(let cid, let host):
            if let idx = simComputers.firstIndex(where: { $0.id == cid }) {
                if !simComputers[idx].hosts.contains(host) { simComputers[idx].hosts.append(host) }
                appendHistory(
                    timeNs: now, computer: cid, category: .boundary,
                    title: "Allowed \(host) on \(simComputers[idx].name)", allowedHost: host)
            }
        case .revokeHost(let cid, let host):
            if let idx = simComputers.firstIndex(where: { $0.id == cid }) {
                simComputers[idx].hosts.removeAll { $0 == host }
                appendHistory(timeNs: now, computer: cid, category: .boundary, title: "Revoked \(host) on \(simComputers[idx].name)")
            }
        case .answerAsk(let cid, _, let line, _, _):
            if let idx = simAsks.firstIndex(where: { $0.computer == cid && $0.line == line }) {
                simAsks[idx].status = .answered
            }
        default:
            break
        }
    }

    private func appendHistory(
        timeNs: Int64,
        computer: UInt64?,
        category: HistoryCategory,
        title: String,
        checkpointId: UInt64? = nil,
        allowedHost: String? = nil
    ) {
        let seq = nextHistorySeq
        nextHistorySeq += 1
        simHistory.insert(
            SimHistory(
                seq: seq, history: currentHistory, timeNs: timeNs, computer: computer,
                category: category, title: title, checkpointId: checkpointId, allowedHost: allowedHost),
            at: 0)
    }

    private func publishAll(notify: Bool) {
        projectionSeq += 1
        let compRows = simComputers.map { c in
            PresenterTestWire.computerRow(
                id: c.id, name: c.name, state: c.state, networkMode: c.networkMode,
                lastCheckpoint: c.lastCheckpoint, parentComputer: c.parentComputer, parentCheckpoint: c.parentCheckpoint,
                op: c.op, hosts: c.hosts, askRevision: c.askRevision)
        }
        let askRows = simAsks.map { ask in
            PresenterTestWire.askLine(
                computer: ask.computer, line: ask.line, host: ask.host, path: ask.path, status: ask.status)
        }
        let linkRows = simLinks.map { link in
            PresenterTestWire.linkRow(id: link.id, computer: link.computer, url: link.url)
        }
        backend.stageProjection(
            PresenterTestWire.projection(
                history: currentHistory, seq: projectionSeq,
                computers: compRows, links: linkRows, askLines: askRows),
            notify: notify)

        for c in simComputers {
            let cpRows = c.checkpoints.map { cp in
                PresenterTestWire.checkpointRow(
                    id: cp.id, createdAtNs: cp.createdAtNs, trigger: cp.trigger, label: cp.label, parent: cp.parent)
            }
            backend.stageCheckpoints(cpRows, computer: c.id, notify: notify)
        }

        let histRows = simHistory.map { row -> JSONValue in
            var revert: JSONValue?
            if row.history == currentHistory, let cid = row.computer,
               let comp = simComputers.first(where: { $0.id == cid })
            {
                if let cpId = row.checkpointId, comp.lastCheckpoint != cpId {
                    revert = UserAction.restoreCheckpoint(computer: cid, checkpoint: cpId).engineCall
                } else if let host = row.allowedHost, comp.hosts.contains(host) {
                    revert = UserAction.revokeHost(computer: cid, host: host).engineCall
                }
            }
            return PresenterTestWire.historyRow(
                seq: row.seq, history: row.history, timeNs: row.timeNs, computer: row.computer,
                category: row.category, title: row.title, revert: revert)
        }
        backend.stageHistory(rows: histRows, computerNames: historyNames, isPartial: historyIsPartial, notify: notify)

        let underWay = pendingActions.map { pending in
            Self.actionJSON(id: pending.id, action: pending.action, phase: pending.op == nil ? "sending" : "accepted", op: pending.op)
        }
        backend.stageActions(.members([
            "v": .int(10),
            "under_way": .array(underWay),
            "ended": .array(endedActions),
            "sequences": .array([]), "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]), notify: notify)

        h.sync()
    }

    /// Lays out and draws what changed, as the end of a turn of the run loop does.
    func draw() {
        h.sync()
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    /// Waits until the window, drawn as before each frame, shows what `condition` asks.
    func shows(_ what: String, _ condition: @escaping () -> Bool) async throws {
        try await waitUntil(what, timeout: .seconds(3)) {
            self.draw()
            return condition()
        }
    }

    /// Computers set up through the presenter, each with its checkpoints and history staged.
    @discardableResult
    func computers(_ names: String...) async throws -> [UInt64] {
        var ids: [UInt64] = []
        for name in names {
            let before = simComputers.count
            applyEffect(of: .setUpComputer(name: name, networkMode: .limited))
            ids.append(simComputers[before].id)
        }
        publishAll(notify: false)
        try await shows("a card for each") { ids.allSatisfy { self.card($0) != nil } }
        return ids
    }

    func holdRequest(_ computer: UInt64, host: String, path: String = "/") {
        let line = nextAskLine
        nextAskLine += 1
        simAsks.append(SimAsk(computer: computer, line: line, host: host, path: path))
        publishAll(notify: true)
    }

    func requestLink(_ computer: UInt64, url: String = "https://example.com/auth") {
        let id = nextLinkId
        nextLinkId += 1
        simLinks.append(SimLink(id: id, computer: computer, url: url))
        publishAll(notify: true)
    }

    func setHistoryPartial(_ partial: Bool) {
        historyIsPartial = partial
        publishAll(notify: true)
    }

    /// Rebuilds the engine into a fresh history with the same computer IDs starting from 1.
    func rebuild() {
        historyNumber += 1
        pendingActions.removeAll()
        endedActions.removeAll()
        simAsks.removeAll()
        simLinks.removeAll()
        simComputers = [SimComputer(id: 1, name: "rebuilt-box", state: .running, networkMode: .limited)]
        nextComputerId = 2
        historyNames = [1: "rebuilt-box"]
        simHistory = []
        publishAll(notify: true)
        draw()
    }

    /// Ends what the engine is doing, once it was asked to.
    func finish(_ outcome: FinishOutcome = .done) async throws {
        try await shows("the engine at work") { !self.pendingActions.isEmpty }
        let items = pendingActions
        pendingActions.removeAll()
        for item in items {
            switch outcome {
            case .done:
                applyEffect(of: item.action)
                endedActions.append(Self.actionJSON(id: item.id, action: item.action, phase: "accepted", op: item.op, end: "done"))
            case .failed(let code):
                endedActions.append(Self.actionJSON(id: item.id, action: item.action, phase: "accepted", op: item.op, end: "failed", code: code))
            }
        }
        publishAll(notify: true)
        draw()
    }

    /// Does `action` to its end and refreshes the screen.
    func does(_ action: UserAction) async throws {
        autoFinish = true
        _ = try bridge.act(action, history: currentHistory)
        autoFinish = false
        draw()
    }

    func checkpoints(of computer: UInt64) -> [CheckpointRow] {
        (try? bridge.kept(.checkpoints(computer: computer)).value) ?? []
    }

    func card(_ id: UInt64) -> OverviewCard? { view.cards.first { $0.lane?.computerId == id } }
    func offer(_ id: String, on computer: UInt64) -> MenuSurface.Item? { card(computer)?.offers.first { $0.id == id } }
    var titles: [String] { history.rows.compactMap { if case .entry(let entry) = $0 { entry.title } else { nil } } }

    func row(_ words: String) -> HistoryEntryRow? {
        draw()
        let at = history.rows.firstIndex { if case .entry(let entry) = $0 { entry.title.contains(words) } else { false } }
        return at.flatMap { history.table.rowView(atRow: $0, makeIfNecessary: true) as? HistoryEntryRow }
    }

    // MARK: Events

    /// Gives one event to the window, as the app's current one, which a click guard reads.
    private func send(_ event: NSEvent?) throws {
        window.take(try #require(event))
        draw()
    }

    func mouse(_ type: NSEvent.EventType, _ view: NSView, at point: NSPoint? = nil, count: Int = 1, _ flags: NSEvent.ModifierFlags = []) throws {
        let point = point ?? NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        try send(NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0))
    }

    /// Never on a row of a table: it asks the app for the next event, which ends the process of the tests.
    func click(_ view: NSView, at point: NSPoint? = nil, count: Int = 1, _ flags: NSEvent.ModifierFlags = []) throws {
        try mouse(.leftMouseDown, view, at: point, count: count, flags)
        try mouse(.leftMouseUp, view, at: point, count: count, flags)
    }

    func key(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) throws {
        try send(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
    }

    /// The color of `view` at `point`, as it is drawn.
    func color(of view: NSView, at point: NSPoint) throws -> [Double] {
        draw()
        let bitmap = try #require(self.view.bitmapImageRepForCachingDisplay(in: self.view.bounds))
        self.view.cacheDisplay(in: self.view.bounds, to: bitmap)
        let place = view.convert(point, to: self.view), scale = CGFloat(bitmap.pixelsHigh) / self.view.bounds.height
        let pixel = CGRect(x: (place.x * scale).rounded(), y: (place.y * scale).rounded(), width: 1, height: 1)
        let image = try #require(bitmap.cgImage?.cropping(to: pixel)), space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return bytes.prefix(3).map { Double($0) / 255 }
    }
}

private func isNear(_ color: [Double], _ swatch: Swatch) -> Bool {
    zip(color, [swatch.red, swatch.green, swatch.blue]).allSatisfy { abs($0 - $1) < 0.02 }
}

@MainActor private func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }

@Suite(.serialized) @MainActor struct AppKitOverviewTests {
    @Test func overviewNeedsNoSwiftUIAndNoNativeMenu() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RavineAppUI/AppKit/Overview")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(Set(files.map(\.lastPathComponent)) == ["OverviewView.swift", "HistoryPane.swift"])
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for word in ["import " + "SwiftUI", "NSHosting", "NSMenu(", "NSPopUpButton"] {
                #expect(!source.contains(word), "\(file.lastPathComponent) has \(word)")
            }
        }
    }

    // MARK: Computers

    @Test func anEmptyFleetOffersOneThingAndGivesWayToTheFirstComputer() async throws {
        let s = try await Screen()
        let button = s.view.newComputer
        #expect(!button.isHiddenOrHasHiddenAncestor && s.view.modes.isHidden && s.history.isHidden && s.view.cards.isEmpty)
        #expect(descendants(s.view).contains { $0 is BrandMarkView && !$0.isHiddenOrHasHiddenAncestor })
        try s.click(button)
        #expect(s.shell.panel == .newComputer)

        s.shell.close()
        let id = try await s.computers("web")[0]
        #expect(button.isHiddenOrHasHiddenAncestor && !s.view.modes.isHidden && !s.history.isHidden)
        #expect(s.card(id)?.face.accessibilityLabel() == "web, Stopped")
        await s.close()
    }

    @Test func eachComputerHasACardBesideItsLaneThatOpensIt() async throws {
        let s = try await Screen()
        let ids = try await s.computers("web", "api", "db")
        try await s.does(.start(computer: ids[0]))
        #expect(s.view.canvas.model.lanes.map(\.name) == ["web", "api", "db"])
        for (index, id) in ids.enumerated() {
            let card = try #require(s.card(id))
            #expect(card.convert(card.bounds, to: s.view.canvas).minY == CGFloat(index) * 48 && card.bounds.height == 48)
            #expect(card.aperture.bounds.size == NSSize(width: 32, height: 32) && card.aperture.model?.computerId == id)
            // The aperture tells running from stopped, and no word repeats it.
            #expect(card.marks.isEmpty)
        }
        #expect(s.view.canvas.strips.count == 3)

        let api = try #require(s.card(ids[1]))
        try s.click(api, at: NSPoint(x: 90, y: 24))
        #expect(s.windowState.activeView == .computer(ids[1]))
        s.windowState.showOverview()
        try s.click(s.view.canvas, at: NSPoint(x: 300, y: 48 * 2 + 10))
        #expect(s.windowState.activeView == .computer(ids[2]))
        await s.close()
    }

    @Test func manyLanesScrollUnderTheirClock() async throws {
        let s = try await Screen(height: 480)
        let ids = try await s.computers("a", "b", "c", "d", "e", "f", "g", "h", "i", "j")
        s.draw()
        let canvas = s.view.canvas, clip = try #require(canvas.enclosingScrollView).contentView
        #expect(clip.bounds.height < canvas.bounds.height && clip.bounds.width == canvas.frame.maxX)
        #expect(canvas.convert(canvas.bounds, to: s.view).minX == s.view.axis.frame.minX && canvas.bounds.width == s.view.axis.bounds.width)
        // What is picked in History comes into view above it.
        let last = try #require(s.card(ids[9]))
        #expect(!clip.documentVisibleRect.contains(last.convert(last.bounds, to: clip.documentView)))
        s.history.select(s.history.visibleEntries.first { $0.computer == ids[9] }?.id)
        #expect(clip.documentVisibleRect.contains(last.convert(last.bounds, to: clip.documentView)))
        await s.close()
    }

    @Test func aCardSaysWhatWaitsAndWhatMoves() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        s.holdRequest(id, host: "registry.npmjs.org", path: "/left-pad")
        s.requestLink(id)
        try await s.shows("both") { s.card(id)?.marks.map(\.text) == ["1 held", "1 link"] }
        #expect(s.card(id)?.marks.allSatisfy { $0.tone == .attention } == true)
        #expect(s.card(id)?.aperture.model?.isWaiting == true)

        // A stop that is not done yet is said, before what waits.
        _ = try s.bridge.act(.stop(computer: id), history: s.bridge.projection?.history)
        try await s.shows("the stop") { s.card(id)?.marks.first == .init(text: UserAction.Kind.stop.progressText, tone: .neutral) }
        #expect(s.offer("stop", on: id)?.isEnabled == false)
        await s.close()
    }

    @Test func damageFoundWhileReadingShowsWithoutBeingAskedFor() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        #expect(s.offer("damage", on: id) == nil && s.history.damaged.isHidden)
        s.backend.stageCheck(
            computer: id,
            check: PresenterCheck(isUnchecked: false, badSeq: 2, checkedLines: 1, failure: "log_damaged"),
            notify: true)
        try await s.shows("the damage") { s.card(id)?.marks.first == .init(text: "damaged", tone: .alert) && s.offer("damage", on: id) != nil }

        s.offer("damage", on: id)?.onPick?()
        #expect(s.windowState.activeView == .computer(id) && s.windowState.lens(of: id) == .record)
        #expect(s.shell.consumeRecordNavigation(for: id)?.action == .jump(2))
        await s.close()
    }

    // MARK: Actions

    @Test func theMenuStartsStopsAndAnswers() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try s.click(try #require(s.card(id)).more)
        let menu = try #require(descendants(s.view).compactMap { $0 as? MenuSurface }.first)
        #expect(menu.items.map(\.title) == ["Start", "Fork…"] && menu.items.map(\.isEnabled) == [true, false])
        try s.key(36, "\r")
        #expect(!menu.isOpen && s.bridge.actions[.computer(id)]?.kind == .start)
        try await s.finish()

        s.holdRequest(id, host: "registry.npmjs.org", path: "/left-pad")
        try await s.shows("the request") { s.offer("ask.1.allow_once", on: id) != nil }
        #expect(s.offer("ask.1.allow_once", on: id)?.detail == "GET registry.npmjs.org/left-pad")
        s.offer("ask.1.deny", on: id)?.onPick?()
        s.draw()
        #expect(s.bridge.actions[.askLine(computer: id, line: 1)]?.kind == .answerAsk)
        // One too long to read in the menu is not allowed from it.
        s.holdRequest(id, host: "example.com", path: "/" + String(repeating: "x", count: 200))
        try await s.shows("the long one") { s.offer("ask.2.deny", on: id) != nil }
        #expect(s.offer("ask.2.allow_once", on: id) == nil)

        // A stop ends programs: it is asked again before it is sent.
        s.offer("stop", on: id)?.onPick?()
        #expect(s.bridge.actions[.computer(id)] == nil)
        #expect(s.shell.pendingConfirmation == DestructiveConfirmation(kind: .stop, computer: id, history: s.bridge.projection?.history))
        await s.close()
    }

    @Test func aForkIsNamedInItsCard() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        let card = try #require(s.card(id)), checkpoint = try #require(s.checkpoints(of: id).last?.id)
        try await s.shows("the offer") { s.offer("fork", on: id)?.title == "Fork from #\(checkpoint)…" }

        s.offer("fork", on: id)?.onPick?()
        s.draw()
        #expect(card.forkName.isEditing && !card.forkName.isHiddenOrHasHiddenAncestor)
        try s.key(53, "\u{1b}")
        #expect(card.forkName.isHiddenOrHasHiddenAncestor && s.bridge.actions.isEmpty)

        s.offer("fork", on: id)?.onPick?()
        s.draw()
        card.forkName.text = " web-2 "
        card.forkName.onSubmit?()
        s.draw()
        #expect(s.bridge.actions[.newComputer(name: "web-2")]?.intent == .forkComputer(sourceComputer: id, checkpoint: checkpoint, name: "web-2"))
        // Its lane is there at once, and becomes the computer's.
        try await s.shows("the lane") { s.view.cards.contains { $0.lane?.name == "web-2" } && card.forkName.isHiddenOrHasHiddenAncestor }
        try await s.finish()
        try await s.shows("the fork") { s.view.cards.last?.lane?.parentComputerId == id && s.view.cards.last?.lane?.isGhost == false }
        await s.close()
    }

    /// Numbers start again when the engine is rebuilt: what was offered before names another computer after.
    @Test func whatACardOfferedIsNotSentInAnotherHistory() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        s.holdRequest(id, host: "example.com")
        try await s.shows("the offers") { s.offer("ask.1.allow_once", on: id) != nil && s.offer("fork", on: id)?.isEnabled == true }
        let before = s.bridge.projection?.history, old = try #require(s.card(id)).offers
        old.first { $0.id == "fork" }?.onPick?()
        s.draw()
        let name = try #require(s.card(id)).forkName, submit = try #require(name.onSubmit)
        name.text = "web-2"

        s.rebuild()
        let callsBefore = s.backend.recordedActions.count
        submit()
        for offer in old where ["pause", "ask.1.allow_once", "ask.1.deny"].contains(offer.id) { offer.onPick?() }
        #expect(s.backend.recordedActions.count == callsBefore && s.bridge.actions.isEmpty)
        #expect(s.windowState.toasts.items.contains { $0.message == UserText.otherHistory })
        old.first { $0.id == "stop" }?.onPick?()
        #expect(s.shell.pendingConfirmation?.history == before && s.shell.pendingConfirmation?.holds(in: s.bridge) == false)
        try await s.shows("no name asked for") { name.isHiddenOrHasHiddenAncestor }
        await s.close()
    }

    // MARK: Checkpoints and keys

    @Test func checkpointsOpenReceiptsAndShiftJoinsTwo() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        let rows = s.checkpoints(of: id), canvas = s.view.canvas
        try #require(rows.count == 2)
        canvas.onPickCheckpoint?(id, rows[0], true)
        #expect(s.view.note.text == "#\(rows[0].id) picked" && canvas.anchor?.checkpoint == rows[0].id)
        s.draw()
        #expect(!s.view.note.isHiddenOrHasHiddenAncestor && s.windowState.activeView == .overview)
        canvas.onPickCheckpoint?(id, rows[1], true)
        #expect(s.windowState.scope(of: id) == .receipt(ReceiptSpan(from: rows[0].id, to: rows[1].id)) && canvas.anchor == nil)
        canvas.onPickCheckpoint?(id, rows[1], false)
        #expect(s.windowState.scope(of: id) == .receipt(ReceiptSpan(endingAt: rows[1].id)))
        await s.close()
    }

    /// Dragging horizontally across checkpoints on Overview's timeline sweeps a causal receipt span
    /// into `WindowState` + `PresenterBridge`, while rejecting non-causal branches across a restore.
    @Test func draggingAcrossCheckpointsOnTheTimelineSweepsAReceiptSpan() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id)) // #1
        try await s.does(.createCheckpoint(computer: id)) // #2 (parent #1)
        try await s.does(.restoreCheckpoint(computer: id, checkpoint: 1))
        try await s.does(.createCheckpoint(computer: id)) // #3 (parent #1)
        try await s.does(.createCheckpoint(computer: id)) // #4 (parent #3)
        s.draw()

        let canvas = s.view.canvas
        let cps = try #require(canvas.model.lane(for: id)?.checkpoints)
        try #require(cps.count == 4)
        func point(for cpId: UInt64) throws -> NSPoint {
            let row = try #require(cps.first { $0.id == cpId })
            return NSPoint(x: canvas.model.range.x(for: row.createdAtNs, width: canvas.bounds.width), y: 38)
        }

        // Non-causal drag across restore branches (#2 -> #3): rejected, stays on Overview.
        try s.mouse(.leftMouseDown, canvas, at: try point(for: 2))
        try s.mouse(.leftMouseDragged, canvas, at: try point(for: 3))
        #expect(canvas.activeSweep == nil)
        try s.mouse(.leftMouseUp, canvas, at: try point(for: 3))
        #expect(s.windowState.activeView == .overview && s.windowState.scope(of: id) == .live)

        // Causal drag across the restore (#1 -> #4): opens receipt span and syncs view to bridge.
        try s.mouse(.leftMouseDown, canvas, at: try point(for: 1))
        try s.mouse(.leftMouseDragged, canvas, at: try point(for: 4))
        #expect(canvas.activeSweep == TimelineSpan(computer: id, span: ReceiptSpan(from: 1, to: 4)))
        try s.mouse(.leftMouseUp, canvas, at: try point(for: 4))
        #expect(s.windowState.activeView == .computer(id))
        #expect(s.windowState.scope(of: id) == .receipt(ReceiptSpan(from: 1, to: 4)))
        #expect(s.backend.lastShownView?["scope"]?["from"]?.uint64Value == 1)
        #expect(s.backend.lastShownView?["scope"]?["to"]?.uint64Value == 4)
        await s.close()
    }

    @Test func theKeysGoThroughHistoryAndTheCheckpointsWithACrosshair() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        let table = s.history.table, canvas = s.view.canvas
        // The window itself has the keyboard, as after a panel closed.
        s.window.makeFirstResponder(nil)
        #expect(s.window.firstResponder === s.window)
        try s.key(125)
        #expect(table.selectedRow == 0)
        try s.key(125)
        #expect(table.selectedRow == 1)
        #expect(canvas.crosshair?.computer == id)
        #expect(s.view.axis.crosshair == canvas.crosshair)
        try s.key(126)
        #expect(table.selectedRow == 0)
        // To the checkpoint by the arrows, and to its entry with it.
        try s.key(125)
        try s.key(124)
        let title = s.history.selectedEntry?.title
        #expect(title?.hasPrefix("Checkpoint #") == true, "\(title ?? "nothing")")

        s.shell.open(.jumpTo)
        let row = table.selectedRow
        try s.key(125)
        #expect(table.selectedRow == row, "a panel has the keys")
        s.shell.close()
        try s.key(53, "\u{1b}")
        #expect(table.selectedRow == -1)
        #expect(canvas.crosshair == nil)

        // A row clicked is picked too. Return opens what is picked, also from the list itself.
        table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(canvas.crosshair?.computer == id)
        s.window.makeFirstResponder(table)
        try s.key(36, "\r")
        #expect(s.windowState.activeView == .computer(id))
        await s.close()
    }

    // MARK: Places

    @Test func historyIsUnderTheTimelineUntilItIsGivenTheWholeScreen() async throws {
        let s = try await Screen()
        try await s.computers("web", "api")
        let timeline = try #require(s.view.canvas.enclosingScrollView)
        #expect(s.windowState.overviewMode == .timeline && s.view.modes.active == .timeline)
        #expect(timeline.frame.maxY <= s.view.divider.frame.minY && s.view.divider.frame.maxY == s.history.frame.minY)
        #expect(s.history.frame.maxY == s.view.bounds.maxY && timeline.frame.height >= 96)

        try s.click(s.view.modes.segments[1])
        #expect(s.windowState.overviewMode == .history && s.history.frame == s.view.bounds)
        // The switch stays where it was, and nothing of the bar is under it.
        let bar = try #require(s.history.search.superview)
        #expect(bar.convert(bar.bounds, to: s.view).minX >= s.view.modes.frame.maxX)
        let timelineSegment = s.view.modes.segments[0]
        #expect(s.view.hitTest(timelineSegment.convert(NSPoint(x: 20, y: 10), to: s.view.superview)) === timelineSegment)
        try s.click(s.view.modes.segments[0])
        #expect(s.windowState.overviewMode == .timeline && s.history.frame.minY > 0)
        await s.close()
    }

    @Test func historyFoldsAndTakesTheHeightItIsDraggedTo() async throws {
        let s = try await Screen()
        try await s.computers("web")
        let divider = s.view.divider, height = s.history.frame.height
        try s.mouse(.leftMouseDown, divider)
        let from = NSPoint(x: divider.bounds.midX, y: divider.bounds.midY - 60)
        try s.mouse(.leftMouseDragged, divider, at: from)
        #expect(abs(s.history.frame.height - min(height + 60, 720 - 7 - 160)) < 1)
        try s.mouse(.leftMouseUp, divider)
        let dragged = s.history.frame.height

        try s.click(divider, count: 2)
        #expect(s.history.frame.height == 32 && s.history.search.isHidden)
        let again = OverviewView(bridge: s.bridge, window: s.windowState, shell: s.shell, defaults: s.defaults)
        again.frame = s.view.frame
        again.layoutSubtreeIfNeeded()
        #expect(again.history.isFolded, "it stays folded in the next window")
        try s.click(divider, count: 2)
        #expect(s.history.frame.height == dragged && !s.history.search.isHidden)
        await s.close()
    }

    @Test(arguments: [960.0, 1600])
    func nothingIsCutAtAnyWidthNorUnderADock(width: CGFloat) async throws {
        let s = try await Screen(width: width)
        let id = try await s.computers("a-computer-with-a-rather-long-name", "web")[0]
        s.holdRequest(id, host: "example.com")
        s.windowState.historyDisplayKinds = Set(HistoryDisplayKind.allCases)
        try await s.shows("the request") { s.card(id)?.marks.isEmpty == false && s.history.pills.arrangedSubviews.count == 5 }
        let card = try #require(s.card(id))
        #expect(card.bounds.width == (width < 1120 ? TimelineLayout.narrowRail : TimelineLayout.wideRail))

        for dock in [0.0, 360] {
            s.view.additionalSafeAreaInsets.right = dock
            s.view.needsLayout = true
            s.draw()
            #expect(s.history.frame.maxX == width - dock && s.view.canvas.enclosingScrollView?.frame.maxX == width - dock)
            let shown = [s.history.search, s.history.filter] + s.history.pills.arrangedSubviews.filter { $0.window != nil && !$0.isHidden }
            for view in shown { #expect(s.history.bounds.contains(view.convert(view.bounds, to: s.history)), "\(view) at \(width) - \(dock)") }
            #expect(s.history.search.bounds.width >= 120 && !s.history.pills.arrangedSubviews.isEmpty)
            // A pill or a word of the bar is whole, or not there.
            for label in descendants(s.history.search.superview!).compactMap({ $0 as? OpticalLabel }) {
                if label.window != nil, !label.isHiddenOrHasHiddenAncestor {
                    #expect(label.bounds.width >= label.intrinsicContentSize.width - 1, "\(label.text) at \(width) - \(dock)")
                }
            }
            for view in descendants(card) where view is OpticalLabel || view is OpticalButton {
                if !view.isHiddenOrHasHiddenAncestor { #expect(card.bounds.contains(view.convert(view.bounds, to: card)), "\(view)") }
            }
        }
        await s.close()
    }

    @Test(arguments: [true, false])
    func itIsDrawnInBothThemesAndChangesWithTheMac(dark: Bool) async throws {
        let s = try await Screen(dark: dark)
        let id = try await s.computers("web")[0]
        for isDark in [dark, !dark] {
            s.window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            let ground = Paint.e1.swatch(Look(isDark: isDark))
            let card = try #require(s.card(id))
            for view in [s.view.canvas, card, s.history] as [NSView] {
                let color = try s.color(of: view, at: NSPoint(x: 3, y: 4))
                #expect(isNear(color, ground), "\(type(of: view)), dark: \(isDark), \(color)")
            }
            s.history.select(nil)
            let row = try #require(s.row("web"))
            let rest = try s.color(of: row, at: NSPoint(x: 4, y: 6))
            s.history.move(by: 1)
            let picked = try s.color(of: row, at: NSPoint(x: 4, y: 6))
            #expect(isNear(rest, ground) && isNear(picked, Paint.e3.swatch(Look(isDark: isDark))), "\(rest), \(picked)")
        }
        await s.close()
    }

    // MARK: History

    @Test func historyIsNarrowedByKindComputerAndText() async throws {
        let s = try await Screen()
        let ids = try await s.computers("web", "api")
        try await s.does(.start(computer: ids[0]))
        try await s.does(.createCheckpoint(computer: ids[0]))
        try await s.does(.allowHost(computer: ids[1], host: "example.com"))
        let all = s.titles
        #expect(all.first == "Allowed example.com on api" && all.count == s.history.visibleEntries.count, "the newest first")

        // The menu checks a kind, and its pill takes it off again.
        try s.click(s.history.filter)
        let menu = try #require(descendants(s.view).compactMap { $0 as? MenuSurface }.first)
        #expect(menu.items.filter { $0.kind == .choice }.map(\.title) == ["Checkpoint", "Network", "Secret", "Link", "Lifecycle", "web", "api"])
        menu.items.first { $0.id == "kind.Network" }?.onPick?()
        menu.close()
        s.draw()
        #expect(s.titles == ["Allowed example.com on api"] && s.history.filter.title == "Filter · 1")
        try s.click(try #require(descendants(s.history.pills).first { $0.accessibilityLabel() == "Remove Network" }))
        #expect(s.titles == all && s.history.pills.arrangedSubviews.isEmpty)

        s.windowState.historyComputers = [ids[0]]
        s.history.search.onChange?("checkpoint")
        s.draw()
        #expect(s.titles.count == 1 && s.titles[0].hasPrefix("Checkpoint #"))
        // With nothing left to erase, Backspace takes off the last filter.
        s.history.search.onDeleteWhenEmpty?()
        #expect(s.windowState.historyComputers.isEmpty)

        s.history.search.onChange?("nothing like this")
        try await s.shows("no match") { s.history.empty?.state == .noMatch }
        try s.click(try #require(descendants(s.history).first { $0.accessibilityLabel() == "Clear filters" }))
        #expect(s.titles == all && s.history.empty == nil && s.history.search.text.isEmpty)
        await s.close()
    }

    @Test func historySaysWhenItMayLackEntries() async throws {
        let s = try await Screen()
        _ = try await s.computers("web")[0]
        #expect(s.history.partial.isHidden)
        s.setHistoryPartial(true)
        try await s.shows("the notice") { !s.history.partial.isHidden }
        await s.close()
    }

    @Test func aChangeIsUndoneFromItsRow() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.allowHost(computer: id, host: "example.com"))
        let row = try #require(s.row("Allowed example.com"))
        #expect(row.undo.title == "Revoke" && row.undo.isEnabled)
        try s.click(row.undo)
        #expect(s.bridge.actions.isEmpty, "the row has only just come: the click was aimed at what stood there")
        try await Task.sleep(for: RowStanding.wait + .milliseconds(50))
        try s.click(row.undo)
        #expect(s.bridge.actions[.host(computer: id, host: "example.com")]?.kind == .revokeHost)
        try await s.shows("the spinner") { row.undo.isBusy }
        await s.close()
    }

    @Test func aRestoreIsAskedInItsRowAndCommandReturnAnswersIt() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        #expect(s.row("Checkpoint #")?.undo.isHidden == true, "its disk is what the newest holds")
        try await s.does(.createCheckpoint(computer: id))
        try await s.does(.stop(computer: id))
        let first = "Checkpoint #\(try #require(s.checkpoints(of: id).first?.id))"
        let row = try #require(s.row(first)), key = ActionKey.computer(id)
        #expect(row.undo.title.hasPrefix("Restore #") && row.bounds.height == 30)
        func press(_ button: KeyPath<HistoryEntryRow, OpticalButton>) throws -> Bool {
            try #require(s.row(first))[keyPath: button].accessibilityPerformPress()
        }
        #expect(try press(\.undo))
        let asked = try #require(s.row(first))
        #expect(s.bridge.actions.isEmpty && s.history.asking != nil)
        #expect(asked.bounds.height == 76)
        #expect(!asked.restore.isHiddenOrHasHiddenAncestor && asked.undo.isHiddenOrHasHiddenAncestor)
        try s.key(53, "\u{1b}")
        #expect(s.history.asking == nil && s.row(first)?.bounds.height == 30)

        #expect(try press(\.undo))
        try s.key(36, "\r", .command)
        #expect(s.bridge.actions[key]?.kind == .restoreCheckpoint)
        try await s.shows("the restore under way") { s.row(first)?.restore.isBusy == true && s.history.asking != nil }
        // It failed: the question stays, with why. Done, it goes.
        try await s.finish(.failed(.driverFailed))
        try await s.shows("the question again") { s.row(first).map { $0.restore.isEnabled && !$0.restore.isBusy } == true }
        #expect(s.history.asking != nil && s.bridge.sent(s.history.sent)?.text != nil)
        #expect(try press(\.restore))
        try await s.finish()
        try await s.shows("the answer") { s.history.asking == nil }

        // A question out of sight is brought back before it is answered.
        let other = "Checkpoint #\(try #require(s.checkpoints(of: id).last { !first.hasSuffix("#\($0.id)") }?.id))"
        try await s.shows("the other's offer") { s.row(other).map { !$0.undo.isHidden && $0.undo.isEnabled } == true }
        #expect(s.row(other)?.undo.accessibilityPerformPress() == true)
        s.windowState.historySearch = "nothing like this"
        s.draw()
        try s.key(36, "\r", .command)
        #expect(s.bridge.actions[key] == nil && s.windowState.historySearch.isEmpty)
        await s.close()
    }

    @Test func whatARowOfferedIsNotSentInAnotherHistory() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        try await s.does(.allowHost(computer: id, host: "example.com"))
        let first = try #require(s.checkpoints(of: id).first?.id), restore = try #require(s.row("Checkpoint #\(first)"))
        #expect(restore.undo.accessibilityPerformPress())
        s.draw()
        let revoke = try #require(s.row("Allowed example.com"))
        let old = [try #require(revoke.undo.onPress), try #require(restore.restore.onPress)]

        s.rebuild()
        let callsBefore = s.backend.recordedActions.count
        for press in old { press() }
        #expect(s.backend.recordedActions.count == callsBefore && s.bridge.actions.isEmpty)
        #expect(s.windowState.toasts.items.filter { $0.message == UserText.otherHistory }.count == 2)
        await s.close()
    }

    @Test func earlierHistoriesStandUnderAHeadingOfTheirOwn() {
        func entry(_ id: String, _ source: HistorySource = .record(lineSeq: 1, of: nil)) -> HistoryEntry {
            HistoryEntry(id: id, eventSeq: 1, time: .now, computer: 2, category: .lifecycle, title: id, kind: .fact, source: source, revert: nil)
        }
        let now = [entry("b:9"), entry("event:8", .liveEvent), entry("b:7")], earlier = [entry("a:9"), entry("line:engine:3")]
        #expect(HistoryPane.rows(now + earlier, in: "b") == now.map { .entry($0) } + [.earlier] + earlier.map { .entry($0) })
        #expect(HistoryPane.rows(now, in: "b") == now.map { .entry($0) })
        #expect(HistoryPane.rows([], in: "b").isEmpty)
        // Computer 2 was another one then: its entry marks the moment, and no lane.
        #expect(OverviewView.crosshair(at: now[0], in: "b")?.computer == 2)
        #expect(OverviewView.crosshair(at: earlier[0], in: "b").map { $0.computer == nil } == true)
    }

    @Test func theRowsInViewStayWhileNewOnesArriveAbove() async throws {
        let s = try await Screen(height: 480)
        let id = try await s.computers("web")[0]
        for n in 0..<14 { try await s.does(.allowHost(computer: id, host: "h\(n).example.com")) }
        let table = s.history.table, clip = try #require(table.enclosingScrollView).contentView
        try await s.does(.allowHost(computer: id, host: "new.example.com"))
        #expect(clip.bounds.minY == 0 && s.titles[0].contains("new.example.com"), "the newest stays in view")

        #expect(table.rect(ofRow: 0).width == clip.bounds.width, "whether or not the Mac shows its scroll bars")

        clip.scroll(to: NSPoint(x: 0, y: 95))
        let top = s.titles[table.row(at: NSPoint(x: 0, y: 95))]
        try await s.does(.allowHost(computer: id, host: "newer.example.com"))
        #expect(s.titles[0].contains("newer.example.com") && clip.bounds.minY == 125)
        #expect(s.titles[table.row(at: NSPoint(x: 0, y: clip.bounds.minY))] == top)
        await s.close()
    }
}
