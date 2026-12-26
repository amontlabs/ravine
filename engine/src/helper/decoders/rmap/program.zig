//! A compiled reading map: the immutable `Program` the compiler writes from a map's readable text
//! (`compiler.zig`) and the evaluator follows (`vm.zig`), and the check that holds every program
//! to its bounds before any byte is read with it (`verify`).
//!
//! A program is plain data of fixed size. It holds no pointer: registers, keys, strings, rules,
//! conditions and tables are named by their index in its own arrays. Its operations run forward
//! only: a jump goes to a later operation of the same block, and a table of choices names only
//! tables before it. So `verify` can bound, from the program alone, the steps one event of the
//! walker costs (`steps_max`), and the bytes one stream holds (`pool_max`).

const std = @import("std");
const decoders = @import("../decoders.zig");
const facts = @import("../facts.zig");

/// Keys a program names, besides `unknown` (id 0): each is one bit of a walker's `u128` of keys
/// seen in an object.
pub const keys_max = 127;
pub const regs_max = 64;
/// The bytes of text one stream holds, across every text and slot register of one side.
pub const pool_max = 2048;
pub const ops_max = 4096;
pub const cond_items_max = 2048;
pub const strings_max = 1024;
pub const string_bytes_max = 16 * 1024;
pub const rules_max = 384;
pub const patterns_max = 512;
pub const segments_max = 2048;
pub const segments_per_pattern = 16;
pub const tables_max = 32;
pub const arms_max = 256;
pub const resets_max = 512;
pub const indexes_max = 512;
pub const calls_max = 64;
pub const results_max = calls_max;
pub const nums_max = 64;
/// The most steps one event may cost: the rules tried for it, their guards and the longest body.
pub const steps_max = 256;
/// The depth of the stack a condition is evaluated on.
pub const stack_max = 16;
/// Sources tried in turn for an index (`output_index or at_root(1) or 0`).
pub const sources_max = 3;
/// What `fact tool_call_end each REG` costs: one step for each bit of the set.
pub const close_all_steps = 64;
/// The most bytes one event may read or write, compared, copied or written into a fact: what
/// bounds the time an event takes, beside its steps.
pub const work_max = 32 * 1024;
/// The longest string a text is matched against.
pub const match_lit_max = 64;
/// The most bytes a text matched against strings may hold.
pub const match_src_max = 256;
/// The bytes of a key's text the walker keeps.
pub const key_text_max = 48;
/// The bit of an event mask that stands for raw bytes taken with `capture`.
pub const raw_bit: u8 = 1 << 6;
/// Every value event of the walker.
pub const value_events: u8 = 0x3f;

pub const Reg = u8;
pub const Str = u16;
pub const Key = u8;

pub const Range = struct {
    from: u16 = 0,
    n: u16 = 0,

    pub fn end(r: Range) usize {
        return @as(usize, r.from) + r.n;
    }
};

/// Whether two values of the enum `E` are the same: the helper compares no tag with `==`, which
/// forgets what a case added later needs.
pub fn Same(comptime E: type) type {
    return struct {
        pub fn is(a: E, b: E) bool {
            return switch (a) {
                inline else => |tag| switch (b) {
                    tag => true,
                    else => false,
                },
            };
        }
    };
}

/// How long a register keeps its value: until the document ends, or for the whole body.
pub const Lifetime = enum { doc, body };

pub const RegKind = enum {
    /// A `u64` that only grows, set back to 0.
    counter,
    flag,
    /// A short text kept whole up to its capacity; pieces written to it are joined, and what does
    /// not fit is cut.
    text,
    /// A text of four states (`absent`, `one`, `cut`, `unclear`): the first value written is
    /// kept, a second one or a value that is no string makes it unclear.
    slot,
    /// A `u32` that may be absent, set from a number of the document.
    index,
    /// A `u32` set by the map itself, to hand an index to a procedure.
    temp,
    /// 64 bits, one for each call under way.
    bits,

    pub fn holdsText(k: RegKind) bool {
        return switch (k) {
            .text, .slot => true,
            .counter, .flag, .index, .temp, .bits => false,
        };
    }

    pub const is = Same(RegKind).is;
};

pub const RegDecl = struct {
    kind: RegKind = .counter,
    life: Lifetime = .doc,
    /// For a text or a slot: its capacity, and where its bytes start in the stream's pool.
    cap: u16 = 0,
    off: u16 = 0,
    name: Str = 0,
};

/// The value events of the walker, one bit each in a rule's `events`.
pub const Event = enum(u3) {
    begin,
    end,
    string,
    number,
    bool,
    null,

    pub fn bit(e: Event) u8 {
        return @as(u8, 1) << @backingInt(e);
    }
};

pub const SlotState = enum {
    absent,
    one,
    cut,
    unclear,

    pub const is = Same(SlotState).is;
};

/// How a text is matched against a list of literal strings.
pub const Match = enum {
    /// Equal to one of them; a text register that was cut equals none.
    eq,
    starts,
    ends,
    /// One of them followed by one digit or more, and nothing else.
    versioned,
    contains_ci,
    starts_ci,
    ends_ci,
    /// The part after the last `/` starts with one of them, in any case.
    basename_starts_ci,
};

