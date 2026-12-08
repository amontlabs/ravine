//! Follows a compiled reading map (`program.zig`) over one side of a call, as its bytes arrive.
//!
//! The walker (`walk.zig`) tells each value with its path. For each value the rules of the side
//! are tried in order, and the first whose event, path and guard match runs its operations: a
//! straight list with jumps forward only, so it ends after at most the steps `verify` counted. A
//! raw piece of a value taken as written, the end of a document and the end of the body each run
//! a block of their own.
//!
//! What a stream holds is `State`: a fixed array of registers and a fixed pool of text bytes,
//! named by index, never by pointer. Nothing is allocated, and nothing held grows with what is
//! read.

const std = @import("std");
const json = @import("../json.zig");
const facts = @import("../facts.zig");
const tools = @import("../tools.zig");
const program = @import("program.zig");
const rwalk = @import("walk.zig");

const Program = program.Program;
const SideProgram = program.SideProgram;
const Reg = program.Reg;

/// One register's value: what each kind keeps, in one place.
pub const RegState = struct {
    /// A counter, a temp, the bits, or a present index.
    n: u64 = 0,
    /// The bytes of a text kept in the pool.
    len: u16 = 0,
    /// Values written to a slot, held at 255.
    writes: u8 = 0,
    set: bool = false,
    cut: bool = false,
    other: bool = false,
    on: bool = false,
};

/// Everything one stream holds of a map's reading, besides the walker.
pub const State = struct {
    regs: [program.regs_max]RegState = @splat(.{}),
    pool: [program.pool_max]u8 = undefined,
    /// The tools the document under way turns on, and those of the whole body.
    declared_now: tools.Count = .{},
    declared: tools.Count = .{},
};

/// What the event being read is, for the operations that take it.
const Ctx = struct {
    /// The value event being read; null for raw bytes and the ends of a document or a body.
    event: ?program.Event = null,
    piece: json.Piece = .{ .bytes = "", .last = false },
    /// The piece is the string's first.
    first: bool = false,
    number: []const u8 = "",
    boolean: bool = false,
    container: rwalk.Container = .object,
    raw: []const u8 = "",
    full: []const rwalk.Key = &.{},
    nested: usize = 0,
};

