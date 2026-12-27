import Foundation
@testable import RavineAppCore
@testable import RavineAppUI
@testable import RavineClient
import Testing

/// How the app tells two lines of a record apart, by their bytes and never by `String ==`, and how it
/// shows the bytes of one it cannot read.
@Suite struct RecordBytesTests {
    static func unreadable(_ text: String) -> UnreadableRecordLine {
        UnreadableRecordLine(seq: 1, after: nil, raw: text, reason: "RecordLine: no prev")
    }

    @Test func textsAreComparedByTheirBytes() {
        let long = String(repeating: "abc", count: 20_000)
        let copy = String(decoding: Array(long.utf8), as: UTF8.self)
        #expect(RecorderModel.sameBytes(long, long), "one storage")
        #expect(RecorderModel.sameBytes(long, copy), "two storages, the same bytes")
        #expect(!RecorderModel.sameBytes(long, long + "d"))
        #expect(!RecorderModel.sameBytes(long, String(long.dropLast()) + "d"))
        #expect(RecorderModel.sameBytes("", ""))
        #expect(RecorderModel.sameBytes("short", "short"))
        // The same text written another way: `String ==` takes it as equal, the bytes differ.
        #expect("caf\u{E9}" == "cafe\u{301}")
        #expect(!RecorderModel.sameBytes("caf\u{E9}", "cafe\u{301}"))
        // Text bridged from Foundation may hold no contiguous UTF-8.
        let bridged = NSString(string: "caf\u{E9} " + long) as String
        #expect(RecorderModel.sameBytes(bridged, "caf\u{E9} " + long))
        #expect(!RecorderModel.sameBytes(bridged, "cafe\u{301} " + long))
    }

    /// Bytes that are not UTF-8 grow to the three bytes of U+FFFD each when held, and are counted as
    /// they are held. They are shown as the bytes they are, and those left out counted as stored.
    @Test func bytesThatAreNotUTF8CountAsTheyAreHeld() {
        let entries = RecordLine.decodeEntries(Data(repeating: 0xFF, count: 1_000))
        guard case .unreadable(let u)? = entries.first, entries.count == 1 else {
            Issue.record("not one unreadable line")
            return
        }
        #expect(u.raw.utf8.count == 3_000)
        #expect(u.byteCount == 3_000)
        #expect(u.shownText.hasPrefix(#"\xff\xff"#))
        let shownBytes = UnreadableRecordLine.shownCharacters / 4
        #expect(u.shownText.hasSuffix("… (\((1_000 - shownBytes).formatted()) more bytes)"))
    }

    /// Every character `engine/src/io/printable.zig` does not show as itself is escaped.
    @Test func invisibleAndTurningCharactersAreEscaped() {
        let cases: [(String, String)] = [
            ("a\u{2028}b", #"a\u{2028}b"#), ("a\u{2029}b", #"a\u{2029}b"#), ("a\u{61C}b", #"a\u{61c}b"#),
            ("a\u{AD}b", #"a\u{ad}b"#), ("a\u{2060}b", #"a\u{2060}b"#), ("a\u{E0041}b", #"a\u{e0041}b"#),
            ("a\u{FE0F}b", #"a\u{fe0f}b"#), ("a\u{202E}b", #"a\u{202e}b"#), ("a\u{7F}\u{85}b", #"a\u{7f}\u{85}b"#),
            ("\u{1B}[2Jnot json", #"\u{1b}[2Jnot json"#), ("tab\there\\", #"tab\there\\"#), ("café ✓", "café ✓"),
        ]
        for (raw, shown) in cases { #expect(Self.unreadable(raw).shownText == shown, "\(shown)") }
    }

    /// A large line shows only its start, and says how much is left out.
    @Test func aLargeUnreadableLineShowsItsStart() {
        let u = Self.unreadable(String(repeating: "x", count: 1_048_576))
        let shown = PresentedUnreadableLine(u, scope: .computer(1))
        #expect(shown.text.count < UnreadableRecordLine.shownCharacters + 40)
        #expect(shown.text.hasSuffix("… (\((1_048_576 - UnreadableRecordLine.shownCharacters).formatted()) more bytes)"))
        #expect(shown.spokenText.count < UnreadableRecordLine.spokenCharacters + 40)
    }

    /// A line that cannot be read is shown as its own kind: never a fact, a report or a gap.
    @Test func anUnreadableLineIsShownAsItsOwnKind() {
        for text in [#"{"v":1,"seq":2,"time":"not a time"}"#, "{\"seq\":", "\u{1B}[2Jnot json"] {
            let shown = PresentedUnreadableLine(Self.unreadable(text), scope: .computer(1))
            #expect(shown.kind == .unreadable)
            #expect(!shown.visual.isVerifiedFact)
            #expect(shown.visual.badgeText == "UNREADABLE LINE")
        }
    }
}