/// A text a condition or a table reads.
pub const TextSrc = union(enum) {
    reg: Reg,
    /// The string just read whole (`whole`).
    whole,
    /// The text of the key the value sits under; absent when it was too long to keep.
    key,
};

/// A source of an index, tried in turn until one is present.
pub const Source = union(enum) {
    /// An `index` (may be absent), a `temp`, or a `counter` (taken as a `u32`, saturated).
    reg: Reg,
    /// The element being read of the array that this many keys, after the envelope, lead to.
    at: u8,
    /// The same, counted from the root, envelope included.
    at_root: u8,
    lit: u32,
};

pub const IndexExpr = struct {
    sources: [sources_max]Source = @splat(.{ .lit = 0 }),
    n: u8 = 0,
};

/// A `u64` value.
pub const Num = union(enum) {
    /// An immediate unsigned integer that fits in 16 bits.
    lit: u16,
    /// Index into `Program.nums` for a larger 64-bit literal.
    wide: u16,
    reg: Reg,
    /// The length of the string piece or of the raw bytes being read.
    len,
    /// The number being read as a count: digits that fit a `u64`. Absent otherwise, and then the
    /// operation that takes it does nothing.
    count,
    /// How many tools the document turns on so far.
    declared,
};

/// A text value an operation writes.
pub const Text = union(enum) {
    reg: Reg,
    lit: Str,
    whole,
    piece,
    /// The text of the key; empty when it was too long to keep.
    key,
};

pub const RunnerExpr = union(enum) {
    lit: facts.Runner,
    table: u8,
};

pub const Cond = struct {
    from: u16 = 0,
    n: u16 = 0,
};

pub const Atom = union(enum) {
    /// The container that begins or ends is an object, or an array.
    object,
    array,
    /// The string piece is the string's last.
    last,
    /// The string piece is empty.
    empty,
    /// The string piece is the string's first.
    first,
    /// Every byte of the string piece is a base64 / base64url character (`A-Za-z0-9+/_-=`).
    base64,
    /// The path starts with the side's envelope.
    wrapped,
    /// The key's text was short enough to keep.
    key,
    /// The string read whole was cut.
    cut,
    /// The element index `at(n)` or `at_root(n)` is present.
    at: struct { root: bool, n: u8 },
    /// A flag is set, a text was written, a counter is not 0, an index is present.
    reg: Reg,
    reg_cut: Reg,
    state: struct { reg: Reg, state: SlotState },
    match: struct { src: TextSrc, how: Match, strs: Range },
    /// A text register holds exactly the string read whole, and was not cut.
    same: Reg,
    /// The bit of the index is set: an index past 63 has none.
    bit: struct { reg: Reg, at: u16 },
    /// The path, from the root, starts with this pattern.
    under: u16,
};

pub const CondItem = union(enum) {
    atom: Atom,
    not_,
    and_,
    or_,
};

/// What a fact or a line of the account written from one text is.
pub const TextFact = enum {
    model_asked,
    effort,
    thinking,
    speed,
    model_answered,
    tier_answered,
    reply_id,
    previous_reply,
    conversation,
    stop,
    failure,
};

pub const NumFact = enum { thinking_budget, max_output, tools, reasoning_bytes };

pub const TextAccount = enum { previous_reply, conversation, client_tag };

/// The arguments of a `tool_call` fact.
pub const Call = struct {
    index: u16 = 0,
    kind: Text = .{ .lit = 0 },
    id: Text = .{ .lit = 0 },
    name: Text = .{ .lit = 0 },
    runs: RunnerExpr = .{ .lit = .unknown },
    cut: Cond = .{},
};

/// The arguments of a `tool_result` line of the program's account.
pub const AccountResult = struct {
    id: Text = .{ .lit = 0 },
    bytes: Num = .{ .lit = 0 },
    cut: Cond = .{},
};

pub const Op = union(enum) {
    /// Go on at this operation, later in the same block.
    jump: u16,
    jump_unless: struct { cond: Cond, to: u16 },
    text_add: TextWrite,
    text_set: TextWrite,
    /// A value written to a slot: a string's piece, or any other value.
    take: Reg,
    /// A value that is no string written to a slot.
    other: Reg,
    /// A write with no text, such as an object that holds the text.
    mark: Reg,
    reset: Range,
    num_add: NumWrite,
    num_set: NumWrite,
    flag: struct { reg: Reg, to: FlagSrc },
    index_count: Reg,
    temp_set: struct { reg: Reg, at: u16 },
    bit: struct { reg: Reg, on: bool, at: u16 },
    close_all: Reg,
    capture,
    fact_text: struct { kind: TextFact, src: Text },
    fact_num: struct { kind: NumFact, src: Num },
    fact_stream,
    fact_tokens: struct { kind: facts.Tokens, src: Num },
    fact_call: u16,
    fact_input: struct { at: u16, raw: bool },
    fact_end: u16,
    account_text: struct { kind: TextAccount, src: Text },
    account_messages: Num,
    account_result: u16,
    declare: struct { runs: RunnerExpr, kind: Text },
};

