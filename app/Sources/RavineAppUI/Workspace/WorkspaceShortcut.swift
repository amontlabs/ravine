import AppKit
import RavineAppCore
import RavineClient

enum WorkspaceShortcut: Equatable {
    enum NudgeTarget: Equatable { case start, end, both }

    case lens(ComputerLens)
    case boundary, receipt, takeCheckpoint, focusFilter, newest
    case step(Int)
    case peer(Int)
    case nudge(NudgeTarget, Int)
    case toggleFold
    case openInspector
    case copyReceipt
    case exportReceipt
}

/// Which shortcut of the workspace a key is, given what has the keyboard and what lies over it.
enum LensKeyMonitor {
    static func resolve(
        keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags,
        isTextFocused: Bool = false, isOverlayOpen: Bool = false, hasPresentation: Bool = false,
        isButtonFocused: Bool = false, isTableFocused: Bool = false
    ) -> WorkspaceShortcut? {
        guard !isOverlayOpen, !hasPresentation else { return nil }
        let significant = modifiers.intersection([.command, .control, .option, .shift])
        let lower = characters?.lowercased()

        // ⌘⇧C copy receipt / ⌘⇧E export receipt
        if !isTextFocused, significant == [.command, .shift] {
            if lower == "c" { return .copyReceipt }
            if lower == "e" { return .exportReceipt }
        }

        guard !isTextFocused, modifiers.intersection([.command, .control]).isEmpty else { return nil }

        // ⌥↑ / ⌥↓ step peer computer
        if modifiers.contains(.option), !modifiers.contains(.shift) {
            if keyCode == 126 { return .peer(-1) }
            if keyCode == 125 { return .peer(1) }
        }

        // ←/→ or h/l nudge receipt (Shift=end, Option=start, plain=both)
        if keyCode == 123 || keyCode == 124 || lower == "h" || lower == "l" {
            let delta = (keyCode == 123 || lower == "h") ? -1 : 1
            let target: WorkspaceShortcut.NudgeTarget = modifiers.contains(.shift)
                ? .end : (modifiers.contains(.option) ? .start : .both)
            return .nudge(target, delta)
        }

        guard !modifiers.contains(.option) else { return nil }

        // Physical 1–4 switch lens (works on AZERTY too, with or without Shift)
        switch keyCode {
        case 18: return .lens(.record)
        case 19: return .lens(.diff)
        case 20: return .lens(.network)
        case 21: return .lens(.traffic)
        default: break
        }

        guard !modifiers.contains(.shift) else { return nil }

        if !isTableFocused && !isButtonFocused {
            if keyCode == 125 { return .step(1) }
            if keyCode == 126 { return .step(-1) }
        }

        if keyCode == 49, !isButtonFocused { return .toggleFold }
        if keyCode == 36, !isButtonFocused { return .openInspector }

        switch lower {
        case "b": return .boundary
        case "r": return .receipt
        case "t": return .takeCheckpoint
        case "f": return .focusFilter
        case "g": return .newest
        case "j": return .step(1)
        case "k": return .step(-1)
        default: return nil
        }
    }
}
