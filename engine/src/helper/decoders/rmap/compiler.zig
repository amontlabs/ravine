//! Compiles the readable text of a reading map (`.rvn`) into a `Program`, at load time.
//!
//! The text is read once, front to back, into the program's own fixed arrays: nothing is
//! allocated, so a map that does not fit is refused by name, never by running out of memory.
//! The program is then held to its bounds by `program.verify` before it is returned. Any text,
//! however broken or hostile, ends in a program or a typed error, with the line it stopped on.
//!
//! What the text says is written up in `README.md`; the maps that ship are files of the
//! extensions of their providers, under `extensions/`.

const std = @import("std");
const facts = @import("../facts.zig");
const tools = @import("../tools.zig");
const program = @import("program.zig");

const Program = program.Program;
const SideProgram = program.SideProgram;
const Reg = program.Reg;

pub const Error = error{
    /// A token where another was expected, or text that is not a map.
    Syntax,
    /// A string with a byte it may not hold, or with no end.
    BadString,
    /// A register, a key, a table, a procedure or a condition that no line declares.
    UnknownName,
    /// A name declared twice in one side.
    Duplicate,
    /// A register used as a kind it is not.
    WrongKind,
    /// More keys than a walker tells apart (`program.keys_max`).
    TooManyKeys,
    /// More bytes of text than a stream holds (`program.pool_max`).
    PoolFull,
    /// More registers, operations, conditions, strings, rules, patterns, tables or arms than a
    /// program holds.
    ProgramTooLarge,
    /// A table of choices with no `else` arm: what matches none of its arms must fail closed.
    MissingFailClosed,
    /// A table whose `else` arm gives anything but `unknown`.
    FailOpenDefault,
    /// Blocks, conditions or procedures nested past their limit.
    NestedTooDeep,
    /// A procedure or a named condition that names itself or one declared after it: a map has
    /// no loop, not even through its names.
    Cycle,
    /// A procedure no rule uses: its text is read only where it is used, so it is never checked.
    Unused,
    /// A slot written by `take` at a path where some value that is no string is never written
    /// to it: such a value would leave the slot `absent` instead of `unclear`.
    UncoveredSlot,
    /// The compile read more than `tokens_max` tokens or `bytes_max` bytes.
    TooMuchWork,
    /// A map that reads neither side.
    NothingRead,
    /// An operation used where its event gives it nothing to read.
    WrongPlace,
} || program.VerifyError;

/// Where the compiler stopped, for an error.
pub const Diag = struct {
    line: u32 = 0,
};

const nest_max = 8;
const macros_max = 32;
/// The tokens one compile reads, procedures and named conditions read again included: what
/// bounds a compile's time, whatever the text.
pub const tokens_max = 64 * 1024;
/// The bytes of text one compile reads, procedures and named conditions read again included:
/// blank text and comments cost no token, and are bounded here.
pub const bytes_max = 512 * 1024;
const takes_max = 64;
/// The value events a slot must be written on at a path it takes: a string's piece, and every
/// value that is no string.
const take_events: u8 = program.Event.string.bit() | program.Event.begin.bit() | program.Event.number.bit() |
    program.Event.bool.bit() | program.Event.null.bit();

/// A `take` of a slot: which rule's paths it writes on, on which events, and whether it always
/// runs when its rule does.
const Take = struct {
    reg: Reg,
    /// The rule it is part of, by its index in the program.
    rule: u16,
    /// Whether it runs each time its rule does: outside any `if`.
    always: bool,
};

const TokKind = enum { word, str, punct, eof };

const Tok = struct {
    kind: TokKind = .eof,
    text: []const u8 = "",
    line: u32 = 1,
    space_before: bool = true,
};

const Lexer = struct {
    src: []const u8,
    at: usize = 0,
    line: u32 = 1,

    fn isWordByte(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or switch (c) {
            '_', '.', '*', '^', '|', '-', ':', '/', '+', '<', '>', '!', '$', '@', '?' => true,
            else => false,
        };
    }

    fn peek(l: *const Lexer, limit: usize, ahead: usize) Error!?u8 {
        const at = l.at + ahead;
        if (at >= l.src.len) return null;
        if (at >= limit) return error.TooMuchWork;
        return l.src[at];
    }

    fn next(l: *Lexer, bytes: *usize) Error!Tok {
        const from = l.at;
        const limit = from + @min(l.src.len - from, bytes_max - bytes.*);
        defer bytes.* += l.at - from;
        var space = false;
        while (try l.peek(limit, 0)) |c| {
            if (c == '#') {
                while (try l.peek(limit, 0)) |b| {
                    if (b == '\n') break;
                    l.at += 1;
                }
            } else if (c == '\n') {
                l.line += 1;
                l.at += 1;
                space = true;
            } else if (c == ' ' or c == '\t' or c == '\r') {
                l.at += 1;
                space = true;
            } else break;
        }
        const c = (try l.peek(limit, 0)) orelse return .{ .kind = .eof, .line = l.line, .space_before = true };
        const start = l.at;
        if (c == '"') {
            l.at += 1;
            while (true) {
                const b = (try l.peek(limit, 0)) orelse return error.BadString;
                if (b == '"') break;
                if (b < 0x20 or b == 0x7f) return error.BadString;
                if (b == '\\') {
                    switch ((try l.peek(limit, 1)) orelse return error.BadString) {
                        '"', '\\' => l.at += 2,
                        else => return error.BadString,
                    }
                } else l.at += 1;
            }
            l.at += 1;
            return .{ .kind = .str, .text = l.src[start + 1 .. l.at - 1], .line = l.line, .space_before = space };
        }
        if (c == '=' and (try l.peek(limit, 1)) == '=') {
            l.at += 2;
            return .{ .kind = .word, .text = "==", .line = l.line, .space_before = space };
        }
        switch (c) {
            '{', '}', '(', ')', '[', ']', '=', ',' => {
                l.at += 1;
                return .{ .kind = .punct, .text = l.src[start..l.at], .line = l.line, .space_before = space };
            },
            else => {},
        }
        if (!isWordByte(c)) return error.Syntax;
        while (try l.peek(limit, 0)) |b| {
            if (!isWordByte(b)) break;
            l.at += 1;
        }
        return .{ .kind = .word, .text = l.src[start..l.at], .line = l.line, .space_before = space };
    }
};

/// A procedure or a named condition: the text it stands for, read again where it is used.
const Macro = struct {
    name: []const u8 = "",
    used: bool = false,
    lx: Lexer = .{ .src = "" },
    tok: Tok = .{},
};

