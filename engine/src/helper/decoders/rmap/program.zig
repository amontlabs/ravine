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
const facts = @import("../facts.zig");
const tools = @import("../tools.zig");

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
pub const calls_max = 64;
/// The most steps one event may cost: the rules tried for it, their guards and the longest body.
pub const steps_max = 256;
/// The depth of the stack a condition is evaluated on.
pub const stack_max = 16;
/// Sources tried in turn for an index (`output_index or at_root(1) or 0`).
pub const sources_max = 3;
/// What `fact tool_call_end each REG` costs: one step for each bit of the set.
pub const close_all_steps = 64;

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

/// How long a register keeps its value: until the document ends, or for the whole body.
pub const Lifetime = enum { doc, body };

pub const RegKind = enum {
    /// A `u64` that only grows, set back to 0.
    counter,
    flag,
    /// A short text kept whole up to its capacity; pieces written to it are joined, and what does
    /// not fit is cut (`facts.Text`).
    text,
    /// A text of four states (`absent`, `one`, `cut`, `unclear`): the first value written is
    /// kept, a second one or a value that is no string makes it unclear (`tools.Tool`).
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

pub const SlotState = enum { absent, one, cut, unclear };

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
    lit: u64,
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
    lit: tools.Runner,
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
    account_result: struct { id: Text, bytes: Num, cut: Cond },
    declare: struct { runs: RunnerExpr, kind: Text },
};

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

pub const ArmWhen = enum { absent, one, any };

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
    /// Where a declared tool takes its name, and the registers it resets.
    declare_name: ?Reg = null,
    declare_reset: Range = .{},
    rules: Range = .{},
    raw: Range = .{},
    doc_end: Range = .{},
    body_end: Range = .{},
    pool: u16 = 0,
};

pub const Framings = struct {
    json: bool = false,
    events: bool = false,
    messages: bool = false,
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
    indexes: [ops_max]IndexExpr = @splat(.{}),
    n_indexes: u16 = 0,
    calls: [calls_max]Call = @splat(.{}),
    n_calls: u16 = 0,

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
    /// A condition that leaves its stack empty, or holds more than one value at its end, or
    /// needs a deeper stack than `stack_max`.
    BadCondition,
    /// A table of choices that names a table after it, or itself.
    TableCycle,
    /// A table whose last arm is not `else -> unknown`.
    FailOpen,
    /// One event could cost more than `steps_max` steps.
    TooManySteps,
    /// The text registers of a side hold more than `pool_max` bytes, or overlap.
    PoolTooLarge,
    /// An index tried in turn that may end with nothing present.
    IndexMayBeAbsent,
    /// A key id past the keys the program holds.
    BadKey,
};

