import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The workspace of a computer as AppKit has it: the real views over a fake engine, in a window far from
// every screen, driven by the events AppKit would send.

/// A window that is seen and has the keyboard, whatever the Mac shows.
private final class SeenWindow: NSWindow {
    /// The workspace in it, which has an Escape that nothing in the window took, as the window's controller
    /// gives it.
    weak var workspace: WorkspaceView?
    override var isKeyWindow: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
    override func keyDown(with event: NSEvent) {
        if !Key.isEscape(event) || workspace?.takeEscape() != true { super.keyDown(with: event) }
    }
}

@MainActor
private final class Desk {
    static let base: Int64 = 1_764_000_000_000_000_000, second: Int64 = 1_000_000_000

    let h = Harness()
    let shell = ShellState()
    let window: SeenWindow
    /// What holds the workspace in the window, under what floats over it.
    let floor = NSView()
    private(set) var view: WorkspaceView!
    private(set) var id: UInt64 = 0

    init(width: CGFloat = 1400, height: CGFloat = 760) async throws {
        _ = NSApplication.shared
        window = SeenWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        floor.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.contentView = floor
        window.orderFrontRegardless()
        try await h.start()
    }

    var store: RavineStore { h.store }
    var engine: FakeEngine { h.engine }
    var spine: SpineView { view.spine }
    var bar: LensBar { view.bar }
    var table: RowTable { view.lensView.table! }
    var inspector: Inspector { view.lensView.inspector }
    var history: String? { store.projection?.history }

    /// Shows computer `id` as the app does when it is opened.
    func open(_ id: UInt64) {
        self.id = id
        view?.removeFromSuperview()
        view = WorkspaceView(store: store, shell: shell, computer: id)
        view.frame = floor.bounds
        view.autoresizingMask = [.width, .height]
        floor.addSubview(view)
        window.workspace = view
        store.openComputer(id)
        draw()
    }

    func close() async {
        view?.removeFromSuperview()
        window.close()
        await h.stop()
    }

    /// Lays out and draws what changed, as the end of a turn of the run loop does.
    func draw() {
        floor.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func shows(_ what: String, _ condition: @escaping () -> Bool) async throws {
        // Shorter than the 2 seconds between two readings of the record: one would hide a change that the
        // views did not notice themselves.
        try await waitUntil(what, timeout: .milliseconds(1500)) {
            self.draw()
            return condition()
        }
    }

    // MARK: The record

    static func line(
        _ seq: UInt64, _ c: UInt64, _ kind: String, _ fields: [String: Any] = [:], at seconds: Int64? = nil, outside: String? = "boundary",
        inside: String? = nil
    ) -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: c, timeNs: base + (seconds ?? Int64(seq)) * second, kind: kind,
            is: inside == nil ? "fact" : "report", fields: fields.merging(["computer_id": c]) { own, _ in own },
            outside: inside == nil ? outside : nil, inside: inside)
    }

    static func file(_ seq: UInt64, _ c: UInt64, _ path: String, at seconds: Int64? = nil) -> RecordLine {
        line(seq, c, "file_change", ["op": "create", "path": path, "size": 10], at: seconds, outside: "disk_tap")
    }

    static func host(_ seq: UInt64, _ c: UInt64, _ host: String, refused: Bool = false) -> RecordLine {
        line(seq, c, "host_reached", ["host": host, "denied": refused, "bytes_out": 100, "bytes_in": 2000])
    }

    static func checkpoint(_ seq: UInt64, _ c: UInt64, _ id: UInt64, parent: UInt64?) -> RecordLine {
        line(seq, c, "computer_checkpoint", ["checkpoint": id, "parent": Wire.null(parent), "taken": true], outside: nil)
    }

    /// Puts `lines` in the record of `c` after its events, and reads them.
    func write(_ lines: [RecordLine], of c: UInt64, checkpoints: [(id: UInt64, parent: UInt64?, seconds: Int64)]? = nil) async {
        engine.locked {
            engine.extraRecordLines[c] = lines
            if let checkpoints {
                engine.checkpoints[c] = checkpoints.map {
                    FakeEngine.Checkpoint(id: $0.id, parent: $0.parent, createdAtNs: Self.base + $0.seconds * Self.second)
                }
            }
        }
        await store.loadRecords(computer: c, full: true)
        await store.loadCheckpoints(computer: c)
        draw()
    }

    /// A computer that runs, shown live, with `lines` in its record.
    @discardableResult
    func computer(_ name: String = "web", checkpoints: [(UInt64, UInt64?, Int64)]? = nil, _ lines: (UInt64) -> [RecordLine]) async throws -> UInt64 {
        let c = try await h.setUpComputer(name)
        engine.locked { engine.autoFinish = true }
        await store.submitAnswered(.start(computer: c), history: history)
        engine.locked { engine.autoFinish = false }
        try await h.converge("start")
        await write(lines(c), of: c, checkpoints: checkpoints)
        open(c)
        let last = lines(c).last?.seq
        try await shows("the record") { last == nil || self.view.record.model.rows.last.map { $0.id.seq >= last! } == true }
        return c
    }

    /// A check found damage from line `seq` on, or the record so damaged that no line is named when nil.
    func damage(_ c: UInt64, at seq: UInt64?) {
        mend(c)
        store.feed(c).settleVerify(seq.map { seq in
            .success(Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 16, "first_bad_seq": seq] as [String: Any]))
        } ?? .failure(.failed(.logDamaged, message: "log_damaged")))
        draw()
    }

    func mend(_ c: UInt64) {
        store.feed(c).settleVerify(.success(Wire.decode(
            RecordVerify.self, ["ok": true, "checked_lines": 16, "first_bad_seq": NSNull()] as [String: Any])))
        draw()
    }

    /// Sends `actions` one after the other, and waits until the engine carried each out.
    func done(_ actions: UserAction...) async throws {
        for action in actions {
            engine.locked { engine.autoFinish = true }
            await store.submitAnswered(action, history: history)
            engine.locked { engine.autoFinish = false }
            try await h.converge("\(action.kind)")
        }
    }

    /// The rows shown, the newest first.
    var rows: [RowContent] { (0..<table.page.count).map(table.page.row) }
    var lines: [String] { rows.map { $0.isSection ? "— \($0.copied)" : $0.copied } }
    func place(_ words: String) -> Int? { rows.firstIndex { $0.copied.contains(words) } }

    func select(_ words: String) throws {
        let at = try #require(place(words), "no row says \(words): \(lines)")
        table.select(table.page.id(at: at))
        table.onSelect?(table.page.id(at: at))
        draw()
    }

    // MARK: Events

    /// Sends a key to the window, which gives it to what has the keyboard and then to its views.
    func key(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
        // The app asks the views for a key held with Command first, and then the window for any other.
        window.take(event) { [floor, window] in if !flags.contains(.command) || !floor.performKeyEquivalent(with: $0) { window.sendEvent($0) } }
        draw()
    }

    func escape() throws { try key(53, "\u{1b}") }

    /// Every view under `root`, itself too.
    func views<V: NSView>(_ type: V.Type, in root: NSView? = nil) -> [V] {
        let root = root ?? floor
        return ((root as? V).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
    }

    func says(_ words: String, in root: NSView? = nil) -> Bool {
        views(NSTextField.self, in: root).contains { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains(words) }
    }

    /// Follows a link of the inspector.
    func follow(_ words: String) throws {
        let press = try #require(
            views(Pressable.self, in: inspector).first { $0.accessibilityLabel()?.contains(words) == true }, "no link says \(words)")
        press.onPress?()
        draw()
    }

    /// The picture of the bench, and how many of its pixels in `band` are of `swatch`.
    func pixels(of swatch: Swatch, inRowsFrom top: CGFloat, to bottom: CGFloat, from x: CGFloat = 0) throws -> Int {
        draw()
        let canvas = spine.canvas, width = Int(canvas.bounds.width), height = Int(canvas.bounds.height)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        try #require(canvas.layer).render(in: context)
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        var count = 0
        for y in Int(top)..<Int(bottom) {
            for x in Int(x)..<width {
                let at = (y * width + x) * 4
                let near = zip([swatch.red, swatch.green, swatch.blue], 0..<3).allSatisfy { abs(Double(bytes[at + $1]) / 255 - $0) < 0.08 }
                if near, bytes[at + 3] > 200 { count += 1 }
            }
        }
        return count
    }
}

@Suite(.serialized) @MainActor struct AppKitWorkspaceTests {
    // MARK: The spine

    /// `main` with checkpoints #1 and #2, and `fork` made from #2, each with lines of its own.
    private func forked(_ desk: Desk) async throws -> (main: UInt64, fork: UInt64) {
        let main = try await desk.h.setUpComputer("main")
        await desk.write(
            [Desk.file(1000, main, "/a"), Desk.checkpoint(1010, main, 101, parent: nil), Desk.file(1100, main, "/b"),
             Desk.checkpoint(1200, main, 102, parent: 101), Desk.file(1300, main, "/after")],
            of: main, checkpoints: [(101, nil, 1010), (102, 101, 1200)])
        desk.engine.locked { desk.engine.autoFinish = true }
        await desk.store.submitAnswered(.fork(computer: main, checkpoint: 102, name: "fork"), history: desk.history)
        desk.engine.locked { desk.engine.autoFinish = false }
        try await desk.h.converge("fork")
        let fork = try #require(desk.store.projection?.computers.first { $0.name == "fork" }?.id)
        await desk.write([Desk.file(1500, fork, "/own"), Desk.file(1900, fork, "/newest")], of: fork)
        desk.open(fork)
        return (main, fork)
    }