const Parser = struct {
    lx: Lexer,
    tok: Tok = .{},
    p: *Program,
    diag: *Diag,
    side: *SideProgram = undefined,
    side_regs_from: u16 = 0,
    side_tables_from: u16 = 0,
    procs: [macros_max]Macro = @splat(.{}),
    n_procs: usize = 0,
    whens: [macros_max]Macro = @splat(.{}),
    n_whens: usize = 0,
    /// While a procedure or a condition is read in place: only those declared before it may be
    /// named.
    proc_limit: usize = macros_max,
    when_limit: usize = macros_max,
    depth: usize = 0,
    /// The events of the rule being read: what its operations may take.
    events: u8 = 0,
    in_whole: bool = false,
    place: Place = .value,
    /// Tokens read so far, against `tokens_max`.
    tokens: usize = 0,
    /// Bytes read so far, against `bytes_max`.
    bytes: usize = 0,
    /// While a named condition is checked where it is declared, before any event is known.
    lenient: bool = false,
    /// How deep in `if` the operation being read is.
    branch_depth: usize = 0,
    takes: [takes_max]Take = undefined,
    which: facts.Side = .request,
    n_takes: usize = 0,

    const Place = enum { value, raw, doc_end, body_end, table };

    fn advance(ps: *Parser) Error!void {
        ps.tokens += 1;
        if (ps.tokens > tokens_max) return error.TooMuchWork;
        ps.tok = ps.lx.next(&ps.bytes) catch |err| {
            ps.diag.line = ps.lx.line;
            return err;
        };
        ps.diag.line = ps.tok.line;
    }

    fn isWord(ps: *const Parser, w: []const u8) bool {
        return switch (ps.tok.kind) {
            .word => std.mem.eql(u8, ps.tok.text, w),
            .str, .punct, .eof => false,
        };
    }

    fn isPunct(ps: *const Parser, c: u8) bool {
        return switch (ps.tok.kind) {
            .punct => ps.tok.text[0] == c,
            .word, .str, .eof => false,
        };
    }

    fn atWord(ps: *const Parser) bool {
        return switch (ps.tok.kind) {
            .word => true,
            .str, .punct, .eof => false,
        };
    }

    fn atStr(ps: *const Parser) bool {
        return switch (ps.tok.kind) {
            .str => true,
            .word, .punct, .eof => false,
        };
    }

    fn atEof(ps: *const Parser) bool {
        return switch (ps.tok.kind) {
            .eof => true,
            .word, .str, .punct => false,
        };
    }

    fn expectWord(ps: *Parser, w: []const u8) Error!void {
        if (!ps.isWord(w)) return error.Syntax;
        try ps.advance();
    }

    fn expectPunct(ps: *Parser, c: u8) Error!void {
        if (!ps.isPunct(c)) return error.Syntax;
        try ps.advance();
    }

    fn takeWord(ps: *Parser) Error![]const u8 {
        if (!ps.atWord()) return error.Syntax;
        const w = ps.tok.text;
        try ps.advance();
        return w;
    }

    fn takeNumber(ps: *Parser, max: u64) Error!u64 {
        const w = try ps.takeWord();
        const n = std.fmt.parseInt(u64, w, 10) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return error.Syntax,
        };
        if (n > max) return error.Syntax;
        return n;
    }

    // The program's tables.

    fn addStr(ps: *Parser, raw_text: []const u8, escaped: bool) Error!program.Str {
        const p = ps.p;
        if (p.n_strs >= program.strings_max) return error.ProgramTooLarge;
        const off = p.n_str_bytes;
        var i: usize = 0;
        while (i < raw_text.len) : (i += 1) {
            var b = raw_text[i];
            if (escaped and b == '\\') {
                i += 1;
                b = raw_text[i];
            }
            if (p.n_str_bytes >= program.string_bytes_max) return error.ProgramTooLarge;
            p.str_bytes[p.n_str_bytes] = b;
            p.n_str_bytes += 1;
        }
        p.strs[p.n_strs] = .{ .off = off, .len = p.n_str_bytes - off };
        p.n_strs += 1;
        return p.n_strs - 1;
    }

    fn takeStr(ps: *Parser) Error!program.Str {
        if (!ps.atStr()) return error.Syntax;
        const s = try ps.addStr(ps.tok.text, true);
        try ps.advance();
        return s;
    }

    /// Strings one after another, commas between them allowed: their range in the table.
    fn takeStrs(ps: *Parser) Error!program.Range {
        const from = ps.p.n_strs;
        _ = try ps.takeStr();
        while (true) {
            if (ps.isPunct(',')) {
                try ps.advance();
                _ = try ps.takeStr();
            } else if (ps.atStr()) {
                _ = try ps.takeStr();
            } else break;
        }
        return .{ .from = from, .n = ps.p.n_strs - from };
    }

    fn key(ps: *Parser, text: []const u8) Error!program.Key {
        const p = ps.p;
        // A key longer than the walker keeps is never told by its name: no map may name one.
        if (text.len == 0 or text.len > 48) return error.Syntax;
        for (1..p.n_keys) |k| {
            if (std.mem.eql(u8, p.keyText(@intCast(k)), text)) return @intCast(k);
        }
        if (p.n_keys > program.keys_max) return error.TooManyKeys;
        p.keys[p.n_keys] = try ps.addStr(text, false);
        p.n_keys += 1;
        return @intCast(p.n_keys - 1);
    }

    fn reg(ps: *Parser, name: []const u8) ?Reg {
        const p = ps.p;
        for (ps.side_regs_from..p.n_regs) |r| {
            if (std.mem.eql(u8, p.str(p.regs[r].name), name)) return @intCast(r);
        }
        return null;
    }

    fn takeReg(ps: *Parser) Error!Reg {
        const w = try ps.takeWord();
        return ps.reg(w) orelse error.UnknownName;
    }

    fn kindOf(ps: *const Parser, r: Reg) program.RegKind {
        return ps.p.regs[r].kind;
    }

    fn table(ps: *Parser, name: []const u8) ?u8 {
        const p = ps.p;
        for (ps.side_tables_from..p.n_tables) |t| {
            if (std.mem.eql(u8, p.str(p.tables[t].name), name)) return @intCast(t);
        }
        return null;
    }

    fn emit(ps: *Parser, op: program.Op) Error!u16 {
        const p = ps.p;
        if (p.n_ops >= program.ops_max) return error.ProgramTooLarge;
        p.ops[p.n_ops] = op;
        p.n_ops += 1;
        return p.n_ops - 1;
    }

    fn condItem(ps: *Parser, item: program.CondItem) Error!void {
        const p = ps.p;
        if (p.n_conds >= program.cond_items_max) return error.ProgramTooLarge;
        p.conds[p.n_conds] = item;
        p.n_conds += 1;
    }

    fn resetList(ps: *Parser, regs: []const Reg) Error!program.Range {
        const p = ps.p;
        if (@as(usize, p.n_resets) + regs.len > program.resets_max) return error.ProgramTooLarge;
        const from = p.n_resets;
        for (regs) |r| {
            p.resets[p.n_resets] = r;
            p.n_resets += 1;
        }
        return .{ .from = from, .n = @intCast(regs.len) };
    }

    // Patterns.

    /// The text of a pattern: the tokens that follow each other with no space between.
    fn patternText(ps: *Parser, buf: []u8) Error![]const u8 {
        var n: usize = 0;
        var first = true;
        while (true) {
            const ok = switch (ps.tok.kind) {
                .word => true,
                .punct => ps.tok.text[0] == '(' or ps.tok.text[0] == ')',
                .str, .eof => false,
            };
            if (!ok or (!first and ps.tok.space_before)) break;
            if (n + ps.tok.text.len > buf.len) return error.Syntax;
            @memcpy(buf[n..][0..ps.tok.text.len], ps.tok.text);
            n += ps.tok.text.len;
            first = false;
            try ps.advance();
        }
        if (n == 0) return error.Syntax;
        return buf[0..n];
    }

    fn isKeyByte(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or switch (c) {
            '_', '-', ':', '/', '$', '@' => true,
            else => false,
        };
    }

    fn pattern(ps: *Parser) Error!u16 {
        var buf: [256]u8 = undefined;
        const text = try ps.patternText(&buf);
        const p = ps.p;
        if (p.n_patterns >= program.patterns_max) return error.ProgramTooLarge;
        var pat: program.Pattern = .{ .segs = .{ .from = p.n_segments } };
        var i: usize = 0;
        if (text[0] == '^') {
            pat.root = true;
            i = 1;
        }
        while (true) {
            var mask: u128 = 0;
            if (i < text.len and text[i] == '*') {
                mask = ~@as(u128, 0);
                i += 1;
            } else if (i < text.len and text[i] == '(') {
                i += 1;
                while (true) {
                    const from = i;
                    while (i < text.len and isKeyByte(text[i])) i += 1;
                    const k = try ps.key(text[from..i]);
                    mask |= @as(u128, 1) << @intCast(k);
                    if (i >= text.len) return error.Syntax;
                    if (text[i] == '|') {
                        i += 1;
                    } else if (text[i] == ')') {
                        i += 1;
                        break;
                    } else return error.Syntax;
                }
            } else {
                const from = i;
                while (i < text.len and isKeyByte(text[i])) i += 1;
                const k = try ps.key(text[from..i]);
                mask = @as(u128, 1) << @intCast(k);
            }
            if (p.n_segments >= program.segments_max or pat.segs.n >= program.segments_per_pattern) return error.ProgramTooLarge;
            p.segments[p.n_segments] = mask;
            p.n_segments += 1;
            pat.segs.n += 1;
            if (i >= text.len) break;
            if (text[i] != '.') return error.Syntax;
            i += 1;
        }
        p.patterns[p.n_patterns] = pat;
        p.n_patterns += 1;
        return p.n_patterns - 1;
    }

    // Values.

    /// Every event of the rule being read gives what the operation reads: its events are some of
    /// `allowed`, and at least one.
    fn needOnly(ps: *const Parser, allowed: u8) Error!void {
        if (ps.lenient) return;
        switch (ps.place) {
            .value => if (ps.events == 0 or ps.events & ~allowed != 0) return error.WrongPlace,
            .raw, .doc_end, .body_end, .table => return error.WrongPlace,
        }
    }

    fn needEvent(ps: *const Parser, ev: program.Event) Error!void {
        return ps.needOnly(ev.bit());
    }

    fn textArg(ps: *Parser) Error!program.Text {
        if (ps.atStr()) return .{ .lit = try ps.takeStr() };
        if (ps.isWord("text")) {
            if (!ps.in_whole) return error.WrongPlace;
            try ps.advance();
            return .whole;
        }
        if (ps.isWord("piece")) {
            try ps.needEvent(.string);
            try ps.advance();
            return .piece;
        }
        if (ps.isWord("key")) {
            try ps.advance();
            return .key;
        }
        const r = try ps.takeReg();
        if (!ps.kindOf(r).holdsText()) return error.WrongKind;
        return .{ .reg = r };
    }

    fn num(ps: *Parser) Error!program.Num {
        if (ps.isWord("len")) {
            switch (ps.place) {
                .raw => {},
                .value => try ps.needEvent(.string),
                .doc_end, .body_end, .table => return error.WrongPlace,
            }
            try ps.advance();
            return .len;
        }
        if (ps.isWord("count")) {
            try ps.needEvent(.number);
            try ps.advance();
            return .count;
        }
        if (ps.isWord("declared")) {
            try ps.advance();
            return .declared;
        }
        if (ps.atWord() and std.ascii.isDigit(ps.tok.text[0])) return .{ .lit = try ps.takeNumber(std.math.maxInt(u64)) };
        const r = try ps.takeReg();
        switch (ps.kindOf(r)) {
            .counter => {},
            .flag, .text, .slot, .index, .temp, .bits => return error.WrongKind,
        }
        return .{ .reg = r };
    }

    fn index(ps: *Parser) Error!u16 {
        var ix: program.IndexExpr = .{};
        while (true) {
            if (ix.n >= program.sources_max) return error.NestedTooDeep;
            var src: program.Source = undefined;
            if (ps.isWord("at") or ps.isWord("at_root")) {
                const root = ps.isWord("at_root");
                try ps.advance();
                try ps.expectPunct('(');
                const k: u8 = @intCast(try ps.takeNumber(program.segments_per_pattern));
                try ps.expectPunct(')');
                src = if (root) .{ .at_root = k } else .{ .at = k };
            } else if (ps.atWord() and std.ascii.isDigit(ps.tok.text[0])) {
                src = .{ .lit = @intCast(try ps.takeNumber(std.math.maxInt(u32))) };
            } else {
                const r = try ps.takeReg();
                switch (ps.kindOf(r)) {
                    .index, .temp, .counter => {},
                    .flag, .text, .slot, .bits => return error.WrongKind,
                }
                src = .{ .reg = r };
            }
            ix.sources[ix.n] = src;
            ix.n += 1;
            if (!ps.isWord("or")) break;
            try ps.advance();
        }
        const p = ps.p;
        if (p.n_indexes >= program.ops_max) return error.ProgramTooLarge;
        p.indexes[p.n_indexes] = ix;
        p.n_indexes += 1;
        return p.n_indexes - 1;
    }

    fn runner(ps: *Parser) Error!program.RunnerExpr {
        const w = try ps.takeWord();
        if (std.meta.stringToEnum(tools.Runner, w)) |r| return .{ .lit = r };
        const t = ps.table(w) orelse return error.UnknownName;
        // A table of the string read whole chooses only where one was read.
        if (ps.readsWhole(t) and !ps.in_whole) return error.WrongPlace;
        return .{ .table = t };
    }

    /// Whether a table, or a table it leads to, reads the string read whole.
    fn readsWhole(ps: *const Parser, first: u8) bool {
        const p = ps.p;
        var todo: u64 = @as(u64, 1) << @intCast(first);
        var t: usize = first + 1;
        while (t > 0) {
            t -= 1;
            if (todo & (@as(u64, 1) << @intCast(t)) == 0) continue;
            const tb = p.tables[t];
            if (tb.src) |src| switch (src) {
                .whole => return true,
                .reg, .key => {},
            };
            for (p.arms[tb.arms.from..tb.arms.end()]) |arm| switch (arm.result) {
                .lit => {},
                .table => |next| todo |= @as(u64, 1) << @intCast(next),
            };
        }
        return false;
    }

    // Conditions, written in postfix order into the program's items.

    fn matchWord(w: []const u8) ?program.Match {
        if (std.mem.eql(u8, w, "==")) return .eq;
        return std.meta.stringToEnum(program.Match, w);
    }

    fn atMatch(ps: *const Parser) ?program.Match {
        if (!ps.atWord()) return null;
        const m = matchWord(ps.tok.text) orelse return null;
        // `eq` is written `==` only.
        return switch (m) {
            .eq => if (std.mem.eql(u8, ps.tok.text, "==")) .eq else null,
            .starts, .ends, .versioned, .contains_ci, .starts_ci, .ends_ci, .basename_starts_ci => m,
        };
    }

    fn atom(ps: *Parser, a: program.Atom) Error!void {
        try ps.condItem(.{ .atom = a });
    }

    fn condAtom(ps: *Parser) Error!void {
        if (ps.isPunct('(')) {
            try ps.advance();
            try ps.condOr();
            return ps.expectPunct(')');
        }
        if (ps.isWord("not")) {
            try ps.advance();
            try ps.condUnary();
            return ps.condItem(.not_);
        }
        const w = try ps.takeWord();
        const simple = [_]struct { []const u8, program.Atom }{
            .{ "object", .object },   .{ "array", .array }, .{ "last", .last }, .{ "empty", .empty },
            .{ "wrapped", .wrapped }, .{ "cut", .cut },
        };
        for (simple) |s| {
            if (std.mem.eql(u8, w, s[0])) {
                switch (s[1]) {
                    .object, .array => try ps.needContainer(),
                    .last, .empty, .first => try ps.needEvent(.string),
                    .cut => if (!ps.in_whole) return error.WrongPlace,
                    .wrapped, .key, .at, .reg, .reg_cut, .state, .match, .same, .bit, .under => {},
                }
                return ps.atom(s[1]);
            }
        }
        if (std.mem.eql(u8, w, "at") or std.mem.eql(u8, w, "at_root")) {
            try ps.expectPunct('(');
            const k: u8 = @intCast(try ps.takeNumber(program.segments_per_pattern));
            try ps.expectPunct(')');
            return ps.atom(.{ .at = .{ .root = std.mem.eql(u8, w, "at_root"), .n = k } });
        }
        if (std.mem.eql(u8, w, "under")) return ps.atom(.{ .under = try ps.pattern() });
        if (std.mem.eql(u8, w, "text") or std.mem.eql(u8, w, "key")) {
            const src: program.TextSrc = if (std.mem.eql(u8, w, "text")) .whole else .key;
            if (ps.atMatch()) |how| {
                try ps.advance();
                if (std.mem.eql(u8, w, "text") and !ps.in_whole) return error.WrongPlace;
                return ps.atom(.{ .match = .{ .src = src, .how = how, .strs = try ps.takeStrs() } });
            }
            return switch (src) {
                .key => ps.atom(.key),
                .whole, .reg => error.Syntax,
            };
        }
        // A condition named by `when`.
        for (ps.whens[0..ps.n_whens], 0..) |m, i| {
            if (std.mem.eql(u8, m.name, w)) {
                if (i >= ps.when_limit) return error.Cycle;
                return ps.expandWhen(i);
            }
        }
        // A register, with what is asked of it.
        var name = w;
        var suffix: enum { none, cut, set } = .none;
        if (ps.reg(w) == null) {
            if (std.mem.endsWith(u8, w, ".cut")) {
                name = w[0 .. w.len - 4];
                suffix = .cut;
            } else if (std.mem.endsWith(u8, w, ".set")) {
                name = w[0 .. w.len - 4];
                suffix = .set;
            }
        }
        const r = ps.reg(name) orelse return error.UnknownName;
        const kind = ps.kindOf(r);
        switch (suffix) {
            .cut => {
                if (!kind.holdsText()) return error.WrongKind;
                return ps.atom(.{ .reg_cut = r });
            },
            .set => {
                if (!kind.holdsText()) return error.WrongKind;
                return ps.atom(.{ .reg = r });
            },
            .none => {},
        }
        if (ps.isPunct('[')) {
            switch (kind) {
                .bits => {},
                .counter, .flag, .text, .slot, .index, .temp => return error.WrongKind,
            }
            try ps.advance();
            const at = try ps.index();
            try ps.expectPunct(']');
            return ps.atom(.{ .bit = .{ .reg = r, .at = at } });
        }
        if (ps.atWord()) {
            if (std.meta.stringToEnum(program.SlotState, ps.tok.text)) |state| {
                if (!kind.holdsText()) return error.WrongKind;
                try ps.advance();
                return ps.atom(.{ .state = .{ .reg = r, .state = state } });
            }
        }
        if (ps.atMatch()) |how| {
            if (!kind.holdsText()) return error.WrongKind;
            try ps.advance();
            if (ps.isWord("text")) {
                switch (how) {
                    .eq => {},
                    .starts, .ends, .versioned, .contains_ci, .starts_ci, .ends_ci, .basename_starts_ci => return error.Syntax,
                }
                if (!ps.in_whole) return error.WrongPlace;
                try ps.advance();
                return ps.atom(.{ .same = r });
            }
            return ps.atom(.{ .match = .{ .src = .{ .reg = r }, .how = how, .strs = try ps.takeStrs() } });
        }
        switch (kind) {
            .flag, .text, .slot, .counter, .index => {},
            .temp, .bits => return error.WrongKind,
        }
        return ps.atom(.{ .reg = r });
    }

    fn needContainer(ps: *const Parser) Error!void {
        return ps.needOnly(program.Event.begin.bit() | program.Event.end.bit());
    }

    fn nest(ps: *Parser) Error!void {
        ps.depth += 1;
        if (ps.depth > nest_max * 4) return error.NestedTooDeep;
    }

    fn condUnary(ps: *Parser) Error!void {
        try ps.nest();
        defer ps.depth -= 1;
        try ps.condAtom();
    }

    fn condAnd(ps: *Parser) Error!void {
        try ps.condUnary();
        while (ps.isWord("and")) {
            try ps.advance();
            try ps.condUnary();
            try ps.condItem(.and_);
        }
    }

    fn condOr(ps: *Parser) Error!void {
        try ps.condAnd();
        while (ps.isWord("or")) {
            try ps.advance();
            try ps.condAnd();
            try ps.condItem(.or_);
        }
    }

    fn cond(ps: *Parser) Error!program.Cond {
        const from = ps.p.n_conds;
        try ps.condOr();
        return .{ .from = from, .n = ps.p.n_conds - from };
    }

    fn expandWhen(ps: *Parser, i: usize) Error!void {
        const saved_lx = ps.lx;
        const saved_tok = ps.tok;
        const saved_limit = ps.when_limit;
        ps.lx = ps.whens[i].lx;
        ps.tok = ps.whens[i].tok;
        ps.when_limit = i;
        try ps.nest();
        try ps.condOr();
        ps.depth -= 1;
        ps.lx = saved_lx;
        ps.tok = saved_tok;
        ps.diag.line = ps.tok.line;
        ps.when_limit = saved_limit;
    }

    // Statements.

    fn patch(ps: *Parser, at: u16, to: u16) void {
        switch (ps.p.ops[at]) {
            .jump => ps.p.ops[at] = .{ .jump = to },
            .jump_unless => |j| ps.p.ops[at] = .{ .jump_unless = .{ .cond = j.cond, .to = to } },
            .text_add, .text_set, .take, .other, .mark, .reset, .num_add, .num_set, .flag, .index_count, .temp_set, .bit, .close_all, .capture, .fact_text, .fact_num, .fact_stream, .fact_tokens, .fact_call, .fact_input, .fact_end, .account_text, .account_messages, .account_result, .declare => {},
        }
    }

    fn block(ps: *Parser) Error!void {
        try ps.expectPunct('{');
        try ps.nest();
        defer ps.depth -= 1;
        while (!ps.isPunct('}')) {
            if (ps.atEof()) return error.Syntax;
            try ps.statement();
        }
        try ps.advance();
    }

    fn statement(ps: *Parser) Error!void {
        const w = try ps.takeWord();
        if (std.mem.eql(u8, w, "if")) return ps.ifChain();
        if (std.mem.eql(u8, w, "whole")) {
            try ps.needEvent(.string);
            if (ps.in_whole) return error.NestedTooDeep;
            const scratch = ps.side.scratch;
            _ = try ps.emit(.{ .text_add = .{ .reg = scratch, .src = .piece } });
            const from = ps.p.n_conds;
            try ps.atom(.last);
            const skip = try ps.emit(.{ .jump_unless = .{ .cond = .{ .from = from, .n = 1 }, .to = 0 } });
            ps.in_whole = true;
            defer ps.in_whole = false;
            try ps.block();
            _ = try ps.emit(.{ .reset = try ps.resetList(&.{scratch}) });
            ps.patch(skip, ps.p.n_ops);
            return;
        }
        if (std.mem.eql(u8, w, "fact")) return ps.fact();
        if (std.mem.eql(u8, w, "account")) return ps.account();
        if (std.mem.eql(u8, w, "declare")) {
            if (ps.side.declare_name == null) return error.UnknownName;
            const runs = try ps.runner();
            _ = try ps.emit(.{ .declare = .{ .runs = runs, .kind = try ps.textArg() } });
            return;
        }
        if (std.mem.eql(u8, w, "add")) {
            const r = try ps.takeReg();
            switch (ps.kindOf(r)) {
                .text => _ = try ps.emit(.{ .text_add = .{ .reg = r, .src = try ps.textArg() } }),
                .counter => _ = try ps.emit(.{ .num_add = .{ .reg = r, .src = try ps.num() } }),
                .flag, .slot, .index, .temp, .bits => return error.WrongKind,
            }
            return;
        }
        if (std.mem.eql(u8, w, "set") or std.mem.eql(u8, w, "unset")) {
            const on = std.mem.eql(u8, w, "set");
            const r = try ps.takeReg();
            const kind = ps.kindOf(r);
            if (ps.isPunct('[')) {
                switch (kind) {
                    .bits => {},
                    .counter, .flag, .text, .slot, .index, .temp => return error.WrongKind,
                }
                try ps.advance();
                const at = try ps.index();
                try ps.expectPunct(']');
                _ = try ps.emit(.{ .bit = .{ .reg = r, .on = on, .at = at } });
                return;
            }
            if (!ps.isPunct('=')) {
                switch (kind) {
                    .flag => {},
                    .counter, .text, .slot, .index, .temp, .bits => return error.WrongKind,
                }
                _ = try ps.emit(.{ .flag = .{ .reg = r, .to = if (on) .on else .off } });
                return;
            }
            if (!on) return error.Syntax;
            try ps.advance();
            switch (kind) {
                .flag => {
                    const to: program.FlagSrc = if (ps.isWord("true")) .on else if (ps.isWord("false")) .off else if (ps.isWord("value")) .value else return error.Syntax;
                    switch (to) {
                        .value => try ps.needEvent(.bool),
                        .on, .off => {},
                    }
                    try ps.advance();
                    _ = try ps.emit(.{ .flag = .{ .reg = r, .to = to } });
                },
                .text => {
                    const src = try ps.textArg();
                    switch (src) {
                        .reg => |from| if (from == r) return error.WrongKind,
                        .lit, .whole, .piece, .key => {},
                    }
                    _ = try ps.emit(.{ .text_set = .{ .reg = r, .src = src } });
                },
                .counter => _ = try ps.emit(.{ .num_set = .{ .reg = r, .src = try ps.num() } }),
                .temp => _ = try ps.emit(.{ .temp_set = .{ .reg = r, .at = try ps.index() } }),
                .index => {
                    try ps.expectWord("count");
                    try ps.needEvent(.number);
                    _ = try ps.emit(.{ .index_count = r });
                },
                .slot, .bits => return error.WrongKind,
            }
            return;
        }
        if (std.mem.eql(u8, w, "reset")) {
            var regs: [program.regs_max]Reg = undefined;
            var n: usize = 0;
            while (true) {
                if (n >= regs.len) return error.ProgramTooLarge;
                regs[n] = try ps.takeReg();
                n += 1;
                if (!ps.isPunct(',')) break;
                try ps.advance();
            }
            _ = try ps.emit(.{ .reset = try ps.resetList(regs[0..n]) });
            return;
        }
        if (std.mem.eql(u8, w, "take") or std.mem.eql(u8, w, "other") or std.mem.eql(u8, w, "mark")) {
            const r = try ps.takeReg();
            switch (ps.kindOf(r)) {
                .slot => {},
                .counter, .flag, .text, .index, .temp, .bits => return error.WrongKind,
            }
            try ps.needOnly(program.value_events);
            // Inside `whole` only the string's last piece would be written: never a slot.
            if (ps.in_whole) return error.WrongPlace;
            if (std.mem.eql(u8, w, "take")) {
                if (ps.n_takes >= ps.takes.len) return error.ProgramTooLarge;
                ps.takes[ps.n_takes] = .{ .reg = r, .rule = ps.p.n_rules, .always = ps.branch_depth == 0 };
                ps.n_takes += 1;
            }
            _ = try ps.emit(if (std.mem.eql(u8, w, "take")) .{ .take = r } else if (std.mem.eql(u8, w, "other")) .{ .other = r } else .{ .mark = r });
            return;
        }
        if (std.mem.eql(u8, w, "capture")) {
            try ps.needEvent(.begin);
            _ = try ps.emit(.capture);
            return;
        }
        if (std.mem.eql(u8, w, "do")) {
            const name = try ps.takeWord();
            for (ps.procs[0..ps.n_procs], 0..) |m, i| {
                if (std.mem.eql(u8, m.name, name)) {
                    if (i >= ps.proc_limit) return error.Cycle;
                    ps.procs[i].used = true;
                    return ps.expandProc(i);
                }
            }
            return error.UnknownName;
        }
        return error.Syntax;
    }

    fn expandProc(ps: *Parser, i: usize) Error!void {
        const saved_lx = ps.lx;
        const saved_tok = ps.tok;
        const saved_limit = ps.proc_limit;
        ps.lx = ps.procs[i].lx;
        ps.tok = ps.procs[i].tok;
        ps.proc_limit = i;
        try ps.block();
        ps.lx = saved_lx;
        ps.tok = saved_tok;
        ps.diag.line = ps.tok.line;
        ps.proc_limit = saved_limit;
    }

    fn ifChain(ps: *Parser) Error!void {
        ps.branch_depth += 1;
        defer ps.branch_depth -= 1;
        var ends: [nest_max * 4]u16 = undefined;
        var n_ends: usize = 0;
        while (true) {
            const c = try ps.cond();
            const skip = try ps.emit(.{ .jump_unless = .{ .cond = c, .to = 0 } });
            try ps.block();
            if (!ps.isWord("else")) {
                ps.patch(skip, ps.p.n_ops);
                break;
            }
            try ps.advance();
            if (n_ends >= ends.len) return error.NestedTooDeep;
            ends[n_ends] = try ps.emit(.{ .jump = 0 });
            n_ends += 1;
            ps.patch(skip, ps.p.n_ops);
            if (ps.isWord("if")) {
                try ps.advance();
                continue;
            }
            try ps.block();
            break;
        }
        for (ends[0..n_ends]) |e| ps.patch(e, ps.p.n_ops);
    }

    fn fact(ps: *Parser) Error!void {
        const w = try ps.takeWord();
        if (std.meta.stringToEnum(program.TextFact, w)) |kind| {
            _ = try ps.emit(.{ .fact_text = .{ .kind = kind, .src = try ps.textArg() } });
            return;
        }
        if (std.meta.stringToEnum(program.NumFact, w)) |kind| {
            _ = try ps.emit(.{ .fact_num = .{ .kind = kind, .src = try ps.num() } });
            return;
        }
        if (std.mem.eql(u8, w, "stream")) {
            try ps.expectWord("value");
            try ps.needEvent(.bool);
            _ = try ps.emit(.fact_stream);
            return;
        }
        if (std.mem.eql(u8, w, "tokens")) {
            const kind = std.meta.stringToEnum(facts.Tokens, try ps.takeWord()) orelse return error.UnknownName;
            _ = try ps.emit(.{ .fact_tokens = .{ .kind = kind, .src = try ps.num() } });
            return;
        }
        if (std.mem.eql(u8, w, "tool_call")) {
            var call: program.Call = .{};
            try ps.expectWord("index");
            try ps.expectPunct('=');
            call.index = try ps.index();
            try ps.expectWord("kind");
            try ps.expectPunct('=');
            call.kind = try ps.textArg();
            try ps.expectWord("id");
            try ps.expectPunct('=');
            call.id = try ps.textArg();
            try ps.expectWord("name");
            try ps.expectPunct('=');
            call.name = try ps.textArg();
            try ps.expectWord("runs");
            try ps.expectPunct('=');
            call.runs = try ps.runner();
            try ps.expectWord("cut");
            try ps.expectPunct('=');
            call.cut = try ps.cond();
            const p = ps.p;
            if (p.n_calls >= program.calls_max) return error.ProgramTooLarge;
            p.calls[p.n_calls] = call;
            p.n_calls += 1;
            _ = try ps.emit(.{ .fact_call = p.n_calls - 1 });
            return;
        }
        if (std.mem.eql(u8, w, "tool_input")) {
            const at = try ps.index();
            const raw = ps.isWord("raw");
            if (raw) {
                switch (ps.place) {
                    .raw => {},
                    .value, .doc_end, .body_end, .table => return error.WrongPlace,
                }
            } else {
                if (!ps.isWord("piece")) return error.Syntax;
                try ps.needEvent(.string);
            }
            try ps.advance();
            _ = try ps.emit(.{ .fact_input = .{ .at = at, .raw = raw } });
            return;
        }
        if (std.mem.eql(u8, w, "tool_call_end")) {
            if (ps.isWord("each")) {
                try ps.advance();
                const r = try ps.takeReg();
                switch (ps.kindOf(r)) {
                    .bits => {},
                    .counter, .flag, .text, .slot, .index, .temp => return error.WrongKind,
                }
                _ = try ps.emit(.{ .close_all = r });
                return;
            }
            _ = try ps.emit(.{ .fact_end = try ps.index() });
            return;
        }
        return error.UnknownName;
    }

    fn account(ps: *Parser) Error!void {
        const w = try ps.takeWord();
        if (std.meta.stringToEnum(program.TextAccount, w)) |kind| {
            _ = try ps.emit(.{ .account_text = .{ .kind = kind, .src = try ps.textArg() } });
            return;
        }
        if (std.mem.eql(u8, w, "messages")) {
            _ = try ps.emit(.{ .account_messages = try ps.num() });
            return;
        }
        if (std.mem.eql(u8, w, "tool_result")) {
            try ps.expectWord("id");
            try ps.expectPunct('=');
            const id = try ps.textArg();
            try ps.expectWord("bytes");
            try ps.expectPunct('=');
            const bytes = try ps.num();
            try ps.expectWord("cut");
            try ps.expectPunct('=');
            const c = try ps.cond();
            _ = try ps.emit(.{ .account_result = .{ .id = id, .bytes = bytes, .cut = c } });
            return;
        }
        return error.UnknownName;
    }

    // Declarations of a side.

    fn declareReg(ps: *Parser, kind: program.RegKind, life: program.Lifetime, name: []const u8, cap: u16) Error!Reg {
        const p = ps.p;
        if (ps.reg(name) != null or ps.table(name) != null) return error.Duplicate;
        if (p.n_regs >= program.regs_max) return error.ProgramTooLarge;
        var decl: program.RegDecl = .{ .kind = kind, .life = life, .name = try ps.addStr(name, false) };
        if (kind.holdsText()) {
            if (@as(usize, ps.side.pool) + cap > program.pool_max) return error.PoolFull;
            decl.cap = cap;
            decl.off = ps.side.pool;
            ps.side.pool += cap;
        }
        p.regs[p.n_regs] = decl;
        p.n_regs += 1;
        return @intCast(p.n_regs - 1);
    }

    fn classify(ps: *Parser) Error!void {
        const p = ps.p;
        const name = try ps.takeWord();
        if (ps.table(name) != null or ps.reg(name) != null) return error.Duplicate;
        if (p.n_tables >= program.tables_max) return error.ProgramTooLarge;
        var t: program.Table = .{ .name = try ps.addStr(name, false), .arms = .{ .from = p.n_arms } };
        if (ps.isWord("of")) {
            try ps.advance();
            if (ps.isWord("key")) {
                try ps.advance();
                t.src = .key;
            } else if (ps.isWord("text")) {
                try ps.advance();
                t.src = .whole;
            } else {
                const r = try ps.takeReg();
                switch (ps.kindOf(r)) {
                    .slot => {},
                    // A request's table reads a slot, never a text whose pieces are joined: a
                    // reply's may read one while its decoder does, until the reply's maps move
                    // to slots too.
                    .text => switch (ps.which) {
                        .request => return error.FailOpen,
                        .reply => {},
                    },
                    .counter, .flag, .index, .temp, .bits => return error.WrongKind,
                }
                t.src = .{ .reg = r };
            }
        }
        try ps.expectPunct('{');
        const saved_place = ps.place;
        ps.place = .table;
        defer ps.place = saved_place;
        var has_else = false;
        while (!ps.isPunct('}')) {
            if (ps.atEof() or has_else) return error.Syntax;
            var arm: program.Arm = .{};
            if (ps.isWord("else")) {
                try ps.advance();
                has_else = true;
            } else {
                if (ps.isWord("absent") or ps.isWord("one")) {
                    if (t.src == null) return error.Syntax;
                    arm.when = if (ps.isWord("absent")) .absent else .one;
                    try ps.advance();
                }
                if (ps.atMatch()) |how| {
                    if (t.src == null) return error.Syntax;
                    try ps.advance();
                    arm.how = how;
                    arm.strs = try ps.takeStrs();
                }
                if (ps.isWord("if")) {
                    try ps.advance();
                    arm.guard = try ps.cond();
                }
                const says_something = arm.how != null or arm.guard != null or switch (arm.when) {
                    .absent, .one => true,
                    .any => false,
                };
                if (!says_something) return error.Syntax;
            }
            try ps.expectWord("->");
            arm.result = try ps.runner();
            if (has_else) {
                switch (arm.result) {
                    .lit => |r| switch (r) {
                        .unknown => {},
                        .program, .provider => return error.FailOpenDefault,
                    },
                    .table => return error.FailOpenDefault,
                }
            }
            if (p.n_arms >= program.arms_max) return error.ProgramTooLarge;
            p.arms[p.n_arms] = arm;
            p.n_arms += 1;
            t.arms.n += 1;
        }
        try ps.advance();
        if (!has_else) return error.MissingFailClosed;
        p.tables[p.n_tables] = t;
        p.n_tables += 1;
    }

    /// Takes a procedure's or a condition's text for later, and checks its braces close.
    fn macro(ps: *Parser, list: []Macro, n: *usize, is_block: bool) Error!void {
        const name = try ps.takeWord();
        for (list[0..n.*]) |m| {
            if (std.mem.eql(u8, m.name, name)) return error.Duplicate;
        }
        if (n.* >= list.len) return error.ProgramTooLarge;
        if (!is_block) try ps.expectPunct('=');
        list[n.*] = .{ .name = name, .lx = ps.lx, .tok = ps.tok };
        n.* += 1;
        if (is_block) {
            // Skip to the matching brace: the body is read where it is used.
            try ps.expectPunct('{');
            var depth: usize = 1;
            while (depth > 0) {
                if (ps.atEof()) return error.Syntax;
                if (ps.isPunct('{')) depth += 1;
                if (ps.isPunct('}')) depth -= 1;
                try ps.advance();
            }
        } else {
            // Read once here so a broken condition is refused where it is written; what it
            // wrote is dropped, and written again where it is used.
            const p = ps.p;
            const saved = .{ p.n_conds, p.n_strs, p.n_str_bytes, p.n_patterns, p.n_segments, p.n_indexes, p.n_keys };
            const saved_limit = ps.when_limit;
            ps.when_limit = n.* - 1;
            const saved_place = ps.place;
            ps.place = .value;
            ps.lenient = true;
            ps.in_whole = true;
            try ps.condOr();
            ps.in_whole = false;
            ps.lenient = false;
            ps.place = saved_place;
            ps.when_limit = saved_limit;
            p.n_conds, p.n_strs, p.n_str_bytes, p.n_patterns, p.n_segments, p.n_indexes, p.n_keys = saved;
        }
    }

    fn rule(ps: *Parser) Error!void {
        const p = ps.p;
        if (ps.isWord("raw") or ps.isWord("document") or ps.isWord("body")) {
            const which: Place = if (ps.isWord("raw")) .raw else if (ps.isWord("document")) .doc_end else .body_end;
            try ps.advance();
            switch (which) {
                .doc_end, .body_end => try ps.expectWord("end"),
                .raw, .value, .table => {},
            }
            const slot = switch (which) {
                .raw => &ps.side.raw,
                .doc_end => &ps.side.doc_end,
                .body_end => &ps.side.body_end,
                .value, .table => return error.Syntax,
            };
            if (slot.n != 0) return error.Duplicate;
            ps.place = which;
            ps.events = 0;
            const from = p.n_ops;
            try ps.block();
            slot.* = .{ .from = from, .n = p.n_ops - from };
            ps.place = .value;
            return;
        }
        var r: program.Rule = .{};
        while (ps.atWord()) {
            const ev = std.meta.stringToEnum(program.Event, ps.tok.text) orelse break;
            r.events |= ev.bit();
            try ps.advance();
        }
        if (r.events == 0) return error.Syntax;
        ps.events = r.events;
        ps.place = .value;
        r.pats.from = p.n_patterns;
        _ = try ps.pattern();
        while (ps.isPunct(',')) {
            try ps.advance();
            _ = try ps.pattern();
        }
        r.pats.n = p.n_patterns - r.pats.from;
        if (ps.isWord("if")) {
            try ps.advance();
            r.guard = try ps.cond();
        }
        ps.branch_depth = 0;
        const from = p.n_ops;
        try ps.block();
        r.body = .{ .from = from, .n = p.n_ops - from };
        if (p.n_rules >= program.rules_max) return error.ProgramTooLarge;
        p.rules[p.n_rules] = r;
        p.n_rules += 1;
    }

    /// The full paths a pattern may match: itself, or, relative to an envelope, the envelope's
    /// key before it.
    fn shapes(ps: *const Parser, pat: program.Pattern, env: program.Key, out: *[2]Shape) []const Shape {
        const segs = ps.p.segments[pat.segs.from..pat.segs.end()];
        out[0] = .{ .head = null, .segs = segs };
        if (pat.root or env == 0) return out[0..1];
        const envelope = @as(u128, 1) << @intCast(env);
        out[0].exclude_first = envelope;
        out[1] = .{ .head = envelope, .segs = segs };
        if (out[0].at(0) == 0) return out[1..2];
        return out[0..2];
    }

    const Shape = struct {
        head: ?u128,
        segs: []const u128,
        exclude_first: u128 = 0,

        fn len(s: Shape) usize {
            return s.segs.len + @intFromBool(s.head != null);
        }

        fn at(s: Shape, i: usize) u128 {
            if (s.head) |h| return if (i == 0) h else s.segs[i - 1];
            return if (i == 0) s.segs[i] & ~s.exclude_first else s.segs[i];
        }
    };

    /// Whether some path matches both patterns.
    fn overlap(ps: *const Parser, a: program.Pattern, b: program.Pattern, env: program.Key) bool {
        var xa: [2]Shape = undefined;
        var xb: [2]Shape = undefined;
        for (ps.shapes(a, env, &xa)) |sa| {
            for (ps.shapes(b, env, &xb)) |sb| {
                if (sa.len() != sb.len()) continue;
                var all = true;
                for (0..sa.len()) |i| {
                    if (sa.at(i) & sb.at(i) == 0) all = false;
                }
                if (all) return true;
            }
        }
        return false;
    }

    /// Every full path matched by `sub` is matched by `sup`.
    fn pathCovers(ps: *const Parser, sup: program.Pattern, sub: program.Pattern, env: program.Key) bool {
        var supers: [2]Shape = undefined;
        var subs: [2]Shape = undefined;
        const candidates = ps.shapes(sup, env, &supers);
        for (ps.shapes(sub, env, &subs)) |b| {
            const covered = for (candidates) |a| {
                if (a.len() != b.len()) continue;
                for (0..b.len()) |i| {
                    if (b.at(i) & ~a.at(i) != 0) break;
                } else break true;
            } else false;
            if (!covered) return false;
        }
        return true;
    }

    fn ruleTakes(ps: *const Parser, ri: usize, slot: Reg) bool {
        for (ps.takes[0..ps.n_takes]) |t| {
            if (t.rule == ri and t.reg == slot and t.always) return true;
        }
        return false;
    }

    /// Every path a slot is taken at has it written on every value event: for each such event,
    /// the rules tried in order reach one that always takes it and has no guard before any rule
    /// that could take the event without writing the slot. So a value that is no string makes it
    /// unclear, every piece of a string is written, and the slot is never left absent.
    fn takesCovered(ps: *const Parser) Error!void {
        const p = ps.p;
        const side = ps.side;
        const rules = side.rules;
        for (ps.takes[0..ps.n_takes]) |t| {
            const taker = p.rules[t.rule];
            for (p.patterns[taker.pats.from..taker.pats.end()]) |pat| {
                for (0..6) |e| {
                    const bit = @as(u8, 1) << @intCast(e);
                    if (take_events & bit == 0) continue;
                    const covered = for (rules.from..rules.end()) |ri| {
                        const r = p.rules[ri];
                        if (r.events & bit == 0) continue;
                        const patterns = p.patterns[r.pats.from..r.pats.end()];
                        const meets = for (patterns) |other| {
                            if (ps.overlap(pat, other, side.envelope)) break true;
                        } else false;
                        if (!meets) continue;
                        if (!ps.ruleTakes(ri, t.reg)) break false;
                        if (r.guard != null) continue;
                        for (patterns) |other| {
                            if (ps.pathCovers(other, pat, side.envelope)) break;
                        } else continue;
                        break true;
                    } else false;
                    if (!covered) return error.UncoveredSlot;
                }
            }
        }
    }

    fn sideBody(ps: *Parser, which: facts.Side) Error!void {
        const p = ps.p;
        const side = switch (which) {
            .request => &p.request,
            .reply => &p.reply,
        };
        if (side.present) return error.Duplicate;
        side.* = .{ .present = true, .regs = .{ .from = p.n_regs } };
        ps.side = side;
        ps.which = which;
        ps.n_takes = 0;
        ps.side_regs_from = p.n_regs;
        ps.side_tables_from = p.n_tables;
        ps.n_procs = 0;
        ps.n_whens = 0;
        try ps.expectPunct('{');
        var scratch_declared = false;
        var rules_started = false;
        while (!ps.isPunct('}')) {
            if (ps.atEof()) return error.Syntax;
            const w = try ps.takeWord();
            const is_decl = !std.mem.eql(u8, w, "on");
            if (is_decl and rules_started) return error.Syntax;
            if (std.mem.eql(u8, w, "envelope")) {
                side.envelope = try ps.key(try ps.takeWord());
            } else if (std.mem.eql(u8, w, "scratch")) {
                if (scratch_declared) return error.Duplicate;
                side.scratch = try ps.declareReg(.text, .doc, "(scratch)", @intCast(try ps.takeNumber(program.pool_max)));
                scratch_declared = true;
            } else if (std.mem.eql(u8, w, "twice")) {
                while (true) {
                    const k = try ps.key(try ps.takeWord());
                    side.twice |= @as(u128, 1) << @intCast(k);
                    if (!ps.isPunct(',')) break;
                    try ps.advance();
                }
            } else if (std.mem.eql(u8, w, "doc") or std.mem.eql(u8, w, "body")) {
                const life: program.Lifetime = if (std.mem.eql(u8, w, "doc")) .doc else .body;
                const kind = std.meta.stringToEnum(program.RegKind, try ps.takeWord()) orelse return error.Syntax;
                switch (kind) {
                    .temp => return error.Syntax,
                    .counter, .flag, .text, .slot, .index, .bits => {},
                }
                const name = try ps.takeWord();
                const cap: u16 = if (kind.holdsText()) @intCast(try ps.takeNumber(program.pool_max)) else 0;
                _ = try ps.declareReg(kind, life, name, cap);
            } else if (std.mem.eql(u8, w, "u32")) {
                _ = try ps.declareReg(.temp, .doc, try ps.takeWord(), 0);
            } else if (std.mem.eql(u8, w, "declared")) {
                if (side.declare_name != null) return error.Duplicate;
                try ps.expectWord("name");
                const name = try ps.takeReg();
                switch (ps.kindOf(name)) {
                    .text => {},
                    .counter, .flag, .slot, .index, .temp, .bits => return error.WrongKind,
                }
                side.declare_name = name;
                try ps.expectWord("reset");
                var regs: [program.regs_max]Reg = undefined;
                var n: usize = 0;
                while (true) {
                    if (n >= regs.len) return error.ProgramTooLarge;
                    regs[n] = try ps.takeReg();
                    n += 1;
                    if (!ps.isPunct(',')) break;
                    try ps.advance();
                }
                side.declare_reset = try ps.resetList(regs[0..n]);
            } else if (std.mem.eql(u8, w, "classify")) {
                try ps.classify();
            } else if (std.mem.eql(u8, w, "proc")) {
                try ps.macro(&ps.procs, &ps.n_procs, true);
            } else if (std.mem.eql(u8, w, "when")) {
                try ps.macro(&ps.whens, &ps.n_whens, false);
            } else if (std.mem.eql(u8, w, "on")) {
                if (!rules_started) {
                    rules_started = true;
                    if (!scratch_declared) {
                        side.scratch = try ps.declareReg(.text, .doc, "(scratch)", 0);
                        scratch_declared = true;
                    }
                    side.rules.from = p.n_rules;
                }
                try ps.rule();
            } else return error.Syntax;
        }
        try ps.advance();
        for (ps.procs[0..ps.n_procs]) |m| {
            if (!m.used) return error.Unused;
        }
        if (!scratch_declared) side.scratch = try ps.declareReg(.text, .doc, "(scratch)", 0);
        if (!rules_started) side.rules.from = p.n_rules;
        side.rules.n = p.n_rules - side.rules.from;
        side.regs.n = p.n_regs - side.regs.from;
        side.tables = .{ .from = ps.side_tables_from, .n = p.n_tables - ps.side_tables_from };
        if (side.rules.n == 0 and side.raw.n == 0 and side.doc_end.n == 0 and side.body_end.n == 0) return error.NothingRead;
        try ps.takesCovered();
    }

    fn file(ps: *Parser) Error!void {
        const p = ps.p;
        try ps.advance();
        try ps.expectWord("reading");
        p.name = try ps.addStr(try ps.takeWord(), false);
        try ps.expectWord("route");
        try ps.expectWord("ends");
        p.route_ends = try ps.takeStrs();
        if (ps.isWord("model")) {
            try ps.advance();
            try ps.expectWord("between");
            p.model_from = try ps.takeStr();
            try ps.expectWord("and");
            p.model_to = try ps.takeStr();
        }
        try ps.expectWord("framing");
        var any = false;
        while (ps.atWord()) {
            if (ps.isWord("json")) {
                p.framings.json = true;
            } else if (ps.isWord("events")) {
                p.framings.events = true;
            } else if (ps.isWord("messages")) {
                p.framings.messages = true;
            } else if (ps.isWord("git_pktline")) {
                p.framings.git_pktline = true;
            } else if (ps.isWord("form_urlencoded")) {
                p.framings.form_urlencoded = true;
            } else if (ps.isWord("jwt_claim")) {
                p.framings.jwt_claim = true;
            } else break;
            any = true;
            try ps.advance();
            if (ps.isPunct(',')) try ps.advance();
        }
        if (!any) return error.Syntax;
        if (ps.atEof()) return error.NothingRead;
        while (!ps.atEof()) {
            const w = try ps.takeWord();
            if (std.mem.eql(u8, w, "request")) {
                try ps.sideBody(.request);
            } else if (std.mem.eql(u8, w, "reply")) {
                try ps.sideBody(.reply);
            } else return error.Syntax;
        }
    }
};