/// Reads one side of a call with `prog`. `Sink` has `fact(facts.Fact)` and
/// `account(facts.Account)`.
pub fn Reader(comptime Sink: type) type {
    return struct {
        prog: *const Program,
        side: *const SideProgram,
        sink: *Sink,
        w: W,
        st: State,
        /// Whether a string's pieces are under way, so that the next piece is not its first.
        in_string: bool = false,
        /// A string is complete only if the scratch received each piece once in order.
        string_piece_idx: u64 = 0,
        scratch_next_piece: u64 = 0,
        scratch_ok: bool = false,

        const Self = @This();
        pub const W = rwalk.Walker(Self);

        /// Sets the reader up in place: it holds pointers to itself and must not move after.
        pub fn init(self: *Self, prog: *const Program, side: facts.Side, sink: *Sink) void {
            self.prog = prog;
            self.side = prog.side(side);
            self.sink = sink;
            self.st = .{};
            self.in_string = false;
            self.string_piece_idx = 0;
            self.scratch_next_piece = 0;
            self.scratch_ok = false;
            self.w = W.init(self);
        }

        pub fn feed(self: *Self, bytes: []const u8) json.Error!void {
            return self.w.feed(bytes);
        }

        /// The document ended; the next bytes start another.
        pub fn end(self: *Self) json.Error!void {
            defer self.resetDocument();
            try self.w.finish();
            self.run(self.side.doc_end, .{});
        }

        /// One event of a document a wire reader gives (`git_pktline.zig`, `form_urlencoded.zig`,
        /// `jwt_claim.zig`) in place of JSON's bytes: the walker reads it as the tokenizer's.
        pub fn event(self: *Self, ev: json.Event) void {
            self.w.event(ev);
        }

        /// The document a wire reader gave ended: its end runs only when the reader read it
        /// whole.
        pub fn endEvents(self: *Self, whole: bool) void {
            defer self.resetDocument();
            if (whole) self.run(self.side.doc_end, .{});
        }

        /// Nothing more comes of this body.
        pub fn finish(self: *Self) void {
            self.run(self.side.body_end, .{});
        }

        pub fn loneHalves(self: *const Self) u32 {
            return self.w.loneHalves();
        }

        fn resetDocument(self: *Self) void {
            self.w.reset();
            self.in_string = false;
            self.scratch_ok = false;
            const s = self.side;
            for (s.regs.from..s.regs.end()) |r| {
                switch (self.prog.regs[r].life) {
                    .doc => self.st.regs[r] = .{},
                    .body => {},
                }
            }
            self.st.regs[s.scratch] = .{};
            self.st.declared_now = .{};
        }

        // What the walker calls.

        pub fn keyOf(self: *Self, text: []const u8) rwalk.Key {
            const p = self.prog;
            for (1..p.n_keys) |k| {
                if (std.mem.eql(u8, p.keyText(@intCast(k)), text)) return @intCast(k);
            }
            return 0;
        }

        pub fn twice(self: *Self, key: rwalk.Key) void {
            if (self.side.twice & (@as(u128, 1) << @intCast(key & 127)) != 0) {
                self.sink.fact(.{ .twice = self.prog.keyText(key) });
            }
        }

        pub fn raw(self: *Self, bytes: []const u8) void {
            self.run(self.side.raw, .{ .raw = bytes });
        }

        pub fn value(self: *Self, w: *W, v: rwalk.Value) void {
            const full = w.path();
            const env = self.side.envelope;
            const nested: usize = if (env != 0 and full.len > 0 and full[0] == env) 1 else 0;
            var ctx: Ctx = .{ .full = full, .nested = nested };
            const ev: program.Event = switch (v) {
                .begin => |c| blk: {
                    ctx.container = c;
                    break :blk .begin;
                },
                .end => |c| blk: {
                    ctx.container = c;
                    break :blk .end;
                },
                .string => |p| blk: {
                    ctx.piece = p;
                    ctx.first = !self.in_string;
                    self.in_string = !p.last;
                    // A string starts the scratch again, whatever an earlier string left in it.
                    if (ctx.first) {
                        self.st.regs[self.side.scratch] = .{};
                        self.string_piece_idx = 0;
                        self.scratch_next_piece = 0;
                        self.scratch_ok = true;
                    } else {
                        self.string_piece_idx +|= 1;
                        if (self.string_piece_idx == std.math.maxInt(u64)) self.scratch_ok = false;
                    }
                    break :blk .string;
                },
                .number => |n| blk: {
                    ctx.number = n;
                    break :blk .number;
                },
                .bool => |b| blk: {
                    ctx.boolean = b;
                    break :blk .bool;
                },
                .null => .null,
            };
            ctx.event = ev;
            const p = self.prog;
            const s = self.side;
            for (p.rules[s.rules.from..s.rules.end()]) |rule| {
                if (rule.events & ev.bit() == 0) continue;
                if (!self.anyPattern(rule.pats, &ctx)) continue;
                if (rule.guard) |g| {
                    if (!self.cond(g, &ctx)) continue;
                }
                self.run(rule.body, ctx);
                return;
            }
        }

        fn patternMatches(self: *const Self, pat: program.Pattern, path: []const rwalk.Key, prefix: bool) bool {
            const segs = self.prog.segments[pat.segs.from..pat.segs.end()];
            if (prefix) {
                if (path.len < segs.len) return false;
            } else if (path.len != segs.len) return false;
            for (segs, path[0..segs.len]) |mask, k| {
                if (mask & (@as(u128, 1) << @intCast(k & 127)) == 0) return false;
            }
            return true;
        }

        fn anyPattern(self: *const Self, pats: program.Range, ctx: *const Ctx) bool {
            for (self.prog.patterns[pats.from..pats.end()]) |pat| {
                const path = if (pat.root) ctx.full else ctx.full[ctx.nested..];
                if (self.patternMatches(pat, path, false)) return true;
            }
            return false;
        }

        // Registers.

        fn textOf(self: *const Self, r: Reg) []const u8 {
            const d = self.prog.regs[r];
            return self.st.pool[d.off..][0..self.st.regs[r].len];
        }

        fn textAdd(self: *Self, r: Reg, bytes: []const u8) void {
            const d = self.prog.regs[r];
            const s = &self.st.regs[r];
            s.set = true;
            const n = @min(bytes.len, d.cap - s.len);
            @memcpy(self.st.pool[d.off + s.len ..][0..n], bytes[0..n]);
            s.len += @intCast(n);
            if (n < bytes.len) s.cut = true;
        }

        fn slotState(self: *const Self, r: Reg) program.SlotState {
            const d = self.prog.regs[r];
            const s = self.st.regs[r];
            return switch (d.kind) {
                .slot => if (s.writes == 0) .absent else if (s.writes > 1 or s.other) .unclear else if (s.cut) .cut else .one,
                // A text read as a slot: absent until written, cut when it was.
                .text => if (!s.set) .absent else if (s.cut) .cut else .one,
                .counter, .flag, .index, .temp, .bits => .unclear,
            };
        }

        /// A slot's text when it holds one value kept whole; empty otherwise.
        fn slotText(self: *const Self, r: Reg) []const u8 {
            return switch (self.slotState(r)) {
                .one => self.textOf(r),
                .absent, .cut, .unclear => "",
            };
        }

        fn regText(self: *const Self, r: Reg) []const u8 {
            return switch (self.prog.regs[r].kind) {
                .slot => self.slotText(r),
                .text, .counter, .flag, .index, .temp, .bits => self.textOf(r),
            };
        }

        fn textValue(self: *const Self, t: program.Text, ctx: *const Ctx) []const u8 {
            return switch (t) {
                .reg => |r| self.regText(r),
                .lit => |s| self.prog.str(s),
                .whole => self.textOf(self.side.scratch),
                .piece => ctx.piece.bytes,
                .key => self.w.keyText() orelse "",
            };
        }

        fn numValue(self: *const Self, n: program.Num, ctx: *const Ctx) ?u64 {
            return switch (n) {
                .lit => |v| v,
                .reg => |r| self.st.regs[r].n,
                .len => if (ctx.event == null) ctx.raw.len else ctx.piece.bytes.len,
                .count => json.count(ctx.number),
                .declared => self.st.declared_now.total(),
            };
        }

        fn indexValue(self: *const Self, at: u16, ctx: *const Ctx) u32 {
            const ix = self.prog.indexes[at];
            for (ix.sources[0..ix.n]) |src| {
                const got: ?u32 = switch (src) {
                    .reg => |r| switch (self.prog.regs[r].kind) {
                        .index => if (self.st.regs[r].on) @intCast(self.st.regs[r].n) else null,
                        .temp, .counter => @intCast(@min(self.st.regs[r].n, std.math.maxInt(u32))),
                        .flag, .text, .slot, .bits => null,
                    },
                    .at => |k| self.w.indexAt(ctx.nested + k),
                    .at_root => |k| self.w.indexAt(k),
                    .lit => |v| v,
                };
                if (got) |i| return i;
            }
            // `verify` holds every index to end with a source always present.
            return 0;
        }

        fn bitOf(i: u32) ?u64 {
            if (i >= 64) return null;
            return @as(u64, 1) << @intCast(i);
        }

        // Conditions.

        fn matchOne(how: program.Match, text: []const u8, lit: []const u8, exact_cut: bool) bool {
            return switch (how) {
                .eq => !exact_cut and std.mem.eql(u8, text, lit),
                .starts => std.mem.startsWith(u8, text, lit),
                .ends => std.mem.endsWith(u8, text, lit),
                .versioned => blk: {
                    if (!std.mem.startsWith(u8, text, lit) or text.len == lit.len) break :blk false;
                    for (text[lit.len..]) |c| {
                        if (c < '0' or c > '9') break :blk false;
                    }
                    break :blk true;
                },
                .contains_ci => std.ascii.findIgnoreCase(text, lit) != null,
                .starts_ci => std.ascii.startsWithIgnoreCase(text, lit),
                .ends_ci => std.ascii.endsWithIgnoreCase(text, lit),
                .basename_starts_ci => blk: {
                    const slash = std.mem.findScalarLast(u8, text, '/');
                    const last = if (slash) |at| text[at + 1 ..] else text;
                    break :blk std.ascii.startsWithIgnoreCase(last, lit);
                },
            };
        }

        /// The text a source reads and whether it was cut, or null when it has none: a key too
        /// long to keep, or a slot in any state but `one`, which matches nothing, so that a key
        /// written twice, a value that is no string or a text cut fails closed in every match.
        fn srcText(self: *const Self, src: program.TextSrc) ?struct { []const u8, bool } {
            return switch (src) {
                .reg => |r| switch (self.prog.regs[r].kind) {
                    .slot => switch (self.slotState(r)) {
                        .one => .{ self.textOf(r), false },
                        .absent, .cut, .unclear => null,
                    },
                    .text, .counter, .flag, .index, .temp, .bits => .{ self.textOf(r), self.st.regs[r].cut },
                },
                .whole => .{ self.textOf(self.side.scratch), self.st.regs[self.side.scratch].cut },
                .key => if (self.w.keyText()) |k| .{ k, false } else null,
            };
        }

        fn matches(self: *const Self, src: program.TextSrc, how: program.Match, strs: program.Range) bool {
            const got = self.srcText(src) orelse return false;
            for (strs.from..strs.end()) |s| {
                if (matchOne(how, got[0], self.prog.str(@intCast(s)), got[1])) return true;
            }
            return false;
        }

        fn atom(self: *const Self, a: program.Atom, ctx: *const Ctx) bool {
            return switch (a) {
                .object => ctx.container.isObject(),
                .array => !ctx.container.isObject(),
                .last => ctx.piece.last,
                .first => ctx.first,
                .empty => ctx.piece.bytes.len == 0,
                .wrapped => ctx.nested == 1,
                .key => self.w.keyText() != null,
                .cut => self.st.regs[self.side.scratch].cut,
                .at => |at| self.w.indexAt(if (at.root) at.n else ctx.nested + at.n) != null,
                .reg => |r| switch (self.prog.regs[r].kind) {
                    .flag => self.st.regs[r].on,
                    .text => self.st.regs[r].set,
                    .slot => self.st.regs[r].writes > 0,
                    .counter => self.st.regs[r].n != 0,
                    .index => self.st.regs[r].on,
                    .temp, .bits => false,
                },
                .reg_cut => |r| self.st.regs[r].cut,
                .state => |s| switch (self.slotState(s.reg)) {
                    .absent => switch (s.state) {
                        .absent => true,
                        .one, .cut, .unclear => false,
                    },
                    .one => switch (s.state) {
                        .one => true,
                        .absent, .cut, .unclear => false,
                    },
                    .cut => switch (s.state) {
                        .cut => true,
                        .absent, .one, .unclear => false,
                    },
                    .unclear => switch (s.state) {
                        .unclear => true,
                        .absent, .one, .cut => false,
                    },
                },
                .match => |m| self.matches(m.src, m.how, m.strs),
                .same => |r| if (self.srcText(.{ .reg = r })) |t| !t[1] and self.wholeIsComplete(ctx) and std.mem.eql(u8, t[0], self.textOf(self.side.scratch)) else false,
                .bit => |b| if (bitOf(self.indexValue(b.at, ctx))) |bit| self.st.regs[b.reg].n & bit != 0 else false,
                .under => |u| self.patternMatches(self.prog.patterns[u], ctx.full, true),
            };
        }

        fn cond(self: *const Self, c: program.Cond, ctx: *const Ctx) bool {
            var stack: [program.stack_max]bool = undefined;
            var depth: usize = 0;
            for (self.prog.conds[c.from..][0..c.n]) |item| {
                switch (item) {
                    .atom => |a| {
                        stack[depth] = self.atom(a, ctx);
                        depth += 1;
                    },
                    .not_ => stack[depth - 1] = !stack[depth - 1],
                    .and_ => {
                        depth -= 1;
                        stack[depth - 1] = stack[depth - 1] and stack[depth];
                    },
                    .or_ => {
                        depth -= 1;
                        stack[depth - 1] = stack[depth - 1] or stack[depth];
                    },
                }
            }
            return stack[0];
        }

        // Tables of choices.

        fn armHolds(self: *const Self, table: program.Table, arm: program.Arm, ctx: *const Ctx) bool {
            if (table.src) |src| {
                const state: program.SlotState = switch (src) {
                    .reg => |r| self.slotState(r),
                    .whole => if (self.st.regs[self.side.scratch].cut) .cut else .one,
                    .key => if (self.w.keyText() == null) .unclear else .one,
                };
                switch (arm.when) {
                    .absent => switch (state) {
                        .absent => {},
                        .one, .cut, .unclear => return false,
                    },
                    .one => switch (state) {
                        .one => {},
                        .absent, .cut, .unclear => return false,
                    },
                    .any => {},
                }
                if (arm.how) |how| {
                    switch (state) {
                        .one => {},
                        .absent, .cut, .unclear => return false,
                    }
                    if (!self.matches(src, how, arm.strs)) return false;
                }
            }
            if (arm.guard) |g| {
                if (!self.cond(g, ctx)) return false;
            }
            return true;
        }

        /// Whether the scratch holds the whole string: every piece of it, from the first, and
        /// nothing cut.
        fn wholeIsComplete(self: *const Self, ctx: *const Ctx) bool {
            const ev = ctx.event orelse return false;
            return switch (ev) {
                .string => ctx.piece.last and self.scratch_ok and !self.st.regs[self.side.scratch].cut and
                    self.scratch_next_piece == self.string_piece_idx + 1,
                .begin, .end, .number, .bool, .null => false,
            };
        }

        /// Whether a table may choose by its text at all: a slot that is cut or unclear, and a
        /// string not read whole, choose nothing, whatever the arms' guards say.
        fn tableReadable(self: *const Self, table: program.Table, ctx: *const Ctx) bool {
            const src = table.src orelse return true;
            return switch (src) {
                .reg => |r| switch (self.prog.regs[r].kind) {
                    .slot => switch (self.slotState(r)) {
                        .absent, .one => true,
                        .cut, .unclear => false,
                    },
                    .text, .counter, .flag, .index, .temp, .bits => true,
                },
                .whole => self.wholeIsComplete(ctx),
                .key => true,
            };
        }

        fn runner(self: *const Self, r: program.RunnerExpr, ctx: *const Ctx) tools.Runner {
            var at: usize = switch (r) {
                .lit => |lit| return lit,
                .table => |t| t,
            };
            // Each table leads only to tables before it (`verify`), so this ends.
            var left: usize = self.prog.n_tables;
            while (left > 0) : (left -= 1) {
                const table = self.prog.tables[at];
                if (!self.tableReadable(table, ctx)) return .unknown;
                const result = for (self.prog.arms[table.arms.from..table.arms.end()]) |arm| {
                    if (self.armHolds(table, arm, ctx)) break arm.result;
                } else return .unknown;
                switch (result) {
                    .lit => |lit| return lit,
                    .table => |next| at = next,
                }
            }
            return .unknown;
        }

        // Operations.

        fn run(self: *Self, block: program.Range, ctx_in: Ctx) void {
            const ctx = &ctx_in;
            const p = self.prog;
            var pc: usize = block.from;
            const stop = block.end();
            while (pc < stop) {
                const op = p.ops[pc];
                pc += 1;
                switch (op) {
                    .jump => |to| pc = to,
                    .jump_unless => |j| if (!self.cond(j.cond, ctx)) {
                        pc = j.to;
                    },
                    .text_add => |t| {
                        if (t.reg == self.side.scratch) {
                            switch (t.src) {
                                .piece => {
                                    if (!self.scratch_ok or self.scratch_next_piece != self.string_piece_idx) {
                                        self.scratch_ok = false;
                                        continue;
                                    }
                                    self.scratch_next_piece = self.string_piece_idx + 1;
                                },
                                .reg, .lit, .whole, .key => self.scratch_ok = false,
                            }
                        }
                        self.textAdd(t.reg, self.textValue(t.src, ctx));
                    },
                    .text_set => |t| {
                        const src = self.textValue(t.src, ctx);
                        if (t.reg == self.side.scratch) self.scratch_ok = false;
                        self.st.regs[t.reg] = .{};
                        self.textAdd(t.reg, src);
                    },
                    .take => |r| switch (self.kindOfEvent(ctx)) {
                        .piece => self.slotPiece(r, ctx.piece),
                        .other => self.slotOther(r),
                    },
                    .other => |r| self.slotOther(r),
                    .mark => |r| self.st.regs[r].writes +|= 1,
                    .reset => |range| for (p.resets[range.from..range.end()]) |r| {
                        if (r == self.side.scratch) self.scratch_ok = false;
                        self.st.regs[r] = .{};
                    },
                    .num_add => |n| if (self.numValue(n.src, ctx)) |v| {
                        self.st.regs[n.reg].n +|= v;
                    },
                    .num_set => |n| if (self.numValue(n.src, ctx)) |v| {
                        self.st.regs[n.reg].n = v;
                    },
                    .flag => |f| self.st.regs[f.reg].on = switch (f.to) {
                        .on => true,
                        .off => false,
                        .value => ctx.boolean,
                    },
                    .index_count => |r| if (json.count(ctx.number)) |n| {
                        const s = &self.st.regs[r];
                        if (std.math.cast(u32, n)) |v| {
                            s.n = v;
                            s.on = true;
                        } else {
                            s.n = 0;
                            s.on = false;
                        }
                    },
                    .temp_set => |t| self.st.regs[t.reg].n = self.indexValue(t.at, ctx),
                    .bit => |b| if (bitOf(self.indexValue(b.at, ctx))) |bit| {
                        if (b.on) self.st.regs[b.reg].n |= bit else self.st.regs[b.reg].n &= ~bit;
                    },
                    .close_all => |r| {
                        const s = &self.st.regs[r];
                        for (0..64) |i| {
                            const bit = @as(u64, 1) << @intCast(i);
                            if (s.n & bit != 0) {
                                s.n &= ~bit;
                                self.sink.fact(.{ .tool_call_end = @intCast(i) });
                            }
                        }
                    },
                    .capture => self.w.captureRaw(),
                    .fact_text => |f| {
                        const text = self.textValue(f.src, ctx);
                        self.sink.fact(switch (f.kind) {
                            .model_asked => .{ .model_asked = text },
                            .effort => .{ .effort = text },
                            .thinking => .{ .thinking = text },
                            .speed => .{ .speed = text },
                            .model_answered => .{ .model_answered = text },
                            .tier_answered => .{ .tier_answered = text },
                            .reply_id => .{ .reply_id = text },
                            .previous_reply => .{ .previous_reply = text },
                            .conversation => .{ .conversation = text },
                            .stop => .{ .stop = text },
                            .failure => .{ .failure = text },
                        });
                        // A text read whole that was cut says so, after the fact.
                        switch (f.src) {
                            .whole => if (self.st.regs[self.side.scratch].cut) self.sink.fact(.{ .cut = @tagName(f.kind) }),
                            .reg, .lit, .piece, .key => {},
                        }
                    },
                    .fact_num => |f| if (self.numValue(f.src, ctx)) |v| self.sink.fact(switch (f.kind) {
                        .thinking_budget => .{ .thinking_budget = v },
                        .max_output => .{ .max_output = v },
                        .tools => .{ .tools = v },
                        .reasoning_bytes => .{ .reasoning_bytes = v },
                    }),
                    .fact_stream => self.sink.fact(.{ .stream = ctx.boolean }),
                    .fact_tokens => |f| if (self.numValue(f.src, ctx)) |v| self.sink.fact(.{ .tokens = .{ .kind = f.kind, .n = v } }),
                    .fact_call => |c| {
                        const call = p.calls[c];
                        self.sink.fact(.{ .tool_call = .{
                            .index = self.indexValue(call.index, ctx),
                            .kind = self.textValue(call.kind, ctx),
                            .id = self.textValue(call.id, ctx),
                            .name = self.textValue(call.name, ctx),
                            .runs = self.runner(call.runs, ctx),
                            .cut = self.cond(call.cut, ctx),
                        } });
                    },
                    .fact_input => |f| {
                        const bytes = if (f.raw) ctx.raw else ctx.piece.bytes;
                        self.sink.fact(.{ .tool_input = .{ .index = self.indexValue(f.at, ctx), .bytes = bytes } });
                    },
                    .fact_end => |at| self.sink.fact(.{ .tool_call_end = self.indexValue(at, ctx) }),
                    .account_text => |a| {
                        const text = self.textValue(a.src, ctx);
                        self.sink.account(switch (a.kind) {
                            .previous_reply => .{ .previous_reply = text },
                            .conversation => .{ .conversation = text },
                            .client_tag => .{ .client_tag = text },
                        });
                        switch (a.src) {
                            .whole => if (self.st.regs[self.side.scratch].cut) self.sink.account(.{ .cut = @tagName(a.kind) }),
                            .reg, .lit, .piece, .key => {},
                        }
                    },
                    .account_messages => |n| if (self.numValue(n, ctx)) |v| self.sink.account(.{ .messages = v }),
                    .account_result => |a| self.sink.account(.{ .tool_result = .{
                        .id = self.textValue(a.id, ctx),
                        .bytes = self.numValue(a.bytes, ctx) orelse 0,
                        .cut = self.cond(a.cut, ctx),
                    } }),
                    .declare => |d| self.declare(self.runner(d.runs, ctx), self.textValue(d.kind, ctx)),
                }
            }
        }

        const EventKind = enum { piece, other };

        /// A piece of a string is written to a slot as text; every other value is no string.
        fn kindOfEvent(_: *const Self, ctx: *const Ctx) EventKind {
            const ev = ctx.event orelse return .other;
            return switch (ev) {
                .string => .piece,
                .begin, .end, .number, .bool, .null => .other,
            };
        }

        fn slotPiece(self: *Self, r: Reg, piece: json.Piece) void {
            // Two values are never joined into one: the second makes the slot unclear.
            if (self.st.regs[r].writes == 0) self.textAdd(r, piece.bytes);
            if (piece.last) self.st.regs[r].writes +|= 1;
        }

        fn slotOther(self: *Self, r: Reg) void {
            self.st.regs[r].writes +|= 1;
            self.st.regs[r].other = true;
        }

        fn declare(self: *Self, runs: tools.Runner, kind: []const u8) void {
            const s = self.side;
            const name_reg = s.declare_name orelse return;
            const index: u32 = @intCast(@min(self.st.declared_now.total(), std.math.maxInt(u32)));
            self.st.declared_now.add(runs);
            self.st.declared.add(runs);
            self.sink.fact(.{ .tool_declared = .{ .index = index, .runs = runs, .kind = kind, .name = self.textOf(name_reg), .cut = self.st.regs[name_reg].cut } });
            for (self.prog.resets[s.declare_reset.from..s.declare_reset.end()]) |r| {
                self.st.regs[r] = .{};
            }
        }
    };
}
