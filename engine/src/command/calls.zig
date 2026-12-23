//! Carries out each action through the Zig client (`engine-client`, as `role = .command`): it
//! builds the protocol's call from what the command line gave, reads every page of an answer
//! through the same readers as the C interface, and prints what comes back, for a person or as
//! JSON lines. A read goes through a `ReadClient`, which opens no session, and a mutating call
//! through a `Client`, which opens one: reading takes none of the sessions the engine holds.
//!
//! Most calls are built from the table (`table.zig`) by name when the command compiles: each
//! field of the call's payload takes the parameter of the same name, `X_ns` the time `X`, and a
//! page's cursor `after` starts at null. A field and its parameter that do not agree, or a
//! parameter that fills no field, does not compile. The actions whose call is more than its
//! parameters are written by hand.
//!
//! The engine is this machine's, or the one of a registered host the command line names
//! (`multi-host-fleet`): then every connection goes through `ravine engine relay` run there
//! over ssh, and the action is carried out there as it would be here. A computer named, not
//! numbered, is looked up in the list of the engine the action goes to. `computers list` with
//! no host named reads every engine, this machine's and each host's.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const client_mod = @import("client");
const eventCase = client_mod.eventCase;
const extensions = @import("extensions");
const table = @import("table.zig");
const parse = @import("parse.zig");
const text = @import("text.zig");
const jsonl = @import("jsonl.zig");
const secret_input = @import("secret_input.zig");
const failure = @import("failure.zig");
const recipe = @import("recipe.zig");
const recipes = @import("recipes");
const ssh = @import("ssh");

const api = engine.api;
const sys = io.sys;
const fleet = io.hosts;
const Action = table.Action;
const Param = table.Param;
const Parsed = parse.Parsed;
const Failure = failure.Failure;
const Client = client_mod.Client;
const ReadClient = client_mod.ReadClient;
const Follower = client_mod.Follower;
const Projection = engine.core.projection.Projection;
const Writer = std.Io.Writer;

/// How long a command waits for a server that `ravine` runs a command on over ssh, step by step.
/// What the server prints renews none of these: a server that stays connected and never ends is
/// left, whether it is silent or talks on. The limits of an install (`io.server_setup`) are the
/// same.
pub const ServerLimits = struct {
    /// For an answer it only has to look up; null for the connection's own time and 20 s.
    ready_ms: ?u32 = null,
    /// For it to take more of what it is sent.
    stall_ms: u32 = 60 * 1000,
    /// For work whose steps are each short, such as growing a store.
    finish_ms: u32 = 300 * 1000,
    /// For a recipe's disk: it may wait for another build of it, then build it, and says nothing
    /// until it is done, so the wait is as long as an honest server's can be.
    build_ms: u32 = build_defaults.lock_wait_ms + build_defaults.build_timeout_ms + 300 * 1000,
    /// For a sign of life while it works, over a connection the user shares: ssh asks for none there.
    pulse: io.remote.Pulse.Times = .{},

    const build_defaults = struct {
        const lock_wait_ms = std.meta.fieldInfo(recipes.builder.Config, .lock_wait_ms).attrs.defaultValue(u32).?;
        const build_timeout_ms = std.meta.fieldInfo(recipes.builder.Config, .build_timeout_ms).attrs.defaultValue(u32).?;
    };

    pub fn ready(self: *const ServerLimits, connect_timeout_s: u16) u32 {
        return self.ready_ms orelse (@as(u32, connect_timeout_s) + 20) * 1000;
    }
};

/// What a run of the command is given by the process it runs in, or by a test.
pub const World = struct {
    gpa: std.mem.Allocator,
    out: *Writer,
    err: *Writer,
    env: io.default_data.Env,
    darwin: bool = sys.is_darwin,
    /// Where `--value-stdin` reads, and where a secret's value is typed.
    stdin: sys.Fd = 0,
    /// Standard output as a descriptor, for the commands that carry a connection on it and
    /// print nothing: `engine relay`, `proxy-vm` and `proxy`.
    stdout: sys.Fd = 1,
    /// The current directory, which a relative `--dest-path` is taken from.
    cwd: ?[]const u8 = null,
    /// Set when the process is asked to stop: `engine follow` ends at its next look.
    stop: ?*const std.atomic.Value(bool) = null,
    /// Set while a local recipe build owns a helper, so a signal lets it clean up.
    building_recipe: ?*std.atomic.Value(bool) = null,
    /// Set while `engine follow` runs, or an import is waited for, so that a signal asks it to
    /// stop rather than ending the process at once.
    following: ?*std.atomic.Value(bool) = null,
    /// Set while an import is waited for: a signal then ends the command before its answer.
    copy_awaited: ?*std.atomic.Value(bool) = null,
    /// How the client connects, and how long it tries again.
    client: client_mod.Options = .{ .role = .command },
    /// How long a command waits for a server it runs a command on over ssh.
    server_limits: ServerLimits = .{},
    /// How many times `engine follow` tries again, 100 ms apart, when the engine went away.
    follow_retries: u32 = 50,
    /// The columns a row of a record line, or of a receipt, takes at most.
    width: u16 = 100,
    /// The connection `engine follow` waits on, which a signal shuts to wake it; -1 when none.
    follow_fd: ?*std.atomic.Value(sys.Fd) = null,
};

/// Every way carrying out an action can fail before it has an answer to print.
const RunError = client_mod.Error || Writer.Error || error{ Interrupted, Quit };

/// The connections of one run, each opened when the action needs it: a read client for a read,
/// a client with a session for a mutating call.
const Session = struct {
    world: *const World,
    /// This machine's data directory, which holds the list of hosts.
    data: []const u8,
    /// Where the engine the action goes to is.
    target: client_mod.Target,
    /// The registered host that engine is on; null for this machine's.
    host: ?[]const u8 = null,
    /// Whether the command line named no host at all: `computers list` then reads every one.
    every_host: bool = false,
    json: bool,
    reader: ?*ReadClient = null,
    caller: ?*Client = null,

    /// The machine whose engine the session is with.
    fn machine(self: *const Session) text.Machine {
        return .{ .server = self.host };
    }

    /// How the session's clients connect.
    fn options(self: *const Session) client_mod.Options {
        return optionsFor(self.world, self.host != null);
    }

    fn reads(self: *Session) client_mod.Error!*ReadClient {
        if (self.reader) |r| return r;
        const r = try ReadClient.openAt(self.world.gpa, self.target, self.options());
        self.reader = r;
        return r;
    }

    fn calls(self: *Session) client_mod.Error!*Client {
        if (self.caller) |c| return c;
        const c = try Client.openAt(self.world.gpa, self.target, self.options());
        self.caller = c;
        return c;
    }

    fn follows(self: *const Session) client_mod.Error!*Follower {
        return Follower.openAt(self.world.gpa, self.target, self.options());
    }

    fn deinit(self: *Session) void {
        if (self.reader) |r| r.close();
        if (self.caller) |c| c.close();
    }
};

/// Mutex-protected allocator wrapper so bounded worker threads in `fanOut` stay thread-safe even
/// when tests pass a non-thread-safe `FailingAllocator`.
pub const LockedAllocator = struct {
    child: std.mem.Allocator,
    mutex: sys.Mutex = .{},

    pub fn allocator(self: *LockedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn of(ctx: *anyopaque) *LockedAllocator {
        return @ptrCast(@alignCast(ctx));
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// Runs `work(ctx, idx)` for `idx` in `0..count` across up to 8 bounded worker threads (inline
/// when `count <= 1`, degrading cleanly if spawning fails). Callers store per-index outputs so
/// deterministic output order is preserved.
pub fn fanOut(count: usize, ctx: anytype, comptime work: fn (@TypeOf(ctx), usize) void) void {
    if (count <= 1) {
        if (count == 1) work(ctx, 0);
        return;
    }
    const max_workers = 8;
    const worker_count = @min(count, max_workers);
    var next: std.atomic.Value(usize) = .init(0);
    const Ctx = @TypeOf(ctx);
    const Runner = struct {
        ctx: Ctx,
        count: usize,
        next: *std.atomic.Value(usize),

        fn go(self: *@This()) void {
            while (true) {
                const idx = self.next.fetchAdd(1, .monotonic);
                if (idx >= self.count) return;
                work(self.ctx, idx);
            }
        }
    };
    var runner: Runner = .{ .ctx = ctx, .count = count, .next = &next };
    var threads: [max_workers - 1]std.Thread = undefined;
    var spawned: usize = 0;
    while (spawned < worker_count - 1) {
        threads[spawned] = std.Thread.spawn(.{}, Runner.go, .{&runner}) catch break;
        spawned += 1;
    }
    runner.go();
    for (threads[0..spawned]) |t| t.join();
}

/// Prints on `out` what a program run on another machine prints on `fd`, as it comes and to its
/// end, with nothing a terminal would read as more than text (`text.writeLines`). False when
/// `out` could not be written: `fd` is read to its end all the same, so that the program there is
/// not stopped half way. Past `deadline` nothing more is read, whatever it still prints.
pub fn passOn(out: *Writer, fd: sys.Fd, form: text.Lines, deadline: io.socket.Deadline) error{ ReadFailed, TimedOut }!bool {
    var buf: [4096]u8 = undefined;
    var held: usize = 0;
    var wrote = true;
    while (true) {
        const left_ms = deadline.remainingMs() catch return error.TimedOut;
        if (left_ms == 0) return error.TimedOut;
        const comes = io.socket.pollReadable(fd, left_ms) catch return error.ReadFailed;
        if (!comes) return error.TimedOut;
        const got = try sys.readSome(fd, buf[held..]);
        const bytes = buf[0 .. held + got];
        // A character whose bytes have not all come waits for the rest, but at the end.
        held = if (got == 0) 0 else text.unfinished(bytes);
        const whole = bytes[0 .. bytes.len - held];
        if (wrote) wrote = printed: {
            text.writeLines(out, whole, form) catch |err| switch (err) {
                error.WriteFailed => break :printed false,
            };
            out.flush() catch |err| switch (err) {
                error.WriteFailed => break :printed false,
            };
            break :printed true;
        };
        if (got == 0) return wrote;
        std.mem.copyForwards(u8, buf[0..held], bytes[whole.len..]);
    }
}

/// The end of a wait of `ms` from now: at once when the clock cannot be read, so that no wait is
/// without an end.
pub fn within(ms: u32) io.socket.Deadline {
    return io.socket.Deadline.afterMs(ms) catch .{ .end_ns = 0 };
}

/// Prints `prefix: message\n` to standard error, flushes, and returns `exit` as a process code.
pub fn failMsg(world: *const World, prefix: []const u8, message: []const u8, exit: table.Exit) u8 {
    say: {
        world.err.print("{s}: {s}\n", .{ prefix, message }) catch break :say;
        world.err.flush() catch break :say;
    }
    return @backingInt(exit);
}

/// Resolves `--data` or the platform default data directory; reports on stderr and returns null
/// if missing or too long.
pub fn resolveDataDir(world: *const World, data_arg: ?[]const u8, buf: *sys.PathBuf, prefix: []const u8) ?[]const u8 {
    if (data_arg) |d| return d;
    const found = io.default_data.defaultData(buf, world.env, world.darwin) catch |err| switch (err) {
        error.NameTooLong => {
            _ = failMsg(world, prefix, "the default data directory's path is too long: give --data.", .failed);
            return null;
        },
    };
    return found orelse {
        _ = failMsg(world, prefix, "no data directory: give --data, or set RAVINE_DATA or HOME.", .failed);
        return null;
    };
}

/// How many times a connection to another machine is made again after it drops: each try is an
/// ssh session, which takes as long as the machine takes to answer or not to.
const remote_retries = 2;

/// How a client of this run connects: as the world says, and for an engine of another machine
/// with fewer tries.
pub fn optionsFor(world: *const World, remote: bool) client_mod.Options {
    var opts = world.client;
    if (remote) opts.retries = @min(opts.retries, remote_retries);
    return opts;
}

/// The list of hosts of the data directory `data`, or the failure that it does not read.
pub fn loadHosts(gpa: std.mem.Allocator, data: []const u8) error{OutOfMemory}!union(enum) { ok: fleet.Registry, failed: Failure } {
    const reg = fleet.Registry.load(gpa, data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Damaged, error.ReadFailed, error.NameTooLong => return .{ .failed = .hosts_unreadable },
    };
    return .{ .ok = reg };
}

/// Where the engine of the registered host `h` is.
pub fn targetOf(h: *const fleet.Host) client_mod.Target {
    return .{ .ssh = .{ .target = h.ssh_target, .remote_data = h.remote_data_dir, .remote_ravine = h.remote_ravine_path } };
}

/// Carries out the action `parsed` asks for: on the engine whose data is at `data`, when `host`
/// is null or `local`, or on the engine of the registered host `host`, which the list of hosts
/// in `data` says how to reach. Null when it was done; else the failure, which the caller
/// reports.
pub fn run(world: *const World, data: []const u8, host: ?[]const u8, parsed: *const Parsed, json: bool) error{ OutOfMemory, Interrupted, Quit }!?Failure {
    var registry: ?fleet.Registry = null;
    defer if (registry) |*r| r.deinit();
    var s: Session = .{ .world = world, .data = data, .target = .{ .local = data }, .json = json, .every_host = host == null };
    defer s.deinit();
    const remote_host: ?[]const u8 = if (host) |name| (if (std.mem.eql(u8, name, fleet.local_name)) null else name) else null;
    if (remote_host) |name| {
        registry = switch (try loadHosts(world.gpa, data)) {
            .ok => |reg| reg,
            .failed => |f| return f,
        };
        const h = registry.?.find(name) orelse return .unknown_host;
        s.target = targetOf(h);
        s.host = h.name;
    }
    // Only copy `parsed` when a parameter actually names a computer to resolve to an id.
    const err_or_fail = if (parsed.hasUnresolvedNames()) blk: {
        var resolved = parsed.*;
        break :blk actNamed(&s, &resolved);
    } else act(&s, parsed);
    return err_or_fail catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Interrupted => return error.Interrupted,
        error.Quit => return error.Quit,
        error.WriteFailed => return .output_failed,
        // No engine answered: this machine's, or the host's, which is said by its own name.
        error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |e| return if (s.host == null) failure.fromClient(e) else fromHost(e),
    };
}

fn actNamed(s: *Session, p: *Parsed) RunError!?Failure {
    if (try resolveNames(s, p)) |failed| return failed;
    return act(s, p);
}

/// Puts each computer the command line named in its id: the one computer of that name in the
/// list of the engine the action goes to, which gives no two computers one name. None of that
/// name is `unknown_computer`, as an id no computer has.
fn resolveNames(s: *Session, p: *Parsed) RunError!?Failure {
    var list_loaded: ?*const api.ComputerList = null;
    for (0..table.specOf(p.action).params.len) |i| {
        const slot = &p.slots[i];
        if (slot.len == 0) continue;
        const name = switch (slot.values[0]) {
            .name => |n| n,
            .text, .number, .time, .word, .on => continue,
        };
        if (list_loaded == null) {
            list_loaded = switch (try readAnswer(try s.reads(), .computers_list, &{})) {
                .ok => |v| v,
                .refused => |code| return .{ .refused = code },
            };
        }
        var found: ?api.ComputerId = null;
        for (list_loaded.?.rows.constSlice()) |*row| {
            if (!std.mem.eql(u8, row.name.slice(), name)) continue;
            // An engine holds no two computers of one name.
            if (found != null) return error.ProtocolViolation;
            found = row.id;
        }
        const id = found orelse return .{ .refused = .unknown_computer };
        slot.values[0] = .{ .number = @backingInt(id) };
    }
    return null;
}

fn act(s: *Session, p: *const Parsed) RunError!?Failure {
    return switch (p.action) {
        .computers_list => computersList(s),
        .engine_snapshot => snapshot(s),
        .engine_follow => follow(s, p),
        .engine_stop => stopEngine(s, p),
        .secrets_add => secretsAdd(s, p),
        .secrets_attach => secretsAttach(s, p),
        .network_add_rule => networkAddRule(s, p),
        .network_ask_unlisted => networkAskUnlisted(s, p),
        .network_answer_ask => networkAnswerAsk(s, p),
        .network_dismiss_ask => networkDismissAsk(s, p),
        .record_query => recordQuery(s, p),
        .record_opinions => recordOpinions(s, p),
        .receipts_get => receiptsGet(s, p),
        .receipts_export => receiptsExport(s, p),
        .extensions_list => extensionsList(s),
        .extensions_inspect => extensionsInspect(s, p),
        .extensions_import => extensionsImport(s, p),
        .extensions_install => extensionsActivate(s, p, .install),
        .extensions_enable => extensionsActivate(s, p, .enable),
        .panels_list => panelsList(s, p),
        .panels_show => panelsShow(s, p),
        .computers_setup => computersSetup(s, p),
        .computers_import => computersImport(s, p),
        .checkpoints_diff => checkpointsDiff(s, p),
        .ports_list => portsList(s, p),
        .network_list_asks => asksList(s, p),
        .ports_open => portsOpen(s, p),
        .ports_grant => portsGrant(s, p),
        .ports_revoke => portsRevoke(s, p),
        inline .engine_status,
        .computers_get,
        .computers_start,
        .computers_stop,
        .computers_pause,
        .computers_resume,
        .computers_drop,
        .computers_ssh_info,
        .network_set_mode,
        .network_allow_host,
        .network_revoke_host,
        .network_read_host,
        .network_unread_host,
        .network_list_hosts,
        .network_remove_rule,
        .network_grant_service,
        .network_revoke_service,
        .network_list_rules,
        .secrets_list,
        .secrets_detach,
        .secrets_delete,
        .checkpoints_create,
        .checkpoints_list,
        .checkpoints_restore,
        .checkpoints_fork,
        .links_list_pending,
        .links_approve,
        .links_deny,
        .ports_close,
        .record_head,
        .record_verify,
        .receipts_list,
        .extensions_disable,
        .extensions_remove,
        => |action| derived(s, action, p),
    };
}

// ---------------------------------------------------------------------------------------------
// Calls built from the table
// ---------------------------------------------------------------------------------------------

/// The type of the call of `action`: a mutating call or a read.
fn CallOf(comptime action: Action) type {
    return switch (table.halfOf(action)) {
        .mutation => api.MutationCall,
        .read => api.ReadCall,
        .follow => @compileError("engine follow is no call: it has messages of its own"),
        .control => @compileError("engine stop is no call: it has messages of its own"),
    };
}

/// What the call of `action` carries: its case in its group.
fn PayloadOf(comptime action: Action) type {
    return @FieldType(@FieldType(CallOf(action), @tagName(table.groupOf(action))), table.nameOf(action));
}

/// The call of `action` that carries `payload`.
fn callOf(comptime action: Action, payload: *const PayloadOf(action)) CallOf(action) {
    const C = CallOf(action);
    const group = comptime @tagName(table.groupOf(action));
    const name = comptime table.nameOf(action);
    return @unionInit(C, group, @unionInit(@FieldType(C, group), name, payload.*));
}

/// The api type of each kind of id.
fn IdType(comptime id: table.Id) type {
    return switch (id) {
        .computer => api.ComputerId,
        .secret => api.SecretId,
        .checkpoint => api.CheckpointId,
        .link => api.LinkId,
        .port => api.PortId,
        .receipt => api.ReceiptId,
    };
}

/// The parameter of `action` that fills the field `field` of its payload: the one of the same
/// name, or for `X_ns` the time `X`; null for none.
fn paramFor(comptime action: Action, comptime field: []const u8) ?Param {
    for (table.specOf(action).params) |p| {
        if (std.mem.eql(u8, p.name, field)) return p;
        if (std.mem.endsWith(u8, field, "_ns") and std.mem.eql(u8, p.name, field[0 .. field.len - "_ns".len])) {
            switch (p.value) {
                .time => return p,
                .id, .text, .choice, .number, .path, .fd, .on => @compileError(field ++ " of " ++ @tagName(action) ++ " is a time, and " ++ p.name ++ " is none"),
            }
        }
    }
    return null;
}

/// Checks, when the command compiles, that the parameter `p` fills a field of type `F`: an id of
/// its kind, a text of its bound, a choice of the enum's words, a number the field holds, a flag
/// that is on or not, or a time; optional exactly when the parameter may be left out with no
/// default.
fn checkFills(comptime action: Action, comptime p: Param, comptime F: type) void {
    const where = p.name ++ " of " ++ @tagName(action);
    const optional = isOptional(F);
    const T = Unwrapped(F);
    switch (p.value) {
        .on => {},
        .id, .text, .choice, .number, .time, .path, .fd => {
            if (optional and (p.required or p.default != null)) @compileError(where ++ " is always given: its field is no optional");
            if (!optional and !p.required and p.default == null) @compileError(where ++ " may be left out: its field is an optional");
        },
    }
    if (p.most != 1) @compileError(where ++ " is a list: no field takes it by name");
    switch (p.value) {
        .id => |kind| if (T != IdType(kind)) @compileError(where ++ " is an id of a " ++ @tagName(kind) ++ ", and its field is a " ++ @typeName(T)),
        .text => |max| if (!text.isText(T) or T.capacity != max) @compileError(where ++ " is a text of another bound than its field"),
        .choice => |ws| {
            const names = std.meta.fieldNames(T);
            if (ws.len != names.len) @compileError(where ++ " is not a choice of " ++ @typeName(T));
            for (ws, names) |a, b| {
                if (!std.mem.eql(u8, a, b)) @compileError(where ++ " is not a choice of " ++ @typeName(T));
            }
        },
        .number => |r| {
            if (!isInt(T)) @compileError(where ++ " is a number, and its field is a " ++ @typeName(T));
            if (r.min < std.math.minInt(T) or r.max > std.math.maxInt(T)) @compileError(where ++ " takes numbers its field does not hold");
        },
        .time => if (T != i64) @compileError(where ++ " is a time, and its field is a " ++ @typeName(T)),
        .on => if (F != bool) @compileError(where ++ " is on or not, and its field is a " ++ @typeName(F)),
        .path, .fd => @compileError(where ++ " is filled by hand, never by name"),
    }
}

fn isOptional(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => true,
        .type, .void, .bool, .noreturn, .int, .float, .pointer, .array, .@"struct", .comptime_float, .comptime_int => false,
        .undefined, .null, .error_union, .error_set, .@"enum", .@"union", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => false,
    };
}

fn isInt(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int => true,
        .type, .void, .bool, .noreturn, .optional, .float, .pointer, .array, .@"struct", .comptime_float, .comptime_int => false,
        .undefined, .null, .error_union, .error_set, .@"enum", .@"union", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => false,
    };
}

