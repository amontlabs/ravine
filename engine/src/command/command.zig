//! `ravine`, the command on your Mac (`ravine-command`): every MVP feature, through the same Zig
//! client the Swift app links (`mvp-api-v2`, `engine-client`), as plain text for a person or,
//! with `--json`, one JSON object per line, each with `"v":10`.
//!
//! ```
//! ravine <group> <action> [arguments] [flags]
//! ```
//!
//! The data directory is `--data`, else `$RAVINE_DATA`, else `~/Library/Application Support/Ravine`
//! on a Mac and `$XDG_DATA_HOME/ravine` or `~/.local/share/ravine` on Linux, as for `ravine-engine`; a
//! variable set to nothing counts as not set. It exits 0 when done; 1 when the call is refused
//! with a named error, by the engine or before it is sent when the engine's validation refuses
//! its input whatever its state, or a check failed; 2 on wrong arguments or another failure; 3
//! when no engine answers; 4 when `engine follow`, stopped by a signal, may end inside a line it
//! was printing; 130 when Ctrl-C ends it before its answer, also while it waits for an import, whose
//! copy goes on in the engine. The root of the `command` module, and of the program `ravine`.
//!
//! An action is carried out by this machine's engine, or by the engine of a host the user
//! registered (`multi-host-fleet`): `--host <name>`, or a computer written `name.host`, sends it
//! there through `ravine engine relay` run on the host over ssh (`reaching-a-host`). Beside the
//! actions of the API, `ravine` has the commands of this machine's own setup, each in its file:
//! `proxy` and `ssh-install` for SSH, `host` for the hosts it reaches, `store` for a host's
//! store, and `engine relay`, `proxy-vm` and `ssh-entries`, which ssh runs on a host for another
//! machine.

const std = @import("std");
const io = @import("io");

pub const table = @import("table.zig");
pub const parse = @import("parse.zig");
pub const time = @import("time.zig");
pub const failure = @import("failure.zig");
pub const text = @import("text.zig");
pub const jsonl = @import("jsonl.zig");
pub const help = @import("help.zig");
pub const manifest = @import("manifest.zig");
pub const secret_input = @import("secret_input.zig");
pub const calls = @import("calls.zig");
pub const proxy = @import("proxy.zig");
pub const ssh_install = @import("ssh_install.zig");
pub const relay = @import("relay.zig");
pub const host = @import("host.zig");
pub const store = @import("store.zig");
pub const host_ssh = @import("host_ssh.zig");
pub const ssh_entries = @import("ssh_entries.zig");
pub const self_program = @import("self.zig");
pub const recipe = @import("recipe.zig");

const sys = io.sys;
const default_data = io.default_data;
const Failure = failure.Failure;
const Writer = std.Io.Writer;

pub const World = calls.World;

/// What a command stopped by Ctrl-C before its answer exits with, as a shell has it.
const interrupted_exit: u8 = 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.INT)));

/// Carries out one command line, without the program's name, and returns its exit code. A
/// failure is said on the world's standard error: in a sentence, or as one JSON line with
/// `--json`.
pub fn run(world: *const World, args: []const []const u8) u8 {
    const req = parse.parse(args);
    // `ravine proxy` is ssh's ProxyCommand: it speaks to ssh on standard output, and says its
    // failures as plain text for the terminal ssh was run in. So do the relays ssh runs on a
    // host, and the commands of this machine's hosts and store print plain text too.
    switch (req.what) {
        .proxy => |given| return proxy.run(world, req.data, given),
        .ssh_install => |given| return ssh_install.run(world, req.data, given),
        .relay => return relay.runEngine(world, req.data),
        .proxy_vm => |computer| return relay.runComputer(world, req.data, computer),
        .host => |given| return host.run(world, req.data, given),
        .store => |given| return store.run(world, req.data, given),
        .ssh_entries => return ssh_entries.run(world, req.data),
        .recipe, .run, .help, .version, .llms, .schema, .usage => {},
    }
    var failed = executeRaw(world, &req) catch |err| switch (err) {
        error.OutOfMemory => @as(?Failure, .out_of_memory),
        error.Interrupted => return interrupted_exit,
        error.Quit => return 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.QUIT))),
    };
    // What was printed goes out, every byte of it, before what went wrong is said.
    world.out.flush() catch |err| switch (err) {
        error.WriteFailed => if (failed == null) {
            failed = .output_failed;
        },
    };
    const action: ?table.Action = switch (req.what) {
        .run => |*parsed| parsed.action,
        .help, .version, .llms, .schema, .usage, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => null,
    };
    // What a refusal says to run is for the machine the action went to.
    const server = if (req.host) |name| (if (std.mem.eql(u8, name, io.hosts.local_name)) null else name) else null;
    return finish(world, req.json, action, .{ .server = server }, failed);
}

