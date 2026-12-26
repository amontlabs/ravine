//! What the compiler and the verifier refuse, each by name: a map that is not one, a name that is
//! not declared or declared twice, a register used as another kind, more keys or more text than a
//! stream holds, a table of choices that does not fail closed, a loop through names, an event that
//! could cost more than its bound; and a compiled program broken on purpose, one field at a time,
//! that `verify` must refuse (`check-must-catch-a-fault`). Then every prefix of every shipped map,
//! and random bytes, end in a program or an error, never a crash.

const std = @import("std");
const program = @import("program.zig");
const compiler = @import("compiler.zig");
const providers = @import("providers.zig");
const why = @import("why.zig");
const testing = std.testing;
const gpa = testing.allocator;

const head =
    \\reading t
    \\route ends "/t"
    \\framing json
    \\
;

fn compileText(text: []const u8) compiler.Error!void {
    const p = gpa.create(program.Program) catch |err| switch (err) {
        error.OutOfMemory => return error.ProgramTooLarge,
    };
    defer gpa.destroy(p);
    var diag: compiler.Diag = .{};
    try compiler.compile(text, p, &diag);
}

test "a map that is not one is refused by name" {
    const Case = struct { []const u8, compiler.Error };
    const cases = [_]Case{
        .{ "", error.Syntax },
        .{ "reading", error.Syntax },
        .{ head ++ "request {", error.Syntax },
        .{ head ++ "request { on string a { whole { fact model_asked text }", error.Syntax },
        .{ head ++ "request { bogus }", error.Syntax },
        .{ head ++ "request { on string a { add x piece } }", error.UnknownName },
        .{ head ++ "request { doc text x 8 doc flag x on string a { add x piece } }", error.Duplicate },
        .{ head ++ "request { doc flag x on string a { add x piece } }", error.WrongKind },
        .{ head ++ "request { doc counter n on number a { add n len } }", error.WrongPlace },
        .{ head ++ "request { on number a { capture } }", error.WrongPlace },
        .{ head ++ "request { on string a { fact stop text } }", error.WrongPlace },
        .{ head ++ "request { scratch 8 on string a { whole { whole { } } } }", error.NestedTooDeep },
        .{ head ++ "request { on string a { fact made_up 1 } }", error.UnknownName },
        .{ head ++ "request { on string \"a\" { } }", error.Syntax },
        .{ head ++ "request { on string a. { } }", error.Syntax },
        .{ head ++ "request { on string a.(b|) { } }", error.Syntax },
        .{ head ++ "request { on string a { declare program \"x\" } }", error.UnknownName },
        .{ head ++ "request { on string a { } } request { on string a { } }", error.Duplicate },
        .{ head ++ "request { proc p { add nothing 1 } }", error.Unused },
        .{ "reading t route ends \"/t\" framing json request { on string a { fact stop \"x\x01\" } }", error.BadString },
        .{ "reading t route ends \"/t", error.BadString },
        .{ "reading t route ends \"\\n\"", error.BadString },
        .{ head ++ "request { on string a { set i = index } }", error.UnknownName },
        // An index that may end with nothing present.
        .{ head ++ "request { doc index ix u32 i on number a { set ix = count  set i = ix } }", error.IndexMayBeAbsent },
        .{ head ++ "request { doc index ix u32 i on number a { set i = at(1) } }", error.IndexMayBeAbsent },
    };
    for (cases, 0..) |case, i| {
        errdefer std.log.err("case {d}: {s}", .{ i, case[0] });
        try testing.expectError(case[1], compileText(case[0]));
    }
}

test "a table of choices that does not fail closed is refused" {
    try testing.expectError(error.MissingFailClosed, compileText(head ++
        \\request { doc slot k 8
        \\  classify c of k { == "a" -> program }
        \\}
    ));
    try testing.expectError(error.FailOpenDefault, compileText(head ++
        \\request { doc slot k 8
        \\  classify c of k { == "a" -> provider  else -> program }
        \\}
    ));
    try testing.expectError(error.FailOpenDefault, compileText(head ++
        \\request { doc slot k 8
        \\  classify a of k { else -> unknown }
        \\  classify c of k { == "a" -> provider  else -> a }
        \\}
    ));
    // An arm after `else` is never reached, and is refused.
    try testing.expectError(error.Syntax, compileText(head ++
        \\request { doc slot k 8
        \\  classify c of k { else -> unknown  == "a" -> program }
        \\}
    ));
    // One that fails closed compiles.
    try compileText(head ++
        \\request { doc slot k 8
        \\  classify c of k { absent -> program  == "a" -> program  else -> unknown }
        \\  on string a { }
        \\}
    );
}

test "a loop through names is refused" {
    try testing.expectError(error.Cycle, compileText(head ++
        \\request { proc p { do p } on string a { do p } }
    ));
    try testing.expectError(error.Cycle, compileText(head ++
        \\request { doc counter n proc p { do q } proc q { add n 1 } on string a { do p } }
    ));
    // A condition may name only those declared before it.
    try testing.expectError(error.UnknownName, compileText(head ++
        \\request { when a = b when b = last on string x if a { } }
    ));
    try testing.expectError(error.Cycle, compileText(head ++
        \\request { doc flag f when a = f and a on string x if a { } }
    ));
}

test "more keys or more text than a stream holds is refused" {
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll(head ++ "request { twice k0");
    for (1..program.keys_max + 1) |i| try w.print(", k{d}", .{i});
    try w.writeAll(" }");
    try testing.expectError(error.TooManyKeys, compileText(w.buffered()));
    // The same keys but one fit.
    w = .fixed(&buf);
    try w.writeAll(head ++ "request { twice k0");
    for (1..program.keys_max) |i| try w.print(", k{d}", .{i});
    try w.writeAll(" on string k0 { } }");
    try compileText(w.buffered());

    try testing.expectError(error.PoolFull, compileText(head ++
        \\request { doc text a 1024 doc text b 1024 doc text c 1 }
    ));
    try compileText(head ++
        \\request { doc text a 1024 doc text b 1024 on string a { } }
    );
    try testing.expectError(error.Syntax, compileText(head ++
        \\request { doc text a 4096 }
    ));
}