/// `T` without its optional, if it has one.
fn Unwrapped(comptime T: type) type {
    return if (isOptional(T)) @typeInfo(T).optional.child else T;
}

/// Fills `out`, the payload of `action`, from what the command line gave: each field from its
/// parameter, a page's cursor `after` with null. A field no parameter fills, or a parameter that
/// fills no field, does not compile.
fn payloadOf(comptime action: Action, p: *const Parsed, out: *PayloadOf(action)) error{TooLong}!void {
    const P = PayloadOf(action);
    const specs = comptime table.specOf(action).params;
    switch (@typeInfo(P)) {
        .void => comptime if (specs.len != 0) @compileError(@tagName(action) ++ " carries nothing, and takes parameters"),
        .@"struct" => |st| {
            comptime var filled: usize = 0;
            inline for (st.field_names, st.field_types) |field, F| {
                const param = comptime paramFor(action, field);
                if (param) |pm| {
                    comptime checkFills(action, pm, F);
                    filled += 1;
                    @field(out.*, field) = try fieldValue(action, pm, F, p);
                } else if (comptime std.mem.eql(u8, field, "after") and isOptional(F)) {
                    @field(out.*, field) = null;
                } else @compileError(field ++ " of " ++ @tagName(action) ++ " is filled by no parameter");
            }
            comptime if (filled != specs.len) @compileError("a parameter of " ++ @tagName(action) ++ " fills no field");
        },
        .type, .bool, .noreturn, .int, .float, .pointer, .array, .comptime_float, .comptime_int, .undefined, .null => @compileError("no payload is a " ++ @typeName(P)),
        .optional, .error_union, .error_set, .@"enum", .@"union", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => @compileError("no payload is a " ++ @typeName(P)),
    }
}

/// The value of the field of type `F` the parameter `pm` fills.
fn fieldValue(comptime action: Action, comptime pm: Param, comptime F: type, p: *const Parsed) error{TooLong}!F {
    const optional = comptime isOptional(F);
    const T = Unwrapped(F);
    switch (pm.value) {
        .id => if (optional) {
            return if (p.optNumber(action, pm.name)) |n| @fromBackingInt(n) else null;
        } else return @fromBackingInt(p.number(action, pm.name)),
        .text => if (optional) {
            return if (p.optText(action, pm.name)) |t| try T.init(t) else null;
        } else return T.init(p.text(action, pm.name)),
        .choice => return p.choice(action, pm.name, T),
        .number => if (optional) {
            return if (p.optNumber(action, pm.name)) |n| @intCast(n) else null;
        } else return @intCast(p.number(action, pm.name)),
        .time => return p.optTime(action, pm.name),
        .on => return p.isOn(action, pm.name),
        .path, .fd => @compileError(pm.name ++ " is filled by hand"),
    }
}

/// The group tag within `ReadCall` for `action`.
fn readGroupTag(comptime action: Action) std.meta.Tag(api.ReadCall) {
    return comptime @field(std.meta.Tag(api.ReadCall), @tagName(table.groupOf(action)));
}

/// The action tag within a `ReadCall` group for `action`.
fn readActionTag(comptime action: Action) std.meta.Tag(@FieldType(api.ReadCall, @tagName(table.groupOf(action)))) {
    return comptime @field(std.meta.Tag(@FieldType(api.ReadCall, @tagName(table.groupOf(action)))), table.nameOf(action));
}

/// An action whose call is its parameters, carried out and printed as its shape says.
fn derived(s: *Session, comptime action: Action, p: *const Parsed) RunError!?Failure {
    var payload: PayloadOf(action) = undefined;
    // The parser held each text to the bound the table gives, which `checkFills` holds to its
    // field's: a text too long is an input the engine would refuse, never sent.
    payloadOf(action, p, &payload) catch |err| switch (err) {
        error.TooLong => return notTaken(action, .invalid_input),
    };
    return switch (comptime table.halfOf(action)) {
        .mutation => blk: {
            const c = callOf(action, &payload);
            break :blk mutate(s, &c);
        },
        .read => switch (comptime table.specOf(action).shape) {
            .one => readOne(s, action, &payload),
            .rows => if (comptime @hasField(client_mod.PageOf(replyOf(action)), "next")) listPages(s, action, &payload) else listOne(s, action, &payload),
            .accepted, .imported, .record, .follow, .export_text, .panel_list, .panel => @compileError(@tagName(action) ++ " is no read printed by its shape"),
        },
        .follow => @compileError("engine follow is no call"),
        .control => @compileError("engine stop is no call"),
    };
}

/// A command line of `action` that is not carried out, and why.
fn badUsage(comptime action: Action, problem: parse.Problem) Failure {
    return .{ .usage = .{ .scope = .{ .group = table.groupOf(action), .action = action }, .problem = problem } };
}

/// An input the engine would refuse whatever its state, found here before anything is sent: a
/// refusal by the name the engine gives it, exit 1, as when the engine refuses it.
fn notTaken(comptime action: Action, code: api.ErrorCode) Failure {
    return badUsage(action, .{ .invalid = code });
}

/// Decodes a 64-hex-digit digest or fingerprint into 32 bytes; null on wrong length or bad hex.
fn parseHex32(hex: []const u8) ?[32]u8 {
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidLength, error.NoSpaceLeft => return null,
    };
    return out;
}

/// The reply that answers an action, which the protocol names as the action.
fn replyOf(comptime action: Action) std.meta.Tag(api.ReadReply) {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        break :blk std.meta.stringToEnum(std.meta.Tag(api.ReadReply), @tagName(action)) orelse @compileError("no reply answers " ++ @tagName(action));
    };
}

/// The engine's answer to the read `action`, borrowed from `rc` until its next read.
pub fn Answer(comptime action: Action) type {
    return union(enum) { ok: *const client_mod.PageOf(replyOf(action)), refused: api.ErrorCode };
}

pub fn readAnswer(rc: *ReadClient, comptime action: Action, payload: *const PayloadOf(action)) client_mod.Error!Answer(action) {
    const reply = try rc.readActionReplyBorrowed(comptime readGroupTag(action), comptime readActionTag(action), payload);
    return switch (client_mod.replyAs(replyOf(action), reply)) {
        .answer => |v| .{ .ok = v },
        .refused => |code| .{ .refused = code },
        .other => error.ProtocolViolation,
    };
}

/// A read answered with one value, printed whole. An action whose answer says whether a check
/// passed exits with 1 when it did not.
fn readOne(s: *Session, comptime action: Action, payload: *const PayloadOf(action)) RunError!?Failure {
    const v = switch (try readAnswer(try s.reads(), action, payload)) {
        .ok => |v| v,
        .refused => |code| return .{ .refused = code },
    };
    try showOne(s, action, v);
    if (table.Line(action) == api.HostLists) try sayHostsLeftOut(s, payload.computer, v, (try s.reads()).negotiatedVersion());
    if (comptime table.specOf(action).passes) |field| {
        if (!@field(v.*, field)) return .check_failed;
    }
    return null;
}

fn showOne(s: *Session, comptime action: Action, v: *const table.Line(action)) RunError!void {
    const T = table.Line(action);
    if (s.json) return jsonl.line(s.world.out, T, v);
    try text.writeFields(s.world.gpa, s.world.out, T, v);
}

/// Says on standard error that hosts reached or denied are left out of the lists, and the command
/// that prints every one. An engine of protocol 10 lists the last of each and counts the others; one
/// from before it lists the first and drops those after without a word.
fn sayHostsLeftOut(s: *Session, computer: api.ComputerId, v: *const api.HostLists, version: u16) RunError!void {
    const counts = version >= 10;
    if (counts and v.seen_left_out == 0 and v.denied_left_out == 0) return;
    if (!counts and !v.seen.isFull() and !v.denied.isFull()) return;
    var said_buf: [256]u8 = undefined;
    const said = (if (counts)
        std.fmt.bufPrint(&said_buf, "The last {d} hosts reached and {d} denied are listed: {d} and {d} from before them are left out.", .{ v.seen.items.len, v.denied.items.len, v.seen_left_out, v.denied_left_out })
    else
        std.fmt.bufPrint(&said_buf, "At most {d} hosts reached and {d} denied are listed, the first of each: one after them is left out.", .{ v.seen.items.len, v.denied.items.len })) catch |err| switch (err) {
        // Four numbers are far shorter than what is left of the buffer.
        error.NoSpaceLeft => return,
    };
    var buf: [512]u8 = undefined;
    const note = std.fmt.bufPrint(&buf, "{s} The record holds every one: ravine record query {d} --kind host-reached{f}", .{ said, @backingInt(computer), s.machine().flag() }) catch |err| switch (err) {
        // A server's name is far shorter than what is left of the buffer.
        error.NoSpaceLeft => return,
    };
    if (s.json) try jsonl.noticeLine(s.world.err, "hosts_left_out", note) else try s.world.err.print("{s}\n", .{note});
}

/// What the engine of a registered host answered: its computers, which the caller frees, or its
/// refusal.
const RemoteComputers = union(enum) { rows: []api.ComputerSummary, refused: api.ErrorCode };

fn remoteComputers(gpa: std.mem.Allocator, opts: client_mod.Options, h: *const fleet.Host) client_mod.Error!RemoteComputers {
    const rc = try ReadClient.openAt(gpa, targetOf(h), opts);
    defer rc.close();
    return switch (try readAnswer(rc, .computers_list, &{})) {
        .ok => |list| .{ .rows = try gpa.dupe(api.ComputerSummary, list.rows.constSlice()) },
        .refused => |code| .{ .refused = code },
    };
}

fn emitComputerRows(s: *Session, t: *text.Table(table.ComputerLine), host: []const u8, rows: []const api.ComputerSummary) RunError!void {
    for (rows) |*row| {
        var alias_buf: AliasBuf = undefined;
        const line: table.ComputerLine = .of(host, sshNameOf(&alias_buf, row, host), row);
        if (s.json) try jsonl.line(s.world.out, table.ComputerLine, &line) else try t.add(&line);
    }
}