/// Carries out a command line read: null when it was done, else its failure. Running out of
/// memory is the only error, so that a test can fail every allocation it makes.
pub fn execute(world: *const World, req: *const parse.Request) error{OutOfMemory}!?Failure {
    return executeRaw(world, req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Interrupted, error.Quit => return .read_failed,
    };
}

fn executeRaw(world: *const World, req: *const parse.Request) error{ OutOfMemory, Interrupted, Quit }!?Failure {
    const out = world.out;
    switch (req.what) {
        .help => |scope| help.writeHelp(out, scope) catch |err| switch (err) {
            error.WriteFailed => return .output_failed,
        },
        .version => writeVersion(out, req.json) catch |err| switch (err) {
            error.WriteFailed => return .output_failed,
        },
        .llms => manifest.writeManifest(out) catch |err| switch (err) {
            error.WriteFailed => return .output_failed,
        },
        .schema => |scope| manifest.writeSchemas(out, scope) catch |err| switch (err) {
            error.WriteFailed => return .output_failed,
        },
        .usage => |u| return .{ .usage = u },
        // `run` carries it out before this is reached; a call of `execute` gets the usage.
        .proxy => return .{ .usage = .{ .scope = .{}, .problem = .proxy_usage } },
        .ssh_install => return .{ .usage = .{ .scope = .{}, .problem = .ssh_install_usage } },
        .relay => return .{ .usage = .{ .scope = .{}, .problem = .relay_usage } },
        .proxy_vm => return .{ .usage = .{ .scope = .{}, .problem = .proxy_vm_usage } },
        .host => return .{ .usage = .{ .scope = .{}, .problem = .host_usage } },
        .store => return .{ .usage = .{ .scope = .{}, .problem = .store_usage } },
        .ssh_entries => return .{ .usage = .{ .scope = .{}, .problem = .ssh_entries_usage } },
        .recipe => |given| return recipe.execute(world, req, given),
        .run => |*parsed| {
            var buf: sys.PathBuf = undefined;
            const found = req.data orelse default_data.defaultData(&buf, world.env, world.darwin) catch |err| switch (err) {
                error.NameTooLong => return .data_dir_too_long,
            };
            const data = found orelse return .no_data_dir;
            return calls.run(world, data, req.host, parsed, req.json);
        },
    }
    return null;
}

fn writeVersion(w: *Writer, json: bool) Writer.Error!void {
    const protocol = @import("engine").api.version;
    if (!json) return w.print("ravine {s}, protocol {d}\n", .{ manifest.version, protocol });
    var jw: io.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(io.json.form_version);
    try jw.objectField("program");
    try jw.write("ravine");
    try jw.objectField("version");
    try jw.write(manifest.version);
    try jw.objectField("protocol");
    try jw.write(protocol);
    try jw.endObject();
    try w.writeAll("\n");
}