/// Checks that a program is one the evaluator may follow: every index within its arrays, every
/// register used as its kind, every jump forward within its block, every table acyclic and
/// failing closed, and each event's cost and each stream's memory within their bounds.
pub fn verify(p: *const Program) VerifyError!void {
    if (p.n_keys == 0 or p.n_keys > keys_max + 1) return error.OutOfBounds;
    if (p.n_regs > regs_max or p.n_ops > ops_max or p.n_conds > cond_items_max or p.n_strs > strings_max or
        p.n_rules > rules_max or p.n_patterns > patterns_max or p.n_segments > segments_max or p.n_tables > tables_max or
        p.n_arms > arms_max or p.n_resets > resets_max or p.n_indexes > ops_max or p.n_calls > calls_max or
        p.n_str_bytes > string_bytes_max) return error.OutOfBounds;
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
        // Whatever side a register is of, its bytes lie within a stream's pool.
        if (r.kind.holdsText() and @as(usize, r.off) + r.cap > pool_max) return error.PoolTooLarge;
    }
    for (p.patterns[0..p.n_patterns]) |pat| {
        try rangeIn(pat.segs, p.n_segments);
        if (pat.segs.n == 0 or pat.segs.n > segments_per_pattern) return error.OutOfBounds;
    }
    for (p.indexes[0..p.n_indexes]) |ix| try checkIndex(p, ix);
    for (p.resets[0..p.n_resets]) |r| {
        if (r >= p.n_regs) return error.OutOfBounds;
    }
    for (p.tables[0..p.n_tables], 0..) |t, ti| {
        try strIn(p, t.name);
        try rangeIn(t.arms, p.n_arms);
        if (t.arms.n == 0) return error.FailOpen;
        if (t.src) |src| try checkTextSrc(p, src);
        for (p.arms[t.arms.from..t.arms.end()], 0..) |arm, ai| {
            const is_last = ai + 1 == t.arms.n;
            if (arm.how != null) try rangeIn(arm.strs, p.n_strs);
            if (arm.guard) |g| try checkCond(p, g);
            switch (arm.result) {
                .lit => {},
                .table => |next| if (next >= ti) return error.TableCycle,
            }
            if (is_last) {
                const fails_closed = arm.how == null and arm.guard == null and switch (arm.when) {
                    .any => true,
                    .absent, .one => false,
                } and switch (arm.result) {
                    .lit => |r| switch (r) {
                        .unknown => true,
                        .program, .provider => false,
                    },
                    .table => false,
                };
                if (!fails_closed) return error.FailOpen;
            }
        }
    }
    for (p.calls[0..p.n_calls]) |c| {
        if (c.index >= p.n_indexes) return error.OutOfBounds;
        try checkText(p, c.kind);
        try checkText(p, c.id);
        try checkText(p, c.name);
        try checkRunner(p, c.runs);
        try checkCond(p, c.cut);
    }
    _ = try verifySide(p, &p.request);
    _ = try verifySide(p, &p.reply);
}

/// The most steps one event of either side may cost, for a program `verify` accepts.
pub fn worstSteps(p: *const Program) VerifyError!usize {
    return @max(try verifySide(p, &p.request), try verifySide(p, &p.reply));
}

fn strIn(p: *const Program, s: Str) VerifyError!void {
    if (s >= p.n_strs) return error.OutOfBounds;
}

fn rangeIn(r: Range, n: u16) VerifyError!void {
    if (r.end() > n) return error.OutOfBounds;
}

fn regOf(p: *const Program, r: Reg) VerifyError!RegKind {
    if (r >= p.n_regs) return error.OutOfBounds;
    return p.regs[r].kind;
}

fn needText(p: *const Program, r: Reg) VerifyError!void {
    if (!(try regOf(p, r)).holdsText()) return error.WrongRegister;
}

fn checkText(p: *const Program, t: Text) VerifyError!void {
    switch (t) {
        .reg => |r| try needText(p, r),
        .lit => |s| try strIn(p, s),
        .whole, .piece, .key => {},
    }
}

fn checkTextSrc(p: *const Program, t: TextSrc) VerifyError!void {
    switch (t) {
        .reg => |r| try needText(p, r),
        .whole, .key => {},
    }
}

fn checkNum(p: *const Program, n: Num) VerifyError!void {
    switch (n) {
        .reg => |r| switch (try regOf(p, r)) {
            .counter => {},
            .flag, .text, .slot, .index, .temp, .bits => return error.WrongRegister,
        },
        .lit, .len, .count, .declared => {},
    }
}

fn checkRunner(p: *const Program, r: RunnerExpr) VerifyError!void {
    switch (r) {
        .lit => {},
        .table => |t| if (t >= p.n_tables) return error.OutOfBounds,
    }
}

fn checkIndex(p: *const Program, ix: IndexExpr) VerifyError!void {
    if (ix.n == 0 or ix.n > sources_max) return error.OutOfBounds;
    for (ix.sources[0..ix.n], 0..) |s, i| {
        const total = switch (s) {
            .reg => |r| switch (try regOf(p, r)) {
                .temp, .counter => true,
                .index => false,
                .flag, .text, .slot, .bits => return error.WrongRegister,
            },
            .at, .at_root => false,
            .lit => true,
        };
        if (i + 1 == ix.n and !total) return error.IndexMayBeAbsent;
    }
}

fn indexIn(p: *const Program, at: u16) VerifyError!void {
    if (at >= p.n_indexes) return error.OutOfBounds;
}