/// `computers list`: the computers of the engine the command line names, or with no host named
/// those of every engine, this machine's and each registered host's, each line with its host. A
/// host that does not answer is said by name on standard error, and takes nothing from the
/// others: its computers are neither listed nor counted as none.
fn computersList(s: *Session) RunError!?Failure {
    const world = s.world;
    var t: text.Table(table.ComputerLine) = .init(world.gpa);
    defer t.deinit();
    // With no host named, the list of hosts is read before anything is printed: one that does
    // not read is the command's failure, not a list of no hosts.
    var registry: ?fleet.Registry = null;
    defer if (registry) |*reg| reg.deinit();
    if (s.every_host) {
        registry = switch (try loadHosts(world.gpa, s.data)) {
            .ok => |reg| reg,
            .failed => |f| return f,
        };
    }
    // The engine the command line names; for none named, this machine's first, and a failure
    // of it is the command's, as it always was.
    switch (try readAnswer(try s.reads(), .computers_list, &{})) {
        .ok => |list| try emitComputerRows(s, &t, s.host orelse fleet.local_name, list.rows.constSlice()),
        .refused => |code| return .{ .refused = code },
    }
    var unreachable_hosts: usize = 0;
    if (registry) |*reg| if (reg.hosts.items.len > 0) {
        const hosts = reg.hosts.items;
        const results = try world.gpa.alloc(client_mod.Error!RemoteComputers, hosts.len);
        @memset(results, error.EngineUnreachable);
        defer {
            for (results) |res| {
                const got = res catch continue;
                switch (got) {
                    .rows => |rows| world.gpa.free(rows),
                    .refused => {},
                }
            }
            world.gpa.free(results);
        }
        var locked: LockedAllocator = .{ .child = world.gpa };
        const Reading = struct {
            gpa: std.mem.Allocator,
            opts: client_mod.Options,
            hosts: []const fleet.Host,
            results: []client_mod.Error!RemoteComputers,

            fn read(r: *const @This(), i: usize) void {
                r.results[i] = remoteComputers(r.gpa, r.opts, &r.hosts[i]);
            }
        };
        const reading: Reading = .{ .gpa = locked.allocator(), .opts = optionsFor(world, true), .hosts = hosts, .results = results };
        fanOut(hosts.len, &reading, Reading.read);
        for (results, hosts) |res, *h| {
            const why: Failure = if (res) |got| switch (got) {
                .rows => |rows| {
                    try emitComputerRows(s, &t, h.name, rows);
                    continue;
                },
                .refused => |code| .{ .refused = code },
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => fromHost(err),
            };
            unreachable_hosts += 1;
            try hostNotListed(s, h.name, why);
        }
    };
    if (!s.json) {
        // With a host that did not answer, no row is not the same as no computer.
        const empty = if (unreachable_hosts == 0) table.specOf(.computers_list).empty else "No computer is listed: a host did not answer.";
        try t.print(world.out, empty);
    }
    return null;
}

/// The failure of a client of a registered host's engine: an engine not reached there is the
/// host not answering, said by its own name.
fn fromHost(err: client_mod.Error) Failure {
    return switch (err) {
        error.EngineUnreachable => .host_unreachable,
        error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged, error.OutOfMemory => failure.fromClient(err),
    };
}

const AliasBuf = [ssh.names.alias_max + 1 + fleet.name_max]u8;

/// What ssh is given from this machine to reach the computer `row` of `host`: the alias its engine
/// gives it for one of this machine, and `name.host` for one of a registered host, as this machine's
/// entries name it (`ravine ssh-entries`). The alias a host's engine gives says which names that
/// host's own ssh settings leave free there, and nothing of the names here. Empty when it has none.
fn sshNameOf(buf: *AliasBuf, row: *const api.ComputerSummary, host: []const u8) []const u8 {
    if (std.mem.eql(u8, host, fleet.local_name)) return row.ssh_alias.slice();
    const name = row.name.slice();
    if (!ssh.names.validAlias(name)) return "";
    return std.fmt.bufPrint(buf, "{s}.{s}", .{ name, host }) catch |err| switch (err) {
        // The buffer holds the longest of both; one past it would be no name ssh takes.
        error.NoSpaceLeft => "",
    };
}

/// Says on standard error that the host `host` did not answer, and why: its computers are not
/// in the list.
fn hostNotListed(s: *Session, host: []const u8, why: Failure) RunError!void {
    const reason = failure.about(why);
    if (!s.json) return s.world.err.print("ravine: host {s} did not answer, and its computers are not listed: {s}\n", .{ host, reason });
    const message = try std.fmt.allocPrint(s.world.gpa, "Host {s} did not answer, and its computers are not listed: {s}", .{ host, reason });
    defer s.world.gpa.free(message);
    try jsonl.hostWarningLine(s.world.err, "host_unreachable", host, message);
}

/// A read answered with one list, printed a row at a time.
fn listOne(s: *Session, comptime action: Action, payload: *const PayloadOf(action)) RunError!?Failure {
    const Row = table.Line(action);
    const list = switch (try readAnswer(try s.reads(), action, payload)) {
        .ok => |v| v,
        .refused => |code| return .{ .refused = code },
    };
    var t: text.Table(Row) = .init(s.world.gpa);
    defer t.deinit();
    for (list.rows.constSlice()) |*row| {
        if (s.json) try jsonl.line(s.world.out, Row, row) else try t.add(row);
    }
    if (!s.json) try t.print(s.world.out, table.specOf(action).empty);
    return null;
}

/// A read answered a page at a time: every row of every page, as the C interface reads them.
fn listPages(s: *Session, comptime action: Action, first: *const PayloadOf(action)) RunError!?Failure {
    const P = client_mod.Pages(replyOf(action));
    const Row = table.Line(action);
    comptime if (P.Row != Row) @compileError("the rows of " ++ @tagName(action) ++ " are not its lines");
    var pages = P.init(try s.reads(), first.*);
    defer pages.deinit();
    var t: text.Table(Row) = .init(s.world.gpa);
    defer t.deinit();
    while (try pages.next()) |got| {
        const page = switch (got) {
            .ok => |pg| pg,
            .refused => |code| return .{ .refused = code },
        };
        for (page.rows.constSlice()) |*row| {
            if (s.json) try jsonl.line(s.world.out, Row, row) else try t.add(row);
        }
    }
    if (!s.json) try t.print(s.world.out, table.specOf(action).empty);
    return null;
}

/// `checkpoints diff`: what the record is missing of the files that differ, then the files. As
/// JSON, a line for each; as text, the gaps under the files, where a long list ends.
fn checkpointsDiff(s: *Session, p: *const Parsed) RunError!?Failure {
    var asked: api.Diff = undefined;
    payloadOf(.checkpoints_diff, p, &asked) catch |err| switch (err) {
        error.TooLong => return notTaken(.checkpoints_diff, .invalid_input),
    };
    const reads = try s.reads();
    const out = s.world.out;
    const gaps = try s.world.gpa.create(api.Receipt);
    defer s.world.gpa.destroy(gaps);
    switch (try client_mod.diffGaps(reads, &asked)) {
        .ok => |found| if (found) |g| {
            gaps.* = g.*;
        } else {
            gaps.facts.len = 0;
            gaps.omitted_facts = 0;
        },
        .refused => |code| return .{ .refused = code },
    }
    if (s.json) {
        for (gaps.facts.constSlice()) |*f| try jsonl.line(out, api.Fact, f);
        if (gaps.omitted_facts > 0) {
            var more: api.Fact = .{ .kind = .gap, .text = .{} };
            var w: Writer = .fixed(&more.text.bytes);
            try w.print("{{\"omitted_gaps\":{d}}}", .{gaps.omitted_facts});
            more.text.len = @intCast(w.buffered().len);
            try jsonl.line(out, api.Fact, &more);
        }
    }
    var pages = client_mod.Pages(.checkpoints_diff).init(reads, asked);
    defer pages.deinit();
    var t: text.Table(api.DiffRow) = .init(s.world.gpa);
    defer t.deinit();
    while (try pages.next()) |got| switch (got) {
        .ok => |page| for (page.rows.constSlice()) |*row| {
            if (s.json) try jsonl.line(out, api.DiffRow, row) else try t.add(row);
        },
        .refused => |code| return .{ .refused = code },
    };
    if (s.json) return null;
    try t.print(out, if (gaps.facts.len > 0) "No file differs among those the record holds." else table.specOf(.checkpoints_diff).empty);
    try text.writeDiffGaps(out, gaps, s.world.width);
    return null;
}

/// How a mutating call ended.
const Asked = union(enum) { accepted: api.Accepted, failed: Failure };

/// Carries out a mutating call, and prints what the engine accepted. An input its validation
/// refuses whatever its state is refused by its name before anything is sent, and said so.
fn ask(s: *Session, c: *const api.MutationCall) RunError!Asked {
    const cl = try s.calls();
    if (unsent(cl, c)) |failed| return .{ .failed = failed };
    switch (try cl.call(c)) {
        .refused => |code| return .{ .failed = refusal(s, c, code) },
        .accepted => |a| {
            try showAccepted(s, &a);
            return .{ .accepted = a };
        },
    }
}

/// The failure of a call the engine refused with `code`: with what is in the way of it, when the
/// engine's state shows it. The state is read after the refusal, and may have moved on: then the
/// code is said as it is.
fn refusal(s: *Session, c: *const api.MutationCall, code: api.ErrorCode) Failure {
    const plain: Failure = .{ .refused = code };
    if (!failure.isInvalidInput(code)) return plain;
    const name: ?*const api.ComputerName = switch (c.*) {
        .computers => |*cc| switch (cc.*) {
            .setup => |*x| &x.name,
            .start, .stop, .pause, .@"resume", .drop, .import => null,
        },
        .checkpoints => |*cc| switch (cc.*) {
            .fork => |*x| &x.name,
            .create, .restore => null,
        },
        .network, .secrets, .links, .ports, .extensions => null,
    };
    const attach: ?*const api.Attach = switch (c.*) {
        .secrets => |*cc| switch (cc.*) {
            .attach => |*x| x,
            .add, .detach, .delete => null,
        },
        .computers, .network, .checkpoints, .links, .ports, .extensions => null,
    };
    const rule: ?*const api.RuleAdd = switch (c.*) {
        .network => |*cc| switch (cc.*) {
            .add_rule => |*x| x,
            .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .remove_rule, .ask_unlisted, .answer_ask, .dismiss_ask, .grant_service, .revoke_service => null,
        },
        .computers, .secrets, .checkpoints, .links, .ports, .extensions => null,
    };
    if (name == null and attach == null and rule == null) return plain;
    // The engine refused the call, whatever becomes of the look at its state.
    const reads = s.reads() catch return plain;
    const view = switch (reads.snapshot() catch return plain) {
        .ok => |v| v,
        .refused => return plain,
    };
    defer s.world.gpa.destroy(view);
    if (name) |n| for (view.computers.constSlice()) |*row| {
        if (row.name.eql(n)) return nameTaken(row);
    };
    if (rule) |a| for (view.rules.constSlice()) |*row| {
        if (row.computer == a.computer and row.rule.id.eql(&a.rule.id)) return .{ .in_the_way = .{ .rule = .{ .computer = row.computer, .id = row.rule.id } } };
    };
    if (attach) |a| {
        for (view.attachments.constSlice()) |*row| {
            if (row.computer == a.computer and row.secret == a.secret) return .{ .in_the_way = .{ .attached = row.* } };
        }
        for (view.attachments.constSlice()) |*row| {
            if (row.computer == a.computer and row.env_var.eql(&a.env_var)) return .{ .in_the_way = .{ .variable = row.* } };
        }
    }
    return plain;
}

/// The refusal of a new computer of the name `row` has: a computer of the state, or of a list.
fn nameTaken(row: anytype) Failure {
    return .{ .in_the_way = .{ .name = .{ .computer = row.id, .state = row.state, .name = row.name } } };
}

/// The refusal the engine's validation gives `c` whatever its state, or null.
fn unsent(cl: *Client, c: *const api.MutationCall) ?Failure {
    const code = cl.refusedBeforeSending(c) orelse return null;
    return .{ .usage = .{ .scope = .{}, .problem = .{ .invalid = code } } };
}

fn showAccepted(s: *Session, a: *const api.Accepted) RunError!void {
    if (s.json) try jsonl.line(s.world.out, api.Accepted, a) else try text.writeAccepted(s.world.out, a, s.machine());
}

/// A mutating call whose answer is all there is to print.
fn mutate(s: *Session, c: *const api.MutationCall) RunError!?Failure {
    return switch (try ask(s, c)) {
        .accepted => null,
        .failed => |f| f,
    };
}

// ---------------------------------------------------------------------------------------------
// Extensions
// ---------------------------------------------------------------------------------------------

/// Chunked JSON text answered by an extensions or panels read, or the engine's refusal.
const ChunkedText = union(enum) { text: []u8, refused: api.ErrorCode };

fn readChunkedText(s: *Session, comptime action: Action, payload: *const PayloadOf(action)) RunError!ChunkedText {
    const got = try (try s.reads()).readActionBorrowed(comptime readGroupTag(action), comptime readActionTag(action), payload);
    return switch (got) {
        .bytes => |bytes| .{ .text = bytes },
        .reply => |r| switch (client_mod.replyAs(replyOf(action), r)) {
            .refused => |code| .{ .refused = code },
            .answer, .other => error.ProtocolViolation,
        },
    };
}

/// The engine's JSON text, read: text that does not read is no answer the engine gives.
fn parseExtensions(gpa: std.mem.Allocator, got: []const u8) RunError!std.json.Parsed(std.json.Value) {
    if (text.nestsTooDeep(got)) return error.ProtocolViolation;
    return std.json.parseFromSlice(std.json.Value, gpa, got, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow, error.InvalidCharacter, error.UnexpectedToken, error.InvalidNumber, error.InvalidEnumTag => return error.ProtocolViolation,
        error.DuplicateField, error.UnknownField, error.MissingField, error.LengthMismatch, error.SyntaxError => return error.ProtocolViolation,
        error.UnexpectedEndOfInput, error.BufferUnderrun, error.ValueTooLong => return error.ProtocolViolation,
    };
}

/// Prints one JSON object of the engine's as a line, `v` first.
fn extensionsLine(gpa: std.mem.Allocator, w: *Writer, value: *const std.json.Value) (Writer.Error || error{OutOfMemory})!void {
    var line: Writer.Allocating = .init(gpa);
    defer line.deinit();
    writeExtensionsLine(&line.writer, value) catch |err| switch (err) {
        // The writer writes into memory: it fails only when there is none.
        error.WriteFailed => return error.OutOfMemory,
    };
    // Its strings hold what the engine read out of a manifest, and are escaped as every line's.
    try text.writeLines(w, line.written(), .json);
}

fn writeExtensionsLine(w: *Writer, value: *const std.json.Value) Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(io.json.form_version);
    switch (value.*) {
        .object => |*o| {
            var it = o.iterator();
            while (it.next()) |entry| {
                // The line's own version is the first `v`, and the only one.
                if (std.mem.eql(u8, entry.key_ptr.*, "v")) continue;
                try jw.objectField(entry.key_ptr.*);
                try jw.write(entry.value_ptr.*);
            }
        },
        .null, .bool, .integer, .float, .number_string, .string, .array => {},
    }
    try jw.endObject();
    try w.writeAll("\n");
}

/// A field of a JSON object of the engine's, or null.
fn jsonField(value: *const std.json.Value, name: []const u8) ?*const std.json.Value {
    return switch (value.*) {
        .object => |*o| o.getPtr(name),
        .null, .bool, .integer, .float, .number_string, .string, .array => null,
    };
}

fn stringOf(value: ?*const std.json.Value) []const u8 {
    const v = value orelse return "";
    return switch (v.*) {
        .string => |t| t,
        .null, .bool, .integer, .float, .number_string, .object, .array => "",
    };
}

fn itemsOf(value: ?*const std.json.Value) []const std.json.Value {
    const v = value orelse return &.{};
    return switch (v.*) {
        .array => |a| a.items,
        .null, .bool, .integer, .float, .number_string, .string, .object => &.{},
    };
}

/// `extensions list`: every extension the engine holds, one line each.
fn extensionsList(s: *Session) RunError!?Failure {
    const got = switch (try readChunkedText(s, .extensions_list, &{})) {
        .text => |t| t,
        .refused => |code| return .{ .refused = code },
    };
    defer s.world.gpa.free(got);
    const parsed = try parseExtensions(s.world.gpa, got);
    defer parsed.deinit();
    const out = s.world.out;
    const all = itemsOf(jsonField(&parsed.value, "extensions"));
    for (all) |*ext| {
        if (s.json) {
            try extensionsLine(s.world.gpa, out, ext);
            continue;
        }
        inline for (.{ "id", "origin", "name" }, 0..) |name, i| {
            if (i > 0) try out.writeAll("  ");
            try text.writeEscaped(out, stringOf(jsonField(ext, name)));
        }
        const rows = itemsOf(jsonField(ext, "installations"));
        if (rows.len == 0) try out.writeAll("  installed nowhere");
        for (rows, 0..) |*row, i| {
            const computer = switch ((jsonField(row, "computer") orelse continue).*) {
                .integer => |n| n,
                .null, .bool, .float, .number_string, .string, .object, .array => continue,
            };
            const enabled = switch ((jsonField(row, "enabled") orelse continue).*) {
                .bool => |b| b,
                .null, .integer, .float, .number_string, .string, .object, .array => continue,
            };
            try out.print("{s}computer {d} {s}", .{ if (i == 0) "  on " else ", ", computer, if (enabled) "enabled" else "disabled" });
        }
        try out.writeAll("\n");
    }
    if (!s.json and all.len == 0) try out.print("{s}\n", .{table.specOf(.extensions_list).empty});
    // Imports the engine could not read at its start are not listed: it says why.
    if (jsonField(jsonField(&parsed.value, "store") orelse &parsed.value, "refused")) |why| switch (why.*) {
        .string => |t| {
            const message = try std.fmt.allocPrint(s.world.gpa, "the engine could not read the extensions you imported: {s}. Only those Ravine ships are listed.", .{t});
            defer s.world.gpa.free(message);
            if (s.json) {
                try jsonl.noticeLine(s.world.err, "imports_not_read", message);
            } else {
                try s.world.err.writeAll("ravine: ");
                try text.writeEscaped(s.world.err, message);
                try s.world.err.writeAll("\n");
            }
        },
        .null, .bool, .integer, .float, .number_string, .object, .array => {},
    };
    return null;
}

