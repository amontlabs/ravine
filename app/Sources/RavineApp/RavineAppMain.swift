import RavineAppUI
import SwiftUI

/// The program: it holds the app's delegate and shows the scenes of `RavineAppUI`, where every
/// view lives so tests can reach them.
@main
struct RavineApp: App {
    @NSApplicationDelegateAdaptor(RavineAppDelegate.self) private var appDelegate

    var body: some Scene {
        RavineAppScenes(delegate: appDelegate)
    }
}
