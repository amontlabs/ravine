import AppKit
import RavineAppCore
import RavineClient

/// The general pasteboard, for text the person copies: a placeholder, a host, a command. Never
/// a secret's value.
enum Clipboard {
    @MainActor
    static func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }
}
