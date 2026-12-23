//! Reads the command line against the table (`table.zig`): the flags every command takes, a
//! group and an action, then the action's arguments in their places and its flags. Every value
//! is checked here, against what the table says it takes, before anything reaches the engine.
//!
//! A flag is written `--name value` or `--name=value`. Groups, actions, flags and words of a
//! choice are written with `_` as the protocol names them, and `-` is read as `_`: `ssh-info` is
//! `ssh_info`, `--value-stdin` is `--value_stdin`. After `--`, every word is an argument.
//!
//! A computer is named by its id or by its name, and a command is carried out on this machine
//! unless it names a registered host (`multi-host-fleet`): with `--host <name>`, or by a
//! computer written `name.host`, as `api.devbox`. A name with no dot is always this machine's.
//!
//! A secret's value is never read from the command line, where other programs and the shell's
//! history can read it: a flag that would carry one is refused, its text and the word after it
//! are never repeated, and no word given to `secrets add` is repeated in an error.

const std = @import("std");
const engine = @import("engine");
const table = @import("table.zig");
const time = @import("time.zig");
const ssh = @import("ssh");
const fleet = @import("io").hosts;
const recipes = @import("recipes");

const api = engine.api;
const input = engine.core.input;
const Action = table.Action;
const Param = table.Param;
const Spec = table.Spec;

/// The most parameters an action has.
pub const params_max = blk: {
    var n: usize = 0;
    for (table.specs) |s| n = @max(n, s.params.len);
    break :blk n;
};

/// The most values a list takes.
pub const most_max = blk: {
    var n: usize = 0;
    for (table.specs) |s| for (s.params) |p| {
        n = @max(n, p.most);
    };
    break :blk n;
};

/// A value given, as its parameter takes it.
pub const Given = union(enum) {
    text: []const u8,
    number: u64,
    time: i64,
    /// The place of the word among the choice's words.
    word: u8,
    on,
    /// A computer named, not numbered: the engine's list gives its id before the call is built
    /// (`calls.resolveNames`), and no reader of a number is given one.
    name: []const u8,
};

/// The values given to one parameter, in their order.
pub const Slot = struct {
    values: [most_max]Given = undefined,
    len: u8 = 0,

    fn given(self: *const Slot) []const Given {
        return self.values[0..self.len];
    }
};

/// What the command line asks for, when it reads.
pub const Parsed = struct {
    action: Action,
    /// The values of each parameter of the action, in the table's order.
    slots: [params_max]Slot,

    /// The place of the parameter `name` of `action`; a name the table does not give the
    /// action does not compile.
    fn indexOf(comptime action: Action, comptime name: []const u8) usize {
        const at = comptime blk: {
            for (table.specOf(action).params, 0..) |p, i| {
                if (std.mem.eql(u8, p.name, name)) break :blk i;
            }
            @compileError(@tagName(action) ++ " has no parameter " ++ name);
        };
        return at;
    }

    fn paramOf(comptime action: Action, comptime name: []const u8) Param {
        return comptime table.specOf(action).params[indexOf(action, name)];
    }

    fn slot(self: *const Parsed, comptime action: Action, comptime name: []const u8) *const Slot {
        std.debug.assert(self.action == action);
        return &self.slots[indexOf(action, name)];
    }

    /// Whether the parameter was given.
    pub fn has(self: *const Parsed, comptime action: Action, comptime name: []const u8) bool {
        return self.slot(action, name).len > 0;
    }

    /// The number of an id, a number or a file descriptor that is always given, or stands for
    /// its default when left out.
    pub fn number(self: *const Parsed, comptime action: Action, comptime name: []const u8) u64 {
        const p = comptime paramOf(action, name);
        comptime requireReader(p, .number, .given);
        const s = self.slot(action, name);
        const default = comptime if (p.default) |d| (wholeNumber(d) orelse @compileError("the default of " ++ name ++ " is no number")) else null;
        if (default) |d| {
            if (s.len == 0) return d;
        }
        return s.values[0].number;
    }

    /// The number of an id, a number or a file descriptor, or null when it was not given.
    pub fn optNumber(self: *const Parsed, comptime action: Action, comptime name: []const u8) ?u64 {
        comptime requireReader(paramOf(action, name), .number, .optional);
        const s = self.slot(action, name);
        return if (s.len == 0) null else s.values[0].number;
    }

    /// Text or a path that is always given, or stands for its default when left out.
    pub fn text(self: *const Parsed, comptime action: Action, comptime name: []const u8) []const u8 {
        const p = comptime paramOf(action, name);
        comptime requireReader(p, .text, .given);
        const s = self.slot(action, name);
        if (comptime p.default) |d| {
            if (s.len == 0) return d;
        }
        return s.values[0].text;
    }

    pub fn optText(self: *const Parsed, comptime action: Action, comptime name: []const u8) ?[]const u8 {
        comptime requireReader(paramOf(action, name), .text, .optional);
        const s = self.slot(action, name);
        return if (s.len == 0) null else s.values[0].text;
    }

    /// Every text given to a list, in order.
    pub fn texts(self: *const Parsed, comptime action: Action, comptime name: []const u8, out: *[most_max][]const u8) []const []const u8 {
        comptime requireReader(paramOf(action, name), .text, .list);
        const s = self.slot(action, name);
        for (s.given(), 0..) |g, i| out[i] = g.text;
        return out[0..s.len];
    }

    pub fn optTime(self: *const Parsed, comptime action: Action, comptime name: []const u8) ?i64 {
        comptime requireReader(paramOf(action, name), .time, .optional);
        const s = self.slot(action, name);
        return if (s.len == 0) null else s.values[0].time;
    }

    /// Whether a flag that takes nothing was given.
    pub fn isOn(self: *const Parsed, comptime action: Action, comptime name: []const u8) bool {
        comptime requireReader(paramOf(action, name), .on, .optional);
        return self.slot(action, name).len > 0;
    }

    /// The word given to a choice of the words of `E`, always given or standing for its default
    /// when left out.
    pub fn choice(self: *const Parsed, comptime action: Action, comptime name: []const u8, comptime E: type) E {
        const p = comptime paramOf(action, name);
        comptime requireReader(p, .word, .given);
        comptime requireWords(p, E);
        const s = self.slot(action, name);
        if (comptime p.default) |d| {
            const default = comptime blk: {
                @setEvalBranchQuota(100_000);
                break :blk std.meta.stringToEnum(E, d) orelse @compileError("the default of " ++ name ++ " is none of its words");
            };
            if (s.len == 0) return default;
        }
        return std.enums.values(E)[s.values[0].word];
    }

    /// The word given to a choice of the words of `E`, or null when it was not given.
    pub fn optChoice(self: *const Parsed, comptime action: Action, comptime name: []const u8, comptime E: type) ?E {
        const p = comptime paramOf(action, name);
        comptime requireReader(p, .word, .optional);
        comptime requireWords(p, E);
        const s = self.slot(action, name);
        return if (s.len == 0) null else std.enums.values(E)[s.values[0].word];
    }

    /// Whether any slot holds a computer name not yet resolved to a numeric id.
    pub fn hasUnresolvedNames(self: *const Parsed) bool {
        for (0..table.specOf(self.action).params.len) |i| {
            if (self.slots[i].len == 0) continue;
            switch (self.slots[i].values[0]) {
                .name => return true,
                .text, .number, .time, .word, .on => {},
            }
        }
        return false;
    }

    /// Every word given to a list of the words of `E`, in order.
    pub fn choices(self: *const Parsed, comptime action: Action, comptime name: []const u8, comptime E: type, out: *[most_max]E) []const E {
        comptime requireReader(paramOf(action, name), .word, .list);
        comptime requireWords(paramOf(action, name), E);
        const s = self.slot(action, name);
        for (s.given(), 0..) |g, i| out[i] = std.enums.values(E)[g.word];
        return out[0..s.len];
    }
};

/// What a reader reads: a number, a text, a time, a word of a choice, or a flag that is on.
const Reads = enum { number, text, time, word, on };

/// How a reader takes a parameter: one that is always given, or has a default; one that may be
/// left out, with no default, and reads as null; or a list.
const Presence = enum { given, optional, list };

/// Checks, when the command compiles, that the parameter `p` is read by a reader of what it
/// takes, and of how it is given.
fn requireReader(comptime p: Param, comptime reads: Reads, comptime presence: Presence) void {
    const takes: Reads = switch (p.value) {
        .id, .number, .fd => .number,
        .text, .path => .text,
        .time => .time,
        .choice => .word,
        .on => .on,
    };
    if (takes != reads) @compileError(p.name ++ " is not read this way");
    switch (presence) {
        .given => if (p.most != 1 or !(p.required or p.default != null)) @compileError(p.name ++ " may be left out: read it with its optional reader"),
        .optional => if (p.most != 1 or p.required or p.default != null) @compileError(p.name ++ " is always given: read it with its reader of a given value"),
        .list => if (p.most < 2) @compileError(p.name ++ " is no list"),
    }
}

fn requireWords(comptime p: Param, comptime E: type) void {
    const ws = switch (p.value) {
        .choice => |w| w,
        .id, .text, .number, .time, .path, .fd, .on => @compileError(p.name ++ " is not a choice"),
    };
    const names = std.meta.fieldNames(E);
    if (ws.len != names.len) @compileError(p.name ++ " is not a choice of " ++ @typeName(E));
    for (ws, names) |a, b| {
        if (!std.mem.eql(u8, a, b)) @compileError(p.name ++ " is not a choice of " ++ @typeName(E));
    }
}

/// How far the command line was read: the group and the action named, if any.
pub const Scope = struct {
    group: ?api.Group = null,
    action: ?Action = null,
    recipe: bool = false,
};

/// What is wrong with a command line. A text it holds is a word of the command line.
pub const Problem = union(enum) {
    no_group,
    unknown_group: []const u8,
    no_action,
    unknown_action: []const u8,
    /// A flag no action takes, or that this action does not take; or an action's flag before
    /// the action.
    unknown_flag: []const u8,
    /// A flag that would carry a secret's value on the command line.
    secret_value_flag,
    /// A flag of every command given a value it does not take, or none when it needs one.
    global_value: []const u8,
    /// `--data` or `--server` given twice to a command that is no group.
    given_twice: []const u8,
    missing: *const Param,
    extra_argument: []const u8,
    no_value: *const Param,
    takes_no_value: *const Param,
    bad_value: struct { param: *const Param, given: []const u8 },
    /// A text the command line gives in its place that the engine's validation refuses whatever
    /// its state: no wrong command line, but a refusal by the engine's name, found before
    /// anything is sent.
    refused_value: struct { param: *const Param, given: []const u8, code: api.ErrorCode },
    too_many: *const Param,
    exclusive: [2]*const Param,
    /// Neither of an action's forms is given whole, or more than one is.
    form,
    /// A word of a choice given without the parameter it needs: `receipts export --format
    /// bundle` with no `--dest-path`.
    needs: *const table.Needs,
    /// An input the engine's own validation refuses, found before anything is sent.
    invalid: api.ErrorCode,
    /// `--value-fd` names a file descriptor that is not open.
    closed_fd: u64,
    /// `--value-stdin`, and standard input is not open.
    closed_stdin,
    /// The directory a `--dest-path` names does not exist: the path, as it was given.
    no_such_dir: []const u8,
    /// A `--dest-path`, made absolute, is longer than a path the engine takes.
    path_too_long: *const Param,
    /// `ravine proxy` is given anything but one computer id, with or without `--data`.
    proxy_usage,
    /// `ravine ssh-install` is given an unknown flag or extra arguments.
    ssh_install_usage,
    /// `--host` is given a word that is no host's name.
    bad_host: []const u8,
    /// The command line names two hosts: `--host` and a computer of another, or two computers
    /// of different hosts.
    host_conflict,
    /// `ravine engine relay` is given anything but `--data`.
    relay_usage,
    /// `ravine proxy-vm` is given anything but one computer id, with or without `--data`.
    proxy_vm_usage,
    /// `ravine host` is given no action it has, or the wrong words for it.
    host_usage,
    /// `ravine store` is given no action it has, or the wrong words for it.
    store_usage,
    /// `ravine ssh-entries` is given anything but the data directory.
    ssh_entries_usage,
    recipe_usage,
};

pub const Usage = struct {
    scope: Scope,
    problem: Problem,

    /// The engine's name for the refusal, when the command line is right and its input is what
    /// the engine refuses; null when the command line itself is wrong.
    pub fn refusal(self: *const Usage) ?api.ErrorCode {
        return switch (self.problem) {
            .invalid => |code| code,
            .refused_value => |r| r.code,
            .no_group, .unknown_group, .no_action, .unknown_action, .unknown_flag, .secret_value_flag, .global_value, .given_twice => null,
            .missing, .extra_argument, .no_value, .takes_no_value, .bad_value, .too_many, .exclusive, .form => null,
            .needs, .closed_fd, .closed_stdin, .no_such_dir, .path_too_long, .proxy_usage, .ssh_install_usage => null,
            .bad_host, .host_conflict, .relay_usage, .proxy_vm_usage, .host_usage, .store_usage, .ssh_entries_usage, .recipe_usage => null,
        };
    }
};