test "an event that could cost more than its bound is refused" {
    var buf: [16 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll(head ++ "request { doc counter n on string a {");
    for (0..program.steps_max) |_| try w.writeAll(" add n 1");
    try w.writeAll(" } }");
    try testing.expectError(error.TooManySteps, compileText(w.buffered()));
    // Many rules for one event: each one tried counts too.
    w = .fixed(&buf);
    try w.writeAll(head ++ "request { doc counter n");
    for (0..program.steps_max + 1) |i| try w.print(" on string k{d} {{ }}", .{i % 100});
    try w.writeAll(" }");
    try testing.expectError(error.TooManySteps, compileText(w.buffered()));
}

const Fault = enum {
    none,
    self_jump,
    past_block,
    reg_oob,
    counter_as_text,
    table_cycle,
    fail_open_default,
    bad_cond_stack,
    pool_overflow,
    absent_index,
    bad_key,
    body_oob,
    alias_reg,
    alias_scratch,
    match_no_src,
    other_side_reg,
    other_side_scratch,
    capture_on_string,
    request_table_text,
    early_wildcard,
    overlap_regs,
    overlap_rules,
    overlap_tables,
};

/// The anthropic map, compiled, broken in one place by `fault`, and verified.
fn plantedVerify(fault: Fault) program.VerifyError!void {
    const p = gpa.create(program.Program) catch return error.OutOfBounds;
    defer gpa.destroy(p);
    var diag: compiler.Diag = .{};
    compiler.compile(providers.texts[0][1], p, &diag) catch return error.OutOfBounds;
    switch (fault) {
        .none => {},
        .self_jump => if (firstOp(p, .jump_unless)) |at| {
            p.ops[at] = .{ .jump = @intCast(at) };
        },
        .past_block => if (firstOp(p, .jump)) |at| {
            p.ops[at] = .{ .jump = p.n_ops + 1 };
        },
        .reg_oob => if (firstOp(p, .num_add)) |at| {
            p.ops[at] = .{ .num_add = .{ .reg = 200, .src = .{ .lit = 1 } } };
        },
        .counter_as_text => if (firstOp(p, .num_add)) |at| {
            const r = p.ops[at].num_add.reg;
            p.ops[at] = .{ .text_add = .{ .reg = r, .src = .piece } };
        },
        .table_cycle => p.arms[p.tables[0].arms.from].result = .{ .table = 0 },
        .fail_open_default => p.arms[p.tables[0].arms.end() - 1].result = .{ .lit = .program },
        .bad_cond_stack => {
            p.conds[p.n_conds] = .{ .atom = .wrapped };
            p.conds[p.n_conds + 1] = .{ .atom = .wrapped };
            p.n_conds += 2;
            if (firstOp(p, .jump_unless)) |at| p.ops[at].jump_unless.cond = .{ .from = p.n_conds - 2, .n = 2 };
        },
        .pool_overflow => for (p.regs[0..p.n_regs]) |*r| if (r.kind.holdsText() and r.cap > 0) {
            r.cap = program.pool_max;
            break;
        },
        .absent_index => p.indexes[0] = .{ .sources = .{ .{ .at = 1 }, .{ .lit = 0 }, .{ .lit = 0 } }, .n = 1 },
        .bad_key => p.reply.envelope = 200,
        .body_oob => p.rules[p.request.rules.from].body = .{ .from = p.n_ops - 1, .n = 5 },
        .alias_reg => for (p.ops[0..p.n_ops]) |*op| switch (op.*) {
            .text_add => |t| {
                op.* = .{ .text_set = .{ .reg = t.reg, .src = .{ .reg = t.reg } } };
                break;
            },
            else => {},
        },
        .alias_scratch => if (firstOp(p, .num_add)) |at| {
            p.ops[at] = .{ .text_set = .{ .reg = p.request.scratch, .src = .whole } };
        },
        .match_no_src => p.tables[0].src = null,
        .other_side_reg => if (firstOp(p, .num_add)) |at| {
            p.ops[at].num_add.reg = @intCast(p.reply.regs.end() - 1);
        },
        .other_side_scratch => p.request.scratch = @intCast(p.reply.regs.from),
        .capture_on_string => for (p.rules[p.request.rules.from..p.request.rules.end()]) |r| {
            for (p.ops[r.body.from..r.body.end()]) |op| switch (op) {
                .capture => {
                    p.rules[p.request.rules.from].events = program.Event.string.bit();
                    p.ops[p.rules[p.request.rules.from].body.from] = .capture;
                    break;
                },
                else => {},
            };
        },
        .request_table_text => if (p.tables[0].src) |s| {
            p.regs[s.reg].kind = .text;
        },
        .early_wildcard => p.arms[p.tables[0].arms.from] = .{ .result = .{ .lit = .program } },
        .overlap_regs => {
            p.reply.regs.from -= 1;
            p.reply.regs.n += 1;
        },
        .overlap_rules => {
            p.reply.rules.from -= 1;
            p.reply.rules.n += 1;
        },
        .overlap_tables => {
            p.reply.tables.from -= 1;
            p.reply.tables.n += 1;
        },
    }
    return program.verify(p);
}

const Which = enum { jump, jump_unless, num_add };

fn firstOp(p: *program.Program, which: Which) ?usize {
    for (p.ops[0..p.n_ops], 0..) |op, i| {
        const is = switch (op) {
            .jump => switch (which) {
                .jump => true,
                .jump_unless, .num_add => false,
            },
            .jump_unless => switch (which) {
                .jump_unless => true,
                .jump, .num_add => false,
            },
            .num_add => switch (which) {
                .num_add => true,
                .jump, .jump_unless => false,
            },
            else => false,
        };
        if (is) return i;
    }
    return null;
}

test "planted: a compiled program broken on purpose is refused by verify" {
    try plantedVerify(.none);
    const cases = [_]struct { Fault, program.VerifyError }{
        .{ .self_jump, error.BackwardJump },
        .{ .past_block, error.BackwardJump },
        .{ .reg_oob, error.OutOfBounds },
        .{ .counter_as_text, error.WrongRegister },
        .{ .table_cycle, error.TableCycle },
        .{ .fail_open_default, error.FailOpen },
        .{ .bad_cond_stack, error.BadCondition },
        .{ .pool_overflow, error.PoolTooLarge },
        .{ .absent_index, error.IndexMayBeAbsent },
        .{ .bad_key, error.BadKey },
        .{ .body_oob, error.OutOfBounds },
    };
    for (cases, 0..) |c, i| {
        errdefer std.log.err("plant {d}", .{i});
        try testing.expectError(c[1], plantedVerify(c[0]));
    }
}

test "every shipped map compiles within its bounds, and says the worst steps of an event" {
    const p = try gpa.create(program.Program);
    defer gpa.destroy(p);
    for (providers.texts) |t| {
        var diag: compiler.Diag = .{};
        compiler.compile(t[1], p, &diag) catch |err| {
            std.log.err("{t}: line {d}: {t}", .{ t[0], diag.line, err });
            return err;
        };
        const steps = try program.worstSteps(p);
        try testing.expect(steps <= program.steps_max);
        std.debug.print("rmap {s}: {d} keys, {d} registers, {d} rules, {d} ops, request pool {d} B, reply pool {d} B, worst {d} steps an event\n", .{
            p.formatName(), p.n_keys - 1, p.n_regs, p.n_rules, p.n_ops, p.request.pool, p.reply.pool, steps,
        });
    }
}

test "every prefix of every shipped map, and random bytes, end in a program or an error" {
    const p = try gpa.create(program.Program);
    defer gpa.destroy(p);
    var compiled: usize = 0;
    for (providers.texts) |t| {
        var n: usize = 0;
        while (n < t[1].len) : (n += 1) {
            var diag: compiler.Diag = .{};
            if (compiler.compile(t[1][0..n], p, &diag)) |_| {
                compiled += 1;
            } else |_| {}
        }
    }
    // A map cut right after its request compiles, as a map that reads only requests.
    try testing.expect(compiled > 0);
    var prng = std.Random.DefaultPrng.init(8);
    const r = prng.random();
    var buf: [512]u8 = undefined;
    for (0..500) |_| {
        const len = r.uintLessThan(usize, buf.len);
        const text = providers.texts[r.uintLessThan(usize, 4)][1];
        const at = r.uintLessThan(usize, text.len - len);
        @memcpy(buf[0..len], text[at..][0..len]);
        for (0..r.uintLessThan(usize, 4)) |_| {
            if (len > 0) buf[r.uintLessThan(usize, len)] = r.int(u8);
        }
        var diag: compiler.Diag = .{};
        compiler.compile(buf[0..len], p, &diag) catch {};
    }
}

test "the map of README.md reads what the page says" {
    const text =
        \\reading demo
        \\route ends "/v1/demo"
        \\framing json, events, messages
        \\
        \\request {
        \\  scratch 256
        \\  twice model
        \\  doc counter items
        \\
        \\  on string model { whole { fact model_asked text } }
        \\  on begin items if object and at(1) { add items 1 }
        \\  on document end { account messages items }
        \\}
    ;
    const body = @import("body.zig");
    const lockstep = @import("lockstep.zig");
    const p = try gpa.create(program.Program);
    defer gpa.destroy(p);
    var diag: compiler.Diag = .{};
    try compiler.compile(text, p, &diag);
    const b = try gpa.create(body.Body(lockstep.Log));
    defer gpa.destroy(b);
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "{\"model\":\"m\",\"items\":[{},{}]}", "model_asked=m\nprogram.messages=2\n" },
        .{ "{\"model\":\"a\",\"model\":\"b\"}", "model_asked=a\ntwice=model\nmodel_asked=b\nprogram.messages=0\n" },
    }) |case| {
        var log: lockstep.Log = .{ .gpa = gpa };
        defer log.deinit();
        try b.init(p, .request, .json, &log);
        b.plain(case[0]);
        b.finish();
        try testing.expectEqualStrings(case[1], log.out.items);
    }
}

// ---------------------------------------------------------------------------------------------
// Regressions of the first review of the reading maps
// ---------------------------------------------------------------------------------------------

