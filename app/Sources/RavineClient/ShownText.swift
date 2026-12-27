/// A text a program, a file or a server chose, as a row shows it: nothing in it can go unseen, or
/// change how the words around it read.
public enum ShownText {
    /// `text` as `writeEscaped` of `engine/src/io/printable.zig` writes it for a person: as it is, but
    /// a control character as `\xNN`, and one that is invisible or turns text around as `\u{x}`.
    public static func escaped(_ text: String) -> String {
        guard text.utf8.contains(where: { $0 < 0x20 || $0 >= 0x7F }) else { return text }
        return replaced(text) { v in
            v < 0x80 ? "\\x" + (v < 0x10 ? "0" : "") + String(v, radix: 16) : "\\u{\(String(v, radix: 16))}"
        }
    }

    /// `text` escaped, for a place among other words. One with right-to-left letters keeps them, and
    /// is set apart by the marks Unicode has for that, so that it does not turn what is beside it.
    public static func inRow(_ text: String) -> String {
        let shown = escaped(text)
        return shown.unicodeScalars.contains(where: readsRightToLeft) ? "\u{2068}\(shown)\u{2069}" : shown
    }

    /// JSON whose strings show what they hold, and mean what they meant, as `writeSafeJson` writes it.
    public static func json(_ text: String) -> String {
        guard text.utf8.contains(where: { $0 >= 0x7F }) else { return text }
        return replaced(text) { v in
            guard v >= 0x20 else { return v == 0x0A ? "\n" : "\\u00" + (v < 0x10 ? "0" : "") + String(v, radix: 16) }
            return Unicode.Scalar(v).map { String($0).utf16.map { unit in
                let hex = String(unit, radix: 16)
                return "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            }.joined() } ?? ""
        }
    }

    private static func replaced(_ text: String, _ escape: (UInt32) -> String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isShown(scalar.value) {
                out.append(scalar)
            } else {
                out.append(contentsOf: escape(scalar.value).unicodeScalars)
            }
        }
        return String(out)
    }

    /// Whether a character is shown as itself: printable ASCII, or one past the C1 controls that is not
    /// invisible (`isShown` in `engine/src/io/printable.zig`).
    private static func isShown(_ v: UInt32) -> Bool {
        if v >= 0x20 && v < 0x7F { return true }
        return v >= 0xA0 && !isInvisible(v)
    }

    /// The characters that show nothing, join or turn text around: `isInvisible` in
    /// `engine/src/io/printable.zig`.
    private static func isInvisible(_ v: UInt32) -> Bool {
        switch v {
        case 0xAD, 0x34F, 0x61C, 0x115F...0x1160, 0x17B4...0x17B5, 0x180B...0x180F, 0x200B...0x200F,
             0x2028...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFFB,
             0x1BCA0...0x1BCA3, 0x1D173...0x1D17A, 0xE0000...0xE0FFF:
            true
        default:
            false
        }
    }

    /// The blocks of the scripts written from right to left: Hebrew, Arabic, Syriac and those after
    /// them, their presentation forms, and the older ones past U+FFFF.
    private static func readsRightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x590...0x8FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
        default: false
        }
    }
}