pub const What = union(enum) {
    run: Parsed,
    help: Scope,
    version,
    llms,
    schema: Scope,
    usage: Usage,
    /// `ravine proxy <computer>`, the `ProxyCommand` of the SSH entries: not an action of the API.
    proxy: ProxyArgs,
    /// `ravine ssh-install`, adds or removes Ravine's `Include` in the user's SSH config.
    ssh_install: SshInstallArgs,
    /// `ravine engine relay`, the engine's socket on standard input and output for an ssh
    /// session from another machine: not an action of the API.
    relay,
    /// `ravine proxy-vm <computer>`, a computer's SSH server on standard input and output for
    /// the `ravine proxy` of another machine.
    proxy_vm: u64,
    /// `ravine host ...`, the hosts this machine reaches beside itself.
    host: HostArgs,
    /// `ravine store ...`, the store a Linux host keeps its computers' disks in.
    store: StoreArgs,
    /// `ravine ssh-entries`, this machine's computers as another machine writes their SSH
    /// entries from: not an action of the API.
    ssh_entries,
    recipe: RecipeArgs,
};

pub const RecipePaths = struct {
    helper: ?[]const u8 = null,
    base_disk: ?[]const u8 = null,
    kernel: ?[]const u8 = null,
    libkrun: ?[]const u8 = null,
    gvproxy: ?[]const u8 = null,
};

pub const RecipeArgs = union(enum) {
    add: struct { name: []const u8, file: []const u8, lock: ?[]const u8, yes: bool, paths: RecipePaths },
    update: struct { name: []const u8, package: ?[]const u8, yes: bool, paths: RecipePaths },
    list,
    show: []const u8,
    plan: struct { source: []const u8, arch: ?recipes.catalog.Arch },
    remove: []const u8,
    build: struct { name: []const u8, paths: RecipePaths },
    import_and_build: []const u8,
    /// Whether this `ravine` asks about the commits of a lock it is sent: another machine's asks
    /// this one before it sends one.
    holds_locks,
    stamp: struct { name: []const u8, dir: []const u8, disk_mib: ?u64 },
};

/// What `ravine server` (alias `ravine host`) is given.
pub const HostArgs = union(enum) {
    add: struct {
        name: []const u8,
        ssh_target: []const u8,
        remote_data: ?[]const u8,
        remote_ravine: ?[]const u8 = null,
    },
    list,
    remove: []const u8,
    /// One server, or every one when none is named.
    status: ?[]const u8,
    /// Lets the public key read from standard input sign in to this machine's computers.
    authorize_key,
    /// Signs this machine's key with the server's CA and writes the SSH entries of its computers:
    /// one server, or every one when none is named.
    sync_ssh: ?[]const u8,
    /// On a server: signs one `ssh-ed25519` public key from standard input with the server's CA.
    sign_key,
    /// Checks a remote server's readiness over SSH.
    check: struct {
        ssh_target: []const u8,
        remote_data: ?[]const u8 = null,
        ssh_path: ?[]const u8 = null,
    },
    /// Checks, pushes verified binaries/runtime, starts service, registers server, and signs key.
    setup: struct {
        name: []const u8,
        ssh_target: []const u8,
        bundle: []const u8,
        remote_data: ?[]const u8 = null,
        ssh_path: ?[]const u8 = null,
    },
    /// Updates a registered server in place without stopping computers.
    update: struct {
        name: []const u8,
        bundle: []const u8,
        ssh_path: ?[]const u8 = null,
    },
    /// Uninstalls Ravine from a registered server or from this machine (`--local`).
    uninstall: union(enum) {
        remote: struct { name: []const u8, ssh_path: ?[]const u8 = null },
        local: struct { remote_data: ?[]const u8 = null },
    },
};

/// What `ravine store` is given.
pub const StoreArgs = struct {
    what: union(enum) {
        status,
        /// The size to grow the store to, in GiB.
        grow: u64,
    },
    /// The registered host whose store it is; null for this machine's.
    host: ?[]const u8 = null,
};

/// What `ravine ssh-install` is given.
pub const SshInstallArgs = struct {
    ssh_config: ?[]const u8 = null,
    uninstall: bool = false,
};

/// The most `--allow-env` patterns `ravine proxy` takes.
pub const allow_env_max = 8;

/// What `ravine proxy` is given.
pub const ProxyArgs = struct {
    computer: u64,
    /// The registered host the computer is on; null for a computer of this machine.
    host: ?[]const u8 = null,
    allow_env: [allow_env_max][]const u8 = @splat(""),
    allow_env_len: u8 = 0,

    /// The variables the user allowed, beyond the locale and git's protocol.
    pub fn allowed(self: *const ProxyArgs) []const []const u8 {
        return self.allow_env[0..self.allow_env_len];
    }
};

pub const Request = struct {
    /// Whether `--json` was given, as a flag and not as another flag's value: then every way the
    /// command line is refused is said as JSON too.
    json: bool,
    /// The data directory `--data` gives.
    data: ?[]const u8,
    /// The host an action is carried out on, when the command line names one: the registered
    /// host `--host` names or a computer is named with (`api.devbox`), or `local`, this machine
    /// said outright. Null when none is named: this machine, and for `computers list` every host.
    host: ?[]const u8 = null,
    what: What,
};

/// Whether two names are the same, `-` and `_` being read alike.
pub fn sameName(given: []const u8, name: []const u8) bool {
    if (given.len != name.len) return false;
    for (given, name) |a, b| {
        if (a == b) continue;
        if ((a == '-' or a == '_') and (b == '-' or b == '_')) continue;
        return false;
    }
    return true;
}

const Global = enum { data, json, help, version, llms, schema };

/// Whether the parameter names a computer: one there is, by its id or its name, or a new one,
/// by its name. Such a word may name its host after a dot.
fn addressesComputer(p: *const Param) bool {
    return switch (p.value) {
        .id => |kind| switch (kind) {
            .computer => true,
            .secret, .checkpoint, .link, .port, .receipt => false,
        },
        .text => switch (p.rule) {
            .computer_name => true,
            .any, .secret_name, .env_var, .label, .host, .guest_path => false,
        },
        .choice, .number, .time, .path, .fd, .on => false,
    };
}

/// The hosts a command line names, as it is read.
const Hosts = struct {
    /// What `--host` gave: a host's name, or `local`.
    flag: ?[]const u8 = null,
    /// The host a computer was named with.
    word: ?[]const u8 = null,

    /// Takes the host a computer is named with; false when another was named before it.
    fn takeWord(self: *Hosts, host: []const u8) bool {
        if (self.word) |w| return std.mem.eql(u8, w, host);
        self.word = host;
        return true;
    }

    /// The one host the command line names, `local` for this machine said outright, null when
    /// it names none; or the conflict.
    fn settle(self: *const Hosts) error{Conflict}!?[]const u8 {
        const f = self.flag orelse return self.word;
        const w = self.word orelse return f;
        if (!std.mem.eql(u8, f, w)) return error.Conflict;
        return w;
    }
};

/// The value of the flag `name` when `args[i.*]` is it, written `--name value` or
/// `--name=value`, and `i` moved past its value: null when the word is another, and empty when
/// the value is missing.
fn flagValue(args: []const []const u8, i: *usize, comptime name: []const u8) ?[]const u8 {
    const a = args[i.*];
    if (std.mem.startsWith(u8, a, name ++ "=")) return a[name.len + 1 ..];
    if (!std.mem.eql(u8, a, name)) return null;
    return nextWord(args, i) orelse "";
}

/// The value of a flag whose value was not written after `=`: the next word, with `i` moved to
/// it, or null when there is none.
fn nextWord(args: []const []const u8, i: *usize) ?[]const u8 {
    if (i.* + 1 == args.len) return null;
    i.* += 1;
    return args[i.*];
}

fn isFlag(a: []const u8) bool {
    return a.len >= 2 and a[0] == '-';
}

/// A flag's name, without its dashes, and the value written after `=`.
fn splitFlag(a: []const u8) struct { []const u8, ?[]const u8 } {
    if (std.mem.eql(u8, a, "-h")) return .{ "help", null };
    const body = if (std.mem.startsWith(u8, a, "--")) a[2..] else a[1..];
    const eq = std.mem.indexOfScalar(u8, body, '=') orelse return .{ body, null };
    return .{ body[0..eq], body[eq + 1 ..] };
}

fn globalOf(name: []const u8) ?Global {
    for (std.enums.values(Global)) |g| {
        if (sameName(name, @tagName(g))) return g;
    }
    return null;
}

fn groupNamed(word: []const u8) ?api.Group {
    for (std.enums.values(api.Group)) |g| {
        if (sameName(word, @tagName(g))) return g;
    }
    return null;
}

fn actionNamed(group: api.Group, word: []const u8) ?Action {
    for (std.enums.values(Action)) |a| {
        if (table.groupOf(a) != group) continue;
        if (sameName(word, table.nameOf(a))) return a;
    }
    return null;
}

fn flagNamed(s: *const Spec, name: []const u8) ?usize {
    for (s.params, 0..) |*p, i| {
        if (p.flag and sameName(name, p.name)) return i;
    }
    return null;
}

/// The place in the table of the `n`-th argument of an action.
fn argumentAt(s: *const Spec, n: usize) ?usize {
    var seen: usize = 0;
    for (s.params, 0..) |*p, i| {
        if (p.flag) continue;
        if (seen == n) return i;
        seen += 1;
    }
    return null;
}

/// The number written in `s`: ASCII digits only, no sign, no space, at most `u64`.
pub fn wholeNumber(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    var n: u64 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return null;
        n = std.math.mul(u64, n, 10) catch |err| switch (err) {
            error.Overflow => return null,
        };
        n = std.math.add(u64, n, ch - '0') catch |err| switch (err) {
            error.Overflow => return null,
        };
    }
    return n;
}

/// Whether `raw`, given to the parameter `p`, is a text the engine's validation refuses: a
/// text held to a rule that breaks it, or whose length the engine does not take.
fn refusedText(p: *const Param, raw: []const u8) bool {
    return switch (p.value) {
        .text => switch (p.rule) {
            .any => false,
            .computer_name, .secret_name, .env_var, .label, .host, .guest_path => convert(p, raw) == null,
        },
        .id, .choice, .number, .time, .path, .fd, .on => false,
    };
}

/// `raw` as the parameter `p` takes it, or null when it is not a value of it.
pub fn convert(p: *const Param, raw: []const u8) ?Given {
    switch (p.value) {
        .id => |kind| {
            if (wholeNumber(raw)) |n| return if (n >= 1) .{ .number = n } else null;
            return switch (kind) {
                // A computer is also named by its name, which begins with a letter: never a number.
                .computer => if (raw.len <= api.ComputerName.capacity and input.validComputerName(raw)) .{ .name = raw } else null,
                .secret, .checkpoint, .link, .port, .receipt => null,
            };
        },
        .text => |max| return if (raw.len >= 1 and raw.len <= max and p.rule.valid(raw)) .{ .text = raw } else null,
        .choice => |ws| {
            for (ws, 0..) |w, i| {
                if (sameName(raw, w)) return .{ .word = @intCast(i) };
            }
            return null;
        },
        .number => |r| {
            const n = wholeNumber(raw) orelse return null;
            return if (n >= r.min and n <= r.max) .{ .number = n } else null;
        },
        .time => return if (time.parse(raw)) |t| .{ .time = t } else null,
        .path => return if (raw.len >= 1 and raw.len <= api.Path.capacity) .{ .text = raw } else null,
        .fd => {
            const n = wholeNumber(raw) orelse return null;
            return if (n <= std.math.maxInt(i32)) .{ .number = n } else null;
        },
        .on => return .on,
    }
}

fn isHelpFlag(a: []const u8) bool {
    return std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h");
}

fn takeFlagSlot(args: []const []const u8, i: *usize, comptime name: []const u8, slot: *?[]const u8, bad: *bool) bool {
    const value = flagValue(args, i, name) orelse return false;
    if (value.len == 0 or slot.* != null) bad.* = true else slot.* = value;
    return true;
}

/// What is wrong with `value` given to the flag `name`, whose slot holds `earlier`: it is empty,
/// or the flag was given before, as itself or by its alias, said by the name `twice`.
fn wrongSlot(earlier: ?[]const u8, value: []const u8, comptime name: []const u8, comptime twice: []const u8) ?Problem {
    if (value.len == 0) return .{ .global_value = name };
    return if (earlier != null) .{ .given_twice = twice } else null;
}

