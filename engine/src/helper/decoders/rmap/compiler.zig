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

/// Where a refused map is wrong, and what is wrong there. `why.zig` says it in words.
pub const Diag = struct {
    /// The line of what is refused, counted from 1.
    line: u32 = 0,
    /// What stands on that line and is refused, a word, a sign, a name. Empty when `found` is no such thing.
    /// It lasts as long as the map's text and the program compiled from it do.
    name: []const u8 = "",
    found: Found = .word,
    /// What would have been right there, or what is short: words of the compiler's own. Empty
    /// when the error says it all.
    want: []const u8 = "",
};

/// What kind of thing a refused map holds where it is wrong.
pub const Found = enum { word, string, end, byte };

const nest_max = 8;
const macros_max = 32;
/// The longest path of keys a rule may write.
const pattern_max = 256;
/// The tokens one compile reads, procedures and named conditions read again included: what
/// bounds a compile's time, whatever the text.
pub const tokens_max = 64 * 1024;
/// The bytes of text one compile reads, procedures and named conditions read again included:
/// blank text and comments cost no token, and are bounded here.
pub const bytes_max = 512 * 1024;
/// The value events a slot must be written on at a path it takes: a string's piece, and every
/// value that is no string.
const take_events: u8 = program.Event.string.bit() | program.Event.begin.bit() | program.Event.number.bit() |
    program.Event.bool.bit() | program.Event.null.bit();

