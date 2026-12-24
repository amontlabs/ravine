import AppKit

@testable import RavineAppUI

extension NSWindow {
    /// Gives `event` to the window as the one the app is handling, or does `send` with it.
    @MainActor func take(_ event: NSEvent, _ send: ((NSEvent) -> Void)? = nil) {
        let read = CurrentEvent.read
        CurrentEvent.read = { event }
        defer { CurrentEvent.read = read }
        if let send { send(event) } else { sendEvent(event) }
    }
}