/// The flags of every command written before a command that is no group: `ravine --data <dir>
/// store status` is `ravine store status --data <dir>`.
const Leading = struct {
    data: ?[]const u8 = null,
    server: ?[]const u8 = null,
    /// Given though none of these commands takes it.
    json: bool = false,
    /// One of them given twice or with no value: what is wrong, whatever the command.
    problem: ?Problem = null,
    /// The place of the first word that is none of them.
    at: usize = 0,

    fn read(args: []const []const u8) Leading {
        var lead: Leading = .{};
        while (lead.at < args.len) : (lead.at += 1) {
            if (std.mem.eql(u8, args[lead.at], "--json")) {
                lead.json = true;
                continue;
            }
            if (flagValue(args, &lead.at, "--data")) |value| {
                lead.take(&lead.data, value, "data", "data");
            } else if (flagValue(args, &lead.at, "--server")) |value| {
                lead.take(&lead.server, value, "server", "server");
            } else if (flagValue(args, &lead.at, "--host")) |value| {
                lead.take(&lead.server, value, "host", "server");
            } else break;
        }
        return lead;
    }

    fn take(lead: *Leading, slot: *?[]const u8, value: []const u8, comptime name: []const u8, comptime twice: []const u8) void {
        lead.problem = lead.problem orelse wrongSlot(slot.*, value, name, twice);
        if (slot.* == null) slot.* = value;
    }

    /// A request of a command that takes `--data`, wrong until its words are read.
    fn request(lead: *const Leading, problem: Problem) Request {
        return .{ .json = lead.json, .data = lead.data, .what = .{ .usage = .{ .scope = .{}, .problem = problem } } };
    }
};

/// `ravine proxy <computer> [--data <dir>] [--allow-env <pattern>]...`, the arguments after
/// `proxy`. `--help` / `-h` is the help of the command as a whole.
fn parseProxy(args: []const []const u8, lead: *const Leading) Request {
    var req = lead.request(.proxy_usage);
    var computer: ?u64 = null;
    var given: ProxyArgs = .{ .computer = 0, .host = lead.server };
    var bad = lead.json or if (lead.server) |name| !fleet.validName(name) else false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isHelpFlag(a)) {
            req.what = .{ .help = .{} };
            return req;
        }
        if (flagValue(args, &i, "--allow-env")) |value| {
            if (!ssh.guard.validEnvPattern(value) or given.allow_env_len == allow_env_max) {
                bad = true;
            } else {
                given.allow_env[given.allow_env_len] = value;
                given.allow_env_len += 1;
            }
            continue;
        }
        if (takeFlagSlot(args, &i, "--data", &req.data, &bad)) continue;
        if (flagValue(args, &i, "--server") orelse flagValue(args, &i, "--host")) |value| {
            if (!fleet.validName(value) or given.host != null) bad = true else given.host = value;
            continue;
        }
        const n = wholeNumber(a) orelse {
            bad = true;
            continue;
        };
        if (n < 1 or computer != null) bad = true else computer = n;
    }
    const id = computer orelse return req;
    if (bad) return req;
    given.computer = id;
    req.what = .{ .proxy = given };
    return req;
}

/// A command taking only `--data <dir>` (and `--help` / `-h`): `engine relay` and `ssh-entries`.
fn parseDataOnly(args: []const []const u8, lead: *const Leading, usage_problem: Problem, ok: What) Request {
    var req = lead.request(usage_problem);
    var bad = lead.json or lead.server != null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (isHelpFlag(args[i])) {
            req.what = .{ .help = .{} };
            return req;
        }
        if (takeFlagSlot(args, &i, "--data", &req.data, &bad)) continue;
        bad = true;
    }
    if (!bad) req.what = ok;
    return req;
}

/// `ravine proxy-vm <computer> [--data <dir>]`, the arguments after `proxy-vm`.
fn parseProxyVm(args: []const []const u8, lead: *const Leading) Request {
    var req = lead.request(.proxy_vm_usage);
    var computer: ?u64 = null;
    var bad = lead.json or lead.server != null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (isHelpFlag(args[i])) {
            req.what = .{ .help = .{} };
            return req;
        }
        if (takeFlagSlot(args, &i, "--data", &req.data, &bad)) continue;
        const n = wholeNumber(args[i]) orelse {
            bad = true;
            continue;
        };
        if (n < 1 or computer != null) bad = true else computer = n;
    }
    const id = computer orelse return req;
    if (bad) return req;
    req.what = .{ .proxy_vm = id };
    return req;
}

/// The words of a `ravine server` / `ravine host` command and its flags.
const ServerWords = struct {
    words: [3][]const u8 = undefined,
    len: usize = 0,
    remote_data: ?[]const u8 = null,
    remote_ravine: ?[]const u8 = null,
    bundle: ?[]const u8 = null,
    ssh_path: ?[]const u8 = null,
    local: bool = false,
    help: bool = false,
    bad: bool = false,
};

fn takeServerFlagValue(args: []const []const u8, i: *usize, inline_value: ?[]const u8, slot: *?[]const u8, bad: *bool) void {
    const value = inline_value orelse nextWord(args, i) orelse "";
    if (value.len == 0 or slot.* != null) bad.* = true else slot.* = value;
}

fn serverWords(args: []const []const u8, req: *Request) ServerWords {
    var out: ServerWords = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isHelpFlag(a)) {
            out.help = true;
            continue;
        }
        if (isFlag(a)) {
            const name, const inline_value = splitFlag(a);
            var matched = false;
            inline for (.{
                .{ "data", &req.data },
                .{ "remote_data", &out.remote_data },
                .{ "remote_ravine", &out.remote_ravine },
                .{ "bundle", &out.bundle },
                .{ "ssh_path", &out.ssh_path },
            }) |pair| {
                if (sameName(name, pair[0])) {
                    takeServerFlagValue(args, &i, inline_value, pair[1], &out.bad);
                    matched = true;
                }
            }
            if (matched) continue;
            if (sameName(name, "local")) {
                if (inline_value != null or out.local) out.bad = true else out.local = true;
                continue;
            }
            out.bad = true;
            continue;
        }
        if (out.len == out.words.len) {
            out.bad = true;
            continue;
        }
        out.words[out.len] = a;
        out.len += 1;
    }
    return out;
}

/// `ravine server ...` (alias `ravine host ...`): server management, readiness checks, setup,
/// in-place updates, uninstall, CA key signing, and SSH sync.
fn parseHost(args: []const []const u8, lead: *const Leading) Request {
    var req = lead.request(.host_usage);
    const got = serverWords(args, &req);
    if (got.help) {
        req.what = .{ .help = .{} };
        return req;
    }
    if (got.bad or got.len == 0 or lead.json or lead.server != null) return req;
    const action = got.words[0];
    const rest = got.words[1..got.len];
    if (std.mem.eql(u8, action, "add")) {
        if (rest.len != 2 or got.bundle != null or got.ssh_path != null or got.local) return req;
        req.what = .{ .host = .{ .add = .{
            .name = rest[0],
            .ssh_target = rest[1],
            .remote_data = got.remote_data,
            .remote_ravine = got.remote_ravine,
        } } };
        return req;
    }
    if (got.remote_ravine != null) return req;
    if (std.mem.eql(u8, action, "check")) {
        if (rest.len != 1 or got.bundle != null or got.local) return req;
        req.what = .{ .host = .{ .check = .{ .ssh_target = rest[0], .remote_data = got.remote_data, .ssh_path = got.ssh_path } } };
        return req;
    }
    if (std.mem.eql(u8, action, "setup") or std.mem.eql(u8, action, "install")) {
        const bundle = got.bundle orelse return req;
        if (rest.len != 2 or got.local) return req;
        req.what = .{ .host = .{ .setup = .{
            .name = rest[0],
            .ssh_target = rest[1],
            .bundle = bundle,
            .remote_data = got.remote_data,
            .ssh_path = got.ssh_path,
        } } };
        return req;
    }
    if (std.mem.eql(u8, action, "update")) {
        const bundle = got.bundle orelse return req;
        if (rest.len != 1 or got.remote_data != null or got.local) return req;
        req.what = .{ .host = .{ .update = .{ .name = rest[0], .bundle = bundle, .ssh_path = got.ssh_path } } };
        return req;
    }
    if (std.mem.eql(u8, action, "uninstall")) {
        if (got.bundle != null) return req;
        if (got.local) {
            if (rest.len != 0 or got.ssh_path != null) return req;
            req.what = .{ .host = .{ .uninstall = .{ .local = .{ .remote_data = got.remote_data } } } };
            return req;
        }
        if (rest.len != 1 or got.remote_data != null) return req;
        req.what = .{ .host = .{ .uninstall = .{ .remote = .{ .name = rest[0], .ssh_path = got.ssh_path } } } };
        return req;
    }
    if (got.remote_data != null or got.bundle != null or got.ssh_path != null or got.local) return req;
    if (std.mem.eql(u8, action, "list") and rest.len == 0) {
        req.what = .{ .host = .list };
    } else if (std.mem.eql(u8, action, "remove") and rest.len == 1) {
        req.what = .{ .host = .{ .remove = rest[0] } };
    } else if (std.mem.eql(u8, action, "status") and rest.len <= 1) {
        req.what = .{ .host = .{ .status = if (rest.len == 1) rest[0] else null } };
    } else if (sameName(action, "sync_ssh") and rest.len <= 1) {
        req.what = .{ .host = .{ .sync_ssh = if (rest.len == 1) rest[0] else null } };
    } else if (sameName(action, "sign_key") and rest.len == 0) {
        req.what = .{ .host = .sign_key };
    } else if (sameName(action, "authorize_key") and rest.len == 0) {
        req.what = .{ .host = .authorize_key };
    }
    return req;
}

/// The largest store `ravine store grow` asks for, in GiB.
pub const store_gib_max = 1 << 20;

/// `ravine store status [--host <name>]` and `ravine store grow <size-gib> [--host <name>]`,
/// each with or without `--data`: the arguments after `store`.
fn parseStore(args: []const []const u8, lead: *const Leading) Request {
    var req = lead.request(.store_usage);
    var words: [2][]const u8 = undefined;
    var len: usize = 0;
    var raw_host: ?[]const u8 = lead.server;
    var help = false;
    var bad = lead.json;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isHelpFlag(a)) {
            help = true;
            continue;
        }
        if (takeFlagSlot(args, &i, "--data", &req.data, &bad)) continue;
        if (flagValue(args, &i, "--server") orelse flagValue(args, &i, "--host")) |value| {
            if (value.len == 0 or raw_host != null) bad = true else raw_host = value;
            continue;
        }
        if (isFlag(a) or len == words.len) {
            bad = true;
            continue;
        }
        words[len] = a;
        len += 1;
    }
    if (help) {
        req.what = .{ .help = .{} };
        return req;
    }
    if (bad or len == 0) return req;
    // `local` names this machine, as it does in a list of hosts.
    const host: ?[]const u8 = if (raw_host) |h| blk: {
        if (std.mem.eql(u8, h, fleet.local_name)) break :blk null;
        if (!fleet.validName(h)) {
            req.what = .{ .usage = .{ .scope = .{}, .problem = .{ .bad_host = h } } };
            return req;
        }
        break :blk h;
    } else null;
    const action = words[0];
    if (std.mem.eql(u8, action, "status")) {
        if (len == 1) req.what = .{ .store = .{ .what = .status, .host = host } };
    } else if (std.mem.eql(u8, action, "grow") and len == 2) {
        const gib = wholeNumber(words[1]) orelse return req;
        if (gib >= 1 and gib <= store_gib_max) req.what = .{ .store = .{ .what = .{ .grow = gib }, .host = host } };
    }
    return req;
}

/// Locates the group after any leading data, output or server flags.
fn recipeGroup(args: []const []const u8) ?usize {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const word = args[i];
        if (std.mem.eql(u8, word, "recipe")) return i;
        if (std.mem.eql(u8, word, "--json")) continue;
        if (flagValue(args, &i, "--data") != null) continue;
        if (flagValue(args, &i, "--server") != null or flagValue(args, &i, "--host") != null) continue;
        return null;
    }
    return null;
}