comptime {
    std.debug.assert(@sizeOf(Op) == 8);
}

pub const FlagSrc = enum { on, off, value };

pub const TextWrite = struct { reg: Reg, src: Text };
pub const NumWrite = struct { reg: Reg, src: Num };

pub const Pattern = struct {
    /// Matched against the path from the root, the envelope not taken off.
    root: bool = false,
    segs: Range = .{},
};

pub const Rule = struct {
    events: u8 = 0,
    pats: Range = .{},
    guard: ?Cond = null,
    body: Range = .{},
};

pub const ArmWhen = enum {
    absent,
    one,
    any,

    pub const is = Same(ArmWhen).is;
};

pub const Arm = struct {
    when: ArmWhen = .any,
    how: ?Match = null,
    strs: Range = .{},
    guard: ?Cond = null,
    result: RunnerExpr = .{ .lit = .unknown },
};

pub const Table = struct {
    src: ?TextSrc = null,
    arms: Range = .{},
    name: Str = 0,
};

pub const SideProgram = struct {
    present: bool = false,
    /// The key whose object holds what is read at the root, when the path starts with it.
    envelope: Key = 0,
    /// The text register `whole` reads a string into.
    scratch: Reg = 0,
    twice: u128 = 0,
    regs: Range = .{},
    tables: Range = .{},
    /// Where a declared tool takes its name, and the registers it resets.
    declare_name: ?Reg = null,
    declare_reset: Range = .{},
    rules: Range = .{},
    raw: Range = .{},
    doc_end: Range = .{},
    body_end: Range = .{},
    pool: u16 = 0,
};

/// How a body comes: the decoders' three framings of JSON documents, and the wire readers.
pub const Framing = enum {
    json,
    events,
    messages,
    git_pktline,
    form_urlencoded,
    jwt_claim,

    pub fn of(f: decoders.Framing) Framing {
        return switch (f) {
            .json => .json,
            .events => .events,
            .messages => .messages,
        };
    }

    /// Whether a wire reader reads it, in place of JSON's tokenizer.
    pub fn wire(f: Framing) bool {
        return switch (f) {
            .json, .events, .messages => false,
            .git_pktline, .form_urlencoded, .jwt_claim => true,
        };
    }
};

pub const Framings = struct {
    json: bool = false,
    events: bool = false,
    messages: bool = false,
    /// The wire readers: a body that is no JSON, read as the events of one JSON document.
    git_pktline: bool = false,
    form_urlencoded: bool = false,
    jwt_claim: bool = false,

    pub fn has(f: Framings, framing: Framing) bool {
        return switch (framing) {
            .json => f.json,
            .events => f.events,
            .messages => f.messages,
            .git_pktline => f.git_pktline,
            .form_urlencoded => f.form_urlencoded,
            .jwt_claim => f.jwt_claim,
        };
    }

    pub fn set(f: *Framings, framing: Framing) void {
        switch (framing) {
            .json => f.json = true,
            .events => f.events = true,
            .messages => f.messages = true,
            .git_pktline => f.git_pktline = true,
            .form_urlencoded => f.form_urlencoded = true,
            .jwt_claim => f.jwt_claim = true,
        }
    }
};