/// Compiles `text` into a program on the heap, for a test to break or to read with.
fn compiledOf(text: []const u8) !*program.Program {
    const p = try gpa.create(program.Program);
    errdefer gpa.destroy(p);
    var diag: compiler.Diag = .{};
    try compiler.compile(text, p, &diag);
    return p;
}

test "an operation is refused unless every event of its rule gives what it reads" {
    // The review's crash: `capture` on a string's piece took a container's bytes from a place
    // the string never set.
    try testing.expectError(error.WrongPlace, compileText(head ++ "request { on begin string x { capture } }"));
    try testing.expectError(error.WrongPlace, compileText(head ++ "request { on begin end x { capture } }"));
    try testing.expectError(error.WrongPlace, compileText(head ++ "request { on begin string x { if object { } } }"));
    try testing.expectError(error.WrongPlace, compileText(head ++ "request { doc flag f on bool null x { set f = value } }"));
    try testing.expectError(error.WrongPlace, compileText(head ++ "request { on string number x { fact tool_call_end 0 } on number string y { fact max_output count } }"));
    try testing.expectError(error.WrongPlace, compileText(head ++ "reply { on string null x { if last { } } }"));
    try testing.expectError(error.WrongPlace, compileText(head ++ "reply { u32 i on string bool x { fact tool_input i piece } }"));
    // On `begin` alone, it compiles.
    try compileText(head ++ "request { on begin x { capture } }");

    // The verifier refuses the same program, its rule widened after the compiler checked it, and
    // a body refuses to follow it.
    const p = try compiledOf(head ++ "request { on begin x { capture } }");
    defer gpa.destroy(p);
    p.rules[p.request.rules.from].events |= program.Event.string.bit();
    try testing.expectError(error.WrongEvent, program.verify(p));
    const lockstep = @import("lockstep.zig");
    const body = @import("body.zig");
    const b = try gpa.create(body.Body(lockstep.Log));
    defer gpa.destroy(b);
    var log: lockstep.Log = .{ .gpa = gpa };
    defer log.deinit();
    try testing.expectError(error.Unverified, b.init(p, .request, .json, &log));
    // Unbroken, the same program reads the review's input.
    p.rules[p.request.rules.from].events = program.Event.begin.bit();
    try b.init(p, .request, .json, &log);
    b.plain("{\"pad\":{" ++ @as([200]u8, @splat(' ')) ++ "}");
    b.plain(",\"x\":\"v\"}");
    b.finish();
    _ = try b.request();
}

/// Reads `doc` as a request with a map that matches a slot's text, and returns how many of its
/// two matches held.
fn slotMatches(p: *const program.Program, doc: []const u8) !u64 {
    const lockstep = @import("lockstep.zig");
    const body = @import("body.zig");
    const b = try gpa.create(body.Body(lockstep.Log));
    defer gpa.destroy(b);
    var reading: lockstep.Log = .{ .gpa = gpa };
    defer reading.deinit();
    try b.init(p, .request, .json, &reading);
    b.plain(doc);
    b.finish();
    _ = try b.request();
    const prefix = "program.messages=";
    const at = std.mem.find(u8, reading.out.items, prefix) orelse return error.TestUnexpectedResult;
    const end = std.mem.findScalarPos(u8, reading.out.items, at, '\n') orelse return error.TestUnexpectedResult;
    return std.fmt.parseInt(u64, reading.out.items[at + prefix.len .. end], 10);
}

test "a slot's text matches only while the slot holds one value kept whole" {
    const p = try compiledOf(head ++
        \\request {
        \\  doc slot kind 64
        \\  doc counter held
        \\  on string begin number bool null tools.type { take kind }
        \\  on begin tools if object { reset kind }
        \\  on end tools if object {
        \\    if kind == "custom" { add held 1 }
        \\    if kind starts "custom" { add held 1 }
        \\  }
        \\  on document end { account messages held }
        \\}
    );
    defer gpa.destroy(p);
    // The matches can hold: the same text written once.
    try testing.expectEqual(@as(u64, 2), try slotMatches(p, "{\"tools\":[{\"type\":\"custom\"}]}"));
    // The review's fail-open: each of these left a slot whose text started with `custom`.
    for ([_][]const u8{
        "{\"tools\":[{\"type\":\"custom\",\"type\":\"web_search_20250305\"}]}",
        "{\"tools\":[{\"type\":\"custom\",\"type\":7}]}",
        "{\"tools\":[{\"type\":\"custom\",\"type\":{\"x\":1}}]}",
        "{\"tools\":[{\"type\":\"custom" ++ @as([70]u8, @splat('x')) ++ "\"}]}",
        "{\"tools\":[{\"type\":{\"a\":1}}]}",
    }) |doc| {
        errdefer std.log.err("{s}", .{doc});
        try testing.expectEqual(@as(u64, 0), try slotMatches(p, doc));
    }
}

test "a request's table reads a slot, and a slot taken is written on every value event" {
    try testing.expectError(error.FailOpen, compileText(head ++
        \\request { doc text k 8 classify c of k { == "a" -> program  else -> unknown } }
    ));
    // A reply's table may still read a text, as the reply decoders do.
    try compileText(head ++
        \\reply { doc text k 8 classify c of k { == "a" -> program  else -> unknown } on string a { } }
    );
    try testing.expectError(error.UncoveredSlot, compileText(head ++
        \\request { doc slot k 8 on string tools.type { take k } }
    ));
    try testing.expectError(error.UncoveredSlot, compileText(head ++
        \\request { doc slot k 8 on string begin number bool null tools.type if wrapped { take k } }
    ));
    try testing.expectError(error.UncoveredSlot, compileText(head ++
        \\request { doc slot k 8 on string begin number bool null tools.type { if wrapped { take k } } }
    ));
    try testing.expectError(error.UncoveredSlot, compileText(head ++
        \\request { doc slot k 8 on string tools.type { take k } on begin number bool null tools.kind { take k } }
    ));
    // Split over two rules of the same path, every value event is covered.
    try compileText(head ++
        \\request { doc slot k 8 on string tools.type { take k } on begin number bool null tools.type { take k } }
    );

    // A tool whose type is an object is unknown, through the shipped map.
    const set = try gpa.create(providers.Set);
    defer gpa.destroy(set);
    var which: usize = 0;
    var diag: compiler.Diag = .{};
    try set.load(&which, &diag);
    const lockstep = @import("lockstep.zig");
    const body = @import("body.zig");
    const b = try gpa.create(body.Body(lockstep.Log));
    defer gpa.destroy(b);
    var log: lockstep.Log = .{ .gpa = gpa };
    defer log.deinit();
    try b.init(set.of(.anthropic_messages), .request, .json, &log);
    b.plain("{\"tools\":[{\"type\":{\"a\":1}}]}");
    b.finish();
    const read = try b.request();
    errdefer std.debug.print("{s}\n", .{log.out.items});
    try testing.expectEqual(@as(u32, 1), read.tools.unknown);
    try testing.expect(std.mem.find(u8, log.out.items, "tool_declared index=0 runs=unknown") != null);
}

test "procedures read in place again and again stop at a bound of tokens" {
    // The review's map: each procedure runs the one before four times, 4^15 times in all.
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll(head ++ "request { proc p0 { }");
    for (1..16) |i| try w.print(" proc p{d} {{ do p{d} do p{d} do p{d} do p{d} }}", .{ i, i - 1, i - 1, i - 1, i - 1 });
    try w.writeAll(" on string x { do p15 } }");
    try testing.expectError(error.TooMuchWork, compileText(w.buffered()));
    // The same with named conditions.
    w = .fixed(&buf);
    try w.writeAll(head ++ "request { when c0 = wrapped");
    for (1..16) |i| try w.print(" when c{d} = c{d} and c{d} and c{d} and c{d}", .{ i, i - 1, i - 1, i - 1, i - 1 });
    try w.writeAll(" on string x if c15 { } }");
    // What a condition writes fills the program's items first.
    try testing.expectError(error.ProgramTooLarge, compileText(w.buffered()));
}

