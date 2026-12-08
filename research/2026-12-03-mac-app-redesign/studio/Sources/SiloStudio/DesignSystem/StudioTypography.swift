import AppKit
import Observation
import SwiftUI

// MARK: - Space, radius and metrics

/// The one spacing scale.
public enum Space {
    /// Structural joins with no gap.
    public static let none: CGFloat = 0
    /// The offset of a badge on an icon.
    public static let xxs: CGFloat = 2
    /// Gaps inside a compact control.
    public static let xs: CGFloat = 4
    /// Between sibling controls, and from an icon to its text.
    public static let sm: CGFloat = 8
    /// Compact padding, and the gutters inside a row.
    public static let md: CGFloat = 12
    /// The standard horizontal gutter, and between the sections of a dialog.
    public static let lg: CGFloat = 16
    /// The padding of a dialog or a page.
    public static let xl: CGFloat = 20
    /// Between the major sections of a page.
    public static let xxl: CGFloat = 28
}

/// The four corner radii. Every rounded shape is `.continuous`, the stroke as well as the fill.
/// A shape nested in another takes the outer radius minus the padding between them.
public enum Radius {
    /// Keycaps and tags.
    public static let badge: CGFloat = 4
    /// Buttons, fields, rows, tabs and chips.
    public static let control: CGFloat = 6
    /// Inset groups.
    public static let card: CGFloat = 10
    /// The palette, a dialog, a toast.
    public static let modal: CGFloat = 12
}

/// The three icon sizes. Each has one weight.
public enum IconSize: CGFloat, Sendable, CaseIterable {
    /// Inline chevrons, the cross of a chip, micro glyphs.
    case xs = 10
    /// Toolbar buttons, sidebar glyphs, the leading icon of a row.
    case sm = 12
    /// The palette's search glyph, a toast's mark, an empty state's mark.
    case md = 14

    public var points: CGFloat { rawValue }
    public var weight: Font.Weight { self == .xs ? .semibold : .medium }
    public var nsWeight: NSFont.Weight { self == .xs ? .semibold : .medium }
}

public enum StudioMetrics {
    public static let windowMinSize = CGSize(width: 960, height: 620)
    public static let windowDefaultSize = CGSize(width: 1280, height: 780)

    public static let sidebarDefault: CGFloat = 204
    public static let sidebarMin: CGFloat = 184
    public static let sidebarMax: CGFloat = 248

    public static let headerHeight: CGFloat = 40
    public static let spineHeight: CGFloat = 36
    public static let filterStripHeight: CGFloat = 28

    /// Dense flight-recorder rows. Four pitches of the dotted rail.
    public static let recordRowHeight: CGFloat = 24
    /// Structured rows. Five pitches of the dotted rail.
    public static let structuredRowHeight: CGFloat = 30
    /// Navigation rows, which carry no rail.
    public static let navRowHeight: CGFloat = 28

    public static let regularControlHeight: CGFloat = 28
    public static let compactControlHeight: CGFloat = 24

    public static let inspectorMin: CGFloat = 320
    public static let inspectorMax: CGFloat = 480
    public static let splitPaneMin: CGFloat = 300

    public static let paletteWidth: CGFloat = 580
    public static let dialogFormWidth: CGFloat = 420
    public static let dialogConfirmWidth: CGFloat = 360
    public static let toastWidth: CGFloat = 320

    public static let focusRingWidth: CGFloat = 1.5
    public static let disabledOpacity: Double = 0.40
    /// How far a button sinks while pressed. Rows never scale.
    public static let pressScale: CGFloat = 0.985

    public static func controlHeight(compact: Bool) -> CGFloat {
        compact ? compactControlHeight : regularControlHeight
    }
}

// MARK: - Type