pub const Program = struct {
    name: Str = 0,
    route_ends: Range = .{},
    /// The model a path names, between the last `model_from` and the last `model_to` after it.
    model_from: ?Str = null,
    model_to: ?Str = null,
    framings: Framings = .{},
    request: SideProgram = .{},
    reply: SideProgram = .{},

    keys: [keys_max + 1]Str = @splat(0),
    n_keys: u16 = 1,
    regs: [regs_max]RegDecl = @splat(.{}),
    n_regs: u16 = 0,
    ops: [ops_max]Op = @splat(.capture),
    n_ops: u16 = 0,
    conds: [cond_items_max]CondItem = @splat(.not_),
    n_conds: u16 = 0,
    str_bytes: [string_bytes_max]u8 = @splat(0),
    n_str_bytes: u16 = 0,
    strs: [strings_max]struct { off: u16, len: u16 } = @splat(.{ .off = 0, .len = 0 }),
    n_strs: u16 = 0,
    rules: [rules_max]Rule = @splat(.{}),
    n_rules: u16 = 0,
    patterns: [patterns_max]Pattern = @splat(.{}),
    n_patterns: u16 = 0,
    segments: [segments_max]u128 = @splat(0),
    n_segments: u16 = 0,
    tables: [tables_max]Table = @splat(.{}),
    n_tables: u16 = 0,
    arms: [arms_max]Arm = @splat(.{}),
    n_arms: u16 = 0,
    resets: [resets_max]Reg = @splat(0),
    n_resets: u16 = 0,
    indexes: [indexes_max]IndexExpr = @splat(.{}),
    n_indexes: u16 = 0,
    calls: [calls_max]Call = @splat(.{}),
    n_calls: u16 = 0,
    results: [results_max]AccountResult = @splat(.{}),
    n_results: u16 = 0,
    nums: [nums_max]u64 = @splat(0),
    n_nums: u16 = 0,

    /// Clears the program's header and table lengths without zeroing unused array slots.
    pub fn reset(p: *Program) void {
        p.name = 0;
        p.route_ends = .{};
        p.model_from = null;
        p.model_to = null;
        p.framings = .{};
        p.request = .{};
        p.reply = .{};
        p.keys[0] = 0;
        p.n_keys = 1;
        p.n_regs = 0;
        p.n_ops = 0;
        p.n_conds = 0;
        p.n_str_bytes = 0;
        p.n_strs = 0;
        p.n_rules = 0;
        p.n_patterns = 0;
        p.n_segments = 0;
        p.n_tables = 0;
        p.n_arms = 0;
        p.n_resets = 0;
        p.n_indexes = 0;
        p.n_calls = 0;
        p.n_results = 0;
        p.n_nums = 0;
    }

    pub fn str(p: *const Program, s: Str) []const u8 {
        const e = p.strs[s];
        return p.str_bytes[e.off..][0..e.len];
    }

    pub fn keyText(p: *const Program, k: Key) []const u8 {
        return p.str(p.keys[k]);
    }

    pub fn side(p: *const Program, s: facts.Side) *const SideProgram {
        return switch (s) {
            .request => &p.request,
            .reply => &p.reply,
        };
    }

    /// The format's name, as the record writes it.
    pub fn formatName(p: *const Program) []const u8 {
        return p.str(p.name);
    }

    /// Whether a request's path, without its query, is one this program reads.
    pub fn routes(p: *const Program, path: []const u8) bool {
        for (p.route_ends.from..p.route_ends.end()) |s| {
            if (std.mem.endsWith(u8, path, p.str(@intCast(s)))) return true;
        }
        return false;
    }

    /// The model the path names, for a program that reads it there.
    pub fn modelInPath(p: *const Program, path: []const u8) ?[]const u8 {
        const from = p.model_from orelse return null;
        const to = p.model_to orelse return null;
        const end = std.mem.findLast(u8, path, p.str(to)) orelse return null;
        const marker = p.str(from);
        const start = std.mem.findLast(u8, path[0..end], marker) orelse return null;
        const model = path[start + marker.len .. end];
        return if (model.len == 0) null else model;
    }
};

pub const VerifyError = error{
    /// A jump that goes back, or past the end of its block.
    BackwardJump,
    /// An index into one of the program's arrays past what it holds.
    OutOfBounds,
    /// A register used as a kind it is not.
    WrongRegister,
    /// A register of one side named by the other.
    OtherSide,
    /// An operation or a condition that reads what one of the events its block runs on does not
    /// give: a container's kind, a string's piece, a number, a boolean, raw bytes, or a `capture`
    /// on anything but the beginning of a container.
    WrongEvent,
    /// A text written from itself.
    Alias,
    /// A condition that leaves its stack empty, or holds more than one value at its end, or
    /// needs a deeper stack than `stack_max`.
    BadCondition,
    /// A table of choices that names a table after it, or itself.
    TableCycle,
    /// A table whose last arm is not `else -> unknown`, an arm that matches a text in a table
    /// that reads none, or a table of the request that reads a text instead of a slot.
    FailOpen,
    /// One event could cost more than `steps_max` steps, or more than `work_max` bytes.
    TooManySteps,
    /// A text matched against strings longer than `match_lit_max`, or holding more than
    /// `match_src_max` bytes.
    MatchTooLong,
    /// The text registers of a side hold more than `pool_max` bytes, or overlap.
    PoolTooLarge,
    /// An index tried in turn that may end with nothing present.
    IndexMayBeAbsent,
    /// A key id past the keys the program holds.
    BadKey,
    /// The request and the reply share a register, a rule or a table.
    SidesOverlap,
};

/// What a side's code is checked against: the side, the events the block runs on, and what the
/// block costs so far.
const Check = struct {
    p: *const Program,
    s: *const SideProgram,
    which: facts.Side,
    /// A rule's events, `raw_bit` for `on raw`, 0 for the end of a document or of a body and for
    /// a table arm at document or body end. Null checks a declaration without a caller.
    mask: ?u8,
    steps: usize = 0,
    work: usize = 0,

    /// Every event the block runs on is one of `allowed`, and it runs on one at least.
    fn only(c: *const Check, allowed: u8) VerifyError!void {
        const mask = c.mask orelse return;
        if (mask == 0 or mask & ~allowed != 0) return error.WrongEvent;
    }

    fn reg(c: *const Check, r: Reg) VerifyError!RegKind {
        if (r >= c.p.n_regs) return error.OutOfBounds;
        if (r < c.s.regs.from or r >= c.s.regs.end()) return error.OtherSide;
        return c.p.regs[r].kind;
    }

    fn regOf(c: *const Check, r: Reg, want: RegKind) VerifyError!void {
        if (!(try c.reg(r)).is(want)) return error.WrongRegister;
    }

    fn text(c: *const Check, r: Reg) VerifyError!void {
        if (!(try c.reg(r)).holdsText()) return error.WrongRegister;
    }

    fn capOf(c: *const Check, r: Reg) usize {
        return c.p.regs[r].cap;
    }
};