/// Says the failure, if any, and gives the exit code.
fn finish(world: *const World, json: bool, action: ?table.Action, on: text.Machine, failed: ?Failure) u8 {
    const f = failed orelse {
        // What a command that was done still said on standard error, such as what a computer
        // still needs, goes out with it.
        world.err.flush() catch |err| switch (err) {
            // Standard error cannot be written: the command was done all the same.
            error.WriteFailed => {},
        };
        return 0;
    };
    report(world, json, action, on, f) catch |err| switch (err) {
        // Standard error cannot be written: the exit code alone says what happened.
        error.WriteFailed => {},
    };
    return @backingInt(failure.exitOf(f));
}

/// Says `f`, a failure of `action` when the command line named one, carried out on `on`.
fn writeMessage(w: *Writer, action: ?table.Action, on: text.Machine, f: *const Failure) Writer.Error!void {
    switch (f.*) {
        .usage => |*u| try help.writeProblem(w, u),
        .refused => |code| {
            try w.print("The engine refused the call: {s}. ", .{@tagName(code)});
            if (action) |a| try failure.writeRefusal(w, code, a, on) else try w.writeAll(failure.aboutCode(code));
        },
        .in_the_way => |*held| {
            try w.print("The engine refused the call: {s}. ", .{failure.nameOf(f.*)});
            try held.write(w);
        },
        .engine_unreachable, .version_unsupported, .unauthenticated, .outcome_unknown, .protocol_violation, .history_changed => try w.writeAll(failure.about(f.*)),
        .socket_path_too_long, .out_of_memory, .no_data_dir, .data_dir_too_long, .secret_value_empty => try w.writeAll(failure.about(f.*)),
        .secret_value_too_long, .secret_value_lines, .not_a_terminal, .read_failed, .output_failed, .clock_failed, .check_failed, .core_dumps_on => try w.writeAll(failure.about(f.*)),
        .manifest_refused => |*refused| {
            // The file, the line and what is wrong there say more than the reason's name, which
            // they hold too.
            if (refused.said_len != 0) return w.print("Nothing was imported, {s}. {s}", .{ @tagName(refused.refusal.code), refused.said() });
            const r = &refused.refusal;
            try w.print("The engine refused the manifest: {s}", .{@tagName(r.code)});
            if (r.reason.len > 0) try w.writeAll(", ");
            try text.writeEscaped(w, r.reason.slice());
            if (r.field.len > 0) try w.writeAll(" at ");
            try text.writeEscaped(w, r.field.slice());
            try w.print(". {s}", .{failure.aboutCode(r.code)});
        },
        .manifest_unreadable, .digest_not_given => try w.writeAll(failure.about(f.*)),
        .import_failed => |*line| try text.writeImportFailed(w, line),
        .unknown_host, .host_unreachable, .server_stopped, .hosts_unreadable, .path_on_another_host => try w.writeAll(failure.about(f.*)),
        .recipe => try w.writeAll(failure.about(f.*)),
    }
}

fn report(world: *const World, json: bool, action: ?table.Action, on: text.Machine, f: Failure) Writer.Error!void {
    const w = world.err;
    if (json) {
        var buf: [2048]u8 = undefined;
        var message: Writer = .fixed(&buf);
        writeMessage(&message, action, on, &f) catch |err| switch (err) {
            // A message longer than the buffer is cut.
            error.WriteFailed => {},
        };
        try jsonl.errorLine(w, failure.nameOf(f), failure.exitOf(f), message.buffered());
        return w.flush();
    }
    try w.writeAll("ravine: ");
    try writeMessage(w, action, on, &f);
    try w.writeAll("\n");
    switch (f) {
        // A refused input is no wrong command line: no usage is shown.
        .usage => |u| if (u.refusal() != null) {} else if (u.scope.action) |a| {
            try w.writeAll("Usage:\n");
            try help.writeUsageIndented(w, a, "  ");
            try w.print("Run ravine {s} {s} --help for its arguments and flags.\n", .{ @tagName(table.groupOf(a)), table.nameOf(a) });
        } else if (u.scope.recipe) {
            try w.writeAll("Run ravine recipe --help for its actions.\n");
        } else if (u.scope.group) |g| {
            try w.print("Run ravine {s} --help for its actions.\n", .{@tagName(g)});
        } else try w.writeAll("Run ravine --help for the groups.\n"),
        .refused, .in_the_way, .engine_unreachable, .version_unsupported, .unauthenticated, .outcome_unknown, .protocol_violation, .history_changed => {},
        .socket_path_too_long, .out_of_memory, .no_data_dir, .data_dir_too_long, .secret_value_empty => {},
        .secret_value_too_long, .secret_value_lines, .not_a_terminal, .read_failed, .output_failed, .clock_failed, .check_failed, .core_dumps_on => {},
        .manifest_refused, .manifest_unreadable, .digest_not_given, .import_failed => {},
        .unknown_host, .host_unreachable, .server_stopped, .hosts_unreadable, .path_on_another_host => {},
        .recipe => {},
    }
    try w.flush();
}

