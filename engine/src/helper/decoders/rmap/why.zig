//! What is wrong with a refused reading map, in words for the person who wrote or imported it:
//! one sentence for each error of the compiler, with the word it stands at and what would have
//! been right there. The line is beside it, in `Diag.line`.
//!
//! A map is anyone's text: what is quoted from it is one word of at most `name_max` bytes, and a
//! byte that is not visible ASCII is written as its number.

const std = @import("std");
const program = @import("program.zig");
const compiler = @import("compiler.zig");

const Writer = std.Io.Writer;

/// The most bytes of a map's own word that a sentence quotes.
pub const name_max = 48;
/// The most bytes a sentence takes.
pub const text_max = 512;

/// The sentence for `err`, which `compiler.compile` gave with `diag`: with no capital at its
/// start and no full stop, to be put after the name of the file and the line.
pub fn write(w: *Writer, err: compiler.Error, diag: *const compiler.Diag) Writer.Error!void {
    const name: Name = .{ .text = diag.name };
    const want = diag.want;
    switch (err) {
        error.Syntax => switch (diag.found) {
            .byte => try w.print("a map has no use for {f} outside a string or a comment", .{name}),
            .word => try w.print("expected {s}, but found {f}", .{ want, name }),
            .string => try w.print("expected {s}, but found a string", .{want}),
            .end => try w.print("expected {s}, but the file ends here", .{want}),
        },
        error.BadString => try w.print("this string is broken: {s}", .{want}),
        error.UnknownName => {
            try w.print("there is no {s}", .{want});
            if (diag.name.len != 0) try w.print(" named {f}", .{name});
        },
        error.Duplicate => if (want.len != 0)
            try w.writeAll(want)
        else
            try w.print("{f} is declared twice on this side", .{name}),
        error.WrongKind => try w.print("{f} is of another kind: this needs {s}", .{ name, want }),
        error.TooManyKeys => try w.print("{f} is one key too many: a map names at most {d} different keys", .{ name, program.keys_max }),
        error.PoolFull => try w.print("{f} does not fit: the texts and slots of one side hold {d} bytes together at most", .{ name, program.pool_max }),
        error.ProgramTooLarge => try w.print("the map is too large: it holds at most {s}", .{want}),
        error.MissingFailClosed => try w.print("the table {f} has no last line \"else -> unknown\"", .{name}),
        error.FailOpenDefault => try w.print("\"else\" gives {f} here, and it must give \"unknown\"", .{name}),
        error.NestedTooDeep => try w.print("this is nested too deep: {s}", .{want}),
        error.Cycle => try w.print("{f} is used inside itself or before it is declared: a \"{s}\" uses only those declared above it", .{ name, want }),
        error.Unused => try w.print("the \"{s}\" named {f} is never used: use it in a rule, or remove it", .{ want, name }),
        error.UncoveredSlot => try w.print("\"take {s}\" misses a value: when the value on this path is {s}, no rule always writes it to {f}", .{ name.word(), want, name }),
        error.TooMuchWork => try w.print("the map is too long: at most {d} words and signs and {d} KiB are read, counting a \"proc\" or a \"when\" again each time it is used", .{ compiler.tokens_max, compiler.bytes_max / 1024 }),
        error.NothingRead => if (want.len != 0)
            try w.print("{s} has no \"on\" line, so it reads nothing", .{want})
        else
            try w.writeAll("the map has no \"request\" and no \"reply\" block, so it reads nothing"),
        error.WrongPlace => try w.print("{f} does not work here: it works only in {s}", .{ name, want }),
        error.IndexMayBeAbsent => try w.print("this index may have no value: end it with a number, a counter or a \"u32\", such as \"{s} or 0\"", .{name.word()}),
        error.BadCondition => try w.print("this condition is too long to work out: it holds more than {d} values at once", .{program.stack_max}),
        error.MatchTooLong => if (want.len != 0)
            try w.print("this comparison is too long: {s}", .{want})
        else
            try w.print("this comparison is too long: a text of at most {d} bytes is compared with strings of at most {d}", .{ program.match_src_max, program.match_lit_max }),
        error.TooManySteps => try w.print("reading one value could take too long: at most {d} steps and {d} KiB, counting every rule tried for it, and this is where it goes past", .{ program.steps_max, program.work_max / 1024 }),
        error.FailOpen => if (want.len != 0)
            try w.print("{f} can't be chosen by: {s}", .{ name, want })
        else
            try w.writeAll("this table could give an answer where it must say \"unknown\""),
        error.Alias => if (diag.name.len != 0)
            try w.print("{f} is written from itself", .{name})
        else
            try w.writeAll("a text is written from itself here"),
        error.TableCycle => try w.writeAll("this table leads back to itself: a table names only those declared above it"),
        error.WrongEvent => try w.writeAll("this reads something the values its rule is on do not give"),
        error.WrongRegister => try w.writeAll("a register is used here as a kind it is not"),
        error.OtherSide => try w.writeAll("this uses a name that the other side declares"),
        error.PoolTooLarge => try w.print("the texts and slots of one side hold more than {d} bytes together", .{program.pool_max}),
        // What only a program broken after it was compiled holds.
        error.BackwardJump, error.OutOfBounds, error.BadKey, error.SidesOverlap => try w.print("Ravine could not check this map ({t}). The fault is Ravine's, not the map's", .{err}),
    }
}

/// A word of the map in quotes, cut, with every byte that is not visible ASCII as its number.
const Name = struct {
    text: []const u8,

    /// The word itself, for a sentence that quotes more than it. The compiler gives a word there.
    fn word(n: Name) []const u8 {
        return n.text[0..@min(n.text.len, name_max)];
    }

    pub fn format(n: Name, w: *Writer) Writer.Error!void {
        if (n.text.len == 1 and (n.text[0] < 0x20 or n.text[0] >= 0x7f)) return w.print("the byte 0x{x:0>2}", .{n.text[0]});
        try w.writeByte('"');
        for (n.word()) |c| {
            if (c >= 0x20 and c < 0x7f) try w.writeByte(c) else try w.print("\\x{x:0>2}", .{c});
        }
        if (n.text.len > name_max) try w.writeAll("...");
        try w.writeByte('"');
    }
};
