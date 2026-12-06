import SkerneAppUI
import SwiftUI

/// The program: it holds the app's delegate and shows the scenes of `SkerneAppUI`, where every
/// view lives so tests can reach them.
@main
struct SkerneApp: App {
    @NSApplicationDelegateAdaptor(SkerneAppDelegate.self) private var appDelegate

    var body: some Scene {
        SkerneAppScenes(delegate: appDelegate)
    }
}