    /// Damage to the record of a computer this one was forked from is damage to its past: the rail is carmine
    /// from there up to now. The earliest counts, and what the other did after the fork does not.
    @Test func damageToAComputerForkedFromTurnsTheSpineCarmine() async throws {
        let desk = try await Desk()
        let (main, fork) = try await forked(desk)
        let carmine = Palette(isDark: true).swatch(.carmine)
        func damaged() throws -> Int { try desk.pixels(of: carmine, inRowsFrom: 9, to: 14) }
        try await desk.shows("the bench") { desk.spine.canvas.model?.lineage.count == 2 }
        #expect(desk.spine.canvas.model?.verifyFailTimeNs == nil)
        #expect(try damaged() == 0)

        // After the fork: it is not in the past of the fork.
        desk.damage(main, at: 1300)
        #expect(desk.spine.canvas.model?.verifyFailTimeNs == nil && desk.bar.tabs[0].alert == nil)
        #expect(try damaged() == 0)

        desk.damage(main, at: 1100)
        try await desk.shows("the damage above") { desk.spine.canvas.model?.verifyFailTimeNs == Desk.base + 1100 * Desk.second }
        #expect(desk.bar.tabs[0].alert == "Record damaged", "the tab says what the spine does")
        #expect(try damaged() > 100, "the rail stays as it was though its past is damaged")

        // Its own damage comes later: the earlier one still counts, also when it is the second one found.
        desk.damage(fork, at: 1900)
        #expect(desk.spine.canvas.model?.verifyFailTimeNs == Desk.base + 1100 * Desk.second)
        desk.mend(main)
        try await desk.shows("its own damage") { desk.spine.canvas.model?.verifyFailTimeNs == Desk.base + 1900 * Desk.second }
        await desk.close()
    }

    /// Damage nobody can place is damage from the start, whether the check names no line or the record of the
    /// computer above is not held; a check that could not run found none.
    @Test func damageThatCannotBePlacedCountsFromTheStart() async throws {
        let desk = try await Desk()
        let (main, fork) = try await forked(desk)
        let carmine = Palette(isDark: true).swatch(.carmine)
        func damaged() throws -> Int { try desk.pixels(of: carmine, inRowsFrom: 9, to: 14) }
        try await desk.shows("the bench") { desk.spine.canvas.model?.lineage.count == 2 }
        let start = try #require(desk.spine.canvas.model?.lineage.first?.startNs)

        desk.store.feed(main).settleVerify(.failure(.failed(.engineUnreachable, message: "")))
        desk.draw()
        #expect(desk.store.feed(main).verifyFailure?.couldNotCheck == true)
        #expect(desk.spine.canvas.model?.verifyFailTimeNs == nil && desk.bar.tabs[0].alert == nil)

        desk.damage(main, at: nil)
        try await desk.shows("damage to all of it") { desk.spine.canvas.model?.verifyFailTimeNs == start }
        #expect(desk.spine.canvas.model?.verifyFailSeq == nil && desk.bar.tabs[0].alert == "Record damaged")
        #expect(try damaged() > 100)
        let all = RecordDamage(desk.store, of: fork), line = RecordLineID(scope: .computer(main), seq: 1000)
        #expect(all.covers(line) && !all.begins(at: line) && !all.covers(RecordLineID(scope: .computer(fork), seq: 1500)))

        // Dropped since, it is still what this one came from.
        desk.mend(main)
        try await desk.shows("none") { desk.spine.canvas.model?.verifyFailTimeNs == nil }
        try await desk.done(.fork(computer: fork, checkpoint: 102, name: "leaf"))
        let leaf = try #require(desk.store.projection?.computers.first { $0.name == "leaf" }?.id)
        await desk.write([Desk.file(2000, leaf, "/leaf")], of: leaf)
        try await desk.done(.stop(computer: fork), .drop(computer: fork))
        desk.open(leaf)
        try await desk.shows("the bench of the leaf") { desk.spine.canvas.model?.lineage.last?.isOwn == true }
        #expect(desk.store.projection?.computer(fork) == nil && desk.store.forkAncestors(of: leaf) == [fork, main])
        #expect(desk.spine.canvas.model?.lineage.contains { $0.computerId == main } == false, "nothing shown names it any more")
        desk.damage(main, at: 1100)
        let first = try #require(desk.spine.canvas.model?.lineage.first?.startNs)
        try await desk.shows("the damage above it") { desk.spine.canvas.model?.verifyFailTimeNs == first }
        #expect(try damaged() > 100 && desk.bar.tabs[0].alert == "Record damaged")
        await desk.close()
    }

    /// In a receipt across the fork each record is damaged from its own line up: the other one still holds.
    @Test func aDamagedLineMarksTheRowsOfItsOwnRecordAlone() async throws {
        let desk = try await Desk()
        let (main, fork) = try await forked(desk)
        await desk.write(
            [Desk.file(1500, fork, "/own"), Desk.checkpoint(1600, fork, 201, parent: 102)], of: fork, checkpoints: [(201, 102, 1600)])
        desk.store.openReceipt(computer: fork, span: ReceiptSpan(from: 101, to: 201))
        try await desk.shows("both records") { desk.place("/own") != nil && desk.place("/b") != nil }
        #expect(desk.rows.contains { $0.isSection && $0.copied.contains("main") })
        desk.damage(main, at: 1200)
        func isDamaged(_ words: String) -> Bool? { desk.place(words).map { desk.rows[$0].damaged } }
        try await desk.shows("the damage") { isDamaged("#102 taken") == true }
        #expect(isDamaged("/b") == false && isDamaged("/own") == false)
        #expect(desk.rows[try #require(desk.place("#102 taken"))].breaksChain)

        // With no line named none of that record holds, and no line of it is where it breaks.
        desk.damage(main, at: nil)
        try await desk.shows("all of it") { isDamaged("/b") == true }
        #expect(isDamaged("#102 taken") == true && isDamaged("/own") == false && !desk.rows.contains(where: \.breaksChain))
        await desk.close()
    }

    /// A gap that may hide a change of a file is damaged with the record it is a line of.
    @Test func aGapOfAComputerAboveIsDamagedWithItsRecord() async throws {
        let desk = try await Desk()
        let main = try await desk.h.setUpComputer("main")
        await desk.write(
            [Desk.checkpoint(1010, main, 101, parent: nil),
             Desk.line(1100, main, "gap", ["count": 12, "source": "disk_tap", "why": "ring full"], outside: "recorder"),
             Desk.checkpoint(1200, main, 102, parent: 101)],
            of: main, checkpoints: [(101, nil, 1010), (102, 101, 1200)])
        try await desk.done(.fork(computer: main, checkpoint: 102, name: "fork"))
        let fork = try #require(desk.store.projection?.computers.first { $0.name == "fork" }?.id)
        await desk.write([Desk.checkpoint(1600, fork, 201, parent: 102)], of: fork, checkpoints: [(201, 102, 1600)])
        desk.open(fork)
        desk.store.openReceipt(computer: fork, span: ReceiptSpan(from: 101, to: 201))
        desk.store.selectLens(.diff, computer: fork)
        try await desk.shows("the gap") { desk.rows.contains { $0.kind == .gap && !$0.damaged } }
        desk.damage(main, at: 1050)
        try await desk.shows("its damage") { desk.rows.contains { $0.kind == .gap && $0.damaged } }
        await desk.close()
    }

