import AppKit
import Observation
import QuartzCore
import RavineClient
import Testing

@testable import RavineAppUI

// The AppKit primitives every view is built from: what they look like in each look, what one press
// does, what VoiceOver finds, and that none of them needs SwiftUI or a native menu.

/// A window that has the keys, whatever the Mac shows.
private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

/// Views in a window far from every screen, with events delivered through the app as AppKit does.
@MainActor private final class Bench {
    let window: NSWindow
    let content = Pane()

    init(_ appearance: NSAppearance.Name = .darkAqua, width: CGFloat = 480, height: CGFloat = 480) {
        _ = NSApplication.shared
        window = KeyWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.appearance = NSAppearance(named: appearance)
        window.contentView = content
        window.orderFrontRegardless()
    }

    deinit { MainActor.assumeIsolated { window.close() } }

    @discardableResult func add<V: NSView>(_ view: V, x: CGFloat = 20, y: CGFloat = 20) -> V {
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: x),
            view.topAnchor.constraint(equalTo: content.topAnchor, constant: y),
        ])
        show()
        return view
    }

    /// Lays out and draws what changed, as the end of a turn of the run loop does.
    func show() {
        content.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    /// Gives one event to the window, as the app's current one, which the click guard and focus read.
    /// Asking the app for its next event would stop the run loop the tests run on, and end the process.
    private func send(_ event: NSEvent?) throws {
        let event = try #require(event)
        window.take(event)
    }

    func mouse(_ type: NSEvent.EventType, at point: NSPoint, count: Int = 1) throws {
        try send(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count,
            pressure: type == .leftMouseDown ? 1 : 0))
    }

    func middle(_ view: NSView) -> NSPoint { view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil) }

    func click(_ view: NSView, count: Int = 1) throws { try click(at: middle(view), count: count) }

    func click(at point: NSPoint, count: Int = 1) throws {
        try mouse(.leftMouseDown, at: point, count: count)
        try mouse(.leftMouseUp, at: point, count: count)
        show()
    }

    func key(_ code: UInt16, _ characters: String = "", repeats: Bool = false) throws {
        try send(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: repeats, keyCode: code))
        show()
    }
}

@MainActor private func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }

private struct Pixel: Equatable {
    let red, green, blue, alpha: Int

    func isNear(_ swatch: Swatch) -> Bool {
        abs(red - Int((swatch.red * 255).rounded())) <= 1 && abs(green - Int((swatch.green * 255).rounded())) <= 1
            && abs(blue - Int((swatch.blue * 255).rounded())) <= 1 && alpha == 255
    }
    var brightness: Int { red + green + blue }
}

/// Pixel `x`, `y` of a sheet, from its top left.
private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> Pixel {
    let data = try #require(image.dataProvider?.data) as Data
    let at = y * image.bytesPerRow + x * 4
    return Pixel(red: Int(data[at]), green: Int(data[at + 1]), blue: Int(data[at + 2]), alpha: Int(data[at + 3]))
}

@MainActor @Observable private final class Model {
    var name = "devbox"
}

private struct Row: Identifiable, Equatable {
    let id: Int
    var text: String
}

@MainActor private var primitives: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/RavineAppUI/AppKit/Primitives")
}

@Suite(.serialized) @MainActor struct AppKitPrimitivesTests {

    // MARK: No SwiftUI, no native menu

    @Test func thePrimitivesNeedNoSwiftUIAndNoNativeMenu() throws {
        let files = try FileManager.default.contentsOfDirectory(at: primitives, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(files.count >= 11)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for word in ["SwiftUI\n", "NSHostingView", "NSMenu", "NSPopUpButton", "NSComboBox"] {
                let isPlain = !source.contains(word) || (word == "NSMenu" && !source.contains("NSMenu("))
                #expect(isPlain && !source.contains("import SwiftUI"), "\(file.lastPathComponent) has \(word)")
            }
        }
    }

    // MARK: Pane and Paint

    @Test func aPaneWritesAgainWhenWhatItReadHasChanged() async throws {
        final class Name: Pane {
            let model: Model
            let label = OpticalLabel()
            var updates = 0
            init(_ model: Model) {
                self.model = model
                super.init()
                pin(label)
            }
            override func update() {
                updates += 1
                label.text = model.name
            }
        }
        let bench = Bench(), model = Model()
        let pane = bench.add(Name(model))
        #expect(pane.label.text == "devbox")
        let before = pane.updates
        bench.show()
        #expect(pane.updates == before, "nothing changed")
        model.name = "worker"
        for _ in 0..<100 where pane.label.text != "worker" {
            try await Task.sleep(for: .milliseconds(5))
            bench.show()
        }
        #expect(pane.label.text == "worker" && pane.updates == before + 1)
    }

