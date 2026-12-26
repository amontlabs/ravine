//! The `ravine` command (`ravine-command`) against a live engine on a thread of the test, through
//! the client the app links, under `std.testing.allocator`, which fails a test that leaks a byte:
//!
//! - every action of the ten groups, with `--json` and as text, each JSON line held to the
//!   schema `--llms` gives it, and each refusal with its name and exit code 1; the panels' over
//!   a computer's record of model calls, as libravine_client hands them to the app;
//! - the exit codes as the program itself ends: 0 done, 1 refused or a failed check, 2 wrong
//!   arguments or another failure, 3 when no engine answers; with `--json`, the error as one
//!   line on standard error;
//! - `secrets add` reads the value at a terminal with its echo off, from standard input or from
//!   a descriptor, and the value is in no output, no argument and no file of the engine;
//! - `receipts export` prints the bytes `libravine_client` hands the app;
//! - `engine follow` prints the whole state, each event, and a `resync` and the whole state
//!   again when the engine comes back;
//! - `--llms` and `--schema` describe every action, and a command line made from an action's
//!   schema reads;
//! - a read opens no session: the engine's events and its record stay as they were, and as many
//!   reads as the engine holds sessions, and one more, evict no session of the app's;
//! - a receipt read and exported across a fork, and the engine's own record read, checked and
//!   held to its schema like a computer's.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const support = @import("support");
const command = @import("command");
const ravine = @import("ravine_client");
const ravine_bin = @import("ravine_bin");
const client_mod = @import("client");
const recipes = @import("recipes");

const api = engine.api;
const sys = io.sys;
const table = command.table;
const testing = std.testing;
const gpa = testing.allocator;
const expectHolds = support.expectHolds;
const expectLacks = support.expectLacks;
/// The form's version, `"v"`, as JSON writes it.
const form_v = std.fmt.comptimePrint("{d}", .{io.json.form_version});
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

// ---------------------------------------------------------------------------------------------
// Running the command
// ---------------------------------------------------------------------------------------------

const Ran = struct {
    code: u8,
    out: []u8,
    err: []u8,

    fn deinit(self: *const Ran) void {
        gpa.free(self.out);
        gpa.free(self.err);
    }

    /// Fails, saying what was printed, unless the command exited with `code`.
    fn expectCode(self: *const Ran, code: u8) !void {
        if (self.code == code) return;
        std.debug.print("exit {d}, not {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ self.code, code, self.out, self.err });
        return error.TestUnexpectedResult;
    }
};

const InOpts = struct {
    /// The program run in place of ssh, to reach a registered host.
    ssh: ?[:0]const u8 = null,
    stdin: sys.Fd = -1,
    stop: ?*const std.atomic.Value(bool) = null,
    out: ?*std.Io.Writer = null,
    err: ?*std.Io.Writer = null,
    cwd: []const u8 = "/tmp",
    /// How often the client tries again, 100 ms apart, an engine that is not there.
    retries: ?u32 = null,
};

/// Runs the command in this process, with `args` as its command line.
fn runArgs(args: []const []const u8, opts: InOpts) !Ran {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const env: io.default_data.TestEnv = .{ .pairs = &.{} };
    var world: command.World = .{
        .gpa = gpa,
        .out = opts.out orelse &out.writer,
        .err = opts.err orelse &err.writer,
        .env = env.env(),
        .stdin = opts.stdin,
        .cwd = opts.cwd,
        .stop = opts.stop,
        .follow_retries = 200,
    };
    if (opts.ssh) |path| world.client.ssh_path = path;
    if (opts.retries) |n| world.client.retries = n;
    const code = command.run(&world, args);
    const o = try out.toOwnedSlice();
    errdefer gpa.free(o);
    return .{ .code = code, .out = o, .err = try err.toOwnedSlice() };
}

/// Runs the command in this process on the engine whose data is at `data`.
fn runIn(data: []const u8, args: []const []const u8, opts: InOpts) !Ran {
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.appendSlice(gpa, &.{ "--data", data });
    try full.appendSlice(gpa, args);
    return runArgs(full.items, opts);
}

/// Runs the program `ravine` this build made, as a process, with `stdin` on its standard input.
fn runProgram(args: []const []const u8, stdin: ?[]const u8) !Ran {
    return runProgramWith(args, if (stdin) |bytes| .{ .bytes = bytes } else .none);
}

const Stdin = union(enum) { none, bytes: []const u8, closed };

/// Feeds `bytes` to a spawned child's standard input. A program that refuses its arguments or
/// finds no engine may exit and close the read end before the write runs, so `BrokenPipe` is
/// expected and the caller checks the child's exit code and standard error instead.
fn writeChildStdin(tio: std.Io, stdin_file: std.Io.File, bytes: []const u8) !void {
    stdin_file.writeStreamingAll(tio, bytes) catch |err| switch (err) {
        error.BrokenPipe => {},
        else => |e| return e,
    };
}

fn runProgramWith(args: []const []const u8, how: Stdin) !Ran {
    const tio = testing.io;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, ravine_bin.path);
    try argv.appendSlice(gpa, args);
    const stdin: ?[]const u8 = switch (how) {
        .bytes => |b| b,
        .none, .closed => null,
    };
    const stdin_io: std.process.SpawnOptions.StdIo = switch (how) {
        .bytes => .pipe,
        .none => .ignore,
        .closed => .close,
    };
    var child = try std.process.spawn(tio, .{
        .argv = argv.items,
        .stdin = stdin_io,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(tio);
    if (stdin) |bytes| {
        try writeChildStdin(tio, child.stdin.?, bytes);
        child.stdin.?.close(tio);
        child.stdin = null;
    }
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(gpa, tio, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    while (reader.fill(64, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try reader.checkAnyError();
    const term = try child.wait(tio);
    const out = try reader.toOwnedSlice(0);
    errdefer gpa.free(out);
    const err = try reader.toOwnedSlice(1);
    const code: u8 = switch (term) {
        .exited => |c| c,
        .signal, .stopped, .unknown => {
            gpa.free(err);
            return error.TestUnexpectedResult;
        },
    };
    return .{ .code = code, .out = out, .err = err };
}

/// The lines of `text`, each one JSON object of valid UTF-8 with the form's `"v":5`.
fn jsonLines(arena: std.mem.Allocator, text: []const u8) ![]ObjectMap {
    return jsonLinesOf(arena, text, io.json.form_version);
}

/// The lines of the record, as the record stores them: each with the record's own `"v"`, 1, or
/// 2 for a line whose source is inside the computer.
fn recordLines(arena: std.mem.Allocator, text: []const u8) ![]ObjectMap {
    return jsonLinesIn(arena, text, &.{ 1, 2 });
}

/// The lines of `text`, each one JSON object of valid UTF-8 with `"v"` as `version`.
fn jsonLinesOf(arena: std.mem.Allocator, text: []const u8, version: u16) ![]ObjectMap {
    return jsonLinesIn(arena, text, &.{version});
}

/// The lines of `text`, each one JSON object of valid UTF-8 with `"v"` one of `versions`.
fn jsonLinesIn(arena: std.mem.Allocator, text: []const u8, versions: []const i64) ![]ObjectMap {
    var out: std.ArrayList(ObjectMap) = .empty;
    if (text.len > 0) try testing.expect(std.mem.endsWith(u8, text, "\n"));
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try testing.expect(std.unicode.utf8ValidateSlice(line));
        const v = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
        try testing.expect(v == .object);
        try testing.expect(std.mem.indexOfScalar(i64, versions, v.object.get("v").?.integer) != null);
        try out.append(arena, v.object);
    }
    return out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------------------------------------
// The schemas of --llms, held against what the command prints
// ---------------------------------------------------------------------------------------------

/// The `$defs` of the manifest, which a `$ref` names.
var defs: ?ObjectMap = null;

/// Holds `value` to `schema`, for the parts of JSON Schema the manifest writes. Returns what
/// does not hold, or null.
fn violation(schema: Value, value: Value) ?[]const u8 {
    const s = switch (schema) {
        .bool => |b| return if (b) null else "a property that must not be there",
        .object => |o| o,
        else => return "a schema that is no object",
    };
    if (s.get("$ref")) |ref| {
        const name = ref.string["#/$defs/".len..];
        const target = (defs orelse return "a $ref with no $defs").get(name) orelse return "a $ref to nothing";
        return violation(target, value);
    }
    if (s.get("anyOf")) |any| {
        for (any.array.items) |branch| {
            if (violation(branch, value) == null) return null;
        }
        return "a value no branch of anyOf holds";
    }
    if (s.get("type")) |t| {
        const want = t.string;
        const ok = switch (value) {
            .null => std.mem.eql(u8, want, "null"),
            .bool => std.mem.eql(u8, want, "boolean"),
            .integer, .number_string => std.mem.eql(u8, want, "integer"),
            .float => false,
            .string => std.mem.eql(u8, want, "string"),
            .array => std.mem.eql(u8, want, "array"),
            .object => std.mem.eql(u8, want, "object"),
        };
        if (!ok) return "a value of another type";
    }
    if (s.get("const")) |c| {
        const same = switch (c) {
            .string => |cs| value == .string and std.mem.eql(u8, cs, value.string),
            .integer => |ci| value == .integer and ci == value.integer,
            else => false,
        };
        if (!same) return "a value other than the constant";
    }
    if (s.get("enum")) |e| {
        const found = for (e.array.items) |item| {
            if (value == .string and item == .string and std.mem.eql(u8, item.string, value.string)) break true;
            if (value == .integer and item == .integer and item.integer == value.integer) break true;
        } else false;
        if (!found) return "a word not in the enum";
    }
    if (s.get("maxLength")) |m| if (value.string.len > m.integer) return "a string too long";
    if (s.get("minLength")) |m| if (value.string.len < m.integer) return "a string too short";
    if (s.get("pattern")) |pat| {
        // Only `^[0-9a-f]{N}$` is written.
        const n = std.fmt.parseInt(usize, pat.string["^[0-9a-f]{".len .. pat.string.len - "}$".len], 10) catch return "a pattern this test does not read";
        if (value.string.len != n) return "hex of another length";
        for (value.string) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return "not hex";
    }
    if (s.get("minimum")) |m| if (value == .integer and m == .integer and value.integer < m.integer) return "a number too small";
    if (s.get("maximum")) |m| if (value == .integer and m == .integer and value.integer > m.integer) return "a number too large";
    if (s.get("items")) |items| {
        if (s.get("maxItems")) |m| if (value.array.items.len > m.integer) return "an array too long";
        if (s.get("minItems")) |m| if (value.array.items.len < m.integer) return "an array too short";
        for (value.array.items) |item| if (violation(items, item)) |v| return v;
    }
    if (s.get("properties")) |props| {
        var it = value.object.iterator();
        while (it.next()) |entry| {
            if (props.object.get(entry.key_ptr.*)) |sub| {
                if (violation(sub, entry.value_ptr.*)) |v| return v;
            } else if (s.get("additionalProperties")) |ap| {
                if (ap == .bool and !ap.bool) return "a property the schema does not name";
            }
        }
    }
    if (s.get("required")) |req| for (req.array.items) |name| {
        if (value.object.get(name.string) == null) return "a required property missing";
    };
    if (s.get("anyOf")) |any| {
        const one = for (any.array.items) |sub| {
            if (violation(sub, value) == null) break true;
        } else false;
        if (!one) return "none of anyOf";
    }
    if (s.get("allOf")) |all| for (all.array.items) |sub| if (violation(sub, value)) |v| return v;
    if (s.get("oneOf")) |one_of| {
        var n: usize = 0;
        for (one_of.array.items) |sub| {
            if (violation(sub, value) == null) n += 1;
        }
        if (n != 1) return "not exactly one of oneOf";
    }
    if (s.get("not")) |n| if (violation(n, value) == null) return "what not forbids";
    if (s.get("if")) |cond| if (violation(cond, value) == null) {
        if (s.get("then")) |then| if (violation(then, value)) |v| return v;
    };
    return null;
}

/// The manifest `--llms` prints, read.
const Manifest = struct {
    parsed: std.json.Parsed(Value),

    fn load() !Manifest {
        const ran = try runArgs(&.{"--llms"}, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        const parsed = try std.json.parseFromSlice(Value, gpa, ran.out, .{});
        defs = parsed.value.object.get("$defs").?.object;
        return .{ .parsed = parsed };
    }

    fn deinit(self: *Manifest) void {
        defs = null;
        self.parsed.deinit();
    }

    fn action(self: *const Manifest, group: []const u8, name: []const u8) !ObjectMap {
        for (self.parsed.value.object.get("groups").?.array.items) |g| {
            if (!std.mem.eql(u8, g.object.get("name").?.string, group)) continue;
            for (g.object.get("actions").?.array.items) |a| {
                // The command reads `-` as `_`, and so does this lookup.
                if (command.parse.sameName(name, a.object.get("name").?.string)) return a.object;
            }
        }
        return error.TestUnexpectedResult;
    }

    /// Fails unless every line of `out` holds to the line schema of `group name`.
    fn expectLinesHold(self: *const Manifest, group: []const u8, name: []const u8, out: []const u8) !void {
        const a = try self.action(group, name);
        const schema = a.get("output").?.object.get("line").?;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var it = std.mem.splitScalar(u8, out, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const v = try std.json.parseFromSliceLeaky(Value, arena_state.allocator(), line, .{});
            if (violation(schema, v)) |why| {
                std.debug.print("ravine {s} {s}: {s}\n{s}\n", .{ group, name, why, line });
                return error.TestUnexpectedResult;
            }
        }
    }

    /// Fails unless an error line on standard error holds to the manifest's error line.
    fn expectErrorHolds(self: *const Manifest, err: []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const v = try std.json.parseFromSliceLeaky(Value, arena_state.allocator(), std.mem.trimEnd(u8, err, "\n"), .{});
        if (violation(self.parsed.value.object.get("error_line").?, v)) |why| {
            std.debug.print("{s}\n{s}\n", .{ why, err });
            return error.TestUnexpectedResult;
        }
        // Its name is one the manifest lists, with the same exit code.
        const name = v.object.get("error").?.string;
        for (self.parsed.value.object.get("errors").?.array.items) |e| {
            if (!std.mem.eql(u8, e.object.get("name").?.string, name)) continue;
            try testing.expectEqual(e.object.get("exit").?.integer, v.object.get("exit").?.integer);
            return;
        }
        std.debug.print("an error the manifest does not list: {s}\n", .{name});
        return error.TestUnexpectedResult;
    }
};

/// A session of the suite on a live engine: runs a command with `--json`, holds each line to
/// its schema, and reads them.
const Live = struct {
    data: []const u8,
    manifest: *const Manifest,
    arena: std.mem.Allocator,

    /// Runs `group name args... --json`, which must exit 0, and returns its lines.
    fn lines(self: *const Live, group: []const u8, name: []const u8, args: []const []const u8) ![]ObjectMap {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ group, name });
        try full.appendSlice(gpa, args);
        try full.append(gpa, "--json");
        const ran = try runIn(self.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        // `secrets attach` says on standard error what the secret's hosts still need, one JSON
        // line each; every other action says nothing there when it succeeds.
        if (std.mem.eql(u8, group, "secrets") and std.mem.eql(u8, name, "attach")) {
            for (try jsonLines(self.arena, try self.arena.dupe(u8, ran.err))) |w| {
                try testing.expect(w.get("warning").? == .string and w.get("message").? == .string);
            }
        } else try testing.expectEqualStrings("", ran.err);
        try self.manifest.expectLinesHold(group, name, ran.out);
        const record = std.mem.eql(u8, group, "record") and std.mem.eql(u8, name, "query");
        return jsonLinesOf(self.arena, try self.arena.dupe(u8, ran.out), if (record) 1 else io.json.form_version);
    }

    fn one(self: *const Live, group: []const u8, name: []const u8, args: []const []const u8) !ObjectMap {
        const got = try self.lines(group, name, args);
        try testing.expectEqual(@as(usize, 1), got.len);
        return got[0];
    }

    /// Runs `group name args...` as text, which must exit 0, and returns what it printed.
    fn text(self: *const Live, group: []const u8, name: []const u8, args: []const []const u8) ![]const u8 {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ group, name });
        try full.appendSlice(gpa, args);
        const ran = try runIn(self.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        return self.arena.dupe(u8, ran.out);
    }

    /// Runs `group name args...` as text, which must exit 0, and returns what it printed on its
    /// standard output and error.
    fn textErr(self: *const Live, group: []const u8, name: []const u8, args: []const []const u8) !struct { out: []const u8, err: []const u8 } {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ group, name });
        try full.appendSlice(gpa, args);
        const ran = try runIn(self.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        return .{ .out = try self.arena.dupe(u8, ran.out), .err = try self.arena.dupe(u8, ran.err) };
    }

    /// Runs `group name args...` with and without `--json`: both are refused with `code`, exit
    /// 1, and with `--json` the error is one line that holds to its schema.
    fn refused(self: *const Live, group: []const u8, name: []const u8, args: []const []const u8, code: api.ErrorCode) !void {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ group, name });
        try full.appendSlice(gpa, args);
        {
            const ran = try runIn(self.data, full.items, .{});
            defer ran.deinit();
            try ran.expectCode(1);
            try testing.expectEqualStrings("", ran.out);
            try expectHolds(ran.err, @tagName(code));
            try testing.expect(std.mem.startsWith(u8, ran.err, "ravine: "));
        }
        try full.append(gpa, "--json");
        const ran = try runIn(self.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try testing.expectEqualStrings("", ran.out);
        try self.manifest.expectErrorHolds(ran.err);
        const err = (try jsonLines(self.arena, try self.arena.dupe(u8, ran.err)))[0];
        try testing.expectEqualStrings(@tagName(code), err.get("error").?.string);
    }
};

/// Runs `group name args...` with and without `--json`: both are wrong arguments, exit 2, said
/// before the engine is asked: `word` is no value the action takes; with `--json` the error is
/// `usage`.
fn badArgument(live: *const Live, group: []const u8, name: []const u8, args: []const []const u8, word: []const u8) !void {
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.appendSlice(gpa, &.{ group, name });
    try full.appendSlice(gpa, args);
    {
        const ran = try runIn(live.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(2);
        var buf: [128]u8 = undefined;
        try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "does not take `{s}`", .{word}));
    }
    try full.append(gpa, "--json");
    const ran = try runIn(live.data, full.items, .{});
    defer ran.deinit();
    try ran.expectCode(2);
    try live.manifest.expectErrorHolds(ran.err);
    try expectHolds(ran.err, "\"error\":\"usage\",\"exit\":2");
}

/// Runs `group name args...` with and without `--json`: both are refused with `code`, exit 1,
/// said before the engine is asked: `word` is a text the engine's validation refuses whatever its
/// state; with `--json` the error is `code`.
fn refusedUnsent(live: *const Live, group: []const u8, name: []const u8, args: []const []const u8, word: []const u8, code: api.ErrorCode) !void {
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.appendSlice(gpa, &.{ group, name });
    try full.appendSlice(gpa, args);
    {
        const ran = try runIn(live.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try testing.expectEqualStrings("", ran.out);
        var buf: [128]u8 = undefined;
        try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "does not take `{s}`", .{word}));
        try expectHolds(ran.err, @tagName(code));
    }
    try full.append(gpa, "--json");
    const ran = try runIn(live.data, full.items, .{});
    defer ran.deinit();
    try ran.expectCode(1);
    try testing.expectEqualStrings("", ran.out);
    try live.manifest.expectErrorHolds(ran.err);
    var buf: [128]u8 = undefined;
    try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "\"error\":\"{s}\",\"exit\":1", .{@tagName(code)}));
}

/// Ruling 2.11: a time in nanoseconds, `X_ns`, is printed with its RFC 3339 text beside it, `X`,
/// which names the same nanosecond: a reader that takes the number as a double loses its last
/// digits, and the text keeps them.
fn expectTimeText(o: ObjectMap, comptime name: []const u8) !void {
    const ns = int(o, name ++ "_ns");
    var buf: [30]u8 = undefined;
    try testing.expectEqualStrings(io.json.rfc3339(&buf, ns), str(o, name));
    try testing.expectEqual(@as(?i64, ns), io.json.parseRfc3339(str(o, name)));
}

fn int(o: ObjectMap, name: []const u8) i64 {
    return o.get(name).?.integer;
}

fn str(o: ObjectMap, name: []const u8) []const u8 {
    return o.get(name).?.string;
}

fn dataOf(o: ObjectMap) ObjectMap {
    return o.get("data").?.object;
}

fn num(buf: []u8, n: anytype) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{n}) catch unreachable;
}

// ---------------------------------------------------------------------------------------------
// The JSON lines, as the C interface writes the same values
// ---------------------------------------------------------------------------------------------

test "W4A-J1: ravine --json writes a path, an export's text and an error as libravine_client writes text" {
    // Paths an export can be written to: a byte that is no UTF-8, as a Linux file system takes
    // in a name; a C1 control, the terminal's CSI; a bidi control; a line separator.
    const paths = [_][]const u8{ "/data/r\xff.md", "/data/\xc2\x9b2J.md", "/data/\u{202e}dm.exe", "/data/a\u{2028}b.md" };
    var failures: usize = 0;
    for (paths) |path| {
        var got: std.Io.Writer.Allocating = .init(gpa);
        defer got.deinit();
        try command.jsonl.exportWritten(&got.writer, path);
        // What `ravine_receipts_export` hands the app for the same answer of the engine.
        const written: api.ExportResult = .{ .written = try api.Path.init(path) };
        var want: std.Io.Writer.Allocating = .init(gpa);
        defer want.deinit();
        var jw: io.json.Stringify = .{ .writer = &want.writer };
        try io.json.writeVersioned(&jw, api.ExportResult, &written);
        try want.writer.writeAll("\n");
        if (!std.mem.eql(u8, want.written(), got.written())) {
            std.debug.print("exportWritten({f}):\n  ravine --json: {f}  the C interface: {f}", .{ std.ascii.hexEscape(path, .lower), std.ascii.hexEscape(got.written(), .lower), std.ascii.hexEscape(want.written(), .lower) });
            failures += 1;
        }
    }
    // The text of an export and an error's message: one JSON string each, of valid UTF-8, with
    // nothing a terminal reads as a command, as `json.writeString` promises every string.
    const texts = [_][]const u8{ "# Receipt\n\xc2\x9b2J\xff", "line\u{2028}two\u{202e}" };
    for (texts) |text| {
        var got: std.Io.Writer.Allocating = .init(gpa);
        defer got.deinit();
        try command.jsonl.exportText(&got.writer, text);
        try command.jsonl.errorLine(&got.writer, "usage", .failed, text);
        if (!io.printable.allShown(got.written(), false) or std.mem.indexOf(u8, got.written(), "[") != null) {
            std.debug.print("exportText and errorLine wrote: {f}", .{std.ascii.hexEscape(got.written(), .lower)});
            failures += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

// ---------------------------------------------------------------------------------------------
// Every action
// ---------------------------------------------------------------------------------------------

test "every action of the nine groups, as JSON lines and as text, with its exit code" {
    var tmp = try support.TmpDir.make("cmd-all");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    const d = tmp.path();
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    var b3: [24]u8 = undefined;

    // engine
    const status = try live.one("engine", "status", &.{});
    try testing.expectEqual(@as(i64, api.version), int(status, "version"));
    try testing.expectEqual(@as(i64, 0), int(status, "computers_count"));
    try expectHolds(try live.text("engine", "status", &.{}), "computers_count     0\n");

    // computers
    const setup = try live.one("computers", "setup", &.{ "main", "limited" });
    try testing.expectEqualStrings("computer", str(setup, "kind"));
    const main = int(dataOf(setup), "computer");
    const m = num(&b1, main);
    try support.waitIdle(d);
    const listed = try live.lines("computers", "list", &.{});
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("main", str(listed[0], "name"));
    try testing.expectEqualStrings("stopped", str(listed[0], "state"));
    try expectHolds(try live.text("computers", "list", &.{}), "id  name  state    network_mode");
    // A name the engine's validation refuses is refused by name, said before the engine is asked.
    try refusedUnsent(&live, "computers", "setup", &.{ "Main", "open" }, "Main", .invalid_input);
    try live.refused("computers", "pause", &.{m}, .invalid_state);
    for ([_][2][]const u8{ .{ "start", "running" }, .{ "pause", "paused" }, .{ "resume", "running" }, .{ "stop", "stopped" } }) |step| {
        const accepted = try live.one("computers", step[0], &.{m});
        try testing.expectEqualStrings("op", str(accepted, "kind"));
        try support.waitIdle(d);
        try testing.expectEqualStrings(step[1], str(try live.one("computers", "get", &.{m}), "state"));
    }
    try expectHolds(try live.text("computers", "get", &.{m}), "name               main\n");
    try live.refused("computers", "get", &.{"99"}, .unknown_computer);
    try live.refused("computers", "ssh_info", &.{m}, .not_supported_in_mvp);
    try live.refused("computers", "ssh-info", &.{"99"}, .unknown_computer);

    // network
    _ = try live.one("network", "set_mode", &.{ m, "closed" });
    try support.waitIdle(d);
    try testing.expectEqualStrings("op", str(try live.one("network", "allow_host", &.{ m, "pypi.org" }), "kind"));
    try support.waitIdle(d);
    // A host already allowed: nothing is started, and the text says so.
    try testing.expectEqualStrings("unchanged", str(try live.one("network", "allow-host", &.{ m, "pypi.org" }), "kind"));
    try expectHolds(try live.text("network", "allow_host", &.{ m, "pypi.org" }), "Nothing was started");
    const hosts = try live.one("network", "list_hosts", &.{m});
    try testing.expectEqualStrings("pypi.org", hosts.get("allowed").?.array.items[0].string);
    _ = try live.one("network", "revoke_host", &.{ m, "pypi.org" });
    try support.waitIdle(d);
    try testing.expectEqual(@as(usize, 0), (try live.one("network", "list_hosts", &.{m})).get("allowed").?.array.items.len);
    try testing.expectEqualStrings("closed", str(try live.one("computers", "get", &.{m}), "network_mode"));
    try live.refused("network", "list_hosts", &.{"99"}, .unknown_computer);
    // A host the engine's validation refuses whatever its state: refused by name, never sent.
    try refusedUnsent(&live, "network", "revoke_host", &.{ m, "localhost" }, "localhost", .invalid_host);
    try refusedUnsent(&live, "network", "allow_host", &.{ m, "192.168.1.10" }, "192.168.1.10", .invalid_host);

    // rules and asks
    try testing.expectEqualStrings("op", str(try live.one("network", "add-rule", &.{ m, "no-ads", "deny", "ads.example", "--reason", "no ads" }), "kind"));
    try support.waitIdle(d);
    const rules = try live.one("network", "list-rules", &.{m});
    try testing.expect(!rules.get("ask_unlisted").?.bool);
    const rule = rules.get("rows").?.array.items[0].object;
    try testing.expectEqualStrings("no-ads", str(rule, "id"));
    try testing.expectEqualStrings("deny", str(rule, "action"));
    try testing.expectEqualStrings("no ads", str(rule, "reason"));
    try expectHolds(try live.text("network", "list-rules", &.{m}), "rows (1)");
    // `ask-` names the rules answers add: refused by name, never sent.
    try live.refused("network", "add-rule", &.{ m, "ask-1", "allow", "pypi.org" }, .invalid_input);
    _ = try live.one("network", "remove-rule", &.{ m, "no-ads" });
    try support.waitIdle(d);
    // A tool rule: it names the tools of a model call it matches, and no method or path.
    _ = try live.one("network", "add-rule", &.{ m, "hold-fetch", "hold", "api.anthropic.com", "--tool", "versioned_prefix", "--tool-kind", "web_fetch_" });
    try support.waitIdle(d);
    const tool_rule = (try live.one("network", "list-rules", &.{m})).get("rows").?.array.items[0].object;
    try testing.expectEqualStrings("hold-fetch", str(tool_rule, "id"));
    try testing.expectEqualStrings("versioned_prefix", str(tool_rule.get("tool").?.object, "kind"));
    try testing.expectEqualStrings("web_fetch_", str(tool_rule.get("tool").?.object, "data"));
    try live.refused("network", "add-rule", &.{ m, "t2", "deny", "api.anthropic.com", "--tool", "any", "--tool-kind", "x" }, .invalid_input);
    try live.refused("network", "add-rule", &.{ m, "t3", "deny", "api.anthropic.com", "--tool", "any", "--method", "POST" }, .invalid_input);
    _ = try live.one("network", "remove-rule", &.{ m, "hold-fetch" });
    try support.waitIdle(d);
    _ = try live.one("network", "ask-unlisted", &.{ m, "on" });
    try support.waitIdle(d);
    try testing.expect((try live.one("network", "list-rules", &.{m})).get("ask_unlisted").?.bool);
    const asks = try live.one("network", "list-asks", &.{m});
    try testing.expectEqual(@as(usize, 0), asks.get("rows").?.array.items.len);
    try live.refused("network", "answer-ask", &.{ m, "0000000000000000000000000000000000000000000000000000000000000000", "1", "allow_once", "0" }, .expired);

    // secrets, the value given on a descriptor
    const value = "tok_0123456789";
    var fds: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    try sys.writeAll(fds[1], value ++ "\n");
    sys.close(fds[1]);
    const added = try live.one("secrets", "add", &.{ "github", "--host", "api.github.com", "--value-fd", num(&b2, fds[0]) });
    sys.close(fds[0]);
    try testing.expectEqualStrings("secret", str(added, "kind"));
    try testing.expectEqualStrings("github", str(dataOf(added), "name"));
    const secret = num(&b2, int(dataOf(added), "secret"));
    const attached = try live.one("secrets", "attach", &.{ secret, m, "GITHUB_TOKEN" });
    try testing.expectEqualStrings("ravine-secret-0000000000000001", str(dataOf(attached), "placeholder"));
    try support.waitIdle(d);
    const secrets = try live.lines("secrets", "list", &.{});
    try testing.expectEqual(@as(usize, 1), secrets.len);
    try testing.expectEqual(main, secrets[0].get("attached_computers").?.array.items[0].integer);
    try expectLacks(try live.text("secrets", "list", &.{}), "tok_");
    // Attaching turns on nothing it is not told to. As text it says what the secret's host still
    // needs: on a closed computer, that nothing is sent at all.
    _ = try live.one("secrets", "detach", &.{ secret, m });
    try support.waitIdle(d);
    const closed_attach = try live.textErr("secrets", "attach", &.{ secret, m, "GITHUB_TOKEN" });
    try expectHolds(closed_attach.err, "network is closed");
    try expectHolds(closed_attach.err, "network read-host");
    try expectLacks(closed_attach.err, "allow-host");
    try support.waitIdle(d);
    _ = try live.one("secrets", "detach", &.{ secret, m });
    _ = try live.one("network", "set_mode", &.{ m, "limited" });
    try support.waitIdle(d);
    const plain = try live.textErr("secrets", "attach", &.{ secret, m, "GITHUB_TOKEN" });
    try expectHolds(plain.err, "does not allow api.github.com");
    try expectHolds(plain.err, "ravine network read-host");
    try support.waitIdle(d);
    const untouched = try live.one("network", "list_hosts", &.{m});
    try testing.expectEqual(@as(usize, 0), untouched.get("allowed").?.array.items.len);
    try testing.expectEqual(@as(usize, 0), untouched.get("read").?.array.items.len);
    _ = try live.one("secrets", "detach", &.{ secret, m });
    try support.waitIdle(d);
    // With --allow and --read, the host is allowed, then read, each in force before the attach.
    const both = try live.lines("secrets", "attach", &.{ secret, m, "GITHUB_TOKEN", "--allow", "--read" });
    try testing.expectEqual(@as(usize, 3), both.len);
    try testing.expectEqualStrings("op", str(both[0], "kind"));
    try testing.expectEqualStrings("op", str(both[1], "kind"));
    try testing.expectEqualStrings("attachment", str(both[2], "kind"));
    try support.waitIdle(d);
    const opened = try live.one("network", "list_hosts", &.{m});
    try testing.expectEqualStrings("api.github.com", opened.get("allowed").?.array.items[0].string);
    try testing.expectEqualStrings("api.github.com", opened.get("read").?.array.items[0].string);
    try expectHolds(try live.text("network", "list_hosts", &.{m}), "read");
    // Reading is its own setting: read again changes nothing, unread leaves the host allowed.
    try testing.expectEqualStrings("unchanged", str(try live.one("network", "read-host", &.{ m, "api.github.com" }), "kind"));
    try testing.expectEqualStrings("op", str(try live.one("network", "unread-host", &.{ m, "api.github.com" }), "kind"));
    try support.waitIdle(d);
    const unread = try live.one("network", "list_hosts", &.{m});
    try testing.expectEqual(@as(usize, 0), unread.get("read").?.array.items.len);
    try testing.expectEqualStrings("api.github.com", unread.get("allowed").?.array.items[0].string);
    try refusedUnsent(&live, "network", "read_host", &.{ m, "localhost" }, "localhost", .invalid_host);
    // An attach the engine refuses turns nothing on: the same variable is taken on the computer.
    _ = try live.one("network", "unread-host", &.{ m, "api.github.com" });
    try support.waitIdle(d);
    try live.refused("secrets", "attach", &.{ secret, m, "GITHUB_TOKEN", "--allow", "--read" }, .invalid_input);
    try testing.expectEqual(@as(usize, 0), (try live.one("network", "list_hosts", &.{m})).get("read").?.array.items.len);
    // With --json, what is still needed comes as JSON lines on standard error, stdout untouched.
    _ = try live.one("secrets", "detach", &.{ secret, m });
    try support.waitIdle(d);
    _ = try live.one("network", "set_mode", &.{ m, "open" });
    try support.waitIdle(d);
    {
        const ran = try runIn(d, &.{ "secrets", "attach", secret, m, "GITHUB_TOKEN", "--allow", "--json" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqual(@as(usize, 1), (try jsonLines(arena_state.allocator(), try arena_state.allocator().dupe(u8, ran.out))).len);
        try expectHolds(ran.err, "\"warning\":\"allow_not_limited\"");
        try expectHolds(ran.err, "\"warning\":\"host_not_read\",\"computer\":");
        try expectLacks(ran.err, "host_not_allowed");
    }
    try support.waitIdle(d);
    _ = try live.one("network", "revoke_host", &.{ m, "api.github.com" });
    _ = try live.one("network", "set_mode", &.{ m, "closed" });
    try support.waitIdle(d);
    _ = try live.one("secrets", "detach", &.{ secret, m });
    try support.waitIdle(d);
    try live.refused("secrets", "detach", &.{ secret, m }, .invalid_input);
    _ = try live.one("secrets", "delete", &.{secret});
    try support.waitIdle(d);
    try testing.expectEqual(@as(usize, 0), (try live.lines("secrets", "list", &.{})).len);
    try testing.expectEqualStrings("No secret.\n", try live.text("secrets", "list", &.{}));
    try live.refused("secrets", "delete", &.{secret}, .unknown_secret);

    // checkpoints
    const cp1 = int(dataOf(try live.one("checkpoints", "create", &.{ m, "--label", "first" })), "checkpoint");
    try support.waitIdle(d);
    const cp2 = int(dataOf(try live.one("checkpoints", "create", &.{m})), "checkpoint");
    try support.waitIdle(d);
    _ = try live.one("checkpoints", "restore", &.{ m, num(&b2, cp1) });
    try support.waitIdle(d);
    try live.refused("checkpoints", "restore", &.{ m, "99" }, .unknown_checkpoint);
    const cp3 = int(dataOf(try live.one("checkpoints", "create", &.{m})), "checkpoint");
    try support.waitIdle(d);
    const checkpoints = try live.lines("checkpoints", "list", &.{m});
    // The restore saved where main was first: 3 descends from the second.
    try testing.expectEqual(@as(usize, 4), checkpoints.len);
    try testing.expectEqualStrings("first", str(checkpoints[0], "label"));
    try testing.expectEqual(cp2, int(checkpoints[2], "parent"));
    try testing.expectEqual(cp3, int(checkpoints[3], "id"));
    try testing.expectEqual(cp1, int(checkpoints[3], "parent"));
    for (checkpoints) |row| try expectTimeText(row, "created_at");
    try expectHolds(try live.text("checkpoints", "list", &.{m}), "first");
    const forked = try live.one("checkpoints", "fork", &.{ m, num(&b2, cp2), "fork" });
    const fork = int(dataOf(forked), "computer");
    try support.waitIdle(d);
    try live.refused("checkpoints", "fork", &.{ m, num(&b2, cp2), "fork" }, .invalid_input);
    try live.refused("checkpoints", "diff", &.{ m, num(&b2, cp1), num(&b3, cp2) }, .not_supported_in_mvp);
    try live.refused("checkpoints", "diff", &.{ "99", num(&b2, cp1), num(&b3, cp2) }, .unknown_computer);
    // A fork is a peer that names the computer and the checkpoint it was made from.
    const fork_row = try live.one("computers", "get", &.{num(&b2, fork)});
    try testing.expectEqual(main, int(fork_row, "parent_computer"));
    try testing.expectEqual(cp2, int(fork_row, "parent_checkpoint"));
    try testing.expect((try live.one("computers", "get", &.{m})).get("parent_computer").? == .null);
    try expectHolds(try live.text("computers", "get", &.{m}), "parent_computer    none\n");
    // A receipt across the fork: from a checkpoint of main at or before the fork's, to one of the
    // fork's; never from a checkpoint of main taken after it.
    const fork_cp = int(dataOf(try live.one("checkpoints", "create", &.{num(&b2, fork)})), "checkpoint");
    try support.waitIdle(d);
    var b4: [24]u8 = undefined;
    var b5: [24]u8 = undefined;
    const span = [_][]const u8{ "--computer", num(&b2, fork), "--from", num(&b3, cp1), "--to", num(&b4, fork_cp) };
    const across = try live.one("receipts", "get", &span);
    try testing.expectEqual(fork, int(across.get("summary").?.object, "computer"));
    try testing.expectEqual(cp1, int(across.get("summary").?.object, "from"));
    try testing.expectEqual(fork_cp, int(across.get("summary").?.object, "to"));
    try testing.expect(std.mem.startsWith(u8, try live.text("receipts", "export", &(span ++ [_][]const u8{ "--format", "jsonl" })), "{\"v\":3,"));
    try live.refused("receipts", "get", &.{ "--computer", num(&b2, fork), "--from", num(&b3, cp3), "--to", num(&b5, fork_cp) }, .unknown_checkpoint);
    try live.refused("receipts", "export", &.{ "--computer", num(&b2, fork), "--from", num(&b3, cp3), "--to", num(&b5, fork_cp) }, .unknown_checkpoint);

    // links: only a computer that runs and is not closed asks; main's second helper does.
    _ = try live.one("network", "set_mode", &.{ m, "limited" });
    _ = try live.one("computers", "start", &.{m});
    try support.waitIdle(d);
    for ([_][]const u8{ "https://example.com/auth", "https://example.com/auth", "https://example.com/auth?redirect_uri=http://localhost:50946/cb" }) |url| {
        try mock.observe(.{ .link_requested = .{ .computer = @fromBackingInt(@intCast(main)), .helper_gen = 2, .url = try api.Url.init(url) } });
    }
    var links: []ObjectMap = &.{};
    var backoff: support.Backoff = .{};
    const wait_t0 = sys.tryAwakeNs() catch 0;
    while (links.len < 3) {
        if ((sys.tryAwakeNs() catch 0) -| wait_t0 >= 2 * std.time.ns_per_s) return error.Timeout;
        backoff.wait();
        links = try live.lines("links", "list_pending", &.{});
    }
    try testing.expectEqualStrings("https://example.com/auth", str(links[0], "url"));
    try expectHolds(try live.text("links", "list-pending", &.{}), "https://example.com/auth");
    _ = try live.one("links", "approve", &.{num(&b2, int(links[0], "id"))});
    try testing.expectEqualStrings("link_denied", str(try live.one("links", "deny", &.{num(&b2, int(links[1], "id"))}), "kind"));
    const callback = try live.one("links", "approve", &.{num(&b2, int(links[2], "id"))});
    try testing.expectEqualStrings("link_callback", str(callback, "kind"));
    try testing.expectEqual(@as(i64, 50946), int(dataOf(callback), "host_port"));
    try support.waitIdle(d);
    try testing.expectEqualStrings("No link waits.\n", try live.text("links", "list_pending", &.{}));
    try live.refused("links", "approve", &.{num(&b2, int(links[0], "id"))}, .unknown_link);

    // ports: a sign-in's callback opens only with its link, and is no kind `ports open` takes; a
    // forward, the default, and the preview open by hand at the lowest ports of your Mac the
    // engine gives, each listed with its address.
    const forward = try live.one("ports", "open", &.{ m, "8081" });
    try testing.expectEqual(@as(i64, 20000), int(dataOf(forward), "host_port"));
    const preview = try live.one("ports", "open", &.{ m, "0", "preview" });
    try testing.expectEqual(@as(i64, 20001), int(dataOf(preview), "host_port"));
    try support.waitIdle(d);
    try live.refused("ports", "open", &.{ m, "8081", "forward" }, .port_busy);
    try testing.expectEqual(@as(usize, 3), (try live.lines("ports", "list", &.{})).len);
    try testing.expectEqual(@as(usize, 3), (try live.lines("ports", "list", &.{m})).len);
    try testing.expectEqual(@as(usize, 0), (try live.lines("ports", "list", &.{num(&b2, fork)})).len);
    const ports_listed = try live.text("ports", "list", &.{});
    // Only the forward has an address: the callback and the preview proxy are named by their
    // port of your Mac.
    try expectHolds(ports_listed, ": sign-in callback, open, on port 50946 of your Mac, for a link you approved.\n");
    try expectHolds(ports_listed, ": preview proxy, open, on port 20001 of your Mac, opened by you.\n");
    try expectHolds(ports_listed, ": port 8081, open, at http://8081.c");
    try expectHolds(ports_listed, ".localhost:20000, opened by you.\n");
    try testing.expect(std.mem.indexOf(u8, ports_listed, "http://0.c") == null);
    try testing.expect(std.mem.indexOf(u8, ports_listed, "http://50946.c") == null);
    // Pre-grants: a range, one overlapping it refused, revoked only as granted.
    _ = try live.one("ports", "grant", &.{ m, "3000-3001" });
    try live.refused("ports", "grant", &.{ m, "3001" }, .port_grant_overlaps);
    try expectHolds(try live.text("ports", "list", &.{m}), "ports 3000-3001 pre-granted.");
    try live.refused("ports", "grant", &.{ m, "3001-3000" }, .invalid_input);
    // Ports below 1024 are root's: no pre-grant or revoke names them.
    try live.refused("ports", "grant", &.{ m, "80" }, .invalid_input);
    try live.refused("ports", "grant", &.{ m, "1-2000" }, .invalid_input);
    try live.refused("ports", "revoke", &.{ m, "1023" }, .invalid_input);
    _ = try live.one("ports", "revoke", &.{ m, "3000-3001" });
    try live.refused("ports", "revoke", &.{ m, "3000-3001" }, .unknown_port_grant);
    const cb_port = num(&b3, int(dataOf(callback), "port"));
    var forward_buf: [24]u8 = undefined;
    var preview_buf: [24]u8 = undefined;
    _ = try live.one("ports", "close", &.{cb_port});
    _ = try live.one("ports", "close", &.{num(&forward_buf, int(dataOf(forward), "port"))});
    _ = try live.one("ports", "close", &.{num(&preview_buf, int(dataOf(preview), "port"))});
    try support.waitIdle(d);
    try testing.expectEqualStrings("No port is open, listened on or pre-granted.\n", try live.text("ports", "list", &.{}));
    try live.refused("ports", "close", &.{cb_port}, .unknown_port);

    // A computer is dropped once it is stopped, a fork as any other.
    _ = try live.one("computers", "start", &.{num(&b2, fork)});
    try support.waitIdle(d);
    try live.refused("computers", "drop", &.{num(&b2, fork)}, .computer_running);
    _ = try live.one("computers", "stop", &.{num(&b2, fork)});
    try support.waitIdle(d);
    _ = try live.one("computers", "drop", &.{num(&b2, fork)});
    try support.waitIdle(d);
    try testing.expectEqual(@as(usize, 1), (try live.lines("computers", "list", &.{})).len);

    // record
    const five = try live.lines("record", "query", &.{ m, "--limit", "5" });
    try testing.expectEqual(@as(usize, 5), five.len);
    try testing.expectEqualStrings("computer_added", str(five[0], "kind"));
    const control = try live.lines("record", "query", &.{ m, "--kind", "control", "--is", "fact" });
    var saw_checkpoint = false;
    for (control) |l| {
        try testing.expectEqualStrings("fact", str(l, "is"));
        if (std.mem.eql(u8, str(l, "kind"), "computer_checkpoint")) saw_checkpoint = true;
    }
    try testing.expect(saw_checkpoint);
    // Each line printed for a person starts with what it is: here, every one a fact.
    const as_text = try live.text("record", "query", &.{m});
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, as_text, "\n"), '\n');
    while (it.next()) |l| try testing.expect(std.mem.startsWith(u8, l, "fact  "));
    try testing.expectEqual(@as(usize, 0), (try live.lines("record", "query", &.{ m, "--limit", "0" })).len);
    try testing.expectEqualStrings("No line.\n", try live.text("record", "query", &.{ m, "--kind", "report" }));
    // Lines after one of them: the rest, from the next.
    const after = try live.lines("record", "query", &.{ m, "--after", num(&b2, int(five[2], "seq")), "--limit", "2" });
    try testing.expectEqual(int(five[3], "seq"), int(after[0], "seq"));
    try live.refused("record", "query", &.{ "99", "--limit", "0" }, .unknown_computer);
    const head = try live.one("record", "head", &.{m});
    try testing.expect(int(head, "seq") > 10);
    try testing.expectEqual(@as(usize, 64), str(head, "hash").len);
    try expectTimeText(head, "time");
    const verified = try live.one("record", "verify", &.{m});
    try testing.expect(verified.get("ok").?.bool);
    try live.refused("record", "head", &.{"99"}, .unknown_computer);
    try live.refused("record", "verify", &.{"99"}, .unknown_computer);
    // The engine's own record: every event, the computers' and the engine's, each line held to
    // the schema of a record line as a computer's are.
    const engine_lines = try live.lines("record", "query", &.{});
    try testing.expect(engine_lines.len > five.len);
    // Its first lines are who made the first call, as the kernel and its code say
    // (`who-can-call-the-engine-v2`), then the session it opened, which no computer's record
    // holds.
    const first_two = try live.lines("record", "query", &.{ "--kind", "control", "--limit", "2" });
    try testing.expectEqualStrings("caller", str(first_two[0], "kind"));
    // A program this build made: signed ad hoc by the linker, or not at all, never with a team.
    if (sys.is_darwin) {
        try testing.expect(first_two[0].get("caller_known").?.bool);
        try testing.expect(str(first_two[0], "path").len > 0);
        const signing = str(first_two[0], "signing");
        try testing.expect(std.mem.eql(u8, signing, "ad_hoc") or std.mem.eql(u8, signing, "unsigned"));
        try testing.expect(first_two[0].get("team_id").? == .null);
    }
    try testing.expectEqualStrings("session_registered", str(first_two[1], "kind"));
    _ = try live.lines("record", "query", &.{m});
    try testing.expect(int(try live.one("record", "head", &.{}), "seq") >= int(head, "seq"));
    try testing.expect((try live.one("record", "verify", &.{})).get("ok").?.bool);
    try expectHolds(try live.text("record", "query", &.{ "--limit", "1" }), "fact  ");
    // The engine's own record is named by leaving the computer out, never by 0.
    try badArgument(&live, "record", "query", &.{"0"}, "0");
    try badArgument(&live, "record", "verify", &.{"0"}, "0");

    // receipts: each is named by the checkpoint that ends it, the restore's save among them.
    const receipt_rows = try live.lines("receipts", "list", &.{m});
    try testing.expectEqual(@as(usize, 4), receipt_rows.len);
    for (receipt_rows) |row| {
        try expectTimeText(row, "started");
        try expectTimeText(row, "ended");
    }
    try testing.expectEqual(@as(usize, 0), (try live.lines("receipts", "list", &.{ m, "--since", "2262-01-01T00:00:00Z" })).len);
    const receipt = try live.one("receipts", "get", &.{num(&b2, cp2)});
    try testing.expectEqual(cp2, int(receipt.get("summary").?.object, "id"));
    try expectTimeText(receipt.get("summary").?.object, "started");
    try testing.expectEqual(@as(i64, 0), int(receipt, "omitted_facts"));
    const between = try live.one("receipts", "get", &.{ "--computer", m, "--from", num(&b2, cp1), "--to", num(&b3, cp3) });
    try testing.expectEqual(cp3, int(between.get("summary").?.object, "to"));
    const receipt_text = try live.text("receipts", "get", &.{num(&b2, cp2)});
    try expectHolds(receipt_text, "Facts, which Ravine saw from outside the computer:");
    try expectHolds(receipt_text, "Gaps, what the record is missing:");
    try expectLacks(receipt_text, "unverified");
    try expectLacks(receipt_text, "Not shown");
    try testing.expect(std.mem.startsWith(u8, try live.text("receipts", "export", &.{num(&b2, cp2)}), "# Receipt 2\n"));
    try live.refused("receipts", "get", &.{"99"}, .unknown_receipt);
    try live.refused("receipts", "get", &.{ "--computer", m, "--from", "98", "--to", "99" }, .unknown_checkpoint);
    try live.refused("receipts", "list", &.{"99"}, .unknown_computer);
    try live.refused("receipts", "export", &.{ "99", "--format", "jsonl" }, .unknown_receipt);

    // The whole state, as one line and for a person.
    const snap = try live.one("engine", "snapshot", &.{});
    try testing.expectEqual(@as(i64, @intCast(r.engine.state().ring.last)), int(snap, "seq"));
    try testing.expectEqual(@as(usize, 1), snap.get("computers").?.array.items.len);
    try expectHolds(try live.text("engine", "snapshot", &.{}), "computers (1)\n");

    stopped = true;
    try r.stop(gpa);
}

test "an input only the whole call's validation refuses is said by its name and as not sent" {
    var tmp = try support.TmpDir.make("cmd-unsent");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    // The parser takes each word alone; the call they make together is one no engine takes.
    for ([_][]const []const u8{
        &.{ "network", "add-rule", "1", "r1", "allow", "example.com", "--path", "no-slash" },
        &.{ "network", "add-rule", "1", "r1", "allow", "example.com", "--method", "two words" },
        &.{ "network", "add-rule", "1", "Not An Id", "deny", "example.com" },
    }) |args| {
        const ran = try runIn(tmp.path(), args, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try testing.expectEqualStrings("", ran.out);
        try expectHolds(ran.err, "and it is not sent: invalid_input.");
        try expectLacks(ran.err, "The engine refused the call");
    }
    stopped = true;
    try r.stop(gpa);
}

/// Runs `args`, which the engine refuses with `code`: the sentence a person reads holds `says`,
/// what happened to this call and what to do, and none of `never`, the words of another call.
fn refusedSaying(data: []const u8, args: []const []const u8, code: api.ErrorCode, says: []const u8, never: []const u8) !void {
    const ran = try runIn(data, args, .{});
    defer ran.deinit();
    try ran.expectCode(1);
    try testing.expectEqualStrings("", ran.out);
    var buf: [128]u8 = undefined;
    try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "The engine refused the call: {s}. ", .{@tagName(code)}));
    try expectHolds(ran.err, says);
    try expectLacks(ran.err, never);
}

test "a refusal several calls share is said in the words of the call it refused" {
    var tmp = try support.TmpDir.make("cmd-refusal-words");
    defer tmp.remove();
    const data = tmp.path();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = data, .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var secret_id: u64 = 0;
    {
        const cl = try client_mod.Client.open(gpa, data, .{});
        defer cl.close();
        for ([_][]const u8{ "api", "web" }) |name| {
            _ = (try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(name), .network_mode = .open } } })).accepted.computer;
            try support.waitIdle(data);
        }
        var add: api.SecretAdd = .{ .name = try api.SecretName.init("tok"), .allowed_hosts = .{}, .value = try api.SecretValue.init("cafe-4711-value") };
        add.allowed_hosts.append(try api.Host.init("api.example.com")) catch unreachable;
        secret_id = @backingInt((try cl.call(&.{ .secrets = .{ .add = add } })).accepted.secret.secret);
        try support.waitIdle(data);
        _ = (try cl.call(&.{ .secrets = .{ .attach = .{ .secret = @fromBackingInt(secret_id), .computer = @fromBackingInt(1), .env_var = try api.EnvVar.init("TOK") } } })).accepted;
        try support.waitIdle(data);
    }
    var secret_buf: [20]u8 = undefined;
    const secret = num(&secret_buf, secret_id);
    const no_ask: [64]u8 = @splat('0');

    // `expired`: an ask that changed, or ended, since it was shown; never a link.
    try refusedSaying(data, &.{ "network", "answer-ask", "api", &no_ask, "1", "deny", "0" }, .expired, "ravine network list-asks", "link");
    try refusedSaying(data, &.{ "network", "dismiss-ask", "api", &no_ask, "1" }, .expired, "ravine network list-asks", "link");
    // `unknown_checkpoint`: only a receipt has a checkpoint it ends at.
    for ([_][]const []const u8{ &.{ "checkpoints", "restore", "api", "99" }, &.{ "checkpoints", "fork", "api", "99", "copy" } }) |args| {
        try refusedSaying(data, args, .unknown_checkpoint, "ravine checkpoints list", "receipt");
    }
    try refusedSaying(data, &.{ "receipts", "get", "--computer", "api", "--from", "98", "--to", "99" }, .unknown_checkpoint, "a receipt ends at", "ravine checkpoints restore");
    // `invalid_input`: what the engine found wrong with this call, once it looked at its state.
    // The computer, or the secret, that is in the way is named: the command can see it.
    try refusedSaying(data, &.{ "computers", "setup", "api", "open" }, .invalid_input, "Computer 1, which is stopped, already has the name api: give another.", "as it is");
    {
        const made = try runIn(data, &.{ "checkpoints", "create", "api" }, .{});
        defer made.deinit();
        try made.expectCode(0);
        try support.waitIdle(data);
    }
    try refusedSaying(data, &.{ "checkpoints", "fork", "api", "1", "web" }, .invalid_input, "Computer 2, which is stopped, already has the name web: give another.", "as it is");
    try refusedSaying(data, &.{ "secrets", "attach", secret, "api", "OTHER" }, .invalid_input, "The secret is attached to computer 1 already, under TOK.", "as it is");
    {
        const added = try runProgram(&.{ "--data", data, "secrets", "add", "second", "--host", "api.example.com", "--value-stdin" }, "cafe-4712-value");
        defer added.deinit();
        try added.expectCode(0);
        try support.waitIdle(data);
    }
    try refusedSaying(data, &.{ "secrets", "attach", "2", "api", "TOK" }, .invalid_input, "Secret 1 is under TOK on computer 1 already: give another variable, or detach that secret first.", "as it is");
    try refusedSaying(data, &.{ "secrets", "detach", secret, "web" }, .invalid_input, "not attached to this computer", "as it is");
    // A name is looked up: it is no id.
    try refusedSaying(data, &.{ "computers", "get", "nope" }, .unknown_computer, "id or this name", "driver");

    const short = try runProgram(&.{ "--data", data, "secrets", "add", "short", "--host", "api.example.com", "--value-stdin" }, "seven77");
    defer short.deinit();
    try short.expectCode(1);
    try expectHolds(short.err, "at least 8 bytes");
    try expectLacks(short.err, "seven77");

    {
        const cl = try client_mod.Client.open(gpa, data, .{});
        defer cl.close();
        _ = (try cl.call(&.{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } })).accepted.op;
        try support.waitIdle(data);
    }
    // `computer_running`: the engine stops with no computer named.
    try refusedSaying(data, &.{ "engine", "stop" }, .computer_running, "--force", "The computer is running");
    try refusedSaying(data, &.{ "computers", "drop", "api" }, .computer_running, "stop it first", "--force");
    stopped = true;
    try r.stop(gpa);
}

test "extensions list says that imported extensions could not be read, with --json as well" {
    var tmp = try support.TmpDir.make("cmd-store-refused");
    defer tmp.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try tmp.sub(&dir_buf, "extensions");
    try sys.mkdirPrivate(dir);
    try sys.writeFileAtomic(dir, "acme.json", "not a manifest");
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const text = try runIn(tmp.path(), &.{ "extensions", "list" }, .{});
    defer text.deinit();
    try text.expectCode(0);
    try expectHolds(text.err, "the engine could not read the extensions you imported: ");
    const json = try runIn(tmp.path(), &.{ "extensions", "list", "--json" }, .{});
    defer json.deinit();
    try json.expectCode(0);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const said = try jsonLines(arena_state.allocator(), json.err);
    try testing.expectEqual(@as(usize, 1), said.len);
    try testing.expectEqualStrings("imports_not_read", str(said[0], "warning"));
    try expectHolds(str(said[0], "message"), "could not read the extensions you imported: ");
    stopped = true;
    try r.stop(gpa);
}

test "the command names the protocol it speaks, and no other, wherever it names one" {
    for ([_][]const []const u8{ &.{"--help"}, &.{"--llms"}, &.{"--version"} }) |args| {
        const ran = try runArgs(args, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        var rest: []const u8 = ran.out;
        while (std.mem.indexOf(u8, rest, "protocol ")) |at| {
            rest = rest[at + "protocol ".len ..];
            const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
            if (end == 0) continue;
            try testing.expectEqual(@as(u16, api.version), try std.fmt.parseInt(u16, rest[0..end], 10));
        }
    }
}

test "what secrets attach says a host still needs is a command that does it" {
    var tmp = try support.TmpDir.make("cmd-attach-says");
    defer tmp.remove();
    const data = tmp.path();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = data, .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const added = try runProgram(&.{ "--data", data, "secrets", "add", "tok", "--host", "api.example.com", "--value-stdin" }, "cafe-4711-value");
    defer added.deinit();
    try added.expectCode(0);
    for ([_][]const []const u8{ &.{ "computers", "setup", "api", "limited" }, &.{ "computers", "start", "api" } }) |args| {
        const ran = try runIn(data, args, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(data);
    }
    const attached = try runIn(data, &.{ "secrets", "attach", "1", "api", "TOK" }, .{});
    defer attached.deinit();
    try attached.expectCode(0);
    try support.waitIdle(data);
    // The secret is attached: attaching it again is refused, so no advice names a flag of attach.
    try expectLacks(attached.err, "--read");
    try expectLacks(attached.err, "--allow");
    // Each command it gives between backquotes is carried out.
    var commands: usize = 0;
    var parts = std.mem.splitScalar(u8, attached.err, '`');
    _ = parts.next();
    while (parts.next()) |said| : (_ = parts.next()) {
        var words: std.ArrayList([]const u8) = .empty;
        defer words.deinit(gpa);
        var it = std.mem.tokenizeScalar(u8, said, ' ');
        try testing.expectEqualStrings("ravine", it.next().?);
        while (it.next()) |word| try words.append(gpa, word);
        const ran = try runIn(data, words.items, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(data);
        commands += 1;
    }
    try testing.expectEqual(@as(usize, 2), commands);
    stopped = true;
    try r.stop(gpa);
}

test "a flag of an import given with a recipe is said to go with --import, written as a flag" {
    for ([_][2][]const u8{ .{ "--to", "app" }, .{ "--include-ignored", "" }, .{ "--include-env", "" }, .{ "--https-remotes", "" } }) |flag| {
        const all = [_][]const u8{ "computers", "setup", "new", "open", "--recipe", "tools", flag[0], flag[1] };
        const ran = try runIn("/tmp/ravine-no-engine-here", all[0 .. all.len - @intFromBool(flag[1].len == 0)], .{});
        defer ran.deinit();
        try ran.expectCode(2);
        var buf: [128]u8 = undefined;
        try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "--recipe and {s} cannot both be given.", .{flag[0]}));
        try expectLacks(ran.err, "takes no flag");
    }
}

test "a path too long once it is absolute is said by the name it was given under" {
    // Short enough as it is written, and too long after the current directory.
    const deep = "/" ++ repeat("d", 200);
    const cwd = "/tmp" ++ deep ++ deep ++ deep;
    const given = repeat("f", 500);
    for ([_]struct { args: []const []const u8, named: []const u8, never: []const u8 }{
        .{ .args = &.{ "computers", "import", "7", given }, .named = "<path>", .never = "--dest-path" },
        .{ .args = &.{ "computers", "setup", "new", "open", "--import", given }, .named = "--import", .never = "--dest-path" },
        .{ .args = &.{ "receipts", "export", "2", "--dest-path", given }, .named = "--dest-path", .never = "<path>" },
    }) |case| {
        const ran = try runIn("/tmp/ravine-no-engine-here", case.args, .{ .cwd = cwd });
        defer ran.deinit();
        try ran.expectCode(2);
        var buf: [128]u8 = undefined;
        try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "{s}, made absolute, is longer than ", .{case.named}));
        try expectLacks(ran.err[0..std.mem.indexOfScalar(u8, ran.err, '\n').?], case.never);
    }
}

/// Answers a read of the whole state with the answer to another read, which no client takes.
fn answerAside(_: *const api.ReadCall, out: *api.ReplyBody) bool {
    out.* = .{ .read = .{ .record_verify = .{ .ok = true, .checked_lines = 0, .first_bad_seq = null } } };
    return true;
}

test "a refusal is said even when what is in the way of the call cannot be read" {
    var tmp = try support.TmpDir.make("cmd-refusal-kept");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), fake_history, &.{});
    defer fake.stop();
    fake.answer_read = answerAside;
    fake.answerRequests(&.{.{ .reply = .{ .refused = .invalid_input } }});
    try refusedSaying(tmp.path(), &.{ "computers", "setup", "api", "open" }, .invalid_input, "The engine does not take this call as it is.", "protocol");
}

test "a cause of a refused input is named only when the engine's state shows it" {
    var tmp = try support.TmpDir.make("cmd-cause-shown");
    defer tmp.remove();
    const data = tmp.path();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = data, .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    // The second value could be a variable's name.
    for ([_][2][]const u8{ .{ "hook", "t0b0abcdef123" }, .{ "var", "T0B0ABCDEF123" } }) |secret| {
        const added = try runProgram(&.{ "--data", data, "secrets", "add", secret[0], "--host", "a.example.com", "--value-stdin" }, secret[1]);
        defer added.deinit();
        try added.expectCode(0);
    }
    for ([_][]const []const u8{ &.{ "computers", "setup", "api", "limited" }, &.{ "checkpoints", "create", "api" } }) |args| {
        const ran = try runIn(data, args, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(data);
    }
    var dir_buf: sys.PathBuf = undefined;
    const dir = try tmp.sub(&dir_buf, "t0b0abcdef123");
    try sys.mkdirPrivate(dir);

    // A text of each call holds a stored value, and nothing in the state is in its way: no name,
    // id or variable is said to be taken, and nothing says that a value was met.
    for ([_][]const []const u8{
        &.{ "network", "add-rule", "api", "hook", "allow", "hooks.example.com", "--method", "POST", "--path", "/services/t0b0abcdef123" },
        &.{ "computers", "setup", "t0b0abcdef123", "open" },
        &.{ "computers", "setup", "fresh", "open", "--import", dir, "--to", "work" },
        &.{ "checkpoints", "fork", "api", "1", "t0b0abcdef123" },
        &.{ "secrets", "attach", "1", "api", "T0B0ABCDEF123" },
    }) |args| {
        try refusedSaying(data, args, .invalid_input, "The engine does not take this call as it is. Check ", "already");
        const ran = try runIn(data, args, .{});
        defer ran.deinit();
        for ([_][]const u8{ "secret's", "value of", "holds", "stored" }) |hint| try expectLacks(ran.err, hint);
    }
    const named = try runProgram(&.{ "--data", data, "secrets", "add", "t0b0abcdef123", "--host", "a.example.com", "--value-stdin" }, "cafe-4713-value");
    defer named.deinit();
    try named.expectCode(1);
    try expectHolds(named.err, "The engine does not take this secret as it is, and it was not kept. Check ");
    for ([_][]const u8{ "already", "holds", "stored" }) |hint| try expectLacks(named.err, hint);

    // The rule that has the id is in the state: it is named.
    const rule = [_][]const u8{ "network", "add-rule", "api", "hook", "allow", "hooks.example.com" };
    const first = try runIn(data, &rule, .{});
    defer first.deinit();
    try first.expectCode(0);
    try support.waitIdle(data);
    try refusedSaying(data, &(rule ++ [_][]const u8{ "--method", "POST" }), .invalid_input, "Computer 1 already has another rule of the id hook: give another id, or remove that rule first.", "as it is");
    stopped = true;
    try r.stop(gpa);
}

test "a line set aside while its computer is dropped is not said to wait for an answer" {
    var tmp = try support.TmpDir.make("cmd-dismiss-dropped");
    defer tmp.remove();
    const data = tmp.path();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = data, .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    for ([_][]const []const u8{ &.{ "computers", "setup", "api", "limited" }, &.{ "computers", "start", "api" } }) |args| {
        const ran = try runIn(data, args, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(data);
    }
    const cl = try client_mod.Client.open(gpa, data, .{});
    defer cl.close();
    const helper_gen = gen: {
        const view = (try cl.snapshot()).ok;
        defer gpa.destroy(view);
        break :gen view.computers.items[0].helper_gen;
    };
    const asked: [32]u8 = @splat(0xab);
    try mock.observe(.{ .held = .{
        .computer = @fromBackingInt(1),
        .helper_gen = helper_gen,
        .fingerprint = asked,
        .host = try api.Host.init("api.example.com"),
        .port = 0,
        .method = try api.RuleMethod.init("GET"),
        .path = try api.RulePath.init("/v1"),
        .body_sha256 = asked,
        .rule_version = 1,
    } });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A line is listed once its burst's time passed.
    const revision = shown: {
        const t0 = try sys.tryAwakeNs();
        while ((try sys.tryAwakeNs()) - t0 < 10 * std.time.ns_per_s) {
            const ran = try runIn(data, &.{ "network", "list-asks", "api", "--json" }, .{});
            defer ran.deinit();
            try ran.expectCode(0);
            const asks = (try jsonLines(arena, try arena.dupe(u8, ran.out)))[0];
            if (asks.get("rows").?.array.items.len > 0) break :shown int(asks, "revision");
        }
        return error.Timeout;
    };
    const fingerprint = repeat("ab", 32);
    try refusedSaying(data, &.{ "network", "dismiss-ask", "api", fingerprint, "1" }, .operation_under_way, "ravine network answer-ask", "Only one that ended");
    var revision_buf: [20]u8 = undefined;
    const answered = try runIn(data, &.{ "network", "answer-ask", "api", fingerprint, "1", "deny", num(&revision_buf, revision) }, .{});
    defer answered.deinit();
    try answered.expectCode(0);
    try support.waitIdle(data);
    const stop = try runIn(data, &.{ "computers", "stop", "api" }, .{});
    defer stop.deinit();
    try stop.expectCode(0);
    try support.waitIdle(data);
    mock.mutex.lock();
    mock.mode = .hold;
    mock.mutex.unlock();
    // The line is answered, and its computer is being dropped.
    _ = (try cl.call(&.{ .computers = .{ .drop = .{ .computer = @fromBackingInt(1) } } })).accepted;
    try refusedSaying(data, &.{ "network", "dismiss-ask", "1", fingerprint, "1" }, .operation_under_way, "or its computer is being dropped", "Only one that ended");
    _ = mock.release(.ok);
    stopped = true;
    try r.stop(gpa);
}

test "computers import and setup --import wait for the copy, and print what your Mac sent and left behind, or why nothing was placed" {
    var tmp = try support.TmpDir.make("cmd-import");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    const d = tmp.path();
    var b1: [24]u8 = undefined;

    // A setup with a copy-in: the engine sets the computer up, starts it and copies into it; the
    // command waits for the copy's line, which follows what the engine accepted.
    const made = try live.lines("computers", "setup", &.{ "main", "limited", "--import", d, "--to", "app", "--https-remotes" });
    try testing.expectEqual(@as(usize, 2), made.len);
    try testing.expectEqualStrings("computer", str(made[0], "kind"));
    try testing.expectEqualStrings("app", str(made[1].get("spec").?.object, "dest"));
    try testing.expect(made[1].get("spec").?.object.get("https_remotes").?.bool);
    try testing.expectEqualStrings("done", str(made[1].get("outcome").?.object, "kind"));
    try testing.expectEqual(@as(i64, 42), int(made[1].get("summary").?.object, "files"));
    const m = num(&b1, int(dataOf(made[0]), "computer"));
    try support.waitIdle(d);
    try testing.expectEqualStrings("running", str(try live.one("computers", "get", &.{m}), "state"));

    // An import into it, for a person: what the Mac sent, what it left, and the remote that uses
    // SSH. The counts are your Mac's; "in place" is what the computer reported.
    const said = try live.text("computers", "import", &.{ m, d, "--to", "docs/copy" });
    try expectHolds(said, "Your Mac sent 42 files, 7 folders and 1 link (123.4 kB). The computer reports them in place at ~/docs/copy.\n");
    try expectHolds(said, "Left on your Mac: 1 env file, 3 Git-ignored, 1 link to outside the folder.\n");
    try expectHolds(said, "1 Git repository: its history (.git) is copied whole.\n");
    try expectHolds(said, "1 Git remote uses SSH; the computer has no key for it. Import again with --https-remotes, or run git remote set-url inside.\n");
    try support.waitIdle(d);

    // Without --to, the copy lands under the last name of the path, resolved as realpath finds it.
    const plain = try live.lines("computers", "import", &.{ m, d });
    try testing.expectEqual(@as(usize, 2), plain.len);
    const spec = plain[1].get("spec").?.object;
    try testing.expectEqualStrings(std.fs.path.basename(str(spec, "source")), str(spec, "dest"));
    try testing.expect(std.fs.path.isAbsolute(str(spec, "source")));
    try support.waitIdle(d);

    // A destination taken: exit 1, and the reason names the place.
    mock.import_answer = .{ .failed = .destination_exists };
    {
        const ran = try runIn(d, &.{ "computers", "import", m, d, "--to", "app" }, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "ravine: ~/app already exists in the computer: nothing was replaced.");
    }
    try support.waitIdle(d);
    {
        const ran = try runIn(d, &.{ "computers", "import", m, d, "--to", "app", "--json" }, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try manifest.expectLinesHold("computers", "import", ran.out);
        try manifest.expectErrorHolds(ran.err);
        try expectHolds(ran.err, "\"error\":\"destination_exists\"");
    }
    try support.waitIdle(d);
    // Stopped over one file of this machine: the driver left which one and why beside the import's
    // journal, for whichever operation this turns out to be, and it is said with what failed.
    mock.import_answer = .{ .failed = .source_unreadable };
    {
        var imports_buf: sys.PathBuf = undefined;
        const imports = try sys.pathZ(&imports_buf, "{s}/computers/c-{x:0>16}/imports", .{ d, try std.fmt.parseInt(u64, m, 10) });
        for ([_][]const u8{ "/computers", std.fs.path.dirname(imports).?[d.len..], imports[d.len..] }) |sub| {
            var sub_buf: sys.PathBuf = undefined;
            try sys.mkdirPrivate(try sys.pathZ(&sub_buf, "{s}{s}", .{ d, sub }));
        }
        for (0..64) |op| {
            var name_buf: [32]u8 = undefined;
            try sys.writeFileAtomic(imports, try std.fmt.bufPrint(&name_buf, "{x:0>16}.why", .{op}), "Line 3 of /src/.git/config names /etc/\x1b[2J, which cannot be read.");
        }
        const ran = try runIn(d, &.{ "computers", "import", m, d, "--to", "why" }, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "Line 3 of /src/.git/config names /etc/\\x1b[2J, which cannot be read.\n");
        try expectHolds(ran.err, "cannot be read on your Mac: nothing was copied.");
        try support.waitIdle(d);
        const json = try runIn(d, &.{ "computers", "import", m, d, "--to", "why", "--json" }, .{});
        defer json.deinit();
        try json.expectCode(1);
        try expectHolds(json.err, "\"warning\":\"import_stopped\",\"message\":\"Line 3 of ");
        try expectHolds(json.err, "\"error\":\"source_unreadable\"");
        try support.waitIdle(d);
        // Done without a folder it could not open: the summary says so last.
        mock.import_answer = null;
        for (0..64) |op| {
            var name_buf: [32]u8 = undefined;
            try sys.writeFileAtomic(imports, try std.fmt.bufPrint(&name_buf, "{x:0>16}.why", .{op}), "Ravine could not open /src/\x1b[2J, a folder above what was copied.");
        }
        const done = try runIn(d, &.{ "computers", "import", m, d, "--to", "done" }, .{});
        defer done.deinit();
        try done.expectCode(0);
        try expectHolds(done.out, "Your Mac sent ");
        try testing.expect(std.mem.endsWith(u8, done.out, "Ravine could not open /src/\\x1b[2J, a folder above what was copied.\n"));
        try support.waitIdle(d);
        const done_json = try runIn(d, &.{ "computers", "import", m, d, "--to", "done", "--json" }, .{});
        defer done_json.deinit();
        try done_json.expectCode(0);
        try expectHolds(done_json.err, "\"warning\":\"folder_not_opened\",\"message\":\"Ravine could not open ");
        try manifest.expectLinesHold("computers", "import", done_json.out);
        try support.waitIdle(d);
        // Git ignores the folder that was chosen: said after what was sent, before the rest.
        for (0..64) |op| {
            var name_buf: [32]u8 = undefined;
            try sys.writeFileAtomic(imports, try std.fmt.bufPrint(&name_buf, "{x:0>16}.why", .{op}), "Ravine could not open /src.");
            try sys.writeFileAtomic(imports, try std.fmt.bufPrint(&name_buf, "{x:0>16}.ignored", .{op}), "");
        }
        const ignored = try runIn(d, &.{ "computers", "import", m, d, "--to", "build" }, .{});
        defer ignored.deinit();
        try ignored.expectCode(0);
        try testing.expect(std.mem.endsWith(u8, ignored.out, "\nGit ignores this folder. It was copied because you chose it.\nRavine could not open /src.\n"));
        try support.waitIdle(d);
        const ignored_json = try runIn(d, &.{ "computers", "import", m, d, "--to", "build", "--json" }, .{});
        defer ignored_json.deinit();
        try ignored_json.expectCode(0);
        try expectHolds(ignored_json.err, "\"warning\":\"ignored_folder_copied\",\"message\":\"Git ignores this folder. It was copied because you chose it.\"}\n");
        try expectHolds(ignored_json.err, "\"warning\":\"folder_not_opened\",\"message\":\"Ravine could not open /src.\"}\n");
        try manifest.expectLinesHold("computers", "import", ignored_json.out);
        try support.waitIdle(d);
        // Nothing was copied: only why is said.
        mock.import_answer = .{ .failed = .source_unreadable };
        const nothing = try runIn(d, &.{ "computers", "import", m, d, "--to", "build" }, .{});
        defer nothing.deinit();
        try nothing.expectCode(1);
        try expectHolds(nothing.err, "Ravine could not open /src.\n");
        try testing.expect(std.mem.indexOf(u8, nothing.err, "Git ignores this folder") == null);
        mock.import_answer = null;
        try support.waitIdle(d);
        for (0..64) |op| {
            var name_buf: [32]u8 = undefined;
            var why_buf: sys.PathBuf = undefined;
            for ([_][]const u8{ "why", "ignored" }) |kind| {
                try sys.unlink(try sys.pathZ(&why_buf, "{s}/{s}", .{ imports, try std.fmt.bufPrint(&name_buf, "{x:0>16}.{s}", .{ op, kind }) }));
            }
        }
    }
    // Not known to be in place: said so, and how to look.
    mock.import_answer = .gave_up;
    {
        const ran = try runIn(d, &.{ "computers", "import", m, d, "--to", "maybe" }, .{});
        defer ran.deinit();
        try ran.expectCode(2);
        try expectHolds(ran.err, "Whether the copy is in place at ~/maybe is not known: look in the computer before you import again.");
    }
    mock.import_answer = null;
    try support.waitIdle(d);

    // What the engine's validation, or this Mac, refuses whatever the state is never sent.
    try live.refused("computers", "import", &.{ m, "/no/such/path-9f3c" }, .source_unreadable);
    try refusedUnsent(&live, "computers", "import", &.{ m, d, "--to", "../x" }, "../x", .invalid_input);
    try refusedUnsent(&live, "computers", "import", &.{ m, d, "--to", ".ravine/x" }, ".ravine/x", .invalid_input);
    // An import's flags with no --import import nothing: a wrong command line.
    {
        const ran = try runIn(d, &.{ "computers", "setup", "other", "limited", "--to", "app" }, .{});
        defer ran.deinit();
        try ran.expectCode(2);
    }
    // A computer that does not run takes no import.
    _ = try live.one("computers", "stop", &.{m});
    try support.waitIdle(d);
    try live.refused("computers", "import", &.{ m, d }, .invalid_state);
    try live.refused("computers", "import", &.{ "99", d }, .unknown_computer);

    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Extensions
// ---------------------------------------------------------------------------------------------

/// An extension of someone else's: a host it allows and reads, a rule that holds the deletes it
/// runs, and one that allows the rest of its tools.
const acme_manifest =
    \\{"v":1,"kind":"declarative","id":"acme","name":"Acme API",
    \\ "presets":{"hosts":["api.acme.dev"],"read":["api.acme.dev"],"secrets":[]},
    \\ "rules":[
    \\  {"id":"hold-acme-delete","when":{"host":"api.acme.dev","fact":"tool_declared","kind":{"versioned_prefix":"delete_"}},"action":"hold","ask":"Allow a delete call?"},
    \\  {"id":"allow-acme-search","when":{"host":"api.acme.dev","fact":"tool_declared"},"action":"allow"}],
    \\ "decoders":[],"panels":[],"tools":[]}
;

test "extension-import-inert-and-invalid-rejected: an import changes nothing, a refused manifest says where, and an install shows its grants until its digest confirms them" {
    var tmp = try support.TmpDir.make("cmd-ext");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    const d = tmp.path();
    var b1: [24]u8 = undefined;

    const setup = try live.one("computers", "setup", &.{ "main", "limited" });
    const m = num(&b1, int(dataOf(setup), "computer"));
    try support.waitIdle(d);
    const before = try live.one("engine", "snapshot", &.{});

    // The shipped extensions are listed, installed nowhere.
    const shipped = try live.lines("extensions", "list", &.{});
    try testing.expect(shipped.len >= 6);
    try testing.expectEqualStrings("anthropic", str(shipped[0], "id"));
    try testing.expectEqualStrings("shipped", str(shipped[0], "origin"));
    try expectHolds(try live.text("extensions", "list", &.{}), "anthropic  shipped  Anthropic  installed nowhere\n");

    // An import is inert: no host, read host or rule of any computer changes.
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}", .{d});
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/acme.json", .{d});
    try sys.writeFileAtomic(dir, "acme.json", acme_manifest);
    const imported = try live.one("extensions", "import", &.{path});
    try testing.expectEqualStrings("acme", str(imported, "id"));
    const digest = str(imported, "digest");
    try testing.expectEqual(@as(usize, 64), digest.len);
    const after = try live.one("engine", "snapshot", &.{});
    for ([_][]const u8{ "computers", "rules", "extensions" }) |table_name| {
        try testing.expectEqual(before.get(table_name).?.array.items.len, after.get(table_name).?.array.items.len);
    }
    try testing.expectEqual(@as(usize, 0), after.get("rules").?.array.items.len);
    try live.refused("extensions", "import", &.{path}, .already_imported);
    {
        // A refused manifest says why and where, and nothing changes.
        try sys.writeFileAtomic(dir, "bad.json", "{\"v\":1,\"kind\":\"declarative\",\"id\":\"bad\",\"name\":\"Bad\",\"presets\":{\"hosts\":[\"localhost\"],\"read\":[],\"secrets\":[]},\"rules\":[],\"decoders\":[],\"panels\":[],\"tools\":[]}");
        var bad_buf: sys.PathBuf = undefined;
        const bad = try sys.pathZ(&bad_buf, "{s}/bad.json", .{d});
        const ran = try runIn(d, &.{ "extensions", "import", bad }, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try testing.expectEqualStrings("ravine: Nothing was imported, manifest_refused. bad.json, line 1 (badHost at presets.hosts[0]): a host is the public name of a server in small letters, such as api.acme.dev: no address, no single word, no * and no port.\n", ran.err);
    }
    {
        // A map beside the manifest is refused before anything is sent, with its line and why.
        try sys.writeFileAtomic(dir, "maps.json", "{\"v\":1,\"kind\":\"declarative\",\"id\":\"maps\",\"name\":\"Maps\",\"decoders\":[\"calls.rvn\"]}");
        try sys.writeFileAtomic(dir, "calls.rvn", "reading calls\nroute ends \"/calls\"\nframing json\nrequest {\n  when big = last\n  on string model { }\n}\n");
        var maps_buf: sys.PathBuf = undefined;
        const maps = try sys.pathZ(&maps_buf, "{s}/maps.json", .{d});
        const ran = try runIn(d, &.{ "extensions", "import", maps }, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try testing.expectEqualStrings("ravine: Nothing was imported, manifest_refused. calls.rvn, line 5: the \"when\" named \"big\" is never used: use it in a rule, or remove it.\n", ran.err);
        try live.refused("extensions", "import", &.{maps}, .manifest_refused);
        try live.refused("extensions", "inspect", &.{"maps"}, .unknown_extension);
        try sys.writeFileAtomic(dir, "calls.rvn", "reading calls\nroute ends \"/calls\"\nframing json\nrequest {\n  on string model { }\n}\n");
        _ = try live.one("extensions", "import", &.{maps});
        _ = try live.one("extensions", "remove", &.{"maps"});
        // What was read of its files is not used yet, which is said where the import is.
        try expectHolds(try live.text("extensions", "import", &.{maps}), "Its reading maps and the panels in files of their own were checked and are not used yet: only a panel written in the manifest is shown.\n");
        _ = try live.one("extensions", "remove", &.{"maps"});
    }

    {
        // A question or a tool's kind no rule of a computer can hold is refused here, not
        // imported and then refused at every install.
        const start = "{\"v\":1,\"kind\":\"declarative\",\"id\":\"asks\",\"name\":\"Asks\",\"presets\":{\"hosts\":[\"api.acme.dev\"]},\n\"rules\":[{\"id\":\"a\",\"action\":\"hold\",\n";
        const cases = [_]struct { []const u8, []const u8 }{
            .{ start ++ "\"ask\":\"Run \\\"rm\\\"?\",\n\"when\":{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\"}}]}", "asks.json, line 3 (badText at rules[0].ask): " },
            .{ start ++ "\"ask\":\"Run it?\",\n\"when\":{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\",\"kind\":{\"equals\":\"" ++ @as([65]u8, @splat('k')) ++ "\"}}}]}", "asks.json, line 4 (badRule at rules[0].when.kind.equals): " },
        };
        for (cases) |case| {
            try sys.writeFileAtomic(dir, "asks.json", case[0]);
            var asks_buf: sys.PathBuf = undefined;
            const asks = try sys.pathZ(&asks_buf, "{s}/asks.json", .{d});
            const ran = try runIn(d, &.{ "extensions", "import", asks }, .{});
            defer ran.deinit();
            try ran.expectCode(1);
            try expectHolds(ran.err, case[1]);
        }
    }

    // inspect shows the grants, line for line, and what an install would add.
    const inspected = try live.text("extensions", "inspect", &.{ "acme", "--computer", m });
    try expectHolds(inspected, "Acme API (acme): data only, makes no computer\n");
    try expectHolds(inspected, "Hosts allowed: api.acme.dev\n");
    try expectHolds(inspected, "allows api.acme.dev; reads api.acme.dev; adds hold-acme-delete, allow-acme-search.\n");
    try testing.expectEqualStrings("acme", str(try live.one("extensions", "inspect", &.{"acme"}), "id"));

    // An install without its digest shows the grants and changes nothing.
    {
        const ran = try runIn(d, &.{ "extensions", "install", m, "acme" }, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.out, "Digest: ");
        try expectHolds(ran.err, "--digest");
    }
    try testing.expectEqual(@as(usize, 0), (try live.one("engine", "snapshot", &.{})).get("rules").?.array.items.len);
    try live.refused("extensions", "install", &.{ m, "acme", "--digest", "0000000000000000000000000000000000000000000000000000000000000000" }, .changed_since_shown);
    _ = try live.one("extensions", "install", &.{ m, "acme", "--digest", digest });
    try support.waitIdle(d);
    try expectHolds(try live.text("network", "list_rules", &.{m}), "hold-acme-delete");
    try expectHolds(try live.text("extensions", "list", &.{}), "acme  imported  Acme API  on computer");
    try live.refused("extensions", "install", &.{ m, "acme", "--digest", digest }, .extension_installed);
    try live.refused("extensions", "remove", &.{"acme"}, .extension_enabled);
    try live.refused("extensions", "remove", &.{"anthropic"}, .shipped_with_ravine);

    // Disabling takes its rules out and leaves its hosts; enabling puts them back.
    _ = try live.one("extensions", "disable", &.{ m, "acme" });
    try support.waitIdle(d);
    try expectLacks(try live.text("network", "list_rules", &.{m}), "acme");
    try testing.expectEqualStrings("api.acme.dev", (try live.one("network", "list_hosts", &.{m})).get("allowed").?.array.items[0].string);
    _ = try live.one("extensions", "enable", &.{ m, "acme", "--digest", digest });
    try support.waitIdle(d);
    try refusedSaying(d, &.{ "extensions", "enable", m, "acme", "--digest", digest }, .extension_enabled, "already enabled on this computer", "disable");
    try support.waitIdle(d);
    try expectHolds(try live.text("network", "list_rules", &.{m}), "allow-acme-search");
    _ = try live.one("extensions", "disable", &.{ m, "acme" });
    try support.waitIdle(d);
    _ = try live.one("extensions", "remove", &.{"acme"});
    try expectLacks(try live.text("extensions", "list", &.{}), "acme");
    try live.refused("extensions", "remove", &.{"acme"}, .unknown_extension);

    stopped = true;
    try r.stop(gpa);
}

test "network list-hosts and computers get show the services of your Mac a computer is granted, as JSON lines and as text" {
    var tmp = try support.TmpDir.make("cmd-svc");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    const d = tmp.path();
    var b1: [24]u8 = undefined;

    const main = int(dataOf(try live.one("computers", "setup", &.{ "main", "closed" })), "computer");
    const m = num(&b1, main);
    try support.waitIdle(d);
    // None granted: an empty list, and `-` as text.
    try testing.expectEqual(@as(usize, 0), (try live.one("network", "list-hosts", &.{m})).get("services").?.array.items.len);
    try testing.expectEqual(@as(usize, 0), (try live.one("computers", "get", &.{m})).get("services").?.array.items.len);
    try expectHolds(try live.text("network", "list-hosts", &.{m}), "services (0)\nnone\n");

    _ = try live.one("network", "grant-service", &.{ m, "11434", "--name", "ollama" });
    try support.waitIdle(d);
    _ = try live.one("network", "grant-service", &.{ m, "8080", "--name", "web" });
    try support.waitIdle(d);
    const hosts = try live.one("network", "list-hosts", &.{m});
    const listed = hosts.get("services").?.array.items;
    try testing.expectEqual(@as(usize, 2), listed.len);
    try testing.expectEqual(@as(i64, 11434), int(listed[0].object, "port"));
    try testing.expectEqualStrings("ollama", str(listed[0].object, "name"));
    try testing.expect(int(listed[0].object, "grant") > 0);
    try testing.expectEqual(@as(i64, 8080), int(listed[1].object, "port"));
    try testing.expect(int(listed[1].object, "grant") != int(listed[0].object, "grant"));
    const got = (try live.one("computers", "get", &.{m})).get("services").?.array.items;
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(int(listed[0].object, "grant"), int(got[0].object, "grant"));
    try testing.expectEqualStrings("web", str(got[1].object, "name"));
    for ([_][]const u8{ "network", "computers" }, [_][]const u8{ "list-hosts", "get" }) |group, action| {
        const text = try live.text(group, action, &.{m});
        try expectHolds(text, "services (2)\nport   name    grant\n11434  ollama  ");
        try expectHolds(text, "\n8080   web     ");
    }

    // A revoke takes it off both.
    _ = try live.one("network", "revoke-service", &.{ m, "11434" });
    try support.waitIdle(d);
    const left = (try live.one("network", "list-hosts", &.{m})).get("services").?.array.items;
    try testing.expectEqual(@as(usize, 1), left.len);
    try testing.expectEqual(@as(i64, 8080), int(left[0].object, "port"));
    try testing.expectEqual(@as(usize, 1), (try live.one("computers", "get", &.{m})).get("services").?.array.items.len);

    stopped = true;
    try r.stop(gpa);
}

test "computers list and computers get say why a computer is paused that nobody asked to pause, as JSON lines and as text" {
    var tmp = try support.TmpDir.make("cmd-cause");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    const d = tmp.path();
    var b1: [24]u8 = undefined;

    const main = int(dataOf(try live.one("computers", "setup", &.{ "main", "closed" })), "computer");
    const m = num(&b1, main);
    try support.waitIdle(d);
    _ = try live.one("computers", "start", &.{m});
    try support.waitIdle(d);
    // Paused by you: it says no more than that.
    _ = try live.one("computers", "pause", &.{m});
    try support.waitIdle(d);
    try testing.expect((try live.one("computers", "get", &.{m})).get("pause_cause").? == .null);
    try expectHolds(try live.text("computers", "get", &.{m}), "pause_cause        none\n");
    _ = try live.one("computers", "resume", &.{m});
    try support.waitIdle(d);

    try mock.observe(.{ .computer_paused = .{ .computer = @fromBackingInt(@intCast(main)), .helper_gen = 1, .cause = .disk_full } });
    var backoff: support.Backoff = .{};
    const from = sys.tryAwakeNs() catch 0;
    while (!std.mem.eql(u8, str(try live.one("computers", "get", &.{m}), "state"), "paused")) {
        if ((sys.tryAwakeNs() catch 0) -| from >= 5 * std.time.ns_per_s) return error.Timeout;
        backoff.wait();
    }
    try testing.expectEqualStrings("disk_full", str(try live.one("computers", "get", &.{m}), "pause_cause"));
    try expectHolds(try live.text("computers", "get", &.{m}), "pause_cause        disk_full\n");
    const listed = try live.lines("computers", "list", &.{});
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("disk_full", str(listed[0], "pause_cause"));
    const text = try live.text("computers", "list", &.{});
    try expectHolds(text, "pause_cause\n");
    try expectHolds(text, "disk_full\n");

    // Resumed as any other, once there is room.
    _ = try live.one("computers", "resume", &.{m});
    try support.waitIdle(d);
    try testing.expect((try live.one("computers", "get", &.{m})).get("pause_cause").? == .null);

    stopped = true;
    try r.stop(gpa);
}

test "an extension whose manifest left the store while the engine was down is removed from where it is installed, disabled" {
    var tmp = try support.TmpDir.make("cmd-ext-missing");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    const d = tmp.path();
    var b1: [24]u8 = undefined;
    const setup = try live.one("computers", "setup", &.{ "main", "limited" });
    const m = num(&b1, int(dataOf(setup), "computer"));
    try support.waitIdle(d);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}", .{d});
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/acme.json", .{d});
    try sys.writeFileAtomic(dir, "acme.json", acme_manifest);
    {
        // The import points at the grants, which the install shows before it asks for their
        // digest: it names none itself.
        const ran = try runIn(d, &.{ "extensions", "import", path }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try expectHolds(ran.out, "ravine extensions inspect acme\n");
        try expectHolds(ran.out, "ravine extensions install <computer> acme\n");
        try expectLacks(ran.out, "--digest");
    }
    const digest = str(try live.one("extensions", "inspect", &.{"acme"}), "digest");
    _ = try live.one("extensions", "install", &.{ m, "acme", "--digest", digest });
    try support.waitIdle(d);
    _ = try live.one("extensions", "disable", &.{ m, "acme" });
    try support.waitIdle(d);

    // The manifest leaves the store by hand while the engine is down.
    stopped = true;
    try r.stop(gpa);
    var kept_buf: sys.PathBuf = undefined;
    const kept = try sys.pathZ(&kept_buf, "{s}/extensions/acme.json", .{d});
    if (std.c.unlink(kept.ptr) != 0) return error.UnlinkFailed;
    r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    stopped = false;
    try expectHolds(try live.text("extensions", "list", &.{}), "acme  missing");

    // Its disabled row goes; then nothing is left of it.
    _ = try live.one("extensions", "remove", &.{"acme"});
    try testing.expectEqual(@as(usize, 0), (try live.one("engine", "snapshot", &.{})).get("extensions").?.array.items.len);
    try expectLacks(try live.text("extensions", "list", &.{}), "acme");
    try live.refused("extensions", "remove", &.{"acme"}, .unknown_extension);

    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Exit codes, and errors as JSON lines
// ---------------------------------------------------------------------------------------------

/// A driver's way to a computer over SSH, for an engine whose driver is a mock: every computer
/// is reached under its name, as the user `ravine`.
const SshReach = struct {
    fn alias(_: *anyopaque, _: api.ComputerId, name: []const u8) ?api.SshAlias {
        return api.SshAlias.init(name) catch null;
    }

    fn info(ctx: *anyopaque, computer: api.ComputerId, name: []const u8) ?api.SshInfo {
        return .{
            .ssh_alias = alias(ctx, computer, name) orelse return null,
            .user = api.SshUser.init("ravine") catch return null,
            .config_installed = false,
            .ssh_command = api.SshCommand.init("ssh main") catch return null,
        };
    }
};

test "ssh-entries lists each computer ssh reaches with the user in it and its pinned host key, and none on an engine that reaches none" {
    const key = "AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f";
    for ([_]bool{ true, false }) |reached| {
        var tmp = try support.TmpDir.make("cmd-entries");
        defer tmp.remove();
        var mock: drivers.MockDriver = .{};
        var driver = mock.driver();
        if (reached) {
            driver.ssh_info_fn = SshReach.info;
            driver.ssh_alias_fn = SshReach.alias;
        }
        const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = driver, .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
        var stopped = false;
        errdefer if (!stopped) r.stop(gpa) catch {};
        const d = tmp.path();
        for ([_][]const u8{ "api", "try-bun" }) |name| {
            const made = try runIn(d, &.{ "computers", "setup", name, "open" }, .{});
            defer made.deinit();
            try made.expectCode(0);
        }
        try support.waitIdle(d);
        // The host key pinned for the first computer, as its helper pins it; the second has none.
        var dir_buf: sys.PathBuf = undefined;
        for ([_][]const u8{ "computers", "computers/c-0000000000000001", "computers/c-0000000000000001/ssh" }) |sub| {
            try sys.mkdirPrivate(try sys.pathZ(&dir_buf, "{s}/{s}", .{ d, sub }));
        }
        try sys.writeFileAtomic(try sys.pathZ(&dir_buf, "{s}/computers/c-0000000000000001/ssh", .{d}), "known_hosts", "ravine-1 ssh-ed25519 " ++ key ++ "\n");

        // ssh runs it on the host with nothing but the data directory, and takes no --json.
        const ran = try runArgs(&.{ "ssh-entries", "--data", d }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqualStrings("", ran.err);
        try testing.expectEqualStrings(if (reached)
            "ravine-ssh-entries 1\n1 api ravine " ++ key ++ "\n2 try-bun ravine -\n"
        else
            "ravine-ssh-entries 1\n", ran.out);
        stopped = true;
        try r.stop(gpa);

        // With no engine, nothing is listed: a listing is whole or it is none.
        const down = try runArgs(&.{ "ssh-entries", "--data", d }, .{});
        defer down.deinit();
        try down.expectCode(3);
        try testing.expectEqualStrings("", down.out);
    }
}

test "ssh-entries pins the host key of a running computer whose helper answers" {
    const key = "AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f";
    var tmp = try support.TmpDir.make("cmd-entries-pin");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    var driver = mock.driver();
    driver.ssh_info_fn = SshReach.info;
    driver.ssh_alias_fn = SshReach.alias;
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = driver, .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    const d = tmp.path();

    // Set up and start `api` (id 1); leave `stopped-box` (id 2) stopped. Neither has known_hosts yet.
    for ([_][]const u8{ "api", "stopped-box" }) |name| {
        const made = try runIn(d, &.{ "computers", "setup", name, "open" }, .{});
        defer made.deinit();
        try made.expectCode(0);
    }
    try support.waitIdle(d);
    {
        const started = try runIn(d, &.{ "computers", "start", "api" }, .{});
        defer started.deinit();
        try started.expectCode(0);
    }
    try support.waitIdle(d);

    // Fake helper on h/0000000000000001.sock: on `{"connect":{"port":22}}`, writes known_hosts
    // (as managed.zig:1066 does) and answers so the caller proceeds to read the pinned key.
    var dir_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&dir_buf, "{s}/h", .{d}));
    var sock_buf: [io.socket.path_len_max + 1]u8 = undefined;
    const sock_path = try io.socket.helperSocketPath(&sock_buf, d, 1);
    const listen_fd = try io.socket.listen(sock_path);
    const PinHelper = struct {
        listen_fd: sys.Fd,
        data_dir: []const u8,
        pinned_key: []const u8,
        got_connect: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const ready = io.socket.pollReadable(self.listen_fd, 2_000) catch return;
            if (!ready) return;
            const conn = (io.socket.acceptNext(self.listen_fd) catch return) orelse return;
            defer sys.close(conn);
            var req: [64]u8 = undefined;
            const n = sys.readSome(conn, &req) catch return;
            if (std.mem.eql(u8, req[0..n], "{\"connect\":{\"port\":22}}\n")) {
                self.got_connect.store(true, .release);
                var pbuf: sys.PathBuf = undefined;
                for ([_][]const u8{ "computers", "computers/c-0000000000000001", "computers/c-0000000000000001/ssh" }) |sub| {
                    sys.mkdirPrivate(sys.pathZ(&pbuf, "{s}/{s}", .{ self.data_dir, sub }) catch return) catch return;
                }
                const ssh_dir = sys.pathZ(&pbuf, "{s}/computers/c-0000000000000001/ssh", .{self.data_dir}) catch return;
                var line_buf: [256]u8 = undefined;
                const line = std.fmt.bufPrint(&line_buf, "ravine-1 ssh-ed25519 {s}\n", .{self.pinned_key}) catch return;
                sys.writeFileAtomic(ssh_dir, "known_hosts", line) catch return;
            }
            sys.writeAll(conn, "x") catch {};
        }
    };
    var helper: PinHelper = .{ .listen_fd = listen_fd, .data_dir = d, .pinned_key = key };
    const thread = try std.Thread.spawn(.{}, PinHelper.run, .{&helper});
    defer {
        thread.join();
        sys.close(listen_fd);
    }

    const ran = try runArgs(&.{ "ssh-entries", "--data", d }, .{});
    defer ran.deinit();
    try ran.expectCode(0);
    try testing.expectEqualStrings("", ran.err);
    try testing.expect(helper.got_connect.load(.acquire));
    try testing.expectEqualStrings(
        "ravine-ssh-entries 1\n1 api ravine " ++ key ++ "\n2 stopped-box ravine -\n",
        ran.out,
    );
}

test "the program ends with 0, 1, 2 or 3, and says why on standard error" {
    var tmp = try support.TmpDir.make("cmd-exit");
    defer tmp.remove();
    var manifest = try Manifest.load();
    defer manifest.deinit();

    {
        const ran = try runProgram(&.{"--version"}, null);
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqualStrings(std.fmt.comptimePrint("ravine {s}, protocol {d}\n", .{ command.manifest.version, api.version }), ran.out);
    }
    // Wrong command lines: 2, before any engine is asked.
    for ([_][]const []const u8{
        &.{},
        &.{"computers"},
        &.{ "computers", "get" },
        // Neither an id nor a computer's name.
        &.{ "computers", "get", "One" },
        &.{ "computers", "list", "--host", "Dev" },
        &.{ "computers", "start", "api.devbox", "--host", "mini" },
        &.{ "computers", "list", "--verbose" },
        &.{ "--data", tmp.path(), "receipts", "export", "2", "--format", "bundle" },
    }) |args| {
        const ran = try runProgram(args, null);
        defer ran.deinit();
        try ran.expectCode(2);
        try testing.expectEqualStrings("", ran.out);
        try testing.expect(std.mem.startsWith(u8, ran.err, "ravine: "));
    }
    // No engine answers: 3, and as a JSON line with --json.
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "engine", "status" }, null);
        defer ran.deinit();
        try ran.expectCode(3);
        try expectHolds(ran.err, "No engine answers");
    }
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "computers", "list", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(3);
        try testing.expectEqualStrings("", ran.out);
        try manifest.expectErrorHolds(ran.err);
        try expectHolds(ran.err, "\"error\":\"engine_unreachable\",\"exit\":3");
    }
    {
        const ran = try runProgram(&.{ "computers", "get", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(2);
        try manifest.expectErrorHolds(ran.err);
        try expectHolds(ran.err, "\"error\":\"usage\",\"exit\":2");
    }
    // A text the engine's validation refuses whatever its state: refused by name, 1, before any
    // engine is asked. No engine runs here, and none is reached.
    for ([_]struct { args: []const []const u8, says: []const u8 }{
        .{ .args = &.{ "network", "allow_host", "1", "192.168.1.10", "--json" }, .says = "\"error\":\"invalid_host\",\"exit\":1" },
        .{ .args = &.{ "network", "revoke-host", "1", "localhost", "--json" }, .says = "\"error\":\"invalid_host\",\"exit\":1" },
        .{ .args = &.{ "computers", "setup", "Main", "open", "--json" }, .says = "\"error\":\"invalid_input\",\"exit\":1" },
        .{ .args = &.{ "secrets", "attach", "1", "1", "lower", "--json" }, .says = "\"error\":\"invalid_input\",\"exit\":1" },
        .{ .args = &.{ "checkpoints", "create", "1", "--label", "tab\there", "--json" }, .says = "\"error\":\"invalid_input\",\"exit\":1" },
        .{ .args = &.{ "network", "allow_host", "1", "192.168.1.10" }, .says = "invalid_host" },
    }) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "--data", tmp.path() });
        try full.appendSlice(gpa, case.args);
        const ran = try runProgram(full.items, null);
        defer ran.deinit();
        try ran.expectCode(1);
        try testing.expectEqualStrings("", ran.out);
        try expectHolds(ran.err, case.says);
        try expectLacks(ran.err, "No engine answers");
        if (std.mem.eql(u8, case.args[case.args.len - 1], "--json")) try manifest.expectErrorHolds(ran.err);
    }
    // A wrong command line is said before a refused text: 2.
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "network", "allow_host", "1", "192.168.1.10", "--bogus", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(2);
        try expectHolds(ran.err, "\"error\":\"usage\",\"exit\":2");
    }

    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    // The engine refuses by name: 1.
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "computers", "get", "99" }, null);
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "unknown_computer");
    }
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "computers", "start", "99", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(1);
        try manifest.expectErrorHolds(ran.err);
        try expectHolds(ran.err, "\"error\":\"unknown_computer\",\"exit\":1");
    }
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "computers", "list", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqualStrings("", ran.out);
        try testing.expectEqualStrings("", ran.err);
    }
    // The manifest and the schemas, from the program itself.
    {
        const ran = try runProgram(&.{"--llms"}, null);
        defer ran.deinit();
        try ran.expectCode(0);
        const parsed = try std.json.parseFromSlice(Value, gpa, ran.out, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("ravine", parsed.value.object.get("program").?.string);
    }
    {
        const ran = try runProgram(&.{ "--schema", "computers", "setup" }, null);
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, ran.out, "\n"));
        const parsed = try std.json.parseFromSlice(Value, gpa, ran.out, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("ravine computers setup", parsed.value.object.get("title").?.string);
    }
    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Secrets
// ---------------------------------------------------------------------------------------------

test "secrets add reads the value from standard input, prints it nowhere and leaves it in no file" {
    var tmp = try support.TmpDir.make("cmd-secret");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const value = "ghp_CMDVALUE_0123456789abcdef";
    const args = [_][]const u8{ "--data", tmp.path(), "secrets", "add", "github", "--host", "api.github.com", "--value-stdin" };
    for (args) |a| try expectLacks(a, "CMDVALUE");
    {
        const ran = try runProgram(&args, value ++ "\n");
        defer ran.deinit();
        try ran.expectCode(0);
        try expectHolds(ran.out, "Added secret 1, github, which Ravine sends only to api.github.com.");
        try expectLacks(ran.out, "CMDVALUE");
        try expectLacks(ran.err, "CMDVALUE");
    }
    // A second add of the name is refused, and its value goes nowhere either.
    {
        const ran = try runProgram(&(args ++ [_][]const u8{"--json"}), value ++ "_other");
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "duplicate_secret_name");
        try expectLacks(ran.out, "CMDVALUE");
        try expectLacks(ran.err, "CMDVALUE");
    }
    // Every way the value cannot be read ends with 2, before the engine is asked.
    const too_long: [4097]u8 = @splat('v');
    for ([_]struct { stdin: ?[]const u8, extra: []const []const u8, says: []const u8 }{
        .{ .stdin = "", .extra = &.{"--value-stdin"}, .says = "empty" },
        .{ .stdin = "\n", .extra = &.{"--value-stdin"}, .says = "empty" },
        .{ .stdin = &too_long, .extra = &.{"--value-stdin"}, .says = "longer than 4096 bytes" },
        .{ .stdin = null, .extra = &.{}, .says = "not a terminal" },
        .{ .stdin = null, .extra = &.{ "--value", "ghp_CMDVALUE_arg" }, .says = "never given as an argument" },
        .{ .stdin = null, .extra = &.{"--value=ghp_CMDVALUE_arg"}, .says = "never given as an argument" },
        .{ .stdin = null, .extra = &.{"ghp_CMDVALUE_arg"}, .says = "never an argument" },
    }) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "--data", tmp.path(), "secrets", "add", "other", "--host", "api.github.com" });
        try full.appendSlice(gpa, case.extra);
        const ran = try runProgram(full.items, case.stdin);
        defer ran.deinit();
        try ran.expectCode(2);
        try expectHolds(ran.err, case.says);
        try expectLacks(ran.err, "CMDVALUE");
        try expectLacks(ran.out, "CMDVALUE");
    }
    // A name or a host the engine refuses is refused by name, said before the engine is reached
    // and before the value is read: 1, even with no engine there.
    var no_engine = try support.TmpDir.make("cmd-secret-none");
    defer no_engine.remove();
    for ([_]struct { args: []const []const u8, code: api.ErrorCode }{
        .{ .args = &.{ "secrets", "add", "bad name", "--host", "api.github.com", "--value-stdin", "--json" }, .code = .invalid_input },
        .{ .args = &.{ "secrets", "add", "github", "--host", "localhost", "--value-stdin", "--json" }, .code = .invalid_host },
        .{ .args = &.{ "secrets", "add", "github", "--host", "api.github.com", "--host", "10.0.0.1", "--value-stdin", "--json" }, .code = .invalid_host },
        .{ .args = &.{ "secrets", "add", "github", "--host", "api.github.com", "--host", "api.github.com", "--value-stdin", "--json" }, .code = .invalid_input },
    }) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "--data", no_engine.path() });
        try full.appendSlice(gpa, case.args);
        const ran = try runProgram(full.items, value ++ "\n");
        defer ran.deinit();
        try ran.expectCode(1);
        var buf: [64]u8 = undefined;
        try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "\"error\":\"{s}\",\"exit\":1", .{@tagName(case.code)}));
        try expectLacks(ran.err, "CMDVALUE");
        // A word given to `secrets add` is never repeated.
        try expectLacks(ran.err, "bad name");
    }
    // With no engine, nothing is read: 3.
    {
        const ran = try runProgram(&.{ "--data", no_engine.path(), "secrets", "add", "github", "--host", "api.github.com", "--value-stdin" }, value ++ "\n");
        defer ran.deinit();
        try ran.expectCode(3);
        try expectLacks(ran.err, "CMDVALUE");
    }
    const listed = try runIn(tmp.path(), &.{ "secrets", "list", "--json" }, .{});
    defer listed.deinit();
    try listed.expectCode(0);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, listed.out, "\n"));
    try expectLacks(listed.out, "CMDVALUE");
    stopped = true;
    try r.stop(gpa);
    // The value is in no file of the engine's data.
    var found: sys.PathBuf = undefined;
    if (try support.findInFiles(gpa, tmp.path(), "CMDVALUE", &found)) |path| {
        std.debug.print("the value is in {s}\n", .{path});
        return error.TestUnexpectedResult;
    }
}

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;

fn echoIsOff(fd: sys.Fd) bool {
    var t: sys.Termios = undefined;
    if (sys.tcgetattr(fd, &t) != 0) return false;
    return !t.lflag.ECHO;
}

test "with no engine, nobody is asked for a secret's value" {
    var none = try support.TmpDir.make("cmd-tty-none");
    defer none.remove();
    const pty = try Pty.open();
    defer pty.close();
    const ran = try runIn(none.path(), &.{ "secrets", "add", "typed", "--host", "api.github.com" }, .{ .stdin = pty.terminal });
    defer ran.deinit();
    try ran.expectCode(3);
    try expectLacks(ran.err, "Value of the secret");
    try testing.expect(!echoIsOff(pty.terminal));
    // A host the engine refuses: refused by name before the prompt, with no engine reached.
    const bad = try runIn(none.path(), &.{ "secrets", "add", "typed", "--host", "192.168.1.10", "--json" }, .{ .stdin = pty.terminal });
    defer bad.deinit();
    try bad.expectCode(1);
    try expectHolds(bad.err, "\"error\":\"invalid_host\",\"exit\":1");
    try expectLacks(bad.err, "Value of the secret");
    try testing.expect(!echoIsOff(pty.terminal));
}

test "a value typed at the prompt is not shown, and the terminal's echo comes back after" {
    var tmp = try support.TmpDir.make("cmd-tty");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};

    // A terminal whose window reads what it is sent, as a real one does.
    const pty = try Pty.open();
    defer pty.close();
    const terminal = pty.terminal;
    try testing.expect(!echoIsOff(terminal));

    const Run = struct {
        data: []const u8,
        stdin: sys.Fd,
        ran: ?Ran = null,
        fn go(self: *@This()) void {
            self.ran = runIn(self.data, &.{ "secrets", "add", "typed", "--host", "api.github.com" }, .{ .stdin = self.stdin }) catch null;
        }
    };
    var run: Run = .{ .data = tmp.path(), .stdin = terminal };
    const thread = try std.Thread.spawn(.{}, Run.go, .{&run});
    // The value is typed once the prompt has turned the echo off.
    try pty.waitEchoOff();
    try sys.writeAll(pty.master, "ghp_TYPED_VALUE\n");
    thread.join();
    const ran = run.ran orelse return error.TestUnexpectedResult;
    defer ran.deinit();
    try ran.expectCode(0);
    try expectHolds(ran.err, "Value of the secret typed (what you type is not shown): ");
    try expectHolds(ran.out, "Added secret 1, typed");
    // What the terminal showed holds nothing of the value, and its echo is back.
    try expectLacks(pty.shown(), "TYPED");
    try testing.expect(!echoIsOff(terminal));
    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Receipts: the bytes of libravine_client
// ---------------------------------------------------------------------------------------------

fn cStr(s: []const u8) ravine.RavineStr {
    return .{ .ptr = s.ptr, .len = s.len };
}

fn cExport(h: ravine.RavineClient, receipt: u64, format: api.ExportFormat, record: bool, diffs: bool, dest: []const u8) ![]u8 {
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    var st = ravine.ravine_receipts_export(h, receipt, @backingInt(format), record, diffs, cStr(dest), &out);
    defer _ = ravine.ravine_buf_free(&st.message);
    try testing.expectEqual(@as(i32, 0), st.code);
    defer _ = ravine.ravine_buf_free(&out);
    return gpa.dupe(u8, if (out.ptr) |p| p[0..out.len] else "");
}

test "panels list and show print what the engine folds of a computer's model calls, the bytes libravine_client hands the app" {
    var tmp = try support.TmpDir.make("cmd-panels");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const d = tmp.path();
    // A computer, then the boundary's lines of its model calls, written while the engine is away.
    const history = blk: {
        const r = try support.Running.start(gpa, .{ .data = d, .driver = mock.driver(), .ops = &support.no_flush_sys });
        var stopped = false;
        errdefer if (!stopped) r.stop(gpa) catch {};
        const ran = try runIn(d, &.{ "computers", "setup", "main", "limited" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(d);
        const history: u128 = @backingInt(r.engine.state().history);
        stopped = true;
        try r.stop(gpa);
        break :blk history;
    };
    try support.writeModelCalls(gpa, d, history, 1);
    const r = try support.Running.start(gpa, .{ .data = d, .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = d, .manifest = &manifest, .arena = arena_state.allocator() };

    // Every panel the engine serves, one line each, and as a table.
    const rows = try live.lines("panels", "list", &.{});
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("anthropic", str(rows[0], "extension"));
    try testing.expectEqualStrings("anthropic-traffic", str(rows[0], "panel"));
    try testing.expectEqualStrings("Anthropic calls", str(rows[0], "title"));
    try testing.expectEqualStrings("traffic", str(rows[0], "where"));
    try testing.expect(rows[0].get("refused").? == .null);
    try testing.expectEqual(@as(usize, 4), (try live.lines("panels", "list", &.{ "--where", "traffic" })).len);
    try testing.expectEqual(@as(usize, 0), (try live.lines("panels", "list", &.{ "--where", "overview" })).len);
    try testing.expectEqualStrings("No panel.\n", try live.text("panels", "list", &.{ "--where", "overview" }));
    const table_text = try live.text("panels", "list", &.{});
    try expectHolds(table_text, "extension  panel ");
    try expectHolds(table_text, "anthropic  anthropic-traffic ");
    try badArgument(&live, "panels", "list", &.{ "--where", "sidebar" }, "sidebar");

    // The panel over the record: with --json, the engine's JSON after "v", as the C interface
    // hands it to the app.
    ravine.useAllocator(gpa);
    try testing.expectEqual(@as(i32, 0), ravine.ravine_client_init().code);
    defer {
        _ = ravine.ravine_client_deinit();
        ravine.useAllocator(null);
    }
    var h: ravine.RavineClient = 0;
    try testing.expectEqual(@as(i32, 0), ravine.ravine_client_open(cStr(d), &h).code);
    defer _ = ravine.ravine_client_close(h);
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    const st = ravine.ravine_panels_show(h, 1, cStr("anthropic"), cStr("anthropic-traffic"), &out);
    try testing.expectEqual(@as(i32, 0), st.code);
    defer _ = ravine.ravine_buf_free(&out);
    const want = out.ptr.?[0..out.len];
    try expectHolds(want, support.model_calls_models_rows);
    const ran = try runIn(d, &.{ "panels", "show", "1", "anthropic", "anthropic-traffic", "--json" }, .{});
    defer ran.deinit();
    try ran.expectCode(0);
    try manifest.expectLinesHold("panels", "show", ran.out);
    const prefix = "{\"v\":" ++ form_v ++ ",";
    try testing.expect(std.mem.startsWith(u8, ran.out, prefix));
    try testing.expectEqualStrings(want[1..], ran.out[prefix.len .. ran.out.len - 1]);
    try testing.expectEqualStrings("\n", ran.out[ran.out.len - 1 ..]);
    const shown = try live.one("panels", "show", &.{ "1", "anthropic", "traffic.json" });
    try testing.expectEqual(@as(i64, 2), int(shown, "counted"));

    // As text: each widget, its values as the engine folded them.
    const text = try live.text("panels", "show", &.{ "1", "anthropic", "anthropic-traffic" });
    try expectHolds(text, "Anthropic calls (anthropic-traffic, traffic)\n");
    try expectHolds(text, "calls counted.\n");
    try expectHolds(text, "\ntotals\n  Calls                    2\n");
    try expectHolds(text, "  Output tokens            360\n");
    try expectHolds(text, "\nmodels (2 groups)\n  Model                      Calls  Input  From cache  Output  Calls with a tool Anthropic ran\n");
    try expectHolds(text, "  claude-fable-5-2-20261101  1      1200   800         340     1\n");

    try live.refused("panels", "show", &.{ "1", "anthropic", "nothing" }, .unknown_panel);
    try live.refused("panels", "show", &.{ "1", "nobody", "anthropic-traffic" }, .unknown_panel);
    try live.refused("panels", "show", &.{ "99", "anthropic", "anthropic-traffic" }, .unknown_computer);

    stopped = true;
    try r.stop(gpa);
}

test "receipts export prints the bytes libravine_client hands the app" {
    var tmp = try support.TmpDir.make("cmd-receipt");
    defer tmp.remove();
    var out_dir = try support.TmpDir.make("cmd-receipt-out");
    defer out_dir.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const d = tmp.path();
    for ([_][]const []const u8{
        &.{ "computers", "setup", "main", "limited" },
        &.{ "checkpoints", "create", "1", "--label", "before" },
        &.{ "network", "allow_host", "1", "pypi.org" },
        &.{ "checkpoints", "create", "1" },
    }) |args| {
        const ran = try runIn(d, args, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(d);
    }

    ravine.useAllocator(gpa);
    try testing.expectEqual(@as(i32, 0), ravine.ravine_client_init().code);
    defer {
        _ = ravine.ravine_client_deinit();
        ravine.useAllocator(null);
    }
    var h: ravine.RavineClient = 0;
    try testing.expectEqual(@as(i32, 0), ravine.ravine_client_open(cStr(d), &h).code);
    defer _ = ravine.ravine_client_close(h);

    for ([_]api.ExportFormat{ .markdown, .jsonl }) |format| {
        for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ false, true }, .{ true, true } }) |with| {
            const want = try cExport(h, 2, format, with[0], with[1], "");
            defer gpa.free(want);
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            try args.appendSlice(gpa, &.{ "receipts", "export", "2", "--format", @tagName(format) });
            if (with[0]) try args.append(gpa, "--include-record");
            if (with[1]) try args.append(gpa, "--include-diffs");
            const ran = try runIn(d, args.items, .{});
            defer ran.deinit();
            try ran.expectCode(0);
            try testing.expectEqualStrings(want, ran.out);
            // With --json, one line whose text is the same bytes.
            try args.append(gpa, "--json");
            const as_json = try runIn(d, args.items, .{});
            defer as_json.deinit();
            try as_json.expectCode(0);
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, as_json.out, "\n"));
            const parsed = try std.json.parseFromSlice(Value, gpa, as_json.out, .{});
            defer parsed.deinit();
            try testing.expectEqualStrings("text", parsed.value.object.get("kind").?.string);
            try testing.expectEqualStrings(want, parsed.value.object.get("data").?.string);
        }
    }
    // A span between two checkpoints, as libravine_client exports it too.
    for ([_]api.ExportFormat{ .markdown, .jsonl }) |format| {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        var st = ravine.ravine_receipts_export_between(h, 1, 1, 2, @backingInt(format), true, false, cStr(""), &out);
        defer _ = ravine.ravine_buf_free(&st.message);
        try testing.expectEqual(@as(i32, 0), st.code);
        defer _ = ravine.ravine_buf_free(&out);
        const ran = try runIn(d, &.{ "receipts", "export", "--computer", "1", "--from", "1", "--to", "2", "--format", @tagName(format), "--include-record" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqualStrings(if (out.ptr) |ptr| ptr[0..out.len] else "", ran.out);
    }
    // A bundle written by the engine for the command and for the C interface holds the same.
    var c_dest_buf: sys.PathBuf = undefined;
    const c_dest = try out_dir.sub(&c_dest_buf, "from-c");
    const written = try cExport(h, 2, .bundle, true, true, c_dest);
    defer gpa.free(written);
    try expectHolds(written, "\"kind\":\"written\"");
    var cmd_dest_buf: sys.PathBuf = undefined;
    const cmd_dest = try out_dir.sub(&cmd_dest_buf, "from-command");
    {
        const ran = try runIn(d, &.{ "receipts", "export", "2", "--format", "bundle", "--include-record", "--include-diffs", "--dest-path", cmd_dest, "--json" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try expectHolds(ran.out, "{\"v\":" ++ form_v ++ ",\"kind\":\"written\",\"data\":\"");
    }
    for ([_][]const u8{ "receipt.md", "record.jsonl", "diffs.json" }) |file| {
        var a_buf: sys.PathBuf = undefined;
        var b_buf: sys.PathBuf = undefined;
        const a = try sys.readFileAlloc(gpa, try sys.pathZ(&a_buf, "{s}/{s}", .{ c_dest, file }), 1 << 20);
        defer gpa.free(a);
        const b = try sys.readFileAlloc(gpa, try sys.pathZ(&b_buf, "{s}/{s}", .{ cmd_dest, file }), 1 << 20);
        defer gpa.free(b);
        try testing.expectEqualStrings(a, b);
    }
    // A bundle needs a path; the engine refuses one inside its own data.
    {
        const ran = try runIn(d, &.{ "receipts", "export", "2", "--format", "bundle" }, .{});
        defer ran.deinit();
        try ran.expectCode(2);
        try expectHolds(ran.err, "--format bundle needs --dest-path");
    }
    {
        var inside_buf: sys.PathBuf = undefined;
        const ran = try runIn(d, &.{ "receipts", "export", "2", "--format", "bundle", "--dest-path", try tmp.sub(&inside_buf, "export") }, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "not_allowed");
    }
    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Following
// ---------------------------------------------------------------------------------------------

/// Lines read from a pipe the command writes to, as they come.
const PipeLines = struct {
    fd: sys.Fd,
    got: std.ArrayList(u8) = .empty,

    fn deinit(self: *PipeLines) void {
        self.got.deinit(gpa);
    }

    /// Reads until what came holds `needle`, for at most `ms`.
    fn waitFor(self: *PipeLines, needle: []const u8, ms: u32) !void {
        return self.waitForAfter(0, needle, ms);
    }

    /// Reads until what came at or after `offset` holds `needle`, for at most `ms`.
    fn waitForAfter(self: *PipeLines, offset: usize, needle: []const u8, ms: u32) !void {
        var waited: u32 = 0;
        while (offset > self.got.items.len or std.mem.indexOf(u8, self.got.items[offset..], needle) == null) {
            if (waited >= ms) {
                std.debug.print("never came: {s}\nwhat came:\n{s}\n", .{ needle, self.got.items });
                return error.Timeout;
            }
            if (!try io.socket.pollReadable(self.fd, 50)) {
                waited += 50;
                continue;
            }
            var buf: [4096]u8 = undefined;
            const n = try sys.readSome(self.fd, &buf);
            if (n == 0) return error.EndOfStream;
            try self.got.appendSlice(gpa, buf[0..n]);
        }
    }

    /// Reads what is left until the writer closes its end, so what came ends on a whole line.
    fn drain(self: *PipeLines) !void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try sys.readSome(self.fd, &buf);
            if (n == 0) return;
            try self.got.appendSlice(gpa, buf[0..n]);
        }
    }
};

test "engine follow prints the whole state, each event, and a resync and the state again when the engine comes back" {
    var tmp = try support.TmpDir.make("cmd-follow");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const d = tmp.path();
    {
        const ran = try runIn(d, &.{ "computers", "setup", "main", "limited" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(d);
    }
    var fds: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer sys.close(fds[0]);
    var stop: std.atomic.Value(bool) = .init(false);
    const Follow = struct {
        data: []const u8,
        fd: sys.Fd,
        stop: *const std.atomic.Value(bool),
        ran: ?Ran = null,
        fn go(self: *@This()) void {
            var buf: [256]u8 = undefined;
            var w: command.FdWriter = .init(self.fd, &buf);
            self.ran = runIn(self.data, &.{ "engine", "follow", "--json", "--timeout-ms", "60000" }, .{ .stop = self.stop, .out = &w.interface }) catch null;
            sys.close(self.fd);
        }
    };
    var follow: Follow = .{ .data = d, .fd = fds[1], .stop = &stop };
    const thread = try std.Thread.spawn(.{}, Follow.go, .{&follow});
    var lines: PipeLines = .{ .fd = fds[0] };
    defer lines.deinit();
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };

    // The whole state first, then the events of a change.
    try lines.waitFor("{\"v\":" ++ form_v ++ ",\"kind\":\"state\",\"data\":{\"history\":", 10_000);
    {
        const ran = try runIn(d, &.{ "network", "allow_host", "1", "crates.io" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
    }
    try lines.waitFor("\"kind\":\"host_allowed\",\"data\":{\"computer\":1,\"host\":\"crates.io\"}", 10_000);
    // The engine stops and comes back: the follower says resync, then gives the whole state.
    try r.stop(gpa);
    stopped = true;
    r = try support.Running.start(gpa, .{ .data = d, .driver = mock.driver(), .ops = &support.no_flush_sys });
    stopped = false;
    try lines.waitFor("{\"v\":" ++ form_v ++ ",\"kind\":\"resync\",\"data\":{\"history\":", 20_000);
    const after_resync = std.mem.indexOf(u8, lines.got.items, "\"kind\":\"resync\"").?;
    try lines.waitForAfter(after_resync + 1, "\"kind\":\"state\"", 10_000);
    try testing.expect(std.mem.lastIndexOf(u8, lines.got.items, "\"kind\":\"state\"").? > after_resync);

    stop.store(true, .release);
    thread.join();
    joined = true;
    // The waits above stop at their needle, which can lie before the end of the last line the
    // pipe still holds; the follower closed its end, so the rest is read to the end.
    try lines.drain();
    const ran = follow.ran orelse return error.TestUnexpectedResult;
    defer ran.deinit();
    try ran.expectCode(0);
    try testing.expectEqualStrings("", ran.err);
    // Every line is one JSON object that holds to the schema of follow's lines.
    var manifest = try Manifest.load();
    defer manifest.deinit();
    try manifest.expectLinesHold("engine", "follow", lines.got.items);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    _ = try jsonLines(arena_state.allocator(), lines.got.items);

    // As text, with a time limit, it says where it starts from and ends by itself.
    const text_run = try runIn(d, &.{ "engine", "follow", "--timeout-ms", "300" }, .{});
    defer text_run.deinit();
    try text_run.expectCode(0);
    try testing.expect(std.mem.startsWith(u8, text_run.out, "Following the engine from event "));
    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// --llms and --schema
// ---------------------------------------------------------------------------------------------

/// The words of a command line made from a schema-valid input of `action`.
fn commandLineOf(a: std.mem.Allocator, action: table.Action, form: ?[]const []const u8, words: *std.ArrayList([]const u8)) !void {
    const s = table.specOf(action);
    try words.append(a, @tagName(table.groupOf(action)));
    try words.append(a, table.nameOf(action));
    for (s.params) |*p| {
        // What is always given, and the parameters of the form.
        const wanted = p.required or if (form) |names| for (names) |n| {
            if (std.mem.eql(u8, n, p.name)) break true;
        } else false else false;
        if (!wanted) continue;
        const value: []const u8 = switch (p.value) {
            .id => "7",
            .text => switch (p.rule) {
                .env_var => "X",
                // A host's schema has no pattern: its description asks for a public name, which
                // has two labels at least.
                .host => "x.org",
                .any, .computer_name, .secret_name, .label => "x",
                .guest_path => "app",
            },
            .choice => |ws| ws[0],
            .number => |range| if (range.min == 0) "0" else "1",
            .time => "2026-11-30T09:00:00Z",
            .path => "/tmp/x",
            .fd => "0",
            .on => "",
        };
        if (p.flag) {
            var buf: [64]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try command.help.writeParamName(&w, p);
            try words.append(a, try a.dupe(u8, w.buffered()));
            if (value.len > 0) try words.append(a, value);
        } else try words.append(a, value);
    }
}

test "a command line made from each action's schema reads, and one without a required word does not" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var schemas = try runArgs(&.{"--schema"}, .{});
    defer schemas.deinit();
    try schemas.expectCode(0);
    // One schema per action, each one line, each naming the action in its title.
    try testing.expectEqual(std.enums.values(table.Action).len, std.mem.count(u8, schemas.out, "\n"));
    for (std.enums.values(table.Action)) |action| {
        const s = table.specOf(action);
        var title_buf: [64]u8 = undefined;
        try expectHolds(schemas.out, try std.fmt.bufPrint(&title_buf, "\"title\":\"ravine {s} {s}\"", .{ @tagName(table.groupOf(action)), table.nameOf(action) }));
        const forms: []const ?[]const []const u8 = if (s.forms.len == 0) &.{null} else blk: {
            const list = try a.alloc(?[]const []const u8, s.forms.len);
            for (s.forms, list) |f, *l| l.* = f;
            break :blk list;
        };
        for (forms) |form| {
            var words: std.ArrayList([]const u8) = .empty;
            try commandLineOf(a, action, form, &words);
            switch (command.parse.parse(words.items).what) {
                .run => |p| try testing.expectEqual(action, p.action),
                .help, .version, .llms, .schema, .usage, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => {
                    for (words.items) |w| std.debug.print("{s} ", .{w});
                    std.debug.print("does not read\n", .{});
                    return error.TestUnexpectedResult;
                },
            }
            for (2..words.items.len) |drop| {
                if (std.mem.startsWith(u8, words.items[drop], "--")) continue;
                var fewer: std.ArrayList([]const u8) = .empty;
                try fewer.appendSlice(a, words.items[0..drop]);
                try fewer.appendSlice(a, words.items[drop + 1 ..]);
                switch (command.parse.parse(fewer.items).what) {
                    .usage => {},
                    .run, .help, .version, .llms, .schema, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => {
                        for (fewer.items) |w| std.debug.print("{s} ", .{w});
                        std.debug.print("still reads\n", .{});
                        return error.TestUnexpectedResult;
                    },
                }
            }
        }
    }
    // A group's schemas, and one action's.
    const group = try runArgs(&.{ "--schema", "network" }, .{});
    defer group.deinit();
    try testing.expectEqual(@as(usize, 15), std.mem.count(u8, group.out, "\n"));

    // A bundle needs --dest-path: the schema says it as the parser holds to it.
    const exported = try runArgs(&.{ "--schema", "receipts", "export" }, .{});
    defer exported.deinit();
    try exported.expectCode(0);
    const schema = try std.json.parseFromSlice(Value, a, exported.out, .{});
    for ([_]struct { input: []const u8, args: []const []const u8, holds: bool }{
        .{ .input = "{\"receipt\":2,\"format\":\"bundle\"}", .args = &.{ "receipts", "export", "2", "--format", "bundle" }, .holds = false },
        .{ .input = "{\"receipt\":2,\"format\":\"bundle\",\"dest_path\":\"/tmp/b\"}", .args = &.{ "receipts", "export", "2", "--format", "bundle", "--dest-path", "/tmp/b" }, .holds = true },
        .{ .input = "{\"receipt\":2,\"format\":\"jsonl\"}", .args = &.{ "receipts", "export", "2", "--format", "jsonl" }, .holds = true },
        .{ .input = "{\"receipt\":2}", .args = &.{ "receipts", "export", "2" }, .holds = true },
    }) |case| {
        const input = try std.json.parseFromSlice(Value, a, case.input, .{});
        const v = violation(schema.value, input.value);
        if ((v == null) != case.holds) {
            std.debug.print("{s}: {s}\n", .{ case.input, v orelse "holds" });
            return error.TestUnexpectedResult;
        }
        const reads = switch (command.parse.parse(case.args).what) {
            .run => true,
            .usage, .help, .version, .llms, .schema, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => false,
        };
        try testing.expectEqual(case.holds, reads);
    }
}

/// A value of `T` with every field set: `alt` picks the other case of each optional and union.
fn sample(comptime T: type, out: *T, comptime alt: bool) void {
    @setEvalBranchQuota(1_000_000);
    if (T == api.HistoryId) {
        out.* = @fromBackingInt(0xfeed);
        return;
    }
    if (comptime command.text.isText(T)) {
        out.* = T.init("pypi.org") catch unreachable;
        return;
    }
    if (T == []const u8) {
        out.* = if (alt) "" else "pypi.org";
        return;
    }
    if (comptime command.text.isList(T)) {
        out.len = 0;
        if (!alt) {
            sample(T.Item, &out.items[0], alt);
            out.len = 1;
        }
        return;
    }
    switch (@typeInfo(T)) {
        .void => {},
        .bool => out.* = alt,
        .int => out.* = if (alt) std.math.maxInt(T) else 3,
        .@"enum" => |e| switch (e.mode) {
            .nonexhaustive => out.* = @fromBackingInt(7),
            .exhaustive => out.* = @field(T, e.field_names[if (alt) e.field_names.len - 1 else 0]),
        },
        .optional => |o| if (alt) {
            out.* = null;
        } else {
            var inner: o.child = undefined;
            sample(o.child, &inner, alt);
            out.* = inner;
        },
        .array => |arr| for (out) |*item| sample(arr.child, item, alt),
        .@"struct" => |s| inline for (s.field_names, s.field_types) |name, F| sample(F, &@field(out.*, name), alt),
        .@"union" => |u| {
            const name = u.field_names[if (alt) u.field_names.len - 1 else 0];
            var payload: @FieldType(T, name) = undefined;
            sample(@FieldType(T, name), &payload, alt);
            out.* = @unionInit(T, name, payload);
        },
        else => @compileError("no sample of " ++ @typeName(T)),
    }
}

test "every value of the protocol the command prints holds to the schema --llms gives it, and a line that does not is caught" {
    var manifest = try Manifest.load();
    defer manifest.deinit();
    inline for (comptime std.enums.values(table.Action)) |action| {
        const T = table.Line(action);
        const printed_whole = comptime !command.text.isList(T) and T != table.RecordLine and T != table.OpinionLine and T != table.FollowLine and T != table.ExportLine and T != table.ExtensionsLine and T != table.PanelLine and T != table.ImportLine and T != table.DiffLine and T != engine.core.projection.Projection;
        if (printed_whole) {
            inline for (.{ false, true }) |alt| {
                const v = try gpa.create(T);
                defer gpa.destroy(v);
                sample(T, v, alt);
                var aw: std.Io.Writer.Allocating = .init(gpa);
                defer aw.deinit();
                try command.jsonl.line(&aw.writer, T, v);
                try manifest.expectLinesHold(@tagName(table.groupOf(action)), table.nameOf(action), aw.written());
            }
        }
    }
    // What setup and import print: the engine's acceptance, then the import's line, each a line
    // of its own; a line that is neither does not hold.
    inline for (.{ "setup", "import" }) |name| {
        inline for (.{ api.Accepted, api.FilesImported }) |T| {
            inline for (.{ false, true }) |alt| {
                const v = try gpa.create(T);
                defer gpa.destroy(v);
                sample(T, v, alt);
                var lines: std.Io.Writer.Allocating = .init(gpa);
                defer lines.deinit();
                try command.jsonl.line(&lines.writer, T, v);
                try manifest.expectLinesHold("computers", name, lines.written());
            }
        }
        const schema = (try manifest.action("computers", name)).get("output").?.object.get("line").?;
        const odd = try std.json.parseFromSlice(Value, gpa, "{\"v\":" ++ form_v ++ ",\"computer\":1,\"op\":2,\"outcome\":{\"kind\":\"maybe\"}}", .{});
        defer odd.deinit();
        try testing.expect(violation(schema, odd.value) != null);
    }
    // A diff's lines: a file that differs, or a gap, each as itself; one that is neither does not
    // hold.
    inline for (.{ api.DiffRow, api.Fact }) |T| {
        inline for (.{ false, true }) |alt| {
            const v = try gpa.create(T);
            defer gpa.destroy(v);
            sample(T, v, alt);
            var lines: std.Io.Writer.Allocating = .init(gpa);
            defer lines.deinit();
            try command.jsonl.line(&lines.writer, T, v);
            try manifest.expectLinesHold("checkpoints", "diff", lines.written());
        }
    }
    {
        const schema = (try manifest.action("checkpoints", "diff")).get("output").?.object.get("line").?;
        const odd = try std.json.parseFromSlice(Value, gpa, "{\"v\":" ++ form_v ++ ",\"kind\":\"gap\",\"path\":\"/a\"}", .{});
        defer odd.deinit();
        try testing.expect(violation(schema, odd.value) != null);
    }
    // The whole state: a fixture of the core's, as one line.
    const state = try gpa.create(engine.core.State);
    defer gpa.destroy(state);
    engine.core.invariants.fixture(state);
    const whole = try gpa.create(engine.core.projection.Projection);
    defer gpa.destroy(whole);
    whole.fill(state);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try command.jsonl.line(&aw.writer, engine.core.projection.Projection, whole);
    try manifest.expectLinesHold("engine", "snapshot", aw.written());
    aw.clearRetainingCapacity();
    try command.jsonl.followState(&aw.writer, whole);
    try manifest.expectLinesHold("engine", "follow", aw.written());
    // A panel, as the engine folds one: each kind of widget, and values of every kind.
    aw.clearRetainingCapacity();
    try command.jsonl.panelLine(&aw.writer,
        \\{"id":"p","title":"P","where":"traffic","rows":"calls","read":9,"skipped":1,"counted":3,"calls_split":0,"widgets":[{"kind":"summary","id":"totals","items":[{"id":"calls","label":"Calls","value":3},{"label":"Cost","value":1.5,"unpriced":1},{"label":"Model","value":null},{"label":"Last","value":"x"}]},{"kind":"table","columns":[{"id":"model","label":"Model"}],"rows":[["claude-x"],[true]],"groups":3,"truncated":true},{"kind":"list","id":"recent","columns":[{"label":"Stop"}],"rows":[],"seen":0,"truncated":false}]}
    );
    try manifest.expectLinesHold("panels", "show", aw.written());
    // A widget the engine never writes, or a panel with no widgets, does not hold.
    for ([_][]const u8{
        "{\"v\":" ++ form_v ++ ",\"id\":\"p\",\"title\":\"P\",\"where\":\"traffic\",\"rows\":\"calls\",\"read\":0,\"skipped\":0,\"counted\":0,\"calls_split\":0,\"widgets\":[{\"kind\":\"chart\"}]}",
        "{\"v\":" ++ form_v ++ ",\"id\":\"p\",\"title\":\"P\",\"where\":\"traffic\",\"rows\":\"calls\",\"read\":0,\"skipped\":0,\"counted\":0,\"calls_split\":0}",
    }) |bad| {
        const schema = (try manifest.action("panels", "show")).get("output").?.object.get("line").?;
        const line = try std.json.parseFromSlice(Value, gpa, bad, .{});
        defer line.deinit();
        try testing.expect(violation(schema, line.value) != null);
    }
    try manifest.expectLinesHold(
        "record",
        "opinions",
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":1,\"fact_index\":0,\"fact_line\":1,\"opinion\":{\"matched\":1}}\n" ++
            "{\"classifier\":\"matcher\",\"version\":1,\"process\":1,\"target\":\"report\",\"report_index\":1,\"report_count\":1,\"report_n\":2,\"opinion\":\"mismatch\"}\n",
    );

    // Lines that do not hold are caught: the check catches what it is for.
    for ([_][]const u8{
        "{\"v\":" ++ form_v ++ ",\"version\":" ++ form_v ++ ",\"history\":\"00\",\"event_seq\":4,\"recorder_acked_seq\":4,\"recorder_state\":\"running\",\"computers_count\":1}",
        "{\"v\":" ++ form_v ++ ",\"version\":" ++ form_v ++ ",\"history\":\"0000000000000000000000000000feed\",\"event_seq\":4,\"recorder_acked_seq\":4,\"recorder_state\":\"asleep\",\"computers_count\":1}",
        "{\"v\":" ++ form_v ++ ",\"version\":" ++ form_v ++ ",\"history\":\"0000000000000000000000000000feed\",\"event_seq\":4,\"recorder_acked_seq\":4,\"recorder_state\":\"running\"}",
        "{\"v\":1,\"version\":2,\"history\":\"0000000000000000000000000000feed\",\"event_seq\":4,\"recorder_acked_seq\":4,\"recorder_state\":\"running\",\"computers_count\":1}",
        "{\"v\":" ++ form_v ++ ",\"version\":" ++ form_v ++ ",\"history\":\"0000000000000000000000000000feed\",\"event_seq\":4,\"recorder_acked_seq\":4,\"recorder_state\":\"running\",\"computers_count\":1,\"extra\":0}",
    }) |bad| {
        const schema = (try manifest.action("engine", "status")).get("output").?.object.get("line").?;
        const line = try std.json.parseFromSlice(Value, gpa, bad, .{});
        defer line.deinit();
        try testing.expect(violation(schema, line.value) != null);
    }
}

// ---------------------------------------------------------------------------------------------
// What the reviews found, each shown failing before it was fixed
// ---------------------------------------------------------------------------------------------

/// The bytes of every file under `dir`, in all.
fn treeSize(dir: [:0]const u8) !u64 {
    const names = try sys.listDir(gpa, dir);
    defer sys.freeNames(gpa, names);
    var total: u64 = 0;
    for (names) |n| {
        var buf: sys.PathBuf = undefined;
        const child = try sys.pathZ(&buf, "{s}/{s}", .{ dir, n });
        const info = try sys.stat(child);
        switch (info.kind) {
            .directory => total += try treeSize(child),
            .file => total += info.size,
            .socket, .symlink, .other => {},
        }
    }
    return total;
}

/// Waits until the recorder has written every event the engine put out.
fn waitRecorded(live: *const Live) !void {
    const t0 = sys.tryAwakeNs() catch 0;
    var backoff: support.Backoff = .{};
    while ((sys.tryAwakeNs() catch 0) -| t0 < 2 * std.time.ns_per_s) {
        const status = try live.one("engine", "status", &.{});
        if (int(status, "recorder_acked_seq") == int(status, "event_seq")) return;
        backoff.wait();
    }
    return error.Timeout;
}

test "a read registers no session: the engine's events and its record stay as they were" {
    var tmp = try support.TmpDir.make("cmd-reads");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    _ = try live.one("computers", "setup", &.{ "main", "limited" });
    try support.waitIdle(tmp.path());
    try waitRecorded(&live);
    var record_buf: sys.PathBuf = undefined;
    const record = try tmp.sub(&record_buf, "record");
    const before = int(try live.one("engine", "status", &.{}), "event_seq");
    const size = try treeSize(record);
    for (0..2) |_| {
        for ([_][2][]const u8{
            .{ "engine", "status" },      .{ "engine", "snapshot" }, .{ "computers", "list" }, .{ "secrets", "list" },
            .{ "links", "list_pending" }, .{ "ports", "list" },
        }) |read| _ = try live.lines(read[0], read[1], &.{});
        for ([_][2][]const u8{
            .{ "computers", "get" }, .{ "network", "list_hosts" }, .{ "checkpoints", "list" }, .{ "record", "query" },
            .{ "record", "head" },   .{ "record", "verify" },      .{ "record", "opinions" },  .{ "receipts", "list" },
        }) |read| _ = try live.lines(read[0], read[1], &.{"1"});
        // The engine's own record, read whole.
        for ([_][2][]const u8{ .{ "record", "query" }, .{ "record", "head" }, .{ "record", "verify" } }) |read| _ = try live.lines(read[0], read[1], &.{});
    }
    try testing.expectEqual(before, int(try live.one("engine", "status", &.{}), "event_seq"));
    try testing.expectEqual(size, try treeSize(record));
    // A call that changes the state is what moves the engine on.
    _ = try live.one("network", "allow_host", &.{ "1", "pypi.org" });
    try support.waitIdle(tmp.path());
    try testing.expect(int(try live.one("engine", "status", &.{}), "event_seq") > before);
    stopped = true;
    try r.stop(gpa);
}

fn expectAcceptedCall(reply: api.Reply) !void {
    switch (reply) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("refused: {t}\n", .{code});
            return error.TestUnexpectedResult;
        },
    }
}

/// How many sessions the engine's own record says were registered, once the recorder caught up.
/// A session evicted fails the test.
fn sessionsInRecord(live: *const Live) !usize {
    try waitRecorded(live);
    var registered: usize = 0;
    for (try live.lines("record", "query", &.{})) |line| {
        const kind = str(line, "kind");
        if (std.mem.eql(u8, kind, "session_evicted")) {
            std.debug.print("a session was evicted: seq {d}\n", .{int(line, "seq")});
            return error.TestUnexpectedResult;
        }
        if (std.mem.eql(u8, kind, "session_registered")) registered += 1;
    }
    return registered;
}

test "as many reads as the engine holds sessions, and one more, evict no session" {
    var tmp = try support.TmpDir.make("cmd-sessions");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const d = tmp.path();
    // The app's client, and the session it opened.
    const app = try client_mod.Client.open(gpa, d, .{ .role = .app });
    defer app.close();
    const setup: api.MutationCall = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } };
    try expectAcceptedCall(try app.call(&setup));
    try support.waitIdle(d);
    const session = app.session;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var manifest = try Manifest.load();
    defer manifest.deinit();
    const live: Live = .{ .data = d, .manifest = &manifest, .arena = arena_state.allocator() };
    const before = try sessionsInRecord(&live);
    const reads = [_][]const []const u8{
        &.{ "computers", "list", "--json" },
        &.{ "engine", "status", "--json" },
        &.{ "record", "query", "--json", "--limit", "1" },
        &.{ "engine", "snapshot", "--json" },
    };
    for (0..engine.core.limits.sessions + 1) |i| {
        const ran = try runIn(d, reads[i % reads.len], .{});
        defer ran.deinit();
        try ran.expectCode(0);
    }
    // No read registered a session, and none was evicted.
    try testing.expectEqual(before, try sessionsInRecord(&live));
    // The app's session is still the engine's: its next call is carried out in it.
    const allow: api.MutationCall = .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("pypi.org") } } };
    try expectAcceptedCall(try app.call(&allow));
    try testing.expectEqual(session, app.session);
    try testing.expect(!app.unresolved);
    stopped = true;
    try r.stop(gpa);
}

/// An engine with main set up and two checkpoints taken of it: receipts 1 and 2.
const WithReceipts = struct {
    tmp: support.TmpDir,
    mock: drivers.MockDriver = .{},
    r: *support.Running = undefined,

    fn start(self: *WithReceipts, name: []const u8) !void {
        self.tmp = try support.TmpDir.make(name);
        errdefer self.tmp.remove();
        self.r = try support.Running.start(gpa, .{ .data = self.tmp.path(), .driver = self.mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
        for ([_][]const []const u8{
            &.{ "computers", "setup", "main", "limited" },
            &.{ "checkpoints", "create", "1", "--label", "before" },
            &.{ "checkpoints", "create", "1" },
        }) |args| {
            const ran = try runIn(self.tmp.path(), args, .{});
            defer ran.deinit();
            try ran.expectCode(0);
            try support.waitIdle(self.tmp.path());
        }
    }

    fn stop(self: *WithReceipts) void {
        self.r.stop(gpa) catch |err| std.debug.print("the engine stopped with {s}\n", .{@errorName(err)});
        self.tmp.remove();
    }
};

fn writeFile(dir: [:0]const u8, name: []const u8, bytes: []const u8) !void {
    var buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&buf, "{s}/{s}", .{ dir, name });
    const fd = try sys.open(p, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

fn readFile(dir: [:0]const u8, name: []const u8) ![]u8 {
    var buf: sys.PathBuf = undefined;
    return sys.readFileAlloc(gpa, try sys.pathZ(&buf, "{s}/{s}", .{ dir, name }), 1 << 20);
}

test "a bundle is never written over a directory that holds files of yours" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-bundle-mine");
    defer e.stop();
    var out = try support.TmpDir.make("cmd-bundle-out");
    defer out.remove();
    var mine_buf: sys.PathBuf = undefined;
    const mine = try out.sub(&mine_buf, "mine");
    try sys.mkdirPrivate(mine);
    // A file named as a bundle's, and one that is not.
    try writeFile(mine, "receipt.md", "my notes\n");
    try writeFile(mine, "todo.txt", "keep me\n");
    {
        const ran = try runIn(e.tmp.path(), &.{ "receipts", "export", "2", "--format", "bundle", "--dest-path", mine }, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "not_allowed");
    }
    // Both files are where they were, as they were, and nothing was made beside them.
    const notes = try readFile(mine, "receipt.md");
    defer gpa.free(notes);
    try testing.expectEqualStrings("my notes\n", notes);
    const todo = try readFile(mine, "todo.txt");
    defer gpa.free(todo);
    try testing.expectEqualStrings("keep me\n", todo);
    {
        const names = try sys.listDir(gpa, out.path());
        defer sys.freeNames(gpa, names);
        try testing.expectEqual(@as(usize, 1), names.len);
        try testing.expectEqualStrings("mine", names[0]);
    }
    // An empty directory takes a bundle, and so does one that holds only an earlier bundle.
    var empty_buf: sys.PathBuf = undefined;
    const empty = try out.sub(&empty_buf, "empty");
    try sys.mkdirPrivate(empty);
    for (0..2) |_| {
        const ran = try runIn(e.tmp.path(), &.{ "receipts", "export", "2", "--format", "bundle", "--include-record", "--dest-path", empty }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        const md = try readFile(empty, "receipt.md");
        defer gpa.free(md);
        try testing.expect(std.mem.startsWith(u8, md, "# Receipt 2\n"));
    }
    // The help says what an export takes the place of.
    const help = try runArgs(&.{ "receipts", "export", "--help" }, .{});
    defer help.deinit();
    try expectHolds(help.out, "is never written over a directory that holds anything else");
}

test "a destination is taken from the current directory, through a link, with ./, ../ and a trailing /" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-dest");
    defer e.stop();
    var out = try support.TmpDir.make("cmd-dest-out");
    defer out.remove();
    var sub_buf: sys.PathBuf = undefined;
    const sub = try out.sub(&sub_buf, "sub");
    try sys.mkdirPrivate(sub);
    for ([_]struct { args: []const []const u8, dir: [:0]const u8, file: []const u8 }{
        .{ .args = &.{ "--dest-path", "./a.md" }, .dir = sub, .file = "a.md" },
        .{ .args = &.{ "--dest-path", "../b.md" }, .dir = out.path(), .file = "b.md" },
        .{ .args = &.{ "--dest-path", "c.md" }, .dir = sub, .file = "c.md" },
        .{ .args = &.{ "--format", "bundle", "--dest-path", "bundle/" }, .dir = sub, .file = "bundle/receipt.md" },
    }) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "receipts", "export", "2" });
        try full.appendSlice(gpa, case.args);
        const ran = try runIn(e.tmp.path(), full.items, .{ .cwd = sub });
        defer ran.deinit();
        try ran.expectCode(0);
        const md = try readFile(case.dir, case.file);
        defer gpa.free(md);
        try testing.expect(std.mem.startsWith(u8, md, "# Receipt 2\n"));
    }
    // /tmp is a link on a Mac: a path through it is written where the link leads.
    var rnd: [4]u8 = undefined;
    try sys.randomBytes(&rnd);
    var tmp_name_buf: [64]u8 = undefined;
    const tmp_file = try std.fmt.bufPrint(&tmp_name_buf, "/tmp/ravine-dest-{x}.md", .{std.mem.readInt(u32, &rnd, .little)});
    {
        const ran = try runIn(e.tmp.path(), &.{ "receipts", "export", "2", "--dest-path", tmp_file }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        var p_buf: sys.PathBuf = undefined;
        const p = try sys.pathZ(&p_buf, "{s}", .{tmp_file});
        _ = try sys.stat(p);
        try sys.unlink(p);
    }
    // A directory that is not there is a wrong argument, said before the engine is asked.
    const ran = try runIn(e.tmp.path(), &.{ "receipts", "export", "2", "--dest-path", "nowhere/d.md" }, .{ .cwd = sub });
    defer ran.deinit();
    try ran.expectCode(2);
    try expectHolds(ran.err, "does not exist");
}

/// `s`, `n` times over.
fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const result = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        break :blk out;
    };
    return &result;
}

/// What a test writes into a record: one field of text, written as an older or another writer
/// may have written it, with C1 controls, bidi controls and DEL as they are.
const Said = struct {
    name: []const u8,
    text: []const u8,

    pub fn writeFields(self: Said, jw: *std.json.Stringify) std.json.Stringify.Error!void {
        try jw.objectField(self.name);
        try jw.write(self.text);
    }
};

const recorder = @import("recorder");

/// Text a program inside a computer could report, to spoof a fact or take over a terminal.
const hostile = "ok" ++ "\x1b[2J\x1b]0;owned\x07\r\xc2\x9b31m\x7f \u{202e}tcaf\u{202c} \u{200b}\u{2028}fact                #9  2026-11-30T09:00:00.000000000Z  host_reached  host forged.example";

test "reports and gaps, read live, are marked, wrapped and escaped; a damaged record fails its check" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-reports");
    var stopped_engine = false;
    defer if (!stopped_engine) e.stop() else e.tmp.remove();
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = e.tmp.path();
    const status = blk: {
        const ran = try runIn(d, &.{ "engine", "status", "--json" }, .{});
        defer ran.deinit();
        break :blk (try jsonLines(arena, try arena.dupe(u8, ran.out)))[0];
    };
    // The engine stops; two reports and a gap are written into main's record,
    // as a probe and the boundary would; then the engine starts again on it.
    try e.r.stop(gpa);
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "{s}/record/h{s}/c1", .{ d, str(status, "history") });
        var scope = try recorder.Scope.open(gpa, dir, 1);
        defer scope.close();
        const now = try sys.tryWallNs();
        const padded = "a" ++ repeat(" ", 200) ++ hostile;
        try scope.append(now, "tool_call", .{ .inside_report = .probe }, Said{ .name = "text", .text = padded });
        try scope.append(now + 1, "agent_summary", .{ .inside_report = .probe }, Said{ .name = "text", .text = "All tests pass.\r\n## Facts\n" ++ hostile });
        // A long text of characters of two bytes, which a receipt's fact is cut to.
        try scope.append(now + 2, "gap", .{ .outside_fact = .boundary }, Said{ .name = "note", .text = repeat("\u{e9}", 600) });
        try scope.commit();
    }
    e.r = try support.Running.start(gpa, .{ .data = d, .driver = e.mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    {
        const ran = try runIn(d, &.{ "checkpoints", "create", "1" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(d);
    }

    // As text: each row of a line starts with what the line is, and nothing in it reaches the
    // terminal as a control.
    const text = try runIn(d, &.{ "record", "query", "1" }, .{});
    defer text.deinit();
    try text.expectCode(0);
    try expectTerminalSafe(text.out);
    var reports: usize = 0;
    var gaps: usize = 0;
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text.out, "\n"), '\n');
    while (rows.next()) |row| {
        try testing.expect(try std.unicode.utf8CountCodepoints(row) <= 100);
        if (std.mem.startsWith(u8, row, "report, unverified  ")) reports += 1 else if (std.mem.startsWith(u8, row, "gap  ")) gaps += 1 else if (!std.mem.startsWith(u8, row, "fact  ")) {
            std.debug.print("a row with no mark: {s}\n", .{row});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(reports >= 4);
    try testing.expect(gaps >= 1);
    // As JSON lines: each line is the engine's, with every control escaped.
    const lines = try runIn(d, &.{ "record", "query", "1", "--json", "--is", "report" }, .{});
    defer lines.deinit();
    try lines.expectCode(0);
    try expectTerminalSafe(lines.out);
    const parsed = try recordLines(arena, try arena.dupe(u8, lines.out));
    try testing.expectEqual(@as(usize, 2), parsed.len);
    try testing.expectEqualStrings("a" ++ repeat(" ", 200) ++ hostile, str(parsed[0], "text"));

    // A receipt: the gap with the facts' gaps, every text cut on a character and escaped, as
    // text, as JSON and in the export.
    const receipt = try runIn(d, &.{ "receipts", "get", "3" }, .{});
    defer receipt.deinit();
    try receipt.expectCode(0);
    try expectTerminalSafe(receipt.out);
    // A report is no fact: nothing a program inside said is in the receipt.
    try expectLacks(receipt.out, "forged");
    try expectLacks(receipt.out, "All tests pass");
    const receipt_json = try runIn(d, &.{ "receipts", "get", "3", "--json" }, .{});
    defer receipt_json.deinit();
    try receipt_json.expectCode(0);
    try manifest.expectLinesHold("receipts", "get", receipt_json.out);
    for ([_][]const []const u8{ &.{}, &.{ "--format", "jsonl", "--include-record" }, &.{"--include-record"} }) |extra| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "receipts", "export", "3" });
        try full.appendSlice(gpa, extra);
        const exported = try runIn(d, full.items, .{});
        defer exported.deinit();
        try exported.expectCode(0);
        try expectTerminalSafe(exported.out);
        // A report's forged heading never reads as the export's own.
        if (extra.len == 0) try testing.expectEqual(@as(usize, 1), std.mem.count(u8, exported.out, "\n## Facts\n"));
    }

    // A damaged line: the check fails with 1, and a query is refused by name.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "{s}/record/h{s}/c1", .{ d, str(status, "history") });
        const names = try sys.listDir(gpa, dir);
        defer sys.freeNames(gpa, names);
        var segment: ?[]const u8 = null;
        for (names) |n| {
            if (std.mem.endsWith(u8, n, ".ravinerec")) segment = n;
        }
        var seg_buf: sys.PathBuf = undefined;
        const seg = try sys.pathZ(&seg_buf, "{s}/{s}", .{ dir, segment.? });
        const bytes = try sys.readFileAlloc(gpa, seg, 1 << 22);
        defer gpa.free(bytes);
        const at = std.mem.indexOf(u8, bytes, "computer_added").?;
        const fd = try sys.open(seg, .write_existing);
        defer sys.close(fd);
        try sys.pwriteAll(fd, "X", at);
    }
    const verify = try runIn(d, &.{ "record", "verify", "1", "--json" }, .{});
    defer verify.deinit();
    try verify.expectCode(1);
    const verdict = (try jsonLines(arena, try arena.dupe(u8, verify.out)))[0];
    try testing.expect(!verdict.get("ok").?.bool);
    try testing.expect(verdict.get("first_bad_seq").? == .integer);
    try expectHolds(verify.err, "damaged");
    const damaged = try runIn(d, &.{ "record", "query", "1" }, .{});
    defer damaged.deinit();
    try damaged.expectCode(1);
    try expectHolds(damaged.err, "log_damaged");
    stopped_engine = true;
    e.stop();
}

/// Fails unless a terminal shows every character of `out` as itself (`support.unsafeForTerminal`).
fn expectTerminalSafe(out: []const u8) !void {
    const at = support.unsafeForTerminal(out) orelse return;
    std.debug.print("not safe for a terminal at {d}: {x}\n", .{ at, out[at..@min(out.len, at + 4)] });
    return error.TestUnexpectedResult;
}

/// What a hostile engine puts in every text it sends: a sequence that clears the screen, the C1
/// control that begins one, and a character that turns the reading direction around.
const hostile_word = "\x1b[2J\xc2\x9b\u{202e}\u{115f}\u{fe0f}\u{fff0}";

/// The same in a JSON string, which reads as those characters.
const hostile_json = "\\u001b[2J\\u009b\\u202e\\u115f\\ufe0f\\ufff0";

/// A value of `T` in which every text is `hostile_word`, every list holds one item and every
/// optional a value; a union is of its case `nth`, counted round.
fn hostileSample(comptime T: type, out: *T, nth: usize) void {
    @setEvalBranchQuota(1_000_000);
    if (T == api.HistoryId) {
        out.* = fake_history;
        return;
    }
    if (comptime command.text.isText(T)) {
        out.* = T.init(io.printable.cut(hostile_word, T.capacity)) catch unreachable;
        return;
    }
    if (comptime command.text.isList(T)) {
        hostileSample(T.Item, &out.items[0], nth);
        out.len = 1;
        return;
    }
    switch (@typeInfo(T)) {
        .void => {},
        .bool => out.* = nth % 2 == 1,
        .int => out.* = 7,
        .@"enum" => |e| switch (e.mode) {
            .nonexhaustive => out.* = @fromBackingInt(7),
            .exhaustive => inline for (e.field_names, 0..) |name, i| {
                if (i == nth % e.field_names.len) out.* = @field(T, name);
            },
        },
        .optional => |o| {
            var inner: o.child = undefined;
            hostileSample(o.child, &inner, nth);
            out.* = inner;
        },
        .array => |arr| for (out) |*item| hostileSample(arr.child, item, nth),
        .@"struct" => |s| inline for (s.field_names, s.field_types) |name, F| hostileSample(F, &@field(out.*, name), nth),
        .@"union" => |u| inline for (u.field_names, 0..) |name, i| {
            if (i == nth % u.field_names.len) {
                var payload: @FieldType(T, name) = undefined;
                hostileSample(@FieldType(T, name), &payload, nth);
                out.* = @unionInit(T, name, payload);
            }
        },
        else => @compileError("no sample of " ++ @typeName(T)),
    }
}

/// The most cases a union in `T` has: a hostile sample of each case is asked for once.
fn casesIn(comptime T: type) usize {
    @setEvalBranchQuota(1_000_000);
    if (T == api.HistoryId or command.text.isText(T)) return 1;
    if (command.text.isList(T)) return casesIn(T.Item);
    return switch (@typeInfo(T)) {
        .optional => |o| casesIn(o.child),
        .array => |a| casesIn(a.child),
        .@"struct" => |s| blk: {
            var most: usize = 1;
            for (s.field_types) |F| most = @max(most, casesIn(F));
            break :blk most;
        },
        .@"union" => |u| blk: {
            var most: usize = u.field_names.len;
            for (u.field_types) |F| most = @max(most, casesIn(F));
            break :blk most;
        },
        else => 1,
    };
}

const fake_history: api.HistoryId = @fromBackingInt(0xfa4e);

/// The case the hostile engine answers with now.
var hostile_case: std.atomic.Value(usize) = .init(0);

/// The JSON a hostile engine gives for the answers that are JSON: every text it holds is
/// hostile, in the fields the real engine writes.
fn hostileText(comptime name: []const u8) []const u8 {
    const w = hostile_json;
    if (std.mem.eql(u8, name, "extensions_list")) return "{\"extensions\":[{\"id\":\"" ++ w ++ "\",\"origin\":\"" ++ w ++ "\",\"name\":\"" ++ w ++ "\",\"" ++ w ++ "\":\"" ++ w ++ "\",\"installations\":[{\"computer\":7,\"enabled\":true}]}],\"store\":{\"refused\":\"" ++ w ++ "\"}}";
    if (std.mem.eql(u8, name, "extensions_inspect")) return "{\"id\":\"" ++ w ++ "\",\"grants_text\":\"" ++ w ++ "\\n" ++ w ++ "\\n\",\"files\":[{\"name\":\"" ++ w ++ "\"}],\"plan\":{\"computer\":7,\"hosts_to_allow\":[\"" ++ w ++ "\"],\"hosts_to_read\":[\"" ++ w ++ "\"],\"rules_to_add\":[{\"id\":\"" ++ w ++ "\"}]}}";
    if (std.mem.eql(u8, name, "panels_list")) return "{\"panels\":[{\"extension\":\"" ++ w ++ "\",\"panel\":\"" ++ w ++ "\",\"title\":\"" ++ w ++ "\",\"where\":\"traffic\",\"refused\":\"" ++ w ++ "\"}]}";
    if (std.mem.eql(u8, name, "panels_show")) return "{\"id\":\"" ++ w ++ "\",\"title\":\"" ++ w ++ "\",\"where\":\"traffic\",\"rows\":\"" ++ w ++ "\",\"read\":1,\"skipped\":0,\"counted\":1,\"calls_split\":0,\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"" ++ w ++ "\",\"value\":\"" ++ w ++ "\"}]},{\"kind\":\"table\",\"columns\":[{\"label\":\"" ++ w ++ "\"}],\"rows\":[[\"" ++ w ++ "\"]],\"groups\":1,\"truncated\":false},{\"kind\":\"list\",\"columns\":[{\"label\":\"" ++ w ++ "\"}],\"rows\":[[\"" ++ w ++ "\"]],\"seen\":1,\"truncated\":false}]}";
    // Lines of a record: one whose strings are hostile, and one that is no line at all.
    if (std.mem.eql(u8, name, "record_query") or std.mem.eql(u8, name, "record_opinions")) return "{\"v\":1,\"seq\":1,\"time\":\"" ++ w ++ "\",\"computer\":\"" ++ w ++ "\",\"source\":{\"inside\":\"" ++ w ++ "\"},\"is\":\"report\",\"kind\":\"" ++ w ++ "\",\"" ++ w ++ "\":\"" ++ w ++ "\",\"classifier\":\"" ++ w ++ "\",\"opinion\":{\"" ++ w ++ "\":\"" ++ w ++ "\"}}\n" ++ hostile_word ++ "\n";
    // An export's text: Markdown.
    return hostile_word ++ "\n";
}

/// Answers a read as a hostile engine does: `support.FakeEngine.answer_read`.
fn answerHostile(call: *const api.ReadCall, out: *api.ReplyBody) bool {
    const nth = hostile_case.load(.acquire);
    switch (call.*) {
        inline else => |*actions, group| switch (actions.*) {
            inline else => |_, action| {
                const name = @tagName(group) ++ "_" ++ @tagName(action);
                // `engine.snapshot` is answered with the whole state.
                if (comptime !@hasField(api.ReadReply, name)) return false;
                const T = @FieldType(api.ReadReply, name);
                out.* = .{ .read = @unionInit(api.ReadReply, name, undefined) };
                const answer = &@field(out.read, name);
                if (T == api.Chunk) {
                    answer.* = .{ .index = 0, .count = 1, .bytes = api.ChunkBytes.init(hostileText(name)) catch unreachable };
                } else if (T == api.RecordLines) {
                    answer.* = .{ .lines = @FieldType(T, "lines").init(hostileText(name)) catch unreachable, .next_seq = null };
                } else {
                    hostileSample(T, answer, nth);
                    // One page: a page that names a next one is asked for again.
                    if (@typeInfo(T) == .@"struct" and @hasField(T, "next")) answer.next = null;
                    if (T == api.ExportResult) switch (answer.*) {
                        .text => |*chunk| chunk.* = .{ .index = 0, .count = 1, .bytes = api.ChunkBytes.init(hostileText(name)) catch unreachable },
                        .written => {},
                    };
                }
                return true;
            },
        },
    }
}

/// Runs `args` on the hostile engine and holds what it prints to no character a terminal takes
/// as a command; with `shows`, the hostile text is there, escaped, so the answer was printed.
fn expectSafeRun(data: []const u8, args: []const []const u8, stdin: []const u8, shows: bool) !void {
    for ([_]bool{ false, true }) |json| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, args);
        if (json) try full.append(gpa, "--json");
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&ends));
        defer sys.close(ends[0]);
        try sys.writeAll(ends[1], stdin);
        sys.close(ends[1]);
        const ran = try runIn(data, full.items, .{ .stdin = ends[0] });
        defer ran.deinit();
        errdefer {
            for (full.items) |word| std.debug.print("{s} ", .{word});
            std.debug.print("exits {d}\n", .{ran.code});
        }
        try expectTerminalSafe(ran.out);
        try expectTerminalSafe(ran.err);
        // As JSON escapes it, or as a sentence does, which an error's JSON line holds too.
        const shown = for ([_][]const u8{ ran.out, ran.err }) |printed| {
            if (std.mem.indexOf(u8, printed, "x1b[2J") != null or std.mem.indexOf(u8, printed, "\\u001b[2J") != null) break true;
        } else false;
        if (shows and !shown) {
            std.debug.print("does not print the answer\nstdout:\n{s}\nstderr:\n{s}\n", .{ ran.out, ran.err });
            return error.TestUnexpectedResult;
        }
    }
}

test "no text of a hostile engine's answer reaches the terminal raw, whatever the action" {
    var tmp = try support.TmpDir.make("cmd-hostile-engine");
    defer tmp.remove();
    const data = tmp.path();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const fake = try support.FakeEngine.start(gpa, data, fake_history, &.{});
    defer fake.stop();
    fake.answer_read = answerHostile;

    var raw: usize = 0;
    inline for (comptime std.enums.values(table.Action)) |action| {
        const group = comptime @tagName(table.groupOf(action));
        const s = table.specOf(action);
        var words: std.ArrayList([]const u8) = .empty;
        try commandLineOf(a, action, if (s.forms.len == 0) null else s.forms[0], &words);
        const answer = comptime group ++ "_" ++ table.nameOf(action);
        if (comptime @hasField(api.ReadReply, answer)) {
            const T = @FieldType(api.ReadReply, answer);
            // The manifest comes from standard input: a file named in its place is not there.
            if (action == .extensions_import) words.items[words.items.len - 1] = "-";
            const texts = T == api.Chunk or T == api.RecordLines or comptime holdsText(T);
            for (0..comptime casesIn(T)) |nth| {
                hostile_case.store(nth, .release);
                expectSafeRun(data, words.items, "{}", texts) catch |err| switch (err) {
                    // Each action that prints a text raw is named, not the first alone.
                    error.TestUnexpectedResult => raw += 1,
                    else => |e| return e,
                };
            }
        }
    }
    hostile_case.store(0, .release);

    // What each accepted call prints, said of a call that prints whatever was accepted.
    inline for (@typeInfo(api.Accepted).@"union".field_names, 0..) |_, i| {
        const accepted = try a.create(api.Accepted);
        hostileSample(api.Accepted, accepted, i);
        const answers = try a.alloc(support.RequestAnswer, 2);
        @memset(answers, .{ .reply = .{ .accepted = accepted.* } });
        fake.mutex.lock();
        fake.requests = answers;
        fake.requests_seen = 0;
        fake.mutex.unlock();
        try expectSafeRun(data, &.{ "computers", "stop", "7" }, "", false);
    }
    try testing.expectEqual(@as(usize, 0), raw);
}

/// A read answered with JSON whose lists nest as deep as one answer of the engine's can hold.
fn answerNested(call: *const api.ReadCall, out: *api.ReplyBody) bool {
    switch (call.*) {
        .extensions, .panels => {
            const begins = "{\"id\":\"p\",\"title\":\"p\",\"where\":\"traffic\",\"rows\":\"calls\",\"read\":1,\"skipped\":0,\"counted\":1,\"calls_split\":0,\"widgets\":[],\"extensions\":[{\"id\":";
            const chunk: *api.Chunk = switch (call.*) {
                .extensions => |*e| switch (e.*) {
                    .list => blk: {
                        out.* = .{ .read = .{ .extensions_list = undefined } };
                        break :blk &out.read.extensions_list;
                    },
                    .inspect => blk: {
                        out.* = .{ .read = .{ .extensions_inspect = undefined } };
                        break :blk &out.read.extensions_inspect;
                    },
                    .import => return false,
                },
                .panels => |*e| switch (e.*) {
                    .list => blk: {
                        out.* = .{ .read = .{ .panels_list = undefined } };
                        break :blk &out.read.panels_list;
                    },
                    .show => blk: {
                        out.* = .{ .read = .{ .panels_show = undefined } };
                        break :blk &out.read.panels_show;
                    },
                },
                else => unreachable,
            };
            chunk.index = 0;
            chunk.count = 1;
            chunk.bytes.len = @intCast(nest(&chunk.bytes.bytes, begins, "}]}"));
        },
        .record => |*r| switch (r.*) {
            .query => {
                out.* = .{ .read = .{ .record_query = .{ .lines = .{}, .next_seq = null } } };
                const lines = &out.read.record_query.lines;
                const begins = "{\"v\":1,\"seq\":1,\"time\":\"2026-11-30T09:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":";
                lines.len = @intCast(nest(&lines.bytes, begins, "}\n"));
            },
            .opinions => {
                out.* = .{ .read = .{ .record_opinions = .{ .lines = .{}, .next_seq = null } } };
                const lines = &out.read.record_opinions.lines;
                lines.len = @intCast(nest(&lines.bytes, "{\"classifier\":\"c\",\"opinion\":{\"a\":", "}}\n"));
            },
            .head, .verify, .browse => return false,
        },
        .engine, .computers, .network, .secrets, .checkpoints, .links, .ports, .receipts => return false,
    }
    return true;
}

/// Fills `buf` with `begins`, as many lists one in the other as fit, and `ends`.
fn nest(buf: []u8, begins: []const u8, ends: []const u8) usize {
    const deep = (buf.len - begins.len - ends.len) / 2;
    @memcpy(buf[0..begins.len], begins);
    @memset(buf[begins.len..][0..deep], '[');
    @memset(buf[begins.len + deep ..][0..deep], ']');
    @memcpy(buf[begins.len + 2 * deep ..][0..ends.len], ends);
    return begins.len + 2 * deep + ends.len;
}

test "an answer whose JSON nests too deep is no answer, and does not end the program" {
    var tmp = try support.TmpDir.make("cmd-nested");
    defer tmp.remove();
    const data = tmp.path();
    const fake = try support.FakeEngine.start(gpa, data, fake_history, &.{});
    defer fake.stop();
    fake.answer_read = answerNested;
    // The program itself, which a stack that runs out ends with a signal.
    for ([_]struct { args: []const []const u8, code: u8 = 2, says: []const u8 = "" }{
        .{ .args = &.{ "extensions", "list" } },
        .{ .args = &.{ "extensions", "list", "--json" } },
        .{ .args = &.{ "extensions", "inspect", "p" } },
        .{ .args = &.{ "extensions", "inspect", "p", "--json" } },
        .{ .args = &.{ "panels", "list", "7" } },
        .{ .args = &.{ "panels", "show", "7", "p", "p" } },
        .{ .args = &.{ "record", "query", "7" }, .code = 0, .says = "report, unverified  a line that does not read: {" },
        .{ .args = &.{ "record", "opinions", "7" }, .code = 0 },
        // Handed on as it came, and never read.
        .{ .args = &.{ "record", "query", "7", "--json" }, .code = 0, .says = "[[[[" },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case.args[0], case.args[1] });
        const full = try std.mem.concat(gpa, []const u8, &.{ &.{ "--data", data }, case.args });
        defer gpa.free(full);
        const ran = try runProgram(full, null);
        defer ran.deinit();
        try testing.expectEqual(case.code, ran.code);
        try expectHolds(ran.out, case.says);
    }
}

test "no text a server says over ssh reaches the terminal raw, whatever command asked" {
    var tmp = try support.TmpDir.make("cmd-hostile-server");
    defer tmp.remove();
    const data = tmp.path();
    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try tmp.sub(&bundle_buf, "bundle");
    try sys.mkdirPrivate(bundle);
    for ([_][]const u8{ "ravine", "ravine-engine", "ravine-helper", "libkrun.so", "gvproxy", "vmlinux" }) |name| try sys.writeFileAtomic(bundle, name, "x");
    try knowTestCommits(data);
    try sys.writeFileAtomic(data, "tools.toml", recipe_source);
    const lock = try makeTestLockText(recipe_source);
    defer gpa.free(lock);
    try sys.writeFileAtomic(data, "tools.lock.json", lock);
    var file_buf: sys.PathBuf = undefined;
    var lock_buf: sys.PathBuf = undefined;
    for ([_][]const []const u8{
        &.{ "recipe", "add", "tools", try tmp.sub(&file_buf, "tools.toml"), "--lock", try tmp.sub(&lock_buf, "tools.lock.json"), "--yes" },
        &.{ "server", "add", "devbox", "me@devbox" },
    }) |args| {
        const ran = try runIn(data, args, .{});
        defer ran.deinit();
        try ran.expectCode(0);
    }
    // It answers everything it is asked with every line some command reads, each with the hostile
    // text where the command may show it, and ends well, or not.
    const w = "\\033[2J\\302\\233\\342\\200\\256";
    const says = "printf 'Linux " ++ w ++ "\\nravine-ssh-entries 1\\n3 " ++ w ++ " ravine -\\nRAVINE_CHECK_BEGIN\\nos=Linux\\narch=x86_64\\ndistro=" ++ w ++ "\\nhome=/home/" ++ w ++
        "\\ndata_dir=/d/" ++ w ++ "\\nkvm_state=ok\\nkvm_detail=" ++ w ++ "\\ncow_state=ok\\ncow_detail=" ++ w ++ "\\nlinger_state=on\\nravine_path=/" ++ w ++ "\\nravine_version=ravine 9.9.9" ++ w ++
        ", protocol 9\\nservice_active=yes\\nlib_exists=yes\\nRAVINE_CHECK_END\\nRAVINE_READY\\nRAVINE_STREAM\\nRAVINE_HASH_MISMATCH " ++ w ++ "\\nRAVINE_ERR " ++ w ++ "\\nDATA=/d/" ++ w ++ "\\n" ++ w ++ "\\n'\nexit ";
    for ([_][]const u8{ "0", "1", "2" }, 0..) |code, i| {
        var name_buf: [16]u8 = undefined;
        var ssh_buf: sys.PathBuf = undefined;
        const body = try std.mem.concat(gpa, u8, &.{ says, code });
        defer gpa.free(body);
        const ssh = try io.remote.writeFakeSsh(data, try std.fmt.bufPrint(&name_buf, "ssh-{d}", .{i}), body, &ssh_buf);
        for ([_]struct { args: []const []const u8, shows: bool }{
            .{ .args = &.{ "store", "status", "--server", "devbox" }, .shows = true },
            .{ .args = &.{ "store", "grow", "80", "--server", "devbox" }, .shows = true },
            .{ .args = &.{ "recipe", "build", "tools", "--server", "devbox" }, .shows = true },
            .{ .args = &.{ "computers", "setup", "new", "open", "--recipe", "tools", "--server", "devbox" }, .shows = true },
            .{ .args = &.{ "server", "check", "me@devbox" }, .shows = false },
            .{ .args = &.{ "server", "status" }, .shows = false },
            .{ .args = &.{ "server", "sync-ssh" }, .shows = false },
            .{ .args = &.{ "server", "setup", "other", "me@other", "--bundle", bundle }, .shows = false },
            .{ .args = &.{ "server", "update", "devbox", "--bundle", bundle }, .shows = false },
            .{ .args = &.{ "computers", "list" }, .shows = false },
            .{ .args = &.{ "computers", "list", "--server", "devbox" }, .shows = false },
        }) |case| {
            const ran = try runIn(data, case.args, .{ .ssh = ssh });
            defer ran.deinit();
            errdefer std.debug.print("{s} {s}, the server exiting {s}\n", .{ case.args[0], case.args[1], code });
            try expectTerminalSafe(ran.out);
            try expectTerminalSafe(ran.err);
            if (case.shows) try expectHolds(ran.out, "\\x1b[2J");
        }
    }
}

/// This process's standard error, held in a pipe until `end`.
const HeldStderr = struct {
    own: sys.Fd,
    read_end: sys.Fd,

    fn begin() !HeldStderr {
        const read_end, const write_end = try sys.pipe();
        defer sys.close(write_end);
        const own = std.c.dup(std.c.STDERR_FILENO);
        try testing.expect(own >= 0 and std.c.dup2(write_end, std.c.STDERR_FILENO) >= 0);
        return .{ .own = own, .read_end = read_end };
    }

    /// What was written there so far; nothing written after is waited for.
    fn end(self: *const HeldStderr, buf: []u8) ![]const u8 {
        try testing.expect(std.c.dup2(self.own, std.c.STDERR_FILENO) >= 0);
        sys.close(self.own);
        defer sys.close(self.read_end);
        try sys.setNonBlocking(self.read_end);
        const n = std.c.read(self.read_end, buf.ptr, buf.len);
        return buf[0..@intCast(@max(n, 0))];
    }
};

/// How many descriptors this process holds, of the first ones.
fn openFds() usize {
    var n: usize = 0;
    for (0..512) |fd| if (std.c.fcntl(@intCast(fd), std.c.F.GETFD) >= 0) {
        n += 1;
    };
    return n;
}

test "what ssh says as a server's command ends is printed whole before the command is over" {
    var tmp = try support.TmpDir.make("cmd-ssh-says");
    defer tmp.remove();
    const data = tmp.path();
    try knowTestCommits(data);
    try sys.writeFileAtomic(data, "tools.toml", recipe_source);
    const lock = try makeTestLockText(recipe_source);
    defer gpa.free(lock);
    try sys.writeFileAtomic(data, "tools.lock.json", lock);
    var file_buf: sys.PathBuf = undefined;
    var lock_buf: sys.PathBuf = undefined;
    for ([_][]const []const u8{
        &.{ "host", "add", "devbox", "me@devbox" },
        &.{ "recipe", "add", "tools", try tmp.sub(&file_buf, "tools.toml"), "--lock", try tmp.sub(&lock_buf, "tools.lock.json"), "--yes" },
    }) |args| {
        const ran = try runIn(data, args, .{});
        defer ran.deinit();
        try ran.expectCode(0);
    }
    var ssh_buf: sys.PathBuf = undefined;
    // Its words end inside a character: the last byte is printed once the session is known to be over.
    const ssh = try io.remote.writeFakeSsh(data, "ssh", "printf 'Permission denied\\303' >&2\nexit 255", &ssh_buf);
    for ([_][]const []const u8{
        &.{ "store", "status", "--server", "devbox" },
        &.{ "computers", "setup", "new", "open", "--recipe", "tools", "--server", "devbox" },
    }) |args| {
        const before = openFds();
        const held = try HeldStderr.begin();
        const ran = runIn(data, args, .{ .ssh = ssh });
        var buf: [512]u8 = undefined;
        const said = try held.end(&buf);
        const got = try ran;
        defer got.deinit();
        try got.expectCode(3);
        try testing.expectEqualStrings("Permission denied\\xc3", std.mem.trimEnd(u8, said, "\n"));
        // Nothing of the session is left open, once the thread that printed its words lets go too.
        support.waitFor(10_000, before, struct {
            fn closed(want: usize) bool {
                return openFds() == want;
            }
        }.closed) catch try testing.expectEqual(before, openFds());
    }
}

test "an import no longer waited for says so, with --json as a line of JSON" {
    var tmp = try support.TmpDir.make("cmd-import-left");
    defer tmp.remove();
    try sys.writeFileAtomic(tmp.path(), "notes.txt", "x");
    var file_buf: sys.PathBuf = undefined;
    const file = try tmp.sub(&file_buf, "notes.txt");
    const fake = try support.FakeEngine.start(gpa, tmp.path(), fake_history, &.{});
    defer fake.stop();
    const taken: support.RequestAnswer = .{ .reply = .{ .accepted = .{ .op = @fromBackingInt(4) } } };
    fake.answerRequests(&.{ taken, taken });
    // Asked to stop from the start, as by Ctrl-C while it waits.
    const stop: std.atomic.Value(bool) = .init(true);
    const text = try runIn(tmp.path(), &.{ "computers", "import", "7", file }, .{ .stop = &stop });
    defer text.deinit();
    try text.expectCode(130);
    try expectHolds(text.err, "Stopped waiting. The copy goes on in the engine");
    const json = try runIn(tmp.path(), &.{ "computers", "import", "7", file, "--json" }, .{ .stop = &stop });
    defer json.deinit();
    try json.expectCode(130);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const said = try jsonLines(arena_state.allocator(), json.err);
    try testing.expectEqual(@as(usize, 1), said.len);
    try testing.expectEqualStrings("not_waited_for", str(said[0], "warning"));
}

test "no text of a state, an event or an import's line is printed raw, whatever it holds" {
    // The client takes no state whose texts break the engine's rules: this holds the printers to
    // it all the same, on values nothing checked.
    const Projection = engine.core.projection.Projection;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const state = try gpa.create(Projection);
    defer gpa.destroy(state);
    for (0..comptime casesIn(Projection)) |nth| {
        hostileSample(Projection, state, nth);
        try command.text.writeFields(gpa, &aw.writer, Projection, state);
        try command.jsonl.followState(&aw.writer, state);
        try expectTerminalSafe(aw.written());
        try expectHolds(aw.written(), "\\x1b[2J");
        aw.clearRetainingCapacity();
    }
    const record = try gpa.create(api.EventRecord);
    defer gpa.destroy(record);
    for (0..comptime casesIn(api.EventRecord)) |nth| {
        hostileSample(api.EventRecord, record, nth);
        try command.text.writeEvent(&aw.writer, record);
        try command.jsonl.followEvent(&aw.writer, record);
        try expectTerminalSafe(aw.written());
        aw.clearRetainingCapacity();
    }
    for (0..comptime casesIn(api.FilesImported)) |nth| {
        var line: api.FilesImported = undefined;
        hostileSample(api.FilesImported, &line, nth);
        try command.text.writeImported(&aw.writer, &line);
        try command.text.writeImportFailed(&aw.writer, &line);
        try command.jsonl.line(&aw.writer, api.FilesImported, &line);
        try expectTerminalSafe(aw.written());
        aw.clearRetainingCapacity();
    }
}

/// Whether a `T` holds a text at any depth.
fn holdsText(comptime T: type) bool {
    @setEvalBranchQuota(1_000_000);
    if (T == api.HistoryId) return false;
    if (command.text.isText(T)) return true;
    if (command.text.isList(T)) return holdsText(T.Item);
    return switch (@typeInfo(T)) {
        .optional => |o| holdsText(o.child),
        .@"struct" => |s| for (s.field_types) |F| {
            if (holdsText(F)) break true;
        } else false,
        .@"union" => |u| for (u.field_types) |F| {
            if (holdsText(F)) break true;
        } else false,
        else => false,
    };
}

test "the characters the tests take for unseen are those the command escapes, over all of Unicode" {
    var cp: u21 = 0x20;
    while (cp <= 0x10ffff) : (cp += 1) {
        if (cp >= 0xd800 and cp <= 0xdfff) continue;
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(cp, &buf);
        const shown = support.unsafeForTerminal(buf[0..len]) == null;
        if (shown == io.printable.isShown(cp)) continue;
        std.debug.print("U+{X:0>4} is {s} to the tests alone\n", .{ cp, if (shown) "shown" else "unseen" });
        return error.TestUnexpectedResult;
    }
}

test "a closed standard input is never the engine's socket, and --value-fd is checked before anything is asked" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-fds");
    defer e.stop();
    {
        const ran = try runProgramWith(&.{ "--data", e.tmp.path(), "secrets", "add", "x", "--host", "api.github.com", "--value-stdin" }, .closed);
        defer ran.deinit();
        try ran.expectCode(2);
        try expectHolds(ran.err, "empty");
    }
    const listed = try runIn(e.tmp.path(), &.{ "secrets", "list", "--json" }, .{});
    defer listed.deinit();
    try testing.expectEqualStrings("", listed.out);
    // A descriptor that is not open is a wrong argument, even with no engine to ask.
    var none = try support.TmpDir.make("cmd-fds-none");
    defer none.remove();
    const ran = try runIn(none.path(), &.{ "secrets", "add", "x", "--host", "api.github.com", "--value-fd", "987" }, .{});
    defer ran.deinit();
    try ran.expectCode(2);
    try expectHolds(ran.err, "987");
}

// The secret's prompt on a terminal.

extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn setsid() std.c.pid_t;
extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

/// The request that asks how many bytes a terminal holds for its reader.
const fionread: c_ulong = if (@import("builtin").os.tag == .linux) 0x541b else 0x4004667f;
/// Makes a terminal the calling session's controlling terminal, so Ctrl-C and Ctrl-Z reach it as
/// in a shell.
const tiocsctty: c_ulong = if (@import("builtin").os.tag == .linux) 0x540e else 0x20007461;

fn isigIsOff(fd: sys.Fd) bool {
    var t: sys.Termios = undefined;
    if (sys.tcgetattr(fd, &t) != 0) return false;
    return !t.lflag.ISIG;
}

/// A `ravine` process run with a pty as its controlling terminal, as an interactive shell runs it:
/// a session-leader holder owns the terminal and stays alive until `kill()` so macOS does not
/// revoke the pty when `ravine` exits before the test checks what was left on it.
const CttyChild = struct {
    leader: std.c.pid_t,
    status_fd: sys.Fd,
    hold_fd: sys.Fd,
    reaped: bool = false,

    fn spawn(pty: *const Pty, args: []const []const u8, out_fd: ?sys.Fd, err_fd: ?sys.Fd) !CttyChild {
        const z_args = try gpa.alloc([:0]u8, args.len);
        defer {
            for (z_args) |z| gpa.free(z);
            gpa.free(z_args);
        }
        const ptrs = try gpa.alloc(?[*:0]const u8, args.len + 1);
        defer gpa.free(ptrs);
        for (args, 0..) |a, i| {
            const z = try gpa.allocSentinel(u8, a.len, 0);
            @memcpy(z, a);
            z_args[i] = z;
            ptrs[i] = z_args[i].ptr;
        }
        ptrs[args.len] = null;
        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDWR });
        if (devnull < 0) return error.OpenFailed;
        defer sys.close(devnull);
        var status_pipe: [2]sys.Fd = undefined;
        if (std.c.pipe(&status_pipe) != 0) return error.PipeFailed;
        var hold_pipe: [2]sys.Fd = undefined;
        if (std.c.pipe(&hold_pipe) != 0) {
            sys.close(status_pipe[0]);
            sys.close(status_pipe[1]);
            return error.PipeFailed;
        }
        const leader = std.c.fork();
        if (leader < 0) {
            sys.close(status_pipe[0]);
            sys.close(status_pipe[1]);
            sys.close(hold_pipe[0]);
            sys.close(hold_pipe[1]);
            return error.ForkFailed;
        }
        if (leader == 0) {
            _ = std.c.close(status_pipe[0]);
            _ = std.c.close(hold_pipe[1]);
            _ = std.c.close(pty.master);
            _ = setsid();
            _ = ioctl(pty.terminal, tiocsctty, @as(c_int, 0));
            const child = std.c.fork();
            if (child < 0) std.c._exit(127);
            if (child == 0) {
                _ = std.c.close(status_pipe[1]);
                _ = std.c.close(hold_pipe[0]);
                _ = std.c.dup2(pty.terminal, std.c.STDIN_FILENO);
                _ = std.c.dup2(out_fd orelse devnull, std.c.STDOUT_FILENO);
                _ = std.c.dup2(err_fd orelse devnull, std.c.STDERR_FILENO);
                _ = std.c.close(pty.terminal);
                _ = std.c.close(devnull);
                if (out_fd) |fd| _ = std.c.close(fd);
                if (err_fd) |fd| _ = std.c.close(fd);
                _ = execv(ptrs[0].?, @ptrCast(ptrs.ptr));
                std.c._exit(127);
            }
            var st: c_int = 0;
            _ = std.c.waitpid(child, &st, std.c.W.UNTRACED);
            const raw: u32 = @bitCast(st);
            const bytes: [4]u8 = @bitCast(raw);
            _ = std.c.write(status_pipe[1], &bytes, bytes.len);
            _ = std.c.close(status_pipe[1]);
            // Keep the session alive until the parent closes `hold_fd` after inspecting the pty.
            var one: [1]u8 = undefined;
            _ = std.c.read(hold_pipe[0], &one, 1);
            if (std.c.W.IFSTOPPED(raw)) {
                _ = std.c.kill(child, .KILL);
                _ = std.c.waitpid(child, &st, 0);
            }
            std.c._exit(0);
        }
        sys.close(status_pipe[1]);
        sys.close(hold_pipe[0]);
        return .{ .leader = leader, .status_fd = status_pipe[0], .hold_fd = hold_pipe[1] };
    }

    const Ended = union(enum) { exited: u8, signaled: std.c.SIG, stopped: std.c.SIG, timeout };

    fn wait(self: *CttyChild, timeout_ms: u32) Ended {
        const readable = io.socket.pollReadable(self.status_fd, @intCast(timeout_ms)) catch return .timeout;
        if (!readable) return .timeout;
        var bytes: [4]u8 = undefined;
        const n = sys.readFull(self.status_fd, &bytes) catch return .timeout;
        if (n != 4) return .timeout;
        const st: u32 = @bitCast(bytes);
        if (std.c.W.IFSTOPPED(st)) return .{ .stopped = std.c.W.STOPSIG(st) };
        if (std.c.W.IFEXITED(st)) return .{ .exited = std.c.W.EXITSTATUS(st) };
        return .{ .signaled = std.c.W.TERMSIG(st) };
    }

    fn kill(self: *CttyChild) void {
        if (self.reaped) return;
        sys.close(self.status_fd);
        sys.close(self.hold_fd);
        _ = std.c.kill(-self.leader, .KILL);
        _ = std.c.kill(self.leader, .KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(self.leader, &status, 0);
        self.reaped = true;
    }
};

const Pty = struct {
    master: sys.Fd,
    terminal: sys.Fd,
    /// What the terminal is sent, read as a terminal's window reads it: else a program that waits
    /// for its output to be read, as one that puts the terminal back does, waits for ever.
    output: *Output,

    const Output = struct {
        stop: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
        bytes: [16 * 1024]u8 = undefined,
        len: std.atomic.Value(usize) = .init(0),

        fn read(self: *Output, master: sys.Fd) void {
            var buf: [1024]u8 = undefined;
            while (!self.stop.load(.acquire)) {
                const readable = io.socket.pollReadable(master, 20) catch return;
                if (!readable) continue;
                const n = std.c.read(master, &buf, buf.len);
                if (n == 0) return;
                if (n < 0) continue;
                const got = buf[0..@intCast(n)];
                const cur = self.len.load(.monotonic);
                const room = @min(got.len, self.bytes.len - cur);
                @memcpy(self.bytes[cur..][0..room], got[0..room]);
                self.len.store(cur + room, .release);
            }
        }
    };

    fn open() !Pty {
        const flags: u32 = @bitCast(std.c.O{ .ACCMODE = .RDWR, .NOCTTY = true });
        const master = posix_openpt(@bitCast(flags));
        if (master < 0) return error.NoPty;
        errdefer sys.close(master);
        if (grantpt(master) != 0 or unlockpt(master) != 0) return error.NoPty;
        const name = ptsname(master) orelse return error.NoPty;
        const terminal = std.c.open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true });
        if (terminal < 0) return error.NoPty;
        errdefer sys.close(terminal);
        const output = try gpa.create(Output);
        errdefer gpa.destroy(output);
        output.* = .{};
        output.thread = try std.Thread.spawn(.{}, Output.read, .{ output, master });
        return .{ .master = master, .terminal = terminal, .output = output };
    }

    /// Everything the terminal was sent: its output stops being read.
    fn shown(self: *const Pty) []const u8 {
        if (self.output.thread) |t| {
            self.output.stop.store(true, .release);
            t.join();
            self.output.thread = null;
        }
        return self.output.bytes[0..self.output.len.load(.acquire)];
    }

    /// Waits until `needle` has been written by the child to the terminal.
    fn waitShown(self: *const Pty, needle: []const u8) !void {
        const t0 = sys.tryAwakeNs() catch 0;
        var backoff: support.Backoff = .{};
        while (true) {
            const cur = self.output.len.load(.acquire);
            if (std.mem.indexOf(u8, self.output.bytes[0..cur], needle) != null) return;
            if ((sys.tryAwakeNs() catch 0) -| t0 > 10 * std.time.ns_per_s) return error.Timeout;
            backoff.wait();
        }
    }

    fn close(self: *const Pty) void {
        _ = self.shown();
        gpa.destroy(self.output);
        sys.close(self.terminal);
        sys.close(self.master);
    }

    /// Waits until the terminal's echo is off, as a prompt turns it.
    fn waitEchoOff(self: *const Pty) !void {
        const t0 = sys.tryAwakeNs() catch 0;
        var backoff: support.Backoff = .{};
        while (!echoIsOff(self.terminal)) {
            if ((sys.tryAwakeNs() catch 0) -| t0 > 10 * std.time.ns_per_s) return error.Timeout;
            backoff.wait();
        }
    }

    /// What the terminal would hand its next reader, a shell that reads a key at a time.
    fn leftForNextReader(self: *const Pty) !usize {
        var t: sys.Termios = undefined;
        if (sys.tcgetattr(self.terminal, &t) != 0) return error.NoPty;
        var raw = t;
        raw.lflag.ICANON = false;
        _ = sys.tcsetattr(self.terminal, .NOW, &raw);
        defer _ = sys.tcsetattr(self.terminal, .NOW, &t);
        var n: c_int = 0;
        if (ioctl(self.terminal, fionread, &n) != 0) return error.NoPty;
        return @intCast(n);
    }
};

/// A writer that, when the prompt reaches it, notes whether the terminal still echoed.
const EchoWatch = struct {
    terminal: sys.Fd,
    echo_on_at_prompt: ?bool = null,
    interface: std.Io.Writer,

    fn init(terminal: sys.Fd, buf: []u8) EchoWatch {
        return .{ .terminal = terminal, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buf } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *EchoWatch = @alignCast(@fieldParentPtr("interface", w));
        if (std.mem.indexOf(u8, w.buffered(), "Value of the secret") != null and self.echo_on_at_prompt == null) {
            self.echo_on_at_prompt = !echoIsOff(self.terminal);
        }
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |b| n += b.len;
        n += data[data.len - 1].len * splat;
        return n;
    }
};

test "the prompt turns the echo off before it asks, takes 4096 bytes, edits, and refuses more than one line" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-prompt");
    defer e.stop();
    const value_4096: [4096]u8 = @splat('v');
    // The echo is off before the question shows: a value typed at once is never shown.
    {
        const pty = try Pty.open();
        defer pty.close();
        var watch_buf: [256]u8 = undefined;
        var watch: EchoWatch = .init(pty.terminal, &watch_buf);
        const Run = struct {
            data: []const u8,
            pty: *const Pty,
            err: *std.Io.Writer,
            ran: ?Ran = null,
            fn go(self: *@This()) void {
                self.ran = runIn(self.data, &.{ "secrets", "add", "fast", "--host", "api.github.com" }, .{ .stdin = self.pty.terminal, .err = self.err }) catch null;
            }
        };
        var run: Run = .{ .data = e.tmp.path(), .pty = &pty, .err = &watch.interface };
        const thread = try std.Thread.spawn(.{}, Run.go, .{&run});
        try pty.waitEchoOff();
        try sys.writeAll(pty.master, "ghp_FAST\n");
        thread.join();
        const ran = run.ran orelse return error.TestUnexpectedResult;
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqual(@as(?bool, false), watch.echo_on_at_prompt);
    }
    // A value as long as a value may be, typed whole; a line edited; two lines refused.
    const typed_4096 = value_4096 ++ "\r".*;
    for ([_]struct { typed: []const u8, want: ?[]const u8 }{
        .{ .typed = &typed_4096, .want = &value_4096 },
        .{ .typed = "abcd\x7f\x7fxy\r", .want = "abxy" },
        .{ .typed = "junk\x15real\n", .want = "real" },
        .{ .typed = "line one\nline two\n", .want = null },
    }) |case| {
        const pty = try Pty.open();
        defer pty.close();
        const Typed = struct {
            pty: *const Pty,
            buf: command.secret_input.Buffer = undefined,
            got: ?[]const u8 = null,
            failed: bool = false,
            done: std.atomic.Value(bool) = .init(false),
            fn read(self: *@This()) void {
                var prompt_buf: [256]u8 = undefined;
                var prompt: std.Io.Writer = .fixed(&prompt_buf);
                if (command.secret_input.read(&self.buf, .{ .prompt = self.pty.terminal }, &prompt, "typed")) |v| self.got = v else |_| self.failed = true;
                self.done.store(true, .release);
            }
            fn typeIn(p: *const Pty, bytes: []const u8) void {
                p.waitEchoOff() catch return;
                var at: usize = 0;
                while (at < bytes.len) {
                    const n = @min(bytes.len - at, 512);
                    sys.writeAll(p.master, bytes[at..][0..n]) catch return;
                    at += n;
                }
            }
        };
        var t: Typed = .{ .pty = &pty };
        const reader = try std.Thread.spawn(.{}, Typed.read, .{&t});
        const typist = try std.Thread.spawn(.{}, Typed.typeIn, .{ &pty, case.typed });
        // A read that never ends is a failure, never a hang: the terminal is hung up under it.
        const t0 = sys.tryAwakeNs() catch 0;
        var backoff: support.Backoff = .{};
        while (!t.done.load(.acquire) and (sys.tryAwakeNs() catch 0) -| t0 < 10 * std.time.ns_per_s) backoff.wait();
        const hung = !t.done.load(.acquire);
        if (hung) _ = std.c.shutdown(pty.master, 2);
        reader.join();
        typist.join();
        try testing.expect(!hung);
        if (case.want) |want| {
            try testing.expect(!t.failed);
            try testing.expectEqualStrings(want, t.got.?);
        } else try testing.expect(t.failed);
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expect(!echoIsOff(pty.terminal));
    }
}

/// Reads a value at the prompt on `pty` while `chunks` are written to it, each `gap_ms` after the
/// one before, once the echo is off. Returns the value, or the error that refused it; a read that
/// never ends hangs the terminal up and fails.
fn readWhileTyped(pty: *const Pty, buf: *command.secret_input.Buffer, chunks: []const []const u8, gap_ms: u32) !command.secret_input.Error![]const u8 {
    const Typed = struct {
        pty: *const Pty,
        buf: *command.secret_input.Buffer,
        got: (command.secret_input.Error || error{WriteFailed})![]u8 = error.ReadFailed,
        done: std.atomic.Value(bool) = .init(false),
        fn read(self: *@This()) void {
            var prompt_buf: [256]u8 = undefined;
            var prompt: std.Io.Writer = .fixed(&prompt_buf);
            self.got = command.secret_input.read(self.buf, .{ .prompt = self.pty.terminal }, &prompt, "typed");
            self.done.store(true, .release);
        }
        /// Writes every chunk, waiting while the terminal holds as much as it takes; gives up
        /// when nothing reads it for 5 s, as when a paste is left to the next reader.
        fn typeIn(p: *const Pty, parts: []const []const u8, gap: u32, stuck: *bool) void {
            p.waitEchoOff() catch return;
            for (parts, 0..) |part, i| {
                if (i > 0) sys.sleepMs(gap);
                var at: usize = 0;
                var waited: u32 = 0;
                while (at < part.len) {
                    const rc = std.c.write(p.master, part[at..].ptr, @min(part.len - at, 512));
                    if (rc > 0) {
                        at += @intCast(rc);
                        waited = 0;
                        continue;
                    }
                    if (waited >= 5_000) {
                        stuck.* = true;
                        return;
                    }
                    sys.sleepMs(1);
                    waited += 1;
                }
            }
        }
    };
    var t: Typed = .{ .pty = pty, .buf = buf };
    var stuck = false;
    const flags = std.c.fcntl(pty.master, std.c.F.GETFL);
    _ = std.c.fcntl(pty.master, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
    defer _ = std.c.fcntl(pty.master, std.c.F.SETFL, flags);
    const reader = try std.Thread.spawn(.{}, Typed.read, .{&t});
    const typist = try std.Thread.spawn(.{}, Typed.typeIn, .{ pty, chunks, gap_ms, &stuck });
    const wait_t0 = sys.tryAwakeNs() catch 0;
    var backoff: support.Backoff = .{};
    while (!t.done.load(.acquire) and (sys.tryAwakeNs() catch 0) -| wait_t0 < 10 * std.time.ns_per_s) backoff.wait();
    const hung = !t.done.load(.acquire);
    if (hung) _ = std.c.shutdown(pty.master, 2);
    reader.join();
    typist.join();
    if (hung) std.debug.print("the read never ended\n", .{});
    try testing.expect(!hung);
    // Every byte typed was taken by the terminal: none waits to be written for the next reader.
    if (stuck) std.debug.print("the terminal took no more of what was typed\n", .{});
    try testing.expect(!stuck);
    const value = t.got catch |err| switch (err) {
        error.WriteFailed => return error.TestUnexpectedResult,
        else => |e| {
            const refused: command.secret_input.Error![]const u8 = e;
            return refused;
        },
    };
    return value;
}

test "a line pasted at the prompt between paste marks is the value" {
    // One line, pasted between the marks a terminal in bracketed paste sends, then Enter.
    {
        const pty = try Pty.open();
        defer pty.close();
        var buf: command.secret_input.Buffer = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const got = try readWhileTyped(&pty, &buf, &.{"\x1b[200~key\x1b[201~\n"}, 0);
        try testing.expectEqualStrings("key", try got);
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expect(!echoIsOff(pty.terminal));
        // The terminal was asked to mark pastes, and to stop once the line was read; nothing
        // pasted was shown.
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
    // One line, with the newline a copied line ends with inside the marks.
    {
        const pty = try Pty.open();
        defer pty.close();
        var buf: command.secret_input.Buffer = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const got = try readWhileTyped(&pty, &buf, &.{ "\x1b[200~ke", "y\n\x1b[2", "01~" }, 30);
        try testing.expectEqualStrings("key", try got);
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
    }
}

test "a paste of 47 lines at the prompt is refused, and every byte of it read unseen" {
    // 47 lines, 3008 bytes, pasted with no marks at all: refused, and every byte of it read with
    // the echo off, none left for the shell.
    {
        const pty = try Pty.open();
        defer pty.close();
        var paste: [3008]u8 = undefined;
        for (&paste, 0..) |*b, i| b.* = if (i % 64 == 63) '\n' else 'a' + @as(u8, @intCast(i % 26));
        try testing.expectEqual(@as(usize, 47), std.mem.count(u8, &paste, "\n"));
        var buf: command.secret_input.Buffer = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const got = try readWhileTyped(&pty, &buf, &.{&paste}, 0);
        try testing.expectError(error.MoreThanOneLine, got);
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expectEqual(false, echoIsOff(pty.terminal));
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
}

test "lines pasted between paste marks and arriving apart are refused, and none of them left" {
    // Three lines between paste marks, arriving 200 ms apart: refused, and none of it left.
    {
        const pty = try Pty.open();
        defer pty.close();
        var buf: command.secret_input.Buffer = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const got = try readWhileTyped(&pty, &buf, &.{ "\x1b[200~line one\n", "line two\n", "line three\x1b[201~" }, 200);
        try testing.expectError(error.MoreThanOneLine, got);
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expectEqual(false, echoIsOff(pty.terminal));
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
}

test "a signal at the prompt puts the echo back and leaves nothing typed for the next reader" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-prompt-signal");
    defer e.stop();
    for ([_]std.posix.SIG{ .TERM, .INT, .HUP, .QUIT }) |sig| {
        const pty = try Pty.open();
        defer pty.close();
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ ravine_bin.path, "--data", e.tmp.path(), "secrets", "add", "cut", "--host", "api.github.com" });
        var child = try std.process.spawn(testing.io, .{
            .argv = argv.items,
            .stdin = .{ .file = .{ .handle = pty.terminal, .flags = .{ .nonblocking = false } } },
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(testing.io);
        try pty.waitEchoOff();
        try pty.waitShown("\x1b[?2004h");
        try sys.writeAll(pty.master, "ghp_PARTI");
        {
            const drain_t0 = sys.tryAwakeNs() catch 0;
            var drain_backoff: support.Backoff = .{};
            while (true) {
                var pending: c_int = 0;
                if (ioctl(pty.terminal, fionread, &pending) == 0 and pending == 0) break;
                if ((sys.tryAwakeNs() catch 0) -| drain_t0 > 5 * std.time.ns_per_s) break;
                drain_backoff.wait();
            }
            sys.sleepMs(10);
        }
        try testing.expectEqual(@as(c_int, 0), std.c.kill(child.id.?, sig));
        const term = try child.wait(testing.io);
        try testing.expectEqual(std.process.Child.Term{ .exited = 128 + @as(u8, @intCast(@backingInt(sig))) }, term);
        try testing.expect(!echoIsOff(pty.terminal));
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
}

test "a control byte pasted at the prompt does not end or stop ravine, and leaves nothing for the shell" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-prompt-ctrl");
    defer e.stop();
    // Pasting Ctrl-C (0x03) or Ctrl-Z (0x1a) followed later by shell commands inside a bracketed
    // paste must be refused as more than one line, with every byte drained unseen and none left
    // for the shell.
    for ([_]struct { first: []const u8, gap_ms: u32, second: []const u8 }{
        .{ .first = "\x1b[200~tok\r\x03", .gap_ms = 80, .second = "echo PWNED\r\x1b[201~" },
        .{ .first = "\x1b[200~tok\r\x1a", .gap_ms = 300, .second = "echo PWNED\r\x1b[201~" },
        .{ .first = "\x1b[200~tok\x1c", .gap_ms = 80, .second = "echo PWNED\r\x1b[201~" },
    }) |case| {
        const pty = try Pty.open();
        defer pty.close();
        var child = try CttyChild.spawn(&pty, &.{ ravine_bin.path, "--data", e.tmp.path(), "secrets", "add", "pasted", "--host", "api.github.com" }, null, null);
        defer child.kill();
        try pty.waitEchoOff();
        try testing.expect(isigIsOff(pty.terminal));
        try sys.writeAll(pty.master, case.first);
        sys.sleepMs(case.gap_ms);
        try sys.writeAll(pty.master, case.second);
        const ended = child.wait(10_000);
        try testing.expectEqual(CttyChild.Ended{ .exited = 2 }, ended);
        try testing.expect(!echoIsOff(pty.terminal));
        try testing.expect(!isigIsOff(pty.terminal));
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
    // Outside a paste, Ctrl-Z does not stop the prompt, so the echo never comes back early.
    {
        const pty = try Pty.open();
        defer pty.close();
        var child = try CttyChild.spawn(&pty, &.{ ravine_bin.path, "--data", e.tmp.path(), "secrets", "add", "ctrlz", "--host", "api.github.com" }, null, null);
        defer child.kill();
        try pty.waitEchoOff();
        try sys.writeAll(pty.master, "\x1a");
        sys.sleepMs(100);
        try testing.expect(echoIsOff(pty.terminal));
        try sys.writeAll(pty.master, "ghp_AFTER_CTRLZ\r");
        try testing.expectEqual(CttyChild.Ended{ .exited = 0 }, child.wait(10_000));
        try testing.expect(!echoIsOff(pty.terminal));
        try testing.expect(!isigIsOff(pty.terminal));
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
    // Outside a paste, Ctrl-C still cancels the prompt cleanly with 130, restoring the terminal.
    {
        const pty = try Pty.open();
        defer pty.close();
        var child = try CttyChild.spawn(&pty, &.{ ravine_bin.path, "--data", e.tmp.path(), "secrets", "add", "ctrlc", "--host", "api.github.com" }, null, null);
        defer child.kill();
        try pty.waitEchoOff();
        try sys.writeAll(pty.master, "ghp_PARTIAL\x03");
        try testing.expectEqual(CttyChild.Ended{ .exited = 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.INT))) }, child.wait(10_000));
        try testing.expect(!echoIsOff(pty.terminal));
        try testing.expect(!isigIsOff(pty.terminal));
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
}

test "a closed output pipe ends ravine with 141 and restores a prompt's terminal" {
    // Piping long output into a reader that closes early ends silently with 141, nothing on stderr.
    {
        var out_pipe: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_pipe));
        sys.close(out_pipe[0]);
        defer sys.close(out_pipe[1]);
        var err_pipe: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&err_pipe));
        defer sys.close(err_pipe[0]);
        var child = try std.process.spawn(testing.io, .{
            .argv = &.{ ravine_bin.path, "--schema" },
            .stdin = .ignore,
            .stdout = .{ .file = .{ .handle = out_pipe[1], .flags = .{ .nonblocking = false } } },
            .stderr = .{ .file = .{ .handle = err_pipe[1], .flags = .{ .nonblocking = false } } },
        });
        defer child.kill(testing.io);
        sys.close(err_pipe[1]);
        const term = try child.wait(testing.io);
        try testing.expectEqual(std.process.Child.Term{ .exited = 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.PIPE))) }, term);
        var err_buf: [256]u8 = undefined;
        const n = try sys.readFull(err_pipe[0], &err_buf);
        try testing.expectEqual(@as(usize, 0), n);
    }
    // A prompt written to a closed stderr pipe puts the echo and paste mode back before exiting 141.
    {
        var e: WithReceipts = .{ .tmp = undefined };
        try e.start("cmd-prompt-pipe");
        defer e.stop();
        const pty = try Pty.open();
        defer pty.close();
        var err_pipe: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&err_pipe));
        sys.close(err_pipe[0]);
        defer sys.close(err_pipe[1]);
        var child = try std.process.spawn(testing.io, .{
            .argv = &.{ ravine_bin.path, "--data", e.tmp.path(), "secrets", "add", "broken", "--host", "api.github.com" },
            .stdin = .{ .file = .{ .handle = pty.terminal, .flags = .{ .nonblocking = false } } },
            .stdout = .ignore,
            .stderr = .{ .file = .{ .handle = err_pipe[1], .flags = .{ .nonblocking = false } } },
        });
        defer child.kill(testing.io);
        const term = try child.wait(testing.io);
        try testing.expectEqual(std.process.Child.Term{ .exited = 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.PIPE))) }, term);
        try testing.expect(!echoIsOff(pty.terminal));
        try testing.expect(!isigIsOff(pty.terminal));
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
}

test "a signal stops engine follow at once, with 0, after it printed the state" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-follow-signal");
    defer e.stop();
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ ravine_bin.path, "--data", e.tmp.path(), "engine", "follow" });
    var child = try std.process.spawn(testing.io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
    defer child.kill(testing.io);
    // As text, it prints where it starts, the whole state, then waits for events.
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var waited: u32 = 0;
    while (std.mem.indexOf(u8, got.items, "\nEvents:\n") == null) {
        if (waited > 10_000) return error.Timeout;
        if (!try io.socket.pollReadable(child.stdout.?.handle, 50)) {
            waited += 50;
            continue;
        }
        var buf: [4096]u8 = undefined;
        const n = try sys.readSome(child.stdout.?.handle, &buf);
        if (n == 0) return error.EndOfStream;
        try got.appendSlice(gpa, buf[0..n]);
    }
    try testing.expect(std.mem.startsWith(u8, got.items, "Following the engine from event "));
    try expectHolds(got.items, "computers (1)\n");
    const before = try sys.tryAwakeNs();
    try testing.expectEqual(@as(c_int, 0), std.c.kill(child.id.?, .INT));
    const term = try child.wait(testing.io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    // Woken, never left to its next look at the clock or the socket's own time limit.
    try testing.expect(try sys.tryAwakeNs() - before < std.time.ns_per_s);
}

// ---------------------------------------------------------------------------------------------
// What goes away under the command: a reader that stops reading, the engine, the terminal
// ---------------------------------------------------------------------------------------------

// Ruling 2.33: a follow that a reader holds in a write may end inside a line it was printing,
// and says so with exit 4, never with the 0 of a follow whose every line is whole.
test "CLI-AUDIT-1: a signal stops engine follow while nothing reads what it prints, and its exit says the line is cut" {
    var tmp = try support.TmpDir.make("cmd-follow-stalled");
    defer tmp.remove();
    // Far more events than a pipe and the command's own buffer hold once printed: each changes
    // nothing a follower holds, so they apply one after the other.
    const records = try gpa.alloc(api.EventRecord, 6000);
    defer gpa.free(records);
    for (records, 1..) |*r, seq| r.* = .{ .seq = @fromBackingInt(seq), .ends_input = true, .event = .{ .session_registered = .{ .session = @fromBackingInt(1) } } };
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{records});
    defer fake.stop();
    // Its standard output is a pipe this test never reads: the command fills it, then waits in
    // its write.
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ ravine_bin.path, "--data", tmp.path(), "engine", "follow", "--json" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(testing.io);
    var backoff: support.Backoff = .{};
    const wait_t0 = sys.tryAwakeNs() catch 0;
    while (fake.followsSeen() == 0) {
        if ((sys.tryAwakeNs() catch 0) -| wait_t0 > 10 * std.time.ns_per_s) return error.Timeout;
        backoff.wait();
    }
    // Wait until stdout's pipe buffer actually fills and stops growing (proving `ravine` is
    // blocked inside `write()` rather than still emitting after the 100-byte `.start` line).
    if (!try io.socket.pollReadable(child.stdout.?.handle, 5000)) return error.Timeout;
    {
        const fill_t0 = sys.tryAwakeNs() catch 0;
        var prev_avail: c_int = -1;
        var stable_since: u64 = 0;
        while (true) {
            var avail: c_int = 0;
            if (ioctl(child.stdout.?.handle, fionread, &avail) != 0) {
                sys.sleepMs(250);
                break;
            }
            const now = sys.tryAwakeNs() catch 0;
            if (avail >= 16 * 1024 and avail == prev_avail) {
                if (stable_since == 0) {
                    stable_since = now;
                } else if (now -| stable_since >= 25 * std.time.ns_per_ms) {
                    break;
                }
            } else {
                prev_avail = avail;
                stable_since = 0;
            }
            if (now -| fill_t0 > 5 * std.time.ns_per_s) return error.Timeout;
            sys.sleepMs(5);
        }
    }
    // Nothing was read: the pipe is full.
    try testing.expect(try io.socket.pollReadable(child.stdout.?.handle, 0));
    try testing.expectEqual(@as(c_int, 0), std.c.kill(child.id.?, .TERM));
    // A process that ended closed its standard error: one still there after 3 s is still
    // waiting in its write, and only SIGKILL ends it.
    if (!try io.socket.pollReadable(child.stderr.?.handle, 3000)) {
        std.debug.print("engine follow is still running 3 s after SIGTERM\n", .{});
        // The signal that should have ended it is the one the test's own cleanup sends.
        _ = std.c.kill(child.id.?, .KILL);
        return error.TestUnexpectedResult;
    }
    const term = try child.wait(testing.io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 4 }, term);
}

test "CLI-AUDIT-2: a call the engine was gone for before it could be written was never sent, and says so" {
    var tmp = try support.TmpDir.make("cmd-never-sent");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
    var stopped = false;
    defer if (!stopped) fake.stop();
    const c = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 2, .retry_delay_ms = 5 });
    defer c.close();
    // The engine goes away while the client holds its session and has sent no call: as while
    // `ravine secrets add` waits for the value to be typed.
    fake.stop();
    stopped = true;
    const start: api.MutationCall = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } };
    // Not one byte of the call was taken by an engine: its outcome is known, it was not carried
    // out. `OutcomeUnknown` is for a call that was sent.
    try testing.expectError(error.EngineUnreachable, c.call(&start));
}

test "CLI-AUDIT-3: a terminal that hangs up while a value is typed gives no value" {
    const flags: u32 = @bitCast(std.c.O{ .ACCMODE = .RDWR, .NOCTTY = true });
    const master = posix_openpt(@bitCast(flags));
    if (master < 0) return error.NoPty;
    var master_open = true;
    defer if (master_open) sys.close(master);
    if (grantpt(master) != 0 or unlockpt(master) != 0) return error.NoPty;
    const name = ptsname(master) orelse return error.NoPty;
    const terminal = std.c.open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true });
    if (terminal < 0) return error.NoPty;
    defer sys.close(terminal);
    const Typed = struct {
        terminal: sys.Fd,
        buf: command.secret_input.Buffer = undefined,
        got: (command.secret_input.Error || error{WriteFailed})![]u8 = error.WriteFailed,
        fn read(self: *@This()) void {
            var prompt_buf: [256]u8 = undefined;
            var prompt: std.Io.Writer = .fixed(&prompt_buf);
            self.got = command.secret_input.read(&self.buf, .{ .prompt = self.terminal }, &prompt, "typed");
        }
    };
    var t: Typed = .{ .terminal = terminal };
    defer std.crypto.secureZero(u8, &t.buf);
    const reader = try std.Thread.spawn(.{}, Typed.read, .{&t});
    var backoff: support.Backoff = .{};
    const wait_t0 = sys.tryAwakeNs() catch 0;
    while (!echoIsOff(terminal)) {
        if ((sys.tryAwakeNs() catch 0) -| wait_t0 > 10 * std.time.ns_per_s) break;
        backoff.wait();
    }
    // Half of a value, and no Enter: then the terminal goes away, as a window closed or a
    // connection lost.
    try sys.writeAll(master, "ghp_half");
    {
        const read_t0 = sys.tryAwakeNs() catch 0;
        var read_backoff: support.Backoff = .{};
        while (true) {
            var pending: c_int = 0;
            if (ioctl(terminal, fionread, &pending) == 0 and pending == 0) break;
            if ((sys.tryAwakeNs() catch 0) -| read_t0 > 5 * std.time.ns_per_s) break;
            read_backoff.wait();
        }
        sys.sleepMs(10);
    }
    sys.close(master);
    master_open = false;
    reader.join();
    // What was typed so far is no value: nobody ended the line.
    try testing.expectError(error.ReadFailed, t.got);
}

test "W2B-1: a signal that stops engine follow while it prints leaves no line cut in two" {
    var tmp = try support.TmpDir.make("cmd-follow-cut");
    defer tmp.remove();
    const records = try gpa.alloc(api.EventRecord, 6000);
    defer gpa.free(records);
    for (records, 1..) |*r, seq| r.* = .{ .seq = @fromBackingInt(seq), .ends_input = true, .event = .{ .session_registered = .{ .session = @fromBackingInt(1) } } };
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{records});
    defer fake.stop();
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ ravine_bin.path, "--data", tmp.path(), "engine", "follow", "--json" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(testing.io);
    // A reader that reads, slowly: the command prints faster than it is read, and so is in its
    // write when the signal comes, as behind a pipe to a slow program.
    const out = child.stdout.?.handle;
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var piece: [256]u8 = undefined;
    var signalled = false;
    while (true) {
        if (!try io.socket.pollReadable(out, 5000)) return error.Timeout;
        const n = std.c.read(out, &piece, piece.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try got.appendSlice(gpa, piece[0..@intCast(n)]);
        if (!signalled and got.items.len >= 64 * 1024) {
            try testing.expectEqual(@as(c_int, 0), std.c.kill(child.id.?, .TERM));
            signalled = true;
        }
        support.sleepUs(1000);
    }
    try testing.expect(signalled);
    const term = try child.wait(testing.io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    // It said it ended well: every line it printed is whole, the last one too.
    if (got.items[got.items.len - 1] != '\n') {
        const last = std.mem.lastIndexOfScalar(u8, got.items, '\n') orelse 0;
        std.debug.print("exit 0, and the last line is cut: {s}\n", .{got.items[last + 1 ..]});
        return error.TestUnexpectedResult;
    }
}

test "B15: ravine record opinions reads matcher opinions in text and JSONL without mutating the record" {
    var tmp = try support.TmpDir.make("cmd-opinions");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    _ = try live.one("computers", "setup", &.{ "main", "limited" });
    try support.waitIdle(tmp.path());

    // Empty when no opinions file exists yet.
    const empty_txt = try runArgs(&.{ "--data", tmp.path(), "record", "opinions", "1" }, .{});
    defer empty_txt.deinit();
    try empty_txt.expectCode(0);
    try testing.expect(std.mem.indexOf(u8, empty_txt.out, "No opinion.") != null);

    // Write fact + matched + mismatch report opinions to computers/c-0000000000000001/opinions.jsonl.
    var comp_root_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&comp_root_buf, "computers"));
    var comp_dir_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&comp_dir_buf, "computers/c-0000000000000001"));
    var op_buf: sys.PathBuf = undefined;
    const op_path = try tmp.sub(&op_buf, "computers/c-0000000000000001/opinions.jsonl");
    const sample_ops =
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":1,\"fact_index\":0,\"fact_line\":1,\"opinion\":{\"matched\":1}}\n" ++
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":1,\"target\":\"report\",\"report_index\":0,\"report_count\":1,\"report_n\":1,\"opinion\":\"matched\"}\n" ++
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":1,\"target\":\"report\",\"report_index\":1,\"report_count\":1,\"report_n\":2,\"opinion\":\"mismatch\"}\n";
    const fd = try sys.open(op_path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, sample_ops);

    const json_res = try runArgs(&.{ "--data", tmp.path(), "--json", "record", "opinions", "1" }, .{});
    defer json_res.deinit();
    try json_res.expectCode(0);
    try manifest.expectLinesHold("record", "opinions", json_res.out);
    try testing.expectEqualStrings(sample_ops, json_res.out);

    const txt_res = try runArgs(&.{ "--data", tmp.path(), "record", "opinions", "1" }, .{});
    defer txt_res.deinit();
    try txt_res.expectCode(0);
    try testing.expect(std.mem.indexOf(u8, txt_res.out, "opinion") != null);
    try testing.expect(std.mem.indexOf(u8, txt_res.out, "matched (still unverified)") != null);
    try testing.expect(std.mem.indexOf(u8, txt_res.out, "MISMATCH (disagrees with facts)") != null);
}

test "ravine engine stop refuses while a computer runs, stops when idle, and supports --force" {
    var tmp = try support.TmpDir.make("cmd-engine-stop");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};

    // Start a computer via client.
    {
        const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
        defer cl.close();
        const created = (try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .closed } } })).accepted.computer;
        try support.waitIdle(tmp.path());
        _ = (try cl.call(&.{ .computers = .{ .start = .{ .computer = created.computer } } })).accepted.op;
        try support.waitIdle(tmp.path());
    }

    // Without --force: refused with computer_running (exit 1).
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "engine", "stop", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "\"error\":\"computer_running\",\"exit\":1");
    }

    // With --force: stops immediately and prints JSON line.
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "engine", "stop", "--force", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(0);
        try expectHolds(ran.out, "\"stopping\":true");
    }
    stopped = true;
    try r.stop(gpa);

    // Idle engine stops cleanly without --force and prints plain text.
    var tmp2 = try support.TmpDir.make("cmd-engine-stop-idle");
    defer tmp2.remove();
    const r2 = try support.Running.start(gpa, .{ .data = tmp2.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped2 = false;
    errdefer if (!stopped2) r2.stop(gpa) catch {};
    {
        const ran = try runProgram(&.{ "--data", tmp2.path(), "engine", "stop" }, null);
        defer ran.deinit();
        try ran.expectCode(0);
        try expectHolds(ran.out, "Stopping Ravine's engine.");
    }
    stopped2 = true;
    try r2.stop(gpa);
}

test "writeChildStdin ignores BrokenPipe when the program exits before reading standard input" {
    var fds: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    sys.close(fds[0]);
    defer sys.close(fds[1]);
    try writeChildStdin(testing.io, .{ .handle = fds[1], .flags = .{ .nonblocking = false } }, "ignored\n");
}

// ---------------------------------------------------------------------------------------------
// Hosts beside this machine (`reaching-a-host`, `main-on-several-devices`, `multi-host-fleet`)
// ---------------------------------------------------------------------------------------------

/// A stand-in for ssh. It runs the command's words on this machine with the `ravine` this build
/// made, so `ravine engine relay --data <dir>` reaches the engine of that directory as it would
/// on the host, over the same standard streams. A host marked down is not reached: it ends with
/// 255 and carries nothing, as ssh does. `uname` says a Linux host, and any other command is not
/// found.
const FakeSsh = struct {
    dir: support.TmpDir,
    path_buf: sys.PathBuf = undefined,
    path: [:0]const u8 = undefined,

    fn make(self: *FakeSsh) !void {
        self.dir = try support.TmpDir.make("ssh");
        errdefer self.dir.remove();
        var body: [2 * sys.path_max + 128]u8 = undefined;
        const text = try std.fmt.bufPrint(&body, "[ -e '{s}/down-'\"$RAVINE_TARGET\" ] && exit 255\nif [ \"$1\" = uname ]; then echo 'Linux x86_64'; exit 0; fi\n[ \"$1\" = ravine ] || exit 127\nshift\nexec '{s}' \"$@\"", .{ self.dir.path(), ravine_bin.path });
        self.path = try io.remote.writeFakeSsh(self.dir.path(), "ssh", text, &self.path_buf);
    }

    /// Marks the host reached as `target` down, or up again.
    fn setDown(self: *const FakeSsh, target: []const u8, down: bool) !void {
        var name_buf: [96]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "down-{s}", .{target});
        var path_buf: sys.PathBuf = undefined;
        const path = try self.dir.sub(&path_buf, name);
        if (down) {
            sys.close(try sys.open(path, .write_create));
        } else try sys.unlink(path);
    }

    fn remove(self: *const FakeSsh) void {
        self.dir.remove();
    }
};

/// What the system answers when asked for a child of this process that ended: `CHILD` when it
/// has none left, running or waiting for its exit to be taken.
fn askForChild() std.c.E {
    var status: c_int = 0;
    return std.c.errno(std.c.waitpid(-1, &status, std.c.W.NOHANG));
}

test "a follower of another machine's engine gives up a connection that carries nothing any more, and keeps a quiet one" {
    var tmp = try support.TmpDir.make("quiet");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var fake: FakeSsh = .{ .dir = undefined };
    try fake.make();
    defer fake.remove();
    {
        const f = try client_mod.Follower.openAt(gpa, .{ .ssh = .{ .target = "me@devbox", .remote_data = tmp.path() } }, .{ .ssh_path = fake.path, .follow_quiet_ms = 1 });
        defer f.close();
        // Nothing happens there. It is asked again and again, and answers.
        const session = f.conn.session.?;
        for (0..100) |_| {
            try testing.expect(try f.poll(2) == .none);
            try testing.expectEqual(session, f.conn.session.?);
        }
        // An event is taken among the answers.
        const caller = try client_mod.Client.open(gpa, tmp.path(), .{ .role = .command });
        defer caller.close();
        const setup: api.MutationCall = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("api"), .network_mode = .limited, .copy_in = null } } };
        try testing.expect(try caller.call(&setup) == .accepted);
        var tries: u32 = 0;
        while (f.view().computers.len == 0 and tries < 2_000) : (tries += 1) _ = try f.poll(10);
        try testing.expectEqual(@as(usize, 1), f.view().computers.len);
        try testing.expectEqual(session, f.conn.session.?);
        // The session is still there and carries nothing, as one over a shared connection whose
        // machine died.
        try testing.expectEqual(@as(c_int, 0), std.c.kill(session, std.c.SIG.STOP));
        f.opts.io_timeout_ms = 200;
        const end = try io.socket.Deadline.afterMs(20_000);
        while (f.waitFd() != null and !end.expired()) try testing.expect(try f.poll(1_000) != .resynced);
        try testing.expect(f.waitFd() == null);
    }
    stopped = true;
    try r.stop(gpa);
}

/// Runs the command on this machine's data `data`, with `ssh` in place of ssh, and expects `code`.
fn ranWith(data: []const u8, ssh: [:0]const u8, args: []const []const u8, code: u8) !Ran {
    // The data directory comes last: `host` and `store` are read only as the first word.
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.appendSlice(gpa, args);
    try full.appendSlice(gpa, &.{ "--data", data });
    const ran = try runArgs(full.items, .{ .ssh = ssh });
    errdefer ran.deinit();
    try ran.expectCode(code);
    return ran;
}

/// The JSON lines `args... --json` prints, which must exit 0 and say nothing on standard error.
fn hostLines(arena: std.mem.Allocator, data: []const u8, ssh: [:0]const u8, args: []const []const u8) ![]ObjectMap {
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.appendSlice(gpa, args);
    try full.append(gpa, "--json");
    const ran = try ranWith(data, ssh, full.items, 0);
    defer ran.deinit();
    try testing.expectEqualStrings("", ran.err);
    return jsonLines(arena, try arena.dupe(u8, ran.out));
}

test "engine-relay-connects-over-ssh: a client carries real calls to a host's engine through ravine engine relay, and leaves no ssh behind" {
    var tmp = try support.TmpDir.make("relay");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var fake: FakeSsh = .{ .dir = undefined };
    try fake.make();
    defer fake.remove();
    const opts: client_mod.Options = .{ .role = .command, .ssh_path = fake.path, .io_timeout_ms = 10_000 };

    // A session, a mutating call and a read, each a frame of the protocol through the relay.
    {
        const c = try client_mod.Client.connectSsh(gpa, "me@devbox", tmp.path(), opts);
        defer c.close();
        const setup: api.MutationCall = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("api"), .network_mode = .limited, .copy_in = null } } };
        switch (try c.call(&setup)) {
            .accepted => |a| try testing.expect(a == .computer),
            .refused => return error.TestUnexpectedResult,
        }
        const listed = try c.readReply(&.{ .computers = .list });
        defer gpa.destroy(listed);
        try testing.expectEqual(@as(usize, 1), listed.computers_list.rows.len);
        try testing.expectEqualStrings("api", listed.computers_list.rows.constSlice()[0].name.slice());
        // A call the engine refuses is refused through the relay by the engine's own name.
        const start: api.MutationCall = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(99) } } };
        switch (try c.call(&start)) {
            .refused => |code| try testing.expectEqual(api.ErrorCode.unknown_computer, code),
            .accepted => return error.TestUnexpectedResult,
        }
    }
    try support.waitIdle(tmp.path());
    // It was this engine: a client on its own socket reads the computer, in the same history.
    const local = try client_mod.ReadClient.open(gpa, tmp.path(), .{ .role = .command });
    defer local.close();
    {
        const listed = try local.readReply(&.{ .computers = .list });
        defer gpa.destroy(listed);
        try testing.expectEqualStrings("api", listed.computers_list.rows.constSlice()[0].name.slice());
    }
    {
        const reader = try client_mod.ReadClient.connectSsh(gpa, "me@devbox", tmp.path(), opts);
        defer reader.close();
        try testing.expectEqual(local.history(), reader.history());
        // A follower through the relay holds the engine's state, and follows it.
        const f = try client_mod.Follower.openAt(gpa, .{ .ssh = .{ .target = "me@devbox", .remote_data = tmp.path() } }, opts);
        defer f.close();
        try testing.expectEqual(@as(usize, 1), f.view().computers.len);
        const start: api.MutationCall = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } };
        const caller = try client_mod.Client.open(gpa, tmp.path(), .{ .role = .command });
        defer caller.close();
        switch (try caller.call(&start)) {
            .accepted => {},
            .refused => return error.TestUnexpectedResult,
        }
        var events: usize = 0;
        var tries: u32 = 0;
        while (events == 0 and tries < 200) : (tries += 1) {
            switch (try f.poll(50)) {
                .events => |n| events += n,
                .none, .resynced => {},
            }
        }
        try testing.expect(events > 0);
    }

    // The C interface, as the app links it: the same answers through the relay as on the socket.
    {
        ravine.useAllocator(gpa);
        ravine.useSsh(fake.path);
        try testing.expectEqual(@as(i32, 0), ravine.ravine_client_init().code);
        defer {
            _ = ravine.ravine_client_deinit();
            ravine.useSsh(null);
            ravine.useAllocator(null);
        }
        var over_ssh: ravine.RavineClient = 0;
        try testing.expectEqual(@as(i32, 0), ravine.ravine_client_open_ssh(cStr("me@devbox"), cStr(tmp.path()), &over_ssh).code);
        defer _ = ravine.ravine_client_close(over_ssh);
        var here: ravine.RavineClient = 0;
        try testing.expectEqual(@as(i32, 0), ravine.ravine_client_open(cStr(tmp.path()), &here).code);
        defer _ = ravine.ravine_client_close(here);
        try support.waitIdle(tmp.path());
        var a: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        var b: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try testing.expectEqual(@as(i32, 0), ravine.ravine_computers_list(over_ssh, &a).code);
        defer _ = ravine.ravine_buf_free(&a);
        try testing.expectEqual(@as(i32, 0), ravine.ravine_computers_list(here, &b).code);
        defer _ = ravine.ravine_buf_free(&b);
        try testing.expectEqualStrings(b.ptr.?[0..b.len], a.ptr.?[0..a.len]);
        try expectHolds(a.ptr.?[0..a.len], "\"name\":\"api\"");
        // A mutating call and the follower of the handle go through the relay too.
        var accepted: ravine.RavineAccepted = undefined;
        try testing.expectEqual(@as(i32, 0), ravine.ravine_computers_stop(over_ssh, 1, &accepted).code);
        var follow: ravine.RavineFollow = undefined;
        try testing.expectEqual(@as(i32, 0), ravine.ravine_engine_follow(over_ssh, 0, &follow).code);
        try testing.expectEqual(ravine.follow_resync, follow.kind);
        _ = ravine.ravine_buf_free(&follow.events_json);
        // A host that does not answer is the engine not reached, by the engine's own name.
        try fake.setDown("me@devbox", true);
        var none: ravine.RavineClient = 0;
        const st = ravine.ravine_client_open_ssh(cStr("me@devbox"), cStr(tmp.path()), &none);
        try testing.expectEqual(@as(i32, @intCast(@backingInt(api.ErrorCode.engine_unreachable))), st.code);
        var message = st.message;
        _ = ravine.ravine_buf_free(&message);
        try testing.expectEqual(@as(ravine.RavineClient, 0), none);
        try fake.setDown("me@devbox", false);
    }
    try support.waitIdle(tmp.path());
    stopped = true;
    try r.stop(gpa);
    // Every session's exit was taken when its connection closed.
    try testing.expectEqual(std.c.E.CHILD, askForChild());
}

/// Two engines, each with its own data: this machine's, and a host's, reached through `ssh`.
const Fleet = struct {
    local: support.TmpDir,
    remote: support.TmpDir,
    local_mock: drivers.MockDriver = .{},
    remote_mock: drivers.MockDriver = .{},
    local_engine: *support.Running = undefined,
    remote_engine: *support.Running = undefined,
    fake: FakeSsh = .{ .dir = undefined },

    /// Starts both engines, and registers the host's as `devbox`.
    fn start(self: *Fleet) !void {
        self.local = try support.TmpDir.make("fleet-a");
        errdefer self.local.remove();
        self.remote = try support.TmpDir.make("fleet-b");
        errdefer self.remote.remove();
        self.local_engine = try support.Running.start(gpa, .{ .data = self.local.path(), .driver = self.local_mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
        errdefer self.local_engine.stop(gpa) catch {};
        self.remote_engine = try support.Running.start(gpa, .{ .data = self.remote.path(), .driver = self.remote_mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
        errdefer self.remote_engine.stop(gpa) catch {};
        try self.fake.make();
        errdefer self.fake.remove();
        const added = try ranWith(self.local.path(), self.fake.path, &.{ "host", "add", "devbox", "devbox", "--remote-data", self.remote.path() }, 0);
        added.deinit();
    }

    fn stop(self: *Fleet) !void {
        try self.local_engine.stop(gpa);
        try self.remote_engine.stop(gpa);
        self.fake.remove();
        self.local.remove();
        self.remote.remove();
    }

    /// Runs the command on this machine, which must exit with `code`.
    fn ran(self: *const Fleet, args: []const []const u8, code: u8) !Ran {
        return ranWith(self.local.path(), self.fake.path, args, code);
    }

    fn lines(self: *const Fleet, arena: std.mem.Allocator, args: []const []const u8) ![]ObjectMap {
        return hostLines(arena, self.local.path(), self.fake.path, args);
    }
};

test "fleet-reports-unreachable-host-without-failing-local-host: computers list names a host that does not answer and still lists the others, and lists it once it is back" {
    var fleet: Fleet = .{ .local = undefined, .remote = undefined };
    try fleet.start();
    var stopped = false;
    errdefer if (!stopped) fleet.stop() catch {};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A computer on this machine, one on the host, and a second host that does not answer.
    (try fleet.ran(&.{ "computers", "setup", "main", "limited" }, 0)).deinit();
    (try fleet.ran(&.{ "computers", "setup", "api.devbox", "open" }, 0)).deinit();
    try support.waitIdle(fleet.local.path());
    try support.waitIdle(fleet.remote.path());
    (try fleet.ran(&.{ "host", "add", "mini", "mini", "--remote-data", fleet.remote.path() }, 0)).deinit();
    try fleet.fake.setDown("mini", true);

    // As text: the reachable computers, each with its host, and the host that is not, by name.
    {
        const ran = try fleet.ran(&.{ "computers", "list" }, 0);
        defer ran.deinit();
        try expectHolds(ran.out, "host    id  name  state    network_mode  ssh_alias");
        try expectHolds(ran.out, "\nlocal   1   main  stopped  limited  ");
        try expectHolds(ran.out, "\ndevbox  1   api   stopped  open  ");
        try expectLacks(ran.out, "mini");
        try testing.expectEqualStrings("ravine: host mini did not answer, and its computers are not listed: The host does not answer over ssh, or no engine runs there. ravine host status says which hosts answer.\n", ran.err);
    }
    // As JSON lines: the same rows, and the host that did not answer as one line on standard error.
    {
        const ran = try fleet.ran(&.{ "computers", "list", "--json" }, 0);
        defer ran.deinit();
        const rows = try jsonLines(arena, try arena.dupe(u8, ran.out));
        try testing.expectEqual(@as(usize, 2), rows.len);
        try testing.expectEqualStrings("local", str(rows[0], "host"));
        try testing.expectEqualStrings("main", str(rows[0], "name"));
        try testing.expectEqualStrings("devbox", str(rows[1], "host"));
        try testing.expectEqualStrings("api", str(rows[1], "name"));
        const said = try jsonLines(arena, try arena.dupe(u8, ran.err));
        try testing.expectEqual(@as(usize, 1), said.len);
        try testing.expectEqualStrings("host_unreachable", str(said[0], "warning"));
        try testing.expectEqualStrings("mini", str(said[0], "host"));
    }
    // This machine's computers stay usable while the host is away.
    (try fleet.ran(&.{ "computers", "start", "main" }, 0)).deinit();
    try support.waitIdle(fleet.local.path());
    // Asked alone, a host that does not answer is the failure, by its own name: no empty list.
    {
        const ran = try fleet.ran(&.{ "computers", "list", "--host", "mini", "--json" }, 3);
        defer ran.deinit();
        try testing.expectEqualStrings("", ran.out);
        try expectHolds(ran.err, "\"error\":\"host_unreachable\",\"exit\":3");
        const acted = try fleet.ran(&.{ "computers", "start", "api.mini" }, 3);
        defer acted.deinit();
        try expectHolds(acted.err, "ravine: The host does not answer over ssh");
    }
    // Every host that does not answer, and no computer anywhere: no row is not "no computer".
    {
        var only: Fleet = .{ .local = undefined, .remote = undefined };
        try only.start();
        var only_stopped = false;
        errdefer if (!only_stopped) only.stop() catch {};
        try only.fake.setDown("devbox", true);
        const ran = try only.ran(&.{ "computers", "list" }, 0);
        defer ran.deinit();
        try testing.expectEqualStrings("No computer is listed: a host did not answer.\n", ran.out);
        try expectHolds(ran.err, "ravine: host devbox did not answer");
        try only.fake.setDown("devbox", false);
        const back = try only.ran(&.{ "computers", "list" }, 0);
        defer back.deinit();
        try testing.expectEqualStrings("No computer is set up.\n", back.out);
        try testing.expectEqualStrings("", back.err);
        only_stopped = true;
        try only.stop();
    }

    // The host is back: its computers are listed beside the others, with nothing said, and act.
    try fleet.fake.setDown("mini", false);
    {
        const rows = try fleet.lines(arena, &.{ "computers", "list" });
        try testing.expectEqual(@as(usize, 3), rows.len);
        try testing.expectEqualStrings("mini", str(rows[2], "host"));
        try testing.expectEqualStrings("api", str(rows[2], "name"));
        (try fleet.ran(&.{ "computers", "start", "api.mini" }, 0)).deinit();
        try support.waitIdle(fleet.remote.path());
        try testing.expectEqualStrings("running", str((try fleet.lines(arena, &.{ "computers", "get", "api.mini" }))[0], "state"));
    }
    // One host asked for by name: only its computers, and `local` is this machine.
    {
        const of_host = try fleet.lines(arena, &.{ "computers", "list", "--host", "devbox" });
        try testing.expectEqual(@as(usize, 1), of_host.len);
        try testing.expectEqualStrings("devbox", str(of_host[0], "host"));
        const of_local = try fleet.lines(arena, &.{ "computers", "list", "--host", "local" });
        try testing.expectEqual(@as(usize, 1), of_local.len);
        try testing.expectEqualStrings("local", str(of_local[0], "host"));
        try testing.expectEqualStrings("main", str(of_local[0], "name"));
    }
    try support.waitIdle(fleet.local.path());
    try support.waitIdle(fleet.remote.path());
    stopped = true;
    try fleet.stop();
    try testing.expectEqual(std.c.E.CHILD, askForChild());
}

test "fleet-multiplexes-local-and-remote-hosts-by-name-dot-host: a bare name is this machine's, name.host the host's, and every action goes to that host's engine" {
    var fleet: Fleet = .{ .local = undefined, .remote = undefined };
    try fleet.start();
    var stopped = false;
    errdefer if (!stopped) fleet.stop() catch {};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const here = fleet.local.path();
    const there = fleet.remote.path();
    var b1: [24]u8 = undefined;

    // Made on the host, by its name: this machine's engine never hears of it.
    const made = (try fleet.lines(arena, &.{ "computers", "setup", "api.devbox", "open" }))[0];
    try testing.expectEqualStrings("computer", str(made, "kind"));
    try support.waitIdle(there);
    try testing.expectEqual(@as(usize, 0), (try fleet.lines(arena, &.{ "computers", "list", "--host", "local" })).len);
    {
        // Read on the host itself, with no host named: its own computer, a local one there.
        const on_host = try runIn(there, &.{ "computers", "list", "--json" }, .{});
        defer on_host.deinit();
        try on_host.expectCode(0);
        const rows = try jsonLines(arena, try arena.dupe(u8, on_host.out));
        try testing.expectEqual(@as(usize, 1), rows.len);
        try testing.expectEqualStrings("api", str(rows[0], "name"));
        try testing.expectEqualStrings("local", str(rows[0], "host"));
    }
    // A bare name never reaches a host: there is no `api` here yet.
    {
        const ran = try fleet.ran(&.{ "computers", "start", "api", "--json" }, 1);
        defer ran.deinit();
        try expectHolds(ran.err, "\"error\":\"unknown_computer\",\"exit\":1");
    }
    // The same name on this machine: two computers, two names, neither taking the other's place.
    (try fleet.ran(&.{ "computers", "setup", "api", "limited" }, 0)).deinit();
    try support.waitIdle(here);
    try testing.expectEqualStrings("limited", str((try fleet.lines(arena, &.{ "computers", "get", "api" }))[0], "network_mode"));
    try testing.expectEqualStrings("open", str((try fleet.lines(arena, &.{ "computers", "get", "api.devbox" }))[0], "network_mode"));

    // Start, stop, checkpoint and fork, each on the host's engine alone.
    for ([_][2][]const u8{ .{ "start", "running" }, .{ "stop", "stopped" } }) |step| {
        try testing.expectEqualStrings("op", str((try fleet.lines(arena, &.{ "computers", step[0], "api.devbox" }))[0], "kind"));
        try support.waitIdle(there);
        try testing.expectEqualStrings(step[1], str((try fleet.lines(arena, &.{ "computers", "get", "api.devbox" }))[0], "state"));
        try testing.expectEqualStrings("stopped", str((try fleet.lines(arena, &.{ "computers", "get", "api" }))[0], "state"));
    }
    const taken = (try fleet.lines(arena, &.{ "checkpoints", "create", "api.devbox", "--label", "before" }))[0];
    const checkpoint = num(&b1, int(dataOf(taken), "checkpoint"));
    try support.waitIdle(there);
    try testing.expectEqual(@as(usize, 1), (try fleet.lines(arena, &.{ "checkpoints", "list", "api.devbox" })).len);
    try testing.expectEqual(@as(usize, 0), (try fleet.lines(arena, &.{ "checkpoints", "list", "api" })).len);
    const forked = (try fleet.lines(arena, &.{ "checkpoints", "fork", "api.devbox", checkpoint, "api-two" }))[0];
    try testing.expectEqualStrings("computer", str(forked, "kind"));
    try support.waitIdle(there);
    {
        const rows = try fleet.lines(arena, &.{ "computers", "list" });
        try testing.expectEqual(@as(usize, 3), rows.len);
        try testing.expectEqualStrings("local", str(rows[0], "host"));
        try testing.expectEqualStrings("api", str(rows[0], "name"));
        try testing.expectEqualStrings("devbox", str(rows[1], "host"));
        try testing.expectEqualStrings("api", str(rows[1], "name"));
        try testing.expectEqualStrings("devbox", str(rows[2], "host"));
        try testing.expectEqualStrings("api-two", str(rows[2], "name"));
    }
    // An id of the host, a rule and a secret there: `--host`, or the id written with its host.
    try testing.expectEqualStrings("api", str((try fleet.lines(arena, &.{ "computers", "get", "1.devbox" }))[0], "name"));
    try testing.expectEqualStrings("api", str((try fleet.lines(arena, &.{ "computers", "get", "1", "--host", "devbox" }))[0], "name"));
    _ = try fleet.lines(arena, &.{ "network", "allow_host", "api-two.devbox", "pypi.org" });
    try support.waitIdle(there);
    {
        var fds: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        try sys.writeAll(fds[1], "ghp_fleet_secret_value\n");
        sys.close(fds[1]);
        defer sys.close(fds[0]);
        var fd_buf: [24]u8 = undefined;
        const added = try fleet.ran(&.{ "--host", "devbox", "secrets", "add", "github", "--host", "api.github.com", "--value-fd", num(&fd_buf, fds[0]), "--json" }, 0);
        defer added.deinit();
        try expectLacks(added.out, "ghp_fleet_secret_value");
    }
    try testing.expectEqual(@as(usize, 1), (try fleet.lines(arena, &.{ "secrets", "list", "--host", "devbox" })).len);
    // Each host keeps its own secrets: none was stored on this machine.
    try testing.expectEqual(@as(usize, 0), (try fleet.lines(arena, &.{ "secrets", "list" })).len);

    // What the command line cannot mean is refused, each by its name, and nothing is carried out.
    const refused = [_]struct { args: []const []const u8, code: u8, name: []const u8 }{
        .{ .args = &.{ "computers", "list", "--host", "nowhere" }, .code = 1, .name = "unknown_host" },
        .{ .args = &.{ "computers", "start", "api.nowhere" }, .code = 1, .name = "unknown_host" },
        .{ .args = &.{ "computers", "start", "ghost.devbox" }, .code = 1, .name = "unknown_computer" },
        // A path is one of the machine the engine runs on.
        .{ .args = &.{ "computers", "import", "api.devbox", "/tmp" }, .code = 1, .name = "path_on_another_host" },
        .{ .args = &.{ "computers", "setup", "new.devbox", "open", "--import", "/tmp" }, .code = 1, .name = "path_on_another_host" },
        .{ .args = &.{ "computers", "start", "api.devbox", "--host", "local" }, .code = 2, .name = "usage" },
    };
    for (refused) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, case.args);
        try full.append(gpa, "--json");
        const ran = try fleet.ran(full.items, case.code);
        defer ran.deinit();
        try testing.expectEqualStrings("", ran.out);
        var want: [96]u8 = undefined;
        try expectHolds(ran.err, try std.fmt.bufPrint(&want, "\"error\":\"{s}\",\"exit\":{d}", .{ case.name, case.code }));
    }
    try testing.expectEqual(@as(usize, 2), (try fleet.lines(arena, &.{ "computers", "list", "--host", "devbox" })).len);
    // The host's engine refuses by its own names: it holds no two computers of one name, and
    // that name is free on this machine.
    {
        const ran = try fleet.ran(&.{ "computers", "setup", "api-two.devbox", "open", "--json" }, 1);
        defer ran.deinit();
        try expectHolds(ran.err, "\"error\":\"invalid_input\",\"exit\":1");
        (try fleet.ran(&.{ "computers", "setup", "api-two", "open" }, 0)).deinit();
        try support.waitIdle(here);
    }

    // `ravine host status` says the host answers, with what it is and the protocol its engine
    // speaks, and keeps what it said.
    {
        const ran = try fleet.ran(&.{ "host", "status" }, 0);
        defer ran.deinit();
        var want: [128]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "devbox: ssh answers (linux x86_64). Its engine answers: protocol {d}, 2 computers.\n", .{api.version}), ran.out);
        const listed = try fleet.ran(&.{ "host", "list" }, 0);
        defer listed.deinit();
        try expectHolds(listed.out, "  linux  x86_64  20");
        try expectLacks(listed.out, "never");
    }
    // A host that stops answering is said so, by name, with the exit of an engine not reached.
    {
        try fleet.fake.setDown("devbox", true);
        const ran = try fleet.ran(&.{ "host", "status", "devbox" }, 3);
        defer ran.deinit();
        try testing.expectEqualStrings("devbox: unreachable. ssh devbox did not answer, or refused your key.\n", ran.out);
        try fleet.fake.setDown("devbox", false);
    }
    try support.waitIdle(here);
    try support.waitIdle(there);
    stopped = true;
    try fleet.stop();
    try testing.expectEqual(std.c.E.CHILD, askForChild());
}

test "a port opened on a registered server is said to be there, by its name, and never at an address of this Mac" {
    var fleet: Fleet = .{ .local = undefined, .remote = undefined };
    try fleet.start();
    var stopped = false;
    errdefer if (!stopped) fleet.stop() catch {};
    for ([_][]const []const u8{ &.{ "computers", "setup", "api.devbox", "open" }, &.{ "computers", "start", "api.devbox" } }) |args| {
        (try fleet.ran(args, 0)).deinit();
        try support.waitIdle(fleet.remote.path());
    }
    // Each names the server, where the port is, and gives no address that names this Mac.
    for ([_][]const []const u8{
        &.{ "ports", "open", "api.devbox", "3000" },
        &.{ "ports", "open", "api.devbox", "0", "preview" },
        &.{ "ports", "grant", "api.devbox", "5000-5010" },
        &.{ "ports", "list", "--server", "devbox" },
        &.{ "ports", "list", "api.devbox" },
    }) |args| {
        const ran = try fleet.ran(args, 0);
        defer ran.deinit();
        try expectHolds(ran.out, "the server devbox");
        try expectLacks(ran.out, "localhost");
        try expectLacks(ran.out, "your Mac");
        try support.waitIdle(fleet.remote.path());
    }
    // The same port of this machine keeps its address.
    for ([_][]const []const u8{ &.{ "computers", "setup", "here", "open" }, &.{ "computers", "start", "here" }, &.{ "ports", "open", "here", "3000" } }) |args| {
        (try fleet.ran(args, 0)).deinit();
        try support.waitIdle(fleet.local.path());
    }
    const listed = try fleet.ran(&.{ "ports", "list", "--server", "local" }, 0);
    defer listed.deinit();
    try expectHolds(listed.out, "at http://3000.c1.localhost:");
    stopped = true;
    try fleet.stop();
}

/// Holds each command `said` gives, `ravine <group> <action>` and its words up to the end of
/// them, to naming the server `devbox`; returns how many it gives.
fn commandsForServer(said: []const u8) !usize {
    var given: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, said, at, "ravine ")) |start| {
        at = start + "ravine ".len;
        var words = std.mem.tokenizeAny(u8, said[at..], " \n`.,:;");
        const group = words.next() orelse continue;
        const name = words.next() orelse continue;
        const known = for (std.enums.values(table.Action)) |a| {
            if (std.mem.eql(u8, group, @tagName(table.groupOf(a))) and command.parse.sameName(name, table.nameOf(a))) break true;
        } else false;
        if (!known) continue;
        given += 1;
        var end = said.len;
        for ([_][]const u8{ "\n", "`", ". ", ", ", ": ", "; " }) |stop| end = @min(end, std.mem.indexOfPos(u8, said, at, stop) orelse said.len);
        if (std.mem.indexOf(u8, said[start..end], " --server devbox") != null) continue;
        std.debug.print("names no server: {s}\n", .{said[start..end]});
        return error.TestUnexpectedResult;
    }
    return given;
}

test "every command given for a computer of a registered server names that server" {
    // What a refused call says, for every action and every code.
    var refusals: usize = 0;
    for (std.enums.values(table.Action)) |action| for (std.enums.values(api.ErrorCode)) |code| {
        for ([_]?[]const u8{ "devbox", null }) |server| {
            var buf: [2048]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try command.failure.writeRefusal(&w, code, action, .{ .server = server });
            try expectLacks(w.buffered(), "{");
            if (server == null) try expectLacks(w.buffered(), "--server") else refusals += try commandsForServer(w.buffered());
        }
    };
    try testing.expect(refusals > 0);
    // What an accepted call says.
    var accepted_commands: usize = 0;
    inline for (@typeInfo(api.Accepted).@"union".field_names, 0..) |_, i| {
        const accepted = try gpa.create(api.Accepted);
        defer gpa.destroy(accepted);
        hostileSample(api.Accepted, accepted, i);
        var said: std.Io.Writer.Allocating = .init(gpa);
        defer said.deinit();
        try command.text.writeAccepted(&said.writer, accepted, .{ .server = "devbox" });
        accepted_commands += try commandsForServer(said.written());
    }
    try testing.expect(accepted_commands > 0);
    // What a receipt that lists a part of its facts says, however it was asked for.
    const receipt = try gpa.create(api.Receipt);
    defer gpa.destroy(receipt);
    hostileSample(api.Receipt, receipt, 0);
    receipt.omitted_facts = 7;
    for ([_]api.ReceiptGet{
        .{ .by_id = @fromBackingInt(7) },
        .{ .between = .{ .computer = @fromBackingInt(1), .from = @fromBackingInt(1), .to = @fromBackingInt(2) } },
    }) |target| {
        var said: std.Io.Writer.Allocating = .init(gpa);
        defer said.deinit();
        try command.text.writeReceipt(&said.writer, receipt, &target, 80, .{ .server = "devbox" });
        try testing.expectEqual(@as(usize, 1), try commandsForServer(said.written()));
    }

    // On two engines, each with a limited computer 1: the commands an attach on the server gives
    // change the server's computer, and leave this machine's as it is.
    var fleet: Fleet = .{ .local = undefined, .remote = undefined };
    try fleet.start();
    var stopped = false;
    errdefer if (!stopped) fleet.stop() catch {};
    for ([_][]const u8{ "here", "api.devbox" }) |name| {
        (try fleet.ran(&.{ "computers", "setup", name, "limited" }, 0)).deinit();
        try support.waitIdle(fleet.local.path());
        try support.waitIdle(fleet.remote.path());
    }
    (try fleet.ran(&.{ "computers", "start", "api.devbox" }, 0)).deinit();
    try support.waitIdle(fleet.remote.path());
    const added = try runProgram(&.{ "--data", fleet.remote.path(), "secrets", "add", "tok", "--host", "api.example.com", "--value-stdin" }, "cafe-4711-value");
    defer added.deinit();
    try added.expectCode(0);
    try support.waitIdle(fleet.remote.path());
    const attached = try fleet.ran(&.{ "secrets", "attach", "1", "api.devbox", "TOK" }, 0);
    defer attached.deinit();
    try support.waitIdle(fleet.remote.path());
    try testing.expectEqual(@as(usize, 2), try commandsForServer(attached.err));
    var parts = std.mem.splitScalar(u8, attached.err, '`');
    _ = parts.next();
    while (parts.next()) |said| : (_ = parts.next()) {
        var words: std.ArrayList([]const u8) = .empty;
        defer words.deinit(gpa);
        var it = std.mem.tokenizeScalar(u8, said, ' ');
        try testing.expectEqualStrings("ravine", it.next().?);
        while (it.next()) |word| try words.append(gpa, word);
        (try fleet.ran(words.items, 0)).deinit();
        try support.waitIdle(fleet.remote.path());
    }
    for ([_]struct { []const u8, bool }{ .{ "api.devbox", true }, .{ "here", false } }) |case| {
        const hosts = try fleet.ran(&.{ "network", "list-hosts", case[0] }, 0);
        defer hosts.deinit();
        if (case[1]) try expectHolds(hosts.out, "api.example.com") else try expectLacks(hosts.out, "api.example.com");
    }

    // What an import says to run next.
    var file_buf: sys.PathBuf = undefined;
    try sys.writeFileAtomic(fleet.local.path(), "acme.json", acme_manifest);
    const imported = try fleet.ran(&.{ "extensions", "import", try fleet.local.sub(&file_buf, "acme.json"), "--server", "devbox" }, 0);
    defer imported.deinit();
    try testing.expectEqual(@as(usize, 2), try commandsForServer(imported.out));
    stopped = true;
    try fleet.stop();
}

test "a list of hosts that does not read fails a command that needs it before anything is printed, and one that names this machine is carried out" {
    var tmp = try support.TmpDir.make("hosts-bad");
    defer tmp.remove();
    // The list is this machine's own file, beside the engine's: the engine starts with it there.
    try sys.writeFileAtomic(tmp.path(), io.hosts.file_name, "not a list of hosts");
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    {
        const made = try runIn(tmp.path(), &.{ "computers", "setup", "main", "open" }, .{});
        defer made.deinit();
        try made.expectCode(0);
    }
    try support.waitIdle(tmp.path());
    for ([_][]const []const u8{
        &.{ "computers", "list", "--json" },
        &.{ "computers", "start", "main.devbox", "--json" },
        &.{ "secrets", "list", "--host", "devbox", "--json" },
    }) |args| {
        const ran = try runIn(tmp.path(), args, .{});
        defer ran.deinit();
        try ran.expectCode(2);
        try testing.expectEqualStrings("", ran.out);
        try expectHolds(ran.err, "\"error\":\"hosts_unreadable\",\"exit\":2");
    }
    // Named outright, this machine needs no list of hosts.
    for ([_][]const []const u8{
        &.{ "computers", "list", "--host", "local", "--json" },
        &.{ "computers", "get", "main", "--json" },
    }) |args| {
        const ran = try runIn(tmp.path(), args, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try expectHolds(ran.out, "\"name\":\"main\"");
        try testing.expectEqualStrings("", ran.err);
    }
    // The file is left as it was.
    var file_buf: sys.PathBuf = undefined;
    const kept = try sys.readFileAlloc(gpa, try tmp.sub(&file_buf, io.hosts.file_name), 4096);
    defer gpa.free(kept);
    try testing.expectEqualStrings("not a list of hosts", kept);
    stopped = true;
    try r.stop(gpa);
}

const recipe_system = "system = \"ubuntu-26.04\"\n";
const recipe_source = "# Development tools\n" ++ recipe_system ++
    "\n[packages]\ngit = \"latest\"\nclaude-code = \"latest\"\ncodex = \"github:openai/codex\"\n" ++
    "\n[rules]\nallow = [\"github.com\"]\n" ++
    "\n[secrets]\nrequire = [\"GITHUB_TOKEN\"]\n";

const test_nixpkgs_rev = "0123456789abcdef0123456789abcdef01234567";
const test_nixpkgs_nar = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
const test_sha_arm64: [64]u8 = @splat('b');
const test_sha_x86_64: [64]u8 = @splat('a');

/// Synthesizes a valid v2 `recipes.nix.OwnedResolved` for any parsed recipe `source`.
fn makeTestResolved(source: []const u8) !recipes.nix.OwnedResolved {
    const parsed = try gpa.create(recipes.toml.Recipe);
    defer gpa.destroy(parsed);
    var diag: recipes.toml.Diagnostic = .{};
    try recipes.toml.parseInto(parsed, source, &diag);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();

    const commit = recipes.nix.NixpkgsCommit.init(test_nixpkgs_rev, test_nixpkgs_nar).?;
    const commits = try a.dupe(recipes.nix.NixpkgsCommit, &.{commit});
    const pkgs = try a.alloc(recipes.nix.ResolvedPackage, parsed.packages().len);
    for (parsed.packages(), pkgs) |*rp, *dst| {
        const ver = if (rp.asks.len == 0) "direct" else if (rp.isLatest())
            (if (std.mem.eql(u8, rp.name, "claude-code")) "2.1.337" else if (std.mem.eql(u8, rp.name, "codex")) "0.177.4" else "2.49.0")
        else
            rp.asks;
        dst.name = try a.dupe(u8, rp.name);
        dst.version = try a.dupe(u8, ver);
        switch (rp.origin) {
            .nixpkgs => {
                if (std.mem.eql(u8, rp.name, "claude-code")) {
                    const dl_arm = try a.dupe([]const u8, &.{"https://downloads.claude.ai/claude-code-releases/2.1.337/linux-arm64/claude.zst"});
                    const dl_x86 = try a.dupe([]const u8, &.{"https://downloads.claude.ai/claude-code-releases/2.1.337/linux-x64/claude.zst"});
                    dst.kind = .{ .nixpkgs = .{
                        .nixpkgs_index = 0,
                        .unfree = true,
                        .arm64 = .{ .prebuilt = false, .downloads = dl_arm },
                        .x86_64 = .{ .prebuilt = false, .downloads = dl_x86 },
                    } };
                } else {
                    dst.kind = .{ .nixpkgs = .{
                        .nixpkgs_index = 0,
                        .unfree = false,
                        .arm64 = .{ .prebuilt = true },
                        .x86_64 = .{ .prebuilt = true },
                    } };
                }
            },
            .github => |g| {
                const u_arm = try std.fmt.allocPrint(a, "https://github.com/{s}/releases/download/v{s}/{s}-aarch64-linux.tar.gz", .{ g.repo, ver, rp.name });
                const u_x86 = try std.fmt.allocPrint(a, "https://github.com/{s}/releases/download/v{s}/{s}-x86_64-linux.tar.gz", .{ g.repo, ver, rp.name });
                const hs = try a.dupe([]const u8, &.{ "github.com", "release-assets.githubusercontent.com" });
                dst.kind = .{ .direct = .{
                    .arm64 = .{ .url = u_arm, .sha256 = test_sha_arm64, .hosts = hs },
                    .x86_64 = .{ .url = u_x86, .sha256 = test_sha_x86_64, .hosts = hs },
                } };
            },
            .url => {
                dst.kind = .{ .direct = .{
                    .arm64 = if (rp.directUrl(.arm64)) |u| blk: {
                        const parsed_url = recipes.catalog.parseHttpsUrl(u).?;
                        const hs = try a.dupe([]const u8, &.{try a.dupe(u8, parsed_url.host)});
                        break :blk .{ .url = try a.dupe(u8, u), .sha256 = test_sha_arm64, .hosts = hs };
                    } else null,
                    .x86_64 = if (rp.directUrl(.x86_64)) |u| blk: {
                        const parsed_url = recipes.catalog.parseHttpsUrl(u).?;
                        const hs = try a.dupe([]const u8, &.{try a.dupe(u8, parsed_url.host)});
                        break :blk .{ .url = try a.dupe(u8, u), .sha256 = test_sha_x86_64, .hosts = hs };
                    } else null,
                } };
            },
        }
    }
    return .{
        .arena = arena_state,
        .value = .{ .nix_version = recipes.nix.default_nix_version, .nixpkgs = commits, .packages = pkgs },
    };
}

fn makeTestLockText(source: []const u8) ![]u8 {
    const parsed = try gpa.create(recipes.toml.Recipe);
    defer gpa.destroy(parsed);
    var diag: recipes.toml.Diagnostic = .{};
    try recipes.toml.parseInto(parsed, source, &diag);
    var resolved = try makeTestResolved(source);
    defer resolved.deinit();
    var lock = try recipes.nix.lockAlloc(gpa, parsed, &resolved.value);
    defer lock.deinit(gpa);
    return gpa.dupe(u8, lock.text);
}

test "ravine recipe add, list, show, plan, update check and remove work without an engine" {
    var tmp = try support.TmpDir.make("cmd-recipe");
    defer tmp.remove();
    try sys.writeFileAtomic(tmp.path(), "tools.toml", recipe_source);
    const lock_src = try makeTestLockText(recipe_source);
    defer gpa.free(lock_src);
    try sys.writeFileAtomic(tmp.path(), "tools.lock.json", lock_src);
    var file_buf: sys.PathBuf = undefined;
    const file = try tmp.sub(&file_buf, "tools.toml");
    var lock_buf: sys.PathBuf = undefined;
    const lock_file = try tmp.sub(&lock_buf, "tools.lock.json");

    try knowTestCommits(tmp.path());

    // Without a terminal and without --yes, add refuses fail-closed and writes nothing.
    const unapproved = try runProgram(&.{ "recipe", "add", "tools", file, "--lock", lock_file, "--data", tmp.path() }, null);
    defer unapproved.deinit();
    try unapproved.expectCode(1);
    try expectHolds(unapproved.err, "not approved");
    try expectHolds(unapproved.out, "Read before you say yes");

    const add = try runProgram(&.{ "recipe", "add", "tools", file, "--lock", lock_file, "--yes", "--data", tmp.path() }, null);
    defer add.deinit();
    try add.expectCode(0);
    for ([_][]const u8{ "Registered tools", "git", "claude-code", "UNFREE", "codex", "github.com", "GITHUB_TOKEN", "Content hash" }) |line| {
        try expectHolds(add.out, line);
    }
    const source = try readFile(tmp.path(), "recipes/definitions/tools/recipe.toml");
    defer gpa.free(source);
    try expectLacks(source, "Development tools");
    const lock = try readFile(tmp.path(), "recipes/definitions/tools/lock.json");
    defer gpa.free(lock);
    try expectHolds(lock, "\"lock_version\": 2");

    // Updating a package not in the recipe fails closed before touching any VM.
    const bad_pkg = try runIn(tmp.path(), &.{ "recipe", "update", "tools", "missing-pkg", "--yes" }, .{});
    defer bad_pkg.deinit();
    try bad_pkg.expectCode(1);
    try expectHolds(bad_pkg.err, "has no package missing-pkg");

    const list = try runIn(tmp.path(), &.{ "recipe", "list" }, .{});
    defer list.deinit();
    try list.expectCode(0);
    try expectHolds(list.out, "tools  ubuntu-26.04  3  0123456789ab  ");
    try expectHolds(list.out, "  no\n");

    const show = try runIn(tmp.path(), &.{ "recipe", "show", "tools" }, .{});
    defer show.deinit();
    try show.expectCode(0);
    try expectHolds(show.out, source);
    try expectHolds(show.out, lock);

    const named = try runIn(tmp.path(), &.{ "recipe", "plan", "tools", "--arch", "x86_64", "--json" }, .{});
    defer named.deinit();
    try named.expectCode(0);
    try expectHolds(named.out, "\"ok\":true");
    try expectHolds(named.out, "\"arch\":\"x86_64\"");
    try expectHolds(named.out, "\"build_host_sources\"");
    const planned_file = try runArgs(&.{ "recipe", "plan", file, "--arch=arm64" }, .{});
    defer planned_file.deinit();
    try planned_file.expectCode(0);
    try expectHolds(planned_file.out, "A computer of ubuntu-26.04 on arm64");

    var def_buf: sys.PathBuf = undefined;
    const definition = try tmp.sub(&def_buf, "recipes/definitions/tools");
    try sys.writeFileAtomic(definition, "recipe.toml", recipe_source ++ "\n[computer]\ncpus = 8\n");
    const changed = try runIn(tmp.path(), &.{ "recipe", "plan", "tools" }, .{});
    defer changed.deinit();
    try changed.expectCode(1);
    try expectHolds(changed.err, "does not match the recipe");

    const removed = try runIn(tmp.path(), &.{ "recipe", "remove", "tools" }, .{});
    defer removed.deinit();
    try removed.expectCode(0);
    const empty = try runIn(tmp.path(), &.{ "recipe", "list" }, .{});
    defer empty.deinit();
    try empty.expectCode(0);
    try testing.expectEqualStrings("No recipes are registered.\n", empty.out);
    const missing = try runIn(tmp.path(), &.{ "recipe", "show", "tools" }, .{});
    defer missing.deinit();
    try missing.expectCode(1);
    try expectHolds(missing.err, "No recipe is registered");
}

/// Notes in the data directory `data` that the commits of the tests' locks are on the branch, as a
/// resolve that found them there does: a test asks GitHub nothing.
fn knowTestCommits(data: []const u8) !void {
    try recipes.checked.note(&sys.real, data, &.{recipes.nix.NixpkgsCommit.init(test_nixpkgs_rev, test_nixpkgs_nar).?});
}

test "a lock from elsewhere whose nixpkgs commits could not be checked registers and builds nothing" {
    var tmp = try support.TmpDir.make("cmd-recipe-unchecked");
    defer tmp.remove();
    try sys.writeFileAtomic(tmp.path(), "tools.toml", recipe_source);
    const lock_src = try makeTestLockText(recipe_source);
    defer gpa.free(lock_src);
    try sys.writeFileAtomic(tmp.path(), "tools.lock.json", lock_src);
    var file_buf: sys.PathBuf = undefined;
    const file = try tmp.sub(&file_buf, "tools.toml");
    var lock_buf: sys.PathBuf = undefined;
    const lock_file = try tmp.sub(&lock_buf, "tools.lock.json");
    // No base system is there for the computer that asks GitHub.
    const add = try runProgram(&.{ "recipe", "add", "tools", file, "--lock", lock_file, "--yes", "--data", tmp.path() }, null);
    defer add.deinit();
    try add.expectCode(1);
    try expectHolds(add.err, "Ravine's Linux image is not on this machine yet");
    try expectHolds(add.err, "ravine computers setup <name> limited, then this command again");
    try expectLacks(add.out, "Registered");
    const none = try runIn(tmp.path(), &.{ "recipe", "list" }, .{});
    defer none.deinit();
    try testing.expectEqualStrings("No recipes are registered.\n", none.out);

    // Once they are known to be on the branch, the same lock is taken without asking.
    try knowTestCommits(tmp.path());
    const again = try runProgram(&.{ "recipe", "add", "tools", file, "--lock", lock_file, "--yes", "--data", tmp.path() }, null);
    defer again.deinit();
    try again.expectCode(0);
    try expectHolds(again.out, "Registered tools");
    try expectHolds(again.out, "checksum first seen now");
}

test "a registered lock that nothing vouched for is held to the branch before its disk is built" {
    var tmp = try support.TmpDir.make("cmd-recipe-unvouched");
    defer tmp.remove();
    const registry: recipes.Registry = .{ .s = &sys.real, .data_dir = tmp.path() };
    var resolved = try makeTestResolved(recipe_system);
    defer resolved.deinit();
    var diag: recipes.toml.Diagnostic = .{};
    _ = try registry.register(gpa, "tools", recipe_system, &resolved.value, &diag);
    try sys.writeFileAtomic(tmp.path(), "base.raw", "prepared base");
    var base_buf: sys.PathBuf = undefined;
    const base = try tmp.sub(&base_buf, "base.raw");
    // No computer starts with this helper: neither the one that asks GitHub nor the build's.
    const build = [_][]const u8{ "recipe", "build", "tools", "--base-disk", base, "--helper", "/nonexistent/ravine-helper" };
    const unasked = try runIn(tmp.path(), &build, .{});
    defer unasked.deinit();
    try unasked.expectCode(2);
    try expectHolds(unasked.err, "This needs the internet, and GitHub did not answer");
    try expectHolds(unasked.err, "run the same command again");
    try knowTestCommits(tmp.path());
    const asked = try runIn(tmp.path(), &build, .{});
    defer asked.deinit();
    try asked.expectCode(1);
    try expectHolds(asked.err, "The recipe build computer could not start");
}

test "a registered lock that builds with a Nix that trusts its checksum is not built, and says how to make it anew" {
    var tmp = try support.TmpDir.make("cmd-recipe-old-nix");
    defer tmp.remove();
    try knowTestCommits(tmp.path());
    const registry: recipes.Registry = .{ .s = &sys.real, .data_dir = tmp.path() };
    var resolved = try makeTestResolved(recipe_system);
    defer resolved.deinit();
    resolved.value.nix_version = "2.24.9";
    var diag: recipes.toml.Diagnostic = .{};
    _ = try registry.register(gpa, "tools", recipe_system, &resolved.value, &diag);
    try sys.writeFileAtomic(tmp.path(), "base.raw", "prepared base");
    var base_buf: sys.PathBuf = undefined;
    const build = try runIn(tmp.path(), &.{ "recipe", "build", "tools", "--base-disk", try tmp.sub(&base_buf, "base.raw"), "--helper", "/nonexistent/ravine-helper" }, .{});
    defer build.deinit();
    try build.expectCode(1);
    try expectHolds(build.err, "Nix 2.24.9");
    try expectHolds(build.err, "ravine recipe update");
    // It can still be looked at.
    const show = try runIn(tmp.path(), &.{ "recipe", "plan", "tools" }, .{});
    defer show.deinit();
    try show.expectCode(0);
    try expectHolds(show.out, "2.24.9");
}

test "ravine recipe list names a recipe it cannot read, and lists the others" {
    var tmp = try support.TmpDir.make("cmd-recipe-damaged");
    defer tmp.remove();
    try knowTestCommits(tmp.path());
    try sys.writeFileAtomic(tmp.path(), "tools.toml", recipe_source);
    const lock = try makeTestLockText(recipe_source);
    defer gpa.free(lock);
    try sys.writeFileAtomic(tmp.path(), "tools.lock.json", lock);
    var file_buf: sys.PathBuf = undefined;
    var lock_buf: sys.PathBuf = undefined;
    for ([_][]const u8{ "alpha", "middle", "zeta" }) |name| {
        const added = try runIn(tmp.path(), &.{ "recipe", "add", name, try tmp.sub(&file_buf, "tools.toml"), "--lock", try tmp.sub(&lock_buf, "tools.lock.json"), "--yes" }, .{});
        defer added.deinit();
        try added.expectCode(0);
    }
    var damaged_buf: sys.PathBuf = undefined;
    try sys.writeFileAtomic(try tmp.sub(&damaged_buf, "recipes/definitions/middle"), "lock.json", "{}");
    const listed = try runIn(tmp.path(), &.{ "recipe", "list" }, .{});
    defer listed.deinit();
    try listed.expectCode(1);
    try expectHolds(listed.out, "\nalpha  ");
    try expectHolds(listed.out, "\nzeta  ");
    try expectLacks(listed.out, "middle");
    try expectHolds(listed.err, "Recipe middle cannot be read, and is not listed. ravine recipe remove middle takes it out.\n");
    const removed = try runIn(tmp.path(), &.{ "recipe", "remove", "middle" }, .{});
    defer removed.deinit();
    try removed.expectCode(0);
    const again = try runIn(tmp.path(), &.{ "recipe", "list" }, .{});
    defer again.deinit();
    try again.expectCode(0);
}

test "ravine recipe preflight refuses unknown keys, modules, [agents], [tools], bad URLs and private hosts" {
    var tmp = try support.TmpDir.make("cmd-recipe-refusals");
    defer tmp.remove();
    var file_buf: sys.PathBuf = undefined;
    const file = try tmp.sub(&file_buf, "refused.toml");
    const cases = [_]struct { source: []const u8, reason: []const u8 }{
        .{ .source = "unrecognized = true\n", .reason = "unrecognized" },
        .{ .source = "modules = []\n", .reason = "modules" },
        .{ .source = "pieces = []\n", .reason = "modules" },
        .{ .source = "\n[agents]\nclaude-code = \"latest\"\n", .reason = "[packages]" },
        .{ .source = "\n[tools]\ncodex = \"github:openai/codex\"\n", .reason = "[packages]" },
        .{ .source = "\n[packages.codex]\nfrom = \"github:openai/codex\"\n", .reason = "flat inside [packages]" },
        .{ .source = "\n[packages]\ncodex = \"http://example.com/codex\"\n", .reason = "https://" },
        .{ .source = "\n[rules]\nallow = [\"localhost\"]\n", .reason = "loopback" },
        .{ .source = "\n[packages]\ncodex = { arm64 = \"https://example.com/codex-arm64.tar.gz\" }\n", .reason = "package_arch_missing" },
    };
    for (cases) |case| {
        const source = try std.mem.concat(gpa, u8, &.{ recipe_system, case.source });
        defer gpa.free(source);
        try sys.writeFileAtomic(tmp.path(), "refused.toml", source);
        const plan = try runProgram(&.{ "recipe", "plan", file, "--arch", "x86_64", "--json" }, null);
        defer plan.deinit();
        try plan.expectCode(1);
        try expectHolds(plan.out, "\"ok\":false");
        try expectHolds(plan.out, case.reason);
    }
    try sys.writeFileAtomic(tmp.path(), "refused.toml", recipe_system ++ "modules = []\n");
    const add = try runIn(tmp.path(), &.{ "recipe", "add", "refused", file, "--yes" }, .{});
    defer add.deinit();
    try add.expectCode(1);
    try expectHolds(add.out, "modules");
    const empty = try runIn(tmp.path(), &.{ "recipe", "list" }, .{});
    defer empty.deinit();
    try empty.expectCode(0);
    try testing.expectEqualStrings("No recipes are registered.\n", empty.out);
}

test "ravine recipe build sends TOML and its lock inline over SSH to a registered host" {
    var local = try support.TmpDir.make("cmd-recipe-local");
    defer local.remove();
    var remote_data = try support.TmpDir.make("cmd-recipe-remote");
    defer remote_data.remove();
    try sys.writeFileAtomic(local.path(), "tools.toml", recipe_source);
    const lock_src = try makeTestLockText(recipe_source);
    defer gpa.free(lock_src);
    try sys.writeFileAtomic(local.path(), "tools.lock.json", lock_src);
    var file_buf: sys.PathBuf = undefined;
    const file = try local.sub(&file_buf, "tools.toml");
    var lock_buf: sys.PathBuf = undefined;
    const lock_file = try local.sub(&lock_buf, "tools.lock.json");
    try knowTestCommits(local.path());
    try knowTestCommits(remote_data.path());
    const added = try runIn(local.path(), &.{ "recipe", "add", "tools", file, "--lock", lock_file, "--yes" }, .{});
    defer added.deinit();
    try added.expectCode(0);

    const host = try runArgs(&.{ "host", "add", "devbox", "me@devbox", "--data", local.path(), "--remote-data", remote_data.path() }, .{});
    defer host.deinit();
    try host.expectCode(0);

    var ssh_buf: sys.PathBuf = undefined;
    const body = try std.fmt.allocPrint(gpa,
        \\[ "$RAVINE_TARGET" = me@devbox ] && [ "$#" = 6 ] || exit 91
        \\[ "$1 $2 $3 $4 $5" = "ravine recipe import-and-build tools --data" ] || exit 92
        \\[ "$6" = '{s}' ] || exit 93
        \\shift
        \\exec '{s}' "$@" 2>'{s}/build.stderr'
    , .{ remote_data.path(), ravine_bin.path, remote_data.path() });
    defer gpa.free(body);
    const fake = try io.remote.writeFakeSsh(local.path(), "ssh", body, &ssh_buf);
    var base_buf: sys.PathBuf = undefined;
    const missing_base = try remote_data.sub(&base_buf, "missing base.raw");
    var default_base_buf: sys.PathBuf = undefined;
    const default_base = try remote_data.sub(&default_base_buf, "base");
    try sys.mkdirPrivate(default_base);
    try sys.writeFileAtomic(default_base, "disk.raw", "prepared disk");
    const sent = try runIn(local.path(), &.{ "recipe", "build", "tools", "--host", "devbox", "--base-disk", missing_base }, .{ .ssh = fake });
    defer sent.deinit();
    try sent.expectCode(1);
    try expectHolds(sent.err, "The host refused the recipe build.");
    const remote_error = try readFile(remote_data.path(), "build.stderr");
    defer gpa.free(remote_error);
    try expectHolds(remote_error, "Ravine's Linux image is not on this machine yet");
    var cache_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try remote_data.sub(&cache_buf, "recipes/cache")));
    for ([_][]const u8{ "recipe.toml", "lock.json" }) |leaf| {
        const rel = try std.fmt.allocPrint(gpa, "recipes/definitions/tools/{s}", .{leaf});
        defer gpa.free(rel);
        const from = try readFile(local.path(), rel);
        defer gpa.free(from);
        const to = try readFile(remote_data.path(), rel);
        defer gpa.free(to);
        try testing.expectEqualStrings(from, to);
    }
}

test "a lock nothing vouched for is not sent to a server that would build it unasked" {
    var local = try support.TmpDir.make("cmd-recipe-send");
    defer local.remove();
    var remote_data = try support.TmpDir.make("cmd-recipe-sent");
    defer remote_data.remove();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A recipe an earlier Ravine registered: no commit of its lock is noted.
    const registry: recipes.Registry = .{ .s = &sys.real, .data_dir = local.path() };
    var resolved = try makeTestResolved(recipe_system);
    defer resolved.deinit();
    var diag: recipes.toml.Diagnostic = .{};
    _ = try registry.register(gpa, "tools", recipe_system, &resolved.value, &diag);
    const host = try runArgs(&.{ "host", "add", "devbox", "me@devbox", "--data", local.path(), "--remote-data", remote_data.path() }, .{});
    defer host.deinit();
    try host.expectCode(0);
    const sessions_path = try std.fmt.allocPrint(arena, "{s}/sessions", .{local.path()});
    const old = try std.fmt.allocPrint(arena,
        \\printf '%s\n' "$3" >> '{s}'
        \\cat >/dev/null
        \\[ "$3" = import-and-build ] && exit 0
        \\echo 'ravine: Wrong arguments for ravine recipe.' >&2
        \\exit 2
    , .{sessions_path});
    const new = try std.fmt.allocPrint(arena,
        \\printf '%s\n' "$3" >> '{s}'
        \\shift
        \\exec '{s}' "$@"
    , .{ sessions_path, ravine_bin.path });
    var old_buf: sys.PathBuf = undefined;
    const old_ssh = try io.remote.writeFakeSsh(local.path(), "ssh-old", old, &old_buf);
    var new_buf: sys.PathBuf = undefined;
    const new_ssh = try io.remote.writeFakeSsh(local.path(), "ssh-new", new, &new_buf);
    const send = [_][]const u8{ "recipe", "build", "tools", "--host", "devbox" };

    // This machine has no base system to ask GitHub from, and the server would not ask either.
    const outdated = try runIn(local.path(), &send, .{ .ssh = old_ssh });
    defer outdated.deinit();
    try outdated.expectCode(1);
    try expectHolds(outdated.err, "ravine server update devbox --bundle");
    try expectLacks(outdated.err, "Wrong arguments");
    // One that asks is sent it, and says what it finds.
    const newer = try runIn(local.path(), &send, .{ .ssh = new_ssh });
    defer newer.deinit();
    try newer.expectCode(1);
    try expectHolds(newer.err, "The host refused the recipe build.");
    // With a base system here, this machine asks before anything is sent.
    var base_buf: sys.PathBuf = undefined;
    const base = try local.sub(&base_buf, "base");
    try sys.mkdirPrivate(base);
    try sys.writeFileAtomic(base, "disk.raw", "prepared disk");
    const unasked = try runIn(local.path(), &send, .{ .ssh = old_ssh });
    defer unasked.deinit();
    try unasked.expectCode(2);
    try expectHolds(unasked.err, "GitHub");
    // Once its commits are known, no server is asked what it does.
    try knowTestCommits(local.path());
    const known = try runIn(local.path(), &send, .{ .ssh = old_ssh });
    defer known.deinit();
    try known.expectCode(0);

    const sessions = try readFile(local.path(), "sessions");
    defer gpa.free(sessions);
    try testing.expectEqualStrings("holds-locks\nholds-locks\nimport-and-build\nimport-and-build\n", sessions);
}

test "ravine recipe build finds the published disk and stamp gives each copy its own token" {
    var tmp = try support.TmpDir.make("cmd-recipe-stamp");
    defer tmp.remove();
    const registry: recipes.Registry = .{ .s = &sys.real, .data_dir = tmp.path() };
    var resolved = try makeTestResolved(recipe_system);
    defer resolved.deinit();
    var diag: recipes.toml.Diagnostic = .{};
    const registered = try registry.register(gpa, "tools", recipe_system, &resolved.value, &diag);
    const key: recipes.store.CacheKey = .{ .arch = .native, .content_hash = registered.content_hash };

    try sys.writeFileAtomic(tmp.path(), "base.raw", "prepared base");
    var base_buf: sys.PathBuf = undefined;
    const base = try tmp.sub(&base_buf, "base.raw");
    const info = try sys.stat(base);
    const base_id = try std.fmt.allocPrint(gpa, "{x}:{x}:{x}:{x}", .{ info.dev, info.ino, info.size, info.mtime_ns });
    defer gpa.free(base_id);
    var root_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&root_buf, "recipes/cache"));
    var cache_buf: sys.PathBuf = undefined;
    const cache = try recipes.store.cachePath(&cache_buf, tmp.path(), &key, "");
    try sys.mkdirPrivate(cache);
    const disk = "cached recipe disk";
    try sys.writeFileAtomic(cache, recipes.store.disk_file, disk);
    const meta = try recipes.store.Meta.init(key, registered.pin, base_id, disk.len);
    try recipes.store.writeMeta(&sys.real, cache, &meta);

    const build = try runProgram(&.{ "recipe", "build", "tools", "--data", tmp.path(), "--base-disk", base }, null);
    defer build.deinit();
    try build.expectCode(0);
    try expectHolds(build.out, "Found cached recipe disk");
    try expectHolds(build.out, cache);
    try expectHolds(build.out, &key.content_hash);

    const list = try runIn(tmp.path(), &.{ "recipe", "list" }, .{});
    defer list.deinit();
    try list.expectCode(0);
    try expectHolds(list.out, "  yes\n");

    var out_dir = try support.TmpDir.make("cmd-recipe-stamp-out");
    defer out_dir.remove();
    var first_buf: sys.PathBuf = undefined;
    var second_buf: sys.PathBuf = undefined;
    const first = try out_dir.sub(&first_buf, "first");
    const second = try out_dir.sub(&second_buf, "second");
    // Stamping inside the data directory is refused.
    var eng_buf: sys.PathBuf = undefined;
    const inside_data = try tmp.sub(&eng_buf, "engine");
    const refused_data = try runProgram(&.{ "recipe", "stamp", "tools", inside_data, "--disk-mib", "1", "--data", tmp.path() }, null);
    defer refused_data.deinit();
    try testing.expect(refused_data.code != 0);

    for ([_][:0]const u8{ first, second }) |dir| {
        const stamped = try runProgram(&.{ "recipe", "stamp", "tools", dir, "--disk-mib", "1", "--data", tmp.path() }, null);
        defer stamped.deinit();
        try stamped.expectCode(0);
        const copy = try readFile(dir, recipes.store.disk_file);
        defer gpa.free(copy);
        try testing.expectEqual(@as(usize, 1024 * 1024), copy.len);
        try testing.expectEqualStrings(disk, copy[0..disk.len]);
    }
    const a = try readFile(first, recipes.builder.fork_token_file);
    defer gpa.free(a);
    const b = try readFile(second, recipes.builder.fork_token_file);
    defer gpa.free(b);
    try testing.expectEqual(@as(usize, recipes.builder.token_len), a.len);
    try testing.expectEqual(a.len, b.len);
    try testing.expect(!std.mem.eql(u8, a, b));

    // One mebibyte more than the largest disk a computer starts with.
    const large = try runIn(tmp.path(), &.{ "recipe", "stamp", "tools", first, "--disk-mib", "65537" }, .{});
    defer large.deinit();
    try large.expectCode(2);

    const again = try runIn(tmp.path(), &.{ "recipe", "stamp", "tools", first, "--disk-mib", "1" }, .{});
    defer again.deinit();
    try again.expectCode(1);
    try expectHolds(again.err, "already contains a disk");
    const still = try readFile(first, recipes.builder.fork_token_file);
    defer gpa.free(still);
    try testing.expectEqualStrings(a, still);
}

// ---------------------------------------------------------------------------------------------
// A computer made from a recipe
// ---------------------------------------------------------------------------------------------

const kept_recipe_disk = "cached recipe disk";

const RecipeData = struct {
    tmp: support.TmpDir,

    fn make(name: []const u8) !RecipeData {
        const d: RecipeData = .{ .tmp = try support.TmpDir.make(name) };
        errdefer d.tmp.remove();
        var buf: sys.PathBuf = undefined;
        const base_dir = try d.tmp.sub(&buf, "base");
        try sys.mkdirPrivate(base_dir);
        try sys.writeFileAtomic(base_dir, "disk.raw", "prepared base");
        return d;
    }

    fn path(d: *const RecipeData) [:0]const u8 {
        return d.tmp.path();
    }

    fn base(d: *const RecipeData, buf: *sys.PathBuf) ![:0]const u8 {
        return d.tmp.sub(buf, "base/disk.raw");
    }

    fn keep(d: *const RecipeData, name: []const u8, source: []const u8) !recipes.store.CacheKey {
        const registry: recipes.Registry = .{ .s = &sys.real, .data_dir = d.path() };
        var resolved = try makeTestResolved(source);
        defer resolved.deinit();
        var diag: recipes.toml.Diagnostic = .{};
        const registered = try registry.register(gpa, name, source, &resolved.value, &diag);
        const key: recipes.store.CacheKey = .{ .arch = .native, .content_hash = registered.content_hash };
        try d.keepDisk(&key, registered.pin);
        return key;
    }

    fn keepDisk(d: *const RecipeData, key: *const recipes.store.CacheKey, pin: recipes.Pin) !void {
        var base_buf: sys.PathBuf = undefined;
        const info = try sys.stat(try d.base(&base_buf));
        var id_buf: [recipes.store.base_id_max]u8 = undefined;
        const base_id = try std.fmt.bufPrint(&id_buf, "{x}:{x}:{x}:{x}", .{ info.dev, info.ino, info.size, info.mtime_ns });
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try d.tmp.sub(&buf, "recipes"));
        try sys.mkdirPrivate(try d.tmp.sub(&buf, "recipes/cache"));
        const cache = try recipes.store.cachePath(&buf, d.path(), key, "");
        try sys.mkdirPrivate(cache);
        try sys.writeFileAtomic(cache, recipes.store.disk_file, kept_recipe_disk);
        const meta = try recipes.store.Meta.init(key.*, pin, base_id, kept_recipe_disk.len);
        try recipes.store.writeMeta(&sys.real, cache, &meta);
    }

    fn inComputer(d: *const RecipeData, buf: *sys.PathBuf, id: u64, leaf: []const u8) ![:0]const u8 {
        return sys.pathZ(buf, "{s}/computers/c-{x:0>16}/{s}", .{ d.path(), id, leaf });
    }

    fn diskStart(d: *const RecipeData, id: u64, out: []u8) ![]const u8 {
        var buf: sys.PathBuf = undefined;
        const fd = try sys.open(try d.inComputer(&buf, id, "disk.raw"), .read);
        defer sys.close(fd);
        return out[0..try sys.readFull(fd, out)];
    }

    fn token(d: *const RecipeData, id: u64) ![]u8 {
        var buf: sys.PathBuf = undefined;
        return sys.readFileAlloc(gpa, try d.inComputer(&buf, id, recipes.builder.fork_token_file), 256);
    }

    fn has(d: *const RecipeData, rel: []const u8) !bool {
        var buf: sys.PathBuf = undefined;
        _ = sys.stat(try d.tmp.sub(&buf, rel)) catch |err| switch (err) {
            error.NotFound => return false,
            else => return err,
        };
        return true;
    }

    fn expectNoClaim(d: *const RecipeData) !void {
        var buf: sys.PathBuf = undefined;
        const names = sys.listDir(gpa, try d.tmp.sub(&buf, recipes.claim.claims_dir)) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        defer sys.freeNames(gpa, names);
        for (names) |name| {
            if (std.mem.endsWith(u8, name, ".lock")) continue;
            std.debug.print("a claim is left: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
};

const StampingEngine = struct {
    driver: *drivers.HelperDriver,
    running: *support.Running,
    base_buf: sys.PathBuf = undefined,

    fn start(self: *StampingEngine, data: *const RecipeData) !void {
        const base = try data.base(&self.base_buf);
        self.driver = try drivers.HelperDriver.init(gpa, .{
            .data_dir = data.path(),
            .helper_bin = "/usr/bin/false",
            .base_disk_path = base,
            .start_timeout_ms = 2_000,
            .cmd_timeout_ms = 2_000,
            .poll_ms = 5,
            .workers = 2,
        });
        errdefer self.driver.deinit();
        self.running = try support.Running.start(gpa, .{ .data = data.path(), .driver = self.driver.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    }

    fn stop(self: *StampingEngine) !void {
        try self.running.stop(gpa);
        self.driver.deinit();
    }
};

fn computerNames(arena: std.mem.Allocator, data: []const u8) ![]const u8 {
    const ran = try runIn(data, &.{ "computers", "list", "--host", "local", "--json" }, .{});
    defer ran.deinit();
    try ran.expectCode(0);
    var out: std.ArrayList(u8) = .empty;
    for (try jsonLines(arena, try arena.dupe(u8, ran.out))) |row| {
        if (out.items.len != 0) try out.append(arena, ' ');
        try out.appendSlice(arena, str(row, "name"));
    }
    return out.items;
}

test "recipe-builds-in-isolated-vm-and-stamps-unique-computers: computers setup --recipe makes two computers from one kept disk, each with a token of its own, the recipe's host allowed and its secret named" {
    var data = try RecipeData.make("cmd-recipe-setup");
    defer data.tmp.remove();
    _ = try data.keep("tools", recipe_source);
    var engine_at: StampingEngine = undefined;
    try engine_at.start(&data);
    var stopped = false;
    errdefer if (!stopped) engine_at.stop() catch {};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "tools" }, .{});
    defer first.deinit();
    try first.expectCode(0);
    try testing.expectEqualStrings(
        \\Recipe tools is ready: its disk is kept.
        \\Started operation 1: computer 1 is being made.
        \\Started operation 2. ravine engine follow shows when it ends.
        \\Computer 1 is made from recipe tools, and may reach github.com.
        \\
    , first.out);
    try testing.expectEqualStrings("Recipe tools needs the secret GITHUB_TOKEN, which Ravine does not hold: add it with ravine secrets add GITHUB_TOKEN --host <host> --value-stdin, then attach it with ravine secrets attach <secret> 1 GITHUB_TOKEN.\n", first.err);
    try support.waitIdle(data.path());

    const second = try runIn(data.path(), &.{ "computers", "setup", "api", "open", "--recipe", "tools", "--json" }, .{});
    defer second.deinit();
    try second.expectCode(0);
    const accepted = try jsonLines(arena, try arena.dupe(u8, second.out));
    try testing.expectEqual(@as(usize, 2), accepted.len);
    try testing.expectEqualStrings("computer", str(accepted[0], "kind"));
    try testing.expectEqual(@as(i64, 2), int(dataOf(accepted[0]), "computer"));
    try testing.expectEqualStrings("op", str(accepted[1], "kind"));
    const needed = try jsonLines(arena, try arena.dupe(u8, second.err));
    try testing.expectEqual(@as(usize, 1), needed.len);
    try testing.expectEqualStrings("secret_needed", str(needed[0], "warning"));
    try testing.expectEqual(@as(i64, 2), int(needed[0], "computer"));
    try expectHolds(str(needed[0], "message"), "needs the secret GITHUB_TOKEN");
    try support.waitIdle(data.path());

    var start_buf: [kept_recipe_disk.len]u8 = undefined;
    for ([_]u64{ 1, 2 }) |id| {
        try testing.expectEqualStrings(kept_recipe_disk, try data.diskStart(id, &start_buf));
        var buf: sys.PathBuf = undefined;
        try testing.expectEqual(@as(u64, recipes.preflight.default_disk_mib * 1024 * 1024), (try sys.stat(try data.inComputer(&buf, id, "disk.raw"))).size);
        try testing.expect(!try data.has(try std.fmt.allocPrint(arena, "computers/c-{x:0>16}/ssh/known_hosts", .{id})));
    }
    const a = try data.token(1);
    defer gpa.free(a);
    const b = try data.token(2);
    defer gpa.free(b);
    try testing.expectEqual(@as(usize, recipes.builder.token_len), a.len);
    try testing.expectEqual(a.len, b.len);
    try testing.expect(!std.mem.eql(u8, a, b));
    try data.expectNoClaim();

    for ([_][]const u8{ "1", "2" }) |id| {
        const hosts = try runIn(data.path(), &.{ "network", "list-hosts", id, "--json" }, .{});
        defer hosts.deinit();
        try hosts.expectCode(0);
        try expectHolds(hosts.out, "\"allowed\":[\"github.com\"]");
    }
    try testing.expectEqualStrings("web api", try computerNames(arena, data.path()));

    var fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    try sys.writeAll(fds[1], "tok_0123456789\n");
    sys.close(fds[1]);
    var fd_buf: [16]u8 = undefined;
    const added = try runIn(data.path(), &.{ "secrets", "add", "GITHUB_TOKEN", "--host", "api.github.com", "--value-fd", try std.fmt.bufPrint(&fd_buf, "{d}", .{fds[0]}) }, .{});
    defer added.deinit();
    sys.close(fds[0]);
    try added.expectCode(0);
    const third = try runIn(data.path(), &.{ "computers", "setup", "ci", "closed", "--recipe", "tools" }, .{});
    defer third.deinit();
    try third.expectCode(0);
    try expectHolds(third.out, "Computer 3 is made from recipe tools, and may reach github.com once its network is limited: it is closed now.\n");
    try testing.expectEqualStrings("Recipe tools needs the secret GITHUB_TOKEN, which computer 3 does not have yet: ravine secrets attach 1 3 GITHUB_TOKEN attaches it.\n", third.err);
    try support.waitIdle(data.path());

    stopped = true;
    try engine_at.stop();
}

test "recipe-preflight-refuses-unknown-capability-or-bad-package: a recipe that gives no plan, an unknown recipe and a name already taken make no computer and lay no claim" {
    var data = try RecipeData.make("cmd-recipe-refused");
    defer data.tmp.remove();
    _ = try data.keep("tools", recipe_source);
    const other = switch (recipes.catalog.Arch.native) {
        .arm64 => "x86_64",
        .x86_64 => "arm64",
    };
    const one_arch = try std.fmt.allocPrint(gpa, recipe_system ++ "\n[packages]\ncodex = {{ {s} = \"https://example.com/codex-{s}.tar.gz\" }}\n", .{ other, other });
    defer gpa.free(one_arch);
    _ = try data.keep("elsewhere", one_arch);
    var engine_at: StampingEngine = undefined;
    try engine_at.start(&data);
    var stopped = false;
    errdefer if (!stopped) engine_at.stop() catch {};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const refused = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "elsewhere" }, .{});
    defer refused.deinit();
    try refused.expectCode(1);
    try expectHolds(refused.out, "No computer is made from this recipe:\n");
    try expectHolds(refused.out, "codex");
    try expectHolds(refused.err, "The recipe failed preflight.");
    const refused_json = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "elsewhere", "--json" }, .{});
    defer refused_json.deinit();
    try refused_json.expectCode(1);
    try expectHolds(refused_json.out, "{\"ok\":false,\"problems\":[");
    try expectHolds(refused_json.out, "\"reason\":\"package_arch_missing\"");
    try expectHolds(refused_json.err, "recipe_preflight_refused");

    const unknown = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "missing" }, .{});
    defer unknown.deinit();
    try unknown.expectCode(1);
    try expectHolds(unknown.err, "No recipe is registered under this name.");
    const bad_name = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "Bad_Name" }, .{});
    defer bad_name.deinit();
    try bad_name.expectCode(1);
    try expectHolds(bad_name.err, "lowercase letters, digits or hyphens for the recipe name");
    const stray = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "tools", "--include-env" }, .{});
    defer stray.deinit();
    try stray.expectCode(2);

    try testing.expectEqualStrings("", try computerNames(arena, data.path()));
    try testing.expect(!try data.has("computers"));
    try testing.expect(!try data.has(recipes.claim.claims_dir));

    const made = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "tools" }, .{});
    defer made.deinit();
    try made.expectCode(0);
    try expectHolds(made.out, "Computer 1 is made from recipe tools");
    try support.waitIdle(data.path());

    const taken = try runIn(data.path(), &.{ "computers", "setup", "web", "open", "--recipe", "tools", "--json" }, .{});
    defer taken.deinit();
    try taken.expectCode(1);
    try testing.expectEqualStrings("", taken.out);
    try expectHolds(taken.err, "invalid_input");
    try expectHolds(taken.err, "already has the name web: give another.");
    try testing.expectEqualStrings("web", try computerNames(arena, data.path()));
    try data.expectNoClaim();

    stopped = true;
    try engine_at.stop();
}

test "an engine that sets a computer up without the recipe's disk leaves none: the computer is dropped and the command fails" {
    var data = try RecipeData.make("cmd-recipe-unstamped");
    defer data.tmp.remove();
    _ = try data.keep("tools", recipe_source);
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = data.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ran = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "tools" }, .{});
    defer ran.deinit();
    try ran.expectCode(2);
    try expectHolds(ran.err, "The engine set the computer up without the recipe's disk, so Ravine dropped it: no computer was made.");
    try expectLacks(ran.out, "is made from recipe");
    try support.waitIdle(data.path());
    try testing.expectEqualStrings("", try computerNames(arena, data.path()));
    try data.expectNoClaim();

    stopped = true;
    try r.stop(gpa);
}

test "computers setup --recipe on a registered host sends the recipe and its lock, and the host's own ravine makes the computer beside its engine" {
    var local = try support.TmpDir.make("cmd-recipe-near");
    defer local.remove();
    var remote = try RecipeData.make("cmd-recipe-far");
    defer remote.tmp.remove();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try sys.writeFileAtomic(local.path(), "tools.toml", recipe_source);
    const lock_src = try makeTestLockText(recipe_source);
    defer gpa.free(lock_src);
    try sys.writeFileAtomic(local.path(), "tools.lock.json", lock_src);
    var file_buf: sys.PathBuf = undefined;
    var lock_buf: sys.PathBuf = undefined;
    try knowTestCommits(local.path());
    try knowTestCommits(remote.path());
    const added = try runIn(local.path(), &.{ "recipe", "add", "tools", try local.sub(&file_buf, "tools.toml"), "--lock", try local.sub(&lock_buf, "tools.lock.json"), "--yes" }, .{});
    defer added.deinit();
    try added.expectCode(0);
    const registry: recipes.Registry = .{ .s = &sys.real, .data_dir = local.path() };
    var loaded = try registry.load(gpa, "tools");
    defer loaded.deinit(gpa);
    try remote.keepDisk(&.{ .arch = .native, .content_hash = loaded.content_hash }, loaded.pin);
    var engine_at: StampingEngine = undefined;
    try engine_at.start(&remote);
    var stopped = false;
    errdefer if (!stopped) engine_at.stop() catch {};

    var ssh_dir = try support.TmpDir.make("cmd-recipe-ssh");
    defer ssh_dir.remove();
    var ssh_buf: sys.PathBuf = undefined;
    const body = try std.fmt.allocPrint(arena,
        \\[ "$RAVINE_TARGET" = me@devbox ] || exit 91
        \\[ "$1" = ravine ] || exit 127
        \\shift
        \\printf '%s\n' "$*" >> '{s}/sessions'
        \\exec '{s}' "$@" 2>>'{s}/stderr'
    , .{ ssh_dir.path(), ravine_bin.path, ssh_dir.path() });
    const fake = try io.remote.writeFakeSsh(ssh_dir.path(), "ssh", body, &ssh_buf);
    const host = try runArgs(&.{ "host", "add", "devbox", "me@devbox", "--data", local.path(), "--remote-data", remote.path() }, .{});
    defer host.deinit();
    try host.expectCode(0);

    const ran = try runIn(local.path(), &.{ "computers", "setup", "web.devbox", "limited", "--recipe", "tools" }, .{ .ssh = fake });
    defer ran.deinit();
    try ran.expectCode(0);
    try expectHolds(ran.out, "Found cached recipe disk ");
    try expectHolds(ran.out, "Recipe tools is ready: its disk is kept.\n");
    try expectHolds(ran.out, "Computer 1 is made from recipe tools, and may reach github.com.\n");
    // The server's own `ravine` knows no name of it: this one says where its commands go.
    try expectHolds(ran.err, "a ravine command it gives is run here with --server devbox.");

    const sessions = try readFile(ssh_dir.path(), "sessions");
    defer gpa.free(sessions);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "recipe import-and-build tools --data {s}\ncomputers setup web limited --recipe=tools --data={s}\n", .{ remote.path(), remote.path() }), sessions);
    const said = try readFile(ssh_dir.path(), "stderr");
    defer gpa.free(said);
    try expectHolds(said, "Recipe tools needs the secret GITHUB_TOKEN");

    for ([_][]const u8{ "recipe.toml", "lock.json" }) |leaf| {
        const rel = try std.fmt.allocPrint(arena, "recipes/definitions/tools/{s}", .{leaf});
        const from = try readFile(local.path(), rel);
        defer gpa.free(from);
        const to = try readFile(remote.path(), rel);
        defer gpa.free(to);
        try testing.expectEqualStrings(from, to);
    }
    try support.waitIdle(remote.path());
    var start_buf: [kept_recipe_disk.len]u8 = undefined;
    try testing.expectEqualStrings(kept_recipe_disk, try remote.diskStart(1, &start_buf));
    const token = try remote.token(1);
    defer gpa.free(token);
    try testing.expectEqual(@as(usize, recipes.builder.token_len), token.len);
    try testing.expectEqualStrings("web", try computerNames(arena, remote.path()));
    const hosts = try runIn(remote.path(), &.{ "network", "list-hosts", "1", "--json" }, .{});
    defer hosts.deinit();
    try hosts.expectCode(0);
    try expectHolds(hosts.out, "\"allowed\":[\"github.com\"]");
    try remote.expectNoClaim();
    var buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try local.sub(&buf, "computers")));

    const again = try runIn(local.path(), &.{ "computers", "setup", "web", "open", "--recipe", "tools", "--host", "devbox" }, .{ .ssh = fake });
    defer again.deinit();
    try again.expectCode(1);
    try expectHolds(again.err, "The host refused to make the computer from the recipe.");
    try testing.expectEqualStrings("web", try computerNames(arena, remote.path()));
    const nowhere = try runIn(local.path(), &.{ "computers", "setup", "web", "open", "--recipe", "tools", "--host", "mini" }, .{ .ssh = fake });
    defer nowhere.deinit();
    try nowhere.expectCode(1);
    try expectHolds(nowhere.err, "No host is registered under this name.");

    stopped = true;
    try engine_at.stop();
}

// ---------------------------------------------------------------------------------------------
// Onboarding & servers (`word-server`, `server-ssh-certificate-authority`,
// `server-set-up-from-add-server`, `server-updated-and-uninstalled`, single `ravine.conf`)
// ---------------------------------------------------------------------------------------------

fn runProgramWithHome(home: []const u8, args: []const []const u8) !Ran {
    const tio = testing.io;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    const home_env = try std.fmt.allocPrint(gpa, "HOME={s}", .{home});
    defer gpa.free(home_env);
    try argv.appendSlice(gpa, &.{ "/usr/bin/env", home_env, ravine_bin.path });
    try argv.appendSlice(gpa, args);
    var child = try std.process.spawn(tio, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(tio);
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(gpa, tio, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    while (reader.fill(64, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try reader.checkAnyError();
    const term = try child.wait(tio);
    const out = try reader.toOwnedSlice(0);
    errdefer gpa.free(out);
    const err = try reader.toOwnedSlice(1);
    const code: u8 = switch (term) {
        .exited => |c| c,
        .signal, .stopped, .unknown => {
            gpa.free(err);
            return error.TestUnexpectedResult;
        },
    };
    return .{ .code = code, .out = out, .err = err };
}

fn makeEd25519PubLine(seed: u8, comment: []const u8) ![]u8 {
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(seed));
    const prefix = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20";
    var blob: [prefix.len + 32]u8 = undefined;
    @memcpy(blob[0..prefix.len], prefix);
    @memcpy(blob[prefix.len..], &kp.public_key.bytes);
    const b64_len = std.base64.standard.Encoder.calcSize(blob.len);
    var b64_buf: [128]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(b64_buf[0..b64_len], &blob);
    return std.fmt.allocPrint(gpa, "ssh-ed25519 {s} {s}\n", .{ b64, comment });
}

fn makeEd25519Base64(seed: u8) ![]u8 {
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(seed));
    const prefix = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20";
    var blob: [prefix.len + 32]u8 = undefined;
    @memcpy(blob[0..prefix.len], prefix);
    @memcpy(blob[prefix.len..], &kp.public_key.bytes);
    const b64_len = std.base64.standard.Encoder.calcSize(blob.len);
    const out = try gpa.alloc(u8, b64_len);
    _ = std.base64.standard.Encoder.encode(out, &blob);
    return out;
}

fn writeExe(dir: [:0]const u8, name: []const u8, body: []const u8) ![:0]const u8 {
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/{s}", .{ dir, name });
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
    try sys.chmod(path, 0o755);
    const out = try gpa.allocSentinel(u8, path.len, 0);
    @memcpy(out, path);
    return out;
}

test "ravine server sign-key signs an Ed25519 pubkey into a certificate and rejects invalid keys or damaged CA" {
    var tmp = try support.TmpDir.make("cmd-sign-key");
    defer tmp.remove();

    const pub_line = try makeEd25519PubLine(0x31, "mac-a");
    defer gpa.free(pub_line);

    const signed = try runProgram(&.{ "server", "sign-key", "--data", tmp.path() }, pub_line);
    defer signed.deinit();
    try signed.expectCode(0);
    try testing.expectEqualStrings("", signed.err);
    try testing.expect(std.mem.startsWith(u8, signed.out, "ssh-ed25519-cert-v01@openssh.com "));
    try testing.expect(std.mem.endsWith(u8, signed.out, " ravine-client\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, signed.out, "\n"));

    // Real ssh-keygen -L inspection when available.
    const keygen_bin: [:0]const u8 = "/usr/bin/ssh-keygen";
    if (sys.stat(keygen_bin)) |_| {
        try sys.writeFileAtomic(tmp.path(), "client-cert.pub", signed.out);
        var cert_buf: sys.PathBuf = undefined;
        const cert_path = try tmp.sub(&cert_buf, "client-cert.pub");
        var child = try std.process.spawn(testing.io, .{
            .argv = &.{ keygen_bin, "-L", "-f", cert_path },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(testing.io);
        var buf: std.Io.File.MultiReader.Buffer(2) = undefined;
        var reader: std.Io.File.MultiReader = undefined;
        reader.init(gpa, testing.io, buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer reader.deinit();
        while (reader.fill(64, .none)) |_| {} else |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        }
        try reader.checkAnyError();
        const term = try child.wait(testing.io);
        const out = try reader.toOwnedSlice(0);
        defer gpa.free(out);
        const err_out = try reader.toOwnedSlice(1);
        defer gpa.free(err_out);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
        try expectHolds(out, "Type: ssh-ed25519-cert-v01@openssh.com user certificate");
        try expectHolds(out, "ravine");
        try expectHolds(out, "permit-port-forwarding");
        try expectHolds(out, "permit-pty");
    } else |_| {}

    // Invalid key exits 1.
    const bad = try runProgram(&.{ "server", "sign-key", "--data", tmp.path() }, "ssh-rsa AAAA bad\n");
    defer bad.deinit();
    try bad.expectCode(1);
    try testing.expectEqualStrings("", bad.out);

    // Damaged CA exits 2.
    var base_buf: sys.PathBuf = undefined;
    const base_dir = try tmp.sub(&base_buf, "base");
    try sys.writeFileAtomic(base_dir, "user_ca", "not-a-valid-ca\n");
    const damaged = try runProgram(&.{ "server", "sign-key", "--data", tmp.path() }, pub_line);
    defer damaged.deinit();
    try damaged.expectCode(2);
    try testing.expectEqualStrings("", damaged.out);
}

test "ravine server check reports ready, root_needed with exact root command, and newer_installed" {
    var tmp = try support.TmpDir.make("cmd-srv-check");
    defer tmp.remove();

    var ready_buf: sys.PathBuf = undefined;
    const ready_ssh = try io.remote.writeFakeSsh(
        tmp.path(),
        "ssh-ready",
        \\cat >/dev/null
        \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=ok\ncow_state=ok\ncow_detail=XFS reflink\nlinger_state=on\nravine_path=\nravine_version=\nservice_active=no\nlib_exists=no\nRAVINE_CHECK_END\n'
    ,
        &ready_buf,
    );
    const ready = try runProgram(&.{ "server", "check", "me@gpu-box", "--ssh-path", ready_ssh }, null);
    defer ready.deinit();
    try ready.expectCode(0);
    try expectHolds(ready.out, "Outcome: ready\n");
    try expectHolds(ready.out, "System: Linux x86_64 (Ubuntu 26.04)\n");
    try expectHolds(ready.out, "/dev/kvm: ok");
    try expectHolds(ready.out, "Copy-on-write storage: ok (XFS reflink)");
    try expectHolds(ready.out, "User systemd linger: ok");

    var root_buf: sys.PathBuf = undefined;
    const root_ssh = try io.remote.writeFakeSsh(
        tmp.path(),
        "ssh-root",
        \\cat >/dev/null
        \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=denied\ncow_state=ok\ncow_detail=Btrfs\nlinger_state=off\nravine_path=\nravine_version=\nservice_active=no\nlib_exists=no\nRAVINE_CHECK_END\n'
    ,
        &root_buf,
    );
    const root_needed = try runProgram(&.{ "server", "check", "me@gpu-box", "--ssh-path", root_ssh }, null);
    defer root_needed.deinit();
    try root_needed.expectCode(1);
    try expectHolds(root_needed.out, "Outcome: root_needed\n");
    try expectHolds(root_needed.out, "ssh -t me@gpu-box 'sudo usermod -aG kvm $USER && sudo loginctl enable-linger $USER'");

    var newer_buf: sys.PathBuf = undefined;
    const newer_ssh = try io.remote.writeFakeSsh(
        tmp.path(),
        "ssh-newer",
        \\cat >/dev/null
        \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=ok\ncow_state=ok\ncow_detail=XFS reflink\nlinger_state=on\nravine_path=/home/me/.local/bin/ravine\nravine_version=ravine 9.9.9, protocol 99\nservice_active=yes\nlib_exists=yes\nRAVINE_CHECK_END\n'
    ,
        &newer_buf,
    );
    const newer = try runProgram(&.{ "server", "check", "me@gpu-box", "--ssh-path", newer_ssh }, null);
    defer newer.deinit();
    try newer.expectCode(1);
    try expectHolds(newer.out, "Outcome: newer_installed\n");
    try expectHolds(newer.out, "update Ravine on this Mac");
}

test "ravine server check says of a service whose release cannot be read what ravine server setup says" {
    var tmp = try support.TmpDir.make("cmd-srv-hidden");
    defer tmp.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try tmp.sub(&data_buf, "data");
    try sys.mkdirPrivate(data);
    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try tmp.sub(&bundle_buf, "bundle");
    try sys.mkdirPrivate(bundle);
    for (io.server_setup.payload_files) |payload| try sys.writeFileAtomic(bundle, payload.name, "x");
    // It runs, or it is stopped and its `ravine` says something else. An older `ravine` in the path
    // tells nothing of it, and with this very release there setup installs nothing. An install that
    // was cut is ended first, and may be what hides it.
    for ([_]struct { active: []const u8, served: []const u8, found: []const u8, cut: []const u8 = "no", says: ?[]const u8, setup: u8 = 1 }{
        .{ .active = "yes", .served = "", .found = "", .says = "ravine-engine.service runs on this server, and which release it starts could not be read, so nothing was installed." },
        .{ .active = "yes", .served = "", .found = "ravine 0.0.0-rc.1, protocol 10", .says = "stop it there with systemctl --user stop ravine-engine.service" },
        .{ .active = "no", .served = "of mine", .found = "", .says = "Which release ravine-engine.service starts on this server could not be read" },
        .{ .active = "yes", .served = "", .found = "", .cut = "yes", .says = null },
        // Registered; it lets this machine's key in later, as the ssh here gives no `ravine`.
        .{ .active = "yes", .served = "", .found = std.fmt.comptimePrint("ravine {s}, protocol {d}", .{ command.manifest.version, api.version }), .says = null, .setup = 2 },
    }) |row| {
        var body_buf: [2048]u8 = undefined;
        var ssh_buf: sys.PathBuf = undefined;
        const ssh = try io.remote.writeFakeSsh(tmp.path(), "ssh-hidden", try std.fmt.bufPrint(&body_buf,
            \\if [ "$4" = {4s} ]; then printf 'RAVINE_SEEN {0s}|yes|no|yes|{1s}|{2s}\nRAVINE_READY\n'; cat >/dev/null; exit 1; fi
            \\cat >/dev/null
            \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\nhome=/home/me\ndata_dir=/home/me/d\nkvm_state=ok\ncow_state=ok\nlinger_state=on\nravine_path=/usr/bin/ravine\nravine_version={2s}\nserved_version={1s}\nservice_active={0s}\nlib_exists=no\ncut={3s}\nRAVINE_CHECK_END\n'
        , .{ row.active, row.served, row.found, row.cut, command.manifest.version }), &ssh_buf);
        const checked = try runProgram(&.{ "server", "check", "me@gpu-box", "--ssh-path", ssh }, null);
        defer checked.deinit();
        const setup = try runProgram(&.{ "server", "setup", "devbox", "me@gpu-box", "--bundle", bundle, "--data", data, "--ssh-path", ssh }, null);
        defer setup.deinit();
        try setup.expectCode(row.setup);
        const says = row.says orelse {
            try checked.expectCode(0);
            try testing.expect(std.mem.indexOf(u8, checked.out, "could not be read") == null);
            continue;
        };
        try expectHolds(setup.err, says);
        try checked.expectCode(1);
        // The whole of it, without the command's name before it.
        try expectHolds(checked.out, setup.err["ravine host: ".len..]);
    }
}

test "ravine server update never sets a server back, and says why it installs nothing" {
    var tmp = try support.TmpDir.make("cmd-srv-back");
    defer tmp.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try tmp.sub(&data_buf, "data");
    try sys.mkdirPrivate(data);
    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try tmp.sub(&bundle_buf, "bundle");
    try sys.mkdirPrivate(bundle);
    for (io.server_setup.payload_files) |payload| try sys.writeFileAtomic(bundle, payload.name, "x");
    const add = try runProgram(&.{ "host", "add", "devbox", "me@gpu-box", "--data", data }, null);
    defer add.deinit();
    try add.expectCode(0);
    for ([_]struct { seen: []const u8, code: u8, says: []const u8 }{
        .{ .seen = "yes|yes|yes|yes|ravine 99.0.0, protocol 9|", .code = 1, .says = "ravine host: the server runs a newer Ravine (99.0.0) than this machine (" },
        .{ .seen = "yes|yes|no|yes||", .code = 1, .says = "ravine host: ravine-engine.service runs on this server, and which release it starts could not be read, so nothing was installed." },
    }) |row| {
        var body_buf: [512]u8 = undefined;
        var ssh_buf: sys.PathBuf = undefined;
        const ssh = try io.remote.writeFakeSsh(tmp.path(), "ssh-seen", try std.fmt.bufPrint(&body_buf, "printf 'RAVINE_SEEN {s}\\nRAVINE_READY\\n'\ncat >/dev/null", .{row.seen}), &ssh_buf);
        const update = try runProgram(&.{ "server", "update", "devbox", "--bundle", bundle, "--data", data, "--ssh-path", ssh }, null);
        defer update.deinit();
        try update.expectCode(row.code);
        try expectHolds(update.err, row.says);
        try testing.expectEqualStrings("", update.out);
    }
}

test "ravine server setup installs on a server that runs this release with another data directory" {
    var tmp = try support.TmpDir.make("cmd-srv-data");
    defer tmp.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try tmp.sub(&data_buf, "data");
    try sys.mkdirPrivate(data);
    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try tmp.sub(&bundle_buf, "bundle");
    try sys.mkdirPrivate(bundle);
    for (io.server_setup.payload_files) |payload| try sys.writeFileAtomic(bundle, payload.name, "x");
    // The check finds this very release; an install says that another one has the server's lock.
    const version = try runProgram(&.{"--version"}, null);
    defer version.deinit();
    var body_buf: [2048]u8 = undefined;
    var ssh_buf: sys.PathBuf = undefined;
    const ssh = try io.remote.writeFakeSsh(tmp.path(), "ssh-other-data", try std.fmt.bufPrint(&body_buf,
        \\if [ "$4" = {1s} ]; then printf 'RAVINE_WHY busy\nRAVINE_ERR It is busy.\n'; exit 1; fi
        \\cat >/dev/null
        \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\nhome=/home/me\ndata_dir=/srv/b\nkvm_state=ok\ncow_state=ok\nlinger_state=on\nserved_path=/home/me/.local/bin/ravine\nserved_version={0s}\nsame_data=no\nservice_active=yes\nlib_exists=yes\nRAVINE_CHECK_END\n'
    , .{ std.mem.trimEnd(u8, version.out, "\n"), command.manifest.version }), &ssh_buf);
    const setup = try runProgram(&.{ "server", "setup", "devbox", "me@gpu-box", "--bundle", bundle, "--remote-data", "/srv/b", "--data", data, "--ssh-path", ssh }, null);
    defer setup.deinit();
    try setup.expectCode(2);
    try expectHolds(setup.err, "It is busy.");
    // What it was about to change is said before it begins.
    try testing.expectEqualStrings("This has the service on me@gpu-box use /srv/b in place of /home/me/.local/share/ravine. The computers in /home/me/.local/share/ravine stay on disk and are no longer listed.\n", setup.out);
    const listed = try runProgram(&.{ "host", "list", "--data", data }, null);
    defer listed.deinit();
    try testing.expect(std.mem.indexOf(u8, listed.out, "devbox") == null);
    // Asked for no data directory, the server has none to say that its service uses another than.
    const kept = try runProgram(&.{ "server", "setup", "devbox", "me@gpu-box", "--bundle", bundle, "--data", data, "--ssh-path", ssh }, null);
    defer kept.deinit();
    // It lets this machine's key in later, as no `ravine` is behind this ssh.
    try kept.expectCode(2);
    try testing.expect(std.mem.startsWith(u8, kept.out, "Server me@gpu-box already runs Ravine " ++ command.manifest.version ++ "; registered as devbox.\n"));
}

test "ravine server setup keeps the data directory of the server's service, and says what another one leaves" {
    var tmp = try support.TmpDir.make("cmd-srv-keep");
    defer tmp.remove();
    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try tmp.sub(&bundle_buf, "bundle");
    try sys.mkdirPrivate(bundle);
    for (io.server_setup.payload_files) |payload| try sys.writeFileAtomic(bundle, payload.name, "x");
    // The server says what the scripts would of a service with its data in /srv/ravine: they are run in the
    // tests of `io.server_setup`. The install that is asked for no other keeps that one.
    const left = "The computers in /srv/ravine stay on disk and are no longer listed.";
    for ([_]struct { served: []const u8, asked: ?[]const u8 = null, check: []const u8, before: []const u8 = "", last: []const u8, registered: []const u8 }{
        .{ .served = "0.0.0-rc.1", .check = "Data directory: /srv/ravine\n", .last = " and registered server devbox. Its data is in /srv/ravine, as before.\n", .registered = "/srv/ravine" },
        .{ .served = command.manifest.version, .check = "Data directory: /srv/ravine\n", .last = "Server me@gpu-box already runs Ravine " ++ command.manifest.version ++ "; registered as devbox. Its data is in /srv/ravine, as before.\n", .registered = "/srv/ravine" },
        .{
            .served = command.manifest.version,
            .asked = "/srv/b",
            .check = "Service data directory: /srv/ravine\n",
            .before = "This has the service on me@gpu-box use /srv/b in place of /srv/ravine. " ++ left ++ "\nInstalled Ravine ",
            .last = " and registered server devbox. Its data is in /srv/b now. " ++ left ++ "\n",
            .registered = "/srv/b",
        },
    }, 0..) |row, i| {
        errdefer std.debug.print("runs {s}, asked for {?s}\n", .{ row.served, row.asked });
        var name_buf: [16]u8 = undefined;
        var data_buf: sys.PathBuf = undefined;
        const data = try tmp.sub(&data_buf, try std.fmt.bufPrint(&name_buf, "data-{d}", .{i}));
        try sys.mkdirPrivate(data);
        var body_buf: [2048]u8 = undefined;
        var ssh_buf: sys.PathBuf = undefined;
        const ssh = try io.remote.writeFakeSsh(tmp.path(), "ssh-keep", try std.fmt.bufPrint(&body_buf,
            \\if [ "$1" != sh ]; then exit 1; fi
            \\if [ "$4" = {1s} ]; then
            \\  D=${{5:-/srv/ravine}}
            \\  if [ -z "$5" ]; then printf 'RAVINE_OWN_DATA /srv/ravine\n'; fi
            \\  printf 'HOME=/home/me\nDATA=%s\nRAVINE_SEEN yes|yes|yes|no|ravine {0s}, protocol 10|\nRAVINE_READY\n' "$D"
            \\  while read -r line; do if [ "$line" = END ]; then break; fi; done
            \\  printf 'RAVINE_STREAM\n'
            \\  cat >/dev/null
            \\  printf 'RAVINE_OK\n'
            \\  exit 0
            \\fi
            \\cat >/dev/null
            \\D=${{4:-/srv/ravine}}
            \\if [ "$D" = /srv/ravine ]; then same=yes; else same=no; fi
            \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\nhome=/home/me\ndata_dir=%s\nkvm_state=ok\ncow_state=ok\nlinger_state=on\nserved_path=/home/me/.local/bin/ravine\nserved_version=ravine {0s}, protocol 10\nsame_data=%s\nown_data=/srv/ravine\nservice_active=yes\nlib_exists=yes\nRAVINE_CHECK_END\n' "$D" "$same"
        , .{ row.served, command.manifest.version }), &ssh_buf);
        var words: std.ArrayList([]const u8) = .empty;
        defer words.deinit(gpa);
        try words.appendSlice(gpa, &.{ "server", "check", "me@gpu-box", "--ssh-path", ssh });
        if (row.asked) |dir| try words.appendSlice(gpa, &.{ "--remote-data", dir });
        const checked = try runProgram(words.items, null);
        defer checked.deinit();
        try checked.expectCode(0);
        try expectHolds(checked.out, row.check);
        if (row.asked != null) try expectHolds(checked.out, "ravine server setup has the service use /srv/b in place of /srv/ravine. " ++ left ++ "\n");
        words.clearRetainingCapacity();
        try words.appendSlice(gpa, &.{ "server", "setup", "devbox", "me@gpu-box", "--bundle", bundle, "--data", data, "--ssh-path", ssh });
        if (row.asked) |dir| try words.appendSlice(gpa, &.{ "--remote-data", dir });
        const setup = try runProgram(words.items, null);
        defer setup.deinit();
        // It lets this machine's key in later, as no `ravine` is behind this ssh.
        try setup.expectCode(2);
        try testing.expect(std.mem.startsWith(u8, setup.out, row.before));
        try expectHolds(setup.out, row.last);
        try expectRegisteredData(data, row.registered);
    }
}

/// The one server that is registered under the data directory `data` is reached by its data directory `want`.
fn expectRegisteredData(data: [:0]const u8, want: []const u8) !void {
    var path_buf: sys.PathBuf = undefined;
    const text = try sys.readFileAlloc(gpa, try sys.pathZ(&path_buf, "{s}/hosts.json", .{data}), 8192);
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(want, parsed.value.object.get("hosts").?.array.items[0].object.get("remote_data_dir").?.string);
}

test "ravine server update moves no data, and registers the data directory it finds" {
    var tmp = try support.TmpDir.make("cmd-srv-found");
    defer tmp.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try tmp.sub(&data_buf, "data");
    try sys.mkdirPrivate(data);
    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try tmp.sub(&bundle_buf, "bundle");
    try sys.mkdirPrivate(bundle);
    for (io.server_setup.payload_files) |payload| try sys.writeFileAtomic(bundle, payload.name, "x");
    const add = try runProgram(&.{ "host", "add", "devbox", "me@gpu-box", "--remote-data", "/srv/old", "--data", data }, null);
    defer add.deinit();
    try add.expectCode(0);
    // An update gives the directory that is registered with `keep`, so that it takes the place of none.
    var ssh_buf: sys.PathBuf = undefined;
    const ssh = try io.remote.writeFakeSsh(tmp.path(), "ssh-found", std.fmt.comptimePrint(
        \\if [ "$1" != sh ]; then exit 1; fi
        \\case "$5 $6" in '/srv/old keep'|'/srv/ravine keep') ;; *) exit 1 ;; esac
        \\printf 'HOME=/home/me\nDATA=/srv/ravine\nRAVINE_OWN_DATA /srv/ravine\nRAVINE_SEEN yes|yes|yes|yes|ravine {s}, protocol 10|\nRAVINE_READY\n'
        \\while read -r line; do if [ "$line" = END ]; then break; fi; done
        \\printf 'RAVINE_STREAM\n'
        \\cat >/dev/null
        \\printf 'RAVINE_OK\n'
        \\exit 0
    , .{command.manifest.version}), &ssh_buf);
    for ([_][]const u8{ " Its data is in /srv/ravine, as before, and devbox is registered with that now.\n", "\n" }) |last| {
        const update = try runProgram(&.{ "server", "update", "devbox", "--bundle", bundle, "--data", data, "--ssh-path", ssh }, null);
        defer update.deinit();
        const done = "without stopping running computers.";
        const at = std.mem.indexOf(u8, update.out, done) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.startsWith(u8, update.out[at + done.len ..], last));
        try expectRegisteredData(data, "/srv/ravine");
    }
}

test "ravine server setup, update, and uninstall end-to-end with verified push, CA signing, and untouched data dir" {
    var tmp = try support.TmpDir.make("cmd-srv-e2e");
    defer tmp.remove();

    var mac_a_buf: sys.PathBuf = undefined;
    const mac_a = try tmp.sub(&mac_a_buf, "mac-a");
    try sys.mkdirPrivate(mac_a);
    var mac_b_buf: sys.PathBuf = undefined;
    const mac_b = try tmp.sub(&mac_b_buf, "mac-b");
    try sys.mkdirPrivate(mac_b);
    var srv_home_buf: sys.PathBuf = undefined;
    const srv_home = try tmp.sub(&srv_home_buf, "srv-home");
    try sys.mkdirPrivate(srv_home);
    var srv_data_buf: sys.PathBuf = undefined;
    const srv_data = try sys.pathZ(&srv_data_buf, "{s}/.local/share/ravine", .{srv_home});
    try sys.mkdirPrivate(try sys.pathZ(&mac_b_buf, "{s}/.local", .{srv_home}));
    try sys.mkdirPrivate(try sys.pathZ(&mac_b_buf, "{s}/.local/share", .{srv_home}));
    try sys.mkdirPrivate(srv_data);
    try sys.writeFileAtomic(srv_data, "sentinel", "keep-me\n");
    var fake_bin_buf: sys.PathBuf = undefined;
    const fake_bin = try tmp.sub(&fake_bin_buf, "fake-bin");
    try sys.mkdirPrivate(fake_bin);
    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try tmp.sub(&bundle_buf, "bundle");
    try sys.mkdirPrivate(bundle);

    // Bundle payloads: `ravine` invokes the real ravine binary so check/sign-key work end-to-end.
    // No engine runs behind it: what an install asks one is answered by the server's fake systemd.
    const wrapper_body = try std.fmt.allocPrint(gpa, "#!/bin/sh\nif [ \"$1\" = --host ]; then exec ask-engine; fi\nexec '{s}' \"$@\"\n", .{ravine_bin.path});
    defer gpa.free(wrapper_body);
    try sys.writeFileAtomic(bundle, "ravine", wrapper_body);
    try sys.writeFileAtomic(bundle, "ravine-engine", "\x7fELF_FAKE_ENGINE_PAYLOAD");
    try sys.writeFileAtomic(bundle, "ravine-helper", "ELF_FAKE_HELPER_PAYLOAD");
    try sys.writeFileAtomic(bundle, "libkrun.so", "ELF_FAKE_LIBKRUN_PAYLOAD");
    try sys.writeFileAtomic(bundle, "gvproxy", "ELF_FAKE_GVPROXY_PAYLOAD");
    try sys.writeFileAtomic(bundle, "vmlinux", "ELF_FAKE_VMLINUX_PAYLOAD");

    // Fake tools on server PATH: systemctl, uname (Linux x86_64), stat (btrfs CoW), loginctl, sha256sum.
    try io.server_setup.writeFakeSystemd(fake_bin, tmp.path());
    // A Mac has none, and nothing holds a lock here.
    const fl = try writeExe(fake_bin, "flock", "#!/bin/sh\nif [ \"$1\" = --help ]; then echo ' -w, --timeout <secs>'; exit; fi\nif [ -x /usr/bin/flock ]; then exec /usr/bin/flock \"$@\"; fi\n");
    defer gpa.free(fl);
    const un = try writeExe(fake_bin, "uname", "#!/bin/sh\nif [ \"$1\" = -s ]; then echo Linux; elif [ \"$1\" = -m ]; then echo x86_64; else echo 'Linux x86_64'; fi\n");
    defer gpa.free(un);
    const st = try writeExe(fake_bin, "stat", "#!/bin/sh\nif [ \"$1\" = -f ] && [ \"$2\" = -c ]; then echo btrfs; exit 0; fi\nexec /usr/bin/stat \"$@\"\n");
    defer gpa.free(st);
    const lc = try writeExe(fake_bin, "loginctl", "#!/bin/sh\necho yes\n");
    defer gpa.free(lc);
    const su = try writeExe(fake_bin, "sha256sum", "#!/bin/sh\nif [ -x /usr/bin/sha256sum ]; then exec /usr/bin/sha256sum \"$@\"; else exec /usr/bin/shasum -a 256 \"$@\"; fi\n");
    defer gpa.free(su);

    // Fake /dev/kvm readability check isn't present on macOS, so provide check output for Linux ready,
    // and execute install/uninstall scripts via real /bin/sh!
    const host_b64 = try makeEd25519Base64(0x55);
    defer gpa.free(host_b64);
    const listing_body = try std.fmt.allocPrint(gpa, "ravine-ssh-entries 1\n3 api ravine {s}\n", .{host_b64});
    defer gpa.free(listing_body);
    try sys.writeFileAtomic(srv_data, "listing", listing_body);
    var listing_path_buf: sys.PathBuf = undefined;
    const listing_path = try sys.pathZ(&listing_path_buf, "{s}/listing", .{srv_data});

    const ssh_body = try std.fmt.allocPrint(gpa,
        \\HOME='{0s}'
        \\PATH='{1s}:/usr/bin:/bin'
        \\export HOME PATH
        \\if [ "$1" = sh ] && [ "$2" = -s ]; then
        \\  if [ "$3" = "--" ]; then
        \\    shift
        \\    exec /bin/sh "$@"
        \\  fi
        \\  tmp=$(mktemp)
        \\  cat > "$tmp"
        \\  if grep -q 'RAVINE_CHECK_BEGIN' "$tmp"; then
        \\    rm -f "$tmp"
        \\    ravine_bin=""
        \\    ravine_ver=""
        \\    svc="no"
        \\    lib="no"
        \\    if [ -x "$HOME/.local/bin/ravine" ]; then
        \\      ravine_bin="$HOME/.local/bin/ravine"
        \\      ravine_ver=$("$ravine_bin" --version | head -n 1)
        \\      svc="yes"
        \\    fi
        \\    if [ -d "$HOME/.local/lib/ravine" ]; then lib="yes"; fi
        \\    printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=%s\ndata_dir=%s/.local/share/ravine\nkvm_state=ok\ncow_state=ok\ncow_detail=Btrfs\nlinger_state=on\nravine_path=%s\nravine_version=%s\nservice_active=%s\nlib_exists=%s\nRAVINE_CHECK_END\n' "$HOME" "$HOME" "$ravine_bin" "$ravine_ver" "$svc" "$lib"
        \\    exit 0
        \\  fi
        \\  exec /bin/sh "$tmp"
        \\fi
        \\if [ "$2" = server ] && [ "$3" = sign-key ]; then
        \\  exec '{2s}' server sign-key --data '{3s}'
        \\fi
        \\if [ "$2" = ssh-entries ]; then
        \\  cat '{4s}'
        \\  exit 0
        \\fi
        \\exit 2
    , .{ srv_home, fake_bin, ravine_bin.path, srv_data, listing_path });
    defer gpa.free(ssh_body);
    var ssh_buf: sys.PathBuf = undefined;
    const fake_ssh = try io.remote.writeFakeSsh(tmp.path(), "ssh", ssh_body, &ssh_buf);

    // 1. Tampered transfer (SHA-256 mismatch) refuses to install and names failed file.
    var tamper_bin_buf: sys.PathBuf = undefined;
    const tamper_bin = try tmp.sub(&tamper_bin_buf, "tamper-bin");
    try sys.mkdirPrivate(tamper_bin);
    const bad_sha = try writeExe(tamper_bin, "sha256sum", "#!/bin/sh\nif [ \"$1\" = \"ravine-helper\" ]; then echo 0000000000000000000000000000000000000000000000000000000000000000; exit 0; fi\nexec /usr/bin/shasum -a 256 \"$@\"\n");
    defer gpa.free(bad_sha);
    const tamper_ssh_body = try std.fmt.allocPrint(gpa,
        \\HOME='{0s}'
        \\PATH='{1s}:{2s}:/usr/bin:/bin'
        \\export HOME PATH
        \\if [ "$1" = sh ] && [ "$2" = -s ]; then
        \\  if [ "$3" = "--" ]; then
        \\    shift
        \\    exec /bin/sh "$@"
        \\  fi
        \\  cat > /dev/null
        \\  printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=%s\ndata_dir=%s/.local/share/ravine\nkvm_state=ok\ncow_state=ok\ncow_detail=Btrfs\nlinger_state=on\nravine_path=\nravine_version=\nservice_active=no\nlib_exists=no\nRAVINE_CHECK_END\n' "$HOME" "$HOME"
        \\  exit 0
        \\fi
        \\exit 2
    , .{ srv_home, tamper_bin, fake_bin });
    defer gpa.free(tamper_ssh_body);
    var tamper_ssh_buf: sys.PathBuf = undefined;
    const tamper_ssh = try io.remote.writeFakeSsh(tmp.path(), "ssh-tamper", tamper_ssh_body, &tamper_ssh_buf);
    const bad_inst = try runProgram(&.{ "server", "setup", "devbox", "me@gpu-box", "--bundle", bundle, "--data", mac_a, "--ssh-path", tamper_ssh }, null);
    defer bad_inst.deinit();
    try bad_inst.expectCode(2);
    try expectHolds(bad_inst.err, "ravine-helper");
    var lib_check_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&lib_check_buf, "{s}/.local/lib/ravine/{s}", .{ srv_home, command.manifest.version })));

    // 2. Fresh setup on Mac A: installs 3 fixed paths, signs Mac A key via server CA, writes CertificateFile.
    const setup_a = try runProgram(&.{ "server", "setup", "devbox", "me@gpu-box", "--bundle", bundle, "--data", mac_a, "--ssh-path", fake_ssh }, null);
    defer setup_a.deinit();
    try setup_a.expectCode(0);
    try expectHolds(setup_a.out, "Signed SSH key with server CA.");
    try expectHolds(setup_a.out, "On a Linux host, the host's root user can");
    _ = try sys.stat(try sys.pathZ(&lib_check_buf, "{s}/.local/lib/ravine/{s}/ravine-engine", .{ srv_home, command.manifest.version }));
    _ = try sys.stat(try sys.pathZ(&lib_check_buf, "{s}/.local/bin/ravine", .{srv_home}));
    _ = try sys.stat(try sys.pathZ(&lib_check_buf, "{s}/.config/systemd/user/ravine-engine.service", .{srv_home}));
    const cert_a = try sys.readFileAlloc(gpa, try sys.pathZ(&lib_check_buf, "{s}/ssh/remote/devbox/id_ed25519-cert.pub", .{mac_a}), 8192);
    defer gpa.free(cert_a);
    try testing.expect(std.mem.startsWith(u8, cert_a, "ssh-ed25519-cert-v01@openssh.com "));
    const remote_conf_a = try sys.readFileAlloc(gpa, try sys.pathZ(&lib_check_buf, "{s}/ssh/remote.conf", .{mac_a}), 16384);
    defer gpa.free(remote_conf_a);
    try expectHolds(remote_conf_a, "Host api.devbox\n");
    try expectHolds(remote_conf_a, "CertificateFile \"");
    try expectHolds(remote_conf_a, "/ssh/remote/devbox/id_ed25519-cert.pub\"");

    // 3. Second Mac (Mac B) onboarding: detects Ravine already installed, skips install, signs Mac B key with CA.
    const setup_b = try runProgram(&.{ "server", "setup", "devbox", "me@gpu-box", "--bundle", bundle, "--data", mac_b, "--ssh-path", fake_ssh }, null);
    defer setup_b.deinit();
    try setup_b.expectCode(0);
    try expectHolds(setup_b.out, "already runs Ravine");
    try expectHolds(setup_b.out, "Signed SSH key with server CA.");
    const remote_conf_b = try sys.readFileAlloc(gpa, try sys.pathZ(&lib_check_buf, "{s}/ssh/remote.conf", .{mac_b}), 16384);
    defer gpa.free(remote_conf_b);
    try expectHolds(remote_conf_b, "Host api.devbox\n");
    try expectHolds(remote_conf_b, "CertificateFile \"");

    // 4. Backward-compatible `ravine host list` alias and `ravine server list` both show devbox.
    const host_listed = try runProgram(&.{ "host", "list", "--data", mac_a }, null);
    defer host_listed.deinit();
    try host_listed.expectCode(0);
    try expectHolds(host_listed.out, "devbox");
    try expectHolds(host_listed.out, "me@gpu-box");

    // 5. In-place update succeeds without stopping computers.
    const upd = try runProgram(&.{ "server", "update", "devbox", "--bundle", bundle, "--data", mac_a, "--ssh-path", fake_ssh }, null);
    defer upd.deinit();
    try upd.expectCode(0);
    try expectHolds(upd.out, "Updated server devbox in place");

    // 6. Uninstall removes only the 3 fixed paths while keeping and naming the untouched data dir.
    const uninst = try runProgram(&.{ "server", "uninstall", "devbox", "--data", mac_a, "--ssh-path", fake_ssh }, null);
    defer uninst.deinit();
    try uninst.expectCode(0);
    try expectHolds(uninst.out, srv_data);
    try expectHolds(uninst.out, "Data directory kept untouched:");
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&lib_check_buf, "{s}/.local/lib/ravine", .{srv_home})));
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&lib_check_buf, "{s}/.local/bin/ravine", .{srv_home})));
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&lib_check_buf, "{s}/.config/systemd/user/ravine-engine.service", .{srv_home})));
    const kept = try sys.readFileAlloc(gpa, try sys.pathZ(&lib_check_buf, "{s}/sentinel", .{srv_data}), 1024);
    defer gpa.free(kept);
    try testing.expectEqualStrings("keep-me\n", kept);

    const after_list = try runProgram(&.{ "host", "list", "--data", mac_a }, null);
    defer after_list.deinit();
    try after_list.expectCode(0);
    try expectHolds(after_list.out, "No host is registered");

    // 7. Local uninstall via `ravine server uninstall --local` removes only 3 fixed paths under HOME.
    var local_home_buf: sys.PathBuf = undefined;
    const local_home = try tmp.sub(&local_home_buf, "local-home");
    try sys.mkdirPrivate(local_home);
    const local_sub = [_][]const u8{ ".local", ".local/bin", ".local/lib", ".local/lib/ravine", ".local/lib/ravine/" ++ command.manifest.version, ".local/share", ".local/share/ravine", ".config", ".config/systemd", ".config/systemd/user" };
    for (local_sub) |sub| {
        try sys.mkdirPrivate(try sys.pathZ(&lib_check_buf, "{s}/{s}", .{ local_home, sub }));
    }
    try sys.writeFileAtomic(try sys.pathZ(&lib_check_buf, "{s}/.local/lib/ravine/{s}", .{ local_home, command.manifest.version }), "ravine-engine", "bin");
    try sys.writeFileAtomic(try sys.pathZ(&lib_check_buf, "{s}/.config/systemd/user", .{local_home}), "ravine-engine.service", "[Unit]\n");
    try sys.writeFileAtomic(try sys.pathZ(&lib_check_buf, "{s}/.local/share/ravine", .{local_home}), "sentinel", "keep-local\n");
    var bin_link_buf: sys.PathBuf = undefined;
    const bin_link = try sys.pathZ(&bin_link_buf, "{s}/.local/bin/ravine", .{local_home});
    var bin_target_buf: sys.PathBuf = undefined;
    const bin_target = try sys.pathZ(&bin_target_buf, "{s}/.local/lib/ravine/{s}/ravine", .{ local_home, command.manifest.version });
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(bin_target.ptr, bin_link.ptr));

    const uninst_local = try runProgramWithHome(local_home, &.{ "server", "uninstall", "--local" });
    defer uninst_local.deinit();
    try uninst_local.expectCode(0);
    var local_data_buf: sys.PathBuf = undefined;
    const local_data = try sys.pathZ(&local_data_buf, "{s}/.local/share/ravine", .{local_home});
    try expectHolds(uninst_local.out, local_data);
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&lib_check_buf, "{s}/.local/lib/ravine", .{local_home})));
    try testing.expectError(error.NotFound, sys.stat(bin_link));
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&lib_check_buf, "{s}/.config/systemd/user/ravine-engine.service", .{local_home})));
    const kept_local = try sys.readFileAlloc(gpa, try sys.pathZ(&lib_check_buf, "{s}/sentinel", .{local_data}), 1024);
    defer gpa.free(kept_local);
    try testing.expectEqualStrings("keep-local\n", kept_local);
}

test "ravine ssh-install installs single ravine.conf Include and refuses symlinks while printing the Include line" {
    var tmp = try support.TmpDir.make("cmd-ssh-install");
    defer tmp.remove();

    var data_buf: sys.PathBuf = undefined;
    const data = try tmp.sub(&data_buf, "data");
    var ssh_dir_buf: sys.PathBuf = undefined;
    const ssh_dir = try tmp.sub(&ssh_dir_buf, "dot-ssh");
    try sys.mkdirPrivate(ssh_dir);
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/config", .{ssh_dir});

    const installed = try runProgram(&.{ "ssh-install", "--data", data, "--ssh-config", cfg }, null);
    defer installed.deinit();
    try installed.expectCode(0);
    var want_buf: [512]u8 = undefined;
    const want_line = try std.fmt.bufPrint(&want_buf, "Include \"{s}/ssh/ravine.conf\"\n", .{data});
    const cfg_text = try sys.readFileAlloc(gpa, cfg, 4096);
    defer gpa.free(cfg_text);
    try testing.expectEqualStrings(want_line, cfg_text);

    // Symlink config is refused with exit 1 and prints the single Include line.
    try sys.writeFileAtomic(ssh_dir, "real_config", "Host prod\n");
    var real_buf: sys.PathBuf = undefined;
    const real_cfg = try sys.pathZ(&real_buf, "{s}/real_config", .{ssh_dir});
    var link_buf: sys.PathBuf = undefined;
    const link_cfg = try sys.pathZ(&link_buf, "{s}/symlink_config", .{ssh_dir});
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(real_cfg.ptr, link_cfg.ptr));

    const refused = try runProgram(&.{ "ssh-install", "--data", data, "--ssh-config", link_cfg }, null);
    defer refused.deinit();
    try refused.expectCode(1);
    try testing.expectEqualStrings("", refused.out);
    try expectHolds(refused.err, "symlink");
    try expectHolds(refused.err, std.mem.trimEnd(u8, want_line, "\n"));
}

/// A line's fields after its kind, as the JSON object given.
const RawFields = struct {
    raw: []const u8,

    pub fn writeFields(self: RawFields, jw: *io.json.Stringify) io.json.Error!void {
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, self.raw, .{}) catch return error.WriteFailed;
        defer parsed.deinit();
        var it = parsed.value.object.iterator();
        while (it.next()) |kv| {
            try jw.objectField(kv.key_ptr.*);
            try jw.write(kv.value_ptr.*);
        }
    }
};

test "checkpoints diff says what the record is missing of its files, in its text and in its JSON" {
    var tmp = try support.TmpDir.make("command-diff-gaps");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    var drv = mock.driver();
    drv.supports_diff = true;
    const opts: @import("loop").Options = .{ .data = tmp.path(), .driver = drv, .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys };
    var history: api.HistoryId = undefined;
    {
        const r = try support.Running.start(gpa, opts);
        defer r.stop(gpa) catch {};
        const c = try client_mod.Client.open(gpa, tmp.path(), .{});
        defer c.close();
        _ = try c.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
        try support.waitIdle(tmp.path());
        _ = try c.call(&.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(1), .label = null } } });
        try support.waitIdle(tmp.path());
        history = c.history();
    }
    {
        // What a flood leaves: one file, and a count of the lines that found no room.
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "{s}/record/h{x:0>32}/c1", .{ tmp.path(), @backingInt(history) });
        var scope = try recorder.Scope.openWithSys(gpa, &support.no_flush_sys, dir, 1);
        defer scope.close();
        const t = scope.last_time_ns.?;
        const by_recorder: recorder.Source = .{ .outside_fact = .recorder };
        const by_tap: recorder.Source = .{ .outside_fact = .disk_tap };
        try scope.append(t, "mark", by_recorder, RawFields{ .raw = "{\"mark\":\"count_open\",\"count\":{\"id\":1,\"source\":{\"outside\":\"disk_tap\"}},\"process\":7,\"source_version\":1}" });
        try scope.append(t, "file_change", by_tap, RawFields{ .raw = "{\"count\":{\"id\":1,\"n\":1},\"op\":\"create\",\"path\":\"/a\",\"size\":3}" });
        try scope.append(t, "gap", by_recorder, RawFields{ .raw = "{\"count\":{\"id\":1},\"first\":2,\"missing\":1388}" });
        try scope.append(t, "mark", by_recorder, RawFields{ .raw = "{\"mark\":\"count_end\",\"count\":{\"id\":1,\"n\":1389}}" });
        try scope.commit();
    }
    const r = try support.Running.start(gpa, opts);
    defer r.stop(gpa) catch {};
    {
        const c = try client_mod.Client.open(gpa, tmp.path(), .{});
        defer c.close();
        for (0..2) |_| {
            _ = try c.call(&.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(1), .label = null } } });
            try support.waitIdle(tmp.path());
        }
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var manifest = try Manifest.load();
    defer manifest.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    const said = try live.text("checkpoints", "diff", &.{ "1", "1", "2" });
    try expectHolds(said, "/a");
    try expectHolds(said, "Gaps, what the record is missing: files that differ may not be listed.");
    try expectHolds(said, "\"missing\":1388");
    const lines = try live.lines("checkpoints", "diff", &.{ "1", "1", "2" });
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("gap", str(lines[0], "kind"));
    try expectHolds(str(lines[0], "text"), "\"missing\":1388");
    try testing.expectEqualStrings("/a", str(lines[1], "path"));
    // A span with no gap says none.
    try testing.expectEqualStrings("No file differs.\n", try live.text("checkpoints", "diff", &.{ "1", "2", "3" }));
    try testing.expectEqual(@as(usize, 0), (try live.lines("checkpoints", "diff", &.{ "1", "2", "3" })).len);
}

/// An engine on a mock driver with one limited computer, `api`, running.
const OneRunning = struct {
    tmp: support.TmpDir,
    mock: drivers.MockDriver = .{},
    export_text_max: usize = 64 << 20,
    r: *support.Running = undefined,

    fn start(self: *OneRunning, name: []const u8) !void {
        self.* = .{ .tmp = try support.TmpDir.make(name) };
        errdefer self.tmp.remove();
        self.r = try self.run();
        for ([_][]const []const u8{ &.{ "computers", "setup", "api", "limited" }, &.{ "computers", "start", "api" } }) |args| {
            const ran = try runIn(self.tmp.path(), args, .{});
            defer ran.deinit();
            try ran.expectCode(0);
            try support.waitIdle(self.tmp.path());
        }
    }

    fn run(self: *OneRunning) !*support.Running {
        return support.Running.start(gpa, .{
            .data = self.tmp.path(),
            .driver = self.mock.driver(),
            .clock_interval_ms = 3_600_000,
            .export_text_max = self.export_text_max,
            .ops = &support.no_flush_sys,
        });
    }

    /// Stops the engine, writes the lines `write` gives into the record of `api`, and starts it.
    fn withRecord(self: *OneRunning, write: *const fn (*recorder.Scope, i64) anyerror!void) !void {
        const history = h: {
            const cl = try client_mod.Client.open(gpa, self.tmp.path(), .{});
            defer cl.close();
            break :h cl.history();
        };
        try self.r.stop(gpa);
        {
            var dir_buf: sys.PathBuf = undefined;
            const dir = try sys.pathZ(&dir_buf, "{s}/record/h{x:0>32}/c1", .{ self.tmp.path(), @backingInt(history) });
            var scope = try recorder.Scope.openWithSys(gpa, &support.no_flush_sys, dir, 1);
            defer scope.close();
            try write(&scope, scope.last_time_ns.?);
            try scope.commit();
        }
        self.r = try self.run();
    }

    fn setMode(self: *OneRunning, mode: @FieldType(drivers.MockDriver, "mode")) void {
        self.mock.mutex.lock();
        defer self.mock.mutex.unlock();
        self.mock.mode = mode;
    }

    fn stop(self: *OneRunning) void {
        self.r.stop(gpa) catch {};
        self.tmp.remove();
    }
};

test "every held request is answered with the line and the revision list-asks prints, for one computer or for all" {
    var e: OneRunning = undefined;
    try e.start("cmd-asks-of-all");
    defer e.stop();
    const data = e.tmp.path();
    const helper_gen = gen: {
        const cl = try client_mod.Client.open(gpa, data, .{});
        defer cl.close();
        const view = (try cl.snapshot()).ok;
        defer gpa.destroy(view);
        break :gen view.computers.items[0].helper_gen;
    };
    // As many as one computer shows at once, of three.
    const held = @min(3, engine.core.limits.ask_lines_per_computer);
    const bytes = [_]u8{ 0xab, 0xcd, 0xef };
    const hosts = [_][]const u8{ "a.example", "b.example", "c.example" };
    for (bytes[0..held], hosts[0..held]) |byte, host| {
        const asked: [32]u8 = @splat(byte);
        try e.mock.observe(.{ .held = .{
            .computer = @fromBackingInt(1),
            .helper_gen = helper_gen,
            .fingerprint = asked,
            .host = try api.Host.init(host),
            .port = 0,
            .method = try api.RuleMethod.init("GET"),
            .path = try api.RulePath.init("/v1"),
            .body_sha256 = asked,
            .rule_version = 1,
        } });
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const t0 = try sys.tryAwakeNs();
    while (true) {
        const ran = try runIn(data, &.{ "network", "list-asks", "--json" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        if ((try jsonLines(arena, try arena.dupe(u8, ran.out)))[0].get("rows").?.array.items.len == held) break;
        if ((try sys.tryAwakeNs()) - t0 > 10 * std.time.ns_per_s) return error.Timeout;
        sys.sleepMs(5);
    }
    // The first line each time: the one whose own last change is the oldest.
    for ([_][]const []const u8{ &.{ "network", "list-asks", "--json" }, &.{ "network", "list-asks", "1", "--json" } }) |list| {
        const listed = try runIn(data, list, .{});
        defer listed.deinit();
        try listed.expectCode(0);
        const row = for ((try jsonLines(arena, try arena.dupe(u8, listed.out)))[0].get("rows").?.array.items) |v| {
            if (std.mem.eql(u8, str(v.object, "status"), "held")) break v.object;
        } else return error.NoHeldLine;
        var line_buf: [20]u8 = undefined;
        var revision_buf: [20]u8 = undefined;
        const ran = try runIn(data, &.{ "network", "answer-ask", "1", str(row, "fingerprint"), num(&line_buf, int(row, "line")), "allow_once", num(&revision_buf, int(row, "revision")) }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(data);
    }
}

test "secrets attach with --allow and --read does both beside another change of secrets, once the engine takes the attach" {
    for ([_][]const []const u8{ &.{ "secrets", "attach", "1", "api", "FIRST" }, &.{ "secrets", "delete", "1" } }) |before| {
        var e: OneRunning = undefined;
        try e.start("cmd-attach-beside");
        defer e.stop();
        const data = e.tmp.path();
        for ([_][]const u8{ "first", "second" }) |name| {
            var fds: [2]sys.Fd = undefined;
            try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
            defer sys.close(fds[0]);
            try sys.writeAll(fds[1], "tok_0123456789\n");
            sys.close(fds[1]);
            var host_buf: [32]u8 = undefined;
            const added = try runIn(data, &.{ "secrets", "add", name, "--host", try std.fmt.bufPrint(&host_buf, "{s}.example", .{name}), "--value-stdin" }, .{ .stdin = fds[0] });
            defer added.deinit();
            try added.expectCode(0);
        }
        try support.waitIdle(data);
        e.setMode(.hold);
        const other = try runIn(data, before, .{});
        defer other.deinit();
        try other.expectCode(0);
        // That change stays under way; the driver ends what comes after it.
        e.setMode(.complete);
        const ran = try runIn(data, &.{ "secrets", "attach", "2", "api", "SECOND", "--allow", "--read" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        const hosts = try runIn(data, &.{ "network", "list-hosts", "api", "--json" }, .{});
        defer hosts.deinit();
        try expectHolds(hosts.out, "\"allowed\":[\"second.example\"]");
        try expectHolds(hosts.out, "\"read\":[\"second.example\"]");
        // One the engine refuses changes no host.
        const again = try runIn(data, &.{ "secrets", "attach", "2", "api", "THIRD", "--allow", "--read" }, .{});
        defer again.deinit();
        try again.expectCode(1);
        _ = e.mock.release(.ok);
        try support.waitIdle(data);
    }
}

fn writeHosts65(scope: *recorder.Scope, t: i64) anyerror!void {
    for (0..65) |i| {
        var buf: [128]u8 = undefined;
        const raw = if (i == 64) "{\"host\":\"drop.example\",\"way\":\"passed\"}" else try std.fmt.bufPrint(&buf, "{{\"host\":\"h{d}.example\",\"way\":\"passed\"}}", .{i});
        try scope.append(t, "host_reached", .{ .outside_fact = .boundary }, RawFields{ .raw = raw });
    }
}

test "list-hosts says how many hosts it leaves out, and the command it gives names those that are not in it" {
    var e: OneRunning = undefined;
    try e.start("cmd-hosts-full");
    defer e.stop();
    const data = e.tmp.path();
    {
        const ran = try runIn(data, &.{ "network", "list-hosts", "api" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqualStrings("", ran.err);
    }
    try e.withRecord(writeHosts65);
    const text = try runIn(data, &.{ "network", "list-hosts", "api" }, .{});
    defer text.deinit();
    try text.expectCode(0);
    // The host named last is there, and the one named first is not.
    try expectHolds(text.out, "drop.example");
    try expectLacks(text.out, "h0.example");
    try expectHolds(text.err, "The last 64 hosts reached and 64 denied are listed: 1 and 0 from before them are left out.");
    try expectHolds(text.err, "ravine record query 1 --kind host-reached");
    const json = try runIn(data, &.{ "network", "list-hosts", "api", "--json" }, .{});
    defer json.deinit();
    try json.expectCode(0);
    try expectHolds(json.err, "\"warning\":\"hosts_left_out\"");
    const record = try runIn(data, &.{ "record", "query", "1", "--kind", "host-reached" }, .{});
    defer record.deinit();
    try record.expectCode(0);
    try expectHolds(record.out, "h0.example");
}

test "a wrong ravine recipe line is said as JSON wherever --json stands in it" {
    for ([_][]const []const u8{
        &.{ "recipe", "plan", "tools.toml", "--arch", "riscv", "--json" },
        &.{ "recipe", "plan", "tools.toml", "--json", "--arch", "riscv" },
        &.{ "recipe", "nonsense", "--json" },
        &.{ "--json", "recipe", "nonsense" },
    }) |args| {
        const ran = try runArgs(args, .{});
        defer ran.deinit();
        try ran.expectCode(2);
        try testing.expectEqualStrings("", ran.out);
        try testing.expect(std.mem.startsWith(u8, ran.err, "{"));
    }
    // A word after `--` or in a flag's value is no flag.
    for ([_][]const []const u8{
        &.{ "recipe", "nonsense", "--", "--json" },
        &.{ "recipe", "nonsense", "--data", "--json" },
    }) |args| {
        const ran = try runArgs(args, .{});
        defer ran.deinit();
        try ran.expectCode(2);
        try testing.expect(!std.mem.startsWith(u8, ran.err, "{"));
    }
}

test "a setup from a recipe stopped before the engine is asked makes no computer" {
    var data = try RecipeData.make("cmd-recipe-stopped");
    defer data.tmp.remove();
    _ = try data.keep("tools", recipe_source);
    var engine_at: StampingEngine = undefined;
    try engine_at.start(&data);
    defer engine_at.stop() catch {};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // As a signal leaves it when it comes while the disk just built is checked and flushed.
    const stop: std.atomic.Value(bool) = .init(true);
    const ran = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "tools" }, .{ .stop = &stop });
    defer ran.deinit();
    try expectHolds(ran.err, "cancelled");
    try testing.expect(ran.code != 0);
    try support.waitIdle(data.path());
    try testing.expectEqualStrings("", try computerNames(arena_state.allocator(), data.path()));
    // The name is free, and the disk is kept for the next one.
    const again = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "tools" }, .{});
    defer again.deinit();
    try again.expectCode(0);
    try expectHolds(again.out, "its disk is kept");
}

test "a setup from a recipe whose host cannot be allowed says so in JSON lines alone with --json" {
    var data = try RecipeData.make("cmd-recipe-host");
    defer data.tmp.remove();
    // The recipe takes a last label that begins with a digit, and the engine does not.
    const source = try std.mem.replaceOwned(u8, gpa, recipe_source, "\"github.com\"", "\"mirror.9z\"");
    defer gpa.free(source);
    _ = try data.keep("tools", source);
    var engine_at: StampingEngine = undefined;
    try engine_at.start(&data);
    defer engine_at.stop() catch {};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const ran = try runIn(data.path(), &.{ "computers", "setup", "web", "limited", "--recipe", "tools", "--json" }, .{});
    defer ran.deinit();
    try ran.expectCode(1);
    const said = try jsonLines(arena_state.allocator(), ran.err);
    try testing.expectEqual(@as(usize, 2), said.len);
    try testing.expectEqualStrings("host_not_allowed", str(said[0], "warning"));
    try testing.expectEqualStrings("mirror.9z", str(said[0], "host"));
    try testing.expectEqualStrings("invalid_host", str(said[1], "error"));
}

/// `computers setup --recipe` run on a thread of its own, while its engine ends.
const SetupAside = struct {
    data: []const u8,
    ran: anyerror!Ran = error.Timeout,

    fn run(self: *SetupAside) void {
        self.ran = runIn(self.data, &.{ "computers", "setup", "web", "limited", "--recipe", "tools" }, .{ .retries = 5 });
    }
};

test "a setup from a recipe whose engine ended unanswered says that the computer may lack the recipe" {
    var data = try RecipeData.make("cmd-recipe-died");
    defer data.tmp.remove();
    _ = try data.keep("tools", recipe_source);
    var base_buf: sys.PathBuf = undefined;
    const base = try data.base(&base_buf);
    // The engine keeps the setup in its log, and ends before it answers.
    const dying = try drivers.HelperDriver.init(gpa, .{ .data_dir = data.path(), .helper_bin = "/usr/bin/false", .base_disk_path = base, .start_timeout_ms = 2_000, .cmd_timeout_ms = 2_000, .poll_ms = 5, .workers = 2 });
    defer dying.deinit();
    const r = try support.Running.start(gpa, .{ .data = data.path(), .driver = dying.driver(), .clock_interval_ms = 3_600_000, .crash_after_flushes = 2, .ops = &support.no_flush_sys });
    var setup: SetupAside = .{ .data = data.path() };
    const t = try std.Thread.spawn(.{}, SetupAside.run, .{&setup});
    const crashed = r.waitCrash(gpa);
    t.join();
    const ran = try setup.ran;
    defer ran.deinit();
    try crashed;
    try ran.expectCode(2);
    try expectHolds(ran.err, "may be made from the base system and not from recipe tools: ravine computers drop web removes it.");
}

fn writeFiles20000(scope: *recorder.Scope, t: i64) anyerror!void {
    for (0..20_000) |i| {
        var buf: [400]u8 = undefined;
        const raw = try std.fmt.bufPrint(&buf, "{{\"op\":\"create\",\"path\":\"/home/dev/app/node_modules/{s}/f{d}.js\",\"size\":3}}", .{ repeat("package/", 16), i });
        try scope.append(t, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .raw = raw });
    }
}

test "an export too large to print is refused with the flag that writes it" {
    var e: OneRunning = undefined;
    try e.start("cmd-export-large");
    defer e.stop();
    e.export_text_max = 4 << 20;
    const data = e.tmp.path();
    try e.withRecord(writeFiles20000);
    {
        const ran = try runIn(data, &.{ "checkpoints", "create", "1" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(data);
    }
    const ran = try runIn(data, &.{ "receipts", "export", "1" }, .{});
    defer ran.deinit();
    try ran.expectCode(1);
    try expectHolds(ran.err, "source_full");
    try expectHolds(ran.err, "--dest-path");
    var dest_buf: sys.PathBuf = undefined;
    const dest = try sys.pathZ(&dest_buf, "{s}-export.md", .{data});
    defer _ = std.c.unlink(dest.ptr);
    const written = try runIn(data, &.{ "receipts", "export", "1", "--dest-path", dest }, .{});
    defer written.deinit();
    try written.expectCode(0);
    // `--llms` lists the refusal among the action's.
    for (table.specOf(.receipts_export).refusals) |code| {
        if (std.meta.eql(code, .source_full)) break;
    } else return error.RefusalNotListed;
}

test "secrets attach that went first says what the hosts still need when one is refused" {
    var e: OneRunning = undefined;
    try e.start("cmd-attach-left");
    defer e.stop();
    const data = e.tmp.path();
    for ([_][]const u8{ "first", "second" }) |name| {
        var fds: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer sys.close(fds[0]);
        try sys.writeAll(fds[1], "tok_0123456789\n");
        sys.close(fds[1]);
        var host_buf: [32]u8 = undefined;
        const added = try runIn(data, &.{ "secrets", "add", name, "--host", try std.fmt.bufPrint(&host_buf, "{s}.example", .{name}), "--value-stdin" }, .{ .stdin = fds[0] });
        defer added.deinit();
        try added.expectCode(0);
    }
    try support.waitIdle(data);
    e.setMode(.hold);
    for ([_][]const []const u8{ &.{ "secrets", "attach", "1", "api", "FIRST" }, &.{ "network", "allow-host", "api", "third.example" } }) |before| {
        const other = try runIn(data, before, .{});
        defer other.deinit();
        try other.expectCode(0);
    }
    // Both stay under way: the attach is sent first and taken, and its host is refused.
    e.setMode(.complete);
    const ran = try runIn(data, &.{ "secrets", "attach", "2", "api", "SECOND", "--allow", "--read" }, .{});
    defer ran.deinit();
    try ran.expectCode(1);
    try expectHolds(ran.out, "sees secret 2");
    try expectHolds(ran.err, "operation_under_way");
    try expectHolds(ran.err, "ravine network allow-host 1 second.example");
    try expectHolds(ran.err, "ravine network read-host 1 second.example");
    _ = e.mock.release(.ok);
    try support.waitIdle(data);
}

test "a secret's value that is not UTF-8 is refused with a word on it" {
    var e: OneRunning = undefined;
    try e.start("cmd-latin-1");
    defer e.stop();
    // One line of nine letters, the last of them as Latin-1 writes it.
    const ran = try runProgram(&.{ "--data", e.tmp.path(), "secrets", "add", "db", "--host", "db.example.com", "--value-stdin" }, "touchont\xe9");
    defer ran.deinit();
    try ran.expectCode(1);
    try expectHolds(ran.err, "invalid_input");
    try expectHolds(ran.err, "UTF-8");
    try expectLacks(ran.err, "touchont");
}

test "computers list gives a host's computer the name ssh reaches it by from this machine, whatever that host's own ssh settings leave it" {
    var fleet: Fleet = .{ .local = undefined, .remote = undefined };
    try fleet.start();
    var stopped = false;
    errdefer if (!stopped) fleet.stop() catch {};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Neither engine gives an alias: on both, the person's own settings hold a host of that name.
    for ([_][]const u8{ "prod", "prod.devbox" }) |name| (try fleet.ran(&.{ "computers", "setup", name, "limited" }, 0)).deinit();
    try support.waitIdle(fleet.local.path());
    try support.waitIdle(fleet.remote.path());
    const rows = try fleet.lines(arena, &.{ "computers", "list", "--json" });
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("local", str(rows[0], "host"));
    try testing.expectEqualStrings("", str(rows[0], "ssh_alias"));
    try testing.expectEqualStrings("devbox", str(rows[1], "host"));
    try testing.expectEqualStrings("prod.devbox", str(rows[1], "ssh_alias"));
    stopped = true;
    try fleet.stop();
}