/// Compiles `text` into `out`, in place, and checks the program. On an error `out` holds no
/// program to follow, and `diag` says where the compiler stopped.
pub fn compile(text: []const u8, out: *Program, diag: *Diag) Error!void {
    out.* = .{};
    diag.* = .{};
    var ps: Parser = .{ .lx = .{ .src = text }, .p = out, .diag = diag };
    try ps.file();
    try program.verify(out);
}

const testing = std.testing;

test "a small map compiles, and what it says is in the program" {
    const text =
        \\reading demo
        \\route ends "/v1/demo"
        \\framing json
        \\request {
        \\  scratch 16
        \\  twice model
        \\  doc counter n
        \\  on string model { whole { fact model_asked text } }
        \\  on begin items if array { add n 1 }
        \\  on document end { account messages n }
        \\}
    ;
    const p = try testing.allocator.create(Program);
    defer testing.allocator.destroy(p);
    var diag: Diag = .{};
    try compile(text, p, &diag);
    try testing.expectEqualStrings("demo", p.formatName());
    try testing.expect(p.routes("/x/v1/demo"));
    try testing.expect(!p.routes("/v1/demo/x"));
    try testing.expectEqual(@as(u16, 2), p.request.rules.n);
    try testing.expect(!p.reply.present);
}
