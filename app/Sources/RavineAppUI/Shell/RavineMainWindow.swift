import AppKit

/// The main window while it is open, for what is placed over it.
enum RavineMainWindow {
    @MainActor static weak var current: NSWindow?

    /// Puts `window` over the main window, on its screen. macOS would choose the screen that has
    /// the keyboard, or the one the window was last on, whichever screen Ravine is on now. With
    /// no main window on screen, `window` stays where it is and this returns false.
    @MainActor @discardableResult
    static func place(_ window: NSWindow) -> Bool {
        guard let main = current, main !== window, main.isVisible, let screen = main.screen else { return false }
        window.setFrame(frame(of: window.frame.size, over: main.frame, in: screen.visibleFrame), display: false)
        return true
    }

    /// The frame of a window of `size` centered over `main` and kept inside `screen`; one larger
    /// than the screen keeps its title bar and left edge in it.
    nonisolated static func frame(of size: NSSize, over main: NSRect, in screen: NSRect) -> NSRect {
        let x = max(min((main.midX - size.width / 2).rounded(), screen.maxX - size.width), screen.minX)
        let y = min(max((main.midY - size.height / 2).rounded(), screen.minY), screen.maxY - size.height)
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }
}