/// The seven text roles. Mono is set at the size of the sans beside it, so content is never
/// smaller than its labels.
public enum StudioType: Sendable, CaseIterable {
    /// Dialog titles, page titles, the heading of an empty state. 15 semibold.
    case pageTitle
    /// The object named in the context header. 13 semibold.
    case headerTitle
    /// Prose, names, menu items, buttons. 13.
    case body
    /// Record summaries, paths, hostnames, commands. 13 mono.
    case mono
    /// Secondary labels, lens tabs, chips, descriptions. 12.
    case meta
    /// Timestamps, checkpoint numbers, byte counts, line numbers. 12 mono.
    case monoMeta
    /// Section headers, in sentence case. 11 semibold.
    case section

    public var size: CGFloat {
        switch self {
        case .pageTitle: 15
        case .headerTitle, .body, .mono: 13
        case .meta, .monoMeta: 12
        case .section: 11
        }
    }

    public var isMonospaced: Bool { self == .mono || self == .monoMeta }

    /// Letter spacing in points.
    public var tracking: CGFloat { self == .section ? 0.2 : 0 }

    public var defaultWeight: Font.Weight {
        switch self {
        case .pageTitle, .headerTitle, .section: .semibold
        case .monoMeta: .medium
        case .body, .mono, .meta: .regular
        }
    }

    public var defaultNSWeight: NSFont.Weight {
        switch self {
        case .pageTitle, .headerTitle, .section: .semibold
        case .monoMeta: .medium
        case .body, .mono, .meta: .regular
        }
    }
}

extension Font {
    /// The font of a text role. Mono roles are tabular, so columns of digits line up.
    public static func studio(_ type: StudioType, weight: Font.Weight? = nil) -> Font {
        let weight = weight ?? type.defaultWeight
        if type.isMonospaced {
            return .system(size: type.size, weight: weight, design: .monospaced).monospacedDigit()
        }
        return .system(size: type.size, weight: weight)
    }

    /// The font of an SF Symbol at one of the three icon sizes.
    public static func studioIcon(_ size: IconSize) -> Font {
        .system(size: size.points, weight: size.weight)
    }
}

extension NSFont {
    /// The AppKit font of a text role, for table cells and menus.
    public static func studio(_ type: StudioType, weight: NSFont.Weight? = nil) -> NSFont {
        let weight = weight ?? type.defaultNSWeight
        if type.isMonospaced {
            return .monospacedSystemFont(ofSize: type.size, weight: weight)
        }
        return .systemFont(ofSize: type.size, weight: weight)
    }
}

extension NSImage.SymbolConfiguration {
    /// The symbol configuration of an icon size, for AppKit cells and menus.
    public static func studio(_ size: IconSize) -> NSImage.SymbolConfiguration {
        NSImage.SymbolConfiguration(pointSize: size.points, weight: size.nsWeight)
    }
}

extension View {
    /// Sets a text role on a view: its font and its tracking.
    public func studioFont(_ type: StudioType, weight: Font.Weight? = nil) -> some View {
        font(.studio(type, weight: weight)).tracking(type.tracking)
    }
}

/// An SF Symbol at one of the three icon sizes, hidden from VoiceOver: what it means is said by
/// the control or the row that holds it.
public struct StudioIcon: View {
    private let symbol: String
    private let size: IconSize

    public init(_ symbol: String, size: IconSize = .sm) {
        self.symbol = symbol
        self.size = size
    }

    public var body: some View {
        Image(systemName: symbol)
            .font(.studioIcon(size))
            .accessibilityHidden(true)
    }
}

// MARK: - Motion

/// The motion tokens. Every curve is critically damped and can be interrupted. Under Reduce
/// Motion a state change is instant and a spatial move becomes a short cross-fade.
public enum StudioMotion: Sendable, CaseIterable {
    /// Hover fills and focus rings.
    case hover
    /// The press detent of a button, a chip added or removed.
    case tactile
    /// Things that travel: a pane, a thumb, an underline.
    case move
    /// A dialog or the palette arriving.
    case modalIn
    /// A dialog or the palette leaving.
    case modalOut
    /// A page or a lens replacing another, as a cross-dissolve.
    case stage
    /// What follows the pointer: always immediate.
    case scrub