/// `extensions inspect`: what an extension grants, and with a computer what installing or
/// enabling it there would add.
fn extensionsInspect(s: *Session, p: *const Parsed) RunError!?Failure {
    const action: Action = .extensions_inspect;
    const id = api.ExtensionId.init(p.text(action, "id")) catch |err| switch (err) {
        error.TooLong => return notTaken(action, .invalid_input),
    };
    const computer: ?api.ComputerId = if (p.optNumber(action, "computer")) |n| @fromBackingInt(n) else null;
    return showExtension(s, id, computer);
}

fn showExtension(s: *Session, id: api.ExtensionId, computer: ?api.ComputerId) RunError!?Failure {
    const payload: api.ExtensionInspect = .{ .id = id, .computer = computer };
    const got = switch (try readChunkedText(s, .extensions_inspect, &payload)) {
        .text => |t| t,
        .refused => |code| return .{ .refused = code },
    };
    defer s.world.gpa.free(got);
    const parsed = try parseExtensions(s.world.gpa, got);
    defer parsed.deinit();
    const out = s.world.out;
    if (s.json) {
        try extensionsLine(s.world.gpa, out, &parsed.value);
        return null;
    }
    // The grants, line for line as the engine renders them.
    try text.writeLines(out, stringOf(jsonField(&parsed.value, "grants_text")), .text);
    try out.writeAll("Files:");
    for (itemsOf(jsonField(&parsed.value, "files"))) |*f| {
        try out.writeAll(" ");
        try text.writeEscaped(out, stringOf(jsonField(f, "name")));
    }
    try out.writeAll("\n");
    const plan = jsonField(&parsed.value, "plan") orelse return null;
    switch (plan.*) {
        .object => {},
        .null, .bool, .integer, .float, .number_string, .string, .array => return null,
    }
    const id_of = switch ((jsonField(plan, "computer") orelse return error.ProtocolViolation).*) {
        .integer => |n| n,
        .null, .bool, .float, .number_string, .string, .object, .array => return error.ProtocolViolation,
    };
    try out.print("On computer {d}:", .{id_of});
    inline for (.{ .{ "hosts_to_allow", "allows" }, .{ "hosts_to_read", "reads" } }) |list| {
        const hosts = itemsOf(jsonField(plan, list[0]));
        try out.print(" {s}", .{list[1]});
        if (hosts.len == 0) try out.writeAll(" nothing more");
        for (hosts, 0..) |*h, i| {
            try out.writeAll(if (i == 0) " " else ", ");
            try text.writeEscaped(out, stringOf(h));
        }
        try out.writeAll(";");
    }
    const rules = itemsOf(jsonField(plan, "rules_to_add"));
    try out.writeAll(" adds");
    if (rules.len == 0) try out.writeAll(" no rule");
    for (rules, 0..) |*r, i| {
        try out.writeAll(if (i == 0) " " else ", ");
        try text.writeEscaped(out, stringOf(jsonField(r, "id")));
    }
    try out.writeAll(".\n");
    return null;
}

/// The most bytes of a manifest read: one more than the engine takes, to tell one too large.
const manifest_read_max = @as(usize, api.ManifestBytes.capacity) + 1;

/// `extensions import`: the manifest at a path, or on standard input, imported.
fn extensionsImport(s: *Session, p: *const Parsed) RunError!?Failure {
    const action: Action = .extensions_import;
    const given = p.text(action, "manifest");
    const gpa = s.world.gpa;
    const bytes = if (std.mem.eql(u8, given, "-")) blk: {
        const buf = try gpa.alloc(u8, manifest_read_max);
        errdefer gpa.free(buf);
        const n = sys.readFull(s.world.stdin, buf) catch |err| switch (err) {
            error.ReadFailed => return .manifest_unreadable,
        };
        break :blk try gpa.realloc(buf, n);
    } else blk: {
        var path_buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&path_buf, "{s}", .{given}) catch |err| switch (err) {
            error.NameTooLong => return .manifest_unreadable,
        };
        break :blk sys.readFileAlloc(gpa, path, manifest_read_max) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return try manifestRefused(gpa, given, "", .{ .code = .manifest_refused, .reason = textOf(api.ManifestReason, "tooLarge"), .field = .{} }),
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed => return .manifest_unreadable,
        };
    };
    defer gpa.free(bytes);
    if (bytes.len > api.ManifestBytes.capacity) return try manifestRefused(gpa, given, "", .{ .code = .manifest_refused, .reason = textOf(api.ManifestReason, "tooLarge"), .field = .{} });
    // The engine is sent the manifest alone, so a map or a panel it names is checked here, where
    // the files are, and refused before anything is sent.
    if (try extensions.refusal.checkFiles(gpa, if (std.mem.eql(u8, given, "-")) "" else given, bytes)) |*refused| {
        return .{ .manifest_refused = .of(.{
            .code = .manifest_refused,
            .reason = textOf(api.ManifestReason, refused.reason),
            .field = textOf(api.ManifestField, refused.field()),
        }, refused, manifestName(given)) };
    }
    const r = (try s.reads()).readExtensionImportBorrowed(bytes) catch |err| switch (err) {
        error.TooLong => return try manifestRefused(gpa, given, "", .{ .code = .manifest_refused, .reason = textOf(api.ManifestReason, "tooLarge"), .field = .{} }),
        error.OutOfMemory, error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |e| return e,
    };
    const answer = switch (client_mod.replyAs(.extensions_import, r)) {
        .answer => |x| x,
        .refused => |code| return .{ .refused = code },
        .other => return error.ProtocolViolation,
    };
    switch (answer.*) {
        .refused => |x| return try manifestRefused(gpa, given, bytes, x),
        .imported => |*x| {
            if (s.json) return blk: {
                try jsonl.line(s.world.out, api.ExtensionImported, x);
                break :blk null;
            };
            // The install shows the grants and their digest before it changes anything
            // (`import-then-install`): the line names no digest, so they are seen first.
            try s.world.out.writeAll("Imported ");
            try text.writeEscaped(s.world.out, x.id.slice());
            try s.world.out.writeAll(". It changes no computer until you install it. See what it grants, then install it:\n");
            for ([_][]const u8{ "inspect", "install <computer>" }) |words| {
                try s.world.out.print("  ravine extensions {s} ", .{words});
                try text.writeEscaped(s.world.out, x.id.slice());
                try s.world.out.print("{f}\n", .{s.machine().flag()});
            }
            if (try extensions.refusal.namesFiles(gpa, bytes)) try s.world.out.writeAll("Its reading maps and the panels in files of their own were checked and are not used yet: only a panel written in the manifest is shown.\n");
        },
    }
    return null;
}

/// The name of the manifest's file, for a sentence; empty for standard input.
fn manifestName(given: []const u8) []const u8 {
    return if (std.mem.eql(u8, given, "-")) "" else std.fs.path.basename(given);
}

/// A manifest the engine refused, or would for its size, with its line and what is wrong there
/// when this build knows the reason.
fn manifestRefused(gpa: std.mem.Allocator, given: []const u8, bytes: []const u8, x: api.ImportRefusal) error{OutOfMemory}!Failure {
    const refused = try extensions.refusal.manifestRefused(gpa, bytes, x.reason.slice(), x.field.slice()) orelse return .{ .manifest_refused = .{ .refusal = x } };
    return .{ .manifest_refused = .of(x, &refused, manifestName(given)) };
}

fn textOf(comptime T: type, t: []const u8) T {
    return T.init(t) catch |err| switch (err) {
        error.TooLong => .{},
    };
}

/// `extensions install` and `extensions enable`: with `--digest`, the change, confirmed by the
/// digest the grants showed; without it, the grants and their digest, and nothing changes.
fn extensionsActivate(s: *Session, p: *const Parsed, comptime activation: enum { install, enable }) RunError!?Failure {
    const action: Action = switch (activation) {
        .install => .extensions_install,
        .enable => .extensions_enable,
    };
    const id = api.ExtensionId.init(p.text(action, "id")) catch |err| switch (err) {
        error.TooLong => return notTaken(action, .invalid_input),
    };
    const computer: api.ComputerId = @fromBackingInt(p.number(action, "computer"));
    const hex = p.optText(action, "digest") orelse {
        if (try showExtension(s, id, computer)) |f| return f;
        return .digest_not_given;
    };
    const digest = parseHex32(hex) orelse return notTaken(action, .invalid_input);
    const change: api.ExtensionInstall = .{ .computer = computer, .id = id, .shown_digest = digest };
    const c: api.MutationCall = .{ .extensions = switch (activation) {
        .install => .{ .install = change },
        .enable => .{ .enable = change },
    } };
    return mutate(s, &c);
}

// ---------------------------------------------------------------------------------------------
// Calls written by hand
// ---------------------------------------------------------------------------------------------

/// A rule, whose fields the call carries inside the rule rather than beside the computer.
fn networkAddRule(s: *Session, p: *const Parsed) RunError!?Failure {
    const action: Action = .network_add_rule;
    const rule = ruleOf(p) catch |err| switch (err) {
        error.TooLong, error.KindWithoutTool, error.FieldIncomplete => return notTaken(action, .invalid_input),
    };
    const c: api.MutationCall = .{ .network = .{ .add_rule = .{ .computer = @fromBackingInt(p.number(action, "computer")), .rule = rule } } };
    if (try mutate(s, &c)) |bad| return bad;
    if (allowsAllCalls(&rule)) try warn(s, .all_calls, p.number(action, "computer"), null, all_calls_warning, .{rule.service});
    return null;
}

/// Whether the rule allows a service's every call: it names the port and no method, path or
/// field. A rule that holds or denies, or on a host, does not.
fn allowsAllCalls(rule: *const api.Rule) bool {
    const allows = switch (rule.action) {
        .allow => true,
        .hold, .deny => false,
    };
    return rule.service != 0 and allows and rule.method.len == 0 and rule.path.len == 0 and rule.field == null;
}

/// What an allow rule that names only a service's port says on standard error.
const all_calls_warning = "This rule lets every call to port {d} through: the computer can ask the service to do anything it supports, including sending your data on, for example through a model that runs in the cloud.";

fn ruleOf(p: *const Parsed) error{ TooLong, KindWithoutTool, FieldIncomplete }!api.Rule {
    const action: Action = .network_add_rule;
    const kind = p.optText(action, "tool_kind");
    return .{
        .id = try api.RuleId.init(p.text(action, "id")),
        .action = p.choice(action, "action", api.RuleAction),
        .host = try api.Host.init(p.optText(action, "host") orelse ""),
        .method = try api.RuleMethod.init(p.optText(action, "method") orelse ""),
        .path = try api.RulePath.init(p.optText(action, "path") orelse ""),
        .reason = try api.RuleReason.init(p.optText(action, "reason") orelse ""),
        // A kind given to a rule that names none is refused rather than dropped.
        .tool = switch (p.choice(action, "tool", std.meta.Tag(api.ToolMatch))) {
            .none => if (kind != null) return error.KindWithoutTool else .none,
            .any => if (kind != null) return error.KindWithoutTool else .any,
            .equals => .{ .equals = try api.ToolKind.init(kind orelse "") },
            .versioned_prefix => .{ .versioned_prefix = try api.ToolKind.init(kind orelse "") },
        },
        .service = if (p.optNumber(action, "service")) |port| @intCast(port) else 0,
        .field = try fieldOf(p),
    };
}

/// The field match the command line names: a key with the values of one of --equals, --prefix
/// and --suffix (the parser holds at most one of them to be given). A key with no value, or
/// values with no key, are no match.
fn fieldOf(p: *const Parsed) error{ TooLong, FieldIncomplete }!?api.FieldMatch {
    const action: Action = .network_add_rule;
    const key = p.optText(action, "field");
    var buf: [parse.most_max][]const u8 = undefined;
    inline for (.{ .{ "equals", api.FieldOp.equals }, .{ "prefix", api.FieldOp.prefix }, .{ "suffix", api.FieldOp.suffix } }) |named| {
        const values = p.texts(action, named[0], &buf);
        if (values.len > 0) {
            var m: api.FieldMatch = .{ .key = try api.FieldKey.init(key orelse return error.FieldIncomplete), .op = named[1], .values = .{} };
            for (values) |v| m.values.append(try api.FieldValue.init(v)) catch return error.TooLong;
            return m;
        }
    }
    if (key != null) return error.FieldIncomplete;
    return null;
}

/// Asking on unlisted hosts, turned on or off by a word.
fn networkAskUnlisted(s: *Session, p: *const Parsed) RunError!?Failure {
    const action: Action = .network_ask_unlisted;
    const on = switch (p.choice(action, "state", enum { on, off })) {
        .on => true,
        .off => false,
    };
    const c: api.MutationCall = .{ .network = .{ .ask_unlisted = .{ .computer = @fromBackingInt(p.number(action, "computer")), .on = on } } };
    return mutate(s, &c);
}

/// An answer to a line of an ask, whose fingerprint is given as the hex digits list-asks prints.
fn networkAnswerAsk(s: *Session, p: *const Parsed) RunError!?Failure {
    const action: Action = .network_answer_ask;
    const fingerprint = parseHex32(p.text(action, "fingerprint")) orelse return notTaken(action, .invalid_input);
    const c: api.MutationCall = .{ .network = .{ .answer_ask = .{
        .computer = @fromBackingInt(p.number(action, "computer")),
        .fingerprint = fingerprint,
        .line = @intCast(p.number(action, "line")),
        .action = p.choice(action, "action", api.AskAction),
        .revision = p.number(action, "revision"),
    } } };
    return mutate(s, &c);
}

/// A line of an ask set aside, its fingerprint given as the hex digits list-asks prints.
fn networkDismissAsk(s: *Session, p: *const Parsed) RunError!?Failure {
    const action: Action = .network_dismiss_ask;
    const fingerprint = parseHex32(p.text(action, "fingerprint")) orelse return notTaken(action, .invalid_input);
    const c: api.MutationCall = .{ .network = .{ .dismiss_ask = .{
        .computer = @fromBackingInt(p.number(action, "computer")),
        .fingerprint = fingerprint,
        .line = @intCast(p.number(action, "line")),
    } } };
    return mutate(s, &c);
}

/// `ports open <computer> <guest_port> [forward|preview]`: a forward unless said otherwise.
fn portsOpen(s: *Session, p: *const Parsed) RunError!?Failure {
    const action: Action = .ports_open;
    const kind: api.PortKind = switch (p.optChoice(action, "kind", table.OpenKind) orelse .forward) {
        .forward => .forward,
        .preview => .preview,
    };
    const c: api.MutationCall = .{ .ports = .{ .open = .{
        .computer = @fromBackingInt(p.number(action, "computer")),
        .guest_port = @intCast(p.number(action, "guest_port")),
        .kind = kind,
    } } };
    return mutate(s, &c);
}

/// The ports a `ports grant` or `ports revoke` names: `<first>` or `<first>-<last>`, each from
/// `api.grant_port_min`, the first not past the last. Null when it does not read.
pub fn rangeOf(words: []const u8) ?struct { first: u16, last: u16 } {
    const dash = std.mem.indexOfScalar(u8, words, '-');
    const first_text = if (dash) |d| words[0..d] else words;
    const last_text = if (dash) |d| words[d + 1 ..] else words;
    const first = portNumber(first_text) orelse return null;
    const last = portNumber(last_text) orelse return null;
    if (first > last) return null;
    return .{ .first = first, .last = last };
}

fn portNumber(digits: []const u8) ?u16 {
    if (digits.len == 0 or digits.len > 5) return null;
    for (digits) |d| if (!std.ascii.isDigit(d)) return null;
    const n = std.fmt.parseInt(u16, digits, 10) catch return null;
    return if (n < api.grant_port_min) null else n;
}

/// The ports `ports grant` or `ports revoke` names, of the computer it names.
fn portRangeOf(p: *const Parsed, comptime action: Action) ?api.PortRange {
    const range = rangeOf(p.text(action, "ports")) orelse return null;
    return .{ .computer = @fromBackingInt(p.number(action, "computer")), .first = range.first, .last = range.last };
}