    /// A total is no surer than the lines it counts: a host and a call that hold a line after the break say so,
    /// also when the break is in the record of the computer above, and those before it or beside it do not.
    @Test func hostsAndCallsThatHoldADamagedLineAreDamaged() async throws {
        let desk = try await Desk()
        func call(_ seq: UInt64, _ c: UInt64, _ name: String, _ status: Int) -> [RecordLine] {
            let own: [String: Any] = ["conversation": name, "request": 1]
            return [Desk.line(seq, c, "model_call", own.merging(["side": "request", "model": "m-1"]) { $1 }),
                    Desk.line(seq + 1, c, "model_call", own.merging(["side": "reply", "status": status]) { $1 })]
        }
        let main = try await desk.h.setUpComputer("main")
        await desk.write(
            [Desk.checkpoint(1010, main, 101, parent: nil), Desk.host(1100, main, "before.example"), Desk.host(1101, main, "both.example")]
                + call(1110, main, "before", 201) + [Desk.host(1150, main, "both.example")] + call(1160, main, "after", 202)
                + [Desk.checkpoint(1200, main, 102, parent: 101)],
            of: main, checkpoints: [(101, nil, 1010), (102, 101, 1200)])
        try await desk.done(.fork(computer: main, checkpoint: 102, name: "fork"))
        let fork = try #require(desk.store.projection?.computers.first { $0.name == "fork" }?.id)
        await desk.write(
            [Desk.host(1500, fork, "own.example")] + call(1510, fork, "own", 203) + [Desk.checkpoint(1600, fork, 201, parent: 102)],
            of: fork, checkpoints: [(201, 102, 1600)])
        desk.open(fork)
        desk.store.openReceipt(computer: fork, span: ReceiptSpan(from: 101, to: 201))
        func damaged() -> [String] { desk.rows.filter(\.damaged).map(\.copied) }
        let says = InspectorBlock.standing(.fact, damaged: true, "Holds lines after the break; not verified")

        desk.store.selectLens(.network, computer: fork)
        try await desk.shows("the hosts") { desk.rows.count == 3 }
        #expect(damaged() == [])
        desk.damage(main, at: 1150)
        try await desk.shows("the damaged host") { damaged() == ["both.example"] }
        #expect(desk.rows[try #require(desk.place("both.example"))].accessibilityLabel.hasPrefix("VERIFY FAILED, both.example"))
        try desk.select("both.example")
        #expect(desk.inspector.blocks.contains(says))
        try desk.select("before.example")
        #expect(!desk.inspector.blocks.contains(says))

        desk.store.selectLens(.traffic, computer: fork)
        try await desk.shows("the damaged call") { damaged() == ["reply 202 · 0 tool calls"] }
        #expect(desk.rows.filter { $0.isSection && $0.copied.hasSuffix(" · damaged") }.count == 1, "\(desk.lines)")
        try desk.select("reply 202")
        #expect(desk.inspector.blocks.contains(says))
        try desk.select("reply 203")
        #expect(!desk.inspector.blocks.contains(says))

        // The status of a call can stand in the line of its connection alone, after the break.
        let own: [String: Any] = ["id": 9, "request": 1, "conversation": "split"]
        await desk.write(
            [Desk.line(1500, fork, "model_call", own.merging(["side": "request", "model": "m-1"]) { $1 }),
             Desk.line(1501, fork, "reply", ["id": 9, "request": 1, "status": 204, "host": "a.example"]),
             Desk.checkpoint(1600, fork, 201, parent: 102)],
            of: fork, checkpoints: [(201, 102, 1600)])
        desk.damage(fork, at: 1501)
        try await desk.shows("the reply of the connection") { damaged().contains("reply 204 · 0 tool calls") }
        desk.mend(fork)

        // With no line named none of that record holds; the fork's own still does.
        desk.damage(main, at: nil)
        try await desk.shows("all calls of main") { Set(damaged()) == ["reply 201 · 0 tool calls", "reply 202 · 0 tool calls"] }
        desk.mend(main)
        try await desk.shows("no damage") { damaged() == [] }
        await desk.close()
    }

    // MARK: History

    /// Every control does what it does in the history it was drawn in: in the next one the same numbers name
    /// other things, and nothing is sent.
    @Test func whatWasDrawnInOneHistoryIsSentInNoOther() async throws {
        let desk = try await Desk()
        let id = try await desk.computer(checkpoints: [(101, nil, 1100), (102, 101, 1200)]) { c in
            [Desk.checkpoint(1100, c, 101, parent: nil), Desk.checkpoint(1200, c, 102, parent: 101)]
        }
        let before = try #require(desk.history)
        var presses: [(String, @MainActor () -> Void)] = []
        func keep(_ name: String, _ press: (@MainActor () -> Void)?) throws { presses.append((name, try #require(press, "\(name)"))) }
        try keep("checkpoint", desk.spine.checkpoint.onPress)
        try keep("pause", desk.spine.pause.onPress)
        try keep("resume", desk.spine.resume.onPress)
        try keep("start", desk.spine.start.onPress)
        desk.spine.openMore()
        for kind in ["stop", "drop"] { try keep(kind, desk.spine.openMenu?.items.first { $0.id == kind }?.onPick) }
        desk.spine.closePopovers()
        desk.store.openReceipt(computer: id, span: ReceiptSpan(from: 101, to: 102))
        try await desk.shows("the receipt") { !desk.spine.copyPlaceIsHidden }
        try keep("restore", desk.spine.restore.onPress)
        var files: [String] = []
        desk.spine.chooseFile = { name, _, _, then in
            files.append(name)
            then(URL(fileURLWithPath: "/tmp/never-written-\(name)"))
        }
        desk.spine.openExport()
        for item in desk.spine.openMenu?.items ?? [] where item.id.hasPrefix("export.") { try keep(item.id, item.onPick) }
        try keep("copy", desk.spine.copy.onPress)
        desk.spine.openEnds()
        try keep("ends", desk.spine.openMenu?.items.first { $0.id.hasPrefix("start.") }?.onPick)
        var copied: [String] = []
        desk.spine.copyText = { copied.append($0) }
        // A form open since then, too.
        let form = ForkForm(desk.store, try #require(desk.spine.row), 102, before)

        desk.engine.rebuild()
        try await desk.h.converge("the next history")
        #expect(desk.history != before && desk.store.projection?.computer(id) != nil)
        await desk.write([Desk.checkpoint(1100, id, 101, parent: nil)], of: id, checkpoints: [(101, nil, 1100), (102, 101, 1200)])
        let calls = desk.engine.locked { desk.engine.clientCalls }, scope = desk.store.scope(of: id)
        for (name, press) in presses {
            desk.shell.cancelConfirmation()
            press()
            if let asked = desk.shell.pendingConfirmation {
                #expect(asked.history == before, "\(name) asks in the live history")
                #expect(!asked.holds(in: desk.store))
            }
        }
        desk.floor.addSubview(form)
        desk.draw()
        form.submit.onPress?()
        #expect(!form.submit.isEnabled && form.problem.stringValue == UserText.otherHistory)
        for _ in 0..<20 { await Task.yield() }
        #expect(desk.engine.locked { desk.engine.clientCalls } == calls, "a press of the history before reached the engine")
        #expect(desk.store.actions.isEmpty && copied.isEmpty)
        #expect(desk.engine.reads(of: "export:101-102").isEmpty)
        #expect(files.isEmpty && !desk.spine.fileExport.isBusy, "a file was asked for of a receipt of the history before")
        #expect(desk.store.scope(of: id) == scope, "a receipt of the history before was opened")
        await desk.close()
    }

    /// A key does what it does in the history on screen, though another took its place since: the workspace is
    /// out of its window here, so nothing draws it again.
    @Test func aKeyIsPressedInTheHistoryOnScreen() async throws {
        let desk = try await Desk()
        let id = try await desk.computer(checkpoints: [(101, nil, 1100), (102, 101, 1200)]) { c in
            [Desk.checkpoint(1100, c, 101, parent: nil), Desk.checkpoint(1200, c, 102, parent: 101)]
        }
        let view = try #require(desk.view)
        func press(_ code: UInt16, _ letter: String, _ flags: NSEvent.ModifierFlags = []) throws {
            view.keyDown(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: letter,
                charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code)))
        }
        view.removeFromSuperview()
        let before = view.spine.history
        desk.engine.rebuild()
        try await desk.h.converge("the next history")
        desk.engine.locked { desk.engine.autoFinish = true }
        await desk.store.submitAnswered(.start(computer: id), history: desk.history)
        desk.engine.locked { desk.engine.autoFinish = false }
        try await desk.h.converge("it runs there too")
        #expect(before != nil && view.spine.history == before && desk.history != before)
        #expect(desk.store.projection?.computer(id)?.state == .running)
        let calls = desk.engine.locked { desk.engine.clientCalls }
        try press(17, "t")
        #expect(desk.engine.locked { desk.engine.clientCalls } == calls && desk.store.actions.isEmpty)
        #expect(desk.store.toasts.items.last?.message == UserText.otherHistory)
        #expect(view.receipt(.copy) == false)
        // What the bench and R offer are checkpoints of that history too, and a click on a line is one of its lines.
        view.spine.canvas.onOpenReceipt?(ReceiptSpan(from: 101, to: 102))
        try press(15, "r")
        #expect(desk.store.scope(of: id).isLive)
        view.spine.canvas.onJump?(3, Desk.base + 1150 * Desk.second)
        #expect(desk.shell.pendingRecordNavigation == nil && desk.store.scope(of: id).isLive)
        await desk.close()
    }

    /// A line picked, a run opened and the receipt shown last are of one history: another gives their numbers
    /// to other things.
    @Test func nothingPickedInOneHistoryIsPickedInTheNext() async throws {
        let desk = try await Desk()
        let id = try await desk.computer(checkpoints: [(101, nil, 1100), (102, 101, 1200)]) { c in
            [Desk.checkpoint(1100, c, 101, parent: nil), Desk.host(1150, c, "a.example"), Desk.checkpoint(1200, c, 102, parent: 101)]
        }
        desk.store.openReceipt(computer: id, span: ReceiptSpan(from: 101, to: 102))
        try await desk.shows("the receipt") { desk.bar.scope.title == "#101 → #102" }
        try desk.select("a.example")
        desk.spine.openEnds()
        #expect(desk.view.record.picked != nil && desk.spine.hasPopover)
        desk.engine.rebuild()
        try await desk.h.converge("the next history")
        desk.engine.locked { desk.engine.checkpoints[id] = [] }
        await desk.store.loadCheckpoints(computer: id)
        try await desk.shows("nothing picked") { desk.view.record.picked == nil }
        #expect(!desk.spine.hasPopover)
        desk.store.returnToLive(computer: id)
        try await desk.shows("no receipt to go back to") { !desk.bar.scope.isEnabled }
        await desk.close()
    }

    // MARK: Escape

    /// Escape closes one thing at a time, the topmost first.
    @Test func escapeClosesTheTopmostThingFirst() async throws {
        let desk = try await Desk()
        let id = try await desk.computer { c in (0..<4).map { Desk.host(1000 + $0, c, "h\($0).example") } }
        desk.view.filter.text = "example"
        try await desk.shows("the hosts") { desk.view.record.isCurrent && desk.lines.count == 4 }
        try desk.select("h2.example")
        desk.shell.setInspectorOpen(true, computer: id, lens: .record)
        // What opens takes the place of what was open.
        #expect(desk.spine.aperture.accessibilityPerformPress() && desk.spine.aperture.hasPreview)
        desk.spine.openMore()
        desk.draw()
        let menu = try #require(desk.spine.openMenu)
        #expect(!desk.spine.aperture.hasPreview)

        // The menu has the keyboard.
        try desk.escape()
        #expect(!menu.isOpen)
        desk.spine.openFork(try #require(desk.spine.row), at: 1, desk.history, under: desk.spine.more)
        let card = try #require(desk.spine.card)
        #expect(desk.window.firstResponder is NSTextView, "the name of the fork has the keyboard")
        try desk.escape()
        #expect(!card.isOpen && !desk.spine.hasPopover)

        #expect(desk.view.showsInspector)
        #expect(desk.spine.aperture.accessibilityPerformPress())
        #expect(desk.view.takeEscape(), "the preview of the aperture")
        #expect(!desk.spine.aperture.closePreview(), "it was closed")
        #expect(desk.view.showsInspector && desk.view.record.picked != nil)
        try desk.escape()
        #expect(!desk.view.showsInspector && desk.view.record.picked != nil)
        try desk.escape()
        #expect(desk.view.record.picked == nil && desk.table.selection == nil && desk.view.filter.text == "example")
        try desk.escape()
        #expect(desk.view.filter.text.isEmpty)
        #expect(!desk.view.takeEscape(), "the rest is the window's")

        // A dock is closed before a pick: the window has that one.
        try await desk.shows("every line") { desk.view.record.isCurrent }
        try desk.select("h1.example")
        desk.shell.openBoundary(for: id)
        #expect(!desk.view.takeEscape() && desk.view.record.picked != nil)
        await desk.close()
    }

    /// What lies over the window is the window's: under it nothing closes. An inspector with nothing in it is
    /// still in front of the search.
    @Test func escapeLeavesWhatIsUnderAPanelAndClosesAnEmptyInspectorBeforeTheSearch() async throws {
        let desk = try await Desk()
        let id = try await desk.computer { c in [Desk.host(1000, c, "a.example")] }
        desk.view.filter.text = "example"
        desk.shell.setInspectorOpen(true, computer: id, lens: .record)
        desk.draw()
        #expect(desk.view.record.selected == nil && desk.view.showsInspector)
        desk.spine.openMore()
        desk.shell.open(.jumpTo)
        #expect(!desk.view.takeEscape() && desk.spine.hasPopover)
        desk.shell.close()
        desk.shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: id, history: desk.history))
        #expect(!desk.view.takeEscape() && desk.spine.hasPopover)
        desk.shell.cancelConfirmation()
        #expect(desk.view.takeEscape() && !desk.spine.hasPopover && desk.view.showsInspector)
        #expect(desk.view.takeEscape() && !desk.view.showsInspector && desk.view.filter.text == "example")
        #expect(desk.view.takeEscape() && desk.view.filter.text.isEmpty)
        await desk.close()
    }

    /// While something lies over the workspace its keys are not the workspace's.
    @Test func noShortcutReachesTheWorkspaceUnderWhatLiesOverIt() async throws {
        let desk = try await Desk()
        let id = try await desk.computer(checkpoints: [(101, nil, 1100), (102, 101, 1200)]) { c in
            [Desk.checkpoint(1100, c, 101, parent: nil), Desk.checkpoint(1200, c, 102, parent: 101)]
        }
        desk.store.openReceipt(computer: id, span: ReceiptSpan(from: 101, to: 102))
        try await desk.shows("the receipt") { !desk.spine.copyPlaceIsHidden }
        var copied = 0
        desk.spine.copyText = { _ in copied += 1 }
        func isLeftAlone(_ what: String) throws {
            let menu = desk.spine.openMenu
            for (code, letter, flags) in [
                (34, "i", .command), (8, "c", [.command, .shift]), (14, "e", [.command, .shift]), (11, "b", []), (15, "r", []),
            ] as [(UInt16, String, NSEvent.ModifierFlags)] {
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: desk.window.windowNumber, context: nil,
                    characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
                #expect(!desk.view.performKeyEquivalent(with: event), "\(letter) under \(what)")
                if flags.isEmpty { desk.view.keyDown(with: event) }
            }
            #expect(!desk.view.showsInspector && desk.shell.dock(for: .computer(id)) == nil, "under \(what)")
            #expect(!desk.spine.receiptCopy.isCopying && desk.spine.openMenu === menu && !desk.store.scope(of: id).isLive, "under \(what)")
        }
        desk.shell.open(.jumpTo)
        try isLeftAlone("a panel")
        desk.shell.close()
        desk.shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: id, history: desk.history))
        try isLeftAlone("a question")
        desk.shell.cancelConfirmation()
        desk.spine.openMore()
        try isLeftAlone("a menu of the spine")
        desk.spine.openFork(try #require(desk.spine.row), at: 102, desk.history, under: desk.spine.fork)
        try isLeftAlone("a card")
        desk.spine.closePopovers()
        #expect(desk.spine.aperture.accessibilityPerformPress())
        try isLeftAlone("the preview of the aperture")
        desk.spine.closePopovers()
        desk.bar.tabs[0].onPress?()
        desk.draw()
        desk.bar.kinds.onPress?()
        try isLeftAlone("a menu of the bar")
        desk.views(MenuSurface.self).first?.close()

        // With nothing over it they are the workspace's again.
        try desk.key(34, "i", .command)
        #expect(desk.view.showsInspector)
        try desk.key(8, "c", [.command, .shift])
        try await desk.shows("the copy") { copied == 1 }
        await desk.close()
    }

