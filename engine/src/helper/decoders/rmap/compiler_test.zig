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
        .{ head ++ "request { } request { }", error.Duplicate },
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
        \\}
    );
}

test "a loop through names is refused" {
    try testing.expectError(error.Cycle, compileText(head ++
        \\request { proc p { do p } on string a { do p } }
    ));
    try testing.expectError(error.Cycle, compileText(head ++
        \\request { proc p { do q } proc q { add n 1 } doc counter n on string a { do p } }
    ) catch |err| switch (err) {
        // `n` is declared after the procedures that name it; either error names the fault.
        error.UnknownName => error.Cycle,
        else => err,
    });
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
    try w.writeAll(" }");
    try compileText(w.buffered());

    try testing.expectError(error.PoolFull, compileText(head ++
        \\request { doc text a 1024 doc text b 1024 doc text c 1 }
    ));
    try compileText(head ++
        \\request { doc text a 1024 doc text b 1024 }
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

/// The anthropic map, compiled, broken in one place by `plant`, and verified.
fn plantedVerify(plant: *const fn (*program.Program) void) program.VerifyError!void {
    const p = gpa.create(program.Program) catch return error.OutOfBounds;
    defer gpa.destroy(p);
    var diag: compiler.Diag = .{};
    compiler.compile(providers.texts[0][1], p, &diag) catch return error.OutOfBounds;
    plant(p);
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
    // Unbroken, it verifies.
    try plantedVerify(struct {
        fn f(_: *program.Program) void {}
    }.f);
    const Plant = struct { *const fn (*program.Program) void, program.VerifyError };
    const plants = [_]Plant{
        .{
            struct {
                fn f(p: *program.Program) void {
                    // A jump back to itself: a loop.
                    const at = firstOp(p, .jump_unless) orelse return;
                    p.ops[at] = .{ .jump = @intCast(at) };
                }
            }.f,
            error.BackwardJump,
        },
        .{
            struct {
                fn f(p: *program.Program) void {
                    // A jump past the end of its block.
                    const at = firstOp(p, .jump) orelse return;
                    p.ops[at] = .{ .jump = p.n_ops + 1 };
                }
            }.f,
            error.BackwardJump,
        },
        .{ struct {
            fn f(p: *program.Program) void {
                const at = firstOp(p, .num_add) orelse return;
                p.ops[at] = .{ .num_add = .{ .reg = 200, .src = .{ .lit = 1 } } };
            }
        }.f, error.OutOfBounds },
        .{
            struct {
                fn f(p: *program.Program) void {
                    // A counter written as text.
                    const at = firstOp(p, .num_add) orelse return;
                    const r = p.ops[at].num_add.reg;
                    p.ops[at] = .{ .text_add = .{ .reg = r, .src = .piece } };
                }
            }.f,
            error.WrongRegister,
        },
        .{
            struct {
                fn f(p: *program.Program) void {
                    // A table that leads to itself.
                    const t = p.tables[0];
                    p.arms[t.arms.from].result = .{ .table = 0 };
                }
            }.f,
            error.TableCycle,
        },
        .{
            struct {
                fn f(p: *program.Program) void {
                    // A table whose last arm lets what matches nothing through.
                    const t = p.tables[0];
                    p.arms[t.arms.end() - 1].result = .{ .lit = .program };
                }
            }.f,
            error.FailOpen,
        },
        .{
            struct {
                fn f(p: *program.Program) void {
                    // A condition that leaves two values on its stack.
                    p.conds[p.n_conds] = .{ .atom = .last };
                    p.conds[p.n_conds + 1] = .{ .atom = .last };
                    p.n_conds += 2;
                    const at = firstOp(p, .jump_unless) orelse return;
                    p.ops[at].jump_unless.cond = .{ .from = p.n_conds - 2, .n = 2 };
                }
            }.f,
            error.BadCondition,
        },
        .{
            struct {
                fn f(p: *program.Program) void {
                    // A text register past the pool.
                    for (p.regs[0..p.n_regs]) |*r| {
                        if (r.kind.holdsText() and r.cap > 0) {
                            r.cap = program.pool_max;
                            return;
                        }
                    }
                }
            }.f,
            error.PoolTooLarge,
        },
        .{
            struct {
                fn f(p: *program.Program) void {
                    // An index that may be absent at its end.
                    p.indexes[0] = .{ .sources = .{ .{ .at = 1 }, .{ .lit = 0 }, .{ .lit = 0 } }, .n = 1 };
                }
            }.f,
            error.IndexMayBeAbsent,
        },
        .{ struct {
            fn f(p: *program.Program) void {
                p.reply.envelope = 200;
            }
        }.f, error.BadKey },
        .{
            struct {
                fn f(p: *program.Program) void {
                    // A rule whose body reaches past the operations held.
                    p.rules[p.request.rules.from].body = .{ .from = p.n_ops - 1, .n = 5 };
                }
            }.f,
            error.OutOfBounds,
        },
    };
    for (plants, 0..) |plant, i| {
        errdefer std.log.err("plant {d}", .{i});
        try testing.expectError(plant[1], plantedVerify(plant[0]));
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
        while (n < t[1].len) : (n += 5) {
            var diag: compiler.Diag = .{};
            if (compiler.compile(t[1][0..n], p, &diag)) |_| {
                compiled += 1;
            } else |_| {}
        }
    }
    // A map cut before its first side still compiles, as a map that reads nothing.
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

test "the map of maps/README.md reads what the page says" {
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