fn parseRecipe(args: []const []const u8, group: usize) Request {
    const usage: What = .{ .usage = .{ .scope = .{ .recipe = true }, .problem = .recipe_usage } };
    var req: Request = .{ .json = false, .data = null, .what = usage };
    var words: [3][]const u8 = undefined;
    var len: usize = 0;
    var help = false;
    var yes = false;
    var lock_path: ?[]const u8 = null;
    var paths: RecipePaths = .{};
    var has_paths = false;
    var arch: ?recipes.catalog.Arch = null;
    var disk_mib: ?u64 = null;
    var i: usize = 0;
    var only_arguments = false;
    args_loop: while (i < args.len) : (i += 1) {
        if (i == group) continue;
        const word = args[i];
        if (!only_arguments and std.mem.eql(u8, word, "--")) {
            only_arguments = true;
            continue;
        }
        if (!only_arguments and isFlag(word)) {
            if (std.mem.eql(u8, word, "--help") or std.mem.eql(u8, word, "-h")) {
                help = true;
                continue;
            }
            if (std.mem.eql(u8, word, "--json")) {
                req.json = true;
                continue;
            }
            if (std.mem.eql(u8, word, "--yes") or std.mem.eql(u8, word, "-y")) {
                if (yes) return req;
                yes = true;
                continue;
            }
            inline for (.{
                .{ "--data", &req.data },
                .{ "--host", &req.host },
                .{ "--server", &req.host },
                .{ "--lock", &lock_path },
                .{ "--helper", &paths.helper },
                .{ "--base-disk", &paths.base_disk },
                .{ "--kernel", &paths.kernel },
                .{ "--libkrun", &paths.libkrun },
                .{ "--gvproxy", &paths.gvproxy },
            }) |pair| {
                if (flagValue(args, &i, pair[0])) |value| {
                    const every: ?Problem = if (comptime std.mem.eql(u8, pair[0], "--data"))
                        wrongSlot(req.data, value, "data", "data")
                    else if (comptime std.mem.eql(u8, pair[0], "--server"))
                        wrongSlot(req.host, value, "server", "server")
                    else if (comptime std.mem.eql(u8, pair[0], "--host"))
                        wrongSlot(req.host, value, "host", "server")
                    else
                        null;
                    if (every) |problem| {
                        req.what = .{ .usage = .{ .scope = .{ .recipe = true }, .problem = problem } };
                        return req;
                    }
                    if (value.len == 0 or isFlag(value) or pair[1].* != null) return req;
                    pair[1].* = value;
                    if (comptime !std.mem.eql(u8, pair[0], "--data") and !std.mem.eql(u8, pair[0], "--host") and !std.mem.eql(u8, pair[0], "--server") and !std.mem.eql(u8, pair[0], "--lock")) has_paths = true;
                    continue :args_loop;
                }
            }
            if (flagValue(args, &i, "--arch")) |value| {
                if (arch != null) return req;
                arch = recipes.catalog.Arch.parse(value) orelse return req;
                continue;
            }
            if (flagValue(args, &i, "--disk-mib")) |value| {
                if (disk_mib != null) return req;
                const mib = wholeNumber(value) orelse return req;
                if (mib == 0 or mib > recipes.preflight.disk_mib_max) return req;
                disk_mib = mib;
                continue;
            }
            return req;
        }
        if (len == words.len or word.len == 0) return req;
        words[len] = word;
        len += 1;
    }
    if (help) {
        req.what = .{ .help = .{ .recipe = true } };
        return req;
    }
    if (len == 0) return req;
    const action = words[0];
    if (sameName(action, "plan")) {
        if (len != 2 or has_paths or req.host != null or disk_mib != null or lock_path != null or yes) return req;
        req.what = .{ .recipe = .{ .plan = .{ .source = words[1], .arch = arch } } };
        return req;
    }
    if (req.json or arch != null) return req;
    if (sameName(action, "build")) {
        if (len != 2 or disk_mib != null or lock_path != null or yes) return req;
        if (req.host) |host| {
            if (std.mem.eql(u8, host, fleet.local_name)) {
                req.host = null;
            } else if (!fleet.validName(host)) {
                req.what = .{ .usage = .{ .scope = .{ .recipe = true }, .problem = .{ .bad_host = host } } };
                return req;
            }
        }
        req.what = .{ .recipe = .{ .build = .{ .name = words[1], .paths = paths } } };
        return req;
    }
    if (req.host != null) return req;
    if (sameName(action, "add")) {
        if (len != 3 or disk_mib != null) return req;
        req.what = .{ .recipe = .{ .add = .{ .name = words[1], .file = words[2], .lock = lock_path, .yes = yes, .paths = paths } } };
        return req;
    }
    if (lock_path != null) return req;
    if (sameName(action, "update")) {
        if ((len != 2 and len != 3) or disk_mib != null) return req;
        req.what = .{ .recipe = .{ .update = .{ .name = words[1], .package = if (len == 3) words[2] else null, .yes = yes, .paths = paths } } };
        return req;
    }
    if (has_paths or yes) return req;
    if (sameName(action, "stamp")) {
        if (len != 3) return req;
        req.what = .{ .recipe = .{ .stamp = .{ .name = words[1], .dir = words[2], .disk_mib = disk_mib } } };
        return req;
    }
    if (disk_mib != null) return req;
    if (len == 1 and sameName(action, "list")) {
        req.what = .{ .recipe = .list };
    } else if (len == 2 and sameName(action, "show")) {
        req.what = .{ .recipe = .{ .show = words[1] } };
    } else if (len == 2 and sameName(action, "remove")) {
        req.what = .{ .recipe = .{ .remove = words[1] } };
    } else if (len == 2 and sameName(action, "import_and_build")) {
        req.what = .{ .recipe = .{ .import_and_build = words[1] } };
    } else if (len == 1 and sameName(action, "holds_locks")) {
        req.what = .{ .recipe = .holds_locks };
    }
    return req;
}

/// `ravine ssh-install [--data <dir>] [--ssh-config <path>] [--uninstall]`.
fn parseSshInstall(args: []const []const u8, lead: *const Leading) Request {
    var req = lead.request(.ssh_install_usage);
    var given: SshInstallArgs = .{};
    var bad = lead.json or lead.server != null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isHelpFlag(a)) {
            req.what = .{ .help = .{} };
            return req;
        }
        if (std.mem.eql(u8, a, "--uninstall")) {
            if (given.uninstall) bad = true else given.uninstall = true;
            continue;
        }
        if (takeFlagSlot(args, &i, "--data", &req.data, &bad)) continue;
        if (flagValue(args, &i, "--ssh-config") orelse flagValue(args, &i, "--ssh_config")) |value| {
            if (value.len == 0 or given.ssh_config != null) bad = true else given.ssh_config = value;
            continue;
        }
        bad = true;
    }
    if (!bad) req.what = .{ .ssh_install = given };
    return req;
}

/// Reads a command that is no group, or null when the words name none.
fn parseAlone(args: []const []const u8) ?Request {
    const lead = Leading.read(args);
    const words = args[lead.at..];
    if (words.len == 0) return null;
    const first = words[0];
    var req = if (std.mem.eql(u8, first, "proxy"))
        parseProxy(words[1..], &lead)
    else if (sameName(first, "ssh_install"))
        parseSshInstall(words[1..], &lead)
    else if (sameName(first, "proxy_vm"))
        parseProxyVm(words[1..], &lead)
    else if (sameName(first, "ssh_entries"))
        parseDataOnly(words[1..], &lead, .ssh_entries_usage, .ssh_entries)
    else if (std.mem.eql(u8, first, "server") or std.mem.eql(u8, first, "host"))
        parseHost(words[1..], &lead)
    else if (std.mem.eql(u8, first, "store"))
        parseStore(words[1..], &lead)
    else if (words.len > 1 and std.mem.eql(u8, first, "engine") and std.mem.eql(u8, words[1], "relay"))
        parseDataOnly(words[2..], &lead, .relay_usage, .relay)
    else
        return null;
    // Asked for help, the command gives it all the same.
    if (lead.problem) |problem| switch (req.what) {
        .help => {},
        .run, .version, .llms, .schema, .usage, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => req.what = .{ .usage = .{ .scope = .{}, .problem = problem } },
    };
    // A program that asked for JSON reads JSON when it is told that there is none.
    for (words) |word| {
        if (std.mem.eql(u8, word, "--json")) req.json = true;
    }
    return req;
}

/// A recipe usage error uses JSON if the command line asks for it before `--`.
fn recipeWantsJson(args: []const []const u8) bool {
    var i: usize = 0;
    words: while (i < args.len) : (i += 1) {
        const word = args[i];
        if (std.mem.eql(u8, word, "--")) return false;
        if (std.mem.eql(u8, word, "--json")) return true;
        inline for (.{ "--data", "--host", "--server", "--lock", "--helper", "--base-disk", "--kernel", "--libkrun", "--gvproxy", "--arch", "--disk-mib" }) |flag| {
            if (std.mem.eql(u8, word, flag)) {
                i += 1;
                continue :words;
            }
        }
    }
    return false;
}

/// Reads the command line, without the program's name.
pub fn parse(args: []const []const u8) Request {
    if (recipeGroup(args)) |group| {
        var req = parseRecipe(args, group);
        switch (req.what) {
            .usage => req.json = recipeWantsJson(args),
            .run, .help, .version, .llms, .schema, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => {},
        }
        return req;
    }
    if (parseAlone(args)) |req| return req;
    var req: Request = .{ .json = false, .data = null, .what = .version };
    var named: Hosts = .{};
    var help = false;
    var llms = false;
    var version = false;
    var schema = false;
    var scope: Scope = .{};
    var spec: ?*const Spec = null;
    var parsed: Parsed = .{ .action = .engine_status, .slots = @splat(.{}) };
    var arguments: usize = 0;
    var only_arguments = false;
    var problem: ?Problem = null;
    // A text the engine refuses is said only when the command line is right otherwise: a wrong
    // command line comes first.
    var refusal: ?Problem = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!only_arguments and std.mem.eql(u8, a, "--")) {
            only_arguments = true;
            continue;
        }
        if (!only_arguments and isFlag(a)) {
            const name, const inline_value = splitFlag(a);
            if (globalOf(name)) |g| {
                switch (g) {
                    .data => {
                        const value = inline_value orelse nextWord(args, &i) orelse "";
                        if (value.len > 0) req.data = value else problem = problem orelse .{ .global_value = "data" };
                    },
                    .json, .help, .version, .llms, .schema => {
                        if (inline_value != null) problem = problem orelse .{ .global_value = @tagName(g) };
                        switch (g) {
                            .help => help = true,
                            .version => version = true,
                            .llms => llms = true,
                            .schema => schema = true,
                            // Read where it stands, so a flag's value is never taken for it.
                            .json => req.json = true,
                            .data => {},
                        }
                    },
                }
                continue;
            }
            // The server a command is carried out on, a flag of every command (`--server` or
            // `--host`); but after an action that has a flag of that name, `secrets add --host`,
            // the word is the action's own.
            const own_flag = if (spec) |action_spec| flagNamed(action_spec, name) != null else false;
            if ((sameName(name, "host") or sameName(name, "server")) and !own_flag) {
                const v = inline_value orelse nextWord(args, &i) orelse {
                    problem = problem orelse .{ .global_value = if (sameName(name, "server")) "server" else "host" };
                    continue;
                };
                if (!std.mem.eql(u8, v, fleet.local_name) and !fleet.validName(v)) {
                    problem = problem orelse .{ .bad_host = v };
                } else if (named.flag) |earlier| {
                    if (!std.mem.eql(u8, earlier, v)) problem = problem orelse .host_conflict;
                } else named.flag = v;
                continue;
            }
            // After the first problem, only the flags of every command are read.
            if (problem != null) continue;
            if (sameName(name, "value")) {
                problem = .secret_value_flag;
                // The word after it may be the value itself: it is passed over, never read.
                if (inline_value == null) i += 1;
                continue;
            }
            // An unknown flag is said as it was written, but its value.
            const written = a[0 .. std.mem.indexOfScalar(u8, a, '=') orelse a.len];
            const s = spec orelse {
                problem = .{ .unknown_flag = written };
                continue;
            };
            const at = flagNamed(s, name) orelse {
                problem = .{ .unknown_flag = written };
                continue;
            };
            const p = &s.params[at];
            const value: Given = switch (p.value) {
                .on => if (inline_value != null) {
                    problem = .{ .takes_no_value = p };
                    continue;
                } else .on,
                .id, .text, .choice, .number, .time, .path, .fd => blk: {
                    const written_value = inline_value orelse nextWord(args, &i) orelse {
                        problem = .{ .no_value = p };
                        continue;
                    };
                    const raw = switch (withoutHost(p, written_value, &named)) {
                        .word => |w| w,
                        .problem => |pr| {
                            problem = pr;
                            continue;
                        },
                    };
                    if (refusedText(p, raw)) {
                        refusal = refusal orelse .{ .refused_value = .{ .param = p, .given = raw, .code = p.rule.refusal() } };
                        break :blk .{ .text = raw };
                    }
                    break :blk convert(p, raw) orelse {
                        problem = .{ .bad_value = .{ .param = p, .given = raw } };
                        continue;
                    };
                },
            };
            const slot = &parsed.slots[at];
            if (slot.len == p.most) {
                problem = .{ .too_many = p };
                continue;
            }
            const distinct = switch (p.rule) {
                .host => p.most > 1,
                .any, .computer_name, .secret_name, .env_var, .label, .guest_path => false,
            };
            if (distinct) {
                for (slot.values[0..slot.len]) |earlier| {
                    if (std.mem.eql(u8, earlier.text, value.text)) {
                        refusal = refusal orelse .{ .invalid = .invalid_input };
                        break;
                    }
                }
            }
            slot.values[slot.len] = value;
            slot.len += 1;
            continue;
        }
        if (problem != null) continue;
        // A word in its place: the group, the action, then the action's arguments.
        if (scope.group == null) {
            scope.group = groupNamed(a) orelse {
                problem = .{ .unknown_group = a };
                continue;
            };
            continue;
        }
        if (scope.action == null) {
            const action = actionNamed(scope.group.?, a) orelse {
                problem = .{ .unknown_action = a };
                continue;
            };
            scope.action = action;
            spec = table.specOf(action);
            parsed.action = action;
            continue;
        }
        const s = spec.?;
        const at = argumentAt(s, arguments) orelse {
            problem = .{ .extra_argument = a };
            continue;
        };
        arguments += 1;
        const p = &s.params[at];
        const word = switch (withoutHost(p, a, &named)) {
            .word => |w| w,
            .problem => |pr| {
                problem = pr;
                continue;
            },
        };
        const value: Given = if (refusedText(p, word)) blk: {
            refusal = refusal orelse .{ .refused_value = .{ .param = p, .given = a, .code = p.rule.refusal() } };
            break :blk .{ .text = word };
        } else convert(p, word) orelse {
            problem = .{ .bad_value = .{ .param = p, .given = a } };
            continue;
        };
        parsed.slots[at].values[0] = value;
        parsed.slots[at].len = 1;
    }

    if (help) {
        req.what = .{ .help = scope };
    } else if (llms) {
        req.what = .llms;
    } else if (version) {
        req.what = .version;
    } else if (problem) |p| {
        req.what = .{ .usage = .{ .scope = scope, .problem = p } };
    } else if (schema) {
        req.what = .{ .schema = scope };
    } else if (spec == null) {
        req.what = .{ .usage = .{ .scope = scope, .problem = if (scope.group == null) .no_group else .no_action } };
    } else if (check(spec.?, &parsed)) |p| {
        req.what = .{ .usage = .{ .scope = scope, .problem = p } };
    } else if (refusal) |p| {
        req.what = .{ .usage = .{ .scope = scope, .problem = p } };
    } else if (named.settle()) |h| {
        req.host = h;
        req.what = .{ .run = parsed };
    } else |err| switch (err) {
        error.Conflict => req.what = .{ .usage = .{ .scope = scope, .problem = .host_conflict } },
    }
    return req;
}

