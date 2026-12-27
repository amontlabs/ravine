import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The parts every lens is made of, driven as AppKit drives them: the rail, the row, the list, the
// inspector, the view that shows one lens at a time, and the field a secret is typed in. Each
// view stands in a window far from every screen, and every pasteboard is the test's own.

/// A view in a dark window far from every screen.
@MainActor private final class Stage {
    let window: NSWindow

    init(_ view: NSView, width: CGFloat = 640, height: CGFloat = 392) {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        layout()
    }

    func layout() { window.contentView?.layoutSubtreeIfNeeded() }

    func resize(width: CGFloat, height: CGFloat) {
        window.setContentSize(NSSize(width: width, height: height))
        layout()
    }

    func close() { window.close() }
}

/// The time of a list, moved by the test.
@MainActor private final class Clock {
    var now = ContinuousClock.now
}

private struct Dot: Hashable {
    let r, g, b, a: UInt8
}

private func line(_ seq: Int, _ kind: EpistemicKind = .fact) -> (id: RowID, row: RowContent) {
    (
        RowID(seq),
        RowContent(
            kind: kind, cells: [.seq("\(seq)")], text: [.init(text: "line \(seq)")], spoken: "line \(seq)",
            identifier: "row.\(seq)", copyText: "copy \(seq)")
    )
}

/// The lines numbered `seqs` of a record whose first line is 1, the newest first.
private func page(_ seqs: ClosedRange<Int>, generation: Int = 0) -> LatestFirstPage {
    LatestFirstPage(generation: generation, dropped: seqs.lowerBound - 1, oldestFirst: seqs.map { line($0) })
}

@MainActor private func descendants(of view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + descendants(of: $0) }
}

@MainActor private func seq(_ table: RowTable, row: Int) -> Int? {
    table.page.id(at: row).value(as: Int.self)
}

/// The line whose row stands at the top of the list's view.
@MainActor private func topSeq(_ table: RowTable) -> Int? {
    let row = table.table.row(at: NSPoint(x: 0, y: table.contentView.bounds.minY))
    return row >= 0 ? seq(table, row: row) : nil
}

@MainActor private func scroll(_ table: RowTable, to y: CGFloat) {
    table.contentView.scroll(to: NSPoint(x: 0, y: y))
    table.reflectScrolledClipView(table.contentView)
}

@MainActor private func key(
    _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], repeats: Bool = false, in window: NSWindow
) throws -> NSEvent {
    try #require(
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeats, keyCode: 0))
}

/// The character a key that types nothing sends.
private func typed(_ special: NSEvent.SpecialKey) -> String {
    String(Character(UnicodeScalar(UInt32(special.rawValue))!))
}

/// Presses the mouse on the row at `row` of the list, or under its last row when there is none.
@MainActor private func click(
    _ table: RowTable, row: Int, clicks: Int = 1, _ modifiers: NSEvent.ModifierFlags = []
) throws {
    let window = try #require(table.window)
    let y = row < table.table.numberOfRows ? table.table.rect(ofRow: row).midY : table.table.bounds.maxY + 10
    let place = table.table.convert(NSPoint(x: 40, y: y), to: nil)
    table.table.mouseDown(
        with: try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: place, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: clicks, pressure: 1)))
}