    /// Every color a view sets is that of the palette for the appearance it is drawn in.
    @Test func everyPaintIsTheColorOfThePalette() throws {
        for name in [NSAppearance.Name.darkAqua, .aqua] {
            let appearance = try #require(NSAppearance(named: name)), look = Look(appearance)
            #expect(look.isDark == (name == .darkAqua))
            appearance.performAsCurrentDrawingAppearance {
                for paint in Paint.allCases {
                    let drawn = paint.color.usingColorSpace(.sRGB), wanted = look.swatch(paint)
                    let parts = [drawn?.redComponent, drawn?.greenComponent, drawn?.blueComponent, drawn?.alphaComponent].map { $0 ?? -1 }
                    for (part, value) in zip(parts, [wanted.red, wanted.green, wanted.blue, wanted.alpha]) {
                        #expect(abs(part - value) < 0.002, "\(paint) in \(name.rawValue)")
                    }
                }
            }
        }
    }

    @Test func aPaintFollowsTheAppearanceItIsDrawnIn() throws {
        for (name, isDark) in [(NSAppearance.Name.darkAqua, true), (.aqua, false)] {
            let appearance = try #require(NSAppearance(named: name))
            #expect(Look(appearance).isDark == isDark)
            appearance.performAsCurrentDrawingAppearance {
                #expect(Paint.e1.color.usingColorSpace(.sRGB) == Paint.e1.swatch(Look(appearance)).nsColor)
            }
        }
    }

    @Test func everyDigitIsAsWideAsEveryOther() {
        for font in [Plex.sans(), Plex.mono(), Plex.sans(12, .medium), Plex.sans(12, italic: true), Plex.mono(12, italic: true)] {
            let widths = Set((0...9).map { ("\($0)" as NSString).size(withAttributes: [.font: font]).width })
            #expect(widths.count == 1, "\(font.fontName)")
        }
        #expect(Plex.sans().fontName.hasPrefix("IBMPlexSans") && Plex.mono().fontName.hasPrefix("IBMPlexMono"))
        #expect(Plex.sans() === Plex.sans(), "a font is made once")
    }

    // MARK: Plate