/// Checks that a program is one the evaluator may follow: every index within its arrays, every
/// register used as its kind and by its own side, every operation and condition reading only
/// what its events give, every jump forward within its block, every table acyclic and failing
/// closed, and each event's steps and bytes and each stream's memory within their bounds.
pub fn verify(p: *const Program) VerifyError!void {
    _ = try worstSteps(p);
}

/// The part of a program its check is at: where the check stopped, when it refuses.
pub const Place = struct {
    part: union(enum) { whole, rule: u16, table: u16, raw, doc_end, body_end } = .whole,
};

/// `verify`, with the part that was refused in `place`.
pub fn verifyPlaced(p: *const Program, place: *Place) VerifyError!void {
    _ = try worstStepsPlaced(p, place);
}

/// The most steps one event of either side may cost, for a program `verify` accepts.
pub fn worstSteps(p: *const Program) VerifyError!usize {
    var place: Place = .{};
    return worstStepsPlaced(p, &place);
}

fn worstStepsPlaced(p: *const Program, place: *Place) VerifyError!usize {
    try verifyTables(p);
    try verifyApart(p);
    const a = try verifySide(p, &p.request, .request, place);
    const b = try verifySide(p, &p.reply, .reply, place);
    return @max(a.steps, b.steps);
}

fn verifyTables(p: *const Program) VerifyError!void {
    if (p.n_keys == 0 or p.n_keys > keys_max + 1) return error.OutOfBounds;
    if (p.n_regs > regs_max or p.n_ops > ops_max or p.n_conds > cond_items_max or p.n_strs > strings_max or
        p.n_rules > rules_max or p.n_patterns > patterns_max or p.n_segments > segments_max or p.n_tables > tables_max or
        p.n_arms > arms_max or p.n_resets > resets_max or p.n_indexes > indexes_max or p.n_calls > calls_max or
        p.n_results > results_max or p.n_nums > nums_max or p.n_str_bytes > string_bytes_max) return error.OutOfBounds;
    for (p.strs[0..p.n_strs]) |s| {
        if (@as(usize, s.off) + s.len > p.n_str_bytes) return error.OutOfBounds;
    }
    for (p.keys[0..p.n_keys]) |k| try strIn(p, k);
    try strIn(p, p.name);
    try rangeIn(p.route_ends, p.n_strs);
    if (p.model_from) |s| try strIn(p, s);
    if (p.model_to) |s| try strIn(p, s);
    for (p.regs[0..p.n_regs]) |r| {
        try strIn(p, r.name);
        if (r.kind.holdsText() and @as(usize, r.off) + r.cap > pool_max) return error.PoolTooLarge;
    }
    for (p.patterns[0..p.n_patterns]) |pat| {
        try rangeIn(pat.segs, p.n_segments);
        if (pat.segs.n == 0 or pat.segs.n > segments_per_pattern) return error.OutOfBounds;
    }
    for (p.indexes[0..p.n_indexes]) |ix| {
        if (ix.n == 0 or ix.n > sources_max) return error.OutOfBounds;
    }
    for (p.tables[0..p.n_tables]) |t| {
        try strIn(p, t.name);
        try rangeIn(t.arms, p.n_arms);
    }
    for (p.arms[0..p.n_arms]) |arm| try rangeIn(arm.strs, p.n_strs);
}

/// The request and the reply each hold their own registers, rules and tables.
fn verifyApart(p: *const Program) VerifyError!void {
    const pairs = [_][2]Range{
        .{ p.request.regs, p.reply.regs },
        .{ p.request.rules, p.reply.rules },
        .{ p.request.tables, p.reply.tables },
    };
    if (p.request.present and p.reply.present) {
        for (pairs) |pair| {
            const a = pair[0];
            const b = pair[1];
            if (a.n == 0 or b.n == 0) continue;
            if (a.from < b.end() and b.from < a.end()) return error.SidesOverlap;
        }
    }
    if ((!p.request.present and p.request.tables.n != 0) or (!p.reply.present and p.reply.tables.n != 0) or
        @as(usize, p.request.tables.n) + p.reply.tables.n != p.n_tables) return error.OtherSide;
}

fn strIn(p: *const Program, s: Str) VerifyError!void {
    if (s >= p.n_strs) return error.OutOfBounds;
}

fn rangeIn(r: Range, n: u16) VerifyError!void {
    if (r.end() > n) return error.OutOfBounds;
}

fn checkText(c: *Check, t: Text) VerifyError!void {
    switch (t) {
        .reg => |r| {
            try c.text(r);
            c.work += c.capOf(r);
        },
        .lit => |s| {
            try strIn(c.p, s);
            c.work += c.p.strs[s].len;
        },
        .whole => c.work += c.capOf(c.s.scratch),
        .piece => {
            try c.only(Event.string.bit());
            c.work += 1;
        },
        .key => c.work += key_text_max,
    }
}