/// What `draw` paints on `width` by `height` points at `scale` pixels a point, in the dark
/// appearance: its pixels, row by row from the top. Points run down from the top left, as in a
/// flipped view.
@MainActor private func pixels(width: Int, height: Int, scale: Int = 1, _ draw: (CGContext) -> Void) throws -> [[Dot]] {
    let (wide, high) = (width * scale, height * scale)
    let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(
        CGContext(
            data: nil, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide * 4, space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.translateBy(x: 0, y: CGFloat(high))
    context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
    try #require(NSAppearance(named: .darkAqua)).performAsCurrentDrawingAppearance { draw(context) }
    let data = try #require(context.data).bindMemory(to: UInt8.self, capacity: wide * high * 4)
    return (0..<high).map { y in
        (0..<wide).map { x in
            let at = (y * wide + x) * 4
            return Dot(r: data[at], g: data[at + 1], b: data[at + 2], a: data[at + 3])
        }
    }
}

/// One rail drawn 28 points tall.
@MainActor private func drawn(_ style: Rail.Style, damaged: Bool = false, scale: Int) throws -> [[Dot]] {
    try pixels(width: Int(Rail.width), height: 28, scale: scale) { context in
        Rail.draw(style, damaged: damaged, in: CGRect(x: 0, y: 0, width: Rail.width, height: 28), context: context)
    }
}

/// A damaged rail drawn 28 points tall, with 8 points on either side of its column for the ticks beside it.
@MainActor private func drawnDamaged(_ style: Rail.Style) throws -> [[Bool]] {
    filled(try pixels(width: 8 + Int(Rail.width) + 8, height: 28) { context in
        Rail.draw(style, damaged: true, in: CGRect(x: 8, y: 0, width: Rail.width, height: 28), context: context)
    })
}

/// Which points of a rail drawn at one pixel a point are filled.
private func filled(_ dots: [[Dot]]) -> [[Bool]] { dots.map { $0.map { $0.a > 0 } } }

/// What a flipped view draws of itself, at one pixel a point.
@MainActor private func pixels(of view: NSView) throws -> [[Dot]] {
    view.layoutSubtreeIfNeeded()
    return try pixels(width: Int(view.bounds.width), height: Int(view.bounds.height)) { context in
        let before = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        view.draw(view.bounds)
        NSGraphicsContext.current = before
    }
}

/// Whether a pixel is fully of the color `hex` names.
private func isNear(_ dot: Dot, _ hex: UInt32) -> Bool {
    let want = [UInt8((hex >> 16) & 0xFF), UInt8((hex >> 8) & 0xFF), UInt8(hex & 0xFF)]
    return dot.a == 255 && zip([dot.r, dot.g, dot.b], want).allSatisfy { abs(Int($0) - Int($1)) <= 2 }
}

@Suite(.serialized) @MainActor struct AppKitLensCoreTests {
    // MARK: Rail

    @Test func eachKindOfLineHasARailOfItsOwnShape() throws {
        let solid = filled(try drawn(.solid, scale: 1))
        let dotted = filled(try drawn(.dotted, scale: 1))
        let dashed = filled(try drawn(.dashed, scale: 1))
        let double = filled(try drawn(.double, scale: 1))
        for y in 0..<28 {
            // A fact: one line, whole. A line the app cannot read: two thin lines and nothing between.
            #expect(solid[y] == [true, true, false], "row \(y)")
            #expect(double[y] == [true, false, true], "row \(y)")
            // A report: dots two points long, every six. A gap: dashes four points long, every seven.
            #expect(dotted[y] == (y % 6 == 2 || y % 6 == 3 ? [true, true, false] : [false, false, false]), "row \(y)")
            #expect(dashed[y] == (y % 7 < 4 ? [true, true, false] : [false, false, false]), "row \(y)")
        }
        let looks = [solid, dotted, dashed, double]
        for (at, look) in looks.enumerated() {
            for other in looks[(at + 1)...] { #expect(look != other) }
        }
        // Only a fact has the solid rail, and an opinion, which is no line of a record, has none.
        #expect(Rail.Style(.fact) == .solid)
        #expect(Rail.Style(.report) == .dotted)
        #expect(Rail.Style(.gap) == .dashed)
        #expect(Rail.Style(.unreadable) == .double)
        #expect(Rail.Style(.opinion) == nil)
    }

    @Test func aDamagedLineHasACarmineRailWhateverItsKind() throws {
        let carmine = Dot(r: 0xF0, g: 0x62, b: 0x78, a: 0xFF)
        let amber = Dot(r: 0xE5, g: 0xA8, b: 0x35, a: 0xFF)
        for style in Rail.Style.allCases {
            let whole = try drawn(style, scale: 1)
            let damaged = try drawn(style, damaged: true, scale: 1)
            let inks = Set(damaged.joined().filter { $0.a > 0 })
            #expect(inks == [carmine], "\(style)")
            #expect(!whole.joined().contains(carmine), "\(style)")
            #expect(damaged != whole, "\(style)")
        }
        #expect(Set(try drawn(.dashed, scale: 1).joined().filter { $0.a > 0 }) == [amber])
    }

    /// Damage does not hide what a line is (`kinds-look-different`): with one ink for all of them the shape
    /// alone tells the kinds apart, and the ticks beside it tell a damaged line from one that holds.
    @Test func aDamagedLineKeepsTheShapeOfItsKindBesideABrokenChain() throws {
        let fact = try drawnDamaged(.solid), gap = try drawnDamaged(.dashed), report = try drawnDamaged(.dotted)
        #expect(fact != gap, "a damaged fact looks like a damaged gap")
        let all = [fact, gap, report, try drawnDamaged(.double)]
        for (at, look) in all.enumerated() {
            for other in all[(at + 1)...] { #expect(look != other) }
        }
        // In the column a fact, a report and a line that cannot be read are as they are when they hold.
        func column(_ rows: [[Bool]]) -> [[Bool]] { rows.map { Array($0[8..<11]) } }
        for (style, look) in [(Rail.Style.solid, fact), (.dotted, report), (.double, all[3])] {
            #expect(column(look) == filled(try drawn(style, scale: 1)), "\(style)")
        }
        // A gap keeps its dashes at both ends, and the chain breaks in the clear middle between them.
        for (y, row) in column(gap).enumerated() {
            #expect(row == ((0..<4).contains(y) || (21..<25).contains(y) ? [true, true, false] : [false, false, false]), "row \(y)")
        }
        // One link of the chain on each side, the one at the left higher.
        for look in all {
            let left = look.indices.filter { look[$0][..<8].contains(true) }, right = look.indices.filter { look[$0][11...].contains(true) }
            #expect(left == [11, 12] && right == [15, 16], "\(left) \(right)")
        }
    }

    @Test func aRailIsSharpAtOneAndAtTwoPixelsAPoint() throws {
        for style in Rail.Style.allCases {
            for damaged in [false, true] {
                let one = try drawn(style, damaged: damaged, scale: 1)
                let two = try drawn(style, damaged: damaged, scale: 2)
                // No edge is smoothed: a pixel is clear or of the rail's one color.
                #expect(Set(one.joined()).count <= 2, "\(style)")
                #expect(Set(two.joined()).count <= 2, "\(style)")
                // At two pixels a point every point is four pixels of the color it has at one.
                for y in 0..<56 {
                    for x in 0..<6 { #expect(two[y][x] == one[y / 2][x / 2], "\(style) \(x),\(y)") }
                }
            }
        }
    }

    @Test func dotsAndDashesRunOnFromRowToRow() {
        // Rows 28 points tall, some above the start of the pattern as the rows of a list are.
        for (style, pitch, length, lead) in [(Rail.Style.dotted, 6, 2, 2), (.dashed, 7, 4, 0)] {
            var painted: Set<Int> = []
            for row in -3..<4 {
                for bar in Rail.bars(style, height: 28, phase: CGFloat(row * 28)) {
                    #expect(bar.minY >= 0 && bar.maxY <= 28)
                    painted.formUnion((Int(bar.minY)..<Int(bar.maxY)).map { $0 + row * 28 })
                }
            }
            let wanted = Set((-84..<112).filter { (0..<length).contains((($0 % pitch) + pitch) % pitch - lead) })
            #expect(painted == wanted, "\(style)")
        }
    }

    // MARK: Row

    /// A total has no rail of its own. When it holds a damaged line, the rail of that line stands in the margin
    /// and the text stays in line with the rows around it.
    @Test func aDamagedTotalIsMarkedInTheMargin() throws {
        func drawn(damaged: Bool) throws -> [[Dot]] {
            let view = RowView(frame: NSRect(x: 0, y: 0, width: 200, height: RowView.height))
            view.content = RowContent(
                damaged: damaged, text: [.init(text: "api.example")], metrics: [.init(text: "3")], spoken: "api.example: reached 3")
            #expect(view.toolTip == (damaged ? "VERIFY FAILED" : nil))
            return try pixels(of: view)
        }
        let holds = try drawn(damaged: false), damaged = try drawn(damaged: true)
        #expect(holds.allSatisfy { $0[..<12].allSatisfy { $0.a == 0 } })
        #expect(damaged.allSatisfy { isNear($0[4], 0xF06278) && isNear($0[5], 0xF06278) }, "the line of a fact, unbroken")
        #expect(damaged.contains { isNear($0[0], 0xF06278) } && damaged.contains { isNear($0[10], 0xF06278) }, "a broken chain beside it")
        #expect(holds.map { Array($0[12...]) } == damaged.map { Array($0[12...]) })
    }

    @Test func aRowSaysItsKindBeforeItsText() {
        let report = RowContent(
            kind: .report, text: [.init(text: "said hi")], spoken: "Model, said hi", identifier: "record.row.7")
        #expect(report.accessibilityLabel == "Unverified report: Model, said hi")
        var damaged = report
        damaged.damaged = true
        #expect(damaged.accessibilityLabel == "VERIFY FAILED, Unverified report: Model, said hi")
        #expect(RowContent(text: [.init(text: "api.example")], spoken: "api.example").accessibilityLabel == "api.example")

        let view = RowView()
        view.content = damaged
        #expect(view.accessibilityLabel() == "VERIFY FAILED, Unverified report: Model, said hi")
        #expect(view.accessibilityIdentifier() == "record.row.7")
        #expect(view.toolTip == "VERIFY FAILED, Unverified report")

        // A total over a span that holds a gap may be short, and says so.
        #expect(RowContent.Metric(text: "12", atLeast: true).shown == "≥12")
        #expect(RowContent.Metric(text: "12").shown == "12")
        #expect(RowContent.section("web", detail: "#3 → #7").isSection)
        #expect(report.copied == "said hi")
    }

    @Test func aRowShowsItsSelectionItsPointerAndItsDamage() throws {
        let view = RowView(frame: NSRect(x: 0, y: 0, width: 400, height: 28))
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 28))
        holder.addSubview(view)
        let stage = Stage(holder, width: 400, height: 28)
        defer { stage.close() }
        view.content = RowContent(kind: .gap, damaged: true, text: [.init(text: "12 lines missing")], spoken: "12 lines missing")
        // Past the end of the text, where only the fill shows: none, then that of the row under
        // the pointer, then that of the selected row.
        #expect(try pixels(of: view)[4][394].a == 0)
        view.isHovered = true
        #expect(isNear(try pixels(of: view)[4][394], 0x191C22))
        view.isSelected = true
        #expect(isNear(try pixels(of: view)[4][394], 0x21252D))
        // The rail stands 12 points in, and on a damaged line it is carmine whatever the kind.
        #expect(isNear(try pixels(of: view)[1][12], 0xF06278))
        #expect(try pixels(of: view)[5][12] == pixels(of: view)[4][394])
        view.content.damaged = false
        #expect(isNear(try pixels(of: view)[1][12], 0xE5A835))
    }

    // MARK: List

    @Test func rowsThatArriveComeInAtTheTopWhileTheNewestIsInView() {
        let table = RowTable(label: "Record")
        let stage = Stage(table)
        defer { stage.close() }
        table.show(page(1...100))
        stage.layout()
        #expect(table.table.numberOfRows == 100)
        #expect(seq(table, row: 0) == 100)
        #expect(table.table.accessibilityLabel() == "Record")

        table.show(page(1...103))
        #expect(table.table.numberOfRows == 103)
        #expect(table.contentView.bounds.minY == 0)
        #expect(topSeq(table) == 103)
        #expect(table.newAbove == 0)
    }

    @Test func rowsInViewStayWhereTheyAreOnceTheNewestIsOutOfView() {
        let table = RowTable(label: "Record")
        let stage = Stage(table)
        defer { stage.close() }
        var counts: [Int] = []
        table.onNewAbove = { counts.append($0) }
        table.show(page(1...100))
        stage.layout()
        scroll(table, to: 280)
        #expect(topSeq(table) == 90)

        table.show(page(1...105))
        #expect(table.contentView.bounds.minY == CGFloat(420))
        #expect(topSeq(table) == 90)
        #expect(table.newAbove == 5)
        table.show(page(1...107))
        #expect(topSeq(table) == 90)
        #expect(counts == [5, 7])

        // Rows of another run are other rows: the row at the top keeps its place when it is still listed.
        table.show(page(1...110, generation: 1))
        #expect(topSeq(table) == 90)

        table.scrollToNewest()
        #expect(table.contentView.bounds.minY == 0)
        #expect(table.newAbove == 0)
        #expect(counts.last == 0)
    }

    /// On its way to the newest row the list goes where the person takes it, and stays there.
    @Test func aScrollOnTheWayToTheNewestIsThePersons() throws {
        let table = RowTable(label: "Record")
        let stage = Stage(table)
        defer { stage.close() }
        table.show(page(1...100))
        stage.layout()
        let center = NotificationCenter.default, wheel = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
        /// Where the list is once the way there is over, which `during` came in the middle of.
        func place(during: () -> Void) -> CGFloat {
            scroll(table, to: 1_400)
            var over: (@MainActor () -> Void)?
            table.isInFront = { true }
            table.glide = { over = $2 }
            table.scrollToNewest(animated: true)
            during()
            over?()
            return table.contentView.bounds.minY
        }
        #expect(place {} == 0)
        #expect(place {
            center.post(name: NSScrollView.willStartLiveScrollNotification, object: table)
            scroll(table, to: 840)
            center.post(name: NSScrollView.didEndLiveScrollNotification, object: table)
        } == 840)
        #expect(place {
            table.scrollWheel(with: wheel)
            scroll(table, to: 840)
        } == 840)
        #expect(place { table.move(.oldest) } == 100 * RowView.height - table.contentView.bounds.height)
        #expect(place { table.select(RowID(60)) } != 0)

        // Rows that arrive on the way are newer still: it goes to them.
        #expect(place { table.show(page(1...105)) } == 0)
        #expect(topSeq(table) == 105 && table.newAbove == 0)
    }

    @Test func theSelectionFollowsItsRowAndIsDroppedWithIt() {
        let table = RowTable(label: "Record")
        let stage = Stage(table)
        defer { stage.close() }
        var chosen: [RowID?] = []
        table.onSelect = { chosen.append($0) }
        table.show(page(1...100))
        stage.layout()
        table.select(RowID(95))
        #expect(table.table.selectedRow == 5)

        // Rows arrive above it, at the newest and once scrolled away.
        table.show(page(1...108))
        #expect(table.table.selectedRow == 13)
        scroll(table, to: 280)
        table.show(page(1...110))
        #expect(table.table.selectedRow == 15)
        // The oldest rows leave, then every row is loaded again.
        table.show(page(50...110))
        #expect(table.table.selectedRow == 15)
        table.show(page(50...112, generation: 1))
        #expect(table.table.selectedRow == 17)
        #expect(table.selection == RowID(95))
        // The caller chose the row, and it never left: nobody is told.
        #expect(chosen.isEmpty)

        // Its row leaves the list: the selection goes with it, and that is said once.
        table.show(page(100...114, generation: 1))
        #expect(table.selection == nil)
        #expect(table.table.selectedRow == -1)
        #expect(chosen == [nil])
    }

    @Test func rowsThatArriveDuringAScrollWaitForItsEnd() {
        let table = RowTable(label: "Record")
        let stage = Stage(table)
        defer { stage.close() }
        table.show(page(1...100))
        stage.layout()
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: table)
        table.show(page(1...104))
        table.show(page(1...109))
        #expect(table.table.numberOfRows == 100)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: table)
        #expect(table.table.numberOfRows == 109)
        #expect(seq(table, row: 0) == 109)
    }

    @Test func aRowThatJustMovedTakesNoClick() throws {
        #expect(RowStanding.wait == .milliseconds(700))
        let table = RowTable(label: "Record")
        let stage = Stage(table)
        defer { stage.close() }
        let clock = Clock()
        table.now = { clock.now }
        var chosen: [RowID?] = []
        var activated: [RowID] = []
        table.onSelect = { chosen.append($0) }
        table.onActivate = { activated.append($0) }
        table.show(page(1...100))
        stage.layout()
        #expect(table.takesClicks)

        // A line arrives while the newest is in view: every row in view moves down by one.
        table.show(page(1...101))
        #expect(!table.takesClicks)
        try click(table, row: 0)
        try click(table, row: 0, clicks: 2)
        #expect(table.selection == nil)
        #expect(chosen.isEmpty && activated.isEmpty)
        clock.now += .milliseconds(699)
        #expect(!table.takesClicks)
        try click(table, row: 0)
        #expect(table.selection == nil)

        // Once the rows have stood for 700 ms, a click lands on the row under it.
        clock.now += .milliseconds(1)
        #expect(table.takesClicks)
        try click(table, row: 0)
        #expect(table.selection == RowID(101))
        #expect(chosen == [RowID(101)])
        try click(table, row: 0, clicks: 2)
        #expect(activated == [RowID(101)])

        // The keyboard acts on the row it is on, wherever that row moved: it does not wait.
        table.show(page(1...102))
        #expect(!table.takesClicks)
        table.move(.down)
        #expect(table.selection == RowID(100))

        // Scrolled away from the newest, rows that arrive move nothing in view.
        clock.now += .seconds(1)
        scroll(table, to: 280)
        table.show(page(1...106))
        #expect(table.takesClicks)

        // A Command-click on the selected row, or a click under the last row, lets the selection go.
        try click(table, row: 6, [.command])
        #expect(table.selection == nil)
        try click(table, row: 6)
        #expect(table.selection == RowID(100))
        try click(table, row: table.table.numberOfRows)
        #expect(table.selection == nil)
        #expect(chosen == [RowID(101), RowID(100), nil, RowID(100), nil])
    }

    @Test func theKeysOfTheList() throws {
        let table = RowTable(label: "Record")
        let stage = Stage(table)
        defer { stage.close() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        table.pasteboard = board
        var activated: [RowID] = []
        table.onActivate = { activated.append($0) }
        // A heading stands over the newest rows: it takes no selection.
        let rows = (1...100).map { line($0) } + [(id: RowID("heading"), row: RowContent.section("web", detail: "#3 → #7"))]
        table.show(LatestFirstPage(oldestFirst: rows))
        stage.layout()
        func press(_ special: NSEvent.SpecialKey, repeats: Bool = false) throws {
            table.table.keyDown(with: try key(typed(special), repeats: repeats, in: stage.window))
        }

        // With nothing selected, a key starts from the first row in view, past the heading.
        try press(.downArrow)
        #expect(table.selection == RowID(100))
        try press(.downArrow)
        #expect(table.selection == RowID(99))
        try press(.upArrow)
        try press(.upArrow)
        #expect(table.selection == RowID(100))
        // Fourteen rows are in view: a page is thirteen.
        try press(.pageDown)
        #expect(table.selection == RowID(87))
        try press(.pageUp)
        #expect(table.selection == RowID(100))
        try press(.end)
        #expect(table.selection == RowID(1))
        #expect(table.table.rect(ofRow: 100).maxY <= table.documentVisibleRect.maxY)
        try press(.home)
        #expect(table.selection == RowID(100))
        #expect(table.contentView.bounds.minY == 0)

        // Return activates the selected row once, however long it is held.
        try press(.carriageReturn)
        try press(.carriageReturn, repeats: true)
        try press(.enter)
        #expect(activated == [RowID(100), RowID(100)])

        table.table.keyDown(with: try key("c", [.command], in: stage.window))
        #expect(board.string(forType: .string) == "copy 100")

        // Any other key is not the list's: it goes on up the responder chain.
        #expect(!table.takes(try key("a", in: stage.window)))
        #expect(!table.takes(try key("\u{1B}", in: stage.window)))
        #expect(!table.takes(try key(typed(.downArrow), [.command], in: stage.window)))
        table.select(nil)
        #expect(!table.takes(try key("\r", in: stage.window)))
        #expect(!table.takes(try key("c", [.command], in: stage.window)))
    }

    @Test func aResizeKeepsEveryRowAsWideAsTheList() throws {
        let table = RowTable(label: "Record")
        let stage = Stage(table)
        defer { stage.close() }
        table.show(page(1...100))
        stage.layout()
        table.select(RowID(96))
        for width in [900, 481, 1280] as [CGFloat] {
            stage.resize(width: width, height: 392)
            #expect(table.contentSize.width == width)
            #expect(table.table.tableColumns.first?.width == width)
            #expect(try #require(table.table.rowView(atRow: 0, makeIfNecessary: true)).frame.width == width)
        }
        // Nothing was loaded again: the rows, the place and the selection are as they were.
        #expect(table.table.numberOfRows == 100)
        #expect(table.table.selectedRow == 4)
        #expect(table.contentView.bounds.minY == 0)
    }

    // MARK: Lens view

    @Test func eachLensKeepsItsTableAndOnlyTheLensShownIsInTheViewTree() throws {
        final class Shown {}
        let record = Shown(), diff = Shown(), view = LensView()
        let stage = Stage(view)
        defer { stage.close() }
        var chosen: [RowID?] = [], opened: [RowID] = []
        view.onSelect = { chosen.append($0) }
        view.onOpen = { opened.append($0) }
        let recordTable = view.show(record, label: "Record", identifier: "lens.record")
        recordTable.show(page(1...100))
        stage.layout()
        #expect(recordTable.superview === view && view.table === recordTable)
        #expect(recordTable.table.numberOfRows == 100)
        #expect(recordTable.table.accessibilityIdentifier() == "lens.record")
        recordTable.select(RowID(90))
        scroll(recordTable, to: 280)
        #expect(stage.window.makeFirstResponder(recordTable.table))

        let diffTable = view.show(diff, label: "Diff")
        diffTable.show(page(1...5))
        stage.layout()
        #expect(diffTable !== recordTable)
        #expect(diffTable.superview === view && diffTable.table.numberOfRows == 5)
        #expect(recordTable.superview == nil && recordTable.window == nil)
        #expect(descendants(of: view).compactMap { $0 as? RowTable }.count == 1)
        // The keyboard went with the lens.
        #expect(stage.window.firstResponder === diffTable.table)
        // Only the table shown says what was chosen.
        diffTable.move(.down)
        recordTable.onSelect?(RowID(3))
        #expect(chosen == [RowID(5)])

        // Shown again, it is the same table, where it was, with what arrived above.
        #expect(view.show(record, label: "Record") === recordTable)
        recordTable.show(page(1...104))
        stage.layout()
        #expect(recordTable.superview === view && diffTable.superview == nil)
        #expect(recordTable.page.count == 104)
        #expect(recordTable.selection == RowID(90))
        #expect(topSeq(recordTable) == 90)
        #expect(recordTable.newAbove == 4)
        // Where a link of the inspector leads is for the owner of the lenses to say.
        view.inspector.onOpen?(RowID(42))
        #expect(opened == [RowID(42)] && recordTable.selection == RowID(90))
    }

    // MARK: Inspector

    @Test func theInspectorListsNewestFirstCopiesAValueAndColorsJSON() throws {
        let inspector = Inspector(identifier: "lens.inspector")
        let stage = Stage(inspector, width: 340, height: 600)
        defer { stage.close() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        inspector.pasteboard = board
        var opened: [RowID] = []
        inspector.onOpen = { opened.append($0) }
        let links = (1...70).map { InspectorBlock.Link(id: RowID($0), lead: "\($0)", text: "request", isCurrent: $0 == 70) }
        let json = #"{"model": "m-1", "n": 12, "ok": true}"#
        inspector.show([
            .head("Model", detail: "1,204"),
            .standing(.report, "Said by a program, not seen"),
            .section("Fields"),
            .fields([.init(name: "host", value: "api.example"), .init(name: "asked by", value: "1,203", link: RowID(1_203))]),
            .rows("Same request", oldestFirst: links),
            .code(json),
        ])
        stage.layout()
        func presses() -> [Pressable] { descendants(of: inspector).compactMap { $0 as? Pressable } }
        func press(_ label: String) throws -> Pressable {
            try #require(presses().first { $0.accessibilityLabel() == label }, "\(label)")
        }
        #expect(inspector.accessibilityIdentifier() == "lens.inspector")
        func says(_ words: String) -> Bool {
            descendants(of: inspector).contains { ($0 as? NSTextField)?.stringValue == words && !$0.isHiddenOrHasHiddenAncestor }
        }
        #expect(says("Model") && says("1,204"))
        // What Ravine knows of the row stands beside the rail that shows it. The rail is as wide as its marks
        // however short the words are, which start right after it.
        let rails = descendants(of: inspector).compactMap { $0 as? RailView }
        #expect(rails.map(\.frame.width) == [Rail.width])
        let said = try #require(descendants(of: inspector).first { ($0 as? NSTextField)?.stringValue == "Said by a program, not seen" })
        #expect(said.alignmentRect(forFrame: said.frame).minX == Rail.width + 8, "the words stand away from their rail")

        // A click on a name copies its value, and a value that names a row is a link to it.
        let name = try press("Copy host")
        #expect(name.accessibilityPerformPress())
        #expect(board.string(forType: .string) == "api.example")
        #expect(says("Copied"))
        #expect(try press("asked by: 1,203").accessibilityPerformPress())
        #expect(opened == [RowID(1_203)])
        let labels = descendants(of: inspector).compactMap { $0 as? NSTextField }
        let value = try #require(labels.first { $0.stringValue == "api.example" })
        #expect(value.isSelectable)

        // The list holds the newest sixty, the newest at the top.
        let listed = presses().compactMap { $0.accessibilityLabel() }.filter { $0.hasSuffix(" request") && $0 != "Same request" }
        #expect(listed.count == 60)
        #expect(listed.first == "70 request" && listed.last == "11 request")
        #expect((try press("70 request") as? RowButton)?.isOn == true)
        #expect(try press("69 request").accessibilityPerformPress())
        #expect(opened.last == RowID(69))
        // Its heading folds it away and opens it again.
        #expect(try press("Same request").accessibilityPerformPress())
        #expect(!presses().contains { $0.accessibilityLabel() == "70 request" })
        #expect(try press("Same request").accessibilityPerformPress())
        #expect(presses().contains { $0.accessibilityLabel() == "70 request" })

        // Recorded JSON keeps its text and is colored by what each part is.
        let code = try #require(descendants(of: inspector).compactMap { $0 as? NSTextView }.first)
        #expect(code.string == json)
        #expect(code.isSelectable && !code.isEditable)
        let text = try #require(code.textStorage)
        func ink(_ part: String) throws -> NSColor? {
            let at = (json as NSString).range(of: part)
            try #require(at.location != NSNotFound)
            return text.attribute(.foregroundColor, at: at.location, effectiveRange: nil) as? NSColor
        }
        #expect(try ink("\"model\"") == Paint.jsonName.color)
        #expect(try ink("\"m-1\"") == Paint.jsonString.color)
        #expect(try ink("12") == Paint.jsonNumber.color)
        #expect(try ink("true") == Paint.jsonWord.color)
        #expect(try ink("{") == Paint.ink2.color)

        // With no row selected it says so, and holds nothing else.
        inspector.show([], empty: "Nothing selected")
        #expect(presses().allSatisfy { $0.accessibilityLabel() == "Close inspector" })
        #expect(says("Nothing selected"))
        var closed = 0
        inspector.onClose = { closed += 1 }
        #expect(try press("Close inspector").accessibilityPerformPress())
        #expect(closed == 1)
    }

    @Test func inspectorActionsAlignFlushWithoutLeadAndMonoPathsWrapAtSlashes() throws {
        let inspector = Inspector(identifier: "lens.inspector")
        let stage = Stage(inspector, width: 340, height: 600)
        defer { stage.close() }
        let path = "/home/ravine/src/app/server/routes.py"
        let hash = String(repeating: "0", count: 64)
        inspector.show([
            .head("File", detail: "1,204"),
            .section("Fields"),
            .fields([.init(name: "path", value: path), .init(name: "prev", value: hash)]),
            .rows("Actions", oldestFirst: [
                InspectorBlock.Link(id: RowID("raw"), lead: "", text: "Show raw line"),
                InspectorBlock.Link(id: RowID("copy"), lead: "", text: "Copy JSON"),
                InspectorBlock.Link(id: RowID("diff"), lead: "", text: "Show in Diff"),
            ]),
        ])
        stage.layout()
        let labels = descendants(of: inspector).compactMap { $0 as? OpticalLabel }
        let header = try #require(descendants(of: inspector).compactMap { $0 as? RowButton }.first { $0.accessibilityLabel() == "Actions" })
        let action = try #require(labels.first { $0.text == "Show in Diff" })
        let headerX = header.convert(NSPoint.zero, to: inspector).x
        let actionX = action.convert(NSPoint.zero, to: inspector).x
        #expect(abs(actionX - headerX) <= 2, "Actions row must align flush with section header (headerX=\(headerX), actionX=\(actionX))")

        let pathLabel = try #require(labels.first { $0.stringValue == path })
        let hashLabel = try #require(labels.first { $0.stringValue == hash })
        #expect(pathLabel.lineBreakMode == .byWordWrapping, "mono path should break at / rather than mid-word")
        #expect(!pathLabel.stringValue.contains("\u{200B}"), "copyable path must stay pure without zero-width spaces")
        #expect(hashLabel.lineBreakMode == .byCharWrapping, "unbroken hash keeps char wrapping")
    }

    // MARK: Secret field

    /// A field in a window, with the keyboard in it and a tracer that keeps what it records.
    private func secretField() throws -> (stage: Stage, field: SecretField, editor: NSTextView, tracer: AppTracer) {
        let tracer = AppTracer(
            config: TracerConfig(enabled: true, categories: .all, enableStepCapture: true, retainInMemory: true))
        AppKitTracer.shared = AppKitTracer()
        AppKitTracer.shared.install(tracer: tracer, answersSignal: false)
        AppKitTracer.shared.secureInputIsOn = { false }
        let field = SecretField(placeholder: "Value", identifier: "secret.value")
        field.frame = NSRect(x: 20, y: 20, width: 200, height: 22)
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 80))
        holder.addSubview(field)
        let stage = Stage(holder, width: 300, height: 80)
        #expect(stage.window.makeFirstResponder(field))
        return (stage, field, try #require(field.currentEditor() as? NSTextView), tracer)
    }

    /// Every step from `secretField()` on is on the main actor, so no other test meets the tracer it puts in.
    private func endTrace(_ before: AppKitTracer) {
        AppKitTracer.shared.uninstall()
        AppKitTracer.shared = before
    }

    private func type(_ text: String, in editor: NSTextView) {
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    @Test func aSecretGoesFromTheFieldIntoSecretBytesAndTheFieldIsEmptied() throws {
        let before = AppKitTracer.shared
        defer { endTrace(before) }
        let (stage, field, editor, tracer) = try secretField()
        defer { stage.close() }
        var changes = 0
        field.onChange = { changes += 1 }
        #expect(field.isEmpty)
        #expect(field.takeSecretBytesAndClear() == nil)

        type("sk-", in: editor)
        type("läuft€", in: editor)
        type("9", in: editor)
        // The owner hears that the field holds something, once: never one call a key.
        #expect(!field.isEmpty)
        #expect(changes == 1)

        let bytes = try #require(field.takeSecretBytesAndClear())
        #expect(bytes.withUnsafeBytes { Array($0) } == Array("sk-läuft€9".utf8))
        bytes.wipe()
        #expect(bytes.isWiped)
        #expect(editor.string.isEmpty && editor.textStorage?.length == 0)
        #expect(field.stringValue.isEmpty)
        #expect(field.isEmpty && changes == 2)
        #expect(field.takeSecretBytesAndClear() == nil)
        #expect(field.accessibilityIdentifier() == "secret.value")
        // The tracer holds typed text back for exactly as long as the field is edited.
        #expect(tracer.isSecretFieldActive == (field.currentEditor() != nil))
    }

    @Test func aFieldThatLeavesTheScreenIsEmptied() throws {
        let before = AppKitTracer.shared
        defer { endTrace(before) }
        // Hidden, as a panel that closes hides it.
        var (stage, field, editor, tracer) = try secretField()
        type("hunter2", in: editor)
        #expect(tracer.isSecretFieldActive)
        field.isHidden = true
        #expect(editor.textStorage?.length == 0 && field.stringValue.isEmpty && field.isEmpty)
        #expect(!tracer.isSecretFieldActive)
        #expect(field.takeSecretBytesAndClear() == nil)
        stage.close()

        // Taken out of its window, as a dock that closes takes it.
        (stage, field, editor, tracer) = try secretField()
        type("hunter2", in: editor)
        field.removeFromSuperview()
        #expect(editor.textStorage?.length == 0 && field.stringValue.isEmpty && field.isEmpty)
        #expect(!tracer.isSecretFieldActive)
        stage.close()

        // Its window closes and keeps its views: what was typed is gone all the same.
        (stage, field, editor, tracer) = try secretField()
        type("hunter2", in: editor)
        stage.close()
        #expect(field.window != nil && editor.textStorage?.length == 0 && field.stringValue.isEmpty && field.isEmpty)
        #expect(!tracer.isSecretFieldActive && field.takeSecretBytesAndClear() == nil)

        // Disabled: AppKit drops the keyboard without a word, and the tracer still hears of it.
        (stage, field, editor, tracer) = try secretField()
        field.isEnabled = false
        #expect(!tracer.isSecretFieldActive)
        stage.close()
    }

    @Test func nothingKeepsOrChangesWhatIsTyped() throws {
        let before = AppKitTracer.shared
        defer { endTrace(before) }
        let (stage, field, editor, _) = try secretField()
        defer { stage.close() }
        #expect(!editor.allowsUndo)
        #expect(!editor.isRichText && !editor.importsGraphics)
        #expect(!editor.isContinuousSpellCheckingEnabled && !editor.isGrammarCheckingEnabled)
        #expect(!editor.isAutomaticSpellingCorrectionEnabled && !editor.isAutomaticTextReplacementEnabled)
        #expect(!editor.isAutomaticTextCompletionEnabled && !field.isAutomaticTextCompletionEnabled)
        #expect(!editor.isAutomaticQuoteSubstitutionEnabled && !editor.isAutomaticDashSubstitutionEnabled)
        #expect(!editor.isAutomaticLinkDetectionEnabled && !editor.isAutomaticDataDetectionEnabled)
        #expect(!field.allowsEditingTextAttributes)

        // Nothing typed can be brought back.
        type("hunter2", in: editor)
        #expect(editor.undoManager?.canUndo != true)
        field.clear()
        #expect(editor.undoManager?.canUndo != true && editor.undoManager?.canRedo != true)
        // The field stays its own delegate, so nothing else hears the commands typed in it.
        field.delegate = nil
        #expect(field.delegate === field)

        // One newline at the end of what is pasted is not part of the value, and text of several
        // lines is left out whole.
        #expect(stage.window.makeFirstResponder(field))
        let again = try #require(field.currentEditor() as? NSTextView)
        #expect(!again.allowsUndo)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for (pasted, refused) in [("kept-\n", false), ("a\nb", true)] {
            board.clearContents()
            board.setString(pasted, forType: .string)
            _ = again.readSelection(from: board, type: .string)
            #expect(field.refusesLines == refused)
        }
        let bytes = try #require(field.takeSecretBytesAndClear())
        #expect(bytes.withUnsafeBytes { Array($0) } == Array("kept-".utf8))
        bytes.wipe()
        #expect(!field.refusesLines)
    }

    /// The field and the tracer together: each thing is told once, and nothing of what is typed.
    @Test func theTraceNamesOnlyTheKeysThatLeaveOrConfirmTheField() throws {
        let before = AppKitTracer.shared
        defer { endTrace(before) }
        let (stage, field, editor, tracer) = try secretField()
        defer { stage.close() }
        func events(_ name: String) -> [TraceEvent] { tracer.capturedEvents.filter { $0.name == name } }
        func press(_ code: UInt16, _ typed: String, _ flags: NSEvent.ModifierFlags = []) throws {
            AppKitTracer.shared.observe(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: stage.window.windowNumber, context: nil,
                characters: typed, charactersIgnoringModifiers: typed, isARepeat: false, keyCode: code)))
        }
        #expect(tracer.isSecretFieldActive)

        // However much is typed, one mark says that something was. Keys that move or edit say how a secret is
        // typed: they are not named.
        for (code, typed) in [(4, "h"), (32, "u"), (45, "n"), (51, "\u{7f}"), (123, "\u{F702}")] as [(UInt16, String)] { try press(code, typed) }
        type("hunter2", in: editor)
        #expect(events("input.secretInput").count == 1)

        // Return is left to the window until the owner takes it, and Escape always is.
        var submitted = 0
        #expect(!field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        field.onSubmit = { submitted += 1 }
        #expect(field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(submitted == 1)
        #expect(!field.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(events("input.keyDown").isEmpty, "the field says nothing of its keys itself")

        // No modifier, no repeat, no width and no count.
        try press(36, "\r", .shift)
        try press(48, "\t")
        try press(53, "\u{1b}")
        #expect(events("input.keyDown").map { $0.fields["keyName"] } == ["return", "tab", "escape"])
        #expect(events("input.keyDown").allSatisfy { $0.fields["modifiers"] == "<redacted>" && $0.fields["isRepeat"] == nil })

        // While the field has the keyboard, what any other code says of typed text is kept out.
        tracer.record(category: .input, name: "probe", fields: ["text": "hunter2", "characters": "7"])
        #expect(events("probe").first?.fields == ["text": "<redacted>", "characters": "<redacted>"])
        let said = tracer.capturedEvents.flatMap { $0.fields.values }
        #expect(!said.contains { $0.contains("hunter2") || $0 == "7" })

        // The keyboard leaves the field, and keys have their names again.
        #expect(stage.window.makeFirstResponder(nil))
        #expect(!tracer.isSecretFieldActive)
        try press(4, "h")
        #expect(events("input.keyDown").last?.fields["keyName"] == "printable" && events("input.secretInput").count == 1)
    }
}