/// A word given to the parameter `p`, without the host it names: for a parameter that names a
/// computer, `api.devbox` is `api` of the host `devbox`, which `named` takes. Any other word,
/// and every word of another parameter, is itself.
fn withoutHost(p: *const Param, raw: []const u8, named: *Hosts) union(enum) { word: []const u8, problem: Problem } {
    if (!addressesComputer(p) or std.mem.indexOfScalar(u8, raw, '.') == null) return .{ .word = raw };
    const address = fleet.splitAddress(raw) orelse return .{ .problem = .{ .bad_value = .{ .param = p, .given = raw } } };
    const host = address.host orelse return .{ .word = raw };
    if (!named.takeWord(host)) return .{ .problem = .host_conflict };
    return .{ .word = address.name };
}

/// What the action needs of its parameters as a whole, in this order: each required one given;
/// one of its forms given whole, and nothing of the others; at most one of a set that excludes
/// the others; and what a word of a choice needs. No parameter of a form is required: the table
/// holds it so.
fn check(s: *const Spec, parsed: *const Parsed) ?Problem {
    for (s.params, 0..) |*p, i| {
        if (p.required and parsed.slots[i].len == 0) return .{ .missing = p };
    }
    if (s.forms.len > 0) {
        var whole: usize = 0;
        for (s.forms) |form| {
            var all = true;
            for (form) |name| {
                if (!givenNamed(s, parsed, name)) all = false;
            }
            if (all) whole += 1;
        }
        if (whole != 1) return .form;
        // Nothing of a form that is not the one given whole.
        for (s.forms) |form| {
            var all = true;
            var any = false;
            for (form) |name| {
                if (givenNamed(s, parsed, name)) any = true else all = false;
            }
            if (any and !all) return .form;
        }
    }
    var first: ?*const Param = null;
    for (s.exclusive) |name| {
        for (s.params, 0..) |*p, i| {
            if (!std.mem.eql(u8, p.name, name) or parsed.slots[i].len == 0) continue;
            if (first) |f| return .{ .exclusive = .{ f, p } };
            first = p;
        }
    }
    for (s.needs) |*n| {
        const chosen = chosenWord(s, parsed, n.choice) orelse continue;
        if (!std.mem.eql(u8, chosen, n.word)) continue;
        if (!givenNamed(s, parsed, n.needs)) return .{ .needs = n };
    }
    return null;
}

/// The word given to the choice `name`, or its default when it is not given; null when it has
/// neither. The table holds that `name` is a choice.
fn chosenWord(s: *const Spec, parsed: *const Parsed, name: []const u8) ?[]const u8 {
    for (s.params, 0..) |*p, i| {
        if (!std.mem.eql(u8, p.name, name)) continue;
        const words = switch (p.value) {
            .choice => |ws| ws,
            .id, .text, .number, .time, .path, .fd, .on => return null,
        };
        return if (parsed.slots[i].len > 0) words[parsed.slots[i].values[0].word] else p.default;
    }
    return null;
}

fn givenNamed(s: *const Spec, parsed: *const Parsed, name: []const u8) bool {
    for (s.params, 0..) |p, i| {
        if (std.mem.eql(u8, p.name, name)) return parsed.slots[i].len > 0;
    }
    return false;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn run(args: []const []const u8) !Parsed {
    const req = parse(args);
    return switch (req.what) {
        .run => |p| p,
        .help, .version, .llms, .schema, .usage, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => error.TestUnexpectedResult,
    };
}

fn problemOf(args: []const []const u8) !Problem {
    return switch (parse(args).what) {
        .usage => |u| u.problem,
        .run, .help, .version, .llms, .schema, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => error.TestUnexpectedResult,
    };
}

test "a group, an action, its arguments in their places and its flags" {
    const p = try run(&.{ "computers", "setup", "main", "limited" });
    try testing.expectEqual(Action.computers_setup, p.action);
    try testing.expectEqualStrings("main", p.text(.computers_setup, "name"));
    try testing.expectEqual(api.NetworkMode.limited, p.choice(.computers_setup, "network_mode", api.NetworkMode));

    try testing.expectEqual(@as(?[]const u8, null), p.optText(.computers_setup, "recipe"));
    // A recipe the computer is made from, written either way a flag's value is.
    for ([_][]const []const u8{
        &.{ "computers", "setup", "main", "limited", "--recipe", "tools" },
        &.{ "computers", "setup", "main", "--recipe=tools", "limited" },
    }) |args| {
        const r = try run(args);
        try testing.expectEqualStrings("tools", r.optText(.computers_setup, "recipe").?);
        try testing.expectEqualStrings("main", r.text(.computers_setup, "name"));
    }

    // `-` is read as `_`, and a flag's value comes after it or after `=`.
    const q = try run(&.{ "--json", "record", "query", "3", "--kind", "file-change", "--kind=report", "--is", "fact", "--limit=5", "--since", "2026-11-30T09:00:00Z" });
    try testing.expectEqual(@as(?u64, 3), q.optNumber(.record_query, "computer"));
    // Without a computer, the engine's own record.
    try testing.expectEqual(@as(?u64, null), (try run(&.{ "record", "query" })).optNumber(.record_query, "computer"));
    try testing.expectEqual(@as(?u64, null), (try run(&.{ "record", "verify" })).optNumber(.record_verify, "computer"));
    var kinds: [most_max]api.RecordKind = undefined;
    try testing.expectEqualSlices(api.RecordKind, &.{ .file_change, .report }, q.choices(.record_query, "kind", api.RecordKind, &kinds));
    try testing.expectEqual(api.RecordIs.fact, q.choice(.record_query, "is", api.RecordIs));
    try testing.expectEqual(@as(?u64, 5), q.optNumber(.record_query, "limit"));
    try testing.expectEqual(@as(?u64, null), q.optNumber(.record_query, "after"));
    try testing.expect(q.optTime(.record_query, "since") != null);
    try testing.expect(parse(&.{ "record", "query", "3", "--json" }).json);

    // A default stands for a flag left out.
    const r = try run(&.{ "record", "query", "3" });
    try testing.expectEqual(api.RecordIs.all, r.choice(.record_query, "is", api.RecordIs));
    const e = try run(&.{ "receipts", "export", "2", "--include-record" });
    try testing.expectEqual(api.ExportFormat.markdown, e.choice(.receipts_export, "format", api.ExportFormat));
    try testing.expect(e.isOn(.receipts_export, "include_record"));
    try testing.expect(!e.isOn(.receipts_export, "include_diffs"));

    // The actions' names, as the protocol writes them or with `-`.
    try testing.expectEqual(Action.computers_ssh_info, (try run(&.{ "computers", "ssh_info", "1" })).action);
    try testing.expectEqual(Action.computers_ssh_info, (try run(&.{ "computers", "ssh-info", "1" })).action);
    try testing.expectEqual(Action.links_list_pending, (try run(&.{ "links", "list-pending" })).action);

    // `--data`, and the last one given wins, as for `ravine-engine`.
    const d = parse(&.{ "--data", "/a", "engine", "status", "--data=/b" });
    try testing.expectEqualStrings("/b", d.data.?);
}

test "a list takes as many values as the table says, and no more" {
    var hosts: [most_max][]const u8 = undefined;
    const p = try run(&.{ "secrets", "add", "gh", "--host", "api.github.com", "--host", "uploads.github.com", "--value-stdin" });
    try testing.expectEqual(@as(usize, 2), p.texts(.secrets_add, "host", &hosts).len);
    var nine: [32][]const u8 = undefined;
    nine[0] = "secrets";
    nine[1] = "add";
    nine[2] = "gh";
    for (0..api.secret_hosts_max + 1) |k| {
        nine[3 + 2 * k] = "--host";
        nine[4 + 2 * k] = "a.example.com";
    }
    try testing.expect(std.meta.activeTag(try problemOf(nine[0 .. 3 + 2 * (api.secret_hosts_max + 1)])) == .too_many);
}

test "wrong command lines are refused, each by what is wrong" {
    const cases = [_]struct { args: []const []const u8, want: std.meta.Tag(Problem) }{
        .{ .args = &.{}, .want = .no_group },
        .{ .args = &.{"nothing"}, .want = .unknown_group },
        .{ .args = &.{"computers"}, .want = .no_action },
        .{ .args = &.{ "computers", "explode" }, .want = .unknown_action },
        .{ .args = &.{ "computers", "get" }, .want = .missing },
        .{ .args = &.{ "computers", "get", "1", "2" }, .want = .extra_argument },
        .{ .args = &.{ "computers", "get", "0" }, .want = .bad_value },
        // Neither an id nor a computer's name.
        .{ .args = &.{ "computers", "get", "X1" }, .want = .bad_value },
        .{ .args = &.{ "computers", "get", "1x" }, .want = .bad_value },
        .{ .args = &.{ "computers", "get", "18446744073709551616" }, .want = .bad_value },
        .{ .args = &.{ "computers", "setup", "main", "wide" }, .want = .bad_value },
        .{ .args = &.{ "computers", "setup", "a-name-longer-than-thirty-two-bytes", "open" }, .want = .refused_value },
        .{ .args = &.{ "computers", "list", "--verbose" }, .want = .unknown_flag },
        .{ .args = &.{ "--label", "x", "checkpoints", "create", "1" }, .want = .unknown_flag },
        .{ .args = &.{ "checkpoints", "create", "1", "--label" }, .want = .no_value },
        .{ .args = &.{ "checkpoints", "create", "1", "--label", "a", "--label", "b" }, .want = .too_many },
        .{ .args = &.{ "receipts", "export", "2", "--include-record=yes" }, .want = .takes_no_value },
        .{ .args = &.{ "record", "query", "1", "--since", "yesterday" }, .want = .bad_value },
        .{ .args = &.{ "record", "query", "1", "--limit", "-1" }, .want = .bad_value },
        .{ .args = &.{ "ports", "open", "1", "0", "oneshot_callback" }, .want = .bad_value },
        .{ .args = &.{ "ports", "open", "1", "65536", "oneshot_callback" }, .want = .bad_value },
        .{ .args = &.{ "secrets", "add", "gh" }, .want = .missing },
        .{ .args = &.{ "secrets", "add", "gh", "--host", "a.com", "--value-stdin", "--value-fd", "3" }, .want = .exclusive },
        // A computer is made from a recipe or given a copy of a folder, not both at once.
        .{ .args = &.{ "computers", "setup", "main", "open", "--recipe", "tools", "--import", "/tmp" }, .want = .exclusive },
        .{ .args = &.{ "computers", "setup", "main", "open", "--recipe" }, .want = .no_value },
        .{ .args = &.{ "computers", "setup", "main", "open", "--recipe", "a-recipe-name-longer-than-the-sixty-three-bytes-a-recipe-is-registered-under" }, .want = .bad_value },
        .{ .args = &.{ "receipts", "get" }, .want = .form },
        .{ .args = &.{ "receipts", "get", "2", "--computer", "1", "--from", "1", "--to", "2" }, .want = .form },
        .{ .args = &.{ "receipts", "get", "--computer", "1", "--from", "1" }, .want = .form },
        .{ .args = &.{ "receipts", "get", "2", "--to", "3" }, .want = .form },
        .{ .args = &.{ "receipts", "export", "--format", "jsonl" }, .want = .form },
        .{ .args = &.{ "receipts", "export", "2", "--computer", "1", "--from", "1", "--to", "2" }, .want = .form },
        .{ .args = &.{ "receipts", "export", "2", "--format", "bundle" }, .want = .needs },
        // The engine's own record is named by leaving the computer out, never by 0.
        .{ .args = &.{ "record", "query", "0" }, .want = .bad_value },
        .{ .args = &.{ "record", "head", "0" }, .want = .bad_value },
        // A text the engine's validation refuses is refused here, by the engine's name, before
        // anything is asked; a wrong command line is said before it.
        .{ .args = &.{ "computers", "setup", "Main", "open" }, .want = .refused_value },
        .{ .args = &.{ "network", "allow_host", "1", "127.0.0.1" }, .want = .refused_value },
        .{ .args = &.{ "secrets", "attach", "1", "1", "lower" }, .want = .refused_value },
        .{ .args = &.{ "secrets", "add", "bad name", "--host", "a.com", "--value-stdin" }, .want = .refused_value },
        .{ .args = &.{ "secrets", "add", "gh", "--host", "10.0.0.1", "--value-stdin" }, .want = .refused_value },
        .{ .args = &.{ "checkpoints", "create", "1", "--label=" }, .want = .refused_value },
        .{ .args = &.{ "network", "allow_host", "1", "127.0.0.1", "--bogus" }, .want = .unknown_flag },
        .{ .args = &.{ "network", "allow_host", "X", "127.0.0.1" }, .want = .bad_value },
        .{ .args = &.{ "secrets", "add", "bad name", "--value-stdin" }, .want = .missing },
        // What is required is said first, before the forms.
        .{ .args = &.{ "secrets", "add", "gh", "--value-stdin" }, .want = .missing },
        .{ .args = &.{ "engine", "status", "--json=yes" }, .want = .global_value },
        .{ .args = &.{ "engine", "status", "--data" }, .want = .global_value },
        .{ .args = &.{ "engine", "status", "--data=" }, .want = .global_value },
    };
    for (cases) |case| {
        const got = try problemOf(case.args);
        if (std.meta.activeTag(got) != case.want) {
            for (case.args) |a| std.debug.print("{s} ", .{a});
            std.debug.print(": {s}, not {s}\n", .{ @tagName(std.meta.activeTag(got)), @tagName(case.want) });
            return error.TestUnexpectedResult;
        }
    }
    // Both forms of `receipts get`, each whole.
    try testing.expectEqual(@as(?u64, 2), (try run(&.{ "receipts", "get", "2" })).optNumber(.receipts_get, "receipt"));
    const between = try run(&.{ "receipts", "get", "--computer", "1", "--from", "1", "--to", "3" });
    try testing.expectEqual(@as(?u64, 3), between.optNumber(.receipts_get, "to"));
    const export_between = try run(&.{ "receipts", "export", "--computer", "1", "--from", "1", "--to", "3", "--format", "jsonl" });
    try testing.expectEqual(@as(?u64, 1), export_between.optNumber(.receipts_export, "from"));
    // A word after `--` is an argument, even when it starts with `-`: a secret's name may.
    try testing.expectEqualStrings("-x", (try run(&.{ "secrets", "add", "--host", "a.com", "--value-stdin", "--", "-x" })).text(.secrets_add, "name"));
}

test "a text the engine refuses carries the engine's name: invalid_host for a host, invalid_input for any other" {
    const host = parse(&.{ "network", "allow_host", "1", "192.168.1.10" }).what.usage;
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_host), host.refusal());
    try testing.expectEqualStrings("192.168.1.10", host.problem.refused_value.given);
    for ([_][]const []const u8{
        &.{ "computers", "setup", "Main", "open" },
        &.{ "secrets", "add", "bad name", "--host", "a.com", "--value-stdin" },
        &.{ "secrets", "add", "gh", "--host", "a.com", "--host", "a.com", "--value-stdin" },
        &.{ "secrets", "attach", "1", "1", "lower" },
        &.{ "checkpoints", "create", "1", "--label", "tab\there" },
    }) |args| try testing.expectEqual(@as(?api.ErrorCode, .invalid_input), parse(args).what.usage.refusal());
    // A wrong command line names no refusal.
    try testing.expectEqual(@as(?api.ErrorCode, null), parse(&.{ "computers", "get", "0" }).what.usage.refusal());
}