/// A text matched against strings: its bytes, which bound what a match reads.
fn checkTextSrc(c: *const Check, t: TextSrc) VerifyError!usize {
    return switch (t) {
        .reg => |r| blk: {
            try c.text(r);
            break :blk c.capOf(r);
        },
        .whole => c.capOf(c.s.scratch),
        .key => key_text_max,
    };
}

fn checkNum(c: *Check, n: Num) VerifyError!void {
    switch (n) {
        .reg => |r| try c.regOf(r, .counter),
        .wide => |at| if (at >= c.p.n_nums) return error.OutOfBounds,
        .len => if (c.mask != raw_bit) try c.only(Event.string.bit()),
        .count => try c.only(Event.number.bit()),
        .lit, .declared => {},
    }
    c.work += 1;
}

fn checkIndex(c: *Check, at: u16) VerifyError!void {
    if (at >= c.p.n_indexes) return error.OutOfBounds;
    const ix = c.p.indexes[at];
    for (ix.sources[0..ix.n], 0..) |src, i| {
        const total = switch (src) {
            .reg => |r| switch (try c.reg(r)) {
                .temp, .counter => true,
                .index => false,
                .flag, .text, .slot, .bits => return error.WrongRegister,
            },
            .at, .at_root => false,
            .lit => true,
        };
        if (i + 1 == ix.n and !total) return error.IndexMayBeAbsent;
    }
    c.work += ix.n;
}

/// The bytes matching `src` against `strs` reads at most.
fn matchWork(c: *const Check, src_bytes: usize, how: Match, strs: Range) VerifyError!usize {
    if (src_bytes > match_src_max) return error.MatchTooLong;
    if (strs.n == 0) return error.OutOfBounds;
    var work: usize = 0;
    for (strs.from..strs.end()) |s| {
        const len = c.p.strs[s].len;
        if (len > match_lit_max) return error.MatchTooLong;
        work += switch (how) {
            // A search may compare at every byte and initialize the standard library's skip table.
            .contains_ci => src_bytes * @max(len, 1) + src_bytes + len + 256 * @sizeOf(usize),
            .eq, .starts, .ends, .versioned, .starts_ci, .ends_ci, .basename_starts_ci => src_bytes + len,
        };
    }
    return work;
}

fn checkCond(c: *Check, cond: Cond) VerifyError!void {
    if (@as(usize, cond.from) + cond.n > c.p.n_conds or cond.n == 0) return error.BadCondition;
    var depth: usize = 0;
    for (c.p.conds[cond.from..][0..cond.n]) |item| {
        c.steps += 1;
        switch (item) {
            .atom => |a| {
                try checkAtom(c, a);
                depth += 1;
                if (depth > stack_max) return error.BadCondition;
            },
            .not_ => if (depth < 1) return error.BadCondition,
            .and_, .or_ => {
                if (depth < 2) return error.BadCondition;
                depth -= 1;
            },
        }
    }
    if (depth != 1) return error.BadCondition;
}

fn checkAtom(c: *Check, a: Atom) VerifyError!void {
    c.work += 1;
    switch (a) {
        .object, .array => try c.only(Event.begin.bit() | Event.end.bit()),
        .last, .empty, .first, .base64 => try c.only(Event.string.bit()),
        .wrapped, .key, .at => {},
        .cut => _ = try c.reg(c.s.scratch),
        .reg => |r| switch (try c.reg(r)) {
            .flag, .text, .slot, .counter, .index => {},
            .temp, .bits => return error.WrongRegister,
        },
        .reg_cut => |r| try c.text(r),
        .state => |s| try c.text(s.reg),
        .match => |m| {
            try rangeIn(m.strs, c.p.n_strs);
            c.work += try matchWork(c, try checkTextSrc(c, m.src), m.how, m.strs);
        },
        .same => |r| {
            try c.text(r);
            if (c.capOf(r) > match_src_max or c.capOf(c.s.scratch) > match_src_max) return error.MatchTooLong;
            c.work += c.capOf(r) + c.capOf(c.s.scratch);
        },
        .bit => |b| {
            try c.regOf(b.reg, .bits);
            try checkIndex(c, b.at);
        },
        .under => |u| {
            if (u >= c.p.n_patterns) return error.OutOfBounds;
            c.work += c.p.patterns[u].segs.n;
        },
    }
}

/// Checks a table of choices and every table it leads to, for the side that uses it, and counts
/// what evaluating them may cost.
fn checkRunner(c: *Check, r: RunnerExpr) VerifyError!void {
    const first = switch (r) {
        .lit => return,
        .table => |t| t,
    };
    if (first >= c.p.n_tables) return error.OutOfBounds;
    try rangeIn(c.s.tables, c.p.n_tables);
    // The tables to check, one bit each: a table leads only to tables before it.
    var todo: u64 = @as(u64, 1) << @intCast(first);
    var t: usize = first + 1;
    while (t > 0) {
        t -= 1;
        if (todo & (@as(u64, 1) << @intCast(t)) == 0) continue;
        todo |= try checkTable(c, t);
    }
}