const TokKind = enum {
    word,
    str,
    punct,
    eof,

    const is = program.Same(TokKind).is;
};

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

    /// Reads the next token. On an error `bad` says what is wrong with the text at `at`.
    fn next(l: *Lexer, bytes: *usize, bad: *[]const u8) Error!Tok {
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
                const b = (try l.peek(limit, 0)) orelse '\n';
                if (b == '"') break;
                if (b == '\n' or b == '\r') {
                    bad.* = "it has no closing quote on its line";
                    return error.BadString;
                }
                if (b < 0x20 or b == 0x7f) {
                    bad.* = "it holds a tab or another control character";
                    return error.BadString;
                }
                if (b == '\\') {
                    switch ((try l.peek(limit, 1)) orelse ' ') {
                        '"', '\\' => l.at += 2,
                        else => {
                            bad.* = "a backslash in it stands only before a quote or another backslash";
                            return error.BadString;
                        },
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
    /// Where it is declared.
    at: Tok = .{},
    used: bool = false,
    lx: Lexer = .{ .src = "" },
    tok: Tok = .{},
};

const Parser = struct {
    lx: Lexer,
    tok: Tok = .{},
    /// The token before `tok`: what an error names once it was read.
    last: Tok = .{},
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
    take_any: [program.rules_max]u64 = undefined,
    take_always: [program.rules_max]u64 = undefined,
    which: facts.Side = .request,
    /// The lines of the program's rules, tables and blocks, for what only the check of the whole
    /// program finds.
    rule_lines: [program.rules_max]u32 = undefined,
    table_lines: [program.tables_max]u32 = undefined,
    raw_line: u32 = 0,
    doc_end_line: u32 = 0,
    body_end_line: u32 = 0,
    /// The blocks of the side being read that it has so far, an empty one too.
    blocks: std.EnumSet(Block) = .empty,

    const Block = enum { raw, doc_end, body_end };
    const Place = enum { value, raw, doc_end, body_end, table };

    /// Refuses the map for what stands at `tok`.
    fn fail(ps: *const Parser, tok: Tok, err: Error, want: []const u8) Error {
        ps.diag.* = .{
            .line = tok.line,
            .name = switch (tok.kind) {
                .word, .punct => tok.text,
                .str, .eof => "",
            },
            .found = switch (tok.kind) {
                .word, .punct => .word,
                .str => .string,
                .eof => .end,
            },
            .want = want,
        };
        return err;
    }

    /// Refuses the map for the token to be read. A list left open by a comma is wrong on the
    /// line of its comma, wherever the next token stands.
    fn failHere(ps: *const Parser, err: Error, want: []const u8) Error {
        const refused = ps.fail(ps.tok, err, want);
        if (ps.last.kind.is(.punct) and ps.last.text[0] == ',') ps.diag.line = ps.last.line;
        return refused;
    }

    /// Refuses the map for the token just read.
    fn failLast(ps: *const Parser, err: Error, want: []const u8) Error {
        return ps.fail(ps.last, err, want);
    }

    /// Refuses the map, at the token to be read, for holding more of something than a map may.
    fn tooMany(ps: *const Parser, comptime what: []const u8, comptime max: usize) Error {
        return ps.failHere(error.ProgramTooLarge, std.fmt.comptimePrint("{d} {s}", .{ max, what }));
    }

    fn advance(ps: *Parser) Error!void {
        ps.tokens += 1;
        if (ps.tokens > tokens_max) return ps.failHere(error.TooMuchWork, "");
        const before = ps.tok;
        var bad: []const u8 = "";
        ps.tok = ps.lx.next(&ps.bytes, &bad) catch |err| {
            const at = @min(ps.lx.at, ps.lx.src.len);
            ps.diag.* = .{
                .line = ps.lx.line,
                .name = ps.lx.src[at..@min(at + 1, ps.lx.src.len)],
                .found = .byte,
                .want = bad,
            };
            return err;
        };
        ps.last = before;
    }

    fn isWord(ps: *const Parser, w: []const u8) bool {
        return ps.tok.kind.is(.word) and std.mem.eql(u8, ps.tok.text, w);
    }

    fn isPunct(ps: *const Parser, c: u8) bool {
        return ps.tok.kind.is(.punct) and ps.tok.text[0] == c;
    }

    fn atWord(ps: *const Parser) bool {
        return ps.tok.kind.is(.word);
    }

    fn atStr(ps: *const Parser) bool {
        return ps.tok.kind.is(.str);
    }

    fn atEof(ps: *const Parser) bool {
        return ps.tok.kind.is(.eof);
    }

    fn expectWord(ps: *Parser, comptime w: []const u8) Error!void {
        if (!ps.isWord(w)) return ps.failHere(error.Syntax, "\"" ++ w ++ "\"");
        try ps.advance();
    }

    fn expectPunct(ps: *Parser, comptime c: u8) Error!void {
        if (!ps.isPunct(c)) return ps.failHere(error.Syntax, "\"" ++ [_]u8{c} ++ "\"");
        try ps.advance();
    }

    fn expectKey(ps: *Parser, comptime name: []const u8) Error!void {
        try ps.expectWord(name);
        try ps.expectPunct('=');
    }

    /// Takes a word, `want` being what it stands for.
    fn takeWord(ps: *Parser, want: []const u8) Error![]const u8 {
        if (!ps.atWord()) return ps.failHere(error.Syntax, want);
        const w = ps.tok.text;
        try ps.advance();
        return w;
    }

    fn takeNumber(ps: *Parser, comptime max: u64) Error!u64 {
        const want = std.fmt.comptimePrint("a whole number up to {d}", .{max});
        const w = try ps.takeWord(want);
        const n = std.fmt.parseInt(u64, w, 10) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return ps.failLast(error.Syntax, want),
        };
        if (n > max) return ps.failLast(error.Syntax, want);
        return n;
    }

    // The program's tables.

    fn addStr(ps: *Parser, raw_text: []const u8, escaped: bool) Error!program.Str {
        const p = ps.p;
        if (p.n_strs >= program.strings_max) return ps.tooMany("names and strings", program.strings_max);
        const off = p.n_str_bytes;
        var i: usize = 0;
        while (i < raw_text.len) : (i += 1) {
            var b = raw_text[i];
            if (escaped and b == '\\') {
                i += 1;
                b = raw_text[i];
            }
            if (p.n_str_bytes >= program.string_bytes_max) return ps.tooMany("bytes of names and strings", program.string_bytes_max);
            p.str_bytes[p.n_str_bytes] = b;
            p.n_str_bytes += 1;
        }
        p.strs[p.n_strs] = .{ .off = off, .len = p.n_str_bytes - off };
        p.n_strs += 1;
        return p.n_strs - 1;
    }

    fn takeStr(ps: *Parser) Error!program.Str {
        if (!ps.atStr()) return ps.failHere(error.Syntax, "a string in double quotes");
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

    /// Strings a text is matched against.
    fn takeMatched(ps: *Parser) Error!program.Range {
        const at = ps.tok;
        const strs = try ps.takeStrs();
        for (ps.p.strs[strs.from..strs.end()]) |str| {
            if (str.len > program.match_lit_max) return ps.fail(at, error.MatchTooLong, std.fmt.comptimePrint("a string compared holds {d} bytes at most", .{program.match_lit_max}));
        }
        return strs;
    }

    const long_src = std.fmt.comptimePrint("only a text of {d} bytes at most is compared with strings", .{program.match_src_max});

    fn key(ps: *Parser, text: []const u8) Error!program.Key {
        const p = ps.p;
        // A key longer than the walker keeps is never told by its name: no map may name one.
        if (text.len == 0) return ps.failLast(error.Syntax, "the name of a key");
        if (text.len > program.key_text_max) return ps.failLast(error.Syntax, std.fmt.comptimePrint("the name of a key, {d} bytes at most", .{program.key_text_max}));
        for (1..p.n_keys) |k| {
            if (std.mem.eql(u8, p.keyText(@intCast(k)), text)) return @intCast(k);
        }
        if (p.n_keys > program.keys_max) return ps.failLast(error.TooManyKeys, "");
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
        const w = try ps.takeWord("the name of a register");
        return ps.reg(w) orelse ps.failLast(error.UnknownName, "register");
    }

    fn kindOf(ps: *const Parser, r: Reg) program.RegKind {
        return ps.p.regs[r].kind;
    }

    /// Holds the register just read, `r`, to a kind.
    fn expectKind(ps: *const Parser, r: Reg, want: program.RegKind) Error!void {
        if (!ps.kindOf(r).is(want)) return ps.failLast(error.WrongKind, switch (want) {
            inline else => |kind| comptime kindText(kind),
        });
    }

    /// A kind of register with its article, as a map declares it.
    fn kindText(comptime kind: program.RegKind) []const u8 {
        return switch (kind) {
            .index => "an \"index\"",
            .temp => "a \"u32\"",
            .counter, .flag, .text, .slot, .bits => "a \"" ++ @tagName(kind) ++ "\"",
        };
    }

    const holds_text = "a \"text\" or a \"slot\"";

    /// Holds the register just read, `r`, to a kind that holds text.
    fn expectText(ps: *const Parser, r: Reg) Error!void {
        if (!ps.kindOf(r).holdsText()) return ps.failLast(error.WrongKind, holds_text);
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
        if (p.n_ops >= program.ops_max) return ps.tooMany("operations", program.ops_max);
        p.ops[p.n_ops] = op;
        p.n_ops += 1;
        return p.n_ops - 1;
    }

    fn emitOp(ps: *Parser, op: program.Op) Error!void {
        _ = try ps.emit(op);
    }

    fn condItem(ps: *Parser, item: program.CondItem) Error!void {
        const p = ps.p;
        if (p.n_conds >= program.cond_items_max) return ps.tooMany("conditions", program.cond_items_max);
        p.conds[p.n_conds] = item;
        p.n_conds += 1;
    }

    fn takeRegList(ps: *Parser) Error!program.Range {
        const p = ps.p;
        const from = p.n_resets;
        while (true) {
            if (p.n_resets - from >= program.regs_max or p.n_resets >= program.resets_max) return ps.tooMany("registers to reset", program.resets_max);
            p.resets[p.n_resets] = try ps.takeReg();
            p.n_resets += 1;
            if (!ps.isPunct(',')) break;
            try ps.advance();
        }
        return .{ .from = from, .n = p.n_resets - from };
    }

    // Patterns.

    const pattern_want = "a path of keys, such as model, tools.*.type or (input|messages).*";

    /// The text of a pattern: the tokens that follow each other with no space between, up to a
    /// `)` that closes no `(` of its own, which ends the condition the pattern is in.
    fn patternText(ps: *Parser, buf: []u8) Error![]const u8 {
        var n: usize = 0;
        var first = true;
        var open: usize = 0;
        while (true) {
            const ok = switch (ps.tok.kind) {
                .word => true,
                .punct => ps.tok.text[0] == '(' or ps.tok.text[0] == ')',
                .str, .eof => false,
            };
            if (!ok or (!first and ps.tok.space_before)) break;
            if (ps.isPunct('(')) open += 1;
            if (ps.isPunct(')')) {
                if (open == 0) break;
                open -= 1;
            }
            if (n + ps.tok.text.len > buf.len) return ps.failHere(error.Syntax, std.fmt.comptimePrint("a path of keys, {d} bytes at most", .{pattern_max}));
            @memcpy(buf[n..][0..ps.tok.text.len], ps.tok.text);
            n += ps.tok.text.len;
            first = false;
            try ps.advance();
        }
        if (n == 0) return ps.failHere(error.Syntax, pattern_want);
        return buf[0..n];
    }

    fn isKeyByte(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or switch (c) {
            '_', '-', ':', '/', '$', '@' => true,
            else => false,
        };
    }

    fn pattern(ps: *Parser) Error!u16 {
        var buf: [pattern_max]u8 = undefined;
        const text = try ps.patternText(&buf);
        const p = ps.p;
        if (p.n_patterns >= program.patterns_max) return ps.tooMany("paths", program.patterns_max);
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
                    if (i >= text.len) return ps.failLast(error.Syntax, pattern_want);
                    if (text[i] == '|') {
                        i += 1;
                    } else if (text[i] == ')') {
                        i += 1;
                        break;
                    } else return ps.failLast(error.Syntax, pattern_want);
                }
            } else {
                const from = i;
                while (i < text.len and isKeyByte(text[i])) i += 1;
                const k = try ps.key(text[from..i]);
                mask = @as(u128, 1) << @intCast(k);
            }
            if (p.n_segments >= program.segments_max) return ps.tooMany("keys in its paths", program.segments_max);
            if (pat.segs.n >= program.segments_per_pattern) return ps.failLast(error.ProgramTooLarge, std.fmt.comptimePrint("{d} keys in one path", .{program.segments_per_pattern}));
            p.segments[p.n_segments] = mask;
            p.n_segments += 1;
            pat.segs.n += 1;
            if (i >= text.len) break;
            if (text[i] != '.') return ps.failLast(error.Syntax, pattern_want);
            i += 1;
        }
        p.patterns[p.n_patterns] = pat;
        p.n_patterns += 1;
        return p.n_patterns - 1;
    }

    // Values.

    /// Every event of the rule being read gives what the operation reads: its events are some of
    /// `allowed`, and at least one.
    /// Refused, it is `tok`, which works only in `want`.
    fn needOnly(ps: *const Parser, tok: Tok, allowed: u8, want: []const u8) Error!void {
        if (ps.lenient) return;
        switch (ps.place) {
            .value => if (ps.events == 0 or ps.events & ~allowed != 0) return ps.fail(tok, error.WrongPlace, want),
            .raw, .doc_end, .body_end, .table => return ps.fail(tok, error.WrongPlace, want),
        }
    }

    fn needEvent(ps: *const Parser, tok: Tok, ev: program.Event) Error!void {
        return ps.needOnly(tok, ev.bit(), switch (ev) {
            inline else => |tag| "a rule on \"" ++ @tagName(tag) ++ "\" alone",
        });
    }

    const in_whole_only = "a \"whole\" block";

    fn textArg(ps: *Parser) Error!program.Text {
        if (ps.atStr()) return .{ .lit = try ps.takeStr() };
        if (ps.isWord("text")) {
            if (!ps.in_whole) return ps.failHere(error.WrongPlace, in_whole_only);
            try ps.advance();
            return .whole;
        }
        if (ps.isWord("piece")) {
            try ps.needEvent(ps.tok, .string);
            try ps.advance();
            return .piece;
        }
        if (ps.isWord("key")) {
            try ps.advance();
            return .key;
        }
        if (!ps.atWord()) return ps.failHere(error.Syntax, "a text: a string, \"text\", \"piece\", \"key\" or the name of a register");
        const r = try ps.takeReg();
        try ps.expectText(r);
        return .{ .reg = r };
    }

    fn num(ps: *Parser) Error!program.Num {
        if (ps.isWord("len")) {
            switch (ps.place) {
                .raw => {},
                .value => try ps.needEvent(ps.tok, .string),
                .doc_end, .body_end, .table => return ps.failHere(error.WrongPlace, "a rule on \"string\" alone, or \"on raw\""),
            }
            try ps.advance();
            return .len;
        }
        if (ps.isWord("count")) {
            try ps.needEvent(ps.tok, .number);
            try ps.advance();
            return .count;
        }
        if (ps.isWord("declared")) {
            try ps.advance();
            return .declared;
        }
        if (ps.atWord() and std.ascii.isDigit(ps.tok.text[0])) {
            const v = try ps.takeNumber(std.math.maxInt(u64));
            if (std.math.cast(u16, v)) |small| return .{ .lit = small };
            const p = ps.p;
            if (p.n_nums >= program.nums_max) return ps.tooMany("numbers over 65535", program.nums_max);
            p.nums[p.n_nums] = v;
            p.n_nums += 1;
            return .{ .wide = p.n_nums - 1 };
        }
        if (!ps.atWord()) return ps.failHere(error.Syntax, "a number: its digits, \"len\", \"count\", \"declared\" or the name of a counter");
        const r = try ps.takeReg();
        try ps.expectKind(r, .counter);
        return .{ .reg = r };
    }

    fn takeParenDepth(ps: *Parser) Error!u8 {
        try ps.expectPunct('(');
        const k: u8 = @intCast(try ps.takeNumber(program.segments_per_pattern));
        try ps.expectPunct(')');
        return k;
    }

    fn index(ps: *Parser) Error!u16 {
        var ix: program.IndexExpr = .{};
        while (true) {
            const at = ps.tok;
            if (ix.n >= program.sources_max) return ps.failHere(error.NestedTooDeep, std.fmt.comptimePrint("an index tries {d} sources at most", .{program.sources_max}));
            // Whether the source always gives a number: the last one tried must.
            var total = false;
            var src: program.Source = undefined;
            if (ps.isWord("at") or ps.isWord("at_root")) {
                const root = ps.isWord("at_root");
                try ps.advance();
                const k = try ps.takeParenDepth();
                src = if (root) .{ .at_root = k } else .{ .at = k };
            } else if (ps.atWord() and std.ascii.isDigit(ps.tok.text[0])) {
                src = .{ .lit = @intCast(try ps.takeNumber(std.math.maxInt(u32))) };
                total = true;
            } else {
                const r = try ps.takeReg();
                switch (ps.kindOf(r)) {
                    .index => {},
                    .temp, .counter => total = true,
                    .flag, .text, .slot, .bits => return ps.failLast(error.WrongKind, "an \"index\", a \"counter\" or a \"u32\""),
                }
                src = .{ .reg = r };
            }
            ix.sources[ix.n] = src;
            ix.n += 1;
            if (!ps.isWord("or")) {
                if (!total) return ps.fail(at, error.IndexMayBeAbsent, "");
                break;
            }
            try ps.advance();
        }
        const p = ps.p;
        if (p.n_indexes >= program.indexes_max) return ps.tooMany("indexes", program.indexes_max);
        p.indexes[p.n_indexes] = ix;
        p.n_indexes += 1;
        return p.n_indexes - 1;
    }

    fn runner(ps: *Parser) Error!program.RunnerExpr {
        const w = try ps.takeWord("\"program\", \"provider\", \"unknown\" or the name of a table");
        if (std.meta.stringToEnum(facts.Runner, w)) |r| return .{ .lit = r };
        const t = ps.table(w) orelse return ps.failLast(error.UnknownName, "table");
        // A table of the string read whole chooses only where one was read.
        const in_table = switch (ps.place) {
            .table => true,
            .value, .raw, .doc_end, .body_end => false,
        };
        if (!in_table and ps.readsWhole(t) and !ps.in_whole) return ps.failLast(error.WrongPlace, in_whole_only);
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
        const w = try ps.takeWord("a condition");
        const simple = [_]struct { []const u8, program.Atom }{
            .{ "object", .object }, .{ "array", .array },   .{ "last", .last },       .{ "empty", .empty },
            .{ "first", .first },   .{ "base64", .base64 }, .{ "wrapped", .wrapped }, .{ "cut", .cut },
        };
        for (simple) |s| {
            if (std.mem.eql(u8, w, s[0])) {
                switch (s[1]) {
                    .object, .array => try ps.needContainer(),
                    .last, .empty, .first, .base64 => try ps.needEvent(ps.last, .string),
                    .cut => if (!ps.in_whole) return ps.failLast(error.WrongPlace, in_whole_only),
                    .wrapped, .key, .at, .reg, .reg_cut, .state, .match, .same, .bit, .under => {},
                }
                return ps.atom(s[1]);
            }
        }
        if (std.mem.eql(u8, w, "at") or std.mem.eql(u8, w, "at_root")) {
            return ps.atom(.{ .at = .{ .root = std.mem.eql(u8, w, "at_root"), .n = try ps.takeParenDepth() } });
        }
        if (std.mem.eql(u8, w, "under")) return ps.atom(.{ .under = try ps.pattern() });
        if (std.mem.eql(u8, w, "text") or std.mem.eql(u8, w, "key")) {
            const src: program.TextSrc = if (std.mem.eql(u8, w, "text")) .whole else .key;
            if (ps.atMatch()) |how| {
                if (std.mem.eql(u8, w, "text") and !ps.in_whole) return ps.failLast(error.WrongPlace, in_whole_only);
                const cap = switch (src) {
                    .whole => ps.p.regs[ps.side.scratch].cap,
                    .key, .reg => program.key_text_max,
                };
                if (!ps.lenient and cap > program.match_src_max) return ps.failLast(error.MatchTooLong, long_src);
                try ps.advance();
                return ps.atom(.{ .match = .{ .src = src, .how = how, .strs = try ps.takeMatched() } });
            }
            return switch (src) {
                .key => ps.atom(.key),
                .whole, .reg => ps.failHere(error.Syntax, "a comparison, such as == \"auto\" or starts \"web_\""),
            };
        }
        // A condition named by `when`.
        for (ps.whens[0..ps.n_whens], 0..) |m, i| {
            if (std.mem.eql(u8, m.name, w)) {
                if (i >= ps.when_limit) return ps.failLast(error.Cycle, "when");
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
        const r = ps.reg(name) orelse return ps.failLast(error.UnknownName, "register or \"when\"");
        const kind = ps.kindOf(r);
        switch (suffix) {
            .cut => {
                try ps.expectText(r);
                return ps.atom(.{ .reg_cut = r });
            },
            .set => {
                try ps.expectText(r);
                return ps.atom(.{ .reg = r });
            },
            .none => {},
        }
        if (ps.isPunct('[')) {
            try ps.expectKind(r, .bits);
            try ps.advance();
            const at = try ps.index();
            try ps.expectPunct(']');
            return ps.atom(.{ .bit = .{ .reg = r, .at = at } });
        }
        if (ps.atWord()) {
            if (std.meta.stringToEnum(program.SlotState, ps.tok.text)) |state| {
                try ps.expectText(r);
                try ps.advance();
                return ps.atom(.{ .state = .{ .reg = r, .state = state } });
            }
        }
        if (ps.atMatch()) |how| {
            try ps.expectText(r);
            if (!ps.lenient and ps.p.regs[r].cap > program.match_src_max) return ps.failLast(error.MatchTooLong, long_src);
            try ps.advance();
            if (ps.isWord("text")) {
                switch (how) {
                    .eq => {},
                    .starts, .ends, .versioned, .contains_ci, .starts_ci, .ends_ci, .basename_starts_ci => return ps.failHere(error.Syntax, "a string in double quotes"),
                }
                if (!ps.in_whole) return ps.failHere(error.WrongPlace, in_whole_only);
                if (!ps.lenient and ps.p.regs[ps.side.scratch].cap > program.match_src_max) return ps.failHere(error.MatchTooLong, long_src);
                try ps.advance();
                return ps.atom(.{ .same = r });
            }
            return ps.atom(.{ .match = .{ .src = .{ .reg = r }, .how = how, .strs = try ps.takeMatched() } });
        }
        switch (kind) {
            .flag, .text, .slot, .counter, .index => {},
            .temp, .bits => return ps.failLast(error.WrongKind, "a register that can be true or false by itself: a \"flag\", a \"counter\", an \"index\", a \"text\" or a \"slot\""),
        }
        return ps.atom(.{ .reg = r });
    }

    fn needContainer(ps: *const Parser) Error!void {
        return ps.needOnly(ps.last, program.Event.begin.bit() | program.Event.end.bit(), "a rule on \"begin\" or \"end\" alone");
    }

    fn nest(ps: *Parser) Error!void {
        ps.depth += 1;
        if (ps.depth > nest_max * 4) return ps.failHere(error.NestedTooDeep, std.fmt.comptimePrint("blocks, parentheses and named conditions nest {d} deep at most", .{nest_max * 4}));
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
        const at = ps.tok;
        try ps.condOr();
        const c: program.Cond = .{ .from = from, .n = ps.p.n_conds - from };
        if (ps.stackOf(c) > program.stack_max) return ps.fail(at, error.BadCondition, "");
        return c;
    }

    /// The most values a condition holds at once while it is worked out.
    fn stackOf(ps: *const Parser, c: program.Cond) usize {
        var depth: usize = 0;
        var most: usize = 0;
        for (ps.p.conds[c.from..][0..c.n]) |item| switch (item) {
            .atom => {
                depth += 1;
                most = @max(most, depth);
            },
            .not_ => {},
            .and_, .or_ => depth -= 1,
        };
        return most;
    }

    fn withMacro(ps: *Parser, m: Macro, limit: *usize, i: usize, comptime body_fn: fn (*Parser) Error!void) Error!void {
        const saved_lx = ps.lx;
        const saved_tok = ps.tok;
        const saved_last = ps.last;
        const saved_limit = limit.*;
        ps.lx = m.lx;
        ps.tok = m.tok;
        limit.* = i;
        try body_fn(ps);
        ps.lx = saved_lx;
        ps.tok = saved_tok;
        ps.last = saved_last;
        limit.* = saved_limit;
    }

    fn expandWhen(ps: *Parser, i: usize) Error!void {
        if (!ps.lenient) ps.whens[i].used = true;
        try ps.nest();
        defer ps.depth -= 1;
        try ps.withMacro(ps.whens[i], &ps.when_limit, i, condOr);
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
            if (ps.atEof()) return ps.failHere(error.Syntax, "\"}\", which closes the block");
            try ps.statement();
        }
        try ps.advance();
    }

    fn textWrite(ps: *Parser, r: Reg) Error!program.TextWrite {
        const src = try ps.textArg();
        switch (src) {
            .reg => |from| if (from == r) return ps.failLast(error.Alias, ""),
            .lit, .whole, .piece, .key => {},
        }
        return .{ .reg = r, .src = src };
    }

    fn statement(ps: *Parser) Error!void {
        const statement_want = "a statement: if, whole, fact, account, declare, add, set, unset, reset, take, other, mark, capture or do";
        const w = try ps.takeWord(statement_want);
        const said = ps.last;
        if (std.mem.eql(u8, w, "if")) return ps.ifChain();
        if (std.mem.eql(u8, w, "whole")) {
            try ps.needEvent(said, .string);
            if (ps.in_whole) return ps.fail(said, error.NestedTooDeep, "a \"whole\" block holds no other");
            const scratch = ps.side.scratch;
            _ = try ps.emit(.{ .text_add = .{ .reg = scratch, .src = .piece } });
            const from = ps.p.n_conds;
            try ps.atom(.last);
            const skip = try ps.emit(.{ .jump_unless = .{ .cond = .{ .from = from, .n = 1 }, .to = 0 } });
            ps.in_whole = true;
            defer ps.in_whole = false;
            try ps.block();
            if (ps.p.n_resets >= program.resets_max) return ps.tooMany("registers to reset", program.resets_max);
            ps.p.resets[ps.p.n_resets] = scratch;
            _ = try ps.emit(.{ .reset = .{ .from = ps.p.n_resets, .n = 1 } });
            ps.p.n_resets += 1;
            ps.patch(skip, ps.p.n_ops);
            return;
        }
        if (std.mem.eql(u8, w, "fact")) return ps.fact();
        if (std.mem.eql(u8, w, "account")) return ps.account();
        if (std.mem.eql(u8, w, "declare")) {
            if (ps.side.declare_name == null) return ps.fail(.{ .kind = .str, .line = said.line }, error.UnknownName, "\"declared name\" line on this side, which \"declare\" needs");
            const runs = try ps.runner();
            return ps.emitOp(.{ .declare = .{ .runs = runs, .kind = try ps.textArg() } });
        }
        if (std.mem.eql(u8, w, "add")) {
            const r = try ps.takeReg();
            return switch (ps.kindOf(r)) {
                .text => ps.emitOp(.{ .text_add = try ps.textWrite(r) }),
                .counter => ps.emitOp(.{ .num_add = .{ .reg = r, .src = try ps.num() } }),
                .flag, .slot, .index, .temp, .bits => ps.failLast(error.WrongKind, "a \"text\" or a \"counter\""),
            };
        }
        if (std.mem.eql(u8, w, "set") or std.mem.eql(u8, w, "unset")) {
            const on = std.mem.eql(u8, w, "set");
            const r = try ps.takeReg();
            const target = ps.last;
            const kind = ps.kindOf(r);
            if (ps.isPunct('[')) {
                try ps.expectKind(r, .bits);
                try ps.advance();
                const at = try ps.index();
                try ps.expectPunct(']');
                return ps.emitOp(.{ .bit = .{ .reg = r, .on = on, .at = at } });
            }
            if (!ps.isPunct('=')) {
                try ps.expectKind(r, .flag);
                return ps.emitOp(.{ .flag = .{ .reg = r, .to = if (on) .on else .off } });
            }
            if (!on) return ps.failHere(error.Syntax, "no value after \"unset\"");
            try ps.advance();
            return switch (kind) {
                .flag => {
                    const to: program.FlagSrc = if (ps.isWord("true")) .on else if (ps.isWord("false")) .off else if (ps.isWord("value")) .value else return ps.failHere(error.Syntax, "\"true\", \"false\" or \"value\"");
                    switch (to) {
                        .value => try ps.needEvent(ps.tok, .bool),
                        .on, .off => {},
                    }
                    try ps.advance();
                    return ps.emitOp(.{ .flag = .{ .reg = r, .to = to } });
                },
                .text => ps.emitOp(.{ .text_set = try ps.textWrite(r) }),
                .counter => ps.emitOp(.{ .num_set = .{ .reg = r, .src = try ps.num() } }),
                .temp => ps.emitOp(.{ .temp_set = .{ .reg = r, .at = try ps.index() } }),
                .index => {
                    try ps.expectWord("count");
                    try ps.needEvent(ps.last, .number);
                    return ps.emitOp(.{ .index_count = r });
                },
                .slot, .bits => ps.fail(target, error.WrongKind, "a \"text\", a \"counter\", a \"flag\", an \"index\" or a \"u32\""),
            };
        }
        if (std.mem.eql(u8, w, "reset")) return ps.emitOp(.{ .reset = try ps.takeRegList() });
        if (std.mem.eql(u8, w, "take") or std.mem.eql(u8, w, "other") or std.mem.eql(u8, w, "mark")) {
            const r = try ps.takeReg();
            try ps.expectKind(r, .slot);
            try ps.needOnly(said, program.value_events, "a rule on a value");
            // Inside `whole` only the string's last piece would be written: never a slot.
            if (ps.in_whole) return ps.fail(said, error.WrongPlace, "a rule outside \"whole\"");
            if (std.mem.eql(u8, w, "take")) {
                const bit = @as(u64, 1) << @intCast(r);
                ps.take_any[ps.p.n_rules] |= bit;
                if (ps.branch_depth == 0) ps.take_always[ps.p.n_rules] |= bit;
            }
            return ps.emitOp(if (std.mem.eql(u8, w, "take")) .{ .take = r } else if (std.mem.eql(u8, w, "other")) .{ .other = r } else .{ .mark = r });
        }
        if (std.mem.eql(u8, w, "capture")) {
            try ps.needEvent(said, .begin);
            return ps.emitOp(.capture);
        }
        if (std.mem.eql(u8, w, "do")) {
            const name = try ps.takeWord("the name of a \"proc\"");
            for (ps.procs[0..ps.n_procs], 0..) |m, i| {
                if (std.mem.eql(u8, m.name, name)) {
                    if (i >= ps.proc_limit) return ps.failLast(error.Cycle, "proc");
                    ps.procs[i].used = true;
                    return ps.withMacro(ps.procs[i], &ps.proc_limit, i, block);
                }
            }
            return ps.failLast(error.UnknownName, "\"proc\"");
        }
        return ps.fail(said, error.Syntax, statement_want);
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
            if (n_ends >= ends.len) return ps.failLast(error.NestedTooDeep, std.fmt.comptimePrint("an \"if\" goes on with \"else if\" {d} times at most", .{nest_max * 4 - 1}));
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
        const w = try ps.takeWord("the name of a fact");
        const said = ps.last;
        if (std.meta.stringToEnum(program.TextFact, w)) |kind| {
            return ps.emitOp(.{ .fact_text = .{ .kind = kind, .src = try ps.textArg() } });
        }
        if (std.meta.stringToEnum(program.NumFact, w)) |kind| {
            return ps.emitOp(.{ .fact_num = .{ .kind = kind, .src = try ps.num() } });
        }
        if (std.mem.eql(u8, w, "stream")) {
            try ps.expectWord("value");
            try ps.needEvent(ps.last, .bool);
            return ps.emitOp(.fact_stream);
        }
        if (std.mem.eql(u8, w, "tokens")) {
            const tokens_want = "kind of tokens (" ++ comptime namesOf(facts.Tokens) ++ ")";
            const kind = std.meta.stringToEnum(facts.Tokens, try ps.takeWord(tokens_want)) orelse return ps.failLast(error.UnknownName, tokens_want);
            return ps.emitOp(.{ .fact_tokens = .{ .kind = kind, .src = try ps.num() } });
        }
        if (std.mem.eql(u8, w, "tool_call")) {
            var call: program.Call = .{};
            try ps.expectKey("index");
            call.index = try ps.index();
            try ps.expectKey("kind");
            call.kind = try ps.textArg();
            try ps.expectKey("id");
            call.id = try ps.textArg();
            try ps.expectKey("name");
            call.name = try ps.textArg();
            try ps.expectKey("runs");
            call.runs = try ps.runner();
            try ps.expectKey("cut");
            call.cut = try ps.cond();
            const p = ps.p;
            if (p.n_calls >= program.calls_max) return ps.tooMany("\"fact tool_call\" lines", program.calls_max);
            p.calls[p.n_calls] = call;
            p.n_calls += 1;
            return ps.emitOp(.{ .fact_call = p.n_calls - 1 });
        }
        if (std.mem.eql(u8, w, "tool_input")) {
            const at = try ps.index();
            const raw = ps.isWord("raw");
            if (raw) {
                switch (ps.place) {
                    .raw => {},
                    .value, .doc_end, .body_end, .table => return ps.failHere(error.WrongPlace, "\"on raw\""),
                }
            } else {
                if (!ps.isWord("piece")) return ps.failHere(error.Syntax, "\"piece\" or \"raw\"");
                try ps.needEvent(ps.tok, .string);
            }
            try ps.advance();
            return ps.emitOp(.{ .fact_input = .{ .at = at, .raw = raw } });
        }
        if (std.mem.eql(u8, w, "tool_call_end")) {
            if (ps.isWord("each")) {
                try ps.advance();
                const r = try ps.takeReg();
                try ps.expectKind(r, .bits);
                return ps.emitOp(.{ .close_all = r });
            }
            return ps.emitOp(.{ .fact_end = try ps.index() });
        }
        return ps.fail(said, error.UnknownName, "fact");
    }

    fn account(ps: *Parser) Error!void {
        const w = try ps.takeWord("what to account for");
        const said = ps.last;
        if (std.meta.stringToEnum(program.TextAccount, w)) |kind| {
            return ps.emitOp(.{ .account_text = .{ .kind = kind, .src = try ps.textArg() } });
        }
        if (std.mem.eql(u8, w, "messages")) return ps.emitOp(.{ .account_messages = try ps.num() });
        if (std.mem.eql(u8, w, "tool_result")) {
            try ps.expectKey("id");
            const id = try ps.textArg();
            try ps.expectKey("bytes");
            const bytes = try ps.num();
            try ps.expectKey("cut");
            const c = try ps.cond();
            const p = ps.p;
            if (p.n_results >= program.results_max) return ps.tooMany("\"account tool_result\" lines", program.results_max);
            p.results[p.n_results] = .{ .id = id, .bytes = bytes, .cut = c };
            p.n_results += 1;
            return ps.emitOp(.{ .account_result = p.n_results - 1 });
        }
        return ps.fail(said, error.UnknownName, "\"account\" line");
    }

    // Declarations of a side.

    /// Declares a register, named at `at`.
    fn declareReg(ps: *Parser, at: Tok, kind: program.RegKind, life: program.Lifetime, name: []const u8, cap: u16) Error!Reg {
        const p = ps.p;
        if (ps.reg(name) != null or ps.table(name) != null) return ps.fail(at, error.Duplicate, "");
        for (ps.whens[0..ps.n_whens]) |m| if (std.mem.eql(u8, m.name, name)) return ps.fail(at, error.Duplicate, "");
        if (p.n_regs >= program.regs_max) return ps.fail(at, error.ProgramTooLarge, std.fmt.comptimePrint("{d} registers", .{program.regs_max}));
        var decl: program.RegDecl = .{ .kind = kind, .life = life, .name = try ps.addStr(name, false) };
        if (kind.holdsText()) {
            if (@as(usize, ps.side.pool) + cap > program.pool_max) return ps.fail(at, error.PoolFull, "");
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
        const name = try ps.takeWord("the name of the table");
        const at = ps.last;
        ps.table_lines[@min(p.n_tables, program.tables_max - 1)] = at.line;
        if (ps.table(name) != null or ps.reg(name) != null) return ps.fail(at, error.Duplicate, "");
        if (p.n_tables >= program.tables_max) return ps.fail(at, error.ProgramTooLarge, std.fmt.comptimePrint("{d} tables", .{program.tables_max}));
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
                        .request => return ps.failLast(error.FailOpen, "a table of the request chooses by a \"slot\" or by \"key\", never by a \"text\""),
                        .reply => {},
                    },
                    .counter, .flag, .index, .temp, .bits => return ps.failLast(error.WrongKind, "a \"slot\""),
                }
                t.src = .{ .reg = r };
            }
        }
        const src_at = ps.last;
        try ps.expectPunct('{');
        const no_src = "\"if\" or \"else\", because the table is \"of\" no text";
        const saved_place = ps.place;
        ps.place = .table;
        defer ps.place = saved_place;
        var has_else = false;
        while (!ps.isPunct('}')) {
            if (ps.atEof()) return ps.failHere(error.Syntax, "\"}\", which closes the table");
            if (has_else) return ps.failHere(error.Syntax, "\"}\", because no line of a table comes after \"else\"");
            var arm: program.Arm = .{};
            if (ps.isWord("else")) {
                try ps.advance();
                has_else = true;
            } else {
                if (ps.isWord("absent") or ps.isWord("one")) {
                    if (t.src == null) return ps.failHere(error.Syntax, no_src);
                    arm.when = if (ps.isWord("absent")) .absent else .one;
                    try ps.advance();
                }
                if (ps.atMatch()) |how| {
                    if (t.src == null) return ps.failHere(error.Syntax, no_src);
                    if (t.src) |src| switch (src) {
                        .reg => |reg_at| if (p.regs[reg_at].cap > program.match_src_max) return ps.fail(src_at, error.MatchTooLong, long_src),
                        .whole, .key => {},
                    };
                    try ps.advance();
                    arm.how = how;
                    arm.strs = try ps.takeMatched();
                }
                if (ps.isWord("if")) {
                    try ps.advance();
                    arm.guard = try ps.cond();
                }
                if (arm.how == null and arm.guard == null and arm.when.is(.any)) return ps.failHere(error.Syntax, "\"absent\", \"one\", a comparison, \"if\" or \"else\"");
            }
            try ps.expectWord("->");
            arm.result = try ps.runner();
            if (has_else) {
                switch (arm.result) {
                    .lit => |r| switch (r) {
                        .unknown => {},
                        .program, .provider => return ps.failLast(error.FailOpenDefault, ""),
                    },
                    .table => return ps.failLast(error.FailOpenDefault, ""),
                }
            }
            if (p.n_arms >= program.arms_max) return ps.tooMany("lines in its tables", program.arms_max);
            p.arms[p.n_arms] = arm;
            p.n_arms += 1;
            t.arms.n += 1;
        }
        try ps.advance();
        if (!has_else) return ps.fail(at, error.MissingFailClosed, "");
        p.tables[p.n_tables] = t;
        p.n_tables += 1;
    }

    /// Takes a procedure's or a condition's text for later, and checks its braces close.
    fn macro(ps: *Parser, list: []Macro, n: *usize, is_block: bool) Error!void {
        const name = try ps.takeWord("a name");
        const at = ps.last;
        for (list[0..n.*]) |m| {
            if (std.mem.eql(u8, m.name, name)) return ps.fail(at, error.Duplicate, "");
        }
        // Where a condition is read, its name would hide the register's.
        if (!is_block and ps.reg(name) != null) return ps.fail(at, error.Duplicate, "");
        if (n.* >= list.len) return ps.fail(at, error.ProgramTooLarge, if (is_block)
            std.fmt.comptimePrint("{d} \"proc\" blocks on one side", .{macros_max})
        else
            std.fmt.comptimePrint("{d} \"when\" lines on one side", .{macros_max}));
        if (!is_block) try ps.expectPunct('=');
        list[n.*] = .{ .name = name, .at = at, .lx = ps.lx, .tok = ps.tok };
        n.* += 1;
        if (is_block) {
            // Skip to the matching brace: the body is read where it is used.
            try ps.expectPunct('{');
            var depth: usize = 1;
            while (depth > 0) {
                if (ps.atEof()) return ps.failHere(error.Syntax, "\"}\", which closes the block");
                if (ps.isPunct('{')) depth += 1;
                if (ps.isPunct('}')) depth -= 1;
                try ps.advance();
            }
        } else {
            // Read once here so a broken condition is refused where it is written; what it
            // wrote is dropped, and written again where it is used.
            const p = ps.p;
            const saved = .{ p.n_conds, p.n_strs, p.n_str_bytes, p.n_patterns, p.n_segments, p.n_indexes, p.n_keys, p.n_nums };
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
            p.n_conds, p.n_strs, p.n_str_bytes, p.n_patterns, p.n_segments, p.n_indexes, p.n_keys, p.n_nums = saved;
        }
    }

    fn rule(ps: *Parser) Error!void {
        const p = ps.p;
        if (ps.isWord("raw") or ps.isWord("document") or ps.isWord("body")) {
            const raw = ps.isWord("raw");
            const at = ps.tok;
            const doc = ps.isWord("document");
            try ps.advance();
            if (!raw) try ps.expectWord("end");
            const slot = if (raw) &ps.side.raw else if (doc) &ps.side.doc_end else &ps.side.body_end;
            const block_kind: Block = if (raw) .raw else if (doc) .doc_end else .body_end;
            if (ps.blocks.contains(block_kind)) return ps.fail(at, error.Duplicate, if (raw)
                "this side already has an \"on raw\" block"
            else if (doc)
                "this side already has an \"on document end\" block"
            else
                "this side already has an \"on body end\" block");
            ps.blocks.insert(block_kind);
            (if (raw) &ps.raw_line else if (doc) &ps.doc_end_line else &ps.body_end_line).* = at.line;
            ps.place = if (raw) .raw else if (doc) .doc_end else .body_end;
            ps.events = 0;
            const from = p.n_ops;
            try ps.block();
            slot.* = .{ .from = from, .n = p.n_ops - from };
            ps.place = .value;
            return;
        }
        var r: program.Rule = .{};
        const at = ps.tok;
        while (ps.atWord()) {
            const ev = std.meta.stringToEnum(program.Event, ps.tok.text) orelse break;
            r.events |= ev.bit();
            try ps.advance();
        }
        if (r.events == 0) return ps.failHere(error.Syntax, "what the rule is on: " ++ comptime namesOf(program.Event) ++ ", raw, document end or body end");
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
        if (p.n_rules >= program.rules_max) return ps.fail(at, error.ProgramTooLarge, std.fmt.comptimePrint("{d} rules", .{program.rules_max}));
        ps.rule_lines[p.n_rules] = at.line;
        ps.take_any[p.n_rules] = 0;
        ps.take_always[p.n_rules] = 0;
        ps.branch_depth = 0;
        const from = p.n_ops;
        try ps.block();
        r.body = .{ .from = from, .n = p.n_ops - from };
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

    /// Every path a slot is taken at has it written on every value event: for each such event,
    /// the rules tried in order reach one that always takes it and has no guard before any rule
    /// that could take the event without writing the slot. So a value that is no string makes it
    /// unclear, every piece of a string is written, and the slot is never left absent.
    const value_words = blk: {
        var words: [6][]const u8 = undefined;
        for (std.enums.values(program.Event)) |ev| words[@backingInt(ev)] = switch (ev) {
            .begin, .end => "an object or a list",
            .string => "a string",
            .number => "a number",
            .bool => "true or false",
            .null => "null",
        };
        break :blk words;
    };

    fn takesCovered(ps: *const Parser) Error!void {
        const p = ps.p;
        const side = ps.side;
        const rules = side.rules;
        for (rules.from..rules.end()) |ti| {
            var slots = ps.take_any[ti];
            if (slots == 0) continue;
            const taker = p.rules[ti];
            while (slots != 0) {
                const reg_bit = @as(u64, 1) << @intCast(@ctz(slots));
                slots &= slots - 1;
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
                            if (ps.take_always[ri] & reg_bit == 0) break false;
                            if (r.guard != null) continue;
                            for (patterns) |other| {
                                if (ps.pathCovers(other, pat, side.envelope)) break;
                            } else continue;
                            break true;
                        } else false;
                        if (!covered) return ps.fail(.{
                            .kind = .word,
                            .text = p.str(p.regs[@ctz(reg_bit)].name),
                            .line = ps.rule_lines[ti],
                        }, error.UncoveredSlot, value_words[e]);
                    }
                }
            }
        }
    }

    fn sideBody(ps: *Parser, which: facts.Side) Error!void {
        const p = ps.p;
        const side_at = ps.last;
        const side = switch (which) {
            .request => &p.request,
            .reply => &p.reply,
        };
        if (side.present) return ps.failLast(error.Duplicate, switch (which) {
            .request => "the map already has a \"request\" block",
            .reply => "the map already has a \"reply\" block",
        });
        side.* = .{ .present = true, .regs = .{ .from = p.n_regs } };
        ps.side = side;
        ps.which = which;
        ps.side_regs_from = p.n_regs;
        ps.side_tables_from = p.n_tables;
        ps.n_procs = 0;
        ps.n_whens = 0;
        ps.blocks = .empty;
        try ps.expectPunct('{');
        var scratch_declared = false;
        var rules_started = false;
        while (!ps.isPunct('}')) {
            if (ps.atEof()) return ps.failHere(error.Syntax, "\"}\", which closes the block");
            const line_want = "a line that starts with envelope, scratch, twice, doc, body, u32, declared, classify, proc, when or on";
            const w = try ps.takeWord(line_want);
            const at = ps.last;
            const is_decl = !std.mem.eql(u8, w, "on");
            if (is_decl and rules_started) return ps.failLast(error.Syntax, "\"on\", because every other line comes before the first rule");
            if (std.mem.eql(u8, w, "envelope")) {
                if (side.envelope != 0) return ps.fail(at, error.Duplicate, "this side already has an \"envelope\" line");
                side.envelope = try ps.key(try ps.takeWord("the name of a key"));
            } else if (std.mem.eql(u8, w, "scratch")) {
                if (scratch_declared) return ps.fail(at, error.Duplicate, "this side already has a \"scratch\" line");
                side.scratch = try ps.declareReg(at, .text, .doc, "(scratch)", @intCast(try ps.takeNumber(program.pool_max)));
                scratch_declared = true;
            } else if (std.mem.eql(u8, w, "twice")) {
                while (true) {
                    const k = try ps.key(try ps.takeWord("the name of a key"));
                    side.twice |= @as(u128, 1) << @intCast(k);
                    if (!ps.isPunct(',')) break;
                    try ps.advance();
                }
            } else if (std.mem.eql(u8, w, "doc") or std.mem.eql(u8, w, "body")) {
                const kinds_want = "a kind of register: counter, flag, text, slot, index or bits";
                const life: program.Lifetime = if (std.mem.eql(u8, w, "doc")) .doc else .body;
                const kind = std.meta.stringToEnum(program.RegKind, try ps.takeWord(kinds_want)) orelse return ps.failLast(error.Syntax, kinds_want);
                switch (kind) {
                    .temp => return ps.failLast(error.Syntax, kinds_want),
                    .counter, .flag, .text, .slot, .index, .bits => {},
                }
                const name = try ps.takeWord("the name of the register");
                const name_at = ps.last;
                const cap: u16 = if (kind.holdsText()) @intCast(try ps.takeNumber(program.pool_max)) else 0;
                _ = try ps.declareReg(name_at, kind, life, name, cap);
            } else if (std.mem.eql(u8, w, "u32")) {
                const name = try ps.takeWord("the name of the register");
                _ = try ps.declareReg(ps.last, .temp, .doc, name, 0);
            } else if (std.mem.eql(u8, w, "declared")) {
                if (side.declare_name != null) return ps.fail(at, error.Duplicate, "this side already has a \"declared name\" line");
                try ps.expectWord("name");
                const name = try ps.takeReg();
                try ps.expectKind(name, .text);
                side.declare_name = name;
                try ps.expectWord("reset");
                side.declare_reset = try ps.takeRegList();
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
                        side.scratch = try ps.declareReg(ps.last, .text, .doc, "(scratch)", 0);
                        scratch_declared = true;
                    }
                    side.rules.from = p.n_rules;
                }
                try ps.rule();
            } else return ps.fail(at, error.Syntax, line_want);
        }
        try ps.advance();
        for (ps.procs[0..ps.n_procs]) |m| if (!m.used) return ps.fail(m.at, error.Unused, "proc");
        for (ps.whens[0..ps.n_whens]) |m| if (!m.used) return ps.fail(m.at, error.Unused, "when");
        if (!scratch_declared) side.scratch = try ps.declareReg(ps.last, .text, .doc, "(scratch)", 0);
        if (!rules_started) side.rules.from = p.n_rules;
        side.rules.n = p.n_rules - side.rules.from;
        side.regs.n = p.n_regs - side.regs.from;
        side.tables = .{ .from = ps.side_tables_from, .n = p.n_tables - ps.side_tables_from };
        if (side.rules.n == 0 and side.raw.n == 0 and side.doc_end.n == 0 and side.body_end.n == 0) return ps.fail(side_at, error.NothingRead, switch (which) {
            .request => "the \"request\" block",
            .reply => "the \"reply\" block",
        });
        try ps.takesCovered();
    }

    fn takeFraming(ps: *Parser) Error!void {
        const want = "how the body comes: " ++ comptime namesOf(program.Framing);
        if (!ps.atWord()) return ps.failHere(error.Syntax, want);
        const f = std.meta.stringToEnum(program.Framing, ps.tok.text) orelse return ps.failHere(error.Syntax, want);
        ps.p.framings.set(f);
        try ps.advance();
    }

    fn file(ps: *Parser) Error!void {
        const p = ps.p;
        try ps.advance();
        try ps.expectWord("reading");
        p.name = try ps.addStr(try ps.takeWord("the name of the map"), false);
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
        try ps.takeFraming();
        while (true) {
            if (ps.isPunct(',')) {
                try ps.advance();
                try ps.takeFraming();
            } else if (ps.atWord()) {
                const f = std.meta.stringToEnum(program.Framing, ps.tok.text) orelse break;
                p.framings.set(f);
                try ps.advance();
            } else break;
        }
        if (ps.atEof()) return ps.failHere(error.NothingRead, "");
        const side_want = "a \"request\" or a \"reply\" block";
        while (!ps.atEof()) {
            const side = std.meta.stringToEnum(facts.Side, try ps.takeWord(side_want)) orelse return ps.failLast(error.Syntax, side_want);
            try ps.sideBody(side);
        }
    }
};

/// Compiles `text` into `out`, in place, and checks the program. On an error `out` holds no
/// program to follow, and `diag` says where the compiler stopped.
pub fn compile(text: []const u8, out: *Program, diag: *Diag) Error!void {
    out.reset();
    diag.* = .{};
    var ps: Parser = .{ .lx = .{ .src = text }, .p = out, .diag = diag };
    try ps.file();
    var place: program.Place = .{};
    program.verifyPlaced(out, &place) catch |err| {
        diag.* = .{ .line = switch (place.part) {
            .whole => 1,
            .rule => |at| ps.rule_lines[at],
            .table => |at| ps.table_lines[at],
            .raw => ps.raw_line,
            .doc_end => ps.doc_end_line,
            .body_end => ps.body_end_line,
        } };
        return err;
    };
}

/// The names of an enum's fields, as a list a person reads.
fn namesOf(comptime E: type) []const u8 {
    const names = std.meta.fieldNames(E);
    var text: []const u8 = "";
    for (names, 0..) |name, i| {
        if (i != 0) text = text ++ (if (i + 1 == names.len) " or " else ", ");
        text = text ++ name;
    }
    return text;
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