    /// In the window of the app: what the workspace leaves, the window closes, and the receipt comes last.
    @Test func theWindowClosesWhatTheWorkspaceLeaves() async throws {
        let fleet = try FleetHarness(remotes: [:]), model = ShellModel(fleet: fleet.fleet, shell: ShellState())
        fleet.fleet.start()
        try await fleet.settle(.local, fleet.localEngine, "this Mac live")
        try await fleet.run(.setUpComputer(name: "web", networkMode: .limited), on: .local, fleet.localEngine)
        let id = try #require(model.store.projection?.computers.first?.id)
        final class Place { var view: WorkspaceView? }
        let place = Place()
        let window = SeenWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: false)
        let controller = MainWindowController(model, slots: ShellSlots(
            overview: { NSView() },
            workspace: { id in
                let view = WorkspaceView(store: model.store, shell: model.shell, computer: id, fleet: model.fleet, host: model.host)
                place.view = view
                return view
            },
            dock: { _, _ in NSView() }, panel: { _ in nil }, receipt: { command, _ in place.view?.receipt(command) ?? false }),
            window: window, autosaveName: nil)
        window.setFrame(NSRect(x: -20_000, y: -20_000, width: 1500, height: 760), display: false)
        fleet.localEngine.locked {
            fleet.localEngine.checkpoints[id] = [.init(id: 101, parent: nil, createdAtNs: Desk.base)]
        }
        await model.store.loadCheckpoints(computer: id)
        model.store.openComputer(id)
        controller.fill(window)
        func shows(_ what: String, _ condition: @escaping () -> Bool) async throws {
            try await waitUntil(what, timeout: .seconds(4)) {
                window.layoutIfNeeded()
                return condition()
            }
        }
        func escape() throws {
            window.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
        }
        try await shows("the workspace") { place.view?.window === window }
        let view = try #require(place.view)
        model.store.selectLens(.network, computer: id)
        model.store.openReceipt(computer: id, span: ReceiptSpan(endingAt: 101))
        model.shell.openBoundary(for: id)
        model.shell.setInspectorOpen(true, computer: id, lens: .network)
        // The dock covers the end of the stage: all but the spine keeps beside it.
        try await shows("the dock") { view.safeAreaInsets.right == 360 && view.bar.frame.maxX + 340 == view.bounds.width - 360 }
        #expect(view.spine.frame.width == view.bounds.width)
        #expect(view.lensView.inspector.frame.maxX == view.bounds.width - 360)
        view.spine.openEnds()
        #expect(view.spine.hasPopover)