fn checkTable(c: *Check, t: usize) VerifyError!u64 {
    if (t < c.s.tables.from or t >= c.s.tables.end()) return error.OtherSide;
    const table = c.p.tables[t];
    if (table.arms.n == 0) return error.FailOpen;
    // The string read whole is there to choose by only where a string is read.
    if (table.src) |src| switch (src) {
        .whole => try c.only(Event.string.bit()),
        .reg, .key => {},
    };
    const src_bytes: usize = if (table.src) |src| try checkTextSrc(c, src) else 0;
    if (table.src) |src| switch (src) {
        // A request's table reads a slot, which a key written twice, a value that is no
        // string or a text cut makes unclear: never a text, whose pieces are joined.
        .reg => |reg| switch (c.which) {
            .request => if (!c.p.regs[reg].kind.is(.slot)) return error.FailOpen,
            .reply => {},
        },
        .whole, .key => {},
    };
    var follows: u64 = 0;
    for (c.p.arms[table.arms.from..table.arms.end()], 0..) |arm, ai| {
        c.steps += 1;
        if (table.src == null and (arm.how != null or !arm.when.is(.any))) return error.FailOpen;
        // An arm that holds for anything before the last makes `else` unreachable.
        const holds_always = arm.how == null and arm.guard == null and arm.when.is(.any);
        if (holds_always and ai + 1 != table.arms.n) return error.FailOpen;
        if (arm.how) |how| c.work += try matchWork(c, src_bytes, how, arm.strs);
        if (arm.guard) |g| try checkCond(c, g);
        switch (arm.result) {
            .lit => {},
            .table => |next| {
                if (next >= t) return error.TableCycle;
                if (next < c.s.tables.from) return error.OtherSide;
                follows |= @as(u64, 1) << @intCast(next);
            },
        }
        if (ai + 1 == table.arms.n) {
            const fails_closed = holds_always and switch (arm.result) {
                .lit => |lit| switch (lit) {
                    .unknown => true,
                    .program, .provider => false,
                },
                .table => false,
            };
            if (!fails_closed) return error.FailOpen;
        }
    }
    return follows;
}

fn checkTextWrite(c: *Check, w: TextWrite) VerifyError!void {
    try c.regOf(w.reg, .text);
    switch (w.src) {
        .reg => |from| if (from == w.reg) return error.Alias,
        .whole => if (w.reg == c.s.scratch) return error.Alias,
        .lit, .piece, .key => {},
    }
    try checkText(c, w.src);
    c.work += c.capOf(w.reg);
}

fn checkResets(c: *Check, r: Range) VerifyError!void {
    try rangeIn(r, c.p.n_resets);
    for (c.p.resets[r.from..r.end()]) |reg| {
        _ = try c.reg(reg);
        c.work += 1;
    }
}

/// Checks the operations of a block, counting their steps and bytes as if every one ran.
fn checkBlock(c: *Check, b: Range) VerifyError!void {
    const p = c.p;
    if (b.end() > p.n_ops) return error.OutOfBounds;
    for (p.ops[b.from..b.end()], b.from..) |op, pc| {
        c.steps += 1;
        switch (op) {
            .jump => |to| if (to <= pc or to > b.end()) return error.BackwardJump,
            .jump_unless => |j| {
                if (j.to <= pc or j.to > b.end()) return error.BackwardJump;
                try checkCond(c, j.cond);
            },
            .text_add, .text_set => |w| try checkTextWrite(c, w),
            .take, .other, .mark => |r| {
                try c.only(value_events);
                try c.regOf(r, .slot);
                c.work += c.capOf(r);
            },
            .reset => |r| try checkResets(c, r),
            .num_add, .num_set => |n| {
                try c.regOf(n.reg, .counter);
                try checkNum(c, n.src);
            },
            .flag => |f| {
                try c.regOf(f.reg, .flag);
                switch (f.to) {
                    .value => try c.only(Event.bool.bit()),
                    .on, .off => {},
                }
            },
            .index_count => |r| {
                try c.only(Event.number.bit());
                try c.regOf(r, .index);
            },
            .temp_set => |t| {
                try c.regOf(t.reg, .temp);
                try checkIndex(c, t.at);
            },
            .bit => |b2| {
                try c.regOf(b2.reg, .bits);
                try checkIndex(c, b2.at);
            },
            .close_all => |r| {
                try c.regOf(r, .bits);
                c.steps += close_all_steps;
                c.work += close_all_steps;
            },
            // A container's bytes are taken from its opening byte, which only its beginning
            // knows.
            .capture => try c.only(Event.begin.bit()),
            .fact_stream => try c.only(Event.bool.bit()),
            .fact_text => |f| try checkText(c, f.src),
            .fact_num => |f| try checkNum(c, f.src),
            .fact_tokens => |f| try checkNum(c, f.src),
            .fact_call => |at| {
                if (at >= p.n_calls) return error.OutOfBounds;
                const call = p.calls[at];
                try checkIndex(c, call.index);
                try checkText(c, call.kind);
                try checkText(c, call.id);
                try checkText(c, call.name);
                try checkRunner(c, call.runs);
                try checkCond(c, call.cut);
            },
            .fact_input => |f| {
                if (f.raw) {
                    if (c.mask != raw_bit) return error.WrongEvent;
                } else try c.only(Event.string.bit());
                try checkIndex(c, f.at);
            },
            .fact_end => |at| try checkIndex(c, at),
            .account_text => |a| try checkText(c, a.src),
            .account_messages => |n| try checkNum(c, n),
            .account_result => |at| {
                if (at >= p.n_results) return error.OutOfBounds;
                const a = p.results[at];
                try checkText(c, a.id);
                try checkNum(c, a.bytes);
                try checkCond(c, a.cut);
            },
            .declare => |d| {
                const name = c.s.declare_name orelse return error.WrongRegister;
                try checkRunner(c, d.runs);
                try checkText(c, d.kind);
                c.work += c.capOf(name);
                try checkResets(c, c.s.declare_reset);
            },
        }
    }
}