// ---------------------------------------------------------------------------------------------
// The program
// ---------------------------------------------------------------------------------------------

/// A writer to a descriptor of the process, through a buffer.
pub const FdWriter = struct {
    fd: sys.Fd,
    interface: Writer,
    /// Whether what was written so far ends inside a line.
    mid_line: bool = false,
    /// Whether this is standard output, whose cut line `onAlarm` reports in its exit code.
    is_out: bool = false,

    pub fn init(fd: sys.Fd, buffer: []u8) FdWriter {
        return .{ .fd = fd, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *FdWriter = @alignCast(@fieldParentPtr("interface", w));
        try self.put(w.buffer[0..w.end]);
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.put(bytes);
            n += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.put(pattern);
            n += pattern.len;
        }
        return n;
    }

    /// Writes `bytes`. Once a signal asked `engine follow` to stop, only the rest of a line
    /// already begun is written, so a program that reads the lines never gets half of one; a
    /// reader that does not read holds that write until `onAlarm` ends the process.
    fn put(self: *FdWriter, bytes: []const u8) Writer.Error!void {
        var rest = bytes;
        if (self.is_out and following.load(.acquire) and stop.load(.acquire)) {
            if (!self.mid_line) return;
            if (std.mem.indexOfScalar(u8, rest, '\n')) |end| rest = rest[0 .. end + 1];
        }
        if (rest.len == 0) return;
        // While the write is held, the output ends inside a line: `onAlarm` may end the process
        // there.
        if (self.is_out) out_line_open.store(true, .release);
        sys.writeAll(self.fd, rest) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
        };
        self.mid_line = rest[rest.len - 1] != '\n';
        if (self.is_out) out_line_open.store(self.mid_line, .release);
    }
};

/// Set by a signal while `engine follow` runs, which then stops.
var stop: std.atomic.Value(bool) = .init(false);
var following: std.atomic.Value(bool) = .init(false);
/// Set beside `following` while an import is waited for.
var copy_awaited: std.atomic.Value(bool) = .init(false);
var building_recipe: std.atomic.Value(bool) = .init(false);
/// Whether standard output may end inside a line: a write of it is held, or what was written
/// ends inside one.
var out_line_open: std.atomic.Value(bool) = .init(false);
/// The connection `engine follow` waits on, shut by a signal to wake it at once.
var follow_fd: std.atomic.Value(sys.Fd) = .init(-1);
/// How long `engine follow` may take to end after a signal: to finish the line it was printing,
/// and to look at `stop`. A reader that does not read would hold it in its write for ever.
const stop_grace_s = 1;

/// SIGINT, SIGTERM, SIGHUP and SIGQUIT. A prompt that changed the terminal puts it back first,
/// throwing away what was typed: no part of a secret's value is left for the shell. `engine
/// follow` then finishes the line it was printing and stops at its next look, with 0, and
/// `onAlarm` ends it after `stop_grace_s` if anything holds it, with 4 when that may cut a line;
/// the wait for an import stops the same way, with 130; a recipe build stops after it has ended its
/// helper. Other commands end at once.
fn onSignal(sig: std.posix.SIG) callconv(.c) void {
    secret_input.restoreEcho();
    if (following.load(.acquire)) {
        if (!stop.swap(true, .acq_rel)) _ = std.c.alarm(stop_grace_s);
        const fd = follow_fd.load(.acquire);
        if (fd >= 0) _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
        return;
    }
    if (building_recipe.load(.acquire)) {
        stop.store(true, .release);
        return;
    }
    std.c._exit(128 + @as(c_int, @intCast(@backingInt(sig))));
}