    @Test func aPlateIsCutInNinePartsInTheDarkAndInTheLight() throws {
        let size = CGSize(width: 120, height: 40)
        let fills: [(Plate.Style, Paint)] = [
            (.raised, .e3), (.chip, .e3), (.recessed, .e0), (.well, .e4), (.primary, .inv), (.accent, .clay), (.amber, .amber),
            (.carmine, .dangerBg), (.popover, .e3), (.flat(.e4), .e4),
        ]
        for look in Look.all {
            for (style, paint) in fills {
                let sheet = try #require(Plate.sheet(style, radius: 6, size: size, look: look, scale: 2))
                let image = sheet.image, middle = image.width / 2
                #expect(image.width == image.height && image.width % 2 == 1, "one middle pixel, and corners of one size")
                #expect(image.width < 240, "smaller than the plate it is stretched to")
                #expect(sheet.center.minX * CGFloat(image.width) == CGFloat(middle) && sheet.center.width * CGFloat(image.width) == 1)
                #expect(try pixel(image, middle, middle).isNear(paint.swatch(look)), "\(style) in \(look)")
                #expect(try pixel(image, 0, 0).alpha == 0, "nothing past the corner")
                // What is stretched is the same on both sides of the middle.
                for y in 0..<image.height { #expect(try pixel(image, middle - 1, y) == pixel(image, middle + 1, y)) }
                #expect(try pixel(image, 8 + 1, 8 + 1).alpha < 255, "the corner is round")
            }
        }
    }

    @Test func lightFallsOnARaisedPlateAndShadowIntoARecess() throws {
        for look in [Look(isDark: true), Look(isDark: false)] {
            func edge(_ style: Plate.Style) throws -> (top: Pixel, middle: Pixel, below: Pixel) {
                let image = try #require(Plate.sheet(style, radius: 6, size: CGSize(width: 90, height: 60), look: look, scale: 2)).image
                let x = image.width / 2
                return (try pixel(image, x, 8), try pixel(image, x, image.height / 2), try pixel(image, x, image.height - 8))
            }
            let raised = try edge(.raised), recessed = try edge(.recessed)
            #expect(raised.top.brightness >= raised.middle.brightness)
            #expect(raised.below.alpha > 0, "the lip and the contact shadow lie under it")
            #expect(recessed.top != recessed.middle)
            #expect(recessed.below.alpha == 0, "a recess casts nothing")
        }
    }

    @Test func aSheetIsSharedByEverySizeThatHoldsItsCorners() throws {
        func image(_ width: CGFloat, _ height: CGFloat, dark: Bool = true) throws -> CGImage {
            try #require(Plate.sheet(.raised, radius: 6, size: CGSize(width: width, height: height), look: Look(isDark: dark), scale: 2)).image
        }
        #expect(try image(200, 40) === image(90, 60))
        #expect(try image(200, 40) !== image(200, 40, dark: false))
        // Too short for its corners: drawn at its own height, and stretched only along its width.
        #expect(try image(200, 16).height == 2 * (16 + 8) && image(200, 16) === image(90, 16))
        #expect(Plate.sheet(.ghost, radius: 6, size: CGSize(width: 90, height: 26), look: Look(isDark: true), scale: 2) == nil)
    }

    @Test func aPlateIsDrawnAgainInTheOtherAppearance() throws {
        let bench = Bench(.darkAqua)
        let plate = bench.add(PlateView(.raised))
        plate.fix(width: 80, height: 26)
        bench.show()
        func color() throws -> Pixel {
            let contents = try #require(plate.layer?.contents)
            let image = contents as! CGImage
            return try pixel(image, image.width / 2, image.height / 2)
        }
        #expect(try color().isNear(DesignTokens.Dark.e3))
        #expect(plate.alignmentRect(forFrame: plate.frame).size == CGSize(width: 80, height: 26))
        bench.window.appearance = NSAppearance(named: .aqua)
        bench.show()
        #expect(try color().isNear(DesignTokens.Light.e3))
    }

    @Test func whatIsSentAndNotDoneIsDashedAndHasNoFill() throws {
        let bench = Bench()
        let plate = bench.add(PlateView(.ghost))
        plate.fix(width: 80, height: 26)
        bench.show()
        #expect(plate.layer?.contents == nil)
        let dashes = try #require(plate.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        #expect(dashes.lineDashPattern == [3, 2] && dashes.fillColor == nil && dashes.lineWidth == 1)
        plate.style = .raised
        bench.show()
        #expect(plate.layer?.contents != nil && dashes.superlayer == nil)
    }

    /// The curve of SwiftUI's continuous corner, from the short end of a switch to a wide plate.
    @Test func theCornerIsContinuousAtEveryHeight() {
        for (height, radius) in [(CGFloat(40), CGFloat(6)), (26, 6), (18.36, 6), (16, 8), (20, 10), (14, 8)] {
            let rect = CGRect(x: 3, y: 5, width: 90, height: height)
            let path = Plate.squircle(rect, radius: radius)
            #expect(path.boundingBoxOfPath.insetBy(dx: -0.001, dy: -0.001).contains(rect))
            #expect(rect.insetBy(dx: -0.001, dy: -0.001).contains(path.boundingBoxOfPath))
            #expect(!path.contains(CGPoint(x: 3.2, y: 5.2)) && path.contains(CGPoint(x: rect.midX, y: 5.01)))
        }
        var first = CGPoint.zero
        Plate.squircle(CGRect(x: 0, y: 0, width: 90, height: 40), radius: 10).applyWithBlock {
            if $0.pointee.type == .moveToPoint { first = $0.pointee.points[0] }
        }
        #expect(abs(first.x - (90 - 15.28665)) < 0.0001 && first.y == 0)
    }

    // MARK: OpticalButton

    @Test func aButtonIsPressedByAClickAKeyAndVoiceOver() throws {
        let bench = Bench()
        var presses = 0
        let button = bench.add(OpticalButton("Fork", symbol: "arrow.branch", id: "ravine.fork", tip: "Copy this computer") { presses += 1 })
        #expect(button.frame.height == 26 && button.frame.width > 40)
        #expect(button.isAccessibilityElement() && button.accessibilityRole() == .button)
        #expect(button.accessibilityIdentifier() == "ravine.fork" && button.accessibilityLabel() == "Fork")
        #expect(button.accessibilityChildren()?.isEmpty == true, "its words are read once")
        #expect(button.toolTip == "Copy this computer" && button.accessibilityHelp() == "Copy this computer")

        try bench.click(button)
        #expect(presses == 1)
        #expect(bench.window.firstResponder !== button, "a click leaves the keyboard where it was")
        #expect(button.accessibilityPerformPress() && presses == 2)

        #expect(bench.window.makeFirstResponder(button))
        try bench.key(49, " ")
        try bench.key(36, "\r")
        #expect(presses == 4)
        try bench.key(49, " ", repeats: true)
        #expect(presses == 4, "a key held down presses once")

        // Let go away from it: no press.
        try bench.mouse(.leftMouseDown, at: bench.middle(button))
        #expect(button.isPressed && button.phase == .pressed)
        try bench.mouse(.leftMouseDragged, at: NSPoint(x: 400, y: 20))
        #expect(!button.isPressed)
        try bench.mouse(.leftMouseUp, at: NSPoint(x: 400, y: 20))
        #expect(presses == 4)
    }

    @Test func aButtonThatIsBusyOrDisabledTakesNoPress() throws {
        let bench = Bench()
        var presses = 0
        let button = bench.add(OpticalButton("Stop", style: .carmine) { presses += 1 })
        let width = button.frame.width
        for (busy, enabled) in [(true, true), (false, false)] {
            button.isBusy = busy
            button.isEnabled = enabled
            bench.show()
            try bench.click(button)
            #expect(!button.accessibilityPerformPress() && !button.isAccessibilityEnabled() && !button.acceptsFirstResponder)
            #expect(button.alphaValue == (enabled ? 1 : 0.4), "busy is not dimmed: it is working")
            #expect(button.frame.width == width)
            #expect(button.accessibilityValue() as? String == (busy ? "In progress" : nil))
        }
        #expect(presses == 0)
        button.isEnabled = true
        try bench.click(button)
        #expect(presses == 1)
    }

    /// A double click on a row's button: the first click takes the row away, the next row moves up
    /// under the pointer, and the second click presses nothing there.
    @Test func theSecondClickOfADoubleClickPressesNoButtonThatMovedThere() throws {
        let bench = Bench()
        var removed: [Int] = []
        let rows = bench.add(Stack.column(spacing: 0))
        func show(_ ids: [Int]) {
            rows.sync(ids.map { Row(id: $0, text: "Remove") }, make: { OpticalButton($0.text) }, update: { button, row in
                button.onPress = {
                    removed.append(row.id)
                    show(ids.filter { $0 != row.id })
                }
            })
            bench.show()
        }
        show([1, 2, 3])
        let point = bench.middle(try #require(rows.arrangedSubviews.first))
        try bench.click(at: point)
        try bench.click(at: point, count: 2)
        try bench.click(at: point, count: 3)
        #expect(removed == [1])
        // A click of its own.
        try bench.click(at: point)
        #expect(removed == [1, 2])
    }

    /// The history changes while the mouse is down, and the button is given the action of the new
    /// one: the press runs the action the person saw.
    @Test func aPressRunsTheActionThatWasThereWhenItBegan() throws {
        let bench = Bench()
        var ran: [String] = []
        let button = bench.add(OpticalButton("Allow") { ran.append("before") })
        try bench.mouse(.leftMouseDown, at: bench.middle(button))
        button.onPress = { ran.append("after") }
        try bench.mouse(.leftMouseUp, at: bench.middle(button))
        #expect(ran == ["before"])
        try bench.click(button)
        #expect(ran == ["before", "after"])
    }

    /// The ring follows the person's last key or click with nothing else to tell the button so.
    @Test func theFocusRingShowsOnlyForTheKeyboard() async throws {
        let bench = Bench()
        let tracker = KeyboardFocusTracker()
        let control = OpticalButton("Fork")
        control.focusTracker = tracker
        let button = bench.add(control)
        func ring(is shown: Bool) async throws -> Bool {
            for _ in 0..<100 where button.plate.isRinged != shown {
                try await Task.sleep(for: .milliseconds(5))
                bench.show()
            }
            return button.plate.isRinged == shown
        }
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(bench.window.makeFirstResponder(button))
        bench.show()
        #expect(!button.plate.isRinged)
        tracker.note(type: .keyDown, keyCode: 48)
        #expect(try await ring(is: true))
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(try await ring(is: false))
        tracker.note(type: .keyDown, keyCode: 48)
        #expect(try await ring(is: true))
        #expect(bench.window.makeFirstResponder(nil))
        #expect(try await ring(is: false))
    }

    @Test func everyStyleHasItsPlateAndASymbolAloneIsSquare() {
        let bench = Bench()
        let plates: [(OpticalButton.Style, Plate.Style?)] = [
            (.raised, .raised), (.recessed, .recessed), (.subtle, nil), (.primary, .primary), (.clay, .accent), (.amber, .amber),
            (.carmine, .carmine), (.ghost, .ghost),
        ]
        for (index, (style, plate)) in plates.enumerated() {
            let button = bench.add(OpticalButton("Go", style: style), y: CGFloat(index) * 40)
            #expect(button.plate.style == plate, "\(style)")
        }
        let icon = bench.add(OpticalButton(symbol: "xmark", style: .subtle, compact: true, tip: "Close"), x: 200)
        #expect(icon.frame.size == CGSize(width: 22, height: 22) && icon.accessibilityLabel() == "Close")
        icon.isOn = true
        bench.show()
        #expect(icon.plate.style == .well)
    }

    @Test func aTooltipIsSixWordsOrFewer() {
        #expect(Pressable.isShort(nil) && Pressable.isShort("Only listed hosts; no local network"))
        #expect(!Pressable.isShort("Only the listed hosts and no local network"))
    }

    // MARK: OpticalField

    @Test func aFieldTellsWhatIsTypedSubmittedAndLeft() throws {
        let bench = Bench()
        var changes: [String] = [], submits = 0, escapes = 0, moves: [Int] = [], erased = 0
        let field = bench.add(OpticalField("Search the record", id: "ravine.search", symbol: "magnifyingglass"))
        field.fix(width: 200)
        field.onChange = { changes.append($0) }
        field.onSubmit = { submits += 1 }
        field.onEscape = { escapes += 1; return true }
        field.onArrow = { moves.append($0) }
        field.onDeleteWhenEmpty = { erased += 1 }
        bench.show()
        #expect(field.input.accessibilityIdentifier() == "ravine.search" && field.input.accessibilityLabel() == "Search the record")
        #expect(field.input.placeholderAttributedString?.string == "Search the record" && field.frame.height == 26)

        field.text = "set by the app"
        field.text = ""
        #expect(changes.isEmpty, "only the person's changes are told")
        #expect(!field.isEditing)
        field.focus()
        #expect(field.isEditing)
        try bench.key(0, "a")
        try bench.key(11, "b")
        #expect(changes == ["a", "ab"] && field.text == "ab")
        try bench.key(36, "\r")
        #expect(submits == 1 && field.isEditing, "Return leaves the keyboard in the field")
        try bench.key(125, "\u{F701}")
        try bench.key(126, "\u{F700}")
        try bench.key(53, "\u{1B}")
        #expect(moves == [1, -1] && escapes == 1)
        for _ in 0..<3 { try bench.key(51, "\u{7F}") }
        #expect(field.text.isEmpty && erased == 1)
        field.blur()
        #expect(!field.isEditing)
    }

    @Test func anEscapeTheFieldDoesNotUseGoesOn() throws {
        final class Around: Pane {
            var escapes = 0
            override func takeEscape() -> Bool {
                escapes += 1
                return true
            }
        }
        let bench = Bench(), around = Around(), field = OpticalField("Name")
        around.pin(field)
        bench.add(around)
        field.focus()
        try bench.key(53, "\u{1B}")
        #expect(around.escapes == 1)
        // One the field uses goes no further.
        _ = field.leavingOnEscape()
        try bench.key(53, "\u{1B}")
        #expect(around.escapes == 1 && !field.isEditing)
    }

    // MARK: Switches and marks

    @Test func aSwitchStandsWhereTheEngineSaysUntilItIsDone() throws {
        let bench = Bench()
        var presses = 0
        let toggle = bench.add(OpticalSwitch(label: "Read traffic for api.example.com", id: "ravine.read") { presses += 1 })
        #expect(toggle.frame.size == CGSize(width: 26, height: 16))
        #expect(toggle.accessibilitySubrole() == .switch && toggle.accessibilityValue() as? Int == 0)
        let knob = try #require(descendants(toggle).compactMap { $0 as? GhostKnob }.first)
        func place(_ view: PlateView) -> CGFloat? { view.isHidden ? nil : view.alignmentRect(forFrame: view.frame).minX }

        try bench.click(toggle)
        #expect(presses == 1 && !toggle.isOn, "a press asks, and moves nothing")
        toggle.pending = true
        bench.show()
        #expect(place(knob.solid) == 2 && place(knob.ghost) == 12)
        try bench.click(toggle)
        #expect(presses == 1, "what is under way is not asked again")
        toggle.isOn = true
        toggle.pending = nil
        bench.show()
        #expect(place(knob.solid) == 12 && place(knob.ghost) == nil)
        #expect(toggle.accessibilityValue() as? Int == 1 && toggle.plate.style == .flat(.clay))
    }

    @Test func segmentsAskForAChoiceAndShowItDashedUntilItIsInForce() throws {
        let bench = Bench()
        var asked: [NetworkMode] = []
        let modes = bench.add(OpticalSegments(
            [NetworkMode.closed, .limited, .open], active: .limited, label: "Network", id: "ravine.mode",
            pendingLabel: "Changing network mode", title: \.rawValue
        ) { asked.append($0) })
        modes.fix(width: 304)
        bench.show()
        let knob = try #require(descendants(modes).compactMap { $0 as? GhostKnob }.first)
        #expect(knob.solid.alignmentRect(forFrame: knob.solid.frame) == NSRect(x: 102, y: 2, width: 100, height: 26))
        #expect(knob.ghost.isHidden && modes.accessibilityRole() == .radioGroup)
        #expect(modes.segments.map { $0.accessibilityValue() as? Int } == [0, 1, 0])

        try bench.click(modes.segments[1])
        #expect(asked.isEmpty, "already in force")
        try bench.click(modes.segments[2])
        #expect(asked == [.open])
        modes.pending = .open
        bench.show()
        #expect(knob.solid.frame.minX < knob.ghost.frame.minX && !knob.ghost.isHidden)
        #expect(modes.segments[2].accessibilityValueDescription() == "Changing network mode")
        try bench.click(modes.segments[2])
        #expect(asked == [.open])

        // The arrows move the keyboard and ask for nothing.
        bench.window.makeFirstResponder(modes.segments[1])
        try bench.key(123)
        #expect(bench.window.firstResponder === modes.segments[0] && asked == [.open])
        try bench.key(49, " ")
        #expect(asked == [.open, .closed])
    }

    @Test func aCheckIsTickedByThePressOfItsWords() throws {
        let bench = Bench()
        let check = OpticalCheck("Allow api.example.com", why: "Limited mode refuses every host not on the list.")
        check.onPress = { [weak check] in check?.isOn.toggle() }
        bench.add(check).fix(width: 220)
        bench.show()
        #expect(check.frame.height > 40, "the reason wraps")
        let words = descendants(check).compactMap { $0 as? OpticalLabel }
        let places = words.map { check.convert($0.alignmentRect(forFrame: $0.frame), from: $0.superview) }
        #expect(places.count == 2 && places.allSatisfy { $0.minX == 22 && $0.width == 198 }, "both start beside the box")
        try bench.click(check)
        #expect(check.isOn && check.accessibilityValue() as? Int == 1 && check.accessibilityRole() == .checkBox)
    }

    @Test func everyStateOfAComputerHasItsShape() throws {
        #expect(StatusDot.Mark(.running) == .lit && StatusDot.Mark(.paused) == .bars && StatusDot.Mark(.stopped) == .ring)
        #expect(StatusDot.Mark(.notObserved) == .broken)
        for state in ComputerState.allCases where ![.running, .paused, .stopped, .notObserved].contains(state) {
            #expect(StatusDot.Mark(state, isFollowed: false) == .changing(isFollowed: false), "\(state)")
        }
        let bench = Bench()
        let dot = bench.add(StatusDot(.init(.starting), label: "Starting"))
        let moves = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func pulses() -> Bool { (dot.layer?.sublayers ?? []).contains { $0.animation(forKey: "pulse") != nil } }
        #expect(pulses() == moves && dot.accessibilityLabel() == "Starting" && dot.frame.size == CGSize(width: 8, height: 8))
        dot.show(.init(.starting, isFollowed: false), label: "Starting")
        bench.show()
        #expect(!pulses(), "a state that is not followed stands still")
    }

    @Test func thePiecesHoldTheirSize() {
        let bench = Bench()
        let cap = bench.add(OpticalKeyCap("⌘K")), badge = bench.add(OpticalBadge("2 refused", .alert, face: .sans, dot: true), y: 60)
        let pill = bench.add(OpticalPill("api.example.com", removeLabel: "Remove api.example.com") {}, y: 100)
        let line = bench.add(OpticalDivider(), y: 140)
        line.fix(width: 100)
        bench.show()
        #expect(cap.frame.height == 16 && badge.frame.height == 17 && pill.frame.height == 20)
        #expect(line.frame.height == 1 / line.pixelScale)
        // Nothing is stretched to fill a row that is wider than its pieces.
        let button = OpticalButton("Go"), short = OpticalBadge("#1"), row = Stack.row([button, short, OpticalKeyCap("⌘5")])
        bench.add(row, y: 180).fix(width: 400)
        bench.show()
        #expect(button.frame.width < 60 && short.frame.width < 40)
        let heading = OpticalLabel.heading("This Mac")
        #expect(heading.stringValue == "THIS MAC" && heading.accessibilityLabel() == "This Mac")
        #expect(descendants(pill).contains { $0.accessibilityLabel() == "Remove api.example.com" && $0.accessibilityRole() == .button })
        #expect(badge.tone.ink == .carmine && badge.background == .carmineWash)
        let empty = EmptyStateView("No lines match", actions: [OpticalButton("Show all", compact: true)])
        empty.frame = bench.content.bounds
        bench.content.addSubview(empty)
        bench.show()
        #expect(descendants(empty).contains { ($0 as? OpticalLabel)?.text == "No lines match" })
    }

    // MARK: MenuSurface

    private func open(_ bench: Bench, _ anchor: NSView, onClose: (@MainActor () -> Void)? = nil, picked: @escaping @MainActor (String) -> Void) throws -> MenuSurface {
        func row(_ id: String, checked: Bool = false, enabled: Bool = true) -> MenuSurface.Item {
            .init(id: id, title: id.capitalized, isChecked: checked, isEnabled: enabled, onPick: { picked(id) })
        }
        let menu = MenuSurface.open(
            [.heading("Servers"), row("this-mac"), row("devbox", checked: true), .divider("more"), row("offline", enabled: false), row("gpu")],
            from: anchor, label: "Server", onClose: onClose)
        bench.show()
        return try #require(menu)
    }

    @Test func aMenuIsMovedInAndPickedFromWithTheKeyboard() throws {
        let bench = Bench()
        var picked: [String] = [], closed = 0
        let field = bench.add(OpticalField("Name"), y: 200)
        let anchor = bench.add(OpticalButton("devbox"))
        field.focus()
        let menu = try open(bench, anchor, onClose: { closed += 1 }) { picked.append($0) }
        #expect(menu.window === bench.window && menu.superview === bench.content, "in the window, and no native menu")
        #expect(menu.accessibilityRole() == .menu && menu.accessibilityLabel() == "Server")
        #expect(bench.window.firstResponder === menu && menu.cursor == "devbox", "it opens on the row in force")

        try bench.key(125)
        #expect(menu.cursor == "gpu", "over a divider and a row that cannot be picked")
        try bench.key(125)
        #expect(menu.cursor == "gpu", "it stops at the end")
        try bench.key(126, repeats: true)
        try bench.key(126)
        try bench.key(126)
        #expect(menu.cursor == "this-mac")
        try bench.key(36, "\r", repeats: true)
        #expect(picked.isEmpty, "a Return held down since before picks nothing")
        try bench.key(36, "\r")
        #expect(picked == ["this-mac"] && closed == 1 && !menu.isOpen && menu.superview == nil)
        #expect(field.isEditing, "the keyboard is back where it was")
    }

    @Test func aMenuClosesByEscapeAClickOutsideAndTheEndOfItsControl() throws {
        let bench = Bench()
        var picked: [String] = [], behind = 0
        let anchor = bench.add(OpticalButton("devbox"))
        let other = bench.add(OpticalButton("Stop") { behind += 1 }, x: 380, y: 400)

        var menu = try open(bench, anchor) { picked.append($0) }
        try bench.key(53, "\u{1B}")
        #expect(!menu.isOpen)

        menu = try open(bench, anchor) { picked.append($0) }
        try bench.click(other, count: 2)
        #expect(menu.isOpen, "the second click of the double click that opened it")
        try bench.click(other)
        #expect(!menu.isOpen && behind == 0, "the click closes the menu and reaches nothing else")

        menu = try open(bench, anchor) { picked.append($0) }
        let offline = try #require(descendants(menu).first { $0.accessibilityIdentifier() == "offline" })
        try bench.click(offline)
        #expect(menu.isOpen && picked.isEmpty)
        let gpu = try #require(descendants(menu).first { $0.accessibilityIdentifier() == "gpu" })
        #expect(gpu.accessibilityRole() == .menuItem && gpu.accessibilityLabel() == "Gpu")
        try bench.click(gpu)
        #expect(!menu.isOpen && picked == ["gpu"])

        menu = try open(bench, anchor) { picked.append($0) }
        anchor.isHidden = true
        #expect(!menu.isOpen && menu.superview == nil, "a menu never outlives what opened it")
        anchor.isHidden = false
        menu = try open(bench, anchor) { picked.append($0) }
        anchor.removeFromSuperview()
        #expect(!menu.isOpen && MenuSurface.open([.init(id: "a")], from: anchor, label: "") == nil)
    }

    @Test func aMenuStaysInTheWindowAndScrollsPastTwelveRows() throws {
        let bench = Bench()
        let anchor = bench.add(OpticalButton("devbox"), x: 400, y: 440)
        let items = (0..<40).map { MenuSurface.Item(id: "\($0)", title: "Computer \($0)") }
        let menu = try #require(MenuSurface.open(items, from: anchor, label: "Computers"))
        bench.show()
        let scroll = try #require(descendants(menu).compactMap { $0 as? NSScrollView }.first)
        let card = try #require(scroll.superview)
        #expect(menu.bounds.contains(card.frame) && card.frame.maxY <= 440, "over its control, where there is room")
        #expect(card.frame.height == 12 * 28 + 10 && scroll.contentView.bounds.minY == 0)
        for _ in 0..<20 { try bench.key(125) }
        #expect(menu.cursor == "20" && scroll.contentView.bounds.maxY == 21 * 28, "the row the keyboard is on is in view")
        // The rows change while it is open: the cursor keeps its computer.
        let row = descendants(menu).first { $0.accessibilityIdentifier() == "20" }
        menu.items = items.filter { $0.id != "3" }
        bench.show()
        #expect(menu.cursor == "20" && descendants(menu).first { $0.accessibilityIdentifier() == "20" } === row)
        menu.close()
    }

    // MARK: Stack

    @Test func aStackKeepsTheViewOfEveryItemThatStays() throws {
        let bench = Bench()
        let stack = bench.add(Stack.column(spacing: 4))
        stack.fix(width: 200)
        var made: [Int] = []
        func sync(_ rows: [Row]) {
            stack.sync(rows, make: { row -> OpticalField in
                made.append(row.id)
                return OpticalField(row.text)
            }, update: { $0.placeholder = $1.text })
            bench.show()
        }
        func fields() -> [OpticalField] { stack.arrangedSubviews.compactMap { $0 as? OpticalField } }
        sync([Row(id: 1, text: "a"), Row(id: 2, text: "b"), Row(id: 3, text: "c")])
        let (first, second, third) = (fields()[0], fields()[1], fields()[2])
        #expect(first.frame.width == 200, "a row fills its column")
        second.text = "typed"
        second.focus()

        sync([Row(id: 4, text: "d"), Row(id: 2, text: "B"), Row(id: 1, text: "a")])
        #expect(made == [1, 2, 3, 4], "only the new row was made")
        #expect(fields().count == 3 && fields()[1] === second && fields()[2] === first && third.superview == nil)
        #expect(second.placeholder == "B" && second.text == "typed" && second.isEditing, "its text and the keyboard stay")

        sync([Row(id: 1, text: "a")])
        #expect(!second.isEditing && bench.window.firstResponder === bench.window, "no row that left holds the keyboard")
        sync([])
        #expect(stack.arrangedSubviews.isEmpty && stack.subviews.isEmpty)
    }
}