test "a host with an underscore inside a part of its name is taken, and one that starts or ends a part is not" {
    try testing.expectEqualStrings("my_app.example.com", (try run(&.{ "network", "allow_host", "1", "my_app.example.com" })).text(.network_allow_host, "host"));
    for ([_][]const u8{ "_app.example.com", "app_.example.com", "my_app", "app.example_com" }) |host| {
        try testing.expectEqual(@as(?api.ErrorCode, .invalid_host), parse(&.{ "network", "allow_host", "1", host }).what.usage.refusal());
    }
}

test "a secret's value is never taken from the command line, and the word after the flag is passed over" {
    for ([_][]const []const u8{
        &.{ "secrets", "add", "gh", "--host", "a.com", "--value", "ghp_x" },
        &.{ "secrets", "add", "gh", "--host", "a.com", "--value=ghp_x" },
        &.{ "--value", "ghp_x", "secrets", "add", "gh", "--host", "a.com" },
        &.{ "computers", "list", "--value", "ghp_x" },
    }) |args| {
        const u = switch (parse(args).what) {
            .usage => |u| u,
            .run, .help, .version, .llms, .schema, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => return error.TestUnexpectedResult,
        };
        try testing.expect(std.meta.activeTag(u.problem) == .secret_value_flag);
    }
}

test "help, the manifest, the version and the schema come before what is wrong" {
    try testing.expect(std.meta.activeTag(parse(&.{ "computers", "get", "x", "--help" }).what) == .help);
    const scope = parse(&.{ "computers", "-h" }).what.help;
    try testing.expectEqual(@as(?api.Group, .computers), scope.group);
    try testing.expect(std.meta.activeTag(parse(&.{ "--llms", "nothing" }).what) == .llms);
    try testing.expect(std.meta.activeTag(parse(&.{"--version"}).what) == .version);
    const s = parse(&.{ "--schema", "computers", "setup" }).what.schema;
    try testing.expectEqual(@as(?Action, .computers_setup), s.action);
    try testing.expect(std.meta.activeTag(parse(&.{ "--schema", "computers", "nothing" }).what) == .usage);
}

test "a flag's value is never read as a flag of every command" {
    const label = parse(&.{ "checkpoints", "create", "1", "--label", "--json" });
    try testing.expect(!label.json);
    try testing.expectEqualStrings("--json", label.what.run.optText(.checkpoints_create, "label").?);
    const data = parse(&.{ "--data", "--json", "engine", "status" });
    try testing.expect(!data.json);
    try testing.expectEqualStrings("--json", data.data.?);
    // A word given in place of an id is said as it was written.
    try testing.expectEqualStrings("-1", parse(&.{ "computers", "get", "-1" }).what.usage.problem.unknown_flag);
}

test "ravine proxy takes one computer id and the data directory, and nothing else" {
    switch (parse(&.{ "proxy", "12" }).what) {
        .proxy => |p| try testing.expectEqual(@as(u64, 12), p.computer),
        else => return error.TestUnexpectedResult,
    }
    const with_data = parse(&.{ "proxy", "3", "--data", "/d" });
    try testing.expectEqualStrings("/d", with_data.data.?);
    try testing.expectEqualStrings("/d", parse(&.{ "proxy", "--data=/d", "3" }).data.?);
    switch (parse(&.{ "proxy", "--help" }).what) {
        .help => |scope| try testing.expectEqual(@as(?api.Group, null), scope.group),
        else => return error.TestUnexpectedResult,
    }
    switch (parse(&.{ "proxy", "-h" }).what) {
        .help => |scope| try testing.expectEqual(@as(?api.Group, null), scope.group),
        else => return error.TestUnexpectedResult,
    }
    const wrong = [_][]const []const u8{
        &.{"proxy"},
        &.{ "proxy", "0" },
        &.{ "proxy", "main" },
        &.{ "proxy", "-1" },
        &.{ "proxy", "1", "2" },
        &.{ "proxy", "1", "--json" },
        &.{ "proxy", "1", "--data" },
        &.{ "proxy", "1", "--data=" },
        &.{ "proxy", "1", "--data", "/a", "--data", "/b" },
        &.{ "proxy", "1", "-L", "1:2:3" },
        &.{ "proxy", "99999999999999999999999" },
    };
    for (wrong) |args| {
        switch (parse(args).what) {
            .usage => |u| {
                try testing.expectEqual(Problem.proxy_usage, u.problem);
                try testing.expectEqual(@as(?api.ErrorCode, null), u.refusal());
            },
            else => return error.TestUnexpectedResult,
        }
    }
    // Only the first word that is no flag is `proxy`: elsewhere it is a word like any other.
    try testing.expectEqualStrings("proxy", (try problemOf(&.{ "engine", "proxy", "1" })).unknown_action);
    try testing.expectEqualStrings("nope", (try problemOf(&.{ "nope", "proxy", "1" })).unknown_group);
}