/// A condition's cost in steps, once checked: one for each item.
fn checkCond(p: *const Program, c: Cond) VerifyError!void {
    if (@as(usize, c.from) + c.n > p.n_conds or c.n == 0) return error.BadCondition;
    var depth: usize = 0;
    for (p.conds[c.from..][0..c.n]) |item| {
        switch (item) {
            .atom => |a| {
                try checkAtom(p, a);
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

fn checkAtom(p: *const Program, a: Atom) VerifyError!void {
    switch (a) {
        .object, .array, .last, .empty, .wrapped, .key, .cut, .at => {},
        .reg => |r| switch (try regOf(p, r)) {
            .flag, .text, .slot, .counter, .index => {},
            .temp, .bits => return error.WrongRegister,
        },
        .reg_cut => |r| try needText(p, r),
        .state => |s| switch (try regOf(p, s.reg)) {
            .slot, .text => {},
            .counter, .flag, .index, .temp, .bits => return error.WrongRegister,
        },
        .match => |m| {
            try checkTextSrc(p, m.src);
            try rangeIn(m.strs, p.n_strs);
            if (m.strs.n == 0) return error.OutOfBounds;
        },
        .same => |r| try needText(p, r),
        .bit => |b| {
            switch (try regOf(p, b.reg)) {
                .bits => {},
                .counter, .flag, .text, .slot, .index, .temp => return error.WrongRegister,
            }
            try indexIn(p, b.at);
        },
        .under => |u| if (u >= p.n_patterns) return error.OutOfBounds,
    }
}

/// The steps a table may cost, counted high: each arm of it and of every table before it, which
/// are the only tables it can lead to, their guards included.
fn tableSteps(p: *const Program, t: u8) usize {
    var steps: usize = 0;
    for (p.tables[0 .. @as(usize, t) + 1]) |table| {
        for (p.arms[table.arms.from..table.arms.end()]) |arm| {
            steps += 1 + if (arm.guard) |g| g.n else 0;
        }
    }
    return steps;
}

fn runnerSteps(p: *const Program, r: RunnerExpr) usize {
    return switch (r) {
        .lit => 1,
        .table => |t| tableSteps(p, t),
    };
}

/// Checks the operations of a block and returns their cost in steps, every one of them run.
fn checkBlock(p: *const Program, side: *const SideProgram, b: Range) VerifyError!usize {
    if (b.end() > p.n_ops) return error.OutOfBounds;
    var steps: usize = 0;
    for (p.ops[b.from..b.end()], b.from..) |op, pc| {
        steps += 1;
        switch (op) {
            .jump => |to| if (to <= pc or to > b.end()) return error.BackwardJump,
            .jump_unless => |j| {
                if (j.to <= pc or j.to > b.end()) return error.BackwardJump;
                try checkCond(p, j.cond);
                steps += j.cond.n;
            },
            .text_add, .text_set => |t| {
                try needText(p, t.reg);
                switch (p.regs[t.reg].kind) {
                    .text => {},
                    .slot, .counter, .flag, .index, .temp, .bits => return error.WrongRegister,
                }
                try checkText(p, t.src);
            },
            .take, .other, .mark => |r| switch (try regOf(p, r)) {
                .slot => {},
                .counter, .flag, .text, .index, .temp, .bits => return error.WrongRegister,
            },
            .reset => |r| try rangeIn(r, p.n_resets),
            .num_add, .num_set => |n| {
                switch (try regOf(p, n.reg)) {
                    .counter => {},
                    .flag, .text, .slot, .index, .temp, .bits => return error.WrongRegister,
                }
                try checkNum(p, n.src);
            },
            .flag => |f| switch (try regOf(p, f.reg)) {
                .flag => {},
                .counter, .text, .slot, .index, .temp, .bits => return error.WrongRegister,
            },
            .index_count => |r| switch (try regOf(p, r)) {
                .index => {},
                .counter, .flag, .text, .slot, .temp, .bits => return error.WrongRegister,
            },
            .temp_set => |t| {
                switch (try regOf(p, t.reg)) {
                    .temp => {},
                    .counter, .flag, .text, .slot, .index, .bits => return error.WrongRegister,
                }
                try indexIn(p, t.at);
            },
            .bit => |b2| {
                switch (try regOf(p, b2.reg)) {
                    .bits => {},
                    .counter, .flag, .text, .slot, .index, .temp => return error.WrongRegister,
                }
                try indexIn(p, b2.at);
            },
            .close_all => |r| {
                switch (try regOf(p, r)) {
                    .bits => {},
                    .counter, .flag, .text, .slot, .index, .temp => return error.WrongRegister,
                }
                steps += close_all_steps;
            },
            .capture, .fact_stream => {},
            .fact_text => |f| try checkText(p, f.src),
            .fact_num => |f| try checkNum(p, f.src),
            .fact_tokens => |f| try checkNum(p, f.src),
            .fact_call => |c| {
                if (c >= p.n_calls) return error.OutOfBounds;
                const call = p.calls[c];
                steps += call.cut.n + runnerSteps(p, call.runs);
            },
            .fact_input => |f| try indexIn(p, f.at),
            .fact_end => |at| try indexIn(p, at),
            .account_text => |a| try checkText(p, a.src),
            .account_messages => |n| try checkNum(p, n),
            .account_result => |a| {
                try checkText(p, a.id);
                try checkNum(p, a.bytes);
                try checkCond(p, a.cut);
                steps += a.cut.n;
            },
            .declare => |d| {
                try checkRunner(p, d.runs);
                try checkText(p, d.kind);
                if (side.declare_name == null) return error.WrongRegister;
                steps += runnerSteps(p, d.runs);
            },
        }
    }
    return steps;
}

fn verifySide(p: *const Program, s: *const SideProgram) VerifyError!usize {
    if (!s.present) return 0;
    if (s.envelope >= p.n_keys) return error.BadKey;
    try rangeIn(s.regs, p.n_regs);
    switch (try regOf(p, s.scratch)) {
        .text => {},
        .counter, .flag, .slot, .index, .temp, .bits => return error.WrongRegister,
    }
    if (s.declare_name) |r| try needText(p, r);
    try rangeIn(s.declare_reset, p.n_resets);
    // The twice mask names only keys the program holds, and never `unknown`.
    if (s.twice & 1 != 0) return error.BadKey;
    if (p.n_keys <= 127 and (s.twice >> @intCast(p.n_keys)) != 0) return error.BadKey;
    // The text registers of the side fit the pool, each in its own bytes.
    var used: usize = 0;
    var end: usize = 0;
    for (p.regs[s.regs.from..s.regs.end()]) |r| {
        if (!r.kind.holdsText()) continue;
        if (r.off != end) return error.PoolTooLarge;
        end += r.cap;
        used += r.cap;
    }
    if (used > pool_max or used != s.pool) return error.PoolTooLarge;
    try rangeIn(s.rules, p.n_rules);
    // The rules tried for one event: each pattern checked and each guard evaluated, and the
    // longest body run whole.
    var events_steps: [6]usize = @splat(0);
    var events_body: [6]usize = @splat(0);
    for (p.rules[s.rules.from..s.rules.end()]) |rule| {
        try rangeIn(rule.pats, p.n_patterns);
        if (rule.pats.n == 0) return error.OutOfBounds;
        if (rule.guard) |g| try checkCond(p, g);
        const body = try checkBlock(p, s, rule.body);
        const tried = rule.pats.n + if (rule.guard) |g| g.n else 0;
        for (0..6) |e| {
            if (rule.events & (@as(u8, 1) << @intCast(e)) == 0) continue;
            events_steps[e] += tried;
            events_body[e] = @max(events_body[e], body);
        }
    }
    var worst: usize = 0;
    for (events_steps, events_body) |tried, body| {
        worst = @max(worst, tried + body);
    }
    for ([_]Range{ s.raw, s.doc_end, s.body_end }) |b| {
        worst = @max(worst, try checkBlock(p, s, b));
    }
    if (worst > steps_max) return error.TooManySteps;
    return worst;
}