/// SIGALRM, armed only by a signal that stopped `engine follow`: what still holds it, a write to a
/// reader that does not read, ends here. With 0 as a stop does when every line printed is
/// whole; with `cut_line` (4) when the output may end inside a line, so a program that reads
/// the lines knows to drop a last one with no newline. A held write may have sent any part of
/// its bytes, so one under way counts as a cut line. A wait for an import has no answer yet: it
/// ends with 130, whatever holds it.
fn onAlarm(_: std.posix.SIG) callconv(.c) void {
    secret_input.restoreEcho();
    std.c._exit(alarmExit(out_line_open.load(.acquire), copy_awaited.load(.acquire)));
}

/// The exit code of `engine follow`, or of the wait for an import, ended by `onAlarm`.
fn alarmExit(line_open: bool, for_copy: bool) c_int {
    if (for_copy) return interrupted_exit;
    return @backingInt(if (line_open) table.Exit.cut_line else table.Exit.done);
}

/// SIGPIPE: restores a prompt's terminal and ends the command silently (141), even while
/// `engine follow` runs. While a recipe build runs, sets `stop` so the build cleans up its
/// helper instead of exiting immediately and orphaning the build VM.
fn onPipe(_: std.posix.SIG) callconv(.c) void {
    secret_input.restoreEcho();
    if (building_recipe.load(.acquire)) {
        stop.store(true, .release);
        return;
    }
    std.c._exit(128 + @as(c_int, @intCast(@backingInt(std.posix.SIG.PIPE))));
}

/// Whether `--json` is among the process's arguments, read without allocating: for a failure
/// said before the command line is read.
fn jsonAsked(args: std.process.Args) bool {
    var it = args.iterate();
    _ = it.next();
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "--json")) return true;
    }
    return false;
}

/// Says `f` on standard error before the command line is read, as one JSON line when `json` is
/// set, and gives its exit code.
fn failEarlyLine(err_w: *Writer, json: bool, f: Failure) u8 {
    say: {
        if (json) {
            jsonl.errorLine(err_w, failure.nameOf(f), failure.exitOf(f), failure.about(f)) catch break :say;
        } else {
            err_w.print("ravine: {s}\n", .{failure.about(f)}) catch break :say;
        }
        err_w.flush() catch break :say;
    }
    return @backingInt(failure.exitOf(f));
}

