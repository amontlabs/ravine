import AppKit
import RavineAppCore
import RavineClient

/// The appearance the owner chose in the View menu. `system` follows macOS.
enum AppearanceChoice: String, CaseIterable, Identifiable {
    case system, dark, light

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        }
    }

    /// Set on the whole app, so the window, the menu bar panel and AppKit views all follow it.
    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .dark: NSAppearance(named: .darkAqua)
        case .light: NSAppearance(named: .aqua)
        }
    }

    static let storageKey = "ravine.appearance"
}