test "planted: a program that aliases, reads the other side or lets a table fail open is refused" {
    const cases = [_]struct { Fault, program.VerifyError }{
        .{ .alias_reg, error.Alias },
        .{ .alias_scratch, error.Alias },
        .{ .match_no_src, error.FailOpen },
        .{ .other_side_reg, error.OtherSide },
        .{ .other_side_scratch, error.OtherSide },
        .{ .capture_on_string, error.WrongEvent },
        .{ .request_table_text, error.FailOpen },
    };
    for (cases, 0..) |c, i| {
        errdefer std.log.err("plant {d}", .{i});
        try testing.expectError(c[1], plantedVerify(c[0]));
    }
}

test "an event that could read too many bytes is refused" {
    // The review's map: a 16 KB string searched for, by each of 84 tools declared.
    var buf: [40 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll(head ++ "request { scratch 256 doc text n 8 declared name n reset n classify c of text { contains_ci \"");
    for (0..16 * 1024 - 200) |_| try w.writeByte('a');
    try w.writeAll("\" -> provider else -> unknown } on string x { whole {");
    for (0..84) |_| try w.writeAll(" declare c \"\"");
    try w.writeAll(" } } }");
    try testing.expectError(error.MatchTooLong, compileText(w.buffered()));
    // Strings each short enough, and few steps, but too many bytes read for one event: two
    // searches of a 64-byte string in 256 bytes. Only the count of bytes refuses it.
    const two_searches = head ++ "request { scratch 256 doc text n 8 declared name n reset n classify c of text { contains_ci \"" ++
        @as([program.match_lit_max]u8, @splat('a')) ++ "\" -> provider else -> unknown } on string x { whole { declare c \"\" declare c \"\" } } }";
    try testing.expectError(error.TooManySteps, compileText(two_searches));
    const one = try compiledOf(head ++ "request { scratch 256 doc text n 8 declared name n reset n classify c of text { contains_ci \"" ++
        @as([program.match_lit_max]u8, @splat('a')) ++ "\" -> provider else -> unknown } on string x { whole { declare c \"\" } } }");
    defer gpa.destroy(one);
    // One search fits, and two cost few steps more: the steps are far from their bound.
    try testing.expect(try program.worstSteps(one) <= 180 / 2);
    // A text matched that holds more than a match may read.
    try testing.expectError(error.MatchTooLong, compileText(head ++
        \\request { doc text t 300 on string x { if t contains_ci "a" { } } }
    ));
    // One such search fits.
    try compileText(head ++ "request { scratch 256 doc text n 8 declared name n reset n classify c of text { contains_ci \"aaaa\" -> provider else -> unknown } on string x { whole { declare c \"\" } } }");
}

/// Compiles `inner` as the body of a request and of a reply, and expects `err` of both.
fn bothSides(comptime inner: []const u8, err: compiler.Error) !void {
    try testing.expectError(err, compileText(head ++ "request { " ++ inner ++ " }"));
    try testing.expectError(err, compileText(head ++ "reply { " ++ inner ++ " }"));
}

fn bothSidesCompile(comptime inner: []const u8) !void {
    try compileText(head ++ "request { " ++ inner ++ " }");
    try compileText(head ++ "reply { " ++ inner ++ " }");
}

/// `n` copies of `piece`, joined by `sep`.
fn repeat(comptime piece: []const u8, comptime sep: []const u8, comptime n: usize) []const u8 {
    comptime {
        var out: []const u8 = piece;
        for (1..n) |_| out = out ++ sep ++ piece;
        return out;
    }
}

test "every limit of the compiler holds on both sides, one past it refused" {
    @setEvalBranchQuota(100_000);
    // The steps of one event.
    try bothSides("doc counter n on string a { " ++ repeat("add n 1", " ", program.steps_max) ++ " }", error.TooManySteps);
    try bothSidesCompile("doc counter n on string a { " ++ repeat("add n 1", " ", program.steps_max - 2) ++ " }");
    // The stack of a condition.
    try bothSides("on string a if " ++ repeat("wrapped or (", "", program.stack_max) ++ "wrapped" ++ repeat(")", "", program.stack_max) ++ " { }", error.BadCondition);
    try bothSidesCompile("on string a if " ++ repeat("wrapped or (", "", program.stack_max - 2) ++ "wrapped" ++ repeat(")", "", program.stack_max - 2) ++ " { }");
    // Blocks nested.
    try bothSides("on string a { " ++ repeat("if wrapped {", " ", 33) ++ repeat("}", " ", 33) ++ " }", error.NestedTooDeep);
    try bothSidesCompile("on string a { " ++ repeat("if wrapped {", " ", 20) ++ repeat("}", " ", 20) ++ " }");
    // Procedures declared.
    comptime var procs: []const u8 = "";
    comptime var uses: []const u8 = "";
    inline for (0..33) |i| {
        procs = procs ++ std.fmt.comptimePrint(" proc p{d} {{ }}", .{i});
        uses = uses ++ std.fmt.comptimePrint(" do p{d}", .{i});
    }
    try bothSides(procs ++ " on string a {" ++ uses ++ " }", error.ProgramTooLarge);
    // Sources of an index.
    try bothSides("u32 i on string a { set i = at(1) or at(2) or at(3) or 0 }", error.NestedTooDeep);
    try bothSidesCompile("u32 i on string a { set i = at(1) or at(2) or 0 }");
    // Keys of a path.
    try bothSides("on string " ++ repeat("k", ".", program.segments_per_pattern + 1) ++ " { }", error.ProgramTooLarge);
    try bothSidesCompile("on string " ++ repeat("k", ".", program.segments_per_pattern) ++ " { }");
    // A key's length: the walker keeps 48 bytes of a key.
    try bothSides("on string " ++ @as([program.key_text_max + 1]u8, @splat('k')) ++ " { }", error.Syntax);
    try bothSidesCompile("on string " ++ @as([program.key_text_max]u8, @splat('k')) ++ " { }");
    // A path's text.
    try bothSides("on string " ++ repeat("kkkkkkkkkkkkkkk", ".", 17) ++ " { }", error.Syntax);
    // A map that reads neither side.
    try testing.expectError(error.NothingRead, compileText(head));
}

test "a named condition writes its strings once for each use" {
    const p = try compiledOf(head ++
        \\request { scratch 8 when w = text == "only" on string a { whole { if w { } } } }
    );
    defer gpa.destroy(p);
    var count: usize = 0;
    for (0..p.n_strs) |s| {
        if (std.mem.eql(u8, p.str(@intCast(s)), "only")) count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "a string read whole starts again at its first piece, whatever an earlier string left" {
    // The first string's last piece is empty, so the guard skips it and `whole` never ends it.
    const p = try compiledOf(head ++
        \\request { scratch 16 on string a if not empty { whole { fact model_asked text } } }
    );
    defer gpa.destroy(p);
    const lockstep = @import("lockstep.zig");
    const body = @import("body.zig");
    const b = try gpa.create(body.Body(lockstep.Log));
    defer gpa.destroy(b);
    var lines: lockstep.Log = .{ .gpa = gpa };
    defer lines.deinit();
    try b.init(p, .request, .json, &lines);
    b.plain("{\"a\":\"xy");
    b.plain("\"");
    b.plain(",\"a\":\"z\"}");
    b.finish();
    try testing.expectEqualStrings("model_asked=z\n", lines.out.items);
}

// ---------------------------------------------------------------------------------------------
// Regressions of the second review of the reading maps
// ---------------------------------------------------------------------------------------------

test "a slot taken behind an earlier rule that takes an event of its path is uncovered" {
    // A rule before it consumes numbers at the path, so a number never reaches the take.
    try testing.expectError(error.UncoveredSlot, compileText(head ++
        \\request { doc slot k 8 on number tools.type { } on string begin number bool null tools.type { take k } }
    ));
    // The same with a guard: when it holds, the number stops there.
    try testing.expectError(error.UncoveredSlot, compileText(head ++
        \\request { doc slot k 8 on number tools.type if wrapped { } on string begin number bool null tools.type { take k } }
    ));
    // The same through a path that matches any key.
    try testing.expectError(error.UncoveredSlot, compileText(head ++
        \\request { doc slot k 8 on number tools.* { } on string begin number bool null tools.type { take k } }
    ));
    // A guarded take with no later take for when the guard fails.
    try testing.expectError(error.UncoveredSlot, compileText(head ++
        \\request { doc slot k 8 on string tools.type if not empty { take k } on begin number bool null tools.type { take k } }
    ));
    // A take inside `whole` would write only the last piece: refused.
    try testing.expectError(error.WrongPlace, compileText(head ++
        \\request { scratch 8 doc slot k 8 on string tools.type { whole { take k } } on begin number bool null tools.type { take k } }
    ));
    // An earlier rule that takes the slot too, or a later rule for another path, is fine.
    try compileText(head ++
        \\request { doc slot k 8 on number tools.type { take k } on string begin number bool null tools.type { take k } on number tools.name { } }
    );
    try compileText(head ++
        \\request { doc slot k 8 on string tools.type if not empty { take k } on string begin number bool null tools.type { take k } }
    );
}

/// Reads `doc` as a request with `p`, in the pieces given, and returns the log.
fn readPieces(p: *const program.Program, pieces: []const []const u8, out: *std.ArrayList(u8)) !void {
    const lockstep = @import("lockstep.zig");
    const body = @import("body.zig");
    const b = try gpa.create(body.Body(lockstep.Log));
    defer gpa.destroy(b);
    var lines: lockstep.Log = .{ .gpa = gpa };
    defer lines.deinit();
    try b.init(p, .request, .json, &lines);
    for (pieces) |x| b.plain(x);
    b.finish();
    _ = try b.request();
    try out.appendSlice(gpa, lines.out.items);
}

test "a table fails closed on a slot that is cut or unclear, whatever its guards" {
    const p = try compiledOf(head ++
        \\request {
        \\  doc slot k 4
        \\  doc text n 8
        \\  declared name n reset k, n
        \\  classify c of k { if not wrapped -> program  else -> unknown }
        \\  on string begin number bool null tools.type { take k }
        \\  on end tools if object { declare c "" }
        \\}
    );
    defer gpa.destroy(p);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try readPieces(p, &.{"{\"tools\":[{\"type\":\"a\"}]}"}, &out);
    try testing.expect(std.mem.find(u8, out.items, "runs=program") != null);
    for ([_][]const u8{
        "{\"tools\":[{\"type\":\"a\",\"type\":\"b\"}]}",
        "{\"tools\":[{\"type\":7}]}",
        "{\"tools\":[{\"type\":\"abcdefgh\"}]}",
    }) |doc| {
        out.clearRetainingCapacity();
        try readPieces(p, &.{doc}, &out);
        try testing.expect(std.mem.find(u8, out.items, "runs=unknown") != null);
    }
}

test "a table of the string read whole holds only for the whole string, kept whole" {
    // Outside `whole` there is no string read whole to choose by.
    try testing.expectError(error.WrongPlace, compileText(head ++
        \\request { scratch 8 doc text n 8 declared name n reset n classify c of text { == "z" -> program else -> unknown } on string x { declare c "" } }
    ));
    // Only the last piece reaches `whole`: its first piece was never read.
    const p = try compiledOf(head ++
        \\request {
        \\  scratch 8
        \\  doc text n 8
        \\  declared name n reset n
        \\  classify c of text { == "z" -> program  else -> unknown }
        \\  classify g of text { if not wrapped -> program  else -> unknown }
        \\  on string x if last { whole { declare c "" } }
        \\  on string y { whole { declare g "" } }
        \\}
    );
    defer gpa.destroy(p);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try readPieces(p, &.{"{\"x\":\"z\"}"}, &out);
    try testing.expect(std.mem.find(u8, out.items, "runs=program") != null);
    out.clearRetainingCapacity();
    try readPieces(p, &.{ "{\"x\":\"a", "z\"}" }, &out);
    try testing.expect(std.mem.find(u8, out.items, "runs=unknown") != null);
    // A string cut to fit fails closed, even for an arm of a guard alone.
    out.clearRetainingCapacity();
    try readPieces(p, &.{"{\"y\":\"0123456789\"}"}, &out);
    try testing.expect(std.mem.find(u8, out.items, "runs=unknown") != null);
}

test "a slot equals the string read whole only when both are kept whole" {
    const p = try compiledOf(head ++
        \\request {
        \\  scratch 2
        \\  doc slot k 8
        \\  doc counter same
        \\  on string begin number bool null a { take k }
        \\  on string b { whole { if k == text { add same 1 } } }
        \\  on document end { account messages same }
        \\}
    );
    defer gpa.destroy(p);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try readPieces(p, &.{"{\"a\":\"ab\",\"b\":\"ab\"}"}, &out);
    try testing.expectEqualStrings("program.messages=1\n", out.items);
    // `abc` is cut to `ab`, which the slot holds: not the same string.
    out.clearRetainingCapacity();
    try readPieces(p, &.{"{\"a\":\"ab\",\"b\":\"abc\"}"}, &out);
    try testing.expectEqualStrings("program.messages=0\n", out.items);
    // A text matched as a whole string holds at most what a match may read.
    try testing.expectError(error.MatchTooLong, compileText(head ++
        \\request { scratch 8 doc text t 300 on string x { whole { if t == text { } } } }
    ));
}

test "planted: a table arm that holds for anything before its last is refused" {
    try testing.expectError(error.FailOpen, plantedVerify(.early_wildcard));
}

test "procedures padded with blank text stop at a bound of bytes read" {
    var buf: [64 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll(head ++ "request { proc p0 {");
    for (0..4000) |_| try w.writeByte(' ');
    try w.writeAll("# a comment read again each time\n }");
    for (1..7) |i| try w.print(" proc p{d} {{ do p{d} do p{d} do p{d} do p{d} }}", .{ i, i - 1, i - 1, i - 1, i - 1 });
    try w.writeAll(" on string x { do p6 } }");
    try testing.expectError(error.TooMuchWork, compileText(w.buffered()));
}

test "planted: two sides that share registers, rules or tables are refused" {
    for ([_]Fault{ .overlap_regs, .overlap_rules, .overlap_tables }) |f| {
        try testing.expectError(error.SidesOverlap, plantedVerify(f));
    }
}

test "a side that holds no rule is refused" {
    try testing.expectError(error.NothingRead, compileText(head ++ "request { }"));
    try testing.expectError(error.NothingRead, compileText(head ++ "reply { doc flag f }"));
    try testing.expectError(error.NothingRead, compileText(head ++ "request { on string a { } } reply { }"));
}

test "a narrower taker does not cover the rest of a slot's path" {
    try bothSides(
        \\doc slot k 8
        \\on number tools.type { take k }
        \\on string begin bool null tools.* { take k }
    , error.UncoveredSlot);
    try bothSides(
        \\envelope response
        \\doc slot k 8
        \\on number ^response.tools.type { take k }
        \\on string begin bool null tools.(type|name) { take k }
    , error.UncoveredSlot);
    try bothSides(
        \\envelope response
        \\doc slot k 8
        \\on number response.tools.type { take k }
        \\on string begin bool null ^response.tools.type, response.tools.type { take k }
    , error.UncoveredSlot);
    try bothSidesCompile(
        \\envelope response
        \\doc slot k 8
        \\on number ^response.tools.type { take k }
        \\on number tools.(type|name) { take k }
        \\on string begin bool null tools.(type|name) { take k }
    );
}

test "two appends on one piece cannot complete a string with a missing piece" {
    const p = try compiledOf(head ++
        \\request {
        \\  scratch 8
        \\  doc text n 8
        \\  declared name n reset n
        \\  classify c of text { if not wrapped -> program else -> unknown }
        \\  on string x if empty { whole { } }
        \\  on string x if last { whole { } whole { declare c "" } }
        \\}
    );
    defer gpa.destroy(p);
    // The map language has no condition for the first piece; the first rule is made to read it.
    const keep_first = p.rules[p.request.rules.from].guard orelse return error.TestUnexpectedResult;
    p.conds[keep_first.from] = .{ .atom = .first };
    // Pieces "a" and "c" are kept, "c" twice, and "b" is missed: as many appends as pieces.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try readPieces(p, &.{ "{\"x\":\"a", "b", "c\"}" }, &out);
    try testing.expect(std.mem.find(u8, out.items, "runs=unknown") != null);
}

test "a non-final piece cannot classify or equal a string read whole" {
    const p = try compiledOf(head ++
        \\request {
        \\  scratch 8
        \\  doc slot k 8
        \\  doc text n 8
        \\  doc counter hits
        \\  declared name n reset n
        \\  classify c of text { == "a" -> program else -> unknown }
        \\  on string begin number bool null k { take k }
        \\  on string x { whole { if k == text { add hits 1 } declare c "" } }
        \\  on document end { account messages hits }
        \\}
    );
    defer gpa.destroy(p);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try readPieces(p, &.{"{\"k\":\"a\",\"x\":\"a\"}"}, &out);
    try testing.expect(std.mem.find(u8, out.items, "runs=program") != null);
    try testing.expect(std.mem.find(u8, out.items, "program.messages=1\n") != null);

    const rule = p.rules[p.request.rules.from + 1];
    const guard = p.ops[rule.body.from + 1].jump_unless.cond;
    p.conds[guard.from] = .{ .atom = .first };
    out.clearRetainingCapacity();
    try readPieces(p, &.{ "{\"k\":\"a\",\"x\":\"a", "b\"}" }, &out);
    try testing.expect(std.mem.find(u8, out.items, "runs=unknown") != null);
    try testing.expect(std.mem.find(u8, out.items, "program.messages=0\n") != null);
}

test "case-insensitive substring searches spend bytes on their skip table" {
    const start = head ++
        \\request { doc text t 256 on string x {
        \\
    ;
    const search = "if t contains_ci \"abcde\" { }";
    const within = try compiledOf(start ++ (comptime repeat(search, " ", 9)) ++ " } }");
    defer gpa.destroy(within);
    try testing.expect(try program.worstSteps(within) < 90);
    try testing.expectError(error.TooManySteps, compileText(start ++ (comptime repeat(search, " ", 10)) ++ " } }"));
}

test "a single comment or whitespace run stops at the compile byte limit" {
    const input = try gpa.alloc(u8, compiler.bytes_max + 16);
    defer gpa.free(input);
    for ([_][]const u8{ head ++ "request { ", head ++ "request { proc p { #" }) |start| {
        @memcpy(input[0..start.len], start);
        @memset(input[start.len .. input.len - 2], ' ');
        @memcpy(input[input.len - 2 ..], "\n;");
        try testing.expectError(error.TooMuchWork, compileText(input));
    }
}

test "planted: an unused table with an unreachable fallback is refused" {
    const p = try compiledOf(head ++
        \\request {
        \\  doc slot k 8
        \\  classify spare of k { == "a" -> program else -> unknown }
        \\  on string begin number bool null k { take k }
        \\}
    );
    defer gpa.destroy(p);
    p.arms[p.tables[0].arms.from] = .{ .result = .{ .lit = .program } };
    try testing.expectError(error.FailOpen, program.verify(p));
}

test "wave 1 regressions: second slot piece unclear at once, scratch reset by declare, chained whole table, aliases, unused when and framing syntax" {
    // Bug 5 & Bug 6: self-alias in add/set, unused when (even chained), duplicate envelope, trailing comma in framing.
    try testing.expectError(error.Alias, compileText(head ++ "request { doc text t 8 on string a { add t t } }"));
    try testing.expectError(error.Alias, compileText(head ++ "request { doc text t 8 on string a { set t = t } }"));
    try testing.expectError(error.Unused, compileText(head ++ "request { when w1 = wrapped when w2 = w1 on string a { } }"));
    try testing.expectError(error.Duplicate, compileText(head ++ "request { envelope a envelope b on string x { } }"));
    // A block taken twice, though the first holds nothing.
    for ([_][]const u8{
        head ++ "request { doc counter n on raw { } on raw { add n len } on body end { if n { fact max_output n } } }",
        head ++ "request { doc counter n on raw { add n len } on raw { } on body end { if n { fact max_output n } } }",
        head ++ "request { on document end { } on document end { fact max_output 1 } }",
        head ++ "request { on body end { } on body end { fact max_output 1 } }",
    }) |text| try testing.expectError(error.Duplicate, compileText(text));
    // One on each side is one block of each.
    try compileText(head ++ "request { on raw { } on string a { } } reply { on raw { } on string a { } }");
    // A condition with the name of a register would hide it, whichever comes first.
    try testing.expectError(error.Duplicate, compileText(head ++ "request { doc flag f when f = wrapped on string a if f { set f } }"));
    try testing.expectError(error.Duplicate, compileText(head ++ "request { when f = wrapped doc flag f on string a if f { set f } }"));
    try testing.expectError(error.Syntax, compileText("reading t route ends \"/t\" framing json, request { on string a { } }"));
    try testing.expectError(error.Syntax, compileText("reading t route ends \"/t\" framing json,"));
    // Bug 4: a table chaining to a `classify ... of text` table compiles inside `whole` and is refused outside it.
    try testing.expectError(error.WrongPlace, compileText(head ++
        \\request { scratch 8 doc slot k 8 doc text n 8 declared name n reset k, n
        \\  classify inner of text { == "z" -> program else -> unknown }
        \\  classify outer of k { == "a" -> inner else -> unknown }
        \\  on string begin number bool null k { take k }
        \\  on string x { declare outer "" }
        \\}
    ));
    const p = try compiledOf(head ++
        \\request {
        \\  scratch 8
        \\  doc slot k 8
        \\  doc text n 8
        \\  doc counter seen
        \\  declared name n reset n
        \\  classify inner of text { == "z" -> program else -> unknown }
        \\  classify outer of k { == "a" -> inner else -> unknown }
        \\  on string begin number bool null k { take k  if k unclear { add seen 100000 } }
        \\  on string x { whole { declare outer "" } if not last { declare program "" } }
        \\  on document end { account messages seen }
        \\}
    );
    defer gpa.destroy(p);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // Bug 1: the first piece of a second string write marks the slot unclear before its last piece arrives, and wide u64 literal works.
    try readPieces(p, &.{ "{\"k\":\"a\",\"k\":\"b", "c\",\"x\":\"z\"}" }, &out);
    try testing.expect(std.mem.find(u8, out.items, "program.messages=200000\n") != null);
    try testing.expect(std.mem.find(u8, out.items, "runs=unknown") != null);
    // Chained table inside `whole` resolves to `program` when `k == "a"` and `text == "z"`.
    out.clearRetainingCapacity();
    try readPieces(p, &.{"{\"k\":\"a\",\"x\":\"z\"}"}, &out);
    try testing.expect(std.mem.find(u8, out.items, "runs=program") != null);
    // Bug 2: if `declare_reset` resets `scratch` mid-string, `scratch_ok` is cleared so `whole` fails closed.
    p.resets[p.request.declare_reset.from] = p.request.scratch;
    out.clearRetainingCapacity();
    try readPieces(p, &.{ "{\"k\":\"a\",\"x\":\"1", "z\"}" }, &out);
    try testing.expect(std.mem.find(u8, out.items, "tool_declared index=1 runs=unknown") != null);
}

/// A map of `n` lines like `line`, between `before` and `after`.
fn many(comptime before: []const u8, comptime line: []const u8, comptime n: usize, comptime after: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    comptime var text: []const u8 = head ++ before;
    inline for (0..n) |i| text = text ++ std.fmt.comptimePrint(line, .{i});
    const whole = text ++ after;
    return whole;
}

test "a refused map says its line and what is wrong there, for every error of the compiler" {
    const long = comptime repeat("x", "", 65);
    // The words of each error, on the text that is refused with it.
    const Case = struct { []const u8, compiler.Error, u32, []const u8 };
    const cases = [_]Case{
        .{ "", error.Syntax, 1, "expected \"reading\", but the file ends here" },
        .{ "reading t\nroute ends \"/t\"\nframing json,\nrequest { on string a { } }\n", error.Syntax, 3, "expected how the body comes: json, events, messages, git_pktline, form_urlencoded or jwt_claim, but found \"request\"" },
        .{ "reading t\nroute ends /t\n", error.Syntax, 2, "expected a string in double quotes, but found \"/t\"" },
        .{ head ++ "request {\n  bogus\n}\n", error.Syntax, 5, "expected a line that starts with envelope, scratch, twice, doc, body, u32, declared, classify, proc, when or on, but found \"bogus\"" },
        .{ head ++ "request {\n  on string a { }\n  doc flag f\n}\n", error.Syntax, 6, "expected \"on\", because every other line comes before the first rule, but found \"doc\"" },
        .{ head ++ "request {\n  on string a {\n    print text\n  }\n}\n", error.Syntax, 6, "expected a statement: if, whole, fact, account, declare, add, set, unset, reset, take, other, mark, capture or do, but found \"print\"" },
        .{ head ++ "request {\n  on string a.(b|) { }\n}\n", error.Syntax, 5, "expected the name of a key, but found \")\"" },
        .{ head ++ "request {\n  doc text x many\n}\n", error.Syntax, 5, "expected a whole number up to 2048, but found \"many\"" },
        .{ head ++ "request {\n  on string a { }\n", error.Syntax, 6, "expected \"}\", which closes the block, but the file ends here" },
        .{ head ++ "request {\n  on string a; { }\n}\n", error.Syntax, 5, "a map has no use for \";\" outside a string or a comment" },
        .{ head ++ "request {\n  on string \xc3\xa9 { }\n}\n", error.Syntax, 5, "a map has no use for the byte 0xc3 outside a string or a comment" },
        .{ "reading t\nroute ends \"/t\n", error.BadString, 2, "this string is broken: it has no closing quote on its line" },
        .{ "reading t\nroute ends \"/\\t\"\n", error.BadString, 2, "this string is broken: a backslash in it stands only before a quote or another backslash" },
        .{ "reading t\nroute ends \"/\tt\"\n", error.BadString, 2, "this string is broken: it holds a tab or another control character" },
        .{ head ++ "request {\n  on string a {\n    add x piece\n  }\n}\n", error.UnknownName, 6, "there is no register named \"x\"" },
        .{ head ++ "request {\n  on string a {\n    fact made_up 1\n  }\n}\n", error.UnknownName, 6, "there is no fact named \"made_up\"" },
        .{ head ++ "request {\n  on string a {\n    do p\n  }\n}\n", error.UnknownName, 6, "there is no \"proc\" named \"p\"" },
        .{ head ++ "request {\n  on string a {\n    declare program \"x\"\n  }\n}\n", error.UnknownName, 6, "there is no \"declared name\" line on this side, which \"declare\" needs" },
        .{ head ++ "request {\n  envelope a\n  envelope b\n  on string a { }\n}\n", error.Duplicate, 6, "this side already has an \"envelope\" line" },
        .{ head ++ "request {\n  doc text x 8\n  doc flag x\n}\n", error.Duplicate, 6, "\"x\" is declared twice on this side" },
        .{ head ++ "request { on string a { } }\nrequest { on string a { } }\n", error.Duplicate, 5, "the map already has a \"request\" block" },
        .{ head ++ "request {\n  doc flag f\n  when f = wrapped\n  on string a if f { set f }\n}\n", error.Duplicate, 6, "\"f\" is declared twice on this side" },
        .{ head ++ "request {\n  on raw { }\n  on raw { }\n}\n", error.Duplicate, 6, "this side already has an \"on raw\" block" },
        .{ head ++ "request {\n  doc flag f\n  on string a {\n    add f piece\n  }\n}\n", error.WrongKind, 7, "\"f\" is of another kind: this needs a \"text\" or a \"counter\"" },
        .{ comptime many("request {\n  twice k\n", "  twice k{d}\n", program.keys_max, "}\n"), error.TooManyKeys, 5 + program.keys_max, "\"k126\" is one key too many: a map names at most 127 different keys" },
        .{ head ++ "request {\n  doc text a 2000\n  doc text b 49\n}\n", error.PoolFull, 6, "\"b\" does not fit: the texts and slots of one side hold 2048 bytes together at most" },
        .{ comptime many("request {\n", "  doc flag f{d}\n", program.regs_max + 1, "}\n"), error.ProgramTooLarge, 5 + program.regs_max, "the map is too large: it holds at most 64 registers" },
        .{ head ++ "request {\n  doc slot k 8\n  classify c of k {\n    == \"a\" -> program\n  }\n}\n", error.MissingFailClosed, 6, "the table \"c\" has no last line \"else -> unknown\"" },
        .{ head ++ "request {\n  doc slot k 8\n  classify c of k {\n    else -> program\n  }\n}\n", error.FailOpenDefault, 7, "\"else\" gives \"program\" here, and it must give \"unknown\"" },
        .{ head ++ "request {\n  scratch 8\n  on string a {\n    whole {\n      whole { }\n    }\n  }\n}\n", error.NestedTooDeep, 8, "this is nested too deep: a \"whole\" block holds no other" },
        .{ head ++ "request {\n  proc p {\n    do p\n  }\n  on string a { do p }\n}\n", error.Cycle, 6, "\"p\" is used inside itself or before it is declared: a \"proc\" uses only those declared above it" },
        .{ head ++ "request {\n  when unused = last\n  on string a { }\n}\n", error.Unused, 5, "the \"when\" named \"unused\" is never used: use it in a rule, or remove it" },
        .{ head ++ "request {\n  proc p { }\n  on string a { }\n}\n", error.Unused, 5, "the \"proc\" named \"p\" is never used: use it in a rule, or remove it" },
        .{ head ++ "request {\n  doc slot k 8\n  on string type { take k }\n}\n", error.UncoveredSlot, 6, "\"take k\" misses a value: when the value on this path is an object or a list, no rule always writes it to \"k\"" },
        .{ comptime many("request {\n", "  # {d}" ++ repeat(" ", "", 4096) ++ "\n", 128, "}\n"), error.TooMuchWork, 132, "the map is too long: at most 65536 words and signs and 512 KiB are read, counting a \"proc\" or a \"when\" again each time it is used" },
        .{ head, error.NothingRead, 4, "the map has no \"request\" and no \"reply\" block, so it reads nothing" },
        .{ head ++ "reply {\n  doc flag f\n}\n", error.NothingRead, 4, "the \"reply\" block has no \"on\" line, so it reads nothing" },
        .{ head ++ "request {\n  doc counter n\n  on number a {\n    add n len\n  }\n}\n", error.WrongPlace, 7, "\"len\" does not work here: it works only in a rule on \"string\" alone" },
        .{ head ++ "request {\n  on string a {\n    fact stop text\n  }\n}\n", error.WrongPlace, 6, "\"text\" does not work here: it works only in a \"whole\" block" },
        .{ head ++ "request {\n  doc index ix\n  u32 i\n  on number a {\n    set i = ix\n  }\n}\n", error.IndexMayBeAbsent, 8, "this index may have no value: end it with a number, a counter or a \"u32\", such as \"ix or 0\"" },
        .{ head ++ "request {\n  on begin a if\n    " ++ (comptime repeat("wrapped or (", "", 16)) ++ "wrapped" ++ (comptime repeat(")", "", 16)) ++ " { }\n}\n", error.BadCondition, 6, "this condition is too long to work out: it holds more than 16 values at once" },
        .{ head ++ "request {\n  doc slot k 8\n  on begin a if k\n    == \"" ++ long ++ "\" { }\n}\n", error.MatchTooLong, 7, "this comparison is too long: a string compared holds 64 bytes at most" },
        .{ head ++ "request {\n  doc slot k 257\n  on begin a if\n    k == \"a\" { }\n}\n", error.MatchTooLong, 7, "this comparison is too long: only a text of 256 bytes at most is compared with strings" },
        .{ comptime many("request {\n  doc counter n\n  on null b { }\n  on string a {\n", "    add n 1 # {d}\n", program.steps_max, "  }\n}\n"), error.TooManySteps, 7, "reading one value could take too long: at most 256 steps and 32 KiB, counting every rule tried for it, and this is where it goes past" },
        .{ comptime many("request {\n  doc counter n\n  on document end {\n", "    add n 1 # {d}\n", program.steps_max + 1, "  }\n}\n"), error.TooManySteps, 6, "reading one value could take too long: at most 256 steps and 32 KiB, counting every rule tried for it, and this is where it goes past" },
        .{ head ++ "request {\n  doc text k 8\n  classify c of k {\n    else -> unknown\n  }\n}\n", error.FailOpen, 6, "\"k\" can't be chosen by: a table of the request chooses by a \"slot\" or by \"key\", never by a \"text\"" },
        .{ head ++ "request {\n  doc text t 8\n  on string a {\n    add t t\n  }\n}\n", error.Alias, 7, "\"t\" is written from itself" },
    };
    const p = try gpa.create(program.Program);
    defer gpa.destroy(p);
    var wrong: usize = 0;
    for (cases) |case| {
        var diag: compiler.Diag = .{};
        if (compiler.compile(case[0], p, &diag)) |_| {
            std.debug.print("not refused, want {t}: {s}\n", .{ case[1], case[3] });
            wrong += 1;
        } else |err| {
            var buf: [why.text_max]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try why.write(&w, err, &diag);
            if (err == case[1] and diag.line == case[2] and std.mem.eql(u8, w.buffered(), case[3])) continue;
            std.debug.print("{t}, line {d}: {s}\n  want {t}, line {d}: {s}\n", .{ err, diag.line, w.buffered(), case[1], case[2], case[3] });
            wrong += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), wrong);

    // Every error a text can end in has its case above. The others are of a program broken after
    // it was compiled, and have their words too.
    inline for (@typeInfo(compiler.Error).error_set.error_names.?) |name| {
        const err = @field(compiler.Error, name);
        const from_text = for (cases) |case| {
            if (case[1] == err) break true;
        } else false;
        const broken = for ([_]compiler.Error{
            error.BackwardJump, error.OutOfBounds,  error.WrongRegister, error.OtherSide,    error.WrongEvent,
            error.TableCycle,   error.PoolTooLarge, error.BadKey,        error.SidesOverlap,
        }) |other| {
            if (other == err) break true;
        } else false;
        errdefer std.log.err("{s} has no case", .{name});
        try testing.expect(from_text != broken);
        var buf: [why.text_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try why.write(&w, err, &.{});
        try testing.expect(w.buffered().len > 0);
    }
}

test "the words of a refused map quote no more than a word of it, and nothing a terminal acts on" {
    const p = try gpa.create(program.Program);
    defer gpa.destroy(p);
    var prng = std.Random.DefaultPrng.init(0x3a9);
    const random = prng.random();
    for (providers.texts) |t| {
        const text = try gpa.dupe(u8, t[1]);
        defer gpa.free(text);
        for (0..400) |_| {
            const at = random.uintLessThan(usize, text.len);
            const kept = text[at];
            text[at] = random.int(u8);
            defer text[at] = kept;
            var diag: compiler.Diag = .{};
            compiler.compile(text, p, &diag) catch |err| {
                var buf: [why.text_max]u8 = undefined;
                var w: std.Io.Writer = .fixed(&buf);
                try why.write(&w, err, &diag);
                for (w.buffered()) |c| try testing.expect(c >= 0x20 and c < 0x7f);
                try testing.expect(diag.line >= 1 and diag.line <= std.mem.countScalar(u8, text, '\n') + 1);
            };
        }
    }
}

/// What a map writes of `doc`, fed in pieces of `size` bytes.
fn readInPieces(p: *const program.Program, side: @import("../facts.zig").Side, framing: program.Framing, doc: []const u8, size: usize, out: *std.ArrayList(u8)) !void {
    const lockstep = @import("lockstep.zig");
    const body = @import("body.zig");
    const b = try gpa.create(body.Body(lockstep.Log));
    defer gpa.destroy(b);
    var reading: lockstep.Log = .{ .gpa = gpa };
    defer reading.deinit();
    try b.init(p, side, framing, &reading);
    var at: usize = 0;
    while (at < doc.len) : (at += size) b.plain(doc[at..@min(at + size, doc.len)]);
    b.finish();
    out.clearRetainingCapacity();
    try out.appendSlice(gpa, reading.out.items);
}

test "a path in parentheses with its condition is read as README.md says" {
    const p = try compiledOf(head ++
        \\request {
        \\  doc counter n
        \\  on string tools.type if (under tools.type) and not (under (a|b).c) { if last { add n 1 } }
        \\  on document end { account messages n }
        \\}
    );
    defer gpa.destroy(p);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try readInPieces(p, .request, .json, "{\"tools\":[{\"type\":\"x\"}]}", 100, &out);
    try testing.expectEqualStrings("program.messages=1\n", out.items);
}

test "a string marks a slot once, however it is cut" {
    const p = try compiledOf(head ++
        \\request {
        \\  doc slot s 8
        \\  doc counter n
        \\  doc slot at_end 8
        \\  on string a { mark s if last { mark at_end } }
        \\  on document end { if s one { add n 1 } if s unclear { add n 10 } if at_end one { add n 1 } account messages n }
        \\}
    );
    defer gpa.destroy(p);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const doc = "{\"a\":\"some longer text\"}";
    for (1..doc.len + 1) |size| {
        errdefer std.log.err("in pieces of {d}", .{size});
        try readInPieces(p, .request, .json, doc, size, &out);
        try testing.expectEqualStrings("program.messages=2\n", out.items);
        // Two strings are two writes.
        try readInPieces(p, .request, .json, "{\"a\":[\"\",\"longer text\"]}", size, &out);
        try testing.expectEqualStrings("program.messages=10\n", out.items);
    }
}

test "two marks of a slot on one string are two writes, however it is cut" {
    const p = try compiledOf(head ++
        \\request {
        \\  doc slot s 8
        \\  doc slot t 8
        \\  doc slot u 8
        \\  doc counter n
        \\  proc again { mark t }
        \\  on string a { if last { mark s mark s } }
        \\  on string b { mark t do again }
        \\  on number a { mark s mark s }
        \\  on string c { mark u if last { reset u mark u } }
        \\  on string d { mark s take t mark u if last { mark u } }
        \\  on begin number bool null d { take t }
        \\  on document end {
        \\    if s one { add n 1 } if s unclear { add n 2 }
        \\    if t one { add n 10 } if t unclear { add n 20 }
        \\    if u one { add n 100 } if u unclear { add n 200 }
        \\    account messages n
        \\  }
        \\}
    );
    defer gpa.destroy(p);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for ([_][2][]const u8{
        .{ "{\"a\":\"text\"}", "program.messages=2\n" },
        .{ "{\"b\":\"text\"}", "program.messages=20\n" },
        .{ "{\"a\":7}", "program.messages=2\n" },
        // A slot set back is written again from nothing.
        .{ "{\"c\":\"text\"}", "program.messages=100\n" },
        .{ "{\"d\":\"text\"}", "program.messages=211\n" },
        // What was written before the string counts.
        .{ "{\"b\":\"\",\"d\":\"text\"}", "program.messages=221\n" },
        .{ "{\"d\":\"one\",\"a\":\"two\"}", "program.messages=212\n" },
    }) |case| {
        for (1..case[0].len + 1) |size| {
            errdefer std.log.err("{s} in pieces of {d}", .{ case[0], size });
            try readInPieces(p, .request, .json, case[0], size, &out);
            try testing.expectEqualStrings(case[1], out.items);
        }
    }
}

test "first and base64 inspect streamed string pieces regardless of chunking and are refused on non-string events" {
    try testing.expectError(error.WrongPlace, compileText(head ++ "request {\n  on begin a if first { }\n}\n"));
    try testing.expectError(error.WrongPlace, compileText(head ++ "request {\n  on number a if base64 { }\n}\n"));
    const p = try compiledOf(head ++
        \\request {
        \\  doc flag bad
        \\  doc counter bad_strings
        \\  on string a {
        \\    if first { unset bad }
        \\    if not base64 { set bad }
        \\    if last and bad { add bad_strings 1 }
        \\  }
        \\  on document end { account messages bad_strings }
        \\}
    );
    defer gpa.destroy(p);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const doc = "{\"a\":[\"JVBERi0x+/_-==\",\"   https://x\",\"\"]}";
    for (1..doc.len + 1) |size| {
        errdefer std.log.err("in pieces of {d}", .{size});
        try readInPieces(p, .request, .json, doc, size, &out);
        try testing.expectEqualStrings("program.messages=1\n", out.items);
    }
}