fn failEarly(err_w: *Writer, args: std.process.Args, f: Failure) u8 {
    return failEarlyLine(err_w, jsonAsked(args), f);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    // No core file, before anything is read: a secret's value is read into this process.
    const hardened = if (sys.disableCoreDumps()) |_| true else |err| switch (err) {
        error.LimitFailed => false,
    };
    // Each of the six signals is held off while the handler of another runs: a second signal
    // never cuts into the first one's putting the terminal back. SIGPIPE is among them so a
    // closed pipe ends the command silently (141) after restoring a prompt's terminal; the
    // engine's own socket uses SO_NOSIGPIPE / MSG_NOSIGNAL and never raises SIGPIPE. SIGALRM is
    // armed only once a signal stopped `engine follow`.
    const signals = [_]std.posix.SIG{ .INT, .TERM, .HUP, .QUIT };
    var mask = std.posix.sigemptyset();
    for (signals) |sig| std.posix.sigaddset(&mask, sig);
    std.posix.sigaddset(&mask, .PIPE);
    std.posix.sigaddset(&mask, .ALRM);
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = mask,
        .flags = 0,
    };
    for (signals) |sig| std.posix.sigaction(sig, &act, null);
    var pipe_act: std.posix.Sigaction = .{
        .handler = .{ .handler = onPipe },
        .mask = mask,
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &pipe_act, null);
    var alarm_act: std.posix.Sigaction = .{
        .handler = .{ .handler = onAlarm },
        .mask = mask,
        .flags = 0,
    };
    std.posix.sigaction(.ALRM, &alarm_act, null);
    // A standard descriptor left closed is opened on /dev/null, before anything else opens one:
    // else the engine's socket could take its number, and be read as standard input.
    sys.openStandardFds() catch return 2;
    const gpa = std.heap.c_allocator;
    var err_buf: [4096]u8 = undefined;
    var err_w: FdWriter = .init(std.c.STDERR_FILENO, &err_buf);
    var out_buf: [16384]u8 = undefined;
    var out_w: FdWriter = .init(std.c.STDOUT_FILENO, &out_buf);
    out_w.is_out = true;

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    var it = init.args.iterate();
    _ = it.next();
    if (!hardened) return failEarly(&err_w.interface, init.args, .core_dumps_on);
    while (it.next()) |a| args.append(gpa, a) catch |err| switch (err) {
        error.OutOfMemory => return failEarly(&err_w.interface, init.args, .out_of_memory),
    };

    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd: ?[]const u8 = if (std.c.getcwd(&cwd_buf, cwd_buf.len)) |p| std.mem.sliceTo(p, 0) else null;

    const world: World = .{
        .gpa = gpa,
        .out = &out_w.interface,
        .err = &err_w.interface,
        .env = default_data.Env.process,
        .stdin = std.c.STDIN_FILENO,
        .cwd = cwd,
        .stop = &stop,
        .building_recipe = &building_recipe,
        .following = &following,
        .copy_awaited = &copy_awaited,
        .follow_fd = &follow_fd,
        .width = if (sys.terminalColumns(std.c.STDOUT_FILENO)) |cols| @max(cols, text.width_min) else 100,
    };
    return run(&world, args.items);
}

test "engine follow ended while its output is inside a line exits 4, else 0" {
    try std.testing.expectEqual(@as(c_int, 4), alarmExit(true, false));
    try std.testing.expectEqual(@as(c_int, 0), alarmExit(false, false));
    // The wait for an import that Ctrl-C ended is never taken for a copy that is done.
    for ([_]bool{ false, true }) |line_open| try std.testing.expectEqual(@as(c_int, 130), alarmExit(line_open, true));
}

test "FdWriter suppresses new lines on stop only for stdout while following, never stderr" {
    const testing = std.testing;
    var fds: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer sys.close(fds[0]);
    defer sys.close(fds[1]);

    const prev_stop = stop.swap(true, .acq_rel);
    const prev_following = following.swap(false, .acq_rel);
    defer {
        stop.store(prev_stop, .release);
        following.store(prev_following, .release);
    }

    // With stop=true and following=false, both stderr and stdout still write normally.
    var err_buf: [64]u8 = undefined;
    var err_w: FdWriter = .init(fds[1], &err_buf);
    try err_w.interface.writeAll("cancelled\n");
    try err_w.interface.flush();

    var out_buf: [64]u8 = undefined;
    var out_w: FdWriter = .init(fds[1], &out_buf);
    out_w.is_out = true;
    try out_w.interface.writeAll("non-follow\n");
    try out_w.interface.flush();

    // With stop=true and following=true, stderr still writes while stdout drops new lines.
    following.store(true, .release);
    try err_w.interface.writeAll("err-while-follow\n");
    try err_w.interface.flush();
    try out_w.interface.writeAll("dropped\n");
    try out_w.interface.flush();

    var got: [128]u8 = undefined;
    const n = try sys.readSome(fds[0], &got);
    try testing.expectEqualStrings("cancelled\nnon-follow\nerr-while-follow\n", got[0..n]);
}

