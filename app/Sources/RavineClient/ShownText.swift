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
            if UnreadableRecordLine.isShown(scalar.value) {
                out.append(scalar)
            } else {
                out.append(contentsOf: escape(scalar.value).unicodeScalars)
            }
        }
        return String(out)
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
