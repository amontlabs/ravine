import AppKit
import RavineAppUI

/// The program: it gives the app its delegate, which makes everything the app shows, and runs it.
@main
enum RavineApp {
    @MainActor static func main() {
        let app = NSApplication.shared, delegate = RavineAppDelegate()
        app.delegate = delegate
        // The app holds its delegate weakly.
        withExtendedLifetime(delegate) { app.run() }
    }
}