fn portsGrant(s: *Session, p: *const Parsed) RunError!?Failure {
    const r = portRangeOf(p, .ports_grant) orelse return notTaken(.ports_grant, .invalid_input);
    return mutate(s, &.{ .ports = .{ .grant = r } });
}

fn portsRevoke(s: *Session, p: *const Parsed) RunError!?Failure {
    const r = portRangeOf(p, .ports_revoke) orelse return notTaken(.ports_revoke, .invalid_input);
    return mutate(s, &.{ .ports = .{ .revoke = r } });
}

/// `ports list`: the ports opened on your Mac with their address, then the listeners each
/// computer reports, then the pre-grants.
fn portsList(s: *Session, p: *const Parsed) RunError!?Failure {
    const action: Action = .ports_list;
    const payload: api.ReadActionPayload(.ports, .list) = .{ .computer = if (p.optNumber(action, "computer")) |id| @fromBackingInt(id) else null };
    const list = switch (try readAnswer(try s.reads(), action, &payload)) {
        .ok => |v| v,
        .refused => |code| return .{ .refused = code },
    };
    const out = s.world.out;
    if (s.json) {
        for (list.rows.constSlice()) |row| try jsonl.line(out, table.PortsLine, &.{ .port = row });
        for (list.listeners.constSlice()) |row| try jsonl.line(out, table.PortsLine, &.{ .listener = row });
        for (list.grants.constSlice()) |row| try jsonl.line(out, table.PortsLine, &.{ .grant = row });
        return null;
    }
    if (list.rows.len + list.listeners.len + list.grants.len == 0) {
        try out.print("{s}\n", .{table.specOf(action).empty});
        return null;
    }
    for (list.rows.constSlice()) |*row| try text.writePort(out, row, s.machine());
    for (list.listeners.constSlice()) |*row| try text.writeListener(out, row);
    for (list.grants.constSlice()) |row| try text.writeGrant(out, row);
    return null;
}

/// `network list-asks`: the open lines of one computer's ask, or of each computer's in turn, each
/// with the revision that answers it. The engine takes an answer on the ask's revision, which it
/// tells of one computer at a time; a line of its own holds that of its own last change. So each
/// ask is read by itself, its lines and its revision at one time: a line is never printed with a
/// revision it changed after.
fn asksList(s: *Session, p: *const Parsed) RunError!?Failure {
    const action: Action = .network_list_asks;
    const gpa = s.world.gpa;
    const one: ?api.ComputerId = if (p.optNumber(action, "computer")) |id| @fromBackingInt(id) else null;
    const reader = try s.reads();
    // In the order of the first line of each.
    var asked: std.ArrayList(api.ComputerId) = .empty;
    defer asked.deinit(gpa);
    const shown = try gpa.create(api.AskList);
    defer gpa.destroy(shown);
    shown.revision = 0;
    shown.rows.len = 0;
    if (one) |id| try asked.append(gpa, id) else switch (try readAnswer(reader, action, &.{ .computer = null })) {
        .ok => |every| {
            shown.revision = every.revision;
            for (every.rows.constSlice()) |*row| {
                if (std.mem.indexOfScalar(api.ComputerId, asked.items, row.computer) == null) try asked.append(gpa, row.computer);
            }
        },
        .refused => |code| return .{ .refused = code },
    }
    for (asked.items) |id| {
        const held = switch (try readAnswer(reader, action, &.{ .computer = id })) {
            .ok => |v| v,
            .refused => |code| {
                // Dropped since the first read: it asks nothing any more.
                if (one == null and failure.isUnknownComputer(code)) continue;
                return .{ .refused = code };
            },
        };
        if (one != null) shown.revision = held.revision;
        for (held.rows.constSlice()) |*row| {
            // Lines opened between two reads may be more than the engine holds at one time.
            shown.rows.append(row.*) catch |err| switch (err) {
                error.Full => break,
            };
            shown.rows.items[shown.rows.len - 1].revision = held.revision;
        }
    }
    try showOne(s, action, shown);
    return null;
}

/// The whole state, which comes in several messages.
fn snapshot(s: *Session) RunError!?Failure {
    const got = try (try s.reads()).snapshot();
    const p = switch (got) {
        .ok => |p| p,
        .refused => |code| return .{ .refused = code },
    };
    defer s.world.gpa.destroy(p);
    try showOne(s, .engine_snapshot, p);
    return null;
}

/// `engine stop`: stops the engine cleanly when idle, or immediately with `--force`.
fn stopEngine(s: *Session, p: *const Parsed) RunError!?Failure {
    const force = p.isOn(.engine_stop, "force");
    const reply = try (try s.reads()).stopEngine(force, false);
    switch (reply) {
        .stopping => {
            const out_line: table.EngineStopLine = .{ .stopping = true };
            if (s.json) {
                try jsonl.line(s.world.out, table.EngineStopLine, &out_line);
            } else {
                try s.world.out.writeAll("Stopping Ravine's engine.\n");
            }
            return null;
        },
        .refused => |code| return .{ .refused = code },
    }
}

/// `secrets add`: the value is read, sent once, and wiped, whatever happens. It is never
/// printed: what the engine accepted holds the secret's id, name and hosts. Nobody is asked for
/// a value nothing can take: the parser held the name and the hosts to the engine's rules, the
/// source is checked, and the engine is reached, before the value is asked for or read.
fn secretsAdd(s: *Session, p: *const Parsed) RunError!?Failure {
    const world = s.world;
    const name = p.text(.secrets_add, "name");
    const source: secret_input.Source = if (p.isOn(.secrets_add, "value_stdin"))
        .{ .fd = world.stdin }
    else if (p.optNumber(.secrets_add, "value_fd")) |fd|
        .{ .fd = std.math.cast(sys.Fd, fd) orelse return notTaken(.secrets_add, .invalid_input) }
    else
        .{ .prompt = world.stdin };
    // The descriptor is checked before the engine's socket is opened, which could otherwise take
    // its number.
    switch (source) {
        .prompt => |fd| if (!secret_input.isTerminal(fd)) return .not_a_terminal,
        .fd => |fd| if (!sys.isOpen(fd)) return badUsage(.secrets_add, if (p.optNumber(.secrets_add, "value_fd")) |n| .{ .closed_fd = n } else .closed_stdin),
    }
    _ = try s.calls();

    var buf: secret_input.Buffer = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const value = secret_input.read(&buf, source, world.err, name) catch |err| switch (err) {
        error.Empty => return .secret_value_empty,
        error.TooLong => return .secret_value_too_long,
        error.MoreThanOneLine => return .secret_value_lines,
        error.Interrupted => return error.Interrupted,
        error.Quit => return error.Quit,
        error.NotATerminal => return .not_a_terminal,
        error.ReadFailed => return .read_failed,
        error.WriteFailed => return error.WriteFailed,
    };
    const secret_name = api.SecretName.init(name) catch |err| switch (err) {
        error.TooLong => return notTaken(.secrets_add, .invalid_input),
    };
    var payload: api.SecretAdd = .{ .name = secret_name, .allowed_hosts = .{}, .value = .{} };
    var given: [parse.most_max][]const u8 = undefined;
    for (p.texts(.secrets_add, "host", &given)) |h| {
        const allowed = api.Host.init(h) catch |err| switch (err) {
            error.TooLong => return notTaken(.secrets_add, .invalid_host),
        };
        payload.allowed_hosts.append(allowed) catch |err| switch (err) {
            // The table takes no more hosts than a secret holds.
            error.Full => return notTaken(.secrets_add, .invalid_input),
        };
    }
    var c = callOf(.secrets_add, &payload);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&c));
    // The value is copied once, into the call, which is wiped: never into a payload of its own.
    const into = &api.caseOf(api.SecretsMutation, "add", api.caseOf(api.MutationCall, "secrets", &c)).value;
    if (value.len > into.bytes.len) return .secret_value_too_long;
    @memcpy(into.bytes[0..value.len], value);
    into.len = @intCast(value.len);
    // The bytes read are wiped as soon as the call holds them, before the engine is waited on
    // (`mvp-api-v2`): the call is the one copy left, and it is wiped when this returns.
    std.crypto.secureZero(u8, &buf);
    return mutate(s, &c);
}

/// Streams every page of line-oriented JSONL reads (`record query` or `record opinions`), reusing
/// a single arena across all lines and pages when rendering human text.
fn streamLinePages(s: *Session, comptime action: Action, comptime PagesT: type, query: PagesT.QueryType, comptime writeLineFn: fn (*std.heap.ArenaAllocator, *Writer, []const u8, usize) (text.Error || error{OutOfMemory})!void) RunError!?Failure {
    var pages = PagesT.init(try s.reads(), query);
    defer pages.deinit();
    var arena: std.heap.ArenaAllocator = .init(s.world.gpa);
    defer arena.deinit();
    var printed: usize = 0;
    while (try pages.next()) |got| {
        const lines = switch (got) {
            .ok => |t| t,
            .refused => |code| return .{ .refused = code },
        };
        if (s.json) {
            try io.printable.writeSafeJson(s.world.out, lines);
            continue;
        }
        var it = std.mem.splitScalar(u8, lines, '\n');
        while (it.next()) |l| {
            if (l.len == 0) continue;
            try writeLineFn(&arena, s.world.out, l, s.world.width);
            printed += 1;
        }
    }
    if (!s.json and printed == 0) try s.world.out.print("{s}\n", .{table.specOf(action).empty});
    return null;
}

/// `record query`: its kinds as one mask, and every page of its lines. With `--json` the lines
/// go out as the record stores them, at the record's own version.
fn recordQuery(s: *Session, p: *const Parsed) RunError!?Failure {
    var kinds: [parse.most_max]api.RecordKind = undefined;
    const chosen = p.choices(.record_query, "kind", api.RecordKind, &kinds);
    var mask: ?u64 = null;
    for (chosen) |k| mask = (mask orelse 0) | (@as(u64, 1) << @backingInt(k));
    const payload: api.RecordQuery = .{
        .computer = if (p.optNumber(.record_query, "computer")) |n| @fromBackingInt(n) else null,
        .since_ns = p.optTime(.record_query, "since"),
        .until_ns = p.optTime(.record_query, "until"),
        .kinds = mask,
        .is = p.choice(.record_query, "is", api.RecordIs),
        .limit = if (p.optNumber(.record_query, "limit")) |n| std.math.cast(u32, n) orelse return notTaken(.record_query, .invalid_input) else null,
        .after_seq = p.optNumber(.record_query, "after"),
    };
    return streamLinePages(s, .record_query, client_mod.RecordPages, payload, text.writeRecordLineWith);
}

/// `record opinions`: every page of matcher opinions for one computer, stored apart from the
/// record (`opinions.jsonl`). With `--json`, lines go out as stored (escaped for terminal safety).
fn recordOpinions(s: *Session, p: *const Parsed) RunError!?Failure {
    const payload: api.OpinionsQuery = .{
        .computer = @fromBackingInt(p.number(.record_opinions, "computer")),
        .limit = if (p.optNumber(.record_opinions, "limit")) |n| std.math.cast(u32, n) orelse return notTaken(.record_opinions, .invalid_input) else null,
        .after_line = p.optNumber(.record_opinions, "after"),
    };
    return streamLinePages(s, .record_opinions, client_mod.OpinionsPages, payload, text.writeOpinionLineWith);
}

/// The receipt `receipts get` and `receipts export` name: by its id, or as the span between two
/// checkpoints. The parser took one form whole.
fn receiptTarget(comptime action: Action, p: *const Parsed) api.ReceiptGet {
    if (p.optNumber(action, "receipt")) |receipt| return .{ .by_id = @fromBackingInt(receipt) };
    return .{ .between = .{
        .computer = @fromBackingInt(p.optNumber(action, "computer").?),
        .from = @fromBackingInt(p.optNumber(action, "from").?),
        .to = @fromBackingInt(p.optNumber(action, "to").?),
    } };
}

/// `receipts get`: the receipt, its facts kept apart from its gaps; as text, with the note of
/// the facts it does not list, and the export that holds them, named as it was asked for.
fn receiptsGet(s: *Session, p: *const Parsed) RunError!?Failure {
    const target = receiptTarget(.receipts_get, p);
    const v = switch (try readAnswer(try s.reads(), .receipts_get, &target)) {
        .ok => |v| v,
        .refused => |code| return .{ .refused = code },
    };
    if (s.json) try jsonl.line(s.world.out, api.Receipt, v) else try text.writeReceipt(s.world.out, v, &target, s.world.width, s.machine());
    return null;
}

fn receiptsExport(s: *Session, p: *const Parsed) RunError!?Failure {
    const format = p.choice(.receipts_export, "format", api.ExportFormat);
    var path_buf: sys.PathBuf = undefined;
    const dest: ?api.Path = if (p.optText(.receipts_export, "dest_path")) |given| blk: {
        // The engine writes the path on the machine it runs on.
        if (s.host != null) return .path_on_another_host;
        const problem: parse.Problem = switch (destPath(&path_buf, s.world.cwd, given)) {
            .ok => |path| if (api.Path.init(path)) |taken| break :blk taken else |err| switch (err) {
                error.TooLong => .{ .path_too_long = paramOf(.receipts_export, "dest_path") },
            },
            .no_such_dir => .{ .no_such_dir = given },
            .too_long => .{ .path_too_long = paramOf(.receipts_export, "dest_path") },
        };
        return badUsage(.receipts_export, problem);
    } else null;
    switch (format) {
        // The parser held the command line to the table's needs: kept here for a caller that
        // did not.
        .bundle => if (dest == null) return badUsage(.receipts_export, .{ .needs = &table.specOf(.receipts_export).needs[0] }),
        .markdown, .jsonl => {},
    }
    const payload: api.ReceiptExport = .{
        .target = receiptTarget(.receipts_export, p),
        .format = format,
        .include_record = p.isOn(.receipts_export, "include_record"),
        .include_diffs = p.isOn(.receipts_export, "include_diffs"),
        .dest_path = dest,
    };
    const got = try (try s.reads()).readActionBorrowed(.receipts, .@"export", &payload);
    defer got.deinit(s.world.gpa);
    const out = s.world.out;
    switch (got) {
        // The engine's bytes, as the C interface hands them to the app.
        // They are escaped already by an engine that is what it says it is: escaped here, they are
        // the same bytes, and those of any other engine are no command to the terminal.
        .bytes => |bytes| if (s.json) try jsonl.exportText(out, bytes) else try text.writeLines(out, bytes, switch (format) {
            .markdown, .bundle => .text,
            .jsonl => .json,
        }),
        .reply => |r| {
            const x = switch (client_mod.replyAs(.receipts_export, r)) {
                .answer => |x| x,
                .refused => |code| return .{ .refused = code },
                .other => return error.ProtocolViolation,
            };
            const where = switch (api.tagOf(api.ExportResult, x)) {
                .written => api.caseOf(api.ExportResult, "written", x).slice(),
                // Text comes in parts, which the client puts together.
                .text => return error.ProtocolViolation,
            };
            if (s.json) try jsonl.exportWritten(out, where) else {
                try out.writeAll("The engine wrote the receipt at ");
                try text.writeEscaped(out, where);
                try out.writeAll(".\n");
            }
        },
    }
    return null;
}

/// `panels list`: a line for each panel the engine lists, or a table of them.
fn panelsList(s: *Session, p: *const Parsed) RunError!?Failure {
    const payload: api.ReadActionPayload(.panels, .list) = .{ .where = p.optChoice(.panels_list, "where", api.PanelWhere) };
    const bytes = switch (try readChunkedText(s, .panels_list, &payload)) {
        .text => |t| t,
        .refused => |code| return .{ .refused = code },
    };
    defer s.world.gpa.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(s.world.gpa);
    defer arena.deinit();
    const answer = std.json.parseFromSliceLeaky(struct { panels: []const table.PanelRow }, arena.allocator(), bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The engine writes the list it answers with: any other text is no answer.
        error.SyntaxError,
        error.UnexpectedEndOfInput,
        error.BufferUnderrun,
        error.ValueTooLong,
        error.Overflow,
        error.InvalidCharacter,
        error.InvalidNumber,
        error.InvalidEnumTag,
        error.DuplicateField,
        error.UnknownField,
        error.MissingField,
        error.LengthMismatch,
        error.UnexpectedToken,
        => return error.ProtocolViolation,
    };
    var t: text.Table(table.PanelRow) = .init(s.world.gpa);
    defer t.deinit();
    for (answer.panels) |*row| {
        if (s.json) try jsonl.line(s.world.out, table.PanelRow, row) else try t.add(row);
    }
    if (!s.json) try t.print(s.world.out, table.specOf(.panels_list).empty);
    return null;
}