test "early failures before argument parsing exit 2 in text and JSON" {
    const testing = std.testing;
    for ([_]Failure{ .core_dumps_on, .out_of_memory }) |f| {
        var text_buf: [512]u8 = undefined;
        var text_w: Writer = .fixed(&text_buf);
        try testing.expectEqual(@as(u8, 2), failEarlyLine(&text_w, false, f));
        try testing.expect(std.mem.startsWith(u8, text_w.buffered(), "ravine: "));
        try testing.expect(std.mem.indexOf(u8, text_w.buffered(), failure.about(f)) != null);

        var json_buf: [512]u8 = undefined;
        var json_w: Writer = .fixed(&json_buf);
        try testing.expectEqual(@as(u8, 2), failEarlyLine(&json_w, true, f));
        var want_buf: [128]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "\"error\":\"{s}\",\"exit\":2", .{failure.nameOf(f)});
        try testing.expect(std.mem.indexOf(u8, json_w.buffered(), want) != null);
    }
}

test "onPipe sets stop instead of exiting 141 while building_recipe is active" {
    const testing = std.testing;
    const runChild = struct {
        fn go(is_building: bool) !u8 {
            const pid = std.c.fork();
            if (pid < 0) return error.ForkFailed;
            if (pid == 0) {
                building_recipe.store(is_building, .release);
                stop.store(false, .release);
                onPipe(.PIPE);
                // Reached only when onPipe returned instead of calling _exit(141).
                std.c._exit(if (stop.load(.acquire)) 0 else 2);
            }
            var status: c_int = 0;
            while (std.c.waitpid(pid, &status, 0) < 0) {
                if (std.c.errno(@as(c_int, -1)) != .INTR) return error.WaitFailed;
            }
            const ustatus: u32 = @bitCast(status);
            try testing.expect(std.c.W.IFEXITED(ustatus));
            return std.c.W.EXITSTATUS(ustatus);
        }
    }.go;

    // While a recipe build is running, SIGPIPE sets stop=true and returns so cleanup runs.
    try testing.expectEqual(@as(u8, 0), try runChild(true));
    // Contrast: outside a recipe build, SIGPIPE exits immediately with 141 (128 + SIGPIPE).
    try testing.expectEqual(@as(u8, 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.PIPE)))), try runChild(false));
}

test "main exits 2 when a closed standard fd cannot be reopened on /dev/null" {
    const testing = std.testing;
    const c = std.c;
    const pid = c.fork();
    try testing.expect(pid >= 0);
    if (pid == 0) {
        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR });
        if (devnull < 0) c._exit(109);
        _ = c.dup2(devnull, c.STDIN_FILENO);
        _ = c.dup2(devnull, c.STDOUT_FILENO);
        var fd: c_int = 3;
        while (fd < 64) : (fd += 1) _ = c.close(fd);
        _ = c.close(c.STDERR_FILENO);
        var limit: c.rlimit = undefined;
        if (c.getrlimit(.NOFILE, &limit) != 0) c._exit(110);
        limit.cur = 2;
        if (c.setrlimit(.NOFILE, &limit) != 0) c._exit(111);
        const argv = [_][*:0]const u8{ "ravine", "--version" };
        c._exit(main(.{ .environ = .empty, .args = .{ .vector = &argv } }));
    }
    var status: c_int = 0;
    while (true) {
        const waited = c.waitpid(pid, &status, 0);
        if (waited < 0 and c.errno(waited) == .INTR) continue;
        try testing.expectEqual(pid, waited);
        break;
    }
    const raw: u32 = @bitCast(status);
    try testing.expect(c.W.IFEXITED(raw));
    try testing.expectEqual(@as(u8, 2), @as(u8, @intCast(c.W.EXITSTATUS(raw))));
}

test {
    _ = table;
    _ = parse;
    _ = time;
    _ = failure;
    _ = text;
    _ = jsonl;
    _ = help;
    _ = manifest;
    _ = secret_input;
    _ = calls;
    _ = proxy;
    _ = ssh_install;
    _ = relay;
    _ = host;
    _ = store;
    _ = host_ssh;
    _ = ssh_entries;
    _ = self_program;
    _ = recipe;
}