        try escape()
        #expect(!view.spine.hasPopover && model.shell.isInspectorOpen(computer: id, lens: .network))
        try escape()
        #expect(!model.shell.isInspectorOpen(computer: id, lens: .network) && model.shell.dock(for: .computer(id)) == .boundary)
        try escape()
        #expect(model.shell.dock(for: .computer(id)) == nil && !model.store.scope(of: id).isLive)
        try await shows("the whole width") { view.bar.frame.maxX == view.bounds.width }
        try escape()
        #expect(model.store.scope(of: id).isLive)
        window.close()
        await fleet.cleanUp()
    }

    // MARK: The rows

    /// Rows that arrive while the person reads further down are counted in the bar, and a press there goes to
    /// the newest.
    @Test func linesThatArriveOverTheRowsInViewAreOnePressAway() async throws {
        let desk = try await Desk()
        var lines: [RecordLine] = []
        let id = try await desk.computer { c in
            lines = (0..<200).map { Desk.host(1000 + $0, c, "h\($0).example") }
            return lines
        }
        #expect(desk.bar.newest.isHidden)
        desk.table.contentView.scroll(to: NSPoint(x: 0, y: 1400))
        desk.table.reflectScrolledClipView(desk.table.contentView)
        let first = desk.table.table.row(at: NSPoint(x: 0, y: 1401)), kept = desk.rows[first].copied
        lines += (0..<3).map { Desk.host(1200 + $0, id, "new\($0).example") }
        await desk.write(lines, of: id)
        try await desk.shows("the count") { !desk.bar.newest.isHidden && desk.bar.newest.title == "3 new ↑" }
        #expect(desk.bar.newest.accessibilityLabel() == "Show 3 new lines")
        let y = desk.table.contentView.bounds.minY
        #expect(desk.rows[desk.table.table.row(at: NSPoint(x: 0, y: y + 1))].copied == kept, "the rows in view moved")

        desk.bar.newest.onPress?()
        try await desk.shows("the newest") { desk.table.isAtNewest && desk.bar.newest.isHidden }
        #expect(desk.place("new2.example") == 0)
        await desk.close()
    }

    @Test func runsFoldAndOpenAndKeepWhatIsPicked() async throws {
        let desk = try await Desk()
        try await desk.computer { c in
            [Desk.file(1000, c, "/home/a/app/first")] + (1...4).map { Desk.host(1000 + $0, c, "api.example") }
                + [Desk.file(90_000, c, "/home/a/app/last")]
        }
        let run = try #require(desk.place("api.example"))
        #expect(desk.rows[run].metrics.map(\.text) == ["×4", "↑ 400 B ↓ 8.0 KB"])
        #expect(desk.rows[run].accessibilityLabel == "Fact: Host, api.example reached, folded 4 lines")
        // The day changed on the way: its date stands over the older lines.
        #expect(desk.rows[run - 1].isSection && desk.place("last") == run - 2)
        try desk.select("api.example")
        try desk.key(49, " ")
        try await desk.shows("the run open") { desk.lines.filter { $0.contains("api.example") }.count == 4 }
        let open = try #require(desk.place("api.example"))
        #expect(desk.rows[open..<open + 4].map { $0.cells[1].text } == ["┌", "│", "│", "└"])
        #expect(desk.rows[open].metrics.first?.text == "×4 ⌄")
        #expect(desk.table.selection != nil)
        desk.shell.setInspectorOpen(true, computer: desk.id, lens: .record)
        desk.draw()
        try desk.follow("Fold ×4")
        try await desk.shows("the run folded") { desk.lines.filter { $0.contains("api.example") }.count == 1 }
        // A line inside it opens it, and is picked itself.
        try desk.follow("1\u{202F}002")
        try await desk.shows("the line") { desk.table.selection?.value(as: RecordLineID.self)?.seq == 1002 && desk.lines.filter { $0.contains("api") }.count == 4 }
        #expect(desk.table.table.selectedRow == desk.place("api.example")! + 2)
        await desk.close()
    }

    /// A link to a line inside a folded run opens the run: the line itself is what is picked.
    @Test func aLinkIntoAFoldedRunOpensIt() async throws {
        let desk = try await Desk()
        let id = try await desk.computer { c in
            [Desk.file(1000, c, "/first")] + (1...4).map { Desk.host(1000 + $0, c, "api.example") } + [Desk.file(1010, c, "/last")]
        }
        desk.shell.setInspectorOpen(true, computer: id, lens: .record)
        try desk.select("/last")
        #expect(desk.lines.filter { $0.contains("api.example") }.count == 1)
        desk.inspector.onOpen?(RowID(RecordLineID(scope: .computer(id), seq: 1002)))
        try await desk.shows("the line") {
            desk.table.selection?.value(as: RecordLineID.self)?.seq == 1002 && desk.lines.filter { $0.contains("api.example") }.count == 4
        }
        #expect(desk.inspector.blocks.first == .head("Host", detail: "1\u{202F}002"))
        await desk.close()
    }

    /// The lines of a receipt that the app let go of come from disk with nobody asking, also when the view was
    /// away while they were read.
    @Test func theOlderLinesOfAReceiptComeFromDiskByThemselves() async throws {
        let desk = try await Desk()
        let held = UInt64(RecordLog.capacity), last = 2_000 + held + 400
        let c = try await desk.h.setUpComputer("web")
        await desk.write(
            [Desk.checkpoint(1100, c, 101, parent: nil)] + (2_000..<last).map { Desk.host($0, c, "h\($0).example") }
                + [Desk.checkpoint(last, c, 102, parent: 101)],
            of: c, checkpoints: [(101, nil, 1100), (102, 101, Int64(last))])
        #expect(desk.store.recordsByComputer[c]?.value?.isTruncated == true)
        desk.open(c)
        try await desk.shows("the lines held") { desk.view.record.isCurrent && desk.rows.count > 1000 }
        #expect(desk.view.record.disk.extraLines.isEmpty && !desk.view.record.disk.isLoadingOlder, "live they wait to be asked for")

        desk.store.openReceipt(computer: c, span: ReceiptSpan(from: 101, to: 102))
        try await desk.shows("a page on its way") { desk.view.record.disk.isLoadingOlder }
        desk.view.removeFromSuperview()
        #expect(!desk.view.record.disk.isLoadingOlder)
        desk.floor.addSubview(desk.view)
        try await waitUntil("the lines on disk", timeout: .seconds(5)) {
            desk.draw()
            return desk.view.record.disk.extraLines.contains { $0.seq == 2_000 }
        }
        await desk.close()
    }

    @Test func aReportIsNeverShownAsAFactAndIsOneClickAway() async throws {
        let desk = try await Desk()
        try await desk.computer { c in
            [Desk.host(1000, c, "a.example"), Desk.line(1001, c, "report", ["text": "all tests pass", "source": "agent"], inside: "agent"),
             Desk.host(1002, c, "bad.example", refused: true)]
        }
        #expect(desk.place("all tests pass") == nil, "reports are hidden at first")
        #expect(desk.bar.reports.detail == "1" && !desk.bar.reports.isOn)
        desk.bar.reports.onPress?()
        try await desk.shows("the report") { desk.place("all tests pass") != nil }
        let report = desk.rows[try #require(desk.place("all tests pass"))], refused = desk.rows[try #require(desk.place("bad.example"))]
        #expect(report.kind == .report && report.accessibilityLabel.hasPrefix("Unverified report: "))
        #expect(refused.text.first { $0.text == "refused" }?.tone == .carmine)
        #expect(refused.text.first?.mono == true, "a host is set in mono")

        try desk.select("all tests pass")
        desk.shell.setInspectorOpen(true, computer: desk.id, lens: .record)
        desk.draw()
        #expect(desk.says("Said by a program, not seen", in: desk.inspector))
        #expect(!desk.views(Pressable.self, in: desk.inspector).contains { $0.accessibilityLabel()?.contains("Show in") == true })

        // One kind alone, from the menu in the window.
        desk.bar.kinds.onPress?()
        let menu = try #require(desk.views(MenuSurface.self).first)
        #expect(menu.items.first { $0.id == "kinds.all" }?.isChecked == true)
        menu.close()
        desk.view.filter.kinds = [.report]
        try await desk.shows("the report alone") { desk.lines.count == 1 }
        #expect(desk.bar.kinds.title == "1 kind")
        await desk.close()
    }

    // MARK: The lenses

    @Test func digitsAndTabsShowALensAndEachKeepsItsPick() async throws {
        let desk = try await Desk()
        let id = try await desk.computer(checkpoints: [(101, nil, 1100)]) { c in
            [Desk.host(1000, c, "a.example"), Desk.host(1001, c, "b.example"), Desk.host(1002, c, "b.example"),
             Desk.checkpoint(1100, c, 101, parent: nil)]
        }
        #expect(desk.bar.tabs.map(\.isOn) == [true, false, false, false])
        #expect(desk.bar.tabs[2].detail == "2" && desk.bar.tabs[3].detail == "0")
        // By the place of the key, as on AZERTY where the digits type signs.
        try desk.key(20, "\"")
        #expect(desk.store.lens(of: id) == .network && desk.bar.tabs[2].isOn)
        #expect(desk.lines == ["b.example", "a.example"])
        #expect(desk.inspector.blocks.first == .head("b.example"), "the first host is shown without a pick")
        try desk.select("a.example")
        #expect(desk.inspector.blocks.first == .head("a.example"))
        #expect(desk.views(Inspector.self).count == 1, "there is one inspector")
        desk.bar.tabs[0].onPress?()
        try await desk.shows("the record") { desk.place("#101 taken") != nil }
        #expect(desk.table.selection == nil)
        try desk.key(20, "3")
        #expect(desk.inspector.blocks.first == .head("a.example"), "the pick was forgotten")
        // A filter that hides it shows another in its place, and gives it back once it is cleared.
        desk.view.filter.text = "b.ex"
        desk.draw()
        #expect(desk.lines == ["b.example"] && desk.inspector.blocks.first == .head("b.example"))
        desk.bar.clear.onPress?()
        desk.draw()
        #expect(desk.inspector.blocks.first == .head("a.example") && desk.bar.field.text.isEmpty)

        // The keys of the workspace, with none in a field.
        try desk.key(11, "b")
        #expect(desk.shell.dock(for: .computer(id)) == .boundary && desk.spine.boundary.isOn)
        try desk.key(11, "b")
        try desk.key(15, "r")
        #expect(desk.store.scope(of: id) == .receipt(ReceiptSpan(endingAt: 101)))
        try desk.key(15, "r")
        #expect(desk.store.scope(of: id).isLive)
        try desk.key(38, "j")
        #expect(desk.table.selection == desk.table.page.id(at: 1))
        try desk.key(3, "f")
        #expect(desk.window.firstResponder is NSTextView)
        #expect(desk.bar.field.isEditing)
        // Typed in the field, a letter is text and no command.
        try desk.key(11, "b")
        #expect(desk.shell.dock(for: .computer(id)) == nil && desk.bar.field.text == "b")
        try desk.key(36, "\r")
        #expect(desk.window.firstResponder === desk.table.table && desk.table.selection != nil)
        #expect(desk.lines == ["b.example"])
        try desk.key(17, "t")
        #expect(desk.store.underWay(.computer(id), kind: .createCheckpoint) != nil)
        await desk.close()
    }

    @Test func commandIOpensTheInspectorBesideTheBar() async throws {
        let desk = try await Desk()
        let id = try await desk.computer { c in [Desk.host(1000, c, "a.example"), Desk.host(1001, c, "b.example")] }
        #expect(desk.inspector.window == nil && desk.bar.frame.width == 1400 && !desk.bar.inspector.isOn)
        try desk.key(34, "i", .command)
        #expect(desk.inspector.window != nil && desk.bar.inspector.isOn)
        #expect(desk.says("No line selected", in: desk.inspector))
        // Its header stands on the line of the bar, and the bar over the rows alone.
        #expect(desk.inspector.frame.minY == desk.bar.frame.minY && desk.bar.frame.width == 1060)
        #expect(desk.view.lensView.frame.width == 1060 && desk.inspector.frame.maxX == 1400)
        try desk.select("a.example")
        #expect(desk.inspector.blocks.first == .head("Host", detail: "1\u{202F}000"))
        // Also with the keyboard in the filter, and the button does the same.
        desk.bar.field.focus()
        try desk.key(34, "i", .command)
        #expect(desk.inspector.window == nil && !desk.bar.inspector.isOn)
        desk.bar.inspector.onPress?()
        desk.draw()
        #expect(desk.inspector.window != nil)

        // Without room for both, the dock takes its place, and asking for it closes the dock.
        desk.shell.isNarrowDock = true
        desk.shell.openBoundary(for: id)
        desk.draw()
        #expect(desk.inspector.window == nil)
        try desk.key(34, "i", .command)
        #expect(desk.inspector.window != nil && desk.shell.dock(for: .computer(id)) == nil)
        await desk.close()
    }

    /// A link leads to its line in the Record, whatever hides it there.
    @Test func aLinkLeadsToItsLineWhateverHidesIt() async throws {
        let desk = try await Desk()
        let id = try await desk.computer { c in
            (0..<5).map { Desk.host(1000 + $0, c, "api.example") }
                + [Desk.line(1010, c, "report", ["text": "said so"], inside: "agent"), Desk.file(1011, c, "/home/a/x/file")]
        }
        try desk.key(20, "3")
        desk.view.filter.text = "api"
        desk.view.filter.kinds = [.fileChange]
        desk.draw()
        try desk.follow("1\u{202F}002")
        #expect(desk.store.lens(of: id) == .record)
        try await desk.shows("the line in its run") {
            desk.table.selection?.value(as: RecordLineID.self)?.seq == 1002 && desk.view.record.isCurrent && desk.lines.count > 4
        }
        #expect(desk.view.filter.text.isEmpty && desk.view.filter.kinds == RecordKindFilter.defaultKinds)
        #expect(desk.table.table.rows(in: desk.table.documentVisibleRect).contains(desk.table.table.selectedRow))

        // A report asked for from outside shows the reports.
        desk.shell.requestRecordNavigation(computer: id, action: .jump(1010))
        try await desk.shows("the report") { desk.table.selection?.value(as: RecordLineID.self)?.seq == 1010 }
        #expect(desk.view.filter.kinds.contains(.report) && desk.shell.pendingRecordNavigation == nil)

        // From a line to the other lenses, and to the boundary.
        try desk.select("/home/a/x/file")
        desk.shell.setInspectorOpen(true, computer: id, lens: .record)
        desk.draw()
        try desk.follow("Show in Diff")
        #expect(desk.store.lens(of: id) == .diff)
        desk.showRecordLine(1003)
        try await desk.shows("the host") { desk.table.selection?.value(as: RecordLineID.self)?.seq == 1003 && desk.view.record.isCurrent }
        try desk.follow("Boundary")
        #expect(desk.shell.highlightedBoundaryHost(for: id) == "api.example")
        await desk.close()
    }

    @Test func diffListsWhatTheEngineComparedUnderItsGaps() async throws {
        func file(_ path: String, _ kind: String, _ before: UInt64?, _ after: UInt64?) -> DiffRow {
            Wire.decode(DiffRow.self, ["path": path, "kind": kind, "size_before": Wire.null(before), "size_after": Wire.null(after)] as [String: Any])
        }
        let desk = try await Desk()
        let id = try await desk.computer(checkpoints: [(101, nil, 1100), (102, 101, 1200)]) { c in
            [Desk.checkpoint(1100, c, 101, parent: nil), Desk.file(1110, c, "/home/a/app/changed"),
             Desk.line(1120, c, "gap", ["count": 12, "source": "disk_tap", "why": "ring full"], outside: "recorder"),
             Desk.checkpoint(1200, c, 102, parent: 101), Desk.file(1300, c, "/home/a/since")]
        }
        // An engine that cannot compare them: the record's own changes, and why.
        desk.store.selectLens(.diff, computer: id)
        try await desk.shows("the record's changes, and why") {
            desk.lines.contains("— File changes in the record")
                && desk.view.remarks.contains { $0.accessibilityIdentifier() == "ravine.workspace.remark.diff" }
        }

        desk.engine.locked {
            desk.engine.diff = CheckpointDiff(rows: [
                file("/home/a/app/changed", "changed", 3000, 1200), file("/home/a/new", "added", nil, 1200), file("/home/a/old", "removed", 420, nil),
            ], gaps: [])
        }
        desk.store.tryAgain()
        try await desk.shows("the files") { desk.place("/home/a/new") != nil && desk.bar.tabs[1].detail == "3" }
        #expect(desk.lines == ["12 lines missing from the record · \(WorkbenchFormat.clock(ns: Desk.base + 1120 * Desk.second))",
                               "/home/a/app/changed", "/home/a/new", "/home/a/old"])
        #expect(desk.rows.map(\.kind) == [.gap, nil, nil, nil])
        #expect(desk.rows.dropFirst().map { $0.glyph?.letter } == ["M", "A", "D"])
        #expect(desk.rows.map { $0.metrics[0].text } == ["—", "−1.8 KB", "+1.2 KB", "−420 B"])
        #expect(desk.says("Since #102, from the record") && desk.says("#101 → #102"))
        #expect(desk.inspector.blocks.first == .head("Gap", detail: "1\u{202F}120"), "the gap is first")

        try desk.select("/home/a/app/changed")
        #expect(desk.inspector.blocks.first == .head("changed"))
        try desk.follow("1\u{202F}110")
        #expect(desk.store.lens(of: id) == .record)
        // A file asked for that is not among those compared selects no other in its place.
        desk.shell.setInspectorOpen(true, computer: id, lens: .record)
        desk.showRecordLine(1300)
        try await desk.shows("the line") { desk.table.selection?.value(as: RecordLineID.self)?.seq == 1300 && desk.view.record.isCurrent }
        try desk.follow("Show in Diff")
        try await desk.shows("the file") { desk.inspector.blocks.first == .head("since") }
        #expect(desk.table.selection == nil && desk.says("Not among the changes from #101 to #102.", in: desk.inspector))

        desk.view.filter.text = "nothing like it"
        try await desk.shows("the gap alone") { desk.lines.count == 1 }
        await desk.close()
    }

    @Test func trafficGroupsCallsUnderTheirConversation() async throws {
        let desk = try await Desk()
        func call(_ seq: UInt64, _ c: UInt64, _ side: String, _ conversation: String, _ fields: [String: Any] = [:]) -> RecordLine {
            Desk.line(seq, c, "model_call", ["side": side, "conversation": conversation, "request": 1].merging(fields) { $1 })
        }
        let id = try await desk.computer { c in
            [call(1000, c, "request", "old", ["model": "m-1"]), call(1001, c, "reply", "old", ["status": 200, "tokens_in": 1200, "ms": 1800]),
             call(1010, c, "request", "new", ["model": "m-2"]),
             Desk.line(1020, c, "gap", ["count": 3, "source": "boundary"], outside: "recorder")]
        }
        try desk.key(21, "4")
        #expect(desk.rows.map(\.isSection) == [true, false, true, false])
        #expect(desk.lines[0].contains("conversation new") && desk.lines[0].contains("≥1 request"), "\(desk.lines[0])")
        #expect(desk.lines[1] == "no reply line · 0 tool calls" && desk.lines[3] == "reply 200 · 0 tool calls")
        #expect(desk.bar.tabs[3].detail == "≥2", "a gap may hide a call")
        #expect(desk.view.remarks.map { $0.accessibilityIdentifier() } == ["ravine.workspace.remark.gap"])
        try desk.select("reply 200")
        #expect(desk.inspector.blocks.first == .head("Request 1", detail: "old"))
        #expect(desk.spine.picked?.startNs == Desk.base + 1000 * Desk.second, "the needle of the spine")
        // From a line of the Record to its call.
        desk.showRecordLine(1010)
        desk.shell.setInspectorOpen(true, computer: id, lens: .record)
        try await desk.shows("the line") { desk.inspector.blocks.first == .head("Model", detail: "1\u{202F}010") }
        try desk.follow("Show in Traffic")
        try await desk.shows("its call") { desk.inspector.blocks.first == .head("Request 1", detail: "new") }
        await desk.close()
    }

    /// A tool call that was refused stands out among those the model made.
    @Test func aRefusedToolCallStandsOutInItsRequest() async throws {
        let desk = try await Desk()
        let own: [String: Any] = ["conversation": "c", "request": 1]
        _ = try await desk.computer { c in
            [
                Desk.line(1000, c, "model_call", own.merging(["side": "request", "model": "m-1"]) { $1 }),
                Desk.line(1001, c, "tool_call", own.merging(["side": "request", "tool": "bash", "command": "ls"]) { $1 }),
                Desk.line(1002, c, "tool_call", own.merging(["side": "reply", "tool": "bash", "command": "ls", "status": "denied"]) { $1 }),
            ]
        }
        try desk.key(21, "4")
        try desk.select("1 tool call")
        let calls = desk.inspector.blocks.compactMap { if case .rows("Tool calls", let links) = $0 { links } else { nil } }.first
        #expect(calls?.map(\.lead) == ["1\u{202F}001", "1\u{202F}002"] && calls?.map(\.tone) == [.ink, .carmine])
        await desk.close()
    }

    /// The panels of the extensions on the computer stand over its calls while it is shown live, and are
    /// folded on only while they are.
    @Test func panelsOfTheExtensionsStandOverTheCalls() async throws {
        let desk = try await Desk()
        let id = try await desk.computer(checkpoints: [(101, nil, 1100)]) { c in [Desk.checkpoint(1100, c, 101, parent: nil)] }
        try desk.key(21, "4")
        try await desk.shows("no panel") { desk.store.trafficPanels.value != nil && desk.views(ExtensionStrip.self).first?.isHidden == true }
        #expect(desk.view.lensView.frame.minY == desk.bar.frame.maxY, "it takes no room")
        let digest = try #require(desk.engine.locked { desk.engine.extensionStore.digest("anthropic") })
        desk.engine.locked { desk.engine.autoFinish = true }
        await desk.store.submitAnswered(.installExtension(computer: id, id: "anthropic", shownDigest: digest), history: desk.history)
        desk.engine.locked { desk.engine.autoFinish = false }
        try await desk.h.converge("installed")
        try await desk.shows("the panel") { desk.views(ExtensionStrip.self).first.map { desk.says("1\u{2009}300", in: $0) } == true }
        let panels = try #require(desk.views(ExtensionStrip.self).first)
        #expect(panels.frame.minY == desk.bar.frame.maxY && panels.frame.maxY == desk.view.lensView.frame.minY)
        #expect(panels.frame.height > 40 && panels.frame.height <= 260)
        // However narrow the window, every value of a summary shows.
        desk.window.setContentSize(NSSize(width: 960, height: 700))
        desk.draw()
        let summary = try #require(desk.views(OpticalLabel.self, in: panels).first { $0.stringValue.contains("Input") && $0.maximumNumberOfLines == 0 })
        let room = NSRect(x: 0, y: 0, width: summary.frame.width, height: 1000)
        // The frame of a text reaches 2 points past its letters.
        #expect(summary.convert(summary.bounds, to: panels).minX == 12)
        #expect(try #require(summary.cell).cellSize(forBounds: room).height <= summary.frame.height + 1, "a value is cut")
        desk.store.openReceipt(computer: id, span: ReceiptSpan(endingAt: 101))
        desk.draw()
        #expect(desk.views(ExtensionStrip.self).isEmpty, "a panel folds the whole record, not a receipt")
        await desk.close()
    }

    // MARK: Around the rows

    @Test func anEmptyLensSaysWhyAndWhatCanBeDone() async throws {
        let desk = try await Desk()
        let id = try await desk.computer { c in [Desk.host(1000, c, "a.example")] }
        #expect(desk.view.blank.isHidden)
        desk.view.filter.text = "zzz"
        try await desk.shows("no match") { !desk.view.blank.isHidden && desk.says("No lines match", in: desk.view.blank) }
        #expect(desk.view.blank.acts.map(\.title) == ["Reset filters"])
        desk.view.blank.acts.first?.onPress?()
        try await desk.shows("the lines again") { desk.view.blank.isHidden && desk.place("a.example") != nil }
        try desk.key(21, "4")
        #expect(desk.says("No calls recorded", in: desk.view.blank))
        try desk.key(19, "2")
        try await desk.shows("no checkpoints") { desk.says("Save two checkpoints to compare their files.", in: desk.view.blank) }

        // A record that cannot be read again keeps its lines and says so.
        try desk.key(18, "1")
        desk.engine.locked { desk.engine.failNextRead["records:\(id)"] = .failed(.logDamaged, message: "log_damaged") }
        await desk.store.loadRecords(computer: id)
        try await desk.shows("the failure") { desk.view.remarks.contains { $0.accessibilityIdentifier() == "ravine.workspace.remark.stale" } }
        #expect(desk.says("Lines from the last read.") && desk.place("a.example") != nil)
        let retry = try #require(desk.view.remarks.first?.act)
        #expect(retry.title == "Try again" && !retry.isHidden)
        retry.onPress?()
        try await desk.shows("it read again") { desk.view.remarks.isEmpty }
        await desk.close()
    }

    /// Lines the app cannot read stand apart from every kind, as their bytes.
    @Test func linesTheAppCannotReadAreShownAsTheirBytes() async throws {
        let desk = try await Desk()
        desk.engine.locked { desk.engine.unreadableRecordLineAt = 1001 }
        try await desk.computer { c in (0..<3).map { Desk.host(1000 + $0, c, "h\($0).example") } }
        try await desk.shows("the remark") { !desk.view.remarks.isEmpty }
        let remark = try #require(desk.view.remarks.first)
        #expect(remark.text.stringValue == "A line this app cannot read." && remark.act.title == "Show")
        #expect(desk.place("h1.example") == nil)
        remark.act.onPress?()
        try await desk.shows("the bytes") { desk.rows.count == 1 && desk.rows[0].kind == .unreadable }
        #expect(desk.rows[0].copied.contains("not a time"))
        // A jump to it shows it too, from the other lines.
        desk.view.filter.reset()
        try await desk.shows("the lines") { desk.place("h2.example") != nil }
        desk.showRecordLine(1001)
        try await desk.shows("it picked") { desk.table.selection?.value(as: UnreadableLineID.self) != nil }
        await desk.close()
    }

    // MARK: Doing

    @Test func aForkIsNamedMadeAndOffered() async throws {
        let desk = try await Desk()
        let id = try await desk.computer(checkpoints: [(101, nil, 1100)]) { c in [Desk.checkpoint(1100, c, 101, parent: nil)] }
        desk.store.openReceipt(computer: id, span: ReceiptSpan(endingAt: 101))
        try await desk.shows("the receipt") { !desk.spine.fork.isHidden && desk.spine.fork.title == "Fork #101" }
        #expect(desk.spine.checkpoint.isHidden && desk.spine.boundary.isHidden && !desk.spine.live.isHidden)
        desk.spine.fork.onPress?()
        let form = try #require(desk.views(ForkForm.self).first)
        // As a person does, who takes longer to name it than the form takes to start following.
        for _ in 0..<20 { await Task.yield() }
        #expect(form.name.text == "web-101" && desk.says("The fork starts in limited mode"))
        form.name.text = "  "
        form.name.onChange?("  ")
        desk.draw()
        #expect(!form.submit.isEnabled)
        form.name.text = "twin"
        form.name.onChange?("twin")
        form.name.onSubmit?()
        try await desk.shows("the engine at work") { !desk.engine.runningOps.isEmpty && form.submit.isBusy }
        #expect(desk.spine.card?.isOpen == true && !desk.spine.fork.isHidden, "the card says how it stands until it is made")
        // It is offered by the name it was made with, whatever the field says since.
        form.name.text = "another"
        desk.engine.finishAll()
        try await desk.shows("the way to it") { !desk.spine.forked.isHidden && !desk.spine.hasPopover }
        #expect(desk.spine.forked.title == "Open twin" && desk.spine.fork.isHidden)
        desk.spine.forked.onPress?()
        #expect(desk.store.activeComputerId == desk.store.projection?.computers.first { $0.name == "twin" }?.id)
        await desk.close()
    }

    @Test func aReceiptIsCopiedAndSaysSoWithoutMovingWhatIsBesideIt() async throws {
        let desk = try await Desk()
        let id = try await desk.computer(checkpoints: [(101, nil, 1100), (102, 101, 1200)]) { c in
            [Desk.checkpoint(1100, c, 101, parent: nil), Desk.checkpoint(1200, c, 102, parent: 101)]
        }
        #expect(!desk.view.receipt(.copy) && !desk.view.receipt(.export), "live, there is none")
        desk.store.openReceipt(computer: id, span: ReceiptSpan(from: 101, to: 102))
        try await desk.shows("the receipt") { !desk.spine.copyPlaceIsHidden }
        #expect(desk.spine.caption.text == "RECEIPT" && desk.spine.ends.text == "#101 → #102")
        var copied: [String] = []
        desk.spine.copyText = { copied.append($0) }
        let bench = desk.spine.canvas.frame
        try desk.key(8, "c", [.command, .shift])
        try await desk.shows("the copy") { desk.spine.copy.title == "Copied" }
        #expect(copied == ["# Receipt #101 to #102 of computer \(id)\n"])
        #expect(desk.spine.canvas.frame == bench, "the bench moved, and with it every image of it")
        try desk.key(14, "e", [.command, .shift])
        #expect(desk.spine.openMenu?.items.filter { $0.id.hasPrefix("export.") }.map(\.title) == ["Export Markdown…", "Export JSONL…", "Export bundle…"])
        await desk.close()
    }

    /// A file is written only for the receipt it was asked for, in the history it was asked in, and only when a
    /// place was chosen for it.
    @Test func anExportWhoseReceiptWentAwayWritesNothing() async throws {
        let desk = try await Desk()
        let id = try await desk.computer(checkpoints: [(101, nil, 1100), (102, 101, 1200)]) { c in
            [Desk.checkpoint(1100, c, 101, parent: nil), Desk.checkpoint(1200, c, 102, parent: 101)]
        }
        var choose: [@MainActor (URL?) -> Void] = []
        desk.spine.chooseFile = { _, _, _, then in choose.append(then) }
        let span = ReceiptSpan(from: 101, to: 102), place = URL(fileURLWithPath: "/tmp/never-written.md")
        func ask() async throws {
            desk.store.openReceipt(computer: id, span: span)
            try await desk.shows("the receipt") { !desk.spine.copyPlaceIsHidden && !desk.spine.fileExport.isBusy }
            desk.spine.saveExport(.markdown, span, desk.spine.history)
        }
        func written() async -> Int {
            for _ in 0..<20 { await Task.yield() }
            return desk.engine.reads(of: "export:101-102").count
        }
        try await ask()
        #expect(desk.spine.fileExport.isBusy)
        choose.removeLast()(nil)
        #expect(await written() == 0 && !desk.spine.fileExport.isBusy, "no place was chosen")

        // The spine went back to Live while the panel was open, and then to the same receipt again.
        try await ask()
        desk.store.returnToLive(computer: id)
        try await desk.shows("live") { desk.spine.copyPlaceIsHidden }
        choose.removeLast()(place)
        #expect(await written() == 0 && !desk.spine.fileExport.isBusy, "the receipt was left")

        try await ask()
        choose.removeLast()(place)
        try await desk.shows("the write") { desk.engine.reads(of: "export:101-102").count == 1 && !desk.spine.fileExport.isBusy }

        try await ask()
        let drawn = desk.spine.history
        desk.engine.rebuild()
        try await desk.h.converge("the next history")
        choose.removeLast()(place)
        #expect(await written() == 1, "another history")
        // Asked for by a control of the history before, no panel opens at all.
        desk.spine.saveExport(.markdown, span, drawn)
        #expect(choose.isEmpty && !desk.spine.fileExport.isBusy)
        await desk.close()
    }

    @Test func anImportIsToldUnderTheSpineUntilItIsHidden() async throws {
        let desk = try await Desk()
        let id = try await desk.computer { c in [Desk.host(1000, c, "a.example")] }
        #expect(desk.view.importLine == nil && desk.bar.frame.minY == 58)
        desk.engine.locked { desk.engine.autoFinish = true }
        await desk.store.submitAnswered(
            .importFiles(computer: id, spec: ImportSpec(source: "/Users/ana/app", dest: "app")), history: desk.history)
        desk.engine.locked { desk.engine.autoFinish = false }
        try await desk.shows("the line") { desk.view.importLine?.isHidden == false && desk.bar.frame.minY == 90 }
        #expect(desk.view.importLine?.accessibilityIdentifier() == RavineAccessibilityID.importLine)
        desk.store.dismissImport(computer: id)
        try await desk.shows("it gone") { desk.view.importLine?.isHidden == true && desk.bar.frame.minY == 58 }
        // The More menu opens the form in the window.
        desk.spine.openMore()
        try #require(desk.spine.openMenu?.items.first { $0.id == RavineAccessibilityID.panelImportOpen }).onPick?()
        let form = try #require(desk.views(ImportPanel.self).first).form, card = try #require(desk.spine.card)
        // The card grows with what it says, inside the window and under its button.
        let before = card.card.frame
        form.choice.choose("/Users/ana/app")
        desk.draw()
        #expect(card.card.frame.height > before.height + 20 && card.card.frame.size == card.card.fittingSize, "\(before) \(card.card.frame)")
        #expect(card.bounds.contains(card.card.frame) && card.card.frame.minY == desk.spine.more.convert(desk.spine.more.bounds, to: card).maxY + 4)
        try desk.escape()
        #expect(desk.views(ImportPanel.self).isEmpty)
        await desk.close()
    }

    // MARK: Places

    /// At every width of the window no control is cut or lies on another.
    @Test(arguments: [960.0, 1119, 1260, 1600]) func nothingInTheBarsIsCutOrOverlaps(_ width: CGFloat) async throws {
        let desk = try await Desk(width: width)
        let id = try await desk.computer(checkpoints: [(101, nil, 1100), (102, 101, 1200)]) { c in
            [Desk.checkpoint(1100, c, 101, parent: nil), Desk.line(1101, c, "report", ["text": "x"], inside: "agent"),
             Desk.checkpoint(1200, c, 102, parent: 101)]
        }
        desk.shell.setInspectorOpen(true, computer: id, lens: .record)
        desk.damage(id, at: 1100)
        func check(_ controls: [NSView], in bar: NSView) {
            var last: CGFloat = 0
            let shown = controls.filter { !$0.isHiddenOrHasHiddenAncestor && $0.window != nil && $0.frame.width > 0 }
                .map { $0.convert($0.bounds, to: bar) }.sorted { $0.minX < $1.minX }
            #expect(shown.count > 3)
            for frame in shown {
                #expect(frame.minX >= last - 0.5 && frame.maxX <= bar.bounds.width + 0.5 && frame.minY >= 0, "\(frame) at \(width)")
                last = frame.maxX
            }
        }
        for scope in [ComputerScope.live, .receipt(ReceiptSpan(from: 101, to: 102))] {
            if case .receipt(let span) = scope { desk.store.openReceipt(computer: id, span: span) }
            desk.draw()
            check(desk.bar.tabs + [desk.bar.reports, desk.bar.kinds, desk.bar.scope, desk.bar.field, desk.bar.inspector], in: desk.bar)
            let s = desk.spine
            check([s.canvas, s.now, s.live, s.checkpoint, s.pause, s.boundary, s.copy, s.export, s.fork, s.restore, s.more], in: s)
            #expect(s.canvas.bounds.width >= 80 && s.frame.height == 58)
            for tab in desk.bar.tabs {
                for label in desk.views(NSTextField.self, in: tab) where !label.isHidden {
                    #expect(label.frame.width >= label.intrinsicContentSize.width - 1, "\(label.stringValue) is cut at \(width)")
                }
            }
        }
        await desk.close()
    }

    @Test func aComputerThatIsGoneSaysSoAndItsViewIsLetGo() async throws {
        let desk = try await Desk()
        let id = try await desk.computer { c in [Desk.host(1000, c, "a.example")] }
        weak let view = desk.view
        // The columns of Network stand over the rows, and the filter has the keyboard.
        try desk.key(20, "3")
        desk.bar.field.focus()
        try await desk.done(.stop(computer: id))
        desk.spine.openMore()
        desk.bar.field.focus()
        try await desk.done(.drop(computer: id))
        try #require(desk.store.projection?.computer(id) == nil)
        try await desk.shows("the words") { desk.says("This computer no longer exists.") }
        #expect(desk.view.subviews.filter { !$0.isHidden } == [desk.view.blank], "something of it is still there")
        #expect(!desk.spine.hasPopover && desk.window.firstResponder === desk.window)
        #expect(desk.spine.isHidden && !desk.view.takeEscape())
        // Its views, its tasks and its lenses go with it.
        let other = try await desk.h.setUpComputer("next")
        autoreleasepool { desk.open(other) }
        for _ in 0..<50 where view != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(view == nil, "the workspace is held after it left the window")
        await desk.close()
    }

    @Test func theWorkspaceNeedsNoSwiftUINoMonitorAndNoNativeMenu() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RavineAppUI/AppKit/Workspace")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(files.count >= 9)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            // An action is sent in the history it was drawn in, never in the one of the moment it is sent.
            for call in text.components(separatedBy: "submit(").dropFirst() {
                #expect(!call.prefix(160).contains("store.projection?.history"), "a live history in \(file.lastPathComponent)")
            }
            for word in ["import SwiftUI", "NSViewRepresentable", "NSHostingView", "addLocalMonitorForEvents", "NSMenu(", "NSPopUpButton", "NSPopover", "NSAlert"] {
                #expect(!text.contains(word), "\(word) in \(file.lastPathComponent)")
            }
        }
    }
}

@MainActor extension Desk {
    fileprivate func showRecordLine(_ seq: UInt64) {
        view.showRecord(seq)
        draw()
    }
}

@MainActor extension SpineView {
    fileprivate var copyPlaceIsHidden: Bool { copy.isHiddenOrHasHiddenAncestor }
}