/// `panels show`: the panel as the engine folded it; with `--json`, one line of its JSON as the
/// engine wrote it, the form's `"v"` first.
fn panelsShow(s: *Session, p: *const Parsed) RunError!?Failure {
    const payload: api.PanelShow = .{
        .computer = @fromBackingInt(p.number(.panels_show, "computer")),
        // The parser held each text to the bound of its field.
        .extension = api.ExtensionId.init(p.text(.panels_show, "extension")) catch |err| switch (err) {
            error.TooLong => return notTaken(.panels_show, .invalid_input),
        },
        .panel = api.PanelId.init(p.text(.panels_show, "panel")) catch |err| switch (err) {
            error.TooLong => return notTaken(.panels_show, .invalid_input),
        },
    };
    const bytes = switch (try readChunkedText(s, .panels_show, &payload)) {
        .text => |t| t,
        .refused => |code| return .{ .refused = code },
    };
    defer s.world.gpa.free(bytes);
    // The engine writes one JSON object: any other text is no answer.
    if (bytes.len < 2 or bytes[0] != '{') return error.ProtocolViolation;
    if (s.json) {
        try jsonl.panelLine(s.world.out, bytes);
        return null;
    }
    text.writePanel(s.world.gpa, s.world.out, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => return error.WriteFailed,
        error.NotAPanel => return error.ProtocolViolation,
    };
    return null;
}

/// Where an export is written, as the engine takes a path: absolute, with no `.`, `..` or
/// trailing `/`, and through no link, as `realpath` finds the directory of what `given` names,
/// from `cwd` when it is relative.
const Dest = union(enum) { ok: []const u8, no_such_dir, too_long };

fn destPath(buf: *sys.PathBuf, cwd: ?[]const u8, given: []const u8) Dest {
    var joined_buf: sys.PathBuf = undefined;
    const joined = (if (given[0] == '/')
        sys.pathZ(&joined_buf, "{s}", .{given})
    else
        sys.pathZ(&joined_buf, "{s}/{s}", .{ cwd orelse return .no_such_dir, given })) catch |err| switch (err) {
        error.NameTooLong => return .too_long,
    };
    // A trailing `/` names the directory before it.
    var path: []const u8 = joined;
    while (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    const base = std.fs.path.basename(path);
    var real_buf: [sys.path_max]u8 = undefined;
    // `.` and `..` name a directory that must be there: it is found whole.
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
        var whole_buf: sys.PathBuf = undefined;
        const whole = sys.pathZ(&whole_buf, "{s}", .{path}) catch |err| switch (err) {
            error.NameTooLong => return .too_long,
        };
        const real = sys.realpath(whole, &real_buf) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return .no_such_dir,
            error.NameTooLong => return .too_long,
        };
        const out = sys.pathZ(buf, "{s}", .{real}) catch |err| switch (err) {
            error.NameTooLong => return .too_long,
        };
        return .{ .ok = out };
    }
    var dir_buf: sys.PathBuf = undefined;
    const dir = sys.pathZ(&dir_buf, "{s}", .{std.fs.path.dirname(path) orelse "/"}) catch |err| switch (err) {
        error.NameTooLong => return .too_long,
    };
    const real = sys.realpath(dir, &real_buf) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return .no_such_dir,
        error.NameTooLong => return .too_long,
    };
    const out = sys.pathZ(buf, "{s}/{s}", .{ if (std.mem.eql(u8, real, "/")) "" else real, base }) catch |err| switch (err) {
        error.NameTooLong => return .too_long,
    };
    return .{ .ok = out };
}

// ---------------------------------------------------------------------------------------------
// Files imported from your Mac
// ---------------------------------------------------------------------------------------------

/// What `computers import` and `computers setup --import` copy: `given` made absolute from the
/// current directory and resolved through its links as `realpath` finds it, and the place in
/// the computer's home, the last name of the path when `--to` is not given.
fn importSpec(s: *Session, comptime action: Action, p: *const Parsed, given_as: *const Param, given: []const u8) union(enum) { spec: api.ImportSpec, failure: Failure } {
    var joined_buf: sys.PathBuf = undefined;
    const joined = (if (given[0] == '/')
        sys.pathZ(&joined_buf, "{s}", .{given})
    else if (s.world.cwd) |cwd|
        sys.pathZ(&joined_buf, "{s}/{s}", .{ cwd, given })
    else
        return .{ .failure = notTaken(action, .source_unreadable) }) catch |err| switch (err) {
        error.NameTooLong => return .{ .failure = badUsage(action, .{ .path_too_long = given_as }) },
    };
    var real_buf: [sys.path_max]u8 = undefined;
    const real = sys.realpath(joined, &real_buf) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return .{ .failure = notTaken(action, .source_unreadable) },
        error.NameTooLong => return .{ .failure = badUsage(action, .{ .path_too_long = given_as }) },
    };
    const source = api.Path.init(real) catch |err| switch (err) {
        error.TooLong => return .{ .failure = badUsage(action, .{ .path_too_long = given_as }) },
    };
    // The root itself is a destination nobody can name: the last name of `/` is none.
    const dest_text = p.optText(action, "to") orelse std.fs.path.basename(real);
    const dest = api.GuestPath.init(dest_text) catch |err| switch (err) {
        error.TooLong => return .{ .failure = notTaken(action, .invalid_input) },
    };
    if (!engine.core.input.validGuestPath(dest.slice())) return .{ .failure = notTaken(action, .invalid_input) };
    return .{ .spec = .{
        .source = source,
        .dest = dest,
        .include_ignored = p.isOn(action, "include_ignored"),
        .include_env = p.isOn(action, "include_env"),
        .https_remotes = p.isOn(action, "https_remotes"),
    } };
}

/// The parameter `name` of `action`.
fn paramOf(comptime action: Action, comptime name: []const u8) *const Param {
    const at = comptime for (table.specOf(action).params, 0..) |p, i| {
        if (std.mem.eql(u8, p.name, name)) break i;
    } else @compileError(@tagName(action) ++ " has no parameter " ++ name);
    return &table.specOf(action).params[at];
}

/// A flag of an import given to `computers setup`: without `--import` it imports nothing.
fn importFlagGiven(p: *const Parsed) ?*const Param {
    for (table.specOf(.computers_setup).params, p.slots[0..table.specOf(.computers_setup).params.len]) |*pm, *slot| {
        if (slot.len == 0) continue;
        for ([_][]const u8{ "to", "include_ignored", "include_env", "https_remotes" }) |name| {
            if (std.mem.eql(u8, pm.name, name)) return pm;
        }
    }
    return null;
}

/// `computers setup`: with `--import`, the computer is set up, started, and the copy made, one
/// after the other in the engine; the command waits for the copy's line and prints it. With
/// `--recipe`, the computer is made from a registered recipe (`setupFromRecipe`).
fn computersSetup(s: *Session, p: *const Parsed) RunError!?Failure {
    const name = api.ComputerName.init(p.text(.computers_setup, "name")) catch |err| switch (err) {
        error.TooLong => return notTaken(.computers_setup, .invalid_input),
    };
    const mode = p.choice(.computers_setup, "network_mode", api.NetworkMode);
    if (p.optText(.computers_setup, "recipe")) |recipe_name| {
        // The parser refuses `--import` beside it; its flags alone import nothing either.
        if (importFlagGiven(p)) |pm| return badUsage(.computers_setup, .{ .exclusive = .{ paramOf(.computers_setup, "recipe"), pm } });
        return setupFromRecipe(s, name, mode, recipe_name);
    }
    const given = p.optText(.computers_setup, "import") orelse {
        if (importFlagGiven(p)) |pm| {
            _ = pm;
            return badUsage(.computers_setup, .{ .missing = paramOf(.computers_setup, "import") });
        }
        const c: api.MutationCall = .{ .computers = .{ .setup = .{ .name = name, .network_mode = mode, .copy_in = null } } };
        return mutate(s, &c);
    };
    // The path is one of the machine the engine runs on.
    if (s.host != null) return .path_on_another_host;
    const spec = switch (importSpec(s, .computers_setup, p, paramOf(.computers_setup, "import"), given)) {
        .spec => |x| x,
        .failure => |f| return f,
    };
    const c: api.MutationCall = .{ .computers = .{ .setup = .{ .name = name, .network_mode = mode, .copy_in = spec } } };
    return importAndWait(s, &c);
}

/// What is added to what a server's own `ravine` said, given the server's name and its flag.
pub const said_on_server = "The server {s} said this: a ravine command it gives is run here with{f}.";

/// The flag that names `server`, as `said_on_server` takes it.
pub fn flagOf(server: []const u8) text.Machine.Flag {
    return .{ .server = server };
}

/// `computers setup --recipe` (`made-from-a-recipe`, `recipe-names-its-needs`): a computer made
/// from a registered recipe, on this machine or on the registered host the command line names.
///
/// 1. The recipe is read with its lock and planned for the machine's architecture: one that
///    gives no plan says every line it cannot use, and nothing is built or made.
/// 2. Its disk is kept on that machine, built once in a computer with no secret when it is not.
/// 3. A copy of the kept disk, with a token of its own, is laid as the claim of the computer's
///    name, and the engine is asked for the setup: its driver puts the copy in the computer's
///    folder. A computer that did not get it is dropped: none is made from the base system in
///    the recipe's place.
/// 4. Each host the recipe allows is allowed, one after the other, as `network allow-host`
///    does. The secrets it needs are named, each with the command that attaches it: none is
///    attached here.
///
/// On a registered host, the host's own `ravine` does all of it beside its engine, once the
/// recipe and its lock are sent there (`recipe.setupOnHost`).
fn setupFromRecipe(s: *Session, name: api.ComputerName, mode: api.NetworkMode, recipe_name: []const u8) RunError!?Failure {
    const world = s.world;
    const gpa = world.gpa;
    if (!recipes.store.validName(recipe_name)) return .{ .recipe = .invalid_recipe_name };
    if (s.host) |host| {
        const failed = try recipe.setupOnHost(world, s.data, host, name.slice(), @tagName(mode), recipe_name, s.json);
        // The server's own `ravine` made the computer, or said why not: it knows no name of the
        // server to put in the commands it gives.
        if (if (failed) |f| failure.saidOnServer(f) else true) {
            var buf: [256]u8 = undefined;
            const note = std.fmt.bufPrint(&buf, said_on_server, .{ host, flagOf(host) }) catch |err| switch (err) {
                error.NoSpaceLeft => return failed,
            };
            if (s.json) try jsonl.noticeLine(world.err, "said_on_server", note) else try world.err.print("{s}\n", .{note});
        }
        return failed;
    }

    // A name the engine would refuse is refused before the recipe is built, by the name the
    // engine gives it. It is asked with a read, which opens no session: a build may take long.
    if (try computerNamed(s, &name)) |*row| return nameTaken(row);

    var ready = switch (try recipe.ready(world, s.data, recipe_name, s.json)) {
        .ready => |r| r,
        .failed => |f| return f,
    };
    defer ready.deinit(gpa);
    const plan = ready.plan();
    if (stopAsked(world)) return .{ .recipe = .recipe_cancelled };
    if (!s.json) {
        try world.out.print("Recipe {s} is ready: its disk {s}.\n", .{ recipe_name, if (ready.built()) "was built" else "is kept" });
        try world.out.flush();
    }

    const setup: api.MutationCall = .{ .computers = .{ .setup = .{ .name = name, .network_mode = mode, .copy_in = null } } };
    const cl = try s.calls();
    if (unsent(cl, &setup)) |failed| return failed;
    // Opened before the setup is asked, so its end is told on it. The build may have taken
    // long: the name is looked at again, since with no computer of it no setup waits for a
    // stamp left under it (`recipes.claim`).
    const f = try s.follows();
    defer f.close();
    for (f.view().computers.constSlice()) |*row| {
        if (row.name.eql(&name)) return nameTaken(row);
    }
    var claim = switch (try ready.claim(world, s.data, name.slice())) {
        .laid => |c| c,
        .failed => |failed| return failed,
    };
    // Let go with its stamp removed, unless the engine took the setup and its end is not known.
    var left = false;
    defer if (!left) claim.release(gpa);

    // A signal that came since the build ended, while the disk was checked or copied, only set
    // the flag. The last look before the engine is asked: nothing is made for a stopped command.
    if (stopAsked(world)) return .{ .recipe = .recipe_cancelled };
    const reply = cl.call(&setup) catch |err| {
        // The engine may have taken the setup: the computer of this name, if it holds one now,
        // is the one the stamp is for.
        if (computerNamed(s, &name)) |found| {
            if (found) |made| {
                claim.asked(@backingInt(made.id)) catch |e| switch (e) {
                    error.IoFailed => {},
                };
                claim.leave();
                left = true;
            }
        } else |_| switch (err) {
            error.OutcomeUnknown => {
                // A stamp left under the name could be taken by an unrelated setup later.
                const note = try std.fmt.allocPrint(gpa, "The engine could not be asked whether it took the setup. If ravine computers list shows {s} later, it may be made from the base system and not from recipe {s}: ravine computers drop {s} removes it.", .{ name.slice(), recipe_name, name.slice() });
                defer gpa.free(note);
                if (s.json) try jsonl.noticeLine(world.err, "may_lack_recipe", note) else try world.err.print("{s}\n", .{note});
            },
            error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => {},
        }
        return err;
    };
    const made: api.ComputerAccepted = switch (reply) {
        .refused => |code| return refusal(s, &setup, code),
        .accepted => |*a| blk: {
            try showAccepted(s, a);
            break :blk switch (a.*) {
                .computer => |x| x,
                .unchanged, .op, .secret, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port, .ask_dismissed, .extension_removed, .ports_granted, .ports_revoked => return error.ProtocolViolation,
            };
        },
    };
    const id = @backingInt(made.computer);
    // From here the stamp is this computer's, whether or not this command sees it placed.
    claim.asked(id) catch |err| switch (err) {
        // The claim is live while this command waits: the setup takes it all the same.
        error.IoFailed => {},
    };
    try world.out.flush();
    const ended = operationEnded(s, f, made.op) catch |err| {
        claim.leave();
        left = true;
        return err;
    };
    switch (ended) {
        .done => {},
        // The engine removed the computer it could not set up.
        .failed => |code| return .{ .refused = code },
        .unknown => {
            claim.leave();
            left = true;
            return .outcome_unknown;
        },
    }

    if (!claim.placed(s.data, id)) {
        // Set up from the base system, by an engine that takes no claim: not what was asked.
        const drop: api.MutationCall = .{ .computers = .{ .drop = .{ .computer = made.computer } } };
        const dropped = switch (cl.call(&drop) catch return .{ .recipe = .recipe_not_stamped_kept }) {
            .accepted => true,
            .refused => false,
        };
        return .{ .recipe = if (dropped) .recipe_not_stamped else .recipe_not_stamped_kept };
    }

    // The recipe's rules are switched on: one widening of a computer at a time.
    for (plan.allow()) |entry| {
        const host = api.Host.init(entry.text) catch |err| switch (err) {
            error.TooLong => return notTaken(.network_allow_host, .invalid_host),
        };
        if (try inForce(s, f, .allow, made.computer, &host)) |bad| {
            try warn(s, .host_not_allowed, id, &host, "Computer {d} is made from recipe {s}, but {s} is not allowed yet: ravine network allow-host {d} {s} allows it.", .{ id, recipe_name, host.slice(), id, host.slice() });
            return bad;
        }
    }
    if (!s.json) {
        try world.out.print("Computer {d} is made from recipe {s}", .{ id, recipe_name });
        const allowed = plan.allow();
        if (allowed.len == 0) try world.out.writeAll(".\n") else {
            try world.out.writeAll(", and may reach ");
            for (allowed, 0..) |entry, i| {
                if (i != 0) try world.out.writeAll(if (i + 1 == allowed.len) " and " else ", ");
                try world.out.writeAll(entry.text);
            }
            try world.out.writeAll(switch (mode) {
                .limited => ".\n",
                .open => ": its network is open, so it reaches every other host too.\n",
                .closed => " once its network is limited: it is closed now.\n",
            });
        }
    }
    // The secrets it needs are named, never attached: attaching one is the person's own yes.
    for (plan.secrets()) |entry| {
        const needed = entry.text;
        const env_var = if (engine.core.input.validEnvVar(needed)) needed else "<ENV_VAR>";
        var held: ?api.SecretId = null;
        for (f.view().secrets.constSlice()) |*row| {
            if (std.mem.eql(u8, row.name.slice(), needed)) held = row.id;
        }
        if (held) |secret| {
            try warn(s, .secret_needed, id, null, "Recipe {s} needs the secret {s}, which computer {d} does not have yet: ravine secrets attach {d} {d} {s} attaches it.", .{ recipe_name, needed, id, @backingInt(secret), id, env_var });
        } else {
            try warn(s, .secret_needed, id, null, "Recipe {s} needs the secret {s}, which Ravine does not hold: add it with ravine secrets add {s} --host <host> --value-stdin, then attach it with ravine secrets attach <secret> {d} {s}.", .{ recipe_name, needed, needed, id, env_var });
        }
    }
    return null;
}