    public var animation: Animation? {
        switch self {
        case .hover: .easeOut(duration: 0.10)
        case .tactile: .snappy(duration: 0.14, extraBounce: 0)
        case .move: .spring(response: 0.28, dampingFraction: 0.94)
        case .modalIn: .spring(response: 0.20, dampingFraction: 0.96)
        case .modalOut: .easeOut(duration: 0.10)
        case .stage: .easeOut(duration: 0.12)
        case .scrub: nil
        }
    }

    /// What plays instead under Reduce Motion.
    public var reducedAnimation: Animation? {
        switch self {
        case .move, .modalIn, .modalOut: .easeOut(duration: 0.10)
        case .hover, .tactile, .stage, .scrub: nil
        }
    }

    public func resolved(reduceMotion: Bool) -> Animation? {
        reduceMotion ? reducedAnimation : animation
    }
}

private struct StudioAnimationModifier<Value: Equatable>: ViewModifier {
    let motion: StudioMotion
    let value: Value

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(motion.resolved(reduceMotion: reduceMotion), value: value)
    }
}

extension View {
    /// `animation(_:value:)` with a motion token, honoring Reduce Motion.
    public func studioAnimation<Value: Equatable>(_ motion: StudioMotion, value: Value) -> some View {
        modifier(StudioAnimationModifier(motion: motion, value: value))
    }
}

/// `withAnimation` with a motion token, honoring Reduce Motion.
@MainActor
public func withStudioAnimation<Result>(
    _ motion: StudioMotion,
    _ body: () throws -> Result
) rethrows -> Result {
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    return try withAnimation(motion.resolved(reduceMotion: reduceMotion), body)
}

// MARK: - Keyboard focus

/// Whether the person is moving through the app with the keyboard. A click gives a control focus
/// as Tab does, but only Tab and the arrow keys should show where that focus is: a mouse press
/// turns the rings off and one of those keys turns them back on. A text field shows its ring
/// however it got focus (`FocusRing(keyboardOnly: false)`).
@MainActor @Observable
public final class KeyboardFocusTracker {
    /// Watching starts with the first read.
    public static let shared: KeyboardFocusTracker = {
        let tracker = KeyboardFocusTracker()
        tracker.install()
        return tracker
    }()

    public private(set) var isKeyboardNavigating = false {
        didSet {
            // AppKit views that draw their own ring listen for this instead of observing.
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    /// Posted on the main thread whenever `isKeyboardNavigating` changes.
    public static let didChangeNotification = Notification.Name("StudioKeyboardFocusTrackerDidChange")

    /// Tab, and the left, right, down and up arrows.
    public static let navigationKeys: Set<UInt16> = [48, 123, 124, 125, 126]

    @ObservationIgnored private var monitor: Any?

    private init() {}

    /// Starts watching events. Calling it again does nothing.
    public func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            // Only plain values leave the event, which is not Sendable. `keyCode` exists on a
            // key event alone: AppKit raises when it is read on a mouse event.
            let type = event.type
            let keyCode: UInt16? = type == .keyDown ? event.keyCode : nil
            // A local monitor runs on the main thread, where AppKit delivers events.
            MainActor.assumeIsolated {
                KeyboardFocusTracker.shared.note(type: type, keyCode: keyCode)
            }
            return event
        }
    }

    /// Takes one event: a mouse press turns the rings off, Tab or an arrow key turns them on.
    public func note(type: NSEvent.EventType, keyCode: UInt16?) {
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if isKeyboardNavigating { isKeyboardNavigating = false }
        case .keyDown:
            if let keyCode, Self.navigationKeys.contains(keyCode), !isKeyboardNavigating {
                isKeyboardNavigating = true
            }
        default:
            break
        }
    }
}

// MARK: - Haptics

/// Trackpad detents. They do nothing on a mouse.
@MainActor
public enum StudioHaptics {
    /// One tick as something dragged snaps into place, like a caliper on a checkpoint.
    public static func alignment() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    /// One tick as a dragged value crosses a limit, like a pane reaching its narrowest width.
    public static func levelChange() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }
}