test "ravine proxy takes the variables the user allows, each a pattern, a few at most" {
    switch (parse(&.{ "proxy", "4", "--allow-env", "AWS_REGION", "--allow-env=GH_*" }).what) {
        .proxy => |p| {
            try testing.expectEqual(@as(u64, 4), p.computer);
            try testing.expectEqual(@as(usize, 2), p.allowed().len);
            try testing.expectEqualStrings("AWS_REGION", p.allowed()[0]);
            try testing.expectEqualStrings("GH_*", p.allowed()[1]);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (parse(&.{ "proxy", "--allow-env", "X_Y9", "4", "--data", "/d" }).what) {
        .proxy => |p| try testing.expectEqual(@as(usize, 1), p.allowed().len),
        else => return error.TestUnexpectedResult,
    }
    var many: [allow_env_max + 1][]const u8 = undefined;
    var args: [3 + 2 * (allow_env_max + 1)][]const u8 = undefined;
    args[0] = "proxy";
    args[1] = "4";
    for (&many, 0..) |*m, i| {
        m.* = "A";
        args[2 + 2 * i] = "--allow-env";
        args[3 + 2 * i] = m.*;
    }
    const wrong = [_][]const []const u8{
        &.{ "proxy", "4", "--allow-env" },
        &.{ "proxy", "4", "--allow-env=" },
        &.{ "proxy", "4", "--allow-env", "*" },
        &.{ "proxy", "4", "--allow-env", "**" },
        &.{ "proxy", "4", "--allow-env", "?*" },
        &.{ "proxy", "4", "--allow-env", "A B" },
        &.{ "proxy", "4", "--allow-env", "-A" },
        &.{ "proxy", "4", "--allow-env", "A\nB" },
        &.{ "proxy", "4", "--allow-env", "a'b" },
        args[0 .. 2 + 2 * (allow_env_max + 1)],
    };
    for (wrong) |w| {
        switch (parse(w).what) {
            .usage => |u| try testing.expectEqual(Problem.proxy_usage, u.problem),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "a rule is on a host or on a service, never both and never neither, and takes one kind of field match" {
    const bad = [_]struct { args: []const []const u8, want: std.meta.Tag(Problem) }{
        .{ .args = &.{ "network", "add-rule", "1", "x", "deny" }, .want = .form },
        .{ .args = &.{ "network", "add-rule", "1", "x", "deny", "pypi.org", "--service", "11434" }, .want = .form },
        .{ .args = &.{ "network", "add-rule", "1", "x", "deny", "--service", "11434", "--equals", "a", "--prefix", "b" }, .want = .exclusive },
        .{ .args = &.{ "network", "add-rule", "1", "x", "deny", "--service", "0" }, .want = .bad_value },
        .{ .args = &.{ "network", "add-rule", "1", "x", "deny", "--service", "65536" }, .want = .bad_value },
        .{ .args = &.{ "network", "add-rule", "1", "x", "deny", "--service", "11434", "--suffix", "a", "--suffix", "b", "--suffix", "c", "--suffix", "d", "--suffix", "e", "--suffix", "f", "--suffix", "g", "--suffix", "h", "--suffix", "i" }, .want = .too_many },
    };
    for (bad) |case| {
        const got = try problemOf(case.args);
        if (std.meta.activeTag(got) != case.want) {
            for (case.args) |a| std.debug.print("{s} ", .{a});
            std.debug.print(": {s}, not {s}\n", .{ @tagName(std.meta.activeTag(got)), @tagName(case.want) });
            return error.TestUnexpectedResult;
        }
    }
    const p = try run(&.{ "network", "add-rule", "1", "x", "allow", "--service", "11434", "--field", "model", "--equals", "llama3", "--equals", "qwen3" });
    try testing.expectEqual(@as(?u64, 11434), p.optNumber(.network_add_rule, "service"));
    try testing.expect(p.optText(.network_add_rule, "host") == null);
    var buf: [most_max][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 2), p.texts(.network_add_rule, "equals", &buf).len);
}

test "a service is granted by port with a label given as --name, and the label is required" {
    const p = try run(&.{ "network", "grant-service", "1", "11434", "--name", "ollama" });
    try testing.expectEqual(@as(u64, 11434), p.number(.network_grant_service, "port"));
    try testing.expectEqualStrings("ollama", p.text(.network_grant_service, "name"));
    try testing.expectEqual(std.meta.Tag(Problem).missing, std.meta.activeTag(try problemOf(&.{ "network", "grant-service", "1", "11434" })));
    try testing.expectEqual(std.meta.Tag(Problem).extra_argument, std.meta.activeTag(try problemOf(&.{ "network", "grant-service", "1", "11434", "ollama" })));
    const r = try run(&.{ "network", "revoke-service", "1", "11434" });
    try testing.expectEqual(@as(u64, 11434), r.number(.network_revoke_service, "port"));
}

/// The computer a command line names, as the parser read it: a number or a name.
fn computerOf(comptime action: Action, req: *const Request) Given {
    return req.what.run.slots[Parsed.indexOf(action, "computer")].values[0];
}

test "a computer is named by its id or its name, on this machine unless the command line names a host" {
    // A name or an id with no dot is this machine's, whatever hosts are registered.
    const bare = parse(&.{ "computers", "start", "api" });
    try testing.expect(bare.host == null);
    try testing.expectEqualStrings("api", computerOf(.computers_start, &bare).name);
    const by_id = parse(&.{ "computers", "start", "3" });
    try testing.expect(by_id.host == null);
    try testing.expectEqual(@as(u64, 3), by_id.what.run.number(.computers_start, "computer"));

    // `name.host`, and an id written the same way, is the host's.
    const remote = parse(&.{ "computers", "start", "api.devbox" });
    try testing.expectEqualStrings("devbox", remote.host.?);
    try testing.expectEqualStrings("api", computerOf(.computers_start, &remote).name);
    const remote_id = parse(&.{ "computers", "stop", "3.devbox" });
    try testing.expectEqualStrings("devbox", remote_id.host.?);
    try testing.expectEqual(@as(u64, 3), remote_id.what.run.number(.computers_stop, "computer"));

    // `--host`, before or after the action, with a bare name, an id, or no computer at all.
    for ([_][]const []const u8{
        &.{ "--host", "devbox", "computers", "list" },
        &.{ "computers", "list", "--host=devbox" },
        &.{ "computers", "--host", "devbox", "list" },
        &.{ "computers", "start", "api", "--host", "devbox" },
        &.{ "computers", "start", "api.devbox", "--host", "devbox" },
        &.{ "checkpoints", "create", "api.devbox", "--label", "before" },
        &.{ "checkpoints", "fork", "api.devbox", "2", "api2" },
        &.{ "checkpoints", "fork", "api.devbox", "2", "api2.devbox" },
        &.{ "checkpoints", "fork", "7", "2", "api2.devbox" },
        &.{ "receipts", "get", "--computer", "api.devbox", "--from", "1", "--to", "2" },
        &.{ "network", "add-rule", "api.devbox", "x", "deny", "pypi.org" },
        &.{ "secrets", "list", "--host", "devbox" },
        &.{ "secrets", "attach", "1", "api.devbox", "GH_TOKEN" },
        &.{ "engine", "status", "--host", "devbox" },
    }) |args| {
        const req = parse(args);
        switch (req.what) {
            .run => {},
            .help, .version, .llms, .schema, .usage, .proxy, .ssh_install, .relay, .proxy_vm, .host, .store, .ssh_entries, .recipe => {
                for (args) |a| std.debug.print("{s} ", .{a});
                std.debug.print(": not read\n", .{});
                return error.TestUnexpectedResult;
            },
        }
        try testing.expectEqualStrings("devbox", req.host.?);
    }
    // A new computer is named with its host the same way: its name is the half before the dot.
    const setup = parse(&.{ "computers", "setup", "api.devbox", "open" });
    try testing.expectEqualStrings("devbox", setup.host.?);
    try testing.expectEqualStrings("api", setup.what.run.text(.computers_setup, "name"));
    const fork = parse(&.{ "checkpoints", "fork", "api.devbox", "2", "api2.devbox" });
    try testing.expectEqualStrings("api2", fork.what.run.text(.checkpoints_fork, "name"));

    // `local` is this machine, said outright: not the same as naming no host, which for a list
    // is every host.
    try testing.expectEqualStrings("local", parse(&.{ "computers", "list", "--host", "local" }).host.?);
    try testing.expectEqualStrings("local", parse(&.{ "computers", "start", "api", "--host", "local" }).host.?);
    try testing.expect(parse(&.{ "computers", "list" }).host == null);

    // A dotted word of a parameter that names no computer is itself: a host a rule is on.
    const allow = parse(&.{ "network", "allow_host", "1", "pypi.org" });
    try testing.expect(allow.host == null);
    try testing.expectEqualStrings("pypi.org", allow.what.run.text(.network_allow_host, "host"));
}

test "a command line names one host: two are refused, and so is a word that is no host or no computer of one" {
    const cases = [_]struct { args: []const []const u8, want: std.meta.Tag(Problem) }{
        .{ .args = &.{ "computers", "start", "api.mini", "--host", "devbox" }, .want = .host_conflict },
        .{ .args = &.{ "--host", "devbox", "computers", "start", "api.mini" }, .want = .host_conflict },
        .{ .args = &.{ "computers", "start", "api.devbox", "--host", "local" }, .want = .host_conflict },
        .{ .args = &.{ "computers", "list", "--host", "devbox", "--host", "mini" }, .want = .host_conflict },
        // No fork from one host to another.
        .{ .args = &.{ "checkpoints", "fork", "api.devbox", "2", "api2.mini" }, .want = .host_conflict },
        .{ .args = &.{ "secrets", "attach", "1", "api.devbox", "GH_TOKEN", "--host", "mini" }, .want = .host_conflict },
        .{ .args = &.{ "computers", "list", "--host", "Dev" }, .want = .bad_host },
        .{ .args = &.{ "computers", "list", "--host", "dev.box" }, .want = .bad_host },
        .{ .args = &.{ "computers", "list", "--host", "localhost" }, .want = .bad_host },
        .{ .args = &.{ "computers", "list", "--host", "-x" }, .want = .bad_host },
        .{ .args = &.{ "computers", "list", "--host=" }, .want = .bad_host },
        .{ .args = &.{ "computers", "list", "--host" }, .want = .global_value },
        // This machine is never named after a dot, and a computer has one host.
        .{ .args = &.{ "computers", "start", "api.local" }, .want = .bad_value },
        .{ .args = &.{ "computers", "start", "api.localhost" }, .want = .bad_value },
        .{ .args = &.{ "computers", "start", "api.devbox.mini" }, .want = .bad_value },
        .{ .args = &.{ "computers", "start", ".devbox" }, .want = .bad_value },
        .{ .args = &.{ "computers", "start", "api." }, .want = .bad_value },
        .{ .args = &.{ "computers", "start", "api.Dev" }, .want = .bad_value },
        .{ .args = &.{ "computers", "start", "Api.devbox" }, .want = .bad_value },
        .{ .args = &.{ "computers", "start", "0.devbox" }, .want = .bad_value },
        .{ .args = &.{ "computers", "setup", "api.devbox.mini", "open" }, .want = .bad_value },
        // Only a computer is named with its host: another id is a number.
        .{ .args = &.{ "secrets", "delete", "1.devbox" }, .want = .bad_value },
        .{ .args = &.{ "secrets", "delete", "gh" }, .want = .bad_value },
        .{ .args = &.{ "checkpoints", "restore", "api.devbox", "2.devbox" }, .want = .bad_value },
    };
    for (cases) |case| {
        const got = try problemOf(case.args);
        if (std.meta.activeTag(got) != case.want) {
            for (case.args) |a| std.debug.print("{s} ", .{a});
            std.debug.print(": {s}, not {s}\n", .{ @tagName(std.meta.activeTag(got)), @tagName(case.want) });
            return error.TestUnexpectedResult;
        }
    }
    // A wrong command line names no refusal of the engine's.
    try testing.expectEqual(@as(?api.ErrorCode, null), parse(&.{ "computers", "list", "--host", "Dev" }).what.usage.refusal());
}

test "after secrets add, --host is the secret's own: where it is sent, never the host it is stored on" {
    var sent: [most_max][]const u8 = undefined;
    // The hosts a secret is sent to, as before: no host of the fleet is named.
    const local = parse(&.{ "secrets", "add", "gh", "--host", "api.github.com", "--host", "uploads.github.com", "--value-stdin" });
    try testing.expect(local.host == null);
    try testing.expectEqual(@as(usize, 2), local.what.run.texts(.secrets_add, "host", &sent).len);
    // The host it is stored on comes before the action.
    for ([_][]const []const u8{
        &.{ "--host", "devbox", "secrets", "add", "gh", "--host", "api.github.com", "--value-stdin" },
        &.{ "secrets", "--host=devbox", "add", "gh", "--host", "api.github.com", "--value-stdin" },
    }) |args| {
        const req = parse(args);
        try testing.expectEqualStrings("devbox", req.host.?);
        const to = req.what.run.texts(.secrets_add, "host", &sent);
        try testing.expectEqual(@as(usize, 1), to.len);
        try testing.expectEqualStrings("api.github.com", to[0]);
    }
    // A registered host's name after the action is no host a secret is sent to: it is refused by
    // the engine's name, and the secret is stored nowhere.
    const misplaced = parse(&.{ "secrets", "add", "gh", "--host", "devbox", "--value-stdin" });
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_host), misplaced.what.usage.refusal());
}

test "ravine engine relay and proxy-vm take the data directory, and proxy-vm one computer id" {
    switch (parse(&.{ "engine", "relay" }).what) {
        .relay => {},
        else => return error.TestUnexpectedResult,
    }
    const with_data = parse(&.{ "engine", "relay", "--data", "/srv/ravine" });
    try testing.expectEqualStrings("/srv/ravine", with_data.data.?);
    try testing.expect(with_data.what == .relay);
    try testing.expectEqualStrings("/d", parse(&.{ "engine", "relay", "--data=/d" }).data.?);
    for ([_][]const []const u8{
        &.{ "engine", "relay", "3" },
        &.{ "engine", "relay", "--json" },
        &.{ "engine", "relay", "--data" },
        &.{ "engine", "relay", "--data", "/a", "--data", "/b" },
        &.{ "engine", "relay", "--host", "devbox" },
    }) |args| try testing.expectEqual(Problem.relay_usage, try problemOf(args));
    // The engine's own actions are read as before.
    try testing.expectEqual(Action.engine_status, (try run(&.{ "engine", "status" })).action);
    try testing.expectEqualStrings("relay", (try problemOf(&.{ "computers", "relay" })).unknown_action);

    switch (parse(&.{ "proxy-vm", "12" }).what) {
        .proxy_vm => |computer| try testing.expectEqual(@as(u64, 12), computer),
        else => return error.TestUnexpectedResult,
    }
    const vm = parse(&.{ "proxy_vm", "--data", "/srv/ravine", "4" });
    try testing.expectEqualStrings("/srv/ravine", vm.data.?);
    try testing.expectEqual(@as(u64, 4), vm.what.proxy_vm);
    for ([_][]const []const u8{
        &.{"proxy-vm"},
        &.{ "proxy-vm", "0" },
        &.{ "proxy-vm", "api" },
        &.{ "proxy-vm", "1", "2" },
        &.{ "proxy-vm", "1", "--host", "devbox" },
        &.{ "proxy-vm", "1", "--allow-env", "X" },
        &.{ "proxy-vm", "1", "-A" },
    }) |args| try testing.expectEqual(Problem.proxy_vm_usage, try problemOf(args));
}

test "ravine proxy takes the host of a computer of another machine" {
    switch (parse(&.{ "proxy", "7", "--host", "devbox", "--data", "/d" }).what) {
        .proxy => |p| {
            try testing.expectEqual(@as(u64, 7), p.computer);
            try testing.expectEqualStrings("devbox", p.host.?);
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(parse(&.{ "proxy", "7" }).what.proxy.host == null);
    for ([_][]const []const u8{
        &.{ "proxy", "7", "--host" },
        &.{ "proxy", "7", "--host=" },
        &.{ "proxy", "7", "--host", "local" },
        &.{ "proxy", "7", "--host", "Dev" },
        &.{ "proxy", "7", "--host", "a.b" },
        &.{ "proxy", "7", "--host", "-oProxyCommand=x" },
        &.{ "proxy", "7", "--host", "devbox", "--host", "mini" },
    }) |args| try testing.expectEqual(Problem.proxy_usage, try problemOf(args));
}

test "ravine host and ravine store take their actions and words, and nothing else" {
    switch (parse(&.{ "host", "add", "devbox", "me@devbox.ts.net", "--remote-data", "/srv/ravine", "--data", "/d" }).what) {
        .host => |h| {
            try testing.expectEqualStrings("devbox", h.add.name);
            try testing.expectEqualStrings("me@devbox.ts.net", h.add.ssh_target);
            try testing.expectEqualStrings("/srv/ravine", h.add.remote_data.?);
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(parse(&.{ "host", "add", "devbox", "devbox" }).what.host.add.remote_data == null);
    try testing.expect(parse(&.{ "host", "list" }).what.host == .list);
    try testing.expectEqualStrings("devbox", parse(&.{ "host", "remove", "devbox" }).what.host.remove);
    try testing.expect(parse(&.{ "host", "status" }).what.host.status == null);
    try testing.expectEqualStrings("devbox", parse(&.{ "host", "status", "devbox" }).what.host.status.?);
    try testing.expectEqualStrings("/d", parse(&.{ "host", "list", "--data=/d" }).data.?);
    try testing.expect(parse(&.{ "host", "sync-ssh" }).what.host.sync_ssh == null);
    try testing.expectEqualStrings("devbox", parse(&.{ "host", "sync_ssh", "devbox" }).what.host.sync_ssh.?);
    try testing.expect(parse(&.{ "host", "authorize-key", "--data", "/d" }).what.host == .authorize_key);
    for ([_][]const []const u8{
        &.{"host"},
        &.{ "host", "explode" },
        &.{ "host", "add" },
        &.{ "host", "add", "devbox" },
        &.{ "host", "add", "devbox", "h", "extra" },
        &.{ "host", "add", "devbox", "h", "--remote-data" },
        &.{ "host", "add", "devbox", "-oProxyCommand=x" },
        &.{ "host", "list", "devbox" },
        &.{ "host", "list", "--remote-data", "/d" },
        &.{ "host", "list", "--json" },
        &.{ "host", "remove" },
        &.{ "host", "remove", "a", "b" },
        &.{ "host", "status", "a", "b" },
        &.{ "host", "status", "--host", "devbox" },
        &.{ "host", "sync-ssh", "a", "b" },
        &.{ "host", "sync-ssh", "--remote-data", "/d" },
        // A key is read from standard input, never from the command line.
        &.{ "host", "authorize-key", "ssh-ed25519" },
        &.{ "host", "authorize-key", "--json" },
    }) |args| try testing.expectEqual(Problem.host_usage, try problemOf(args));

    const status = parse(&.{ "store", "status" }).what.store;
    try testing.expect(status.what == .status and status.host == null);
    const grow = parse(&.{ "store", "grow", "80", "--host", "devbox" }).what.store;
    try testing.expectEqual(@as(u64, 80), grow.what.grow);
    try testing.expectEqualStrings("devbox", grow.host.?);
    try testing.expect(parse(&.{ "store", "status", "--host=local" }).what.store.host == null);
    for ([_][]const []const u8{
        &.{"store"},
        &.{ "store", "shrink", "1" },
        &.{ "store", "status", "1" },
        &.{ "store", "grow" },
        &.{ "store", "grow", "0" },
        &.{ "store", "grow", "ten" },
        &.{ "store", "grow", "-1" },
        &.{ "store", "grow", "1", "2" },
        &.{ "store", "grow", "9999999999" },
        &.{ "store", "status", "--host" },
        &.{ "store", "status", "--json" },
    }) |args| try testing.expectEqual(Problem.store_usage, try problemOf(args));
    try testing.expectEqualStrings("Dev", (try problemOf(&.{ "store", "status", "--host", "Dev" })).bad_host);

    try testing.expect(parse(&.{"ssh-entries"}).what == .ssh_entries);
    try testing.expectEqualStrings("/srv/ravine", parse(&.{ "ssh_entries", "--data", "/srv/ravine" }).data.?);
    for ([_][]const []const u8{
        &.{ "ssh-entries", "devbox" },
        &.{ "ssh-entries", "--json" },
        &.{ "ssh-entries", "--data" },
        &.{ "ssh-entries", "--data", "/a", "--data", "/b" },
    }) |args| try testing.expectEqual(Problem.ssh_entries_usage, try problemOf(args));
}

test "ravine server primary group and --server alias work across onboarding subcommands, proxy, store, and API commands" {
    try testing.expect(parse(&.{ "server", "list" }).what.host == .list);
    try testing.expect(parse(&.{ "server", "sign-key", "--data", "/srv/ravine" }).what.host == .sign_key);
    try testing.expect(parse(&.{ "server", "sign_key" }).what.host == .sign_key);
    try testing.expect(parse(&.{ "host", "sign-key" }).what.host == .sign_key);
    try testing.expectEqualStrings("/usr/local/bin/ravine", parse(&.{ "server", "add", "devbox", "me@devbox", "--remote-ravine", "/usr/local/bin/ravine" }).what.host.add.remote_ravine.?);

    const chk = parse(&.{ "server", "check", "me@devbox", "--remote-data", "/srv/ravine", "--ssh-path", "/usr/bin/ssh" }).what.host.check;
    try testing.expectEqualStrings("me@devbox", chk.ssh_target);
    try testing.expectEqualStrings("/srv/ravine", chk.remote_data.?);
    try testing.expectEqualStrings("/usr/bin/ssh", chk.ssh_path.?);

    const setup = parse(&.{ "server", "setup", "devbox", "me@devbox", "--bundle", "/tmp/bundle", "--remote-data=/srv/ravine", "--data", "/d" });
    try testing.expectEqualStrings("/d", setup.data.?);
    try testing.expectEqualStrings("devbox", setup.what.host.setup.name);
    try testing.expectEqualStrings("me@devbox", setup.what.host.setup.ssh_target);
    try testing.expectEqualStrings("/tmp/bundle", setup.what.host.setup.bundle);
    try testing.expectEqualStrings("/srv/ravine", setup.what.host.setup.remote_data.?);
    try testing.expectEqualStrings("devbox", parse(&.{ "server", "install", "devbox", "me@devbox", "--bundle", "/tmp/bundle" }).what.host.setup.name);

    const upd = parse(&.{ "server", "update", "devbox", "--bundle", "/tmp/bundle", "--ssh-path", "/tmp/ssh" }).what.host.update;
    try testing.expectEqualStrings("devbox", upd.name);
    try testing.expectEqualStrings("/tmp/bundle", upd.bundle);
    try testing.expectEqualStrings("/tmp/ssh", upd.ssh_path.?);

    const uninst = parse(&.{ "server", "uninstall", "devbox", "--ssh-path", "/tmp/ssh" }).what.host.uninstall.remote;
    try testing.expectEqualStrings("devbox", uninst.name);
    try testing.expectEqualStrings("/tmp/ssh", uninst.ssh_path.?);

    const uninst_local = parse(&.{ "server", "uninstall", "--local", "--remote-data", "/srv/ravine" }).what.host.uninstall.local;
    try testing.expectEqualStrings("/srv/ravine", uninst_local.remote_data.?);

    for ([_][]const []const u8{
        &.{"server"},
        &.{ "server", "check" },
        &.{ "server", "check", "a", "b" },
        &.{ "server", "check", "me@devbox", "--bundle", "/tmp/b" },
        &.{ "server", "setup", "devbox", "me@devbox" },
        &.{ "server", "setup", "devbox", "--bundle", "/tmp/b" },
        &.{ "server", "update", "devbox" },
        &.{ "server", "update", "devbox", "--bundle", "/tmp/b", "--remote-data", "/srv" },
        &.{ "server", "uninstall" },
        &.{ "server", "uninstall", "--local", "devbox" },
        &.{ "server", "uninstall", "--local", "--ssh-path", "/tmp/ssh" },
        &.{ "server", "uninstall", "devbox", "--remote-data", "/srv" },
        &.{ "server", "sign-key", "extra" },
    }) |args| try testing.expectEqual(Problem.host_usage, try problemOf(args));

    // `--server` works on API commands, `secrets add` (distinct from Boundary's `--host`), `proxy`, and `store`.
    try testing.expectEqualStrings("devbox", parse(&.{ "computers", "list", "--server", "devbox" }).host.?);
    try testing.expectEqualStrings("devbox", parse(&.{ "computers", "list", "--server=devbox" }).host.?);
    try testing.expectEqualStrings("devbox", parse(&.{ "secrets", "add", "gh", "--server", "devbox", "--host", "api.github.com", "--value-stdin" }).host.?);
    try testing.expectEqual(Problem.host_conflict, try problemOf(&.{ "computers", "list", "--server", "devbox", "--host", "mini" }));
    try testing.expectEqualStrings("devbox", parse(&.{ "proxy", "7", "--server", "devbox" }).what.proxy.host.?);
    try testing.expectEqualStrings("devbox", parse(&.{ "store", "status", "--server", "devbox" }).what.store.host.?);
    try testing.expect(parse(&.{ "store", "status", "--server=local" }).what.store.host == null);
}

test "the flags of every command are read before a command that is no group as they are after it" {
    const pairs = [_]struct { before: []const []const u8, after: []const []const u8 }{
        .{ .before = &.{ "--data", "/d", "host", "list" }, .after = &.{ "host", "list", "--data", "/d" } },
        .{ .before = &.{ "--data=/d", "server", "status", "devbox" }, .after = &.{ "server", "status", "devbox", "--data=/d" } },
        .{ .before = &.{ "--data", "/d", "store", "status" }, .after = &.{ "store", "status", "--data", "/d" } },
        .{ .before = &.{ "--server", "devbox", "--data", "/d", "store", "grow", "80" }, .after = &.{ "store", "grow", "80", "--server", "devbox", "--data", "/d" } },
        .{ .before = &.{ "--data", "/d", "proxy", "3" }, .after = &.{ "proxy", "3", "--data", "/d" } },
        .{ .before = &.{ "--host", "devbox", "proxy", "3" }, .after = &.{ "proxy", "3", "--host", "devbox" } },
        .{ .before = &.{ "--data", "/d", "proxy-vm", "3" }, .after = &.{ "proxy-vm", "3", "--data", "/d" } },
        .{ .before = &.{ "--data", "/d", "ssh-install", "--uninstall" }, .after = &.{ "ssh-install", "--uninstall", "--data", "/d" } },
        .{ .before = &.{ "--data", "/d", "ssh-entries" }, .after = &.{ "ssh-entries", "--data", "/d" } },
        .{ .before = &.{ "--data", "/d", "engine", "relay" }, .after = &.{ "engine", "relay", "--data", "/d" } },
        .{ .before = &.{ "--server", "devbox", "recipe", "build", "tools" }, .after = &.{ "recipe", "build", "tools", "--host", "devbox" } },
        .{ .before = &.{ "recipe", "build", "tools", "--server", "devbox" }, .after = &.{ "recipe", "build", "tools", "--host", "devbox" } },
        .{ .before = &.{ "--host=devbox", "--data", "/d", "recipe", "build", "tools" }, .after = &.{ "recipe", "build", "tools", "--host", "devbox", "--data", "/d" } },
    };
    for (pairs) |pair| {
        errdefer std.debug.print("{s} {s} ...\n", .{ pair.before[0], pair.before[1] });
        const before = parse(pair.before);
        const after = parse(pair.after);
        try testing.expect(std.meta.activeTag(after.what) != .usage);
        try testing.expectEqualDeep(after, before);
    }
    // A flag given on both sides, a server for a command that names none, and a wrong server.
    try testing.expectEqual(Problem.host_usage, try problemOf(&.{ "--data", "/a", "host", "list", "--data", "/b" }));
    try testing.expectEqual(Problem.host_usage, try problemOf(&.{ "--server", "devbox", "host", "list" }));
    try testing.expectEqual(Problem.store_usage, try problemOf(&.{ "--server", "devbox", "store", "status", "--server", "devbox" }));
    try testing.expectEqualStrings("Dev", (try problemOf(&.{ "--server", "Dev", "store", "status" })).bad_host);
    // One given twice before the command is said as such, whatever the command.
    for ([_][]const []const u8{ &.{ "store", "status" }, &.{ "server", "list" }, &.{ "host", "list" }, &.{ "proxy", "3" }, &.{ "proxy-vm", "3" }, &.{"ssh-install"}, &.{"ssh-entries"}, &.{ "engine", "relay" }, &.{ "recipe", "list" } }) |words| {
        for ([_]struct { []const []const u8, []const u8 }{
            .{ &.{ "--data", "/a", "--data", "/b" }, "data" },
            .{ &.{ "--server", "devbox", "--server=mini" }, "server" },
            .{ &.{ "--host", "devbox", "--server", "mini" }, "server" },
        }) |given| {
            var args: [8][]const u8 = undefined;
            @memcpy(args[0..given[0].len], given[0]);
            @memcpy(args[given[0].len..][0..words.len], words);
            const all = args[0 .. given[0].len + words.len];
            errdefer std.debug.print("{s} ... {s}\n", .{ given[0][0], words[0] });
            try testing.expectEqualStrings(given[1], (try problemOf(all)).given_twice);
        }
        // One given no value, as before a group.
        try testing.expectEqualStrings("data", (try problemOf(&.{ "--data=", words[0], words[words.len - 1] })).global_value);
    }
    try testing.expectEqualStrings("Dev", (try problemOf(&.{ "recipe", "build", "tools", "--server", "Dev" })).bad_host);
    try testing.expect(parse(&.{ "--server", "local", "store", "status" }).what.store.host == null);
    // What prints plain text alone refuses --json, and says so as a program that gave it reads.
    for ([_][]const []const u8{ &.{ "host", "list", "--json" }, &.{ "--json", "host", "list" }, &.{ "store", "status", "--json" }, &.{ "--json", "ssh-install" } }) |args| {
        const req = parse(args);
        try testing.expect(req.json and req.what == .usage and req.what.usage.problem != .unknown_group);
    }
    // The value of a flag is no command, and a group after a flag is still a group.
    try testing.expect(parse(&.{ "--data", "store", "engine", "status" }).what == .run);
}