/// The computer the engine holds under `name`, if it holds one.
fn computerNamed(s: *Session, name: *const api.ComputerName) RunError!?api.ComputerSummary {
    const list = switch (try readAnswer(try s.reads(), .computers_list, &{})) {
        .ok => |v| v,
        .refused => return error.ProtocolViolation,
    };
    for (list.rows.constSlice()) |*row| {
        if (row.name.eql(name)) return row.*;
    }
    return null;
}

/// Whether a signal asked this command to stop.
fn stopAsked(world: *const World) bool {
    const stop = world.stop orelse return false;
    return stop.load(.acquire);
}

/// How an operation waited for ended.
const Ended = union(enum) {
    done,
    failed: api.ErrorCode,
    /// It ended while this command was not told, or the engine went away for too long.
    unknown,
};

const PollOutcome = union(enum) {
    stopped,
    retry,
    unreachable_exhausted,
    update: client_mod.Update,
};

/// Polls `f` once for at most `wait_ms`, honoring `world.stop`, updating `world.follow_fd`, and
/// sleeping/counting retries on transient `EngineUnreachable` (for an engine restart).
fn pollNext(s: *const Session, f: *Follower, wait_ms: u64, tries: *u32) RunError!PollOutcome {
    const world = s.world;
    if (world.stop) |stop| {
        if (stop.load(.acquire)) return .stopped;
    }
    if (world.follow_fd) |slot| slot.store(f.waitFd() orelse -1, .release);
    const update = f.poll(@intCast(wait_ms)) catch |err| switch (err) {
        error.EngineUnreachable => {
            tries.* += 1;
            if (tries.* > world.follow_retries) return .unreachable_exhausted;
            sys.sleepMs(100);
            return .retry;
        },
        error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |e| return e,
    };
    tries.* = 0;
    return .{ .update = update };
}

/// Waits on `f`, opened before the operation `op` was asked, until `op` ends.
fn operationEnded(s: *Session, f: *Follower, op: api.OperationId) RunError!Ended {
    var tries: u32 = 0;
    while (true) {
        const update = switch (try pollNext(s, f, look_ms, &tries)) {
            .stopped, .unreachable_exhausted => return .unknown,
            .retry => continue,
            .update => |u| u,
        };
        switch (update) {
            .none => {},
            .events => for (f.applied.items) |*record| {
                const e = eventCase("operation_finished", &record.event) orelse continue;
                if (e.op == op) return switch (e.outcome) {
                    .done => .done,
                    .failed => |code| .{ .failed = code },
                };
            },
            // What happened meanwhile was not told: an operation no longer under way ended unseen.
            .resynced => if (!operationUnderWay(f.view(), op)) return .unknown,
        }
    }
}

/// `computers import`: the copy into a running computer, waited for.
fn computersImport(s: *Session, p: *const Parsed) RunError!?Failure {
    const computer: api.ComputerId = @fromBackingInt(p.number(.computers_import, "computer"));
    // The path is one of the machine the engine runs on.
    if (s.host != null) return .path_on_another_host;
    const spec = switch (importSpec(s, .computers_import, p, paramOf(.computers_import, "path"), p.text(.computers_import, "path"))) {
        .spec => |x| x,
        .failure => |f| return f,
    };
    const c: api.MutationCall = .{ .computers = .{ .import = .{ .computer = computer, .spec = spec } } };
    return importAndWait(s, &c);
}

/// Asks for `c`, prints what was accepted, and waits for the line that tells the copy's end:
/// the import's, or the copy-in's whose setup or start ended with no import. Prints it, or the
/// failure it names. Ctrl-C stops the wait, never the copy, and the command ends as one stopped
/// before its answer (130): a script must not take the copy for done.
fn importAndWait(s: *Session, c: *const api.MutationCall) RunError!?Failure {
    const world = s.world;
    _ = try s.calls();
    // Opened before the call, so no event of the copy comes before it.
    const f = try s.follows();
    defer f.close();
    // An import is waited for by its operation: a line of another import of the same computer,
    // asked by another client before this one, is not this copy's end. A copy-in's line comes
    // from its setup, its start or its import, each its own operation, so it is waited for by
    // the computer its setup made, which no other copy holds meanwhile.
    var op: ?api.OperationId = null;
    const computer: api.ComputerId = switch (try ask(s, c)) {
        .failed => |failed| return failed,
        .accepted => |a| switch (a) {
            .computer => |x| x.computer,
            .op => |id| switch (c.*) {
                .computers => |*cc| switch (cc.*) {
                    .import => |*i| inner: {
                        op = id;
                        break :inner i.computer;
                    },
                    .setup, .start, .stop, .pause, .@"resume", .drop => return error.ProtocolViolation,
                },
                .network, .secrets, .checkpoints, .links, .ports, .extensions => return error.ProtocolViolation,
            },
            .unchanged, .secret, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port, .ask_dismissed, .extension_removed, .ports_granted, .ports_revoked => return error.ProtocolViolation,
        },
    };
    try world.out.flush();
    if (world.copy_awaited) |flag| flag.store(true, .release);
    defer if (world.copy_awaited) |flag| flag.store(false, .release);
    if (world.following) |flag| flag.store(true, .release);
    defer if (world.following) |flag| flag.store(false, .release);
    defer if (world.follow_fd) |slot| slot.store(-1, .release);
    var tries: u32 = 0;
    while (true) {
        const update = switch (try pollNext(s, f, look_ms, &tries)) {
            .stopped => {
                const left = "Stopped waiting. The copy goes on in the engine: ravine engine follow tells when it ends.";
                if (s.json) try jsonl.noticeLine(world.err, "not_waited_for", left) else try world.err.writeAll(left ++ "\n");
                try world.err.flush();
                return error.Interrupted;
            },
            .retry => continue,
            .unreachable_exhausted => return .outcome_unknown,
            .update => |u| u,
        };
        switch (update) {
            .none => {},
            .events => for (f.applied.items) |*record| {
                const line = eventCase("files_imported", &record.event) orelse continue;
                if (!endsThisCopy(line, computer, op)) continue;
                if (s.json) try jsonl.line(world.out, api.FilesImported, line);
                switch (line.outcome) {
                    .done => {
                        if (!s.json) try text.writeImported(world.out, line);
                        try sayNotes(s, line, world.out, "folder_not_opened");
                        return null;
                    },
                    .failed => |code| {
                        if (std.mem.eql(u8, @tagName(code), @tagName(api.ErrorCode.source_unreadable))) try sayNotes(s, line, world.err, "import_stopped");
                        return .{ .import_failed = line.* };
                    },
                }
            },
            // What happened meanwhile was not told: a copy no longer under way ended unseen.
            .resynced => {
                const row = computerRow(f.view(), computer) orelse return .outcome_unknown;
                const under_way = row.op orelse return .outcome_unknown;
                if (op) |id| if (under_way != id) return .outcome_unknown;
            },
        }
    }
}

/// Says on `out` what the driver left of the import `line` tells of (`io.import_notes`): that Git
/// ignores the folder that was copied, then which folder it went on without, or which file of this
/// machine stopped it, and why. The record holds only how the import ended. An engine that leaves
/// nothing, as an older one, has nothing said for it. With `--json` each is a notice on standard
/// error, the last of the name `notice`.
fn sayNotes(s: *Session, line: *const api.FilesImported, out: *std.Io.Writer, notice: []const u8) RunError!void {
    const notes = try io.import_notes.read(s.world.gpa, s.data, line);
    defer notes.deinit(s.world.gpa);
    if (notes.ignored) try sayNote(s, out, "ignored_folder_copied", io.import_notes.folder_ignored);
    if (notes.words.len > 0) try sayNote(s, out, notice, notes.words);
}

fn sayNote(s: *Session, out: *std.Io.Writer, notice: []const u8, words: []const u8) RunError!void {
    if (s.json) return jsonl.noticeLine(s.world.err, notice, words);
    try io.printable.writeEscaped(out, words);
    try out.writeByte('\n');
}

/// Whether `line` tells the end of the copy waited for: of `computer`, and of operation `op`
/// when the copy is an import (a copy-in's line may come from any of its steps).
fn endsThisCopy(line: *const api.FilesImported, computer: api.ComputerId, op: ?api.OperationId) bool {
    if (line.computer != computer) return false;
    const id = op orelse return true;
    return line.op == id;
}

// ---------------------------------------------------------------------------------------------
// Attaching a secret
// ---------------------------------------------------------------------------------------------

/// How long `secrets attach` waits for each host it allows or reads to be in force.
const in_force_ms: u64 = 30_000;

/// `secrets attach`: with `--allow` and `--read`, each of the secret's hosts the computer does not
/// allow (when limited) or read yet is allowed, then read, and each change is waited for before
/// the next is asked: a change of policy is written whole, so the core takes one widening of a
/// computer at a time. The secret is attached last, unless the state shows a reason the engine may
/// refuse it: it is then sent first, and the hosts follow once it is taken. Nothing is allowed or
/// read for an attach the engine refuses. What the secret's hosts still need is said on standard
/// error, as one JSON line each with `--json`.
fn secretsAttach(s: *Session, p: *const Parsed) RunError!?Failure {
    const secret: api.SecretId = @fromBackingInt(p.number(.secrets_attach, "secret"));
    const computer: api.ComputerId = @fromBackingInt(p.number(.secrets_attach, "computer"));
    const env_var = api.EnvVar.init(p.text(.secrets_attach, "env_var")) catch |err| switch (err) {
        error.TooLong => return notTaken(.secrets_attach, .invalid_input),
    };
    if (!engine.core.input.validEnvVar(env_var.slice())) return notTaken(.secrets_attach, .invalid_input);
    const attach: api.MutationCall = .{ .secrets = .{ .attach = .{ .secret = secret, .computer = computer, .env_var = env_var } } };
    var f = try s.follows();
    defer f.close();
    const allow = p.isOn(.secrets_attach, "allow");
    const read = p.isOn(.secrets_attach, "read");
    // The state names an operation under way and not its secret, so what it shows may be another
    // secret's, which stops nothing: only the engine can say.
    const first = !attachTaken(f.view(), &attach.secrets.attach);
    if (first) {
        if (try mutate(s, &attach)) |bad| return bad;
        // The engine knows the secret and the computer, which may be newer than the state read.
        const now = try s.follows();
        f.close();
        f = now;
    }
    // Both rows are there: the engine took the attach, or `attachTaken` found them. Copy `hosts`
    // by value and re-query the computer row on every iteration so no pointer into `f.view()`
    // survives across `f.poll()`.
    const hosts = (secretRow(f.view(), secret) orelse return error.ProtocolViolation).hosts;
    const initial_limited = switch ((computerRow(f.view(), computer) orelse return error.ProtocolViolation).network_mode) {
        .limited => true,
        .open, .closed => false,
    };
    if (allow and initial_limited) for (hosts.constSlice()) |*h| {
        const cur = computerRow(f.view(), computer) orelse return .{ .refused = .unknown_computer };
        const still_limited = switch (cur.network_mode) {
            .limited => true,
            .open, .closed => false,
        };
        if (!still_limited) break;
        if (listed(&cur.hosts, h)) continue;
        if (try inForce(s, f, .allow, computer, h)) |bad| {
            // Attached already: this command is refused when it is run again.
            if (first) try sayStillNeeded(s, f, computer, &hosts, false);
            return bad;
        }
    };
    if (read) for (hosts.constSlice()) |*h| {
        const cur = computerRow(f.view(), computer) orelse return .{ .refused = .unknown_computer };
        if (listed(&cur.read_hosts, h)) continue;
        if (try inForce(s, f, .read, computer, h)) |bad| {
            if (first) try sayStillNeeded(s, f, computer, &hosts, allow and !initial_limited);
            return bad;
        }
    };
    if (!first) if (try mutate(s, &attach)) |bad| return bad;
    try sayStillNeeded(s, f, computer, &hosts, allow and !initial_limited);
    return null;
}

/// Says what the hosts of a secret attached to `computer` still need for its value to reach them, each
/// with the command that gives it. `allowed_nothing`: `--allow` was given, and the computer's network was
/// not limited.
fn sayStillNeeded(s: *Session, f: *const Follower, computer: api.ComputerId, hosts: *const api.SecretHosts, allowed_nothing: bool) RunError!void {
    const now = computerRow(f.view(), computer) orelse return;
    const id = @backingInt(computer);
    switch (now.network_mode) {
        .closed => try warn(s, .network_closed, id, null, "Computer {d}'s network is closed: the secret is sent to no host until you open or limit it.", .{id}),
        .open, .limited => {},
    }
    if (allowed_nothing) {
        try warn(s, .allow_not_limited, id, null, "Computer {d}'s network is not limited: --allow allowed nothing.", .{id});
    }
    const now_limited = switch (now.network_mode) {
        .limited => true,
        .open, .closed => false,
    };
    for (hosts.constSlice()) |*h| {
        if (now_limited and !listed(&now.hosts, h)) {
            try warn(s, .host_not_allowed, id, h, "Computer {d} does not allow {s}: run `ravine network allow-host {d} {s}{f}`.", .{ id, h.slice(), id, h.slice(), s.machine().flag() });
        }
        if (!listed(&now.read_hosts, h)) {
            try warn(s, .host_not_read, id, h, "Ravine does not read computer {d}'s traffic to {s}, so the secret is not put in place there: run `ravine network read-host {d} {s}{f}`.", .{ id, h.slice(), id, h.slice(), s.machine().flag() });
        }
    }
}

/// What a secret's hosts still need once it is attached, and what a computer made from a recipe
/// still needs, said on standard error.
const Warning = enum { network_closed, allow_not_limited, host_not_allowed, host_not_read, all_calls, secret_needed };

fn warn(s: *Session, comptime what: Warning, computer: u64, host: ?*const api.Host, comptime fmt: []const u8, args: anytype) RunError!void {
    const message = try std.fmt.allocPrint(s.world.gpa, fmt, args);
    defer s.world.gpa.free(message);
    // It names the secret's hosts, as the engine gave them.
    if (!s.json) {
        try text.writeEscaped(s.world.err, message);
        return s.world.err.writeAll("\n");
    }
    try jsonl.warningLine(s.world.err, @tagName(what), computer, if (host) |h| h.slice() else null, message);
}

/// Whether the engine takes `a` for sure in the state `view` shows, as `secrets.attach` refuses: an
/// unknown secret or computer, a computer being made or dropped, an attachment or a deletion of
/// the secret under way on it, the same secret or variable attached there already, or no room
/// for the attachment or for its operation.
fn attachTaken(view: *const Projection, a: *const api.Attach) bool {
    if (secretRow(view, a.secret) == null) return false;
    const c = computerRow(view, a.computer) orelse return false;
    if (engine.core.moves.beingMadeOrDropped(c.state)) return false;
    if (view.operations.len >= engine.core.limits.operations) return false;
    var attaches: usize = 0;
    var attaches_here: usize = 0;
    for (view.operations.constSlice()) |*op| switch (op.kind) {
        .attach_secret => {
            attaches += 1;
            if (op.computer) |on| if (on == a.computer) {
                attaches_here += 1;
            };
        },
        .setup, .start, .stop, .pause, .@"resume", .drop, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host => {},
        .detach_secret, .delete_secret, .create_checkpoint, .restore_checkpoint, .fork, .open_link, .open_port, .close_port => {},
        .change_rules, .answer_ask, .install_extension, .disable_extension, .enable_extension, .import_files, .grant_service, .revoke_service => {},
    };
    // Attachments under way count against the table, as the engine counts them.
    if (view.attachments.len + attaches >= engine.core.limits.secret_attachments) return false;
    var held: usize = attaches_here;
    for (view.attachments.constSlice()) |*row| held += @intFromBool(row.computer == a.computer);
    if (held >= engine.core.limits.secrets_per_computer) return false;
    for (view.operations.constSlice()) |*op| switch (op.kind) {
        // The view names an operation's kind and computer, not its secret: any of these may race.
        .attach_secret, .detach_secret => if (op.computer) |on| if (on == a.computer) return false,
        .delete_secret => return false,
        .setup, .start, .stop, .pause, .@"resume", .drop, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host => {},
        .create_checkpoint, .restore_checkpoint, .fork, .open_link, .open_port, .close_port, .change_rules, .answer_ask => {},
        .install_extension, .disable_extension, .enable_extension, .import_files, .grant_service, .revoke_service => {},
    };
    for (view.attachments.constSlice()) |*row| {
        if (row.computer == a.computer and (row.secret == a.secret or row.env_var.eql(&a.env_var))) return false;
    }
    return true;
}