const Cost = struct { steps: usize = 0, work: usize = 0 };

fn verifySide(p: *const Program, s: *const SideProgram, which: facts.Side, place: *Place) VerifyError!Cost {
    if (!s.present) return .{};
    place.* = .{};
    if (s.envelope >= p.n_keys) return error.BadKey;
    try rangeIn(s.regs, p.n_regs);
    var base: Check = .{ .p = p, .s = s, .which = which, .mask = 0 };
    try base.regOf(s.scratch, .text);
    if (s.declare_name) |r| try base.regOf(r, .text);
    try checkResets(&base, s.declare_reset);
    try rangeIn(s.tables, p.n_tables);
    for (s.tables.from..s.tables.end()) |t| {
        var declaration = base;
        declaration.mask = null;
        place.part = .{ .table = @intCast(t) };
        _ = try checkTable(&declaration, t);
    }
    place.part = .whole;
    // The twice mask names only keys the program holds, and never `unknown`.
    if (s.twice & 1 != 0) return error.BadKey;
    if (p.n_keys <= 127 and (s.twice >> @intCast(p.n_keys)) != 0) return error.BadKey;
    // The text registers of the side fit the pool, each in its own bytes.
    var end: usize = 0;
    for (p.regs[s.regs.from..s.regs.end()]) |r| {
        if (!r.kind.holdsText()) continue;
        if (r.off != end) return error.PoolTooLarge;
        end += r.cap;
    }
    if (end > pool_max or end != s.pool) return error.PoolTooLarge;
    try rangeIn(s.rules, p.n_rules);
    // The rules tried for one event: each pattern checked and each guard evaluated, and the
    // longest body run whole.
    var tried: [6]Cost = @splat(.{});
    var body: [6]Cost = @splat(.{});
    for (p.rules[s.rules.from..s.rules.end()], s.rules.from..) |rule, ri| {
        place.part = .{ .rule = @intCast(ri) };
        try rangeIn(rule.pats, p.n_patterns);
        if (rule.pats.n == 0) return error.OutOfBounds;
        const mask = rule.events & value_events;
        if (mask == 0) return error.WrongEvent;
        var c: Check = .{ .p = p, .s = s, .which = which, .mask = mask };
        for (p.patterns[rule.pats.from..rule.pats.end()]) |pat| {
            c.steps += 1;
            c.work += pat.segs.n;
        }
        if (rule.guard) |g| try checkCond(&c, g);
        var b: Check = .{ .p = p, .s = s, .which = which, .mask = mask };
        try checkBlock(&b, rule.body);
        for (0..6) |e| {
            if (mask & (@as(u8, 1) << @intCast(e)) == 0) continue;
            tried[e].steps += c.steps;
            tried[e].work += c.work;
            body[e].steps = @max(body[e].steps, b.steps);
            body[e].work = @max(body[e].work, b.work);
            // Costs only grow from one rule to the next: the rule that goes past the bound is
            // the one refused.
            try withinBounds(.{ .steps = tried[e].steps + body[e].steps, .work = tried[e].work + body[e].work });
        }
    }
    var worst: Cost = .{};
    for (tried, body) |t, b| {
        worst.steps = @max(worst.steps, t.steps + b.steps);
        worst.work = @max(worst.work, t.work + b.work);
    }
    const blocks = [_]struct { Range, u8, Place }{
        .{ s.raw, raw_bit, .{ .part = .raw } },
        .{ s.doc_end, 0, .{ .part = .doc_end } },
        .{ s.body_end, 0, .{ .part = .body_end } },
    };
    for (blocks) |blk| {
        place.* = blk[2];
        var c: Check = .{ .p = p, .s = s, .which = which, .mask = blk[1] };
        try checkBlock(&c, blk[0]);
        try withinBounds(.{ .steps = c.steps, .work = c.work });
        worst.steps = @max(worst.steps, c.steps);
        worst.work = @max(worst.work, c.work);
    }
    try withinBounds(worst);
    return worst;
}

/// Refuses what costs one event more than it may.
fn withinBounds(cost: Cost) VerifyError!void {
    if (cost.steps > steps_max or cost.work > work_max) return error.TooManySteps;
}