/// Asks to allow or read `host` of `computer`, prints what was accepted, and waits until its
/// operation ends: null once it is in force or nothing had to change.
fn inForce(s: *Session, f: *Follower, comptime change: enum { allow, read }, computer: api.ComputerId, host: *const api.Host) RunError!?Failure {
    const hc: api.HostChange = .{ .computer = computer, .host = host.* };
    const c: api.MutationCall = .{ .network = switch (change) {
        .allow => .{ .allow_host = hc },
        .read => .{ .read_host = hc },
    } };
    const op = switch (try ask(s, &c)) {
        .failed => |failed| return failed,
        .accepted => |a| switch (a) {
            .unchanged => return null,
            .op => |op| op,
            .computer, .secret, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port, .ask_dismissed, .extension_removed, .ports_granted, .ports_revoked => return error.ProtocolViolation,
        },
    };
    const start = sys.tryAwakeNs() catch |err| switch (err) {
        error.ClockFailed => return .clock_failed,
    };
    var tries: u32 = 0;
    while (true) {
        const now = sys.tryAwakeNs() catch |err| switch (err) {
            error.ClockFailed => return .clock_failed,
        };
        if (now - start >= in_force_ms * std.time.ns_per_ms) return .outcome_unknown;
        const update = switch (try pollNext(s, f, look_ms, &tries)) {
            .stopped, .unreachable_exhausted => return .outcome_unknown,
            .retry => continue,
            .update => |u| u,
        };
        switch (update) {
            .none => {},
            .events => for (f.applied.items) |*record| {
                const e = eventCase("operation_finished", &record.event) orelse continue;
                if (e.op == op) return switch (e.outcome) {
                    .done => null,
                    .failed => |code| .{ .refused = code },
                };
            },
            // What happened meanwhile was not told: the state says whether it ended, and how.
            .resynced => if (!operationUnderWay(f.view(), op)) {
                const row = computerRow(f.view(), computer) orelse return .outcome_unknown;
                const in = switch (change) {
                    .allow => listed(&row.hosts, host),
                    .read => listed(&row.read_hosts, host),
                };
                return if (in) null else .outcome_unknown;
            },
        }
    }
}

fn secretRow(view: *const Projection, id: api.SecretId) ?*const api.SecretRow {
    for (view.secrets.constSlice()) |*row| if (row.id == id) return row;
    return null;
}

fn computerRow(view: *const Projection, id: api.ComputerId) ?*const api.ComputerRow {
    for (view.computers.constSlice()) |*row| if (row.id == id) return row;
    return null;
}

fn operationUnderWay(view: *const Projection, id: api.OperationId) bool {
    for (view.operations.constSlice()) |*row| if (row.id == id) return true;
    return false;
}

fn listed(list: *const api.List(api.Host, 64), host: *const api.Host) bool {
    for (list.constSlice()) |*h| if (h.eql(host)) return true;
    return false;
}

// ---------------------------------------------------------------------------------------------
// Following
// ---------------------------------------------------------------------------------------------

/// The longest wait for events between two looks at whether to stop.
const look_ms: u64 = 200;

fn follow(s: *Session, p: *const Parsed) RunError!?Failure {
    const world = s.world;
    const out = world.out;
    const start = sys.tryAwakeNs() catch |err| switch (err) {
        error.ClockFailed => return .clock_failed,
    };
    const limit_ns: ?u64 = if (p.optNumber(.engine_follow, "timeout_ms")) |ms| ms * std.time.ns_per_ms else null;
    const f = try s.follows();
    defer f.close();
    if (world.following) |flag| flag.store(true, .release);
    defer if (world.following) |flag| flag.store(false, .release);
    defer if (world.follow_fd) |slot| slot.store(-1, .release);
    try showState(s, f.view(), .start);
    try out.flush();
    var tries: u32 = 0;
    while (true) {
        const now = sys.tryAwakeNs() catch |err| switch (err) {
            error.ClockFailed => return .clock_failed,
        };
        const elapsed = now - start;
        var wait_ms = look_ms;
        if (limit_ns) |limit| {
            if (elapsed >= limit) return null;
            wait_ms = @min(wait_ms, (limit - elapsed + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
        }
        const update = switch (try pollNext(s, f, wait_ms, &tries)) {
            .stopped => return null,
            .retry => continue,
            .unreachable_exhausted => return .engine_unreachable,
            .update => |u| u,
        };
        switch (update) {
            .none => continue,
            .events => for (f.applied.items) |*record| {
                if (s.json) try jsonl.followEvent(out, record) else try text.writeEvent(out, record);
            },
            .resynced => try showState(s, f.view(), .resync),
        }
        try out.flush();
    }
}

/// The whole state `engine follow` starts from: at its start, or after a `resync`.
fn showState(s: *Session, view: *const Projection, when: enum { start, resync }) RunError!void {
    const out = s.world.out;
    if (s.json) {
        switch (when) {
            .start => {},
            .resync => try jsonl.followResync(out, &.{ .history = view.history, .last_event = view.seq }),
        }
        return jsonl.followState(out, view);
    }
    switch (when) {
        .start => try text.writeFollowStart(out, view.history, view.seq),
        .resync => try text.writeResync(out, view.history, view.seq),
    }
    text.writeFields(s.world.gpa, out, Projection, view) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
    try out.writeAll("\nEvents:\n");
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "an import is waited for by its operation: another import's line of the same computer is not its end" {
    const spec: api.ImportSpec = .{ .source = try api.Path.init("/Users/me/app"), .dest = try api.GuestPath.init("app"), .include_ignored = false, .include_env = false, .https_remotes = false };
    const mine: api.OperationId = @fromBackingInt(7);
    const box: api.ComputerId = @fromBackingInt(1);
    const line = struct {
        fn of(computer: api.ComputerId, op: api.OperationId, s: api.ImportSpec) api.FilesImported {
            return .{ .computer = computer, .op = op, .spec = s, .outcome = .done, .summary = null };
        }
    };
    try testing.expect(endsThisCopy(&line.of(box, mine, spec), box, mine));
    // An import asked before this one, by another client, that ended after this one was asked.
    try testing.expect(!endsThisCopy(&line.of(box, @as(api.OperationId, @fromBackingInt(6)), spec), box, mine));
    try testing.expect(!endsThisCopy(&line.of(@as(api.ComputerId, @fromBackingInt(2)), mine, spec), box, mine));
    // A copy-in's line may be its setup's, its start's or its import's: any of the computer's.
    try testing.expect(endsThisCopy(&line.of(box, @as(api.OperationId, @fromBackingInt(9)), spec), box, null));
}

test "a destination is made absolute from the current directory, through links, with ./ ../ and /" {
    var buf: sys.PathBuf = undefined;
    var real_buf: [sys.path_max]u8 = undefined;
    const tmp = try sys.realpath("/tmp", &real_buf);
    var want_buf: [sys.path_max]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/x.md", .{tmp}), (destPath(&buf, "/", "/tmp/x.md")).ok);
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/x.md", .{tmp}), (destPath(&buf, "/tmp", "./x.md")).ok);
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/out", .{tmp}), (destPath(&buf, "/tmp", "out/")).ok);
    try testing.expectEqualStrings(tmp, (destPath(&buf, "/tmp", ".")).ok);
    try testing.expectEqualStrings("/x.md", (destPath(&buf, "/tmp", "../../../x.md")).ok);
    try testing.expect(std.meta.activeTag(destPath(&buf, "/tmp", "no-such-dir-9f3/x.md")) == .no_such_dir);
    try testing.expect(std.meta.activeTag(destPath(&buf, null, "x.md")) == .no_such_dir);
    const long: [sys.path_max]u8 = @splat('d');
    try testing.expect(std.meta.activeTag(destPath(&buf, "/tmp", &long)) == .too_long);
}

test "every read the command prints whole is answered by the reply named as its action" {
    inline for (comptime std.enums.values(Action)) |action| {
        switch (comptime table.specOf(action).shape) {
            .one => switch (action) {
                .engine_snapshot, .engine_stop => {},
                // Answered with JSON text in parts, or with an import's answer the command reads
                // itself: no reply is printed as it is.
                .extensions_inspect, .extensions_import => {},
                inline else => try testing.expect(client_mod.PageOf(replyOf(action)) == table.Line(action)),
            },
            .rows => switch (action) {
                // Answered with JSON text in parts, whose rows the command reads itself; and the
                // ports, whose three lists the command prints one after the other.
                .extensions_list => {},
                .ports_list => try testing.expect(client_mod.PageOf(replyOf(action)) == api.PortList),
                // A diff, whose gaps the command reads apart from its rows.
                .checkpoints_diff => try testing.expect(@FieldType(client_mod.PageOf(replyOf(action)), "rows").Item == @FieldType(table.DiffLine, "row")),
                // The computers, whose rows the command prints each with its host.
                .computers_list => try testing.expect(client_mod.PageOf(replyOf(action)) == api.ComputerList),
                inline else => try testing.expect(@FieldType(client_mod.PageOf(replyOf(action)), "rows").Item == table.Line(action)),
            },
            .accepted, .imported, .record, .follow, .export_text, .panel_list, .panel => {},
        }
    }
}

test "an attach the engine would refuse for want of room is never taken: no host is allowed or read for it" {
    const gpa = testing.allocator;
    const view = try gpa.create(Projection);
    defer gpa.destroy(view);
    view.computers = .{};
    view.secrets = .{};
    view.attachments = .{};
    view.operations = .{};
    const main: api.ComputerId = @fromBackingInt(1);
    const secret: api.SecretId = @fromBackingInt(1);
    view.computers.appendAssumeCapacity(.{
        .id = main,
        .name = try api.ComputerName.init("main"),
        .state = .stopped,
        .network_mode = .limited,
        .last_checkpoint = null,
        .parent_computer = null,
        .parent_checkpoint = null,
        .op = null,
        .hosts = .{},
        .read_hosts = .{},
        .helper_gen = 0,
        .policy_epoch = 0,
        .acked_epoch = 0,
    });
    view.secrets.appendAssumeCapacity(.{ .id = secret, .name = try api.SecretName.init("token"), .hosts = .{} });
    const a: api.Attach = .{ .secret = secret, .computer = main, .env_var = try api.EnvVar.init("TOKEN") };
    try testing.expect(attachTaken(view, &a));
    // The table of attachments, full but for one, and an attach of another computer under way.
    for (0..engine.core.limits.secret_attachments - 1) |i| {
        view.attachments.appendAssumeCapacity(.{ .secret = @fromBackingInt(i + 2), .computer = @fromBackingInt(2), .env_var = try api.EnvVar.init("OTHER") });
    }
    try testing.expect(attachTaken(view, &a));
    view.operations.appendAssumeCapacity(.{ .id = @fromBackingInt(1), .computer = @fromBackingInt(2), .kind = .attach_secret });
    try testing.expect(!attachTaken(view, &a));
    // As many as one computer holds, on another computer and then on this one.
    view.operations.len = 0;
    view.attachments.len = 0;
    const share = engine.core.limits.secrets_per_computer;
    if (share < engine.core.limits.secret_attachments) {
        for (0..share) |i| view.attachments.appendAssumeCapacity(.{ .secret = @fromBackingInt(i + 2), .computer = @fromBackingInt(2), .env_var = try api.EnvVar.init("OTHER") });
        try testing.expect(attachTaken(view, &a));
        for (view.attachments.slice()) |*row| row.computer = main;
        try testing.expect(!attachTaken(view, &a));
        view.attachments.len -= 1;
        try testing.expect(attachTaken(view, &a));
    }
    // A full table of operations: nothing more starts.
    view.attachments.len = 0;
    while (!view.operations.isFull()) view.operations.appendAssumeCapacity(.{ .id = @fromBackingInt(view.operations.len + 1), .computer = @fromBackingInt(2), .kind = .create_checkpoint });
    try testing.expect(!attachTaken(view, &a));
}

fn ruleOfLine(args: []const []const u8) !api.Rule {
    const req = parse.parse(args);
    return switch (req.what) {
        .run => |*p| try ruleOf(p),
        .help, .version, .llms, .schema, .usage, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => error.TestUnexpectedResult,
    };
}

test "a computer of this machine is reached by its alias, and one of a host by alias.host" {
    var buf: AliasBuf = undefined;
    var row: api.ComputerSummary = undefined;
    row.name = try api.ComputerName.init("prod");
    row.ssh_alias = try api.SshAlias.init("prod");
    try testing.expectEqualStrings("prod", sshNameOf(&buf, &row, fleet.local_name));
    try testing.expectEqualStrings("prod.devbox", sshNameOf(&buf, &row, "devbox"));
    // Set aside by its engine, for a host of the same name in that machine's own ssh settings.
    row.ssh_alias = .{};
    try testing.expectEqualStrings("", sshNameOf(&buf, &row, fleet.local_name));
    try testing.expectEqualStrings("prod.devbox", sshNameOf(&buf, &row, "devbox"));
    // A name ssh is not given.
    row.name = try api.ComputerName.init("localhost");
    try testing.expectEqualStrings("", sshNameOf(&buf, &row, "devbox"));
    // The longest name and the longest host's name fit, whole.
    const long_name: [ssh.names.alias_max]u8 = @splat('a');
    const long_host: [fleet.name_max]u8 = @splat('h');
    row.name = try api.ComputerName.init(&long_name);
    try testing.expectEqual(@as(usize, buf.len), sshNameOf(&buf, &row, &long_host).len);
}

test "a rule on a service names its port, and its field with one kind of match and each value" {
    const r = try ruleOfLine(&.{ "network", "add-rule", "1", "models", "allow", "--service", "11434", "--method", "POST", "--path", "/api/chat", "--field", "model", "--prefix", "llama3:", "--prefix", "qwen3:" });
    try testing.expectEqual(@as(u16, 11434), r.service);
    try testing.expectEqualStrings("", r.host.slice());
    const f = r.field.?;
    try testing.expectEqualStrings("model", f.key.slice());
    try testing.expectEqual(api.FieldOp.prefix, f.op);
    try testing.expectEqual(@as(usize, 2), f.values.len);
    try testing.expectEqualStrings("qwen3:", f.values.constSlice()[1].slice());
    // A rule on a host has no service and no field.
    const h = try ruleOfLine(&.{ "network", "add-rule", "1", "pypi", "allow", "pypi.org" });
    try testing.expectEqual(@as(u16, 0), h.service);
    try testing.expect(h.field == null);
    // A key with no value to match, and a value with no key, are refused whole.
    try testing.expectError(error.FieldIncomplete, ruleOfLine(&.{ "network", "add-rule", "1", "x", "deny", "--service", "11434", "--field", "model" }));
    try testing.expectError(error.FieldIncomplete, ruleOfLine(&.{ "network", "add-rule", "1", "x", "deny", "--service", "11434", "--equals", "a" }));
}

test "only an allow rule on a service's port alone lets every call through, and says so" {
    const all = try ruleOfLine(&.{ "network", "add-rule", "1", "all", "allow", "--service", "11434" });
    try testing.expect(allowsAllCalls(&all));
    for ([_][]const []const u8{
        &.{ "network", "add-rule", "1", "x", "allow", "--service", "11434", "--method", "GET" },
        &.{ "network", "add-rule", "1", "x", "allow", "--service", "11434", "--path", "/api/tags" },
        &.{ "network", "add-rule", "1", "x", "allow", "--service", "11434", "--field", "model", "--equals", "llama3" },
        &.{ "network", "add-rule", "1", "x", "deny", "--service", "11434" },
        &.{ "network", "add-rule", "1", "x", "hold", "--service", "11434" },
        &.{ "network", "add-rule", "1", "x", "allow", "pypi.org" },
    }) |args| {
        const r = try ruleOfLine(args);
        try testing.expect(!allowsAllCalls(&r));
    }
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "This rule lets every call to port 11434 through: the computer can ask the service to do anything it supports, including sending your data on, for example through a model that runs in the cloud.",
        try std.fmt.bufPrint(&buf, all_calls_warning, .{all.service}),
    );
}

test "a pre-grant's ports read from 1024, one or a range, the first not past the last" {
    try std.testing.expectEqual(@as(u16, 1024), rangeOf("1024").?.first);
    const r = rangeOf("5000-5999").?;
    try std.testing.expectEqual(@as(u16, 5000), r.first);
    try std.testing.expectEqual(@as(u16, 5999), r.last);
    try std.testing.expectEqual(@as(u16, 65535), rangeOf("65535").?.last);
    for ([_][]const u8{ "0", "1", "80", "1023", "1023-2000", "1000-1023", "3001-3000", "65536", "", "-", "3000-", "x" }) |words| {
        try std.testing.expect(rangeOf(words) == null);
    }
}
