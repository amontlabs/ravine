//! The source check (`engine-states-and-failures`, `tigerstyle-by-place`, `every-check-runs`).
//! It reads every file under `src/`, with Zig's own parser so that comments and strings never
//! count as code, and holds each to the list of its place:
//!
//! - the core (`src/core/`) refuses the ways of writing the compiler lets through:
//!   - an `else` or `_` prong in a `switch`: a state or a failure is read by a `switch` that
//!     names every case;
//!   - comparing a value with an enum tag (`== .running`, `== State.running`), or a tag's name
//!     with a name written out (`eql(u8, @tagName(s), "running")`), which forgets the cases added
//!     later;
//!   - `catch unreachable`, and any `catch`, or `else` of an `if` on a failure, that does not name
//!     its failure and `switch` on it;
//!   - a function whose failures are inferred (`!T`), or `anyerror`, rather than a set it names;
//!   - a bare `unreachable`, `@panic`, `std.debug.panic` and its kin (`panicExtra`), `@trap`,
//!     `@breakpoint` and `@setRuntimeSafety`: every stop is a defined stop;
//!   - `@truncate`, `@ptrCast`, `@bitCast`, `@intCast` and the other casts nothing checks
//!     (`@constCast`, `@ptrFromInt`, `@alignCast`, ...), `+%`, `-%`, `*%`, the wrapped result of
//!     `@addWithOverflow` and its kin, the saturating `+|`, `-|`, `*|`, `<<|` and
//!     `std.math.lossyCast`, and bytes read as another type (`std.mem.bytesAsValue` and its kin,
//!     an `extern` or `packed` union), outside `checked.zig`;
//!   - `x.?`, `<<` on a value known only at run time, `<<=` and `std.math.shl`, outside
//!     `checked.zig`: an optional taken as present goes through `checked.present`, and the bits a
//!     shift drops are never lost unseen. `1 << 4`, two numbers written out, is a constant;
//!   - `orelse return;`, alone or in a block, which leaves a function as if a row it looked for
//!     were not needed, and the same written as an `if`: `if (x == null) return;`, or
//!     `if (find(...)) |row|` with no `else` as the last statement of a function. A missing row
//!     that is right says so in an `else` of its own;
//!   - a print or a log;
//!   - the parts of `std` that reach the disk, the network, the clock, threads, the process,
//!     the heap or a library opened by hand, and machine code (`asm`);
//!   - any part of `std` not on `std_allowed`, a name of `std` the check cannot read
//!     (`@field(std, "deb" ++ "ug")`), `@import("std")` anywhere but a top-level constant that is
//!     not `pub`, and `std` anywhere but on the left of a field access or of `@field`, or such a
//!     constant: handed to a function, its parts pass unseen. A constant bound to `std` or a part
//!     of it is never `pub`, and the file never reaches its own `std` as a declaration
//!     (`@This().std`, `@field(@This(), ...)`, `@field` on an import of itself). `std.testing` is
//!     named only by a constant no code but the tests names;
//!   - `TODO` and `FIXME`;
//!   - an `@import` of anything but `std`, a file of the core, or the protocol;
//!   - an `@import` that leaves the core and the protocol, where record lines are written: a
//!     module but the build's options, or a path that resolves, its `..` undone, outside
//!     `src/core/` and `src/protocol/`. Facts and reports do not pass through the core
//!     (`lines-bypass-the-core`), and `build.zig` gives the module of the core, `engine`, no
//!     module to import;
//!   - building an `Input`, or holding one that can be changed, anywhere but in `input.zig`;
//!   - a function that calls itself, by its name or as a method of its own type: the core has
//!     no recursion, so its stack has a bound. A call that gives a `comptime` type parameter
//!     another type is another function, which the compiler makes, and passes;
//! - the protocol (`src/protocol/`) holds the core's rules for states, failures and stops, and its
//!   rules for `std` and for what writes record lines: the core imports it. It imports only
//!   `std`, its own files, the core's and the build's options. What it sends holds no `usize` or
//!   `isize`, whose size is the machine's word: no field, union payload or enum tag type of its
//!   containers but its codec's cursors (`protocol_cursors`);
//! - the recorder's `extern` and `packed` structs, whose bytes are what it writes, hold no `usize`
//!   or `isize` either;
//! - every file that ships never swallows a failure (`catch {}`, an empty `else |err|`, `catch
//!   unreachable`), never turns a failed parse or read into 0, even in a `switch` on its failure,
//!   never turns its safety checks off, has no `TODO`, never builds an `Input`, and never asserts
//!   two conditions at once (`assert(a and b)`): a stop says which condition broke;
//! - the loop, the recorder, the drivers, the client and appcore never compare tags;
//! - the command (`src/command/`) never compares tags, not even through `std.meta.eql`, has no
//!   `else` or `_` prong in a `switch`, never stops with a bare `unreachable` or `@panic`, and
//!   never prints with `std.debug.print` or `std.log`: what it prints goes through the writers
//!   it is given. It waits for a session with `remote`, never with `proc.wait` or
//!   `proc.waitUntil`, which leave what the session said unprinted;
//! - the loop and the recorder reach the disk and the clock only through the `sys.Sys` they are
//!   given (`core-and-its-loop-simulated`): no free function of `sys` that calls the system, no
//!   `std.c`, `std.posix`, `std.DynLib` or `extern` function, no `asm`, no call of a function of
//!   theirs that takes no machine (`datadir.open`, `Scope.open`, `recorder.verify`,
//!   `recorder.query`, `recorder.readHeadFile`, `datadir.checkPrivateFile`), which the suites
//!   alone call; the real machine, `sys.real`, named only as the default of the server's options
//!   and by those functions, each one `return` of its twin that takes a machine, never to call
//!   it; `sys` never under another name, and no `@extern`; the loop's sockets go through
//!   `io/socket`, and only `server.zig` holds the pipe that wakes its wait;
//! - the client changes what a client shows only through `core.projection.Follower`;
//! - the helper (`src/helper/`) never compares tags, not even through `std.meta.eql`, never stops
//!   with a bare `unreachable`, `@panic` or `x.?`, and never prints with `std.debug.print` or
//!   `std.log` or writes to standard error, which could carry a secret: what it writes goes
//!   through the writers it is given.
//!
//! `std` is `std` under any name a file gives it, and so are `std.debug`, `std.log`, `std.math`
//! and `std.meta`, in the function that names them or else the whole file; `@field(std, "posix")`
//! is `std.posix`.
//! A tag is a tag in every file that compares one, whether the core, the protocol or the file
//! itself declares its enum, and a constant that holds a tag is one. A commented-out test is
//! refused everywhere. Test blocks are not read: they are not part of what ships. A file or a
//! directory of `src/` that is a link is refused, whatever its name: the compiler follows it, and
//! the check reads only files and walks only directories.
//!
//! Every test the tree holds runs (`every-check-runs`): `build.zig` lists each module and
//! whether `zig build test` runs its tests, and every file that holds a test must be one of
//! those roots, or named by `_ = ...` in a test of a file that is. A test is declared at the top
//! of its file: one inside a container runs only when a test names the container, and `zig build
//! test` says nothing of it otherwise. A test skipped on purpose is listed below with its reason.
//!
//! What ships is checked over the whole tree: every file of `src/` that is not a test is built
//! into the engine, the helper, its guard, the command or the client's library, through imports
//! whose names are used (the compiler reads nothing else), and every command of the helper's
//! control protocol is sent by one of them. What is not yet is listed with its reason, and the
//! check fails once a listed one is, so the lists only shrink.
//!
//! A refused form in a file other work owns is listed with its count in `quarantined_findings`;
//! the check fails once the count changes.
//!
//! `check/planted/` holds files of refused forms, each named for its rule, and trees of files for
//! the rules of what ships, each named for its rule; this check's own test fails unless it refuses
//! every one of them in every place its rule holds, and unless every rule has one
//! (`check-must-catch-a-fault`).

const std = @import("std");
const Ast = std.zig.Ast;

pub const Rule = enum {
    parse_error,
    else_prong,
    underscore_prong,
    tag_comparison,
    catch_unreachable,
    catch_wildcard,
    inferred_error_set,
    bare_unreachable,
    panic,
    set_runtime_safety,
    unchecked_cast,
    wrapping_arithmetic,
    print_or_log,
    io_import,
    todo_marker,
    foreign_import,
    input_built_outside,
    input_mutable,
    silent_orelse_return,
    saturating_arithmetic,
    catch_empty,
    failure_as_zero,
    direct_os_call,
    projection_mutation,
    commented_out_test,
    /// `std.meta.eql`: a comparison that reads a union's or an enum's tag as an equality, and
    /// forgets the cases added later, as `==` on a tag does.
    meta_eql,
    /// A part of `std` that is not on `std_allowed`, a name of `std` the check cannot read
    /// (`@field(std, "deb" ++ "ug")`), or `std` handed on where the check cannot follow it.
    std_unlisted,
    /// `x.?`: an optional taken as present with nothing said of why it is.
    unchecked_unwrap,
    /// `<<` on a value known only at run time, `<<=` and `std.math.shl`: the bits shifted out are
    /// lost with no failure.
    unchecked_shift,
    /// An `@import` of the recorder, the loop, the receipts or the engine's module: what writes
    /// record lines, which never pass through the core (`lines-bypass-the-core`).
    record_line_import,
    /// A function of the core that calls itself, by its name or through its own type: the core
    /// has no recursion (`tigerstyle-by-place`), so its stack has a bound.
    direct_recursion,
    /// `assert(a and b)`: two conditions in one assertion, so a stop on it does not say which
    /// broke. Each condition is its own `assert`.
    compound_assert,
    /// A `usize` or `isize` in a field of a type the protocol sends, or of an `extern` or `packed`
    /// struct of the recorder, whose bytes are what it writes: a layout that depends on the
    /// machine's word (`formats-carry-versions`).
    arch_sized_int_in_wire,
    /// `proc.wait` and `proc.waitUntil` in the command: what a session's ssh said is printed whole
    /// only by `remote.wait`, `remote.waitUntil` and `remote.reap`, which wait for it and for that.
    session_wait_silent,
};

/// Where a file is, which decides the rules it is held to.
pub const Zone = enum {
    core,
    protocol,
    loop,
    recorder,
    drivers,
    client,
    /// What the app's hosts share beside the client (`src/appcore/`).
    appcore,
    /// `ravine`, the command (`src/command/`).
    command,
    receipts,
    io,
    /// The helper (`src/helper/`), which runs in the computer.
    helper,
    /// `main_engine.zig` and `engine.zig`, the roots of the program and of the engine's module.
    program,
    /// A file that holds only tests.
    tests,
};

/// The zone of a file, by its path under `src/`.
pub fn zoneOf(path: []const u8) Zone {
    const dirs = [_]struct { []const u8, Zone }{
        .{ "core/", .core },         .{ "protocol/", .protocol }, .{ "loop/", .loop },
        .{ "recorder/", .recorder }, .{ "drivers/", .drivers },   .{ "client/", .client },
        .{ "appcore/", .appcore },   .{ "command/", .command },   .{ "receipts/", .receipts },
        .{ "io/", .io },             .{ "helper/", .helper },
    };
    for (dirs) |d| {
        if (std.mem.startsWith(u8, path, d[0])) return d[1];
    }
    if (std.mem.eql(u8, path, "core_test.zig")) return .tests;
    return .program;
}

/// Whether `rule` holds in `zone`.
pub fn applies(zone: Zone, rule: Rule) bool {
    const everywhere = switch (rule) {
        .parse_error, .commented_out_test => true,
        else => false,
    };
    if (everywhere) return true;
    // What no file that ships does: swallow a failure, turn a failed read into 0, turn its
    // safety checks off, leave a marker, or build an `Input`.
    const shipped = switch (rule) {
        .catch_unreachable, .catch_empty, .set_runtime_safety, .todo_marker, .failure_as_zero, .input_built_outside, .compound_assert => true,
        else => false,
    };
    return switch (zone) {
        .core => switch (rule) {
            .direct_os_call, .projection_mutation, .arch_sized_int_in_wire, .session_wait_silent => false,
            else => true,
        },
        .protocol => shipped or switch (rule) {
            .else_prong, .underscore_prong, .tag_comparison, .catch_wildcard, .bare_unreachable, .panic => true,
            .print_or_log, .io_import, .inferred_error_set, .std_unlisted, .record_line_import, .foreign_import => true,
            .arch_sized_int_in_wire => true,
            else => false,
        },
        .loop => shipped or rule == .tag_comparison or rule == .direct_os_call,
        .recorder => shipped or rule == .tag_comparison or rule == .direct_os_call or rule == .arch_sized_int_in_wire,
        .drivers => shipped or rule == .tag_comparison,
        .client => shipped or rule == .tag_comparison or rule == .projection_mutation,
        .appcore => shipped or rule == .tag_comparison,
        .command => shipped or switch (rule) {
            .tag_comparison, .meta_eql, .else_prong, .underscore_prong, .bare_unreachable, .panic, .print_or_log, .session_wait_silent => true,
            else => false,
        },
        // The helper prints nothing that could carry a secret: what it writes goes through the
        // writers it is given.
        .helper => shipped or switch (rule) {
            .tag_comparison, .meta_eql, .bare_unreachable, .panic, .print_or_log, .unchecked_unwrap => true,
            else => false,
        },
        .receipts, .io, .program => shipped,
        .tests => false,
    };
}

/// The path a planted file is checked at in `zone`: under the zone's directory, so the exemptions
/// of a path (`checked.zig`, `input.zig`, `server.zig`) never apply to it.
fn plantedPath(zone: Zone) []const u8 {
    return switch (zone) {
        .core => "planted.zig",
        .protocol => "protocol/planted.zig",
        .loop => "loop/planted.zig",
        .recorder => "recorder/planted.zig",
        .drivers => "drivers/planted.zig",
        .client => "client/planted.zig",
        .appcore => "appcore/planted.zig",
        .command => "command/planted.zig",
        .receipts => "receipts/planted.zig",
        .io => "io/planted.zig",
        .helper => "helper/planted.zig",
        .program => "planted.zig",
        .tests => "core_test.zig",
    };
}

pub const Finding = struct {
    rule: Rule,
    line: usize,
    column: usize,
};

/// The file that may narrow and wrap, by its path under `src/core/`.
const checked_file = "checked.zig";
/// The file that may build an `Input`, by its path under `src/core/`.
const input_file = "input.zig";
/// The protocol, the one file outside the core it may import, relative to `src/core/`.
const protocol_file = "../protocol/api.zig";
/// The parts of `std` the core and the protocol may name, each whole or, where it holds more than
/// data, only through the members listed: `std.debug` only for `assert`, `std.crypto` only for
/// its hashes, its authenticators and `secureZero`. Every other part is refused, so a part added
/// to `std` later is refused until it is listed here.
const std_allowed = [_]struct { name: []const u8, members: []const []const u8 }{
    .{ .name = "mem", .members = &.{} },
    .{ .name = "math", .members = &.{} },
    .{ .name = "meta", .members = &.{} },
    .{ .name = "enums", .members = &.{} },
    .{ .name = "ascii", .members = &.{} },
    .{ .name = "fmt", .members = &.{} },
    .{ .name = "hash", .members = &.{} },
    .{ .name = "EnumArray", .members = &.{} },
    .{ .name = "debug", .members = &.{"assert"} },
    .{ .name = "crypto", .members = &.{ "hash", "auth", "secureZero" } },
};
/// The modules a file of the core or the protocol may import beside `std`: the build's options,
/// which hold only values. Every other module is outside the core and the protocol, where record
/// lines are written.
const inner_modules = [_][]const u8{"build_options"};
/// The directories of `src/` a file of the core or the protocol may import from.
const inner_dirs = [_][]const u8{ "core", "protocol" };
/// The parts of `std` the core never reaches: disk, network, clock, threads, process, heap.
const io_parts = [_][]const u8{ "Io", "fs", "net", "Thread", "os", "posix", "heap", "process", "time", "c", "Progress", "Random", "Build", "http", "child_process", "DynLib", "dynamic_library", "options", "Options" };
/// The parts of `std` that call the system, which the loop and the recorder reach only through a
/// `sys.Sys`: a library opened by hand among them, whose functions are the system's. `std.fs` is
/// refused but for `std.fs.path`, and `std.Io` but for its writers and readers in memory.
/// `std.Options.debug_io` is an `Io` of the process, which reaches the disk, the clock and the
/// system's entropy: `std.options` and `std.Options` are refused with it.
const os_parts = [_][]const u8{ "c", "posix", "os", "process", "Thread", "net", "http", "child_process", "Progress", "DynLib", "dynamic_library", "options", "Options" };
const io_in_memory = [_][]const u8{ "Writer", "Reader", "Limit" };
/// What the loop and the recorder may name of `sys`: its types, the interface, and the functions
/// that only make a path or free a list. The machine itself, `sys.real`, only the server names,
/// as the default of the machine its options give, and never to call it.
const sys_allowed = [_][]const u8{
    "Sys",       "PathBuf",   "Fd",         "Uid",       "path_max",  "is_darwin",
    "pathZ",     "freeNames", "Info",       "OpenMode",  "Placed",    "WriteError",
    "ReadError", "OpenError", "ClockError", "ListError", "LockError", "ReadFileError",
    "Mutex",
};
/// The functions of the loop and the recorder that reach the real machine with none given, by
/// the name they are called through and their own name. The suites call them; the loop and the
/// recorder never do, by either name or bare: they pass on the machine they were given. Each is
/// one `return` of its twin that takes a machine (`openWithSys`, `verifyWithSys`, ...) given
/// `&sys.real`, and that is the only other place the loop and the recorder name the machine.
const real_machine_calls = [_][2][]const u8{
    .{ "datadir", "open" },   .{ "Scope", "open" },            .{ "recorder", "verify" },
    .{ "recorder", "query" }, .{ "recorder", "readHeadFile" }, .{ "datadir", "checkPrivateFile" },
};
/// The file of the loop that holds the pipe that wakes its wait.
const server_file = "loop/server.zig";

/// The protocol's codec cursors: the buffer the encoder writes into and the reader the decoder
/// reads from. They hold a position in memory and are never encoded, so a `usize` in them is no
/// layout of the wire.
const protocol_cursors = [_][]const u8{ "BufferWriter", "Reader" };

/// A name a file gives to `std`, to one of its parts, to itself or to a file it imports.
const Quoted = std.AutoHashMapUnmanaged(Ast.TokenIndex, []const u8);

/// The name of an identifier, with `@"..."` undone, owned by `gpa`. An identifier the compiler
/// would refuse keeps its text.
fn identName(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    if (text.len < 3 or !std.mem.startsWith(u8, text, "@\"")) return gpa.dupe(u8, text);
    return std.zig.string_literal.parseAlloc(gpa, text[1..]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLiteral => return gpa.dupe(u8, text),
    };
}

/// Fills `quoted` with the name of every identifier of `tree` written `@"..."`.
fn collectQuoted(gpa: std.mem.Allocator, tree: *const Ast, quoted: *Quoted) error{OutOfMemory}!void {
    for (0..tree.tokens.len) |i| {
        const token: Ast.TokenIndex = @intCast(i);
        if (tree.tokenTag(token) != .identifier) continue;
        const text = tree.tokenSlice(token);
        if (!std.mem.startsWith(u8, text, "@\"")) continue;
        const name = try identName(gpa, text);
        errdefer gpa.free(name);
        try quoted.put(gpa, token, name);
    }
}

fn freeQuoted(gpa: std.mem.Allocator, quoted: *Quoted) void {
    var it = quoted.valueIterator();
    while (it.next()) |name| gpa.free(name.*);
    quoted.deinit(gpa);
}

const Alias = struct {
    name: []const u8,
    kind: Kind,
    /// The tokens the name is seen in.
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    /// What the name is bound to.
    init: Ast.Node.Index,

    const Kind = enum {
        std,
        debug,
        log,
        math,
        meta,
        /// `std.Io.File` or `std.fs.File`, whose `stderr` is standard error.
        io_file,
        /// Any other part of `std`: `std.mem`, `std.mem.eql`.
        part,
        this,
        /// An `@import` of a file or a module.
        import,
    };

    /// The kinds that name `std` or something in it.
    fn inStd(kind: Kind) bool {
        return switch (kind) {
            .std, .debug, .log, .math, .meta, .io_file, .part => true,
            .this, .import => false,
        };
    }
};

const Checker = struct {
    tree: *const Ast,
    gpa: std.mem.Allocator,
    /// The names of the identifiers written `@"..."`, by token.
    quoted: *const Quoted,
    findings: *std.ArrayList(Finding),
    zone: Zone,
    /// The file's path under `src/core/` in the core, under `src/` elsewhere.
    path: []const u8,
    may_cast: bool,
    may_build_input: bool,
    /// The names of the enum, tagged union and error set types of the core and the protocol.
    enums: *const Names,
    /// Those this file declares itself.
    own_enums: *const Names,
    /// Constants that hold a tag: `const running: State = .running;`.
    tag_consts: Names = .empty,
    /// Other names this file gives the type `Input`: `const In = input.Input;`.
    input_types: Names = .empty,
    /// Other names this file gives `std`, its parts that hold prints, stops, shifts and
    /// comparisons, the file itself and the files it imports: `const zstd = @import("std");`,
    /// `const d = std.debug;`. Each is read as what it names, in the function or test that
    /// declares it, or in the whole file.
    aliases: std.ArrayList(Alias) = .empty,
    /// The nodes where `std` may stand as the left of a field access or of `@field`.
    std_lhs: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty,
    /// What a top-level constant that is not `pub` is bound to: the one place `@import("std")` may
    /// stand, and with `std_lhs` the places `std` may. Anywhere else, `std` is handed on where the
    /// check cannot follow it.
    std_decls: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty,
    /// The kinds of `api.Event`, which only `core.projection` applies.
    event_kinds: *const Names,
    /// Names bound to an `Input` in this file: constants made by `validate` or `fromLog`, and
    /// parameters of type `Input`.
    inputs: Names = .empty,
    tests: std.ArrayList([2]Ast.TokenIndex) = .empty,
    /// The top-level `comptime` blocks.
    comptimes: std.ArrayList([2]Ast.TokenIndex) = .empty,
    /// The functions the file declares, for a call that names the function it is in.
    fns: std.ArrayList(Ast.Node.Index) = .empty,
    /// The containers bound to a constant, `const Tree = struct { ... }`: their tokens and name.
    containers: std.ArrayList(struct { node: Ast.Node.Index, first: Ast.TokenIndex, last: Ast.TokenIndex, name: []const u8 }) = .empty,
    /// Names bound to `@This()`: `const Self = @This();`.
    this_names: Names = .empty,
    /// Names of the file bound to a type that holds a `usize` or `isize`: `const Len = usize;`.
    arch_aliases: Names = .empty,

    fn report(c: *Checker, rule: Rule, token: Ast.TokenIndex) !void {
        if (!applies(c.zone, rule)) return;
        const loc = c.tree.tokenLocation(0, token);
        try c.findings.append(c.gpa, .{ .rule = rule, .line = loc.line + 1, .column = loc.column + 1 });
    }

    fn inComptime(c: *const Checker, token: Ast.TokenIndex) bool {
        for (c.comptimes.items) |range| {
            if (token >= range[0] and token <= range[1]) return true;
        }
        return false;
    }

    fn inTest(c: *const Checker, token: Ast.TokenIndex) bool {
        for (c.tests.items) |range| {
            if (token >= range[0] and token <= range[1]) return true;
        }
        return false;
    }

    /// The text of `token`; for an identifier, its name, with `@"..."` undone: `@"std"` is `std`.
    fn slice(c: *const Checker, token: Ast.TokenIndex) []const u8 {
        if (c.tree.tokenTag(token) == .identifier) if (c.quoted.get(token)) |name| return name;
        return c.tree.tokenSlice(token);
    }

    fn unwrap(c: *const Checker, node: Ast.Node.Index) Ast.Node.Index {
        var n = node;
        var depth: usize = 0;
        while (c.tree.nodeTag(n) == .grouped_expression and depth < 64) : (depth += 1) {
            n = c.tree.nodeData(n).node_and_token[0];
        }
        return n;
    }

    fn isIdentifier(c: *const Checker, node: Ast.Node.Index, name: []const u8) bool {
        return c.tree.nodeTag(node) == .identifier and std.mem.eql(u8, c.slice(c.tree.nodeMainToken(node)), name);
    }

    fn isEmptyBlock(c: *const Checker, node: Ast.Node.Index) bool {
        var buf: [2]Ast.Node.Index = undefined;
        const statements = c.tree.blockStatements(&buf, node) orelse return false;
        return statements.len == 0;
    }

    /// Whether `node` is a block that only throws `capture` away, `{ _ = err; }`: a failure
    /// swallowed as `catch {}` swallows it.
    fn onlyDiscards(c: *const Checker, node: Ast.Node.Index, capture: []const u8) bool {
        const tree = c.tree;
        var buf: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buf, c.unwrap(node)) orelse return false;
        if (statements.len == 0) return false;
        for (statements) |st| {
            if (tree.nodeTag(st) != .assign) return false;
            const lhs, const rhs = tree.nodeData(st).node_and_node;
            if (!c.isIdentifier(lhs, "_") or !c.isIdentifier(c.unwrap(rhs), capture)) return false;
        }
        return true;
    }

    /// Whether `node` is the number 0, in any base or spelling, given its type with `@as`, or
    /// as the value a labeled block breaks with.
    fn isZero(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        const n = c.unwrap(node);
        switch (tree.nodeTag(n)) {
            .number_literal => return switch (std.zig.parseNumberLiteral(c.slice(tree.nodeMainToken(n)))) {
                .int => |v| v == 0,
                .float => blk: {
                    const text = c.slice(tree.nodeMainToken(n));
                    for (text) |ch| {
                        if (ch != '0' and ch != '.' and ch != '_') break :blk false;
                    }
                    break :blk true;
                },
                .big_int, .failure => false,
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                if (!std.mem.eql(u8, c.slice(tree.nodeMainToken(n)), "@as")) return false;
                var buf: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buf, n).?;
                return params.len == 2 and c.isZero(params[1]);
            },
            .block_two, .block_two_semicolon, .block, .block_semicolon => {
                var buf: [2]Ast.Node.Index = undefined;
                const statements = tree.blockStatements(&buf, n).?;
                if (statements.len != 1 or tree.nodeTag(statements[0]) != .@"break") return false;
                const operand = tree.nodeData(statements[0]).opt_token_and_opt_node[1].unwrap() orelse return false;
                return c.isZero(operand);
            },
            else => return false,
        }
    }

    /// Whether `node` calls a function that parses or reads, through `try` or not.
    fn readsOrParses(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        var n = c.unwrap(node);
        if (tree.nodeTag(n) == .@"try") n = c.unwrap(tree.nodeData(n).node);
        var buf: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buf, n) orelse return false;
        const callee = c.lastName(call.ast.fn_expr) orelse return false;
        return std.mem.startsWith(u8, callee, "parse") or std.mem.startsWith(u8, callee, "read");
    }

    /// Whether `node` is `sys`, the module of the system's calls, by its name or as `io.sys`.
    fn namesSys(c: *const Checker, node: Ast.Node.Index) bool {
        const n = c.unwrap(node);
        return switch (c.tree.nodeTag(n)) {
            .identifier => c.isIdentifier(n, "sys"),
            .field_access => std.mem.eql(u8, c.slice(c.tree.nodeData(n).node_and_token[1]), "sys"),
            else => false,
        };
    }

    /// Whether `sys.real` at `field` is the default value of a field of the server's options:
    /// the one place the loop names the real machine, and never to call it.
    fn isDefaultMachine(c: *const Checker, field: Ast.TokenIndex) bool {
        const tree = c.tree;
        if (!std.mem.eql(u8, c.path, server_file)) return false;
        if (field + 1 < tree.tokens.len and tree.tokenTag(field + 1) == .period) return false;
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (node == .root) continue;
            const f = tree.fullContainerField(node) orelse continue;
            const value = f.ast.value_expr.unwrap() orelse continue;
            if (field >= tree.firstToken(value) and field <= tree.lastToken(value)) return true;
        }
        return false;
    }

    /// Whether `sys.real` at `field` is what one of `real_machine_calls` hands its twin: inside a
    /// function of that name whose body is one `return` of a call of its name and `WithSys`.
    fn inRealMachineTwin(c: *const Checker, field: Ast.TokenIndex) bool {
        const tree = c.tree;
        if (field + 1 < tree.tokens.len and tree.tokenTag(field + 1) == .period) return false;
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (node == .root or tree.nodeTag(node) != .fn_decl) continue;
            const proto_node, const body = tree.nodeData(node).node_and_node;
            if (field < tree.firstToken(body) or field > tree.lastToken(body)) continue;
            var pbuf: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&pbuf, proto_node) orelse return false;
            const fn_name = c.slice(proto.name_token orelse return false);
            const named = for (real_machine_calls) |rc| {
                if (std.mem.eql(u8, fn_name, rc[1])) break true;
            } else false;
            if (!named) return false;
            var sbuf: [2]Ast.Node.Index = undefined;
            const statements = tree.blockStatements(&sbuf, body) orelse return false;
            if (statements.len != 1 or tree.nodeTag(statements[0]) != .@"return") return false;
            const value = tree.nodeData(statements[0]).opt_node.unwrap() orelse return false;
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, c.unwrap(value)) orelse return false;
            const callee = c.lastName(call.ast.fn_expr) orelse return false;
            return std.mem.startsWith(u8, callee, fn_name) and std.mem.eql(u8, callee[fn_name.len..], "WithSys");
        }
        return false;
    }

    /// Whether the field after `field` in a chain such as `std.fs.path` is one of `names`.
    fn nextFieldIsOneOf(c: *const Checker, field: Ast.TokenIndex, names: []const []const u8) bool {
        const tree = c.tree;
        if (field + 2 >= tree.tokens.len) return false;
        if (tree.tokenTag(field + 1) != .period or tree.tokenTag(field + 2) != .identifier) return false;
        const next = c.slice(field + 2);
        for (names) |name| {
            if (std.mem.eql(u8, next, name)) return true;
        }
        return false;
    }

    /// The last name of an identifier, a field access, or `@field` with a name written out.
    fn lastName(c: *const Checker, node: Ast.Node.Index) ?[]const u8 {
        return switch (c.tree.nodeTag(node)) {
            .identifier => c.slice(c.tree.nodeMainToken(node)),
            .field_access => c.slice(c.tree.nodeData(node).node_and_token[1]),
            .builtin_call_two, .builtin_call_two_comma => (c.fieldBuiltin(node) orelse return null)[1],
            else => null,
        };
    }

    /// `@field(lhs, "name")`, as the field access it is: its left side and the name, when the
    /// name is a string literal with no escape. Null for anything else.
    fn fieldBuiltin(c: *const Checker, node: Ast.Node.Index) ?struct { Ast.Node.Index, []const u8 } {
        const tree = c.tree;
        switch (tree.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => return null,
        }
        if (!std.mem.eql(u8, c.slice(tree.nodeMainToken(node)), "@field")) return null;
        var buf: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, node).?;
        if (params.len != 2 or tree.nodeTag(params[1]) != .string_literal) return null;
        const literal = c.slice(tree.nodeMainToken(params[1]));
        if (literal.len < 2 or std.mem.indexOfScalar(u8, literal, '\\') != null) return null;
        return .{ params[0], literal[1 .. literal.len - 1] };
    }

    /// Whether `node` names a type `Input` or `ValidatedInput`, bare or through a field access.
    fn namesInput(c: *const Checker, node: Ast.Node.Index) bool {
        const name = c.lastName(node) orelse return false;
        return std.mem.eql(u8, name, "Input") or std.mem.eql(u8, name, "ValidatedInput") or c.input_types.contains(name);
    }

    /// Collects the constants that hold a tag, and the names given to the type `Input`, before
    /// the nodes are checked.
    fn collectNames(c: *Checker) !void {
        const tree = c.tree;
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            switch (tree.nodeTag(node)) {
                .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {},
                else => continue,
            }
            const decl = tree.fullVarDecl(node).?;
            const init = decl.ast.init_node.unwrap() orelse continue;
            const name = c.slice(decl.ast.mut_token + 1);
            if (tree.tokenTag(decl.ast.mut_token) == .keyword_const and c.isTagValue(init)) try c.tag_consts.put(c.gpa, name, {});
            if (!c.may_build_input and c.namesInput(init)) try c.input_types.put(c.gpa, name, {});
        }
        // Names given to `std`, to its parts and to files, and names given to those names, to any
        // depth: read again until no new name is found.
        var found = true;
        while (found) {
            found = false;
            for (0..tree.nodes.len) |i| {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
                switch (tree.nodeTag(node)) {
                    .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {},
                    else => continue,
                }
                const decl = tree.fullVarDecl(node).?;
                const init = decl.ast.init_node.unwrap() orelse continue;
                const name_token = decl.ast.mut_token + 1;
                const kind = c.aliasKind(init) orelse continue;
                const scope = c.scopeOf(name_token);
                const known = for (c.aliases.items) |a| {
                    if (a.kind == kind and a.first == scope[0] and std.mem.eql(u8, a.name, c.slice(name_token))) break true;
                } else false;
                if (known) continue;
                try c.aliases.append(c.gpa, .{ .name = c.slice(name_token), .kind = kind, .first = scope[0], .last = scope[1], .init = c.unwrap(init) });
                found = true;
            }
        }
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            switch (tree.nodeTag(node)) {
                .field_access => try c.std_lhs.put(c.gpa, c.unwrap(tree.nodeData(node).node_and_token[0]), {}),
                .builtin_call_two, .builtin_call_two_comma => {
                    if (!std.mem.eql(u8, c.slice(tree.nodeMainToken(node)), "@field")) continue;
                    var buf: [2]Ast.Node.Index = undefined;
                    const params = tree.builtinCallParams(&buf, node).?;
                    if (params.len == 2) try c.std_lhs.put(c.gpa, c.unwrap(params[0]), {});
                },
                else => {},
            }
        }
        for (tree.rootDecls()) |decl| {
            const var_decl = tree.fullVarDecl(decl) orelse continue;
            if (var_decl.visib_token != null or tree.tokenTag(var_decl.ast.mut_token) != .keyword_const) continue;
            const init = var_decl.ast.init_node.unwrap() orelse continue;
            try c.std_decls.put(c.gpa, c.unwrap(init), {});
        }
    }

    /// What a constant bound to `node` names, when it is one of the kinds of `Alias`.
    fn aliasKind(c: *const Checker, node: Ast.Node.Index) ?Alias.Kind {
        const tree = c.tree;
        const n = c.unwrap(node);
        if (c.isStd(n)) return .std;
        switch (tree.nodeTag(n)) {
            .identifier => {
                const token = tree.nodeMainToken(n);
                for (std.enums.values(Alias.Kind)) |kind| {
                    if (c.aliasAt(token, kind)) return kind;
                }
                return null;
            },
            .field_access => {
                const lhs, const field = tree.nodeData(n).node_and_token;
                return c.stdPart(lhs, c.slice(field));
            },
            .builtin_call_two, .builtin_call_two_comma => {
                const builtin = c.slice(tree.nodeMainToken(n));
                if (std.mem.eql(u8, builtin, "@This")) return .this;
                if (std.mem.eql(u8, builtin, "@import")) return .import;
                const access = c.fieldBuiltin(n) orelse return null;
                return c.stdPart(access[0], access[1]);
            },
            else => return null,
        }
    }

    /// The kind of `lhs.name` when `lhs` is `std` or something in it: one of the parts of `std`
    /// an alias tracks, `File`, or any other part.
    fn stdPart(c: *const Checker, lhs: Ast.Node.Index, name: []const u8) ?Alias.Kind {
        if (!c.rootedInStd(lhs)) return null;
        if (c.isStd(lhs)) for ([_]Alias.Kind{ .debug, .log, .math, .meta }) |kind| {
            if (std.mem.eql(u8, name, @tagName(kind))) return kind;
        };
        if (std.mem.eql(u8, name, "File")) return .io_file;
        return .part;
    }

    /// The tokens a name declared at `name_token` is seen in: the block or the container that
    /// declares it, or the whole file. A use outside that range is of another name; inside it,
    /// Zig refuses a parameter, a capture or a constant that shadows the name, so every use there
    /// is of it.
    fn scopeOf(c: *const Checker, name_token: Ast.TokenIndex) [2]Ast.TokenIndex {
        const tree = c.tree;
        var best: [2]Ast.TokenIndex = .{ 0, @intCast(tree.tokens.len - 1) };
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (node == .root) continue;
            const range: [2]Ast.TokenIndex = switch (tree.nodeTag(node)) {
                .block_two, .block_two_semicolon, .block, .block_semicolon => .{ tree.firstToken(node), tree.lastToken(node) },
                .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing => .{ tree.firstToken(node), tree.lastToken(node) },
                .container_decl_arg, .container_decl_arg_trailing => .{ tree.firstToken(node), tree.lastToken(node) },
                .tagged_union, .tagged_union_trailing, .tagged_union_two, .tagged_union_two_trailing => .{ tree.firstToken(node), tree.lastToken(node) },
                .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => .{ tree.firstToken(node), tree.lastToken(node) },
                else => continue,
            };
            if (name_token < range[0] or name_token > range[1]) continue;
            if (range[1] - range[0] < best[1] - best[0]) best = range;
        }
        return best;
    }

    /// Whether the name at `token` is an alias of `kind` seen there.
    fn aliasAt(c: *const Checker, token: Ast.TokenIndex, kind: Alias.Kind) bool {
        const name = c.slice(token);
        for (c.aliases.items) |a| {
            if (a.kind == kind and token >= a.first and token <= a.last and std.mem.eql(u8, a.name, name)) return true;
        }
        return false;
    }

    /// Whether `node` is the part `kind` of `std`: `std.debug`, `@field(std, "debug")`, or a name
    /// given to it. For a part `std` names (`debug`, `log`, `math`, `meta`), a name whose last part
    /// is the part's (`x.debug`) is read as it too; the other kinds are known only by their names.
    fn namesPart(c: *const Checker, node: Ast.Node.Index, kind: Alias.Kind) bool {
        const n = c.unwrap(node);
        const std_name = switch (kind) {
            .debug, .log, .math, .meta => true,
            .std, .io_file, .part, .this, .import => false,
        };
        if (std_name) if (c.lastName(n)) |last| if (std.mem.eql(u8, last, @tagName(kind))) return true;
        return c.tree.nodeTag(n) == .identifier and c.aliasAt(c.tree.nodeMainToken(n), kind);
    }

    /// Whether `node` is `@This()` or a name given to it.
    fn namesThis(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        const n = c.unwrap(node);
        return switch (tree.nodeTag(n)) {
            .identifier => c.aliasAt(tree.nodeMainToken(n), .this),
            .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, c.slice(tree.nodeMainToken(n)), "@This"),
            else => false,
        };
    }

    /// Whether `node` is `@This()`, an `@import` of this very file, or a name given to either:
    /// the file, whose declarations that are not `pub`, `std` among them, a name built at compile
    /// time may reach. Another file shows only what it makes `pub`, and a `pub` name for `std` is
    /// refused.
    fn namesSelf(c: *const Checker, node: Ast.Node.Index) error{OutOfMemory}!bool {
        const tree = c.tree;
        var n = c.unwrap(node);
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            switch (tree.nodeTag(n)) {
                .identifier => {
                    const token = tree.nodeMainToken(n);
                    if (c.aliasAt(token, .this)) return true;
                    const name = c.slice(token);
                    const alias = for (c.aliases.items) |a| {
                        if (a.kind == .import and token >= a.first and token <= a.last and std.mem.eql(u8, a.name, name)) break a;
                    } else return false;
                    n = alias.init;
                },
                .builtin_call_two, .builtin_call_two_comma => {
                    const builtin = c.slice(tree.nodeMainToken(n));
                    if (std.mem.eql(u8, builtin, "@This")) return true;
                    if (!std.mem.eql(u8, builtin, "@import")) return false;
                    var buf: [2]Ast.Node.Index = undefined;
                    const params = tree.builtinCallParams(&buf, n).?;
                    // An import the check cannot read may be of this file.
                    if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return true;
                    const target = std.zig.string_literal.parseAlloc(c.gpa, c.slice(tree.nodeMainToken(params[0]))) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidLiteral => return true,
                    };
                    defer c.gpa.free(target);
                    const resolved = try resolveImport(c.gpa, c.path, target) orelse return false;
                    defer c.gpa.free(resolved);
                    return std.mem.eql(u8, resolved, c.path);
                },
                else => return false,
            }
        }
        return true;
    }

    /// Whether `node` is `std`, a part of it, or a name given to either: what it is bound to
    /// reaches into `std`.
    fn rootedInStd(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        var n = c.unwrap(node);
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            if (c.isStd(n)) return true;
            switch (tree.nodeTag(n)) {
                .identifier => {
                    const token = tree.nodeMainToken(n);
                    for (std.enums.values(Alias.Kind)) |kind| {
                        if (Alias.inStd(kind) and c.aliasAt(token, kind)) return true;
                    }
                    return false;
                },
                .field_access => n = c.unwrap(tree.nodeData(n).node_and_token[0]),
                .builtin_call_two, .builtin_call_two_comma => {
                    if (!std.mem.eql(u8, c.slice(tree.nodeMainToken(n)), "@field")) return false;
                    var buf: [2]Ast.Node.Index = undefined;
                    const params = tree.builtinCallParams(&buf, n).?;
                    if (params.len != 2) return false;
                    n = c.unwrap(params[0]);
                },
                else => return false,
            }
        }
        return false;
    }

    /// Whether the part `name` of `std`, at `at` and ending at `end`, is on `std_allowed`; or is
    /// `std.testing` bound to a constant that only tests name.
    fn stdPartAllowed(c: *const Checker, name: []const u8, at: Ast.TokenIndex, end: Ast.TokenIndex) bool {
        for (std_allowed) |part| {
            if (!std.mem.eql(u8, name, part.name)) continue;
            return part.members.len == 0 or c.nextFieldIsOneOf(end, part.members);
        }
        return std.mem.eql(u8, name, "testing") and c.onlyTestsName(at);
    }

    /// Whether the part of `std` at `at` is what a top-level constant is bound to, and no code
    /// but the tests names that constant.
    fn onlyTestsName(c: *const Checker, at: Ast.TokenIndex) bool {
        const tree = c.tree;
        for (tree.rootDecls()) |decl| {
            const var_decl = tree.fullVarDecl(decl) orelse continue;
            const init = c.unwrap(var_decl.ast.init_node.unwrap() orelse continue);
            if (at < tree.firstToken(init) or at > tree.lastToken(init)) continue;
            if (tree.nodeTag(init) != .field_access or tree.nodeData(init).node_and_token[1] != at) return false;
            const name_token = var_decl.ast.mut_token + 1;
            const name = c.slice(name_token);
            for (0..tree.tokens.len) |i| {
                const t: Ast.TokenIndex = @intCast(i);
                if (t >= tree.firstToken(decl) and t <= tree.lastToken(decl)) continue;
                if (tree.tokenTag(t) != .identifier or !std.mem.eql(u8, c.slice(t), name)) continue;
                if (!c.inTest(t)) return false;
            }
            return true;
        }
        return false;
    }

    /// Whether `node` reads a tag: `.running`, `State.running` where `State` is an enum, tagged
    /// union or error set of the core or the protocol, `error.Name`, or the tag of a value
    /// (`std.meta.activeTag`, `@intFromEnum`, `@tagName`). A constant such as `Limits.max` is
    /// not a tag.
    fn isTag(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        const n = c.unwrap(node);
        if (c.isTagValue(n)) return true;
        switch (tree.nodeTag(n)) {
            .identifier => return c.tag_consts.contains(c.slice(tree.nodeMainToken(n))),
            // A byte of a tag's name, or its length: `@tagName(s)[0] == 'r'` is `s == .running`
            // spelled as text, and forgets the cases added later.
            .array_access => return c.isTagName(tree.nodeData(n).node_and_node[0]),
            .field_access => {
                const lhs, const field = tree.nodeData(n).node_and_token;
                return std.mem.eql(u8, c.slice(field), "len") and c.isTagName(lhs);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                const name = c.slice(tree.nodeMainToken(n));
                for ([_][]const u8{ "@intFromEnum", "@backingInt", "@tagName", "@intFromError", "@errorName" }) |reads_tag| {
                    if (std.mem.eql(u8, name, reads_tag)) return true;
                }
                return false;
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var buf: [1]Ast.Node.Index = undefined;
                const call = tree.fullCall(&buf, n).?;
                const callee = c.lastName(call.ast.fn_expr) orelse return false;
                return std.mem.eql(u8, callee, "activeTag");
            },
            else => return false,
        }
    }

    /// Whether `node` is a tag itself, as a constant may hold one: `.running`, `State.running`
    /// where `State` is an enum, tagged union or error set of the core, the protocol or this file,
    /// `error.Name`, or one of them given its type through `@as`.
    fn isTagValue(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        const n = c.unwrap(node);
        switch (tree.nodeTag(n)) {
            .enum_literal, .error_value => return true,
            .field_access => {
                const lhs = c.unwrap(tree.nodeData(n).node_and_token[0]);
                const owner = c.lastName(lhs) orelse return false;
                return c.enums.contains(owner) or c.own_enums.contains(owner);
            },
            .builtin_call_two, .builtin_call_two_comma => {
                if (!std.mem.eql(u8, c.slice(tree.nodeMainToken(n)), "@as")) return false;
                var buf: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buf, n).?;
                return params.len == 2 and c.isTag(params[1]);
            },
            else => return false,
        }
    }

    /// Whether `node` is `std`, by its name, by another name this file gives it, or as
    /// `@import("std")`.
    fn isStd(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        const n = c.unwrap(node);
        if (c.isIdentifier(n, "std")) return true;
        if (tree.nodeTag(n) == .identifier and c.aliasAt(tree.nodeMainToken(n), .std)) return true;
        switch (tree.nodeTag(n)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => return false,
        }
        if (!std.mem.eql(u8, c.slice(tree.nodeMainToken(n)), "@import")) return false;
        var buf: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, n).?;
        if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return false;
        const path = std.zig.string_literal.parseAlloc(c.gpa, c.slice(tree.nodeMainToken(params[0]))) catch return false;
        defer c.gpa.free(path);
        return std.mem.eql(u8, path, "std");
    }

    /// Whether `node` is a name bound to an `Input`, or such a name dereferenced.
    fn namesBoundInput(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        var n = c.unwrap(node);
        if (tree.nodeTag(n) == .deref) n = c.unwrap(tree.nodeData(n).node);
        if (tree.nodeTag(n) != .identifier) return false;
        return c.inputs.contains(c.slice(tree.nodeMainToken(n)));
    }

    /// The root name of an assignment's target: `in` for `in.body.x = ...`.
    fn rootName(c: *const Checker, node: Ast.Node.Index) ?[]const u8 {
        const tree = c.tree;
        var n = c.unwrap(node);
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            switch (tree.nodeTag(n)) {
                .field_access => n = c.unwrap(tree.nodeData(n).node_and_token[0]),
                .deref => n = c.unwrap(tree.nodeData(n).node),
                .unwrap_optional => n = c.unwrap(tree.nodeData(n).node_and_token[0]),
                .array_access => n = c.unwrap(tree.nodeData(n).node_and_node[0]),
                .identifier => return c.slice(tree.nodeMainToken(n)),
                else => return null,
            }
        }
        return null;
    }

    /// Collects the names bound to an `Input`, before the nodes are checked.
    fn collectInputs(c: *Checker) !void {
        const tree = c.tree;
        if (c.may_build_input) return;
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            switch (tree.nodeTag(node)) {
                .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                    const decl = tree.fullVarDecl(node).?;
                    const by_type = if (decl.ast.type_node.unwrap()) |t| c.namesInput(t) else false;
                    const by_init = if (decl.ast.init_node.unwrap()) |init| c.makesInput(init) else false;
                    if (by_type or by_init) try c.inputs.put(c.gpa, c.slice(decl.ast.mut_token + 1), {});
                },
                .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
                    var buf: [1]Ast.Node.Index = undefined;
                    const proto = tree.fullFnProto(&buf, node).?;
                    var it = proto.iterate(tree);
                    while (it.next()) |param| {
                        const type_expr = param.type_expr orelse continue;
                        const name = param.name_token orelse continue;
                        var t = type_expr;
                        if (tree.fullPtrType(t)) |ptr| t = ptr.ast.child_type;
                        if (c.namesInput(t)) try c.inputs.put(c.gpa, c.slice(name), {});
                    }
                },
                else => {},
            }
        }
    }

    /// Collects the functions, the named containers and the names of `@This()` the check of
    /// recursion reads.
    fn collectFunctions(c: *Checker) !void {
        const tree = c.tree;
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (node == .root) continue;
            if (tree.nodeTag(node) == .fn_decl) {
                try c.fns.append(c.gpa, node);
                continue;
            }
            const var_decl = tree.fullVarDecl(node) orelse continue;
            const init = c.unwrap(var_decl.ast.init_node.unwrap() orelse continue);
            const name = c.slice(var_decl.ast.mut_token + 1);
            var buf: [2]Ast.Node.Index = undefined;
            if (tree.fullContainerDecl(&buf, init) != null) {
                try c.containers.append(c.gpa, .{ .node = init, .first = tree.firstToken(init), .last = tree.lastToken(init), .name = name });
            } else if (c.isThis(init)) {
                try c.this_names.put(c.gpa, name, {});
            }
        }
    }

    /// Whether `node` is `@This()`.
    fn isThis(c: *const Checker, node: Ast.Node.Index) bool {
        const n = c.unwrap(node);
        return switch (c.tree.nodeTag(n)) {
            .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, c.slice(c.tree.nodeMainToken(n)), "@This"),
            else => false,
        };
    }

    /// The innermost function whose body holds `token`.
    fn enclosingFn(c: *const Checker, token: Ast.TokenIndex) ?Ast.Node.Index {
        const tree = c.tree;
        var best: ?Ast.Node.Index = null;
        var best_len: usize = std.math.maxInt(usize);
        for (c.fns.items) |f| {
            const body = tree.nodeData(f).node_and_node[1];
            const first = tree.firstToken(body);
            const last = tree.lastToken(body);
            if (token < first or token > last) continue;
            if (last - first < best_len) {
                best = f;
                best_len = last - first;
            }
        }
        return best;
    }

    /// The innermost container bound to a constant that holds `token`.
    fn enclosingContainer(c: *const Checker, token: Ast.TokenIndex) ?Ast.Node.Index {
        var best: ?Ast.Node.Index = null;
        var best_len: usize = std.math.maxInt(usize);
        for (c.containers.items) |k| {
            if (token < k.first or token > k.last) continue;
            if (k.last - k.first < best_len) {
                best = k.node;
                best_len = k.last - k.first;
            }
        }
        return best;
    }

    /// The name of the constant the container `node` is bound to.
    fn containerName(c: *const Checker, node: Ast.Node.Index) ?[]const u8 {
        for (c.containers.items) |k| {
            if (k.node == node) return k.name;
        }
        return null;
    }

    /// Whether `node`, a type, is the container the function at `at` is declared in: `Self`,
    /// `@This()`, a name bound to it, or the container's own name, behind pointers, slices, arrays
    /// and `?`.
    fn namesOwnType(c: *const Checker, node: Ast.Node.Index, at: Ast.TokenIndex) bool {
        const tree = c.tree;
        var n = c.unwrap(node);
        var depth: usize = 0;
        while (depth < 8) : (depth += 1) {
            switch (tree.nodeTag(n)) {
                .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => n = c.unwrap(tree.fullPtrType(n).?.ast.child_type),
                .optional_type => n = c.unwrap(tree.nodeData(n).node),
                .array_type, .array_type_sentinel => n = c.unwrap(tree.fullArrayType(n).?.ast.elem_type),
                else => break,
            }
        }
        if (c.isThis(n)) return true;
        if (tree.nodeTag(n) != .identifier) return false;
        const name = c.slice(tree.nodeMainToken(n));
        if (c.this_names.contains(name)) return true;
        const own = c.containerName(c.enclosingContainer(at) orelse return false) orelse return false;
        return std.mem.eql(u8, name, own);
    }

    /// Whether `name` is bound again between `from` and `to`, by a constant, a variable or a
    /// capture: a call of it there calls the new binding, not the function.
    fn rebound(c: *const Checker, name: []const u8, from: Ast.TokenIndex, to: Ast.TokenIndex) bool {
        const tree = c.tree;
        var t = from + 1;
        while (t < to) : (t += 1) {
            if (tree.tokenTag(t) != .identifier or !std.mem.eql(u8, c.slice(t), name)) continue;
            const prev = tree.tokenTag(t - 1);
            if (prev == .keyword_const or prev == .keyword_var or prev == .pipe) return true;
            if (prev == .asterisk and tree.tokenTag(t - 2) == .pipe) return true;
            if (prev == .comma and t + 1 < tree.tokens.len and tree.tokenTag(t + 1) == .pipe) return true;
        }
        return false;
    }

    /// What a value's type is to the function at `at`: its own container, another type, or not
    /// known from the file.
    const Owner = enum { own, other, unknown };

    /// The type of a type expression, to the function at `at`.
    fn typeOwner(c: *const Checker, node: ?Ast.Node.Index, at: Ast.TokenIndex) Owner {
        return if (c.namesOwnType(node orelse return .unknown, at)) .own else .other;
    }

    /// The type of the value `node`, read in the function `f` at `at`: through the parameters, the
    /// locals and the captures it is bound to, the fields of the function's own container, and
    /// the file's constants. An element of a slice or array of the own type, and what a pointer
    /// or `?` holds, is the own type.
    fn valueOwner(c: *const Checker, node: Ast.Node.Index, f: Ast.Node.Index, at: Ast.TokenIndex, depth: usize) Owner {
        if (depth > 8) return .unknown;
        const tree = c.tree;
        const n = c.unwrap(node);
        return switch (tree.nodeTag(n)) {
            .identifier => c.nameOwner(c.slice(tree.nodeMainToken(n)), f, at, depth),
            .field_access => blk: {
                const lhs, const field = tree.nodeData(n).node_and_token;
                break :blk switch (c.valueOwner(lhs, f, at, depth + 1)) {
                    .own => c.fieldOwner(c.slice(field), at),
                    else => |o| o,
                };
            },
            .deref, .@"try", .address_of => c.valueOwner(tree.nodeData(n).node, f, at, depth + 1),
            .unwrap_optional => c.valueOwner(tree.nodeData(n).node_and_token[0], f, at, depth + 1),
            .array_access => c.valueOwner(tree.nodeData(n).node_and_node[0], f, at, depth + 1),
            .slice_open, .slice, .slice_sentinel => c.valueOwner(tree.fullSlice(n).?.ast.sliced, f, at, depth + 1),
            .builtin_call_two, .builtin_call_two_comma => if (c.isThis(n)) .own else .unknown,
            else => .unknown,
        };
    }

    /// The type of the field `name` of the container the function at `at` is declared in.
    fn fieldOwner(c: *const Checker, name: []const u8, at: Ast.TokenIndex) Owner {
        const tree = c.tree;
        const own = c.enclosingContainer(at) orelse return .unknown;
        var buf: [2]Ast.Node.Index = undefined;
        const decl = tree.fullContainerDecl(&buf, own) orelse return .unknown;
        for (decl.ast.members) |member| {
            const field = tree.fullContainerField(member) orelse continue;
            if (!std.mem.eql(u8, c.slice(field.ast.main_token), name)) continue;
            return c.typeOwner(field.ast.type_expr.unwrap(), at);
        }
        return .unknown;
    }

    /// The type of the value the name `name` is bound to at `at`, in the function `f`.
    fn nameOwner(c: *const Checker, name: []const u8, f: Ast.Node.Index, at: Ast.TokenIndex, depth: usize) Owner {
        const tree = c.tree;
        var buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buf, tree.nodeData(f).node_and_node[0]).?;
        var params = proto.iterate(tree);
        while (params.next()) |param| {
            const param_name = param.name_token orelse continue;
            if (std.mem.eql(u8, c.slice(param_name), name)) return c.typeOwner(param.type_expr, at);
        }
        // The binding in the function's body nearest before `at`: a constant, a variable or a
        // capture whose body holds `at`.
        const body = tree.nodeData(f).node_and_node[1];
        const first = tree.firstToken(body);
        var bound: ?Ast.TokenIndex = null;
        var owner: Owner = .unknown;
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (node == .root) continue;
            const start = tree.firstToken(node);
            if (start < first or start > at) continue;
            var found: ?struct { Ast.TokenIndex, Owner } = null;
            if (tree.fullVarDecl(node)) |v| {
                const token = v.ast.mut_token + 1;
                if (token < at and std.mem.eql(u8, c.slice(token), name)) {
                    found = .{ token, if (v.ast.type_node.unwrap()) |t| c.typeOwner(t, at) else if (v.ast.init_node.unwrap()) |init| c.valueOwner(init, f, at, depth + 1) else .unknown };
                }
            } else if (tree.fullFor(node)) |loop| {
                if (c.holds(loop.ast.then_expr, at)) {
                    var t = loop.payload_token;
                    for (loop.ast.inputs) |input| {
                        if (tree.tokenTag(t) == .asterisk) t += 1;
                        if (std.mem.eql(u8, c.slice(t), name)) {
                            found = .{ t, if (tree.nodeTag(input) == .for_range) .other else c.valueOwner(input, f, at, depth + 1) };
                            break;
                        }
                        t += 2;
                    }
                }
            } else if (tree.fullIf(node)) |cond| {
                if (cond.payload_token) |p| found = c.captured(p, name, cond.ast.cond_expr, cond.ast.then_expr, f, at, depth);
            } else if (tree.fullWhile(node)) |loop| {
                if (loop.payload_token) |p| found = c.captured(p, name, loop.ast.cond_expr, loop.ast.then_expr, f, at, depth);
            } else if (tree.fullSwitchCase(node)) |case| {
                if (case.payload_token) |p| {
                    const t = if (tree.tokenTag(p) == .asterisk) p + 1 else p;
                    if (std.mem.eql(u8, c.slice(t), name) and c.holds(case.ast.target_expr, at)) found = .{ t, .unknown };
                }
            }
            const hit = found orelse continue;
            if (bound == null or hit[0] > bound.?) {
                bound = hit[0];
                owner = hit[1];
            }
        }
        if (bound != null) return owner;
        // A container of the file, a constant of it with a type, or an import.
        for (c.containers.items) |k| {
            if (std.mem.eql(u8, k.name, name)) return if (c.enclosingContainer(at) == k.node) .own else .other;
        }
        for (tree.rootDecls()) |decl| {
            const v = tree.fullVarDecl(decl) orelse continue;
            if (!std.mem.eql(u8, c.slice(v.ast.mut_token + 1), name)) continue;
            if (v.ast.type_node.unwrap()) |t| return c.typeOwner(t, at);
            const init = c.unwrap(v.ast.init_node.unwrap() orelse return .unknown);
            if (c.isImport(init)) return .other;
            return .unknown;
        }
        return .unknown;
    }

    /// The capture `name` of an `if` or a `while` at `payload`, when its body holds `at`: what
    /// the condition holds.
    fn captured(c: *const Checker, payload: Ast.TokenIndex, name: []const u8, cond: Ast.Node.Index, then: Ast.Node.Index, f: Ast.Node.Index, at: Ast.TokenIndex, depth: usize) ?struct { Ast.TokenIndex, Owner } {
        const t = if (c.tree.tokenTag(payload) == .asterisk) payload + 1 else payload;
        if (!std.mem.eql(u8, c.slice(t), name) or !c.holds(then, at)) return null;
        return .{ t, c.valueOwner(cond, f, at, depth + 1) };
    }

    /// Whether the tokens of `node` hold `token`.
    fn holds(c: *const Checker, node: Ast.Node.Index, token: Ast.TokenIndex) bool {
        return token >= c.tree.firstToken(node) and token <= c.tree.lastToken(node);
    }

    /// Whether `node` is `@import(...)`.
    fn isImport(c: *const Checker, node: Ast.Node.Index) bool {
        return switch (c.tree.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, c.slice(c.tree.nodeMainToken(node)), "@import"),
            else => false,
        };
    }

    /// Whether the call `node` calls the function it is written in, at run time: by the
    /// function's name, through `@call`, or as a method of the function's own type, through its
    /// name or a value of it: a parameter, a local, a capture or a field. A method call through a
    /// value whose type the file does not show is taken as one in a function of a container: only
    /// an import, another type, or a value of another type calls another function. A call that gives a `comptime` parameter of
    /// type `type` another type than its own is another function, made by the compiler, and its
    /// depth is the type's: not one.
    fn callsItself(c: *const Checker, node: Ast.Node.Index, fn_expr: Ast.Node.Index, args: []const Ast.Node.Index) bool {
        const tree = c.tree;
        const at = tree.nodeMainToken(node);
        const f = c.enclosingFn(at) orelse return false;
        var buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buf, tree.nodeData(f).node_and_node[0]) orelse return false;
        const name_token = proto.name_token orelse return false;
        const name = c.slice(name_token);
        const callee = c.unwrap(fn_expr);
        // The parameter the first argument is given to: the second for a call through an instance.
        const offset: usize = switch (tree.nodeTag(callee)) {
            .identifier => blk: {
                if (!std.mem.eql(u8, c.slice(tree.nodeMainToken(callee)), name)) return false;
                if (c.rebound(name, tree.firstToken(f), at)) return false;
                break :blk 0;
            },
            .field_access => blk: {
                const lhs, const field = tree.nodeData(callee).node_and_token;
                if (!std.mem.eql(u8, c.slice(field), name)) return false;
                const owner = c.unwrap(lhs);
                if (c.isThis(owner)) break :blk 0;
                if (tree.nodeTag(owner) == .identifier and c.namesOwnType(owner, name_token)) break :blk 0;
                // A function outside a container is a method of no value but one of `@This()`.
                switch (c.valueOwner(owner, f, at, 0)) {
                    .own => {},
                    .other => return false,
                    .unknown => if (c.enclosingContainer(name_token) == null) return false,
                }
                break :blk 1;
            },
            else => return false,
        };
        var params = proto.iterate(tree);
        var index: usize = 0;
        while (params.next()) |param| : (index += 1) {
            const keyword = param.comptime_noalias orelse continue;
            if (tree.tokenTag(keyword) != .keyword_comptime) continue;
            const param_type = param.type_expr orelse continue;
            const param_name = param.name_token orelse continue;
            if (!c.isIdentifier(c.unwrap(param_type), "type") or index < offset or index - offset >= args.len) continue;
            if (!c.isIdentifier(c.unwrap(args[index - offset]), c.slice(param_name))) return false;
        }
        return true;
    }

    /// Collects the names of the file bound to a type that holds a `usize` or `isize`, through
    /// one another: `const Len = usize; const Lens = []const Len;`. Only a type is such a name: a
    /// value made from one, `@sizeOf(usize)`, is not.
    fn collectArchAliases(c: *Checker) !void {
        const tree = c.tree;
        var changed = true;
        while (changed) {
            changed = false;
            for (0..tree.nodes.len) |i| {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
                if (node == .root) continue;
                const var_decl = tree.fullVarDecl(node) orelse continue;
                if (var_decl.ast.type_node != .none) continue;
                const init = c.unwrap(var_decl.ast.init_node.unwrap() orelse continue);
                switch (tree.nodeTag(init)) {
                    .identifier, .optional_type, .error_union, .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range, .array_type, .array_type_sentinel, .call_one, .call_one_comma, .call, .call_comma => {},
                    else => continue,
                }
                const name = c.slice(var_decl.ast.mut_token + 1);
                if (c.arch_aliases.contains(name) or c.archSizedIn(init) == null) continue;
                try c.arch_aliases.put(c.gpa, name, {});
                changed = true;
            }
        }
    }

    /// The first `usize` or `isize` the type `node` holds, by name or through a name of the file
    /// bound to one.
    fn archSizedIn(c: *const Checker, node: Ast.Node.Index) ?Ast.TokenIndex {
        const tree = c.tree;
        var t = tree.firstToken(node);
        const last = tree.lastToken(node);
        while (t <= last) : (t += 1) {
            if (tree.tokenTag(t) != .identifier) continue;
            // A name after a `.` is a member of something else, not a name of the file.
            if (t > 0 and tree.tokenTag(t - 1) == .period) continue;
            const name = c.slice(t);
            if (std.mem.eql(u8, name, "usize") or std.mem.eql(u8, name, "isize") or c.arch_aliases.contains(name)) return t;
        }
        return null;
    }

    /// Whether `node`, a field of a container, holds a `usize` or `isize` in its type.
    fn archSizedField(c: *const Checker, node: Ast.Node.Index) ?Ast.TokenIndex {
        const field = c.tree.fullContainerField(node) orelse return null;
        return c.archSizedIn(field.ast.type_expr.unwrap() orelse return null);
    }

    /// Whether the fields of the container `node` are what the zone sends or stores as they are:
    /// every container of the protocol but its codec's cursors, and the `extern` and `packed` ones
    /// of the recorder.
    fn wireContainer(c: *const Checker, node: Ast.Node.Index) bool {
        var buf: [2]Ast.Node.Index = undefined;
        const decl = c.tree.fullContainerDecl(&buf, node) orelse return false;
        return switch (c.zone) {
            .protocol => !c.isProtocolCursor(node),
            .recorder => decl.layout_token != null,
            else => false,
        };
    }

    /// Whether the container `node` is bound to one of `protocol_cursors`.
    fn isProtocolCursor(c: *const Checker, node: Ast.Node.Index) bool {
        const first = c.tree.firstToken(node);
        for (c.containers.items) |k| {
            if (k.first != first) continue;
            for (protocol_cursors) |cursor| {
                if (std.mem.eql(u8, k.name, cursor)) return true;
            }
        }
        return false;
    }

    /// The fields, and the type of the tag, of a container the zone sends or stores as it is.
    fn checkWireFields(c: *Checker, node: Ast.Node.Index) !void {
        if (!c.wireContainer(node)) return;
        const tree = c.tree;
        var buf: [2]Ast.Node.Index = undefined;
        const decl = tree.fullContainerDecl(&buf, node).?;
        // The tag's type: `enum(usize)`, and `union(enum(usize))`.
        if (decl.ast.arg.unwrap()) |arg| {
            if (c.archSizedIn(arg)) |t| try c.report(.arch_sized_int_in_wire, t);
        }
        for (decl.ast.members) |member| {
            if (c.archSizedField(member)) |t| try c.report(.arch_sized_int_in_wire, t);
        }
    }

    fn checkNode(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const main_token = tree.nodeMainToken(node);
        switch (tree.nodeTag(node)) {
            .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {
                const case = tree.fullSwitchCase(node).?;
                if (case.ast.values.len == 0) try c.report(.else_prong, tree.firstToken(node));
                for (case.ast.values) |value| {
                    if (c.isIdentifier(value, "_")) try c.report(.underscore_prong, tree.nodeMainToken(value));
                    // A prong for a kind of event: what a client shows is changed by hand.
                    if (tree.nodeTag(value) == .enum_literal and c.event_kinds.contains(c.slice(tree.nodeMainToken(value)))) {
                        try c.report(.projection_mutation, tree.nodeMainToken(value));
                    }
                }
            },
            .@"orelse" => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (c.isBareReturn(rhs)) try c.report(.silent_orelse_return, main_token);
                if (c.isZero(rhs) and c.readsOrParses(lhs)) try c.report(.failure_as_zero, main_token);
            },
            .add_sat, .sub_sat, .mul_sat, .shl_sat, .assign_add_sat, .assign_sub_sat, .assign_mul_sat, .assign_shl_sat => {
                if (!c.may_cast) try c.report(.saturating_arithmetic, main_token);
            },
            .equal_equal, .bang_equal => {
                // A `comptime` block asserts what holds of types, over every case at once: it
                // reads no state, and forgets no case added later.
                if (c.inComptime(main_token)) return;
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (c.isTag(lhs) or c.isTag(rhs)) try c.report(.tag_comparison, main_token);
            },
            .@"catch" => try c.checkCatch(node),
            .@"if", .if_simple => {
                try c.checkIfElse(node);
                try c.checkIfMissing(node);
            },
            .unreachable_literal => try c.report(.bare_unreachable, main_token),
            .unwrap_optional => if (!c.may_cast) try c.report(.unchecked_unwrap, main_token),
            // A shift of two numbers written out is a constant the compiler checks.
            .shl => if (!c.may_cast) {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                const constant = tree.nodeTag(c.unwrap(lhs)) == .number_literal and tree.nodeTag(c.unwrap(rhs)) == .number_literal;
                if (!constant) try c.report(.unchecked_shift, main_token);
            },
            .identifier => if (c.isStd(node) and !c.std_lhs.contains(node) and !c.std_decls.contains(node)) try c.report(.std_unlisted, main_token),
            .add_wrap, .sub_wrap, .mul_wrap, .assign_add_wrap, .assign_sub_wrap, .assign_mul_wrap, .negation_wrap => {
                if (!c.may_cast) try c.report(.wrapping_arithmetic, main_token);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => try c.checkBuiltin(node),
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                const raw_name = c.slice(field);
                const name = if (raw_name.len >= 3 and std.mem.startsWith(u8, raw_name, "@\"") and raw_name[raw_name.len - 1] == '"')
                    raw_name[2 .. raw_name.len - 1]
                else
                    raw_name;
                try c.checkField(lhs, name, field, field);
            },
            // Machine code written in place calls the system with no function named.
            .asm_simple, .@"asm" => {
                try c.report(.direct_os_call, main_token);
                try c.report(.io_import, main_token);
            },
            // An extern or packed union reads the bits of one field as another: a `@bitCast`
            // with no builtin.
            .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing, .container_decl_arg, .container_decl_arg_trailing => {
                try c.checkWireFields(node);
                if (c.may_cast or tree.tokenTag(main_token) != .keyword_union) return;
                var buf: [2]Ast.Node.Index = undefined;
                const decl = tree.fullContainerDecl(&buf, node).?;
                if (decl.layout_token) |layout| try c.report(.unchecked_cast, layout);
            },
            .tagged_union, .tagged_union_trailing, .tagged_union_two, .tagged_union_two_trailing, .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => try c.checkWireFields(node),
            .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
                var buf: [1]Ast.Node.Index = undefined;
                const proto = tree.fullFnProto(&buf, node).?;
                if (proto.extern_export_inline_token) |t| {
                    if (tree.tokenTag(t) == .keyword_extern) try c.report(.direct_os_call, t);
                }
                if (proto.ast.return_type.unwrap()) |return_type| {
                    const first = tree.firstToken(return_type);
                    if (first > 0 and tree.tokenTag(first - 1) == .bang) try c.report(.inferred_error_set, first - 1);
                    // `anyerror!T` names no failure either.
                    if (tree.nodeTag(return_type) == .error_union and c.isIdentifier(c.unwrap(tree.nodeData(return_type).node_and_node[0]), "anyerror")) {
                        try c.report(.inferred_error_set, first);
                    }
                }
            },
            .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => {
                var buf: [2]Ast.Node.Index = undefined;
                const init = tree.fullStructInit(&buf, node).?;
                if (init.ast.type_expr.unwrap()) |type_expr| {
                    if (!c.may_build_input and c.namesInput(type_expr)) try c.report(.input_built_outside, main_token);
                }
            },
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => try c.checkVarDecl(node),
            .assign, .assign_mul, .assign_div, .assign_mod, .assign_add, .assign_sub, .assign_shl, .assign_shr, .assign_bit_and, .assign_bit_xor, .assign_bit_or => {
                if (tree.nodeTag(node) == .assign_shl and !c.may_cast) try c.report(.unchecked_shift, main_token);
                if (c.may_build_input) return;
                const target = tree.nodeData(node).node_and_node[0];
                if (c.rootName(target)) |root| {
                    if (c.inputs.contains(root)) try c.report(.input_mutable, main_token);
                }
            },
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
                if (c.may_build_input) return;
                const ptr = tree.fullPtrType(node).?;
                if (ptr.const_token == null and c.namesInput(ptr.ast.child_type)) try c.report(.input_mutable, main_token);
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var buf: [1]Ast.Node.Index = undefined;
                const call = tree.fullCall(&buf, node).?;
                if (c.callsItself(node, call.ast.fn_expr, call.ast.params)) try c.report(.direct_recursion, main_token);
                const callee = c.lastName(call.ast.fn_expr) orelse return;
                // Two conditions in one assertion: a stop on it does not say which broke.
                if (std.mem.eql(u8, callee, "assert") and call.ast.params.len == 1 and tree.nodeTag(c.unwrap(call.ast.params[0])) == .bool_and) {
                    try c.report(.compound_assert, main_token);
                }
                // A function that takes no machine, called bare from beside it.
                if (tree.nodeTag(call.ast.fn_expr) == .identifier) for (real_machine_calls) |rc| {
                    if (std.mem.eql(u8, callee, rc[1])) try c.report(.direct_os_call, main_token);
                };
                // What a client shows is changed by `core.projection.Follower`, never by hand.
                for ([_][]const u8{ "apply", "fill", "copyFrom" }) |changes| {
                    if (std.mem.eql(u8, callee, changes) and tree.nodeTag(call.ast.fn_expr) == .field_access) try c.report(.projection_mutation, main_token);
                }
                // A tag's name compared with one name written out, `eql(u8, @tagName(s),
                // "running")` or `startsWith(u8, @tagName(s), "run")`: `s == .running` spelled
                // as text, which forgets the cases added later as `==` does. A name compared with
                // another text, to find the case it names, is a lookup, and stays.
                const compares_text = for (text_comparisons) |t| {
                    if (std.mem.eql(u8, callee, t)) break true;
                } else false;
                if (compares_text and !c.inComptime(main_token)) {
                    var tag_name = false;
                    var literal = false;
                    for (call.ast.params) |param| {
                        if (c.isTagName(param)) tag_name = true;
                        if (tree.nodeTag(c.unwrap(param)) == .string_literal) literal = true;
                    }
                    if (tag_name and literal) try c.report(.tag_comparison, main_token);
                }
                // Bytes read as a value of another type: a `@ptrCast` or a `@bitCast` with no
                // builtin.
                if (!c.may_cast) for ([_][]const u8{ "bytesAsValue", "bytesAsSlice", "bytesToValue" }) |reads| {
                    if (std.mem.eql(u8, callee, reads)) try c.report(.unchecked_cast, main_token);
                };
                if (c.may_build_input) return;
                // A value of a type made of zeros or of bytes, never validated.
                const makes_value = for ([_][]const u8{ "zeroes", "zeroInit", "bytesToValue", "bytesAsValue" }) |m| {
                    if (std.mem.eql(u8, callee, m)) break true;
                } else false;
                if (!makes_value) return;
                for (call.ast.params) |param| {
                    if (c.namesInput(param)) try c.report(.input_built_outside, main_token);
                }
            },
            else => {},
        }
    }

    /// The field `name` of `lhs`: a field access, or `@field` with the name written out, which is
    /// the same access. `at` is where it is reported, `end` the last token of the access, which
    /// a further field such as `std.fs.path` follows.
    fn checkField(c: *Checker, lhs: Ast.Node.Index, name: []const u8, at: Ast.TokenIndex, end: Ast.TokenIndex) !void {
        if (c.isStd(lhs)) {
            if (!c.stdPartAllowed(name, at, end)) try c.report(.std_unlisted, at);
            if (std.mem.eql(u8, name, "log")) try c.report(.print_or_log, at);
            // `std.options.logFn` is what `std.log` calls, and `std.Options.debug_io` writes to
            // standard error.
            if (std.mem.eql(u8, name, "options") or std.mem.eql(u8, name, "Options")) try c.report(.print_or_log, at);
            for (io_parts) |part| {
                if (std.mem.eql(u8, name, part)) try c.report(.io_import, at);
            }
            for (os_parts) |part| {
                if (std.mem.eql(u8, name, part)) try c.report(.direct_os_call, at);
            }
            if (std.mem.eql(u8, name, "fs") and !c.nextFieldIsOneOf(end, &.{"path"})) try c.report(.direct_os_call, at);
            if (std.mem.eql(u8, name, "Io") and !c.nextFieldIsOneOf(end, &io_in_memory)) try c.report(.direct_os_call, at);
        }
        if (c.namesSys(lhs)) {
            const allowed = for (sys_allowed) |a| {
                if (std.mem.eql(u8, name, a)) break true;
            } else if (std.mem.eql(u8, name, "real"))
                c.isDefaultMachine(end) or c.inRealMachineTwin(end)
            else
                std.mem.eql(u8, name, "Wake") and std.mem.eql(u8, c.path, server_file);
            if (!allowed) try c.report(.direct_os_call, at);
        }
        if (std.mem.eql(u8, name, "wait") or std.mem.eql(u8, name, "waitUntil")) {
            if (c.lastName(c.unwrap(lhs))) |owner| if (std.mem.eql(u8, owner, "proc")) try c.report(.session_wait_silent, at);
        }
        for (real_machine_calls) |call| {
            if (!std.mem.eql(u8, name, call[1])) continue;
            const owner = c.lastName(c.unwrap(lhs)) orelse continue;
            if (std.mem.eql(u8, owner, call[0])) try c.report(.direct_os_call, at);
        }
        // `std.debug.print`, or `print` on any name given to `std.debug`; and every stop of
        // `std.debug` the same way: `panic`, `panicExtra`, `defaultPanic`, `FullPanic` and their
        // kin.
        if (c.namesPart(lhs, .debug)) {
            // `print`, and what else of `std.debug` writes to standard error: its lock, which
            // hands out a writer, and the dumps of a stack or of bytes.
            if (std.mem.eql(u8, name, "print") or std.mem.startsWith(u8, name, "lockStd") or std.mem.startsWith(u8, name, "dump")) try c.report(.print_or_log, at);
            if (std.ascii.findIgnoreCase(name, "panic") != null) try c.report(.panic, at);
        }
        // Anything of `std.log` under a name given to it.
        if (c.namesPart(lhs, .log) and !c.isStd(lhs)) try c.report(.print_or_log, at);
        // Standard error as a file or a locked writer: `std.Io.File.stderr()`, `std.fs.File.stderr()`,
        // `io.lockStderr(...)` and its kin.
        const file = if (c.lastName(c.unwrap(lhs))) |owner| std.mem.eql(u8, owner, "File") else false;
        const stderr_file = std.mem.eql(u8, name, "stderr") and (file or c.namesPart(lhs, .io_file));
        if (stderr_file or std.ascii.findIgnoreCase(name, "lockStderr") != null) try c.report(.print_or_log, at);
        // `std.math.shl`, and `std.math.shr`, which shifts left when its count is below 0: shifts
        // that drop the bits shifted out.
        if ((std.mem.eql(u8, name, "shl") or std.mem.eql(u8, name, "shr")) and !c.may_cast and c.namesPart(lhs, .math)) {
            try c.report(.unchecked_shift, at);
        }
        // `std.math.lossyCast`: a cast that saturates.
        if (std.mem.eql(u8, name, "lossyCast") and !c.may_cast and c.namesPart(lhs, .math)) {
            try c.report(.saturating_arithmetic, at);
        }
        // `std.meta.eql`, or `eql` on any name given to `std.meta`, called or named: a tag
        // compared as a value.
        if (std.mem.eql(u8, name, "eql") and c.namesPart(lhs, .meta)) try c.report(.meta_eql, at);
        // `@This().std`, or a file's `std` reached through the file: `std` under a name the
        // check does not hold to its list.
        const names_std = std.mem.eql(u8, name, "std") or for (c.aliases.items) |a| {
            if (a.kind == .std and std.mem.eql(u8, a.name, name)) break true;
        } else false;
        if (names_std and try c.namesSelf(lhs)) try c.report(.std_unlisted, at);
    }

    /// The functions of `std.mem` that compare a text with another, whole or in part.
    /// Zig 0.17 names the searches `find`, and keeps `indexOf` and its kin as other names of them.
    const text_comparisons = [_][]const u8{
        "eql",                "eqlIgnoreCase",     "startsWith",              "endsWith",             "startsWithIgnoreCase",
        "endsWithIgnoreCase", "indexOf",           "lastIndexOf",             "indexOfIgnoreCase",    "containsAtLeast",
        "order",              "orderIgnoreCase",   "find",                    "findLast",             "findPos",
        "findPosLinear",      "findLastLinear",    "indexOfPos",              "indexOfPosLinear",     "lastIndexOfLinear",
        "findIgnoreCase",     "findIgnoreCasePos", "findIgnoreCasePosLinear", "indexOfIgnoreCasePos", "findDiff",
        "indexOfDiff",        "count",             "lessThan",                "lessThanIgnoreCase",
    };

    /// Whether `node` is `@tagName` or `@errorName`: a tag's name as text, whole or a slice of it.
    fn isTagName(c: *const Checker, node: Ast.Node.Index) bool {
        const n = c.unwrap(node);
        switch (c.tree.nodeTag(n)) {
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
            .slice, .slice_open, .slice_sentinel => return c.isTagName(c.tree.fullSlice(n).?.ast.sliced),
            else => return false,
        }
        const name = c.slice(c.tree.nodeMainToken(n));
        return std.mem.eql(u8, name, "@tagName") or std.mem.eql(u8, name, "@errorName");
    }

    /// A `catch` names its failure and is a `switch` on that name.
    fn checkCatch(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const main_token = tree.nodeMainToken(node);
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        if (tree.nodeTag(rhs) == .unreachable_literal) return c.report(.catch_unreachable, main_token);
        if (c.isEmptyBlock(rhs)) try c.report(.catch_empty, main_token);
        if (tree.tokenTag(main_token + 1) == .pipe and c.onlyDiscards(rhs, c.slice(main_token + 2))) try c.report(.catch_empty, main_token);
        if (c.isZero(rhs) and c.readsOrParses(lhs)) try c.report(.failure_as_zero, main_token);
        if (tree.tokenTag(main_token + 1) != .pipe) return c.report(.catch_wildcard, main_token);
        const capture = c.slice(main_token + 2);
        const sw = tree.fullSwitch(rhs) orelse return c.report(.catch_wildcard, main_token);
        if (!c.isIdentifier(sw.ast.condition, capture)) return c.report(.catch_wildcard, main_token);
        // A failure named in a `switch` and taken for 0 is still a failure taken for 0.
        if (c.readsOrParses(lhs)) for (sw.ast.cases) |case_node| {
            const case = tree.fullSwitchCase(case_node).?;
            if (c.isZero(case.ast.target_expr)) try c.report(.failure_as_zero, main_token);
        };
    }

    /// An `if` on a failure takes it in its `else` as a `catch` does: `else |err|` names it and
    /// is a `switch` on it, and is never an empty block.
    fn checkIfElse(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const full = tree.fullIf(node).?;
        const error_token = full.error_token orelse return;
        const else_expr = full.ast.else_expr.unwrap() orelse return;
        if (c.isEmptyBlock(else_expr) or c.onlyDiscards(else_expr, c.slice(error_token))) try c.report(.catch_empty, error_token);
        const sw = tree.fullSwitch(c.unwrap(else_expr)) orelse return c.report(.catch_wildcard, error_token);
        if (!c.isIdentifier(sw.ast.condition, c.slice(error_token))) return c.report(.catch_wildcard, error_token);
    }

    /// Whether `node` is the last statement of a function's body: what follows it is the
    /// function's end.
    fn endsFunction(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        for (0..tree.nodes.len) |i| {
            const decl: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (decl == .root or tree.nodeTag(decl) != .fn_decl) continue;
            const body = tree.nodeData(decl).node_and_node[1];
            var buf: [2]Ast.Node.Index = undefined;
            const statements = tree.blockStatements(&buf, body) orelse continue;
            if (statements.len > 0 and statements[statements.len - 1] == node) return true;
        }
        return false;
    }

    /// `orelse return;` written as an `if`: `if (x == null) return;`, which leaves the function
    /// when a row looked for is missing as if it were not needed; and `if (find(...)) |row|`
    /// with no `else` as the last statement of a function, which leaves it the same way. A
    /// missing row that is right says so, in an `else` of its own.
    fn checkIfMissing(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const full = tree.fullIf(node).?;
        if (full.error_token != null or full.ast.else_expr != .none) return;
        const cond = c.unwrap(full.ast.cond_expr);
        if (full.payload_token == null) {
            if (tree.nodeTag(cond) != .equal_equal) return;
            const lhs, const rhs = tree.nodeData(cond).node_and_node;
            if (!c.isIdentifier(c.unwrap(lhs), "null") and !c.isIdentifier(c.unwrap(rhs), "null")) return;
            if (c.isBareReturn(full.ast.then_expr)) try c.report(.silent_orelse_return, full.ast.if_token);
            return;
        }
        var buf: [1]Ast.Node.Index = undefined;
        if (tree.fullCall(&buf, cond) != null and c.endsFunction(node)) try c.report(.silent_orelse_return, full.ast.if_token);
    }

    /// Whether `node` is `return;`, alone or as the one statement of a block. `return {};` is the
    /// same return.
    fn isBareReturn(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        const n = c.unwrap(node);
        if (tree.nodeTag(n) == .@"return") return c.returnsNothing(n);
        var buf: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buf, n) orelse return false;
        return statements.len == 1 and tree.nodeTag(statements[0]) == .@"return" and c.returnsNothing(statements[0]);
    }

    /// Whether the `return` at `node` gives no value: none, or an empty block.
    fn returnsNothing(c: *const Checker, node: Ast.Node.Index) bool {
        const operand = c.tree.nodeData(node).opt_node.unwrap() orelse return true;
        return c.isEmptyBlock(c.unwrap(operand));
    }

    fn checkVarDecl(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const main_token = tree.nodeMainToken(node);
        const decl = tree.fullVarDecl(node).?;
        const type_node = decl.ast.type_node.unwrap();
        const init_node = decl.ast.init_node.unwrap();
        // A constant bound to `std` or a part of it is never `pub`: another file would reach `std`
        // through it, where this file's list does not hold.
        if (decl.visib_token != null) if (init_node) |i| if (c.rootedInStd(i)) try c.report(.std_unlisted, main_token);
        // `sys` is named `sys`: under another name, its calls to the system pass unseen.
        if (init_node) |i| if (c.namesSys(i) and !std.mem.eql(u8, c.slice(decl.ast.mut_token + 1), "sys")) {
            try c.report(.direct_os_call, main_token);
        };
        if (c.may_build_input) return;
        if (type_node) |t| {
            if (c.namesInput(t)) {
                if (init_node) |i| {
                    if (c.isIdentifier(i, "undefined")) return c.report(.input_built_outside, main_token);
                    // Bytes taken for an input: a cast builds one that was never validated.
                    switch (tree.nodeTag(c.unwrap(i))) {
                        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                            const builtin = c.slice(tree.nodeMainToken(c.unwrap(i)));
                            if (std.mem.eql(u8, builtin, "@bitCast") or std.mem.eql(u8, builtin, "@ptrCast")) return c.report(.input_built_outside, main_token);
                        },
                        else => {},
                    }
                }
            }
        }
        if (tree.tokenTag(main_token) != .keyword_var) return;
        // An `Input` is held in a constant, so nothing changes it after validation.
        if (type_node) |t| {
            if (c.namesInput(t)) return c.report(.input_mutable, main_token);
        }
        if (init_node) |i| {
            if (c.makesInput(i) or c.namesBoundInput(i)) return c.report(.input_mutable, main_token);
        }
    }

    /// Whether `node` is a call of `validate` or `fromLog`, through `try` or not.
    fn makesInput(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        var n = c.unwrap(node);
        if (tree.nodeTag(n) == .@"try") n = c.unwrap(tree.nodeData(n).node);
        var buf: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buf, n) orelse return false;
        const callee = c.lastName(call.ast.fn_expr) orelse return false;
        return std.mem.eql(u8, callee, "validate") or std.mem.eql(u8, callee, "fromLog");
    }

    fn checkBuiltin(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const main_token = tree.nodeMainToken(node);
        const name = c.slice(main_token);
        // Every cast that nothing checks, or that turns a constant writable.
        const casts = [_][]const u8{
            "@truncate",  "@ptrCast",    "@bitCast",   "@intCast",   "@constCast",    "@volatileCast",
            "@alignCast", "@ptrFromInt", "@errorCast", "@floatCast", "@intFromFloat",
            // A pointer to the struct a field pointer is said to be in: nothing checks it is.
            "@fieldParentPtr",
        };
        // The wrapped result of an arithmetic with its overflow beside it.
        const wrapping = [_][]const u8{ "@addWithOverflow", "@subWithOverflow", "@mulWithOverflow", "@shlWithOverflow" };
        if (std.mem.eql(u8, name, "@setRuntimeSafety")) return c.report(.set_runtime_safety, main_token);
        // `@call(modifier, f, .{ ... })` calls `f` as `f(...)` does.
        if (std.mem.eql(u8, name, "@call")) {
            var buf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buf, node).?;
            if (params.len == 3) {
                var init_buf: [2]Ast.Node.Index = undefined;
                const args: []const Ast.Node.Index = if (tree.fullArrayInit(&init_buf, c.unwrap(params[2]))) |init| init.ast.elements else &.{};
                if (c.callsItself(node, params[1], args)) try c.report(.direct_recursion, main_token);
            }
        }
        if (std.mem.eql(u8, name, "@panic") or std.mem.eql(u8, name, "@trap") or std.mem.eql(u8, name, "@breakpoint")) return c.report(.panic, main_token);
        for (casts) |cast| {
            if (std.mem.eql(u8, name, cast) and !c.may_cast) return c.report(.unchecked_cast, main_token);
        }
        for (wrapping) |w| {
            if (std.mem.eql(u8, name, w) and !c.may_cast) return c.report(.wrapping_arithmetic, main_token);
        }
        // `@reduce` adds and multiplies integers wrapping.
        if (std.mem.eql(u8, name, "@reduce") and !c.may_cast) {
            var buf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buf, node).?;
            if (params.len == 2 and tree.nodeTag(params[0]) == .enum_literal) {
                const op = c.slice(tree.nodeMainToken(params[0]));
                if (std.mem.eql(u8, op, "Add") or std.mem.eql(u8, op, "Mul")) return c.report(.wrapping_arithmetic, main_token);
            }
        }
        if (std.mem.eql(u8, name, "@cImport") or std.mem.eql(u8, name, "@extern")) try c.report(.direct_os_call, main_token);
        // `@field(@This(), ...)` reaches the file's own declarations, `std` among them, by a name.
        if (std.mem.eql(u8, name, "@field")) {
            var fbuf: [2]Ast.Node.Index = undefined;
            const fparams = tree.builtinCallParams(&fbuf, node).?;
            if (fparams.len == 2 and c.namesThis(fparams[0])) try c.report(.std_unlisted, main_token);
        }
        // `@field(std, "posix")` is `std.posix`: held to what the field access is held to.
        if (c.fieldBuiltin(node)) |access| try c.checkField(access[0], access[1], main_token, c.tree.lastToken(node)) else if (std.mem.eql(u8, name, "@field")) {
            // A name the check cannot read, such as `"deb" ++ "ug"`, on `std`, `sys` or
            // `std.debug` may reach any of their parts: it is held to what each of them is.
            var buf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buf, node).?;
            if (params.len == 2) {
                const lhs = params[0];
                const debug = c.namesPart(lhs, .debug);
                if (c.isStd(lhs) or c.namesSys(lhs) or debug) {
                    for ([_]Rule{ .print_or_log, .io_import, .direct_os_call }) |rule| try c.report(rule, main_token);
                }
                if (c.isStd(lhs) or debug) try c.report(.std_unlisted, main_token);
                if (c.isStd(lhs) or debug) try c.report(.panic, main_token);
                if (c.namesPart(lhs, .log)) try c.report(.print_or_log, main_token);
                // `std.math` may shift or saturate, and `std.meta` compare tags, by a name the
                // check cannot read.
                if (c.isStd(lhs) or c.namesPart(lhs, .math)) if (!c.may_cast) {
                    try c.report(.unchecked_shift, main_token);
                    try c.report(.saturating_arithmetic, main_token);
                };
                if (c.isStd(lhs) or c.namesPart(lhs, .meta)) try c.report(.meta_eql, main_token);
                // The file's own declarations, `std` among them, by a name the check cannot read.
                if (try c.namesSelf(lhs)) try c.report(.std_unlisted, main_token);
            }
        }
        if (std.mem.eql(u8, name, "@embedFile") or std.mem.eql(u8, name, "@cImport")) {
            return c.report(.foreign_import, main_token);
        }
        if (!std.mem.eql(u8, name, "@import")) return;
        var buf: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, node).?;
        if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return c.report(.foreign_import, main_token);
        // The path as the compiler reads it, escapes undone.
        const target = std.zig.string_literal.parseAlloc(c.gpa, c.slice(tree.nodeMainToken(params[0]))) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => return c.report(.foreign_import, main_token),
        };
        defer c.gpa.free(target);
        if (std.mem.eql(u8, target, "std")) {
            if (!c.std_decls.contains(node)) try c.report(.std_unlisted, main_token);
            return;
        }
        // The path under `src/`: a file of the core is named by its path under the core.
        const from = if (c.zone == .core) try std.fmt.allocPrint(c.gpa, "core/{s}", .{c.path}) else try c.gpa.dupe(u8, c.path);
        defer c.gpa.free(from);
        const leaves = try leavesCoreAndProtocol(c.gpa, from, target);
        if (leaves) try c.report(.record_line_import, main_token);
        // The protocol imports `std`, its own files and the core's; the core, its own files and
        // the protocol.
        const allowed = switch (c.zone) {
            .protocol => !leaves,
            else => try allowedImport(c.gpa, c.path, target),
        };
        if (!allowed) try c.report(.foreign_import, main_token);
    }

    /// `.seal = ...` and `x.seal = ...` build or change an `Input`.
    fn checkSeal(c: *Checker) !void {
        const tree = c.tree;
        if (c.may_build_input) return;
        var token: Ast.TokenIndex = 1;
        while (token + 1 < tree.tokens.len) : (token += 1) {
            if (tree.tokenTag(token) != .identifier) continue;
            if (!std.mem.eql(u8, c.slice(token), "seal")) continue;
            if (tree.tokenTag(token - 1) == .period and tree.tokenTag(token + 1) == .equal and !c.inTest(token)) {
                try c.report(.input_built_outside, token);
            }
        }
    }

    /// `TODO` and `FIXME` anywhere but inside a string literal.
    fn checkMarkers(c: *Checker, source: []const u8) !void {
        const tree = c.tree;
        for ([_][]const u8{ "TODO", "FIXME" }) |marker| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, source, from, marker)) |pos| : (from = pos + marker.len) {
                if (inString(tree, pos)) continue;
                const line = std.mem.count(u8, source[0..pos], "\n") + 1;
                const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..pos], '\n')) |nl| nl + 1 else 0;
                try c.findings.append(c.gpa, .{ .rule = .todo_marker, .line = line, .column = pos - line_start + 1 });
            }
        }
    }
};

/// `target`, imported from the file at `from`, as a path from the same root, with `.` and `..`
/// undone. Null when it climbs above the root or starts at `/`.
fn resolveImport(gpa: std.mem.Allocator, from: []const u8, target: []const u8) error{OutOfMemory}!?[]u8 {
    if (std.mem.startsWith(u8, target, "/")) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    if (std.mem.lastIndexOfScalar(u8, from, '/')) |end| {
        var it = std.mem.splitScalar(u8, from[0..end], '/');
        while (it.next()) |part| try parts.append(gpa, part);
    }
    var it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.pop() == null) return null;
        } else try parts.append(gpa, part);
    }
    return try std.mem.join(gpa, "/", parts.items);
}

/// Whether `target`, imported from the file at `from` under `src/`, leaves the core and the
/// protocol, for what writes record lines (`lines-bypass-the-core`): a module but those of
/// `inner_modules`, or a path that resolves outside `inner_dirs`.
fn leavesCoreAndProtocol(gpa: std.mem.Allocator, from: []const u8, target: []const u8) error{OutOfMemory}!bool {
    if (!std.mem.endsWith(u8, target, ".zig")) {
        for (inner_modules) |m| {
            if (std.mem.eql(u8, target, m)) return false;
        }
        return true;
    }
    const resolved = try resolveImport(gpa, from, target) orelse return true;
    defer gpa.free(resolved);
    for (inner_dirs) |dir| {
        if (std.mem.startsWith(u8, resolved, dir) and resolved.len > dir.len and resolved[dir.len] == '/') return false;
    }
    return true;
}

/// Whether a file at `path` under `src/core/` may import `target`: a `.zig` file that stays
/// under `src/core/`, or the protocol.
fn allowedImport(gpa: std.mem.Allocator, path: []const u8, target: []const u8) !bool {
    if (!std.mem.endsWith(u8, target, ".zig")) return false;
    if (std.mem.startsWith(u8, target, "/")) return false;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    // The parts of the importing file's folder, under `src/core/`.
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |end| {
        var it = std.mem.splitScalar(u8, path[0..end], '/');
        while (it.next()) |part| try parts.append(gpa, part);
    }
    var up: usize = 0;
    var it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) {
                _ = parts.pop();
            } else {
                up += 1;
            }
        } else if (up > 0 and parts.items.len == 0 and up == 1 and std.mem.eql(u8, part, "protocol")) {
            try parts.append(gpa, "\x00protocol");
        } else {
            try parts.append(gpa, part);
        }
    }
    if (up == 0) return true;
    // Out of `src/core/`: only to the protocol itself.
    return up == 1 and parts.items.len == 2 and std.mem.eql(u8, parts.items[0], "\x00protocol") and
        std.mem.eql(u8, parts.items[1], "api.zig");
}

fn inString(tree: *const Ast, pos: usize) bool {
    for (tree.tokens.items(.tag), tree.tokens.items(.start), 0..) |tag, start, i| {
        switch (tag) {
            .string_literal, .multiline_string_literal_line, .char_literal => {
                const len = tree.tokenSlice(@intCast(i)).len;
                if (pos >= start and pos < start + len) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Checks one file of the core. `path` is its path under `src/core/`, which decides the files
/// allowed to cast and to build an `Input`, and where its imports lead.
pub const Names = std.StringHashMapUnmanaged(void);

/// Adds to `names` the enum, tagged union and error set types `source` declares.
pub fn collectEnums(gpa: std.mem.Allocator, source: [:0]const u8, names: *Names) !void {
    var tree = try Ast.parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {},
            else => continue,
        }
        const decl = tree.fullVarDecl(node).?;
        const init = decl.ast.init_node.unwrap() orelse continue;
        const is_enum = switch (tree.nodeTag(init)) {
            .error_set_decl, .merge_error_sets => true,
            .tagged_union, .tagged_union_trailing, .tagged_union_two, .tagged_union_two_trailing => true,
            .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => true,
            .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing, .container_decl_arg, .container_decl_arg_trailing => tree.tokenTag(tree.nodeMainToken(init)) == .keyword_enum,
            else => false,
        };
        if (!is_enum) continue;
        // The names are kept past the tree: copy them.
        const name = try identName(gpa, tree.tokenSlice(decl.ast.mut_token + 1));
        const entry = try names.getOrPut(gpa, name);
        if (entry.found_existing) gpa.free(name);
    }
}

pub fn freeNames(gpa: std.mem.Allocator, names: *Names) void {
    var it = names.keyIterator();
    while (it.next()) |key| gpa.free(key.*);
    names.deinit(gpa);
}

/// Adds to `names` the kinds of the tagged union `union_name` that `source` declares.
pub fn collectUnionFields(gpa: std.mem.Allocator, source: [:0]const u8, union_name: []const u8, names: *Names) !void {
    var tree = try Ast.parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);
    for (tree.rootDecls()) |decl| {
        const var_decl = tree.fullVarDecl(decl) orelse continue;
        const decl_name = try identName(gpa, tree.tokenSlice(var_decl.ast.mut_token + 1));
        defer gpa.free(decl_name);
        if (!std.mem.eql(u8, decl_name, union_name)) continue;
        const init = var_decl.ast.init_node.unwrap() orelse continue;
        var buf: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buf, init) orelse continue;
        for (container.ast.members) |member| {
            const field = tree.fullContainerField(member) orelse continue;
            const name = try identName(gpa, tree.tokenSlice(field.ast.main_token));
            const entry = try names.getOrPut(gpa, name);
            if (entry.found_existing) gpa.free(name);
        }
    }
}

/// Checks one file as a file of the core, knowing only the enum types it declares itself.
pub fn checkSource(
    gpa: std.mem.Allocator,
    path: []const u8,
    source: [:0]const u8,
    findings: *std.ArrayList(Finding),
) !void {
    return checkSourceIn(gpa, .core, path, source, findings);
}

/// Checks one file of `zone`, knowing only the enum types it declares itself, and no kind of
/// event but those its own `Event` union declares.
pub fn checkSourceIn(
    gpa: std.mem.Allocator,
    zone: Zone,
    path: []const u8,
    source: [:0]const u8,
    findings: *std.ArrayList(Finding),
) !void {
    var enums: Names = .empty;
    defer freeNames(gpa, &enums);
    try collectEnums(gpa, source, &enums);
    var event_kinds: Names = .empty;
    defer freeNames(gpa, &event_kinds);
    try collectUnionFields(gpa, source, "Event", &event_kinds);
    try checkSourceWith(gpa, zone, path, source, &enums, &event_kinds, findings);
}

/// Checks one file of `zone`. `path` is its path under `src/core/` in the core, which decides the
/// files allowed to cast and to build an `Input` and where its imports lead, and under `src/`
/// elsewhere.
pub fn checkSourceWith(
    gpa: std.mem.Allocator,
    zone: Zone,
    path: []const u8,
    source: [:0]const u8,
    enums: *const Names,
    event_kinds: *const Names,
    findings: *std.ArrayList(Finding),
) !void {
    var tree = try Ast.parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        const loc = tree.tokenLocation(0, tree.errors[0].token);
        try findings.append(gpa, .{ .rule = .parse_error, .line = loc.line + 1, .column = loc.column + 1 });
        return;
    }
    const in_core = zone == .core;
    // The enums this file declares are tags here, whatever the zone.
    var own_enums: Names = .empty;
    defer freeNames(gpa, &own_enums);
    try collectEnums(gpa, source, &own_enums);
    var quoted: Quoted = .empty;
    defer freeQuoted(gpa, &quoted);
    try collectQuoted(gpa, &tree, &quoted);
    var c: Checker = .{
        .tree = &tree,
        .gpa = gpa,
        .quoted = &quoted,
        .findings = findings,
        .zone = zone,
        .path = path,
        .may_cast = in_core and std.mem.eql(u8, path, checked_file),
        .may_build_input = in_core and std.mem.eql(u8, path, input_file),
        .enums = enums,
        .own_enums = &own_enums,
        .event_kinds = event_kinds,
    };
    defer c.tests.deinit(gpa);
    defer c.comptimes.deinit(gpa);
    defer c.inputs.deinit(gpa);
    defer c.tag_consts.deinit(gpa);
    defer c.input_types.deinit(gpa);
    defer c.aliases.deinit(gpa);
    defer c.std_lhs.deinit(gpa);
    defer c.std_decls.deinit(gpa);
    defer c.fns.deinit(gpa);
    defer c.containers.deinit(gpa);
    defer c.this_names.deinit(gpa);
    defer c.arch_aliases.deinit(gpa);
    for (tree.rootDecls()) |decl| {
        switch (tree.nodeTag(decl)) {
            .test_decl => try c.tests.append(gpa, .{ tree.firstToken(decl), tree.lastToken(decl) }),
            .@"comptime" => try c.comptimes.append(gpa, .{ tree.firstToken(decl), tree.lastToken(decl) }),
            else => {},
        }
    }
    try c.collectNames();
    try c.collectInputs();
    try c.collectFunctions();
    try c.collectArchAliases();
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (node == .root) continue;
        if (c.inTest(tree.nodeMainToken(node))) continue;
        try c.checkNode(node);
    }
    try c.checkSeal();
    try c.checkMarkers(source);
    try checkCommentedTests(gpa, zone, source, findings);
}

/// The column of `line` when it holds a test, or the line that makes a file's tests run, behind
/// `//`: a check nobody runs.
fn commentedTestColumn(line: []const u8) ?usize {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, "//")) return null;
    const text = std.mem.trimStart(u8, trimmed[2..], "/! \t");
    const commented = std.mem.startsWith(u8, text, "test \"") or std.mem.startsWith(u8, text, "test {") or
        std.mem.startsWith(u8, text, "_ = @import(");
    return if (commented) line.len - trimmed.len + 1 else null;
}

fn checkCommentedTests(gpa: std.mem.Allocator, zone: Zone, source: []const u8, findings: *std.ArrayList(Finding)) !void {
    if (!applies(zone, .commented_out_test)) return;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var line_no: usize = 0;
    while (lines.next()) |line| {
        line_no += 1;
        const column = commentedTestColumn(line) orelse continue;
        try findings.append(gpa, .{ .rule = .commented_out_test, .line = line_no, .column = column });
    }
}

/// A refused form in a file of `src/` that other work owns, with how many it holds.
const QuarantinedFinding = struct { path: []const u8, rule: Rule, count: usize, reason: []const u8 };

/// Refused forms in a file of `src/` that other work owns, with how many each holds. The check
/// passes them while the count is exact and fails once it changes, either way: the list only
/// shrinks, and whoever fixes one removes its row. Empty when no file holds one.
const quarantined_findings = [_]QuarantinedFinding{};

/// The row of `rows` that holds `rule` in the file at `path`, under `src/`.
fn quarantinedFindingIn(rows: []const QuarantinedFinding, path: []const u8, rule: Rule) ?usize {
    for (rows, 0..) |q, i| {
        if (q.rule == rule and std.mem.eql(u8, q.path, path)) return i;
    }
    return null;
}

/// The row of `quarantined_findings` that holds `rule` in the file at `path`, under `src/`.
fn quarantinedFinding(path: []const u8, rule: Rule) ?usize {
    return quarantinedFindingIn(&quarantined_findings, path, rule);
}

/// The rows of `rows` whose file does not hold exactly their count: `seen[i]` is how many of row
/// `i`'s rule its file holds.
fn staleRowsIn(rows: []const QuarantinedFinding, seen: []const usize, src_path: []const u8, say: bool) usize {
    var stale: usize = 0;
    for (rows, seen) |q, n| {
        if (n == q.count) continue;
        stale += 1;
        if (say) std.debug.print("{s}/{s}: holds {d} of {s}, and the quarantine lists {d}: fix the new ones, or set the row to what is left and remove it at 0\n", .{ src_path, q.path, n, @tagName(q.rule), q.count });
    }
    return stale;
}

/// The rows of `quarantined_findings` whose file does not hold exactly their count.
fn staleFindingRows(seen: *const [quarantined_findings.len]usize, src_path: []const u8, say: bool) usize {
    return staleRowsIn(&quarantined_findings, seen, src_path, say);
}

pub const Report = struct {
    /// Refused forms found in the files of `src/`.
    src_findings: usize = 0,
    /// Rows of `quarantined_findings` whose file no longer holds exactly their count.
    quarantine_stale: usize = 0,
    src_files: usize = 0,
    /// Files of `src/` by zone.
    zone_files: std.EnumArray(Zone, usize) = .initFill(0),
    /// Planted files the check did not refuse for their rule, in some zone their rule holds in.
    planted_missed: usize = 0,
    planted_count: usize = 0,
    /// The rules some planted file is planted for.
    planted_rules: std.EnumSet(Rule) = .empty,
    /// The rules of what ships some planted tree is planted for.
    planted_tree_rules: std.EnumSet(TreeRule) = .empty,
    /// What the check of every test found.
    tests: TreeReport = .{},
    /// What the check of what ships found.
    ships: ShipsReport = .{},
};

/// The rule a planted file is planted for: its name up to the first `-` or `.`.
pub fn plantedRule(file_name: []const u8) ?Rule {
    const end = std.mem.indexOfAny(u8, file_name, "-.") orelse return null;
    return std.meta.stringToEnum(Rule, file_name[0..end]);
}

/// Reads a whole file under `dir`, with a zero byte after it.
fn readZ(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) ![:0]u8 {
    return dir.readFileAllocOptions(io, path, gpa, .limited(1 << 22), .of(u8), 0);
}

/// Checks every `.zig` file under `src_path`, each in its zone; that every file of
/// `planted_path` is refused for the rule its name gives, in every zone that rule holds in; and
/// that every test under `engine_path` runs.
pub fn run(gpa: std.mem.Allocator, io: std.Io, src_path: []const u8, engine_path: []const u8, planted_path: []const u8) !Report {
    var report: Report = .{};
    var findings: std.ArrayList(Finding) = .empty;
    defer findings.deinit(gpa);

    const cwd = std.Io.Dir.cwd();
    var src_dir = try cwd.openDir(io, src_path, .{ .iterate = true });
    defer src_dir.close(io);

    // The enum types of the core and of the protocol, so a comparison with one of their tags
    // is known as one wherever it is written; and the kinds of event.
    var enums: Names = .empty;
    defer freeNames(gpa, &enums);
    var event_kinds: Names = .empty;
    defer freeNames(gpa, &event_kinds);
    {
        const protocol = try readZ(gpa, io, src_dir, "protocol/api.zig");
        defer gpa.free(protocol);
        try collectEnums(gpa, protocol, &enums);
        try collectUnionFields(gpa, protocol, "Event", &event_kinds);
        var walker = try src_dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
            if (zoneOf(entry.path) != .core) continue;
            const source = try readZ(gpa, io, src_dir, entry.path);
            defer gpa.free(source);
            try collectEnums(gpa, source, &enums);
        }
    }

    var quarantine_seen: [quarantined_findings.len]usize = @splat(0);
    // Indexed at run time: the list is empty when no file holds a quarantined form.
    const quarantine_counts: []usize = &quarantine_seen;
    var walker = try src_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .file => if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue,
            // The compiler follows a link, to a file or to a directory, and builds what it
            // reaches; this check reads files and walks directories, never through a link.
            .sym_link => {
                report.src_findings += 1;
                std.debug.print("{s}/{s}: refused: a link, which the compiler follows and this check does not read\n", .{ src_path, entry.path });
                continue;
            },
            else => continue,
        }
        const source = try readZ(gpa, io, src_dir, entry.path);
        defer gpa.free(source);
        findings.clearRetainingCapacity();
        const zone = zoneOf(entry.path);
        // A file of the core is named by its path under the core.
        const path = if (zone == .core) entry.path["core/".len..] else entry.path;
        try checkSourceWith(gpa, zone, path, source, &enums, &event_kinds, &findings);
        report.src_files += 1;
        report.zone_files.getPtr(zone).* += 1;
        for (findings.items) |f| {
            if (quarantinedFinding(entry.path, f.rule)) |q| {
                quarantine_counts[q] += 1;
                continue;
            }
            report.src_findings += 1;
            std.debug.print("{s}/{s}:{d}:{d}: refused: {s}\n", .{ src_path, entry.path, f.line, f.column, @tagName(f.rule) });
        }
    }
    report.quarantine_stale = staleFindingRows(&quarantine_seen, src_path, true);

    var planted_dir = try cwd.openDir(io, planted_path, .{ .iterate = true });
    defer planted_dir.close(io);
    var pit = planted_dir.iterate();
    while (try pit.next(io)) |entry| {
        if (entry.kind == .directory) {
            report.planted_count += 1;
            if (!try plantedTreeCaught(gpa, io, planted_dir, entry.name, &report.planted_tree_rules)) {
                report.planted_missed += 1;
                std.debug.print("{s}/{s}/: not refused for the rule of what ships its name gives\n", .{ planted_path, entry.name });
            }
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        report.planted_count += 1;
        const rule = plantedRule(entry.name) orelse {
            report.planted_missed += 1;
            std.debug.print("{s}/{s}: the name names no rule\n", .{ planted_path, entry.name });
            continue;
        };
        report.planted_rules.insert(rule);
        const source = try readZ(gpa, io, planted_dir, entry.name);
        defer gpa.free(source);
        // A planted file is checked as an ordinary file of each zone its rule holds in.
        for (std.enums.values(Zone)) |zone| {
            if (!applies(zone, rule)) continue;
            findings.clearRetainingCapacity();
            try checkSourceIn(gpa, zone, plantedPath(zone), source, &findings);
            var caught = false;
            for (findings.items) |f| {
                if (f.rule == rule) caught = true;
            }
            if (!caught) {
                report.planted_missed += 1;
                std.debug.print("{s}/{s}: not refused for {s} in {s}\n", .{ planted_path, entry.name, @tagName(rule), @tagName(zone) });
            }
        }
    }

    var engine_dir = try cwd.openDir(io, engine_path, .{ .iterate = true });
    defer engine_dir.close(io);
    var files: Files = .{};
    defer files.deinit(gpa);
    try files.readTree(gpa, io, engine_dir);
    report.tests = try checkTree(gpa, &files, true);
    report.ships = try checkShipped(gpa, &files, .full, true);
    return report;
}

/// Whether the planted tree `name` under the planted directory, a tree of files named by their
/// path under the engine's directory, is refused for the rule of what ships its name gives (up to
/// the first `-`), checked alone.
fn plantedTreeCaught(gpa: std.mem.Allocator, io: std.Io, planted_dir: std.Io.Dir, name: []const u8, rules: *std.EnumSet(TreeRule)) !bool {
    const end = std.mem.indexOfScalar(u8, name, '-') orelse name.len;
    const rule = std.meta.stringToEnum(TreeRule, name[0..end]) orelse return false;
    rules.insert(rule);
    var dir = try planted_dir.openDir(io, name, .{ .iterate = true });
    defer dir.close(io);
    var files: Files = .{};
    defer files.deinit(gpa);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try readZ(gpa, io, dir, entry.path);
        defer gpa.free(source);
        try files.add(gpa, entry.path, source);
    }
    const found = try checkShipped(gpa, &files, .initOne(rule), false);
    return switch (rule) {
        .unreached_prod_file => found.unreached != 0,
        .uncalled_control_command => found.unsent != 0,
    };
}

/// The rules with no planted file, but `parse_error`.
fn rulesWithoutPlant(report: *const Report) usize {
    var missing: usize = 0;
    for (std.enums.values(TreeRule)) |rule| {
        if (report.planted_tree_rules.contains(rule)) continue;
        std.debug.print("no planted tree for {s}\n", .{@tagName(rule)});
        missing += 1;
    }
    for (std.enums.values(Rule)) |rule| {
        switch (rule) {
            .parse_error => {},
            else => if (!report.planted_rules.contains(rule)) {
                std.debug.print("no planted file for {s}\n", .{@tagName(rule)});
                missing += 1;
            },
        }
    }
    return missing;
}

// ---------------------------------------------------------------------------------------------
// Every test runs (`every-check-runs`)
// ---------------------------------------------------------------------------------------------

/// Tests skipped on purpose: each file that can skip one, and why.
const skips_on_purpose = [_]struct { path: []const u8, reason: []const u8 }{
    .{ .path = "test/record_version_test.zig", .reason = "writes the fixture of an old record only when RAVINE_WRITE_RECORD_FIXTURE names where" },
    .{ .path = "src/io/macos.zig", .reason = "opens Security and CoreFoundation, which only a Mac has" },
    .{ .path = "test/auth_hostile.zig", .reason = "starts a second real process whose token only a Mac's kernel and Linux's give: skipped on any other system only" },
    .{ .path = "src/io/peer_auth.zig", .reason = "reads a peer's audit token and code signature, which only a Mac gives, and a peer's process from /proc, which only Linux has: each skipped off its own system only, and a failure on it" },
    .{ .path = "src/io/socket.zig", .reason = "fills a listener's queue for a connect that a signal cuts short, which only Linux waits on: skipped off Linux only" },
    .{ .path = "src/io/server_setup.zig", .reason = "makes a data directory whose real path is longer than a Mac makes, and finds an engine among the processes of /proc: each skipped on a Mac only" },
    .{ .path = "src/io/sys.zig", .reason = "locks a file as the Finder does, which only a Mac has, and resolves a real path longer than a Mac makes, on Linux: each skipped off its own system only" },
    .{ .path = "src/helper/boundary/test/host_trust_test.zig", .reason = "asks macOS which authorities it trusts, which only a Mac can answer: what the boundary does with the answer runs everywhere" },
    .{ .path = "src/drivers/helper_test.zig", .reason = "launches a helper, which the driver starts itself only on a Mac and on Linux, and launchctl, which only a Mac has: each skipped where it cannot run only" },
    .{ .path = "src/drivers/download.zig", .reason = "takes one port on both loopback addresses: skipped only where the machine has no IPv6" },
    .{ .path = "src/drivers/import/walk_git_test.zig", .reason = "makes a file whose name is over 255 bytes, which only a Mac's disk takes: skipped off a Mac only" },
    .{ .path = "src/helper/boundary/service.zig", .reason = "dials a service that answers nothing, where a Mac's own loopback answers at once: skipped on a Mac only" },
    .{ .path = "src/helper/storage/scrub_pem_test.zig", .reason = "makes and reads a database with the sqlite3 program, which every Mac has: skipped only off a Mac, where it is missing" },
};

/// The directories of the engine that hold its code and its checks, under the engine's directory.
const tree_dirs = [_][]const u8{ "src", "test", "sim", "check" };

/// The `.zig` files of the engine and `build.zig`, by path under the engine's directory.
pub const Files = struct {
    paths: std.ArrayList([]const u8) = .empty,
    sources: std.ArrayList([:0]const u8) = .empty,
    /// Files and directories that are links, which the compiler follows and the check does not
    /// read.
    links: usize = 0,

    pub fn deinit(self: *Files, gpa: std.mem.Allocator) void {
        for (self.paths.items) |p| gpa.free(p);
        for (self.sources.items) |src| gpa.free(src);
        self.paths.deinit(gpa);
        self.sources.deinit(gpa);
    }

    pub fn add(self: *Files, gpa: std.mem.Allocator, path: []const u8, source: []const u8) !void {
        const p = try gpa.dupe(u8, path);
        errdefer gpa.free(p);
        const src = try gpa.dupeSentinel(u8, source, 0);
        errdefer gpa.free(src);
        try self.paths.append(gpa, p);
        errdefer _ = self.paths.pop();
        try self.sources.append(gpa, src);
    }

    pub fn get(self: *const Files, path: []const u8) ?[:0]const u8 {
        for (self.paths.items, self.sources.items) |p, src| {
            if (std.mem.eql(u8, p, path)) return src;
        }
        return null;
    }

    /// Reads `build.zig` and every `.zig` file under the engine's code and checks, but the planted
    /// files, which hold refused forms on purpose and no test.
    fn readTree(self: *Files, gpa: std.mem.Allocator, io: std.Io, engine_dir: std.Io.Dir) !void {
        const build = try readZ(gpa, io, engine_dir, "build.zig");
        defer gpa.free(build);
        try self.add(gpa, "build.zig", build);
        for (tree_dirs) |top| {
            var dir = try engine_dir.openDir(io, top, .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(gpa);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                if (std.mem.startsWith(u8, entry.path, "planted/") and std.mem.eql(u8, top, "check")) continue;
                switch (entry.kind) {
                    .file => if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue,
                    // A directory reached through a link may hold tests nothing runs.
                    .sym_link => {
                        self.links += 1;
                        std.debug.print("{s}/{s}: a link, which the compiler follows and this check does not read\n", .{ top, entry.path });
                        continue;
                    },
                    else => continue,
                }
                const source = try readZ(gpa, io, dir, entry.path);
                defer gpa.free(source);
                const path = try std.fs.path.join(gpa, &.{ top, entry.path });
                defer gpa.free(path);
                try self.add(gpa, path, source);
            }
        }
    }
};

pub const TreeReport = struct {
    /// Modules `build.zig` lists, and those whose tests `zig build test` runs.
    modules: usize = 0,
    test_roots: usize = 0,
    /// Files that hold a test, and those of them no test root reaches.
    test_files: usize = 0,
    orphans: usize = 0,
    /// Files that skip a test and are not listed as doing so on purpose.
    unlisted_skips: usize = 0,
    /// Modules whose tests run and that reach no test: a step that runs none.
    empty_roots: usize = 0,
    /// Problems with `build.zig`'s list itself: none, a root that is not there.
    build_problems: usize = 0,
    /// Tests declared inside a container, which run only when a test names the container.
    nested_tests: usize = 0,
    /// Files and directories that are links.
    links: usize = 0,
    /// Commented-out tests outside `src/`, whose own are refused forms.
    commented_tests: usize = 0,

    pub fn failed(self: *const TreeReport) bool {
        return self.test_roots == 0 or self.orphans != 0 or self.unlisted_skips != 0 or self.empty_roots != 0 or self.build_problems != 0 or
            self.nested_tests != 0 or self.links != 0 or self.commented_tests != 0;
    }
};

const Module = struct {
    name: []const u8,
    root: []const u8,
    tested: bool,
    /// Whether `zig build test -Dlimits_profile=tiny` runs this module's tests (default `true`).
    tiny: bool = true,
    /// Whether the module imports `ravine_client_h` or `ravine_bin`.
    header: bool = false,
    ravine_bin: bool = false,
    /// Whether any boolean flag (`tested`, `tiny`, `header`, `ravine_bin`) is not a literal `true`/`false`.
    non_literal_flags: bool = false,
    /// Whether it imports no module: `.imports = &.{}`.
    imports_none: bool = false,
    /// Whether `.imports` is a literal `&.{ ... }` whose string elements are stored in `imports`.
    imports_literal: bool = false,
    imports: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Module, gpa: std.mem.Allocator) void {
        for (self.imports.items) |name| gpa.free(name);
        self.imports.deinit(gpa);
    }
};

/// The module that holds the core and the protocol. It imports no module, so no file of it
/// reaches the recorder, the loop, the receipts, the system or the drivers by a module's name
/// (`lines-bypass-the-core`).
const core_module = "engine";
/// The function of `build.zig` that makes `core_module`, whatever its row lists: it may give the
/// module the build's options, and no import.
const core_module_maker = "engineModule";

/// The problems of the function that makes the module of the core: none when it is there, names
/// no import, and gives the module no options but `build_options`.
fn coreMakerProblems(gpa: std.mem.Allocator, tree: *const Ast, say: bool) error{OutOfMemory}!usize {
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) != .fn_decl) continue;
        var buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buf, tree.nodeData(decl).node_and_node[0]) orelse continue;
        const name_token = proto.name_token orelse continue;
        const fn_name = try identName(gpa, tree.tokenSlice(name_token));
        defer gpa.free(fn_name);
        if (!std.mem.eql(u8, fn_name, core_module_maker)) continue;
        const body = tree.nodeData(decl).node_and_node[1];
        var problems: usize = 0;
        var t = tree.firstToken(body);
        while (t <= tree.lastToken(body)) : (t += 1) {
            if (tree.tokenTag(t) != .identifier) continue;
            // The name, with `@"..."` undone: `@"add\x49mport"` is `addImport`.
            const word = try identName(gpa, tree.tokenSlice(t));
            defer gpa.free(word);
            const imports = std.mem.indexOf(u8, word, "Import") != null or std.mem.eql(u8, word, "imports");
            // `b.addOptions()` makes the options; `mod.addOptions(name, ...)` gives them to the
            // module under a name, which may be only `build_options`.
            const options = std.mem.eql(u8, word, "addOptions") and t + 2 <= tree.lastToken(body) and
                tree.tokenTag(t + 2) != .r_paren and
                !(tree.tokenTag(t + 2) == .string_literal and std.mem.eql(u8, tree.tokenSlice(t + 2), "\"build_options\""));
            if (imports or options) {
                problems += 1;
                if (say) std.debug.print("build.zig: {s} gives the module {s} something to import: {s}\n", .{ core_module_maker, core_module, word });
            }
        }
        return problems;
    }
    if (say) std.debug.print("build.zig: no function {s} makes the module {s}\n", .{ core_module_maker, core_module });
    return 1;
}

/// The modules `build.zig` lists in `const modules = [_]Mod{ ... }`: each one's name, root, and
/// whether its tests run (`.tested = false` says they do not). Names and roots point into `tree`.
fn modulesOf(gpa: std.mem.Allocator, tree: *const Ast, out: *std.ArrayList(Module)) !void {
    for (tree.rootDecls()) |decl| {
        const var_decl = tree.fullVarDecl(decl) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(var_decl.ast.mut_token + 1), "modules")) continue;
        const init = var_decl.ast.init_node.unwrap() orelse continue;
        var buf: [2]Ast.Node.Index = undefined;
        const array = tree.fullArrayInit(&buf, init) orelse continue;
        for (array.ast.elements) |element| {
            var sbuf: [2]Ast.Node.Index = undefined;
            const s = tree.fullStructInit(&sbuf, element) orelse continue;
            const parseBool = struct {
                fn f(t: *const Ast, n: Ast.Node.Index) ?bool {
                    if (t.nodeTag(n) != .identifier) return null;
                    const s_val = t.tokenSlice(t.nodeMainToken(n));
                    if (std.mem.eql(u8, s_val, "true")) return true;
                    if (std.mem.eql(u8, s_val, "false")) return false;
                    return null;
                }
            }.f;
            var m: Module = .{ .name = "", .root = "", .tested = true };
            errdefer m.deinit(gpa);
            for (s.ast.fields) |field| {
                const name = tree.tokenSlice(tree.firstToken(field) - 2);
                const val_node = unwrapGrouped(tree, field);
                const value = tree.tokenSlice(tree.nodeMainToken(val_node));
                if (std.mem.eql(u8, name, "name")) m.name = std.mem.trim(u8, value, "\"");
                if (std.mem.eql(u8, name, "root")) m.root = std.mem.trim(u8, value, "\"");
                if (std.mem.eql(u8, name, "tested")) {
                    if (parseBool(tree, field)) |b| m.tested = b else m.non_literal_flags = true;
                }
                if (std.mem.eql(u8, name, "tiny")) {
                    if (parseBool(tree, field)) |b| m.tiny = b else m.non_literal_flags = true;
                }
                if (std.mem.eql(u8, name, "header")) {
                    if (parseBool(tree, field)) |b| m.header = b else m.non_literal_flags = true;
                }
                if (std.mem.eql(u8, name, "ravine_bin")) {
                    if (parseBool(tree, field)) |b| m.ravine_bin = b else m.non_literal_flags = true;
                }
                if (std.mem.eql(u8, name, "imports")) {
                    // `&.{}`: four tokens, and nothing between the braces.
                    const first = tree.firstToken(val_node);
                    const tags = [_]std.zig.Token.Tag{ .ampersand, .period, .l_brace, .r_brace };
                    m.imports_none = tree.lastToken(val_node) == first + 3 and for (tags, 0..) |tag, k| {
                        if (tree.tokenTag(first + @as(Ast.TokenIndex, @intCast(k))) != tag) break false;
                    } else true;
                    if (m.imports_none) {
                        m.imports_literal = true;
                    } else if (tree.nodeTag(val_node) == .address_of) {
                        var abuf: [2]Ast.Node.Index = undefined;
                        if (tree.fullArrayInit(&abuf, unwrapGrouped(tree, tree.nodeData(val_node).node))) |arr| {
                            var all_literal = true;
                            for (arr.ast.elements) |el| {
                                const el_node = unwrapGrouped(tree, el);
                                if (tree.nodeTag(el_node) != .string_literal) {
                                    all_literal = false;
                                    break;
                                }
                                const parsed = std.zig.string_literal.parseAlloc(gpa, tree.tokenSlice(tree.nodeMainToken(el_node))) catch |err| switch (err) {
                                    error.OutOfMemory => return error.OutOfMemory,
                                    error.InvalidLiteral => {
                                        all_literal = false;
                                        break;
                                    },
                                };
                                errdefer gpa.free(parsed);
                                try m.imports.append(gpa, parsed);
                            }
                            m.imports_literal = all_literal;
                        }
                    }
                }
            }
            try out.append(gpa, m);
        }
    }
}

/// The file `expr`, an expression of the file at `from`, names in the same module: an `@import` of
/// a path, a constant bound to one, or a declaration of such a file. Null for anything else, and
/// for an `@import` of a module by its name: `zig build test` runs the tests of a module's own
/// files alone, so a test that names a file of another module runs none of its tests.
fn fileNamed(gpa: std.mem.Allocator, files: *const Files, modules: []const Module, from: []const u8, tree: *const Ast, expr: Ast.Node.Index, depth: usize) anyerror!?[]const u8 {
    if (depth > 16) return null;
    var n = expr;
    while (tree.nodeTag(n) == .grouped_expression) n = tree.nodeData(n).node_and_token[0];
    switch (tree.nodeTag(n)) {
        .builtin_call_two, .builtin_call_two_comma => {
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), "@import")) return null;
            var buf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buf, n).?;
            if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return null;
            const target = std.mem.trim(u8, tree.tokenSlice(tree.nodeMainToken(params[0])), "\"");
            if (std.mem.endsWith(u8, target, ".zig")) {
                const dir = std.fs.path.dirname(from) orelse "";
                const joined = try std.fs.path.resolveAllocPosix(gpa, &.{ dir, target });
                defer gpa.free(joined);
                for (files.paths.items) |p| {
                    if (std.mem.eql(u8, p, joined)) return p;
                }
                return null;
            }
            return null;
        },
        .identifier => return declFile(gpa, files, modules, from, tree, tree.tokenSlice(tree.nodeMainToken(n)), depth + 1),
        .field_access => {
            const lhs, const field = tree.nodeData(n).node_and_token;
            const owner = (try fileNamed(gpa, files, modules, from, tree, lhs, depth + 1)) orelse return null;
            const source = files.get(owner) orelse return null;
            var owner_tree = try Ast.parse(gpa, source, .{ .mode = .zig });
            defer owner_tree.deinit(gpa);
            return declFile(gpa, files, modules, owner, &owner_tree, tree.tokenSlice(field), depth + 1);
        },
        else => return null,
    }
}

/// The file the top-level constant `name` of the file at `from` is bound to, if any.
fn declFile(gpa: std.mem.Allocator, files: *const Files, modules: []const Module, from: []const u8, tree: *const Ast, name: []const u8, depth: usize) anyerror!?[]const u8 {
    for (tree.rootDecls()) |decl| {
        const var_decl = tree.fullVarDecl(decl) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(var_decl.ast.mut_token + 1), name)) continue;
        const init = var_decl.ast.init_node.unwrap() orelse return null;
        return fileNamed(gpa, files, modules, from, tree, init, depth);
    }
    return null;
}

/// The tests declared inside a container of the file rather than at its top.
fn nestedTests(tree: *const Ast) usize {
    var all: usize = 0;
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (node != .root and tree.nodeTag(node) == .test_decl) all += 1;
    }
    var top: usize = 0;
    for (tree.rootDecls()) |decl| top += @intFromBool(tree.nodeTag(decl) == .test_decl);
    return all - top;
}

/// Whether the file holds a test of its own.
fn holdsTest(tree: *const Ast) bool {
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) == .test_decl) return true;
    }
    return false;
}

/// Whether the file can skip a test: it names `error.SkipZigTest` in code.
fn skipsTest(tree: *const Ast) bool {
    for (0..tree.tokens.len) |i| {
        const t: Ast.TokenIndex = @intCast(i);
        if (tree.tokenTag(t) == .identifier and std.mem.eql(u8, tree.tokenSlice(t), "SkipZigTest")) return true;
    }
    return false;
}

/// Adds to `reached` the file at `root` and every file its tests name with `_ = ...`, and theirs.
fn reach(gpa: std.mem.Allocator, files: *const Files, modules: []const Module, root: []const u8, reached: *std.StringHashMapUnmanaged(void)) !void {
    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(gpa);
    try reached.put(gpa, root, {});
    try queue.append(gpa, root);
    while (queue.pop()) |path| {
        var tree = try Ast.parse(gpa, files.get(path).?, .{ .mode = .zig });
        defer tree.deinit(gpa);
        for (tree.rootDecls()) |decl| {
            if (tree.nodeTag(decl) != .test_decl) continue;
            const first = tree.firstToken(decl);
            const last = tree.lastToken(decl);
            for (0..tree.nodes.len) |i| {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
                if (node == .root or tree.nodeTag(node) != .assign) continue;
                const at = tree.nodeMainToken(node);
                if (at < first or at > last) continue;
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (tree.nodeTag(lhs) != .identifier or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(lhs)), "_")) continue;
                const target = (try fileNamed(gpa, files, modules, path, &tree, rhs, 0)) orelse continue;
                if ((try reached.getOrPut(gpa, target)).found_existing) continue;
                try queue.append(gpa, target);
            }
        }
    }
}

/// Unwraps grouped expressions around `expr`.
fn unwrapGrouped(tree: *const Ast, expr: Ast.Node.Index) Ast.Node.Index {
    var n = expr;
    while (tree.nodeTag(n) == .grouped_expression) n = tree.nodeData(n).node_and_token[0];
    return n;
}

/// Whether `expr` directly names a container that holds `limits_profile`: `@import("engine").api`
/// (or `.api` field access) outside the protocol, and `@This()`, `@import("build_options")`, or
/// `@import("...api.zig")` inside the protocol.
fn isProfileOwnerExpr(gpa: std.mem.Allocator, tree: *const Ast, expr: Ast.Node.Index, protocol_mode: bool) error{OutOfMemory}!bool {
    const n = unwrapGrouped(tree, expr);
    var pbuf: [2]Ast.Node.Index = undefined;
    if (tree.builtinCallParams(&pbuf, n)) |params| {
        const builtin = tree.tokenSlice(tree.nodeMainToken(n));
        if (protocol_mode and std.mem.eql(u8, builtin, "@This")) return true;
        if (protocol_mode and std.mem.eql(u8, builtin, "@import") and params.len == 1 and tree.nodeTag(params[0]) == .string_literal) {
            const target = std.zig.string_literal.parseAlloc(gpa, tree.tokenSlice(tree.nodeMainToken(params[0]))) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidLiteral => return false,
            };
            defer gpa.free(target);
            if (std.mem.eql(u8, target, "build_options") or std.mem.endsWith(u8, target, "api.zig")) return true;
        }
        return false;
    }
    if (!protocol_mode and tree.nodeTag(n) == .field_access) {
        const field = tree.nodeData(n).node_and_token[1];
        const field_name = try identName(gpa, tree.tokenSlice(field));
        defer gpa.free(field_name);
        if (std.mem.eql(u8, field_name, "api")) return true;
    }
    return false;
}

/// Collects every `const`/`var` identifier transitively bound to a profile-owner container in `tree`.
fn collectProfileOwnerAliases(gpa: std.mem.Allocator, tree: *const Ast, protocol_mode: bool, out: *std.StringHashMapUnmanaged(void)) error{OutOfMemory}!void {
    var changed = true;
    while (changed) {
        changed = false;
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (node == .root) continue;
            const vd = tree.fullVarDecl(node) orelse continue;
            const init = vd.ast.init_node.unwrap() orelse continue;
            const u = unwrapGrouped(tree, init);
            var matches = try isProfileOwnerExpr(gpa, tree, u, protocol_mode);
            if (!matches and tree.nodeTag(u) == .identifier) {
                const rhs_name = try identName(gpa, tree.tokenSlice(tree.nodeMainToken(u)));
                defer gpa.free(rhs_name);
                if (out.contains(rhs_name)) matches = true;
            }
            if (!matches) continue;
            const lhs_name = try identName(gpa, tree.tokenSlice(vd.ast.mut_token + 1));
            const gop = try out.getOrPut(gpa, lhs_name);
            if (gop.found_existing) {
                gpa.free(lhs_name);
            } else {
                changed = true;
            }
        }
    }
}

fn freeStringSet(gpa: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var it = set.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    set.deinit(gpa);
}

fn isProfileOwnerLhs(gpa: std.mem.Allocator, tree: *const Ast, lhs: Ast.Node.Index, protocol_mode: bool, aliases: *const std.StringHashMapUnmanaged(void)) error{OutOfMemory}!bool {
    const u = unwrapGrouped(tree, lhs);
    if (try isProfileOwnerExpr(gpa, tree, u, protocol_mode)) return true;
    if (tree.nodeTag(u) == .identifier) {
        const name = try identName(gpa, tree.tokenSlice(tree.nodeMainToken(u)));
        defer gpa.free(name);
        if (aliases.contains(name)) return true;
    }
    return false;
}

/// Checks that `src/protocol/` and `src/core/ids.zig` never depend on the build's limits profile
/// or the rest of `src/core/`, except for `src/protocol/api.zig`'s single re-export
/// `pub const limits_profile = @import("build_options").limits_profile;`.
fn checkProtocolIndependence(gpa: std.mem.Allocator, files: *const Files, say: bool) !usize {
    var problems: usize = 0;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(gpa);
    for (files.paths.items) |path| {
        if (!std.mem.startsWith(u8, path, "src/protocol/") and !std.mem.eql(u8, path, "src/core/ids.zig")) continue;
        if (!(try seen.getOrPut(gpa, path)).found_existing) {
            try queue.append(gpa, path);
        }
    }
    while (queue.pop()) |path| {
        const source = files.get(path) orelse continue;
        const is_api = std.mem.eql(u8, path, "src/protocol/api.zig");
        var tree = try Ast.parse(gpa, source, .{ .mode = .zig });
        defer tree.deinit(gpa);
        var owner_aliases: std.StringHashMapUnmanaged(void) = .empty;
        defer freeStringSet(gpa, &owner_aliases);
        try collectProfileOwnerAliases(gpa, &tree, true, &owner_aliases);
        var reexport_first: ?Ast.TokenIndex = null;
        var reexport_last: ?Ast.TokenIndex = null;
        if (is_api) {
            for (tree.rootDecls()) |decl| {
                const vd = tree.fullVarDecl(decl) orelse continue;
                const visib = vd.visib_token orelse continue;
                if (tree.tokenTag(visib) != .keyword_pub or tree.tokenTag(vd.ast.mut_token) != .keyword_const) continue;
                const decl_name = try identName(gpa, tree.tokenSlice(vd.ast.mut_token + 1));
                defer gpa.free(decl_name);
                if (!std.mem.eql(u8, decl_name, "limits_profile")) continue;
                const init = vd.ast.init_node.unwrap() orelse continue;
                const expr = unwrapGrouped(&tree, init);
                if (tree.nodeTag(expr) != .field_access) continue;
                const lhs, const field = tree.nodeData(expr).node_and_token;
                const field_name = try identName(gpa, tree.tokenSlice(field));
                defer gpa.free(field_name);
                if (!std.mem.eql(u8, field_name, "limits_profile")) continue;
                const call = unwrapGrouped(&tree, lhs);
                var pbuf: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&pbuf, call) orelse continue;
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(call)), "@import")) continue;
                if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) continue;
                const target = std.zig.string_literal.parseAlloc(gpa, tree.tokenSlice(tree.nodeMainToken(params[0]))) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidLiteral => continue,
                };
                defer gpa.free(target);
                if (std.mem.eql(u8, target, "build_options")) {
                    reexport_first = tree.firstToken(decl);
                    reexport_last = tree.lastToken(decl);
                    break;
                }
            }
        }
        const inReexport = struct {
            fn f(first: ?Ast.TokenIndex, last: ?Ast.TokenIndex, tok: Ast.TokenIndex) bool {
                return first != null and tok >= first.? and tok <= last.?;
            }
        }.f;
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (node == .root) continue;
            var pbuf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&pbuf, node) orelse continue;
            const builtin = tree.tokenSlice(tree.nodeMainToken(node));
            if (std.mem.eql(u8, builtin, "@import")) {
                if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) {
                    problems += 1;
                    if (say) std.debug.print("{s}: computed @import inside protocol\n", .{path});
                    continue;
                }
                const target = std.zig.string_literal.parseAlloc(gpa, tree.tokenSlice(tree.nodeMainToken(params[0]))) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidLiteral => {
                        problems += 1;
                        continue;
                    },
                };
                defer gpa.free(target);
                if (std.mem.eql(u8, target, "build_options")) {
                    if (!inReexport(reexport_first, reexport_last, tree.nodeMainToken(node))) {
                        problems += 1;
                        if (say) std.debug.print("{s}: protocol imports build_options outside limits_profile re-export\n", .{path});
                    }
                } else if (std.mem.endsWith(u8, target, ".zig")) {
                    const dir = std.fs.path.dirname(path) orelse "";
                    const joined = try std.fs.path.resolveAllocPosix(gpa, &.{ dir, target });
                    defer gpa.free(joined);
                    if (std.mem.eql(u8, joined, "src/engine.zig") or
                        (std.mem.startsWith(u8, joined, "src/core/") and !std.mem.eql(u8, joined, "src/core/ids.zig")))
                    {
                        problems += 1;
                        if (say) std.debug.print("{s}: protocol imports core file {s}, which may depend on limits_profile\n", .{ path, joined });
                    } else {
                        for (files.paths.items) |p| {
                            if (std.mem.eql(u8, p, joined)) {
                                if (!(try seen.getOrPut(gpa, p)).found_existing) {
                                    try queue.append(gpa, p);
                                }
                                break;
                            }
                        }
                    }
                }
            } else if (std.mem.eql(u8, builtin, "@field")) {
                if (params.len == 2) {
                    if (try isProfileOwnerLhs(gpa, &tree, params[0], true, &owner_aliases)) {
                        problems += 1;
                        if (say) std.debug.print("{s}: protocol uses @field on its own module or build_options\n", .{path});
                    } else {
                        const arg = unwrapGrouped(&tree, params[1]);
                        if (tree.nodeTag(arg) == .string_literal) {
                            const fname = std.zig.string_literal.parseAlloc(gpa, tree.tokenSlice(tree.nodeMainToken(arg))) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                error.InvalidLiteral => continue,
                            };
                            defer gpa.free(fname);
                            if (std.mem.eql(u8, fname, "limits_profile")) {
                                problems += 1;
                                if (say) std.debug.print("{s}: protocol reads limits_profile through @field\n", .{path});
                            }
                        } else if (tree.nodeTag(arg) != .identifier) {
                            problems += 1;
                            if (say) std.debug.print("{s}: protocol uses computed @field name\n", .{path});
                        }
                    }
                }
            }
        }
        for (0..tree.tokens.len) |i| {
            const tok: Ast.TokenIndex = @intCast(i);
            if (tree.tokenTag(tok) != .identifier) continue;
            if (inReexport(reexport_first, reexport_last, tok)) continue;
            const word = try identName(gpa, tree.tokenSlice(tok));
            defer gpa.free(word);
            if (std.mem.eql(u8, word, "limits_profile")) {
                problems += 1;
                if (say) std.debug.print("{s}: protocol names limits_profile outside its re-export\n", .{path});
            }
        }
    }
    return problems;
}

/// Checks every module with `.tiny = false` in `build.zig` is truly independent of
/// `limits_profile` and `core/limits.zig`: it is not `engine`, does not import `ravine_bin` or the
/// C header, only imports `"engine"` or other `.tiny = false` modules via a literal list, never
/// reaches `build_options`, `limits_profile` or `src/core/`, and uses `"engine"` only as
/// `@import("engine").api`.
fn checkTinyExclusions(gpa: std.mem.Allocator, files: *const Files, modules: []const Module, say: bool) !usize {
    var problems: usize = 0;
    var any_tiny_false = false;
    for (modules) |m| {
        if (m.non_literal_flags) {
            problems += 1;
            if (say) std.debug.print("build.zig: module {s} has a non-literal boolean flag\n", .{m.name});
        }
        if (!m.tiny) any_tiny_false = true;
    }
    if (!any_tiny_false) return problems;
    problems += try checkProtocolIndependence(gpa, files, say);

    for (modules) |m| {
        if (m.tiny) continue;
        if (std.mem.eql(u8, m.name, core_module)) {
            problems += 1;
            if (say) std.debug.print("build.zig: module {s} cannot have .tiny = false\n", .{m.name});
        }
        if (m.header or m.ravine_bin) {
            problems += 1;
            if (say) std.debug.print("build.zig: module {s} has .tiny = false while using header or ravine_bin\n", .{m.name});
        }
        if (!m.imports_literal) {
            problems += 1;
            if (say) std.debug.print("build.zig: module {s} has .tiny = false with non-literal .imports\n", .{m.name});
        } else {
            for (m.imports.items) |dep_name| {
                if (std.mem.eql(u8, dep_name, core_module)) continue;
                const dep = for (modules) |other| {
                    if (std.mem.eql(u8, other.name, dep_name)) break other;
                } else null;
                if (dep == null or dep.?.tiny) {
                    problems += 1;
                    if (say) std.debug.print("build.zig: module {s} has .tiny = false but imports tiny-tested module {s}\n", .{ m.name, dep_name });
                }
            }
        }
        if (files.get(m.root) == null) continue;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        var queue: std.ArrayList([]const u8) = .empty;
        defer queue.deinit(gpa);
        try seen.put(gpa, m.root, {});
        try queue.append(gpa, m.root);
        while (queue.pop()) |path| {
            const source = files.get(path) orelse continue;
            var tree = try Ast.parse(gpa, source, .{ .mode = .zig });
            defer tree.deinit(gpa);
            var owner_aliases: std.StringHashMapUnmanaged(void) = .empty;
            defer freeStringSet(gpa, &owner_aliases);
            try collectProfileOwnerAliases(gpa, &tree, false, &owner_aliases);
            var api_lhs: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
            defer api_lhs.deinit(gpa);
            for (0..tree.nodes.len) |i| {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
                if (node == .root or tree.nodeTag(node) != .field_access) continue;
                const lhs, const field = tree.nodeData(node).node_and_token;
                const field_name = try identName(gpa, tree.tokenSlice(field));
                defer gpa.free(field_name);
                if (std.mem.eql(u8, field_name, "api")) {
                    try api_lhs.put(gpa, unwrapGrouped(&tree, lhs), {});
                }
            }
            for (0..tree.nodes.len) |i| {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
                if (node == .root) continue;
                var pbuf: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&pbuf, node) orelse continue;
                const builtin = tree.tokenSlice(tree.nodeMainToken(node));
                if (std.mem.eql(u8, builtin, "@import")) {
                    if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) {
                        problems += 1;
                        if (say) std.debug.print("{s}: module {s} has .tiny = false with computed @import\n", .{ path, m.name });
                        continue;
                    }
                    const target = std.zig.string_literal.parseAlloc(gpa, tree.tokenSlice(tree.nodeMainToken(params[0]))) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidLiteral => {
                            problems += 1;
                            continue;
                        },
                    };
                    defer gpa.free(target);
                    if (std.mem.eql(u8, target, "build_options")) {
                        problems += 1;
                        if (say) std.debug.print("{s}: module {s} has .tiny = false and imports build_options\n", .{ path, m.name });
                    } else if (std.mem.eql(u8, target, core_module)) {
                        if (!api_lhs.contains(node)) {
                            problems += 1;
                            if (say) std.debug.print("{s}: module {s} has .tiny = false and uses @import(\"engine\") outside @import(\"engine\").api\n", .{ path, m.name });
                        }
                    } else if (std.mem.endsWith(u8, target, ".zig")) {
                        const dir = std.fs.path.dirname(path) orelse "";
                        const joined = try std.fs.path.resolveAllocPosix(gpa, &.{ dir, target });
                        defer gpa.free(joined);
                        if (std.mem.startsWith(u8, joined, "src/core/") or std.mem.eql(u8, joined, "src/engine.zig")) {
                            problems += 1;
                            if (say) std.debug.print("{s}: module {s} has .tiny = false and imports {s}\n", .{ path, m.name, joined });
                        } else {
                            for (files.paths.items) |p| {
                                if (std.mem.eql(u8, p, joined)) {
                                    if (!(try seen.getOrPut(gpa, p)).found_existing) {
                                        try queue.append(gpa, p);
                                    }
                                    break;
                                }
                            }
                        }
                    }
                } else if (std.mem.eql(u8, builtin, "@field")) {
                    if (params.len == 2) {
                        if (try isProfileOwnerLhs(gpa, &tree, params[0], false, &owner_aliases)) {
                            problems += 1;
                            if (say) std.debug.print("{s}: module {s} has .tiny = false and uses @field on engine.api\n", .{ path, m.name });
                        } else {
                            const arg = unwrapGrouped(&tree, params[1]);
                            if (tree.nodeTag(arg) == .string_literal) {
                                const fname = std.zig.string_literal.parseAlloc(gpa, tree.tokenSlice(tree.nodeMainToken(arg))) catch |err| switch (err) {
                                    error.OutOfMemory => return error.OutOfMemory,
                                    error.InvalidLiteral => continue,
                                };
                                defer gpa.free(fname);
                                if (std.mem.eql(u8, fname, "limits_profile")) {
                                    problems += 1;
                                    if (say) std.debug.print("{s}: module {s} has .tiny = false and reads limits_profile through @field\n", .{ path, m.name });
                                }
                            } else if (tree.nodeTag(arg) != .identifier) {
                                problems += 1;
                                if (say) std.debug.print("{s}: module {s} has .tiny = false with computed @field name\n", .{ path, m.name });
                            }
                        }
                    }
                }
            }
            for (0..tree.tokens.len) |i| {
                const tok: Ast.TokenIndex = @intCast(i);
                if (tree.tokenTag(tok) != .identifier) continue;
                const word = try identName(gpa, tree.tokenSlice(tok));
                defer gpa.free(word);
                if (std.mem.eql(u8, word, "limits_profile")) {
                    problems += 1;
                    if (say) std.debug.print("{s}: module {s} has .tiny = false and names limits_profile\n", .{ path, m.name });
                }
            }
        }
    }
    return problems;
}

/// Checks that every file that holds a test is a test root of `build.zig`, or is named by
/// `_ = ...` in a test of a file reached so; and that a file that can skip a test is listed as
/// doing so on purpose. With `say`, prints each problem.
pub fn checkTree(gpa: std.mem.Allocator, files: *const Files, say: bool) !TreeReport {
    var report: TreeReport = .{ .links = files.links };
    const build = files.get("build.zig") orelse {
        if (say) std.debug.print("build.zig: not found\n", .{});
        report.build_problems += 1;
        return report;
    };
    var build_tree = try Ast.parse(gpa, build, .{ .mode = .zig });
    defer build_tree.deinit(gpa);
    var modules: std.ArrayList(Module) = .empty;
    defer {
        for (modules.items) |*m| m.deinit(gpa);
        modules.deinit(gpa);
    }
    try modulesOf(gpa, &build_tree, &modules);
    report.modules = modules.items.len;
    const core = for (modules.items) |m| {
        if (std.mem.eql(u8, m.name, core_module)) break m;
    } else null;
    if (core == null or !core.?.imports_none) {
        if (say) std.debug.print("build.zig: module {s} must be listed and import no module: `.imports = &.{{}}`\n", .{core_module});
        report.build_problems += 1;
    }
    report.build_problems += try coreMakerProblems(gpa, &build_tree, say);
    report.build_problems += try checkTinyExclusions(gpa, files, modules.items, say);

    var reached: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer reached.deinit(gpa);
    for (modules.items) |m| {
        if (files.get(m.root) == null) {
            if (say) std.debug.print("build.zig: module {s} has no root {s}\n", .{ m.name, m.root });
            report.build_problems += 1;
            continue;
        }
        if (!m.tested) continue;
        report.test_roots += 1;
        // What this root's tests reach, and whether any of it holds a test.
        var from_root: std.StringHashMapUnmanaged(void) = .empty;
        defer from_root.deinit(gpa);
        try reach(gpa, files, modules.items, m.root, &from_root);
        var holds = false;
        var it = from_root.keyIterator();
        while (it.next()) |path| {
            var tree = try Ast.parse(gpa, files.get(path.*).?, .{ .mode = .zig });
            defer tree.deinit(gpa);
            if (holdsTest(&tree)) {
                holds = true;
                const gop = try reached.getOrPut(gpa, path.*);
                if (gop.found_existing) {
                    report.build_problems += 1;
                    if (say) std.debug.print("build.zig: {s} holds tests reached by both {s} and {s}\n", .{ path.*, gop.value_ptr.*, m.name });
                } else {
                    gop.value_ptr.* = m.name;
                }
            }
        }
        if (!holds) {
            report.empty_roots += 1;
            if (say) std.debug.print("build.zig: module {s} runs its tests, and reaches none\n", .{m.name});
        }
    }

    for (files.paths.items, files.sources.items) |path, source| {
        if (std.mem.eql(u8, path, "build.zig")) continue;
        if (!std.mem.startsWith(u8, path, "src/")) {
            var lines = std.mem.splitScalar(u8, source, '\n');
            var line_no: usize = 0;
            while (lines.next()) |line| {
                line_no += 1;
                if (commentedTestColumn(line) == null) continue;
                report.commented_tests += 1;
                if (say) std.debug.print("{s}:{d}: a test behind a comment, which nothing runs\n", .{ path, line_no });
            }
        }
        var tree = try Ast.parse(gpa, source, .{ .mode = .zig });
        defer tree.deinit(gpa);
        const nested = nestedTests(&tree);
        if (nested != 0) {
            report.nested_tests += nested;
            if (say) std.debug.print("{s}: {d} tests inside a container, which run only when a test names it: declare them at the top of the file\n", .{ path, nested });
        }
        if (holdsTest(&tree)) {
            report.test_files += 1;
            if (!reached.contains(path)) {
                report.orphans += 1;
                if (say) std.debug.print("{s}: holds tests that no test root reaches: list it in build.zig's modules or name it with `_ = ...` in a test\n", .{path});
            }
        }
        if (skipsTest(&tree)) {
            const listed = for (skips_on_purpose) |skip| {
                if (std.mem.eql(u8, skip.path, path)) break true;
            } else false;
            if (!listed) {
                report.unlisted_skips += 1;
                if (say) std.debug.print("{s}: skips a test, and is not listed with its reason\n", .{path});
            }
        }
    }
    return report;
}

// ---------------------------------------------------------------------------------------------
// What ships: every file of `src/` is built into what Ravine ships, and every command is sent
// ---------------------------------------------------------------------------------------------

/// The checks of what ships, read over the whole tree rather than one file. Each has planted
/// trees under `check/planted/<rule>/`, which the check must refuse (`check-must-catch-a-fault`).
pub const TreeRule = enum {
    /// A file of `src/`, not a test, that nothing Ravine ships imports: code that is checked,
    /// reviewed and tested, and never runs.
    unreached_prod_file,
    /// A command of the helper's control protocol (`control.Command`) that nothing Ravine ships
    /// sends: a handler no engine reaches.
    uncalled_control_command,
};

/// The roots of what Ravine ships, under the engine's directory: the engine, the helper and its
/// guard of gvproxy, the command and the client's library.
const production_roots = [_][]const u8{ "src/main_engine.zig", "src/main_helper.zig", "src/helper/daemon/gvguard_main.zig", "src/command/command.zig", "src/client/c.zig" };

/// Files of `src/`, not named as tests, that nothing that ships builds in, each with why. The
/// compiler reads a declaration only when something uses it, so a file imported by a constant
/// nothing names is not built in. The check fails once a listed file is built in, or is gone, so
/// the list only shrinks.
const unreached_quarantine = [_]struct { path: []const u8, reason: []const u8 }{
    .{ .path = "src/helper/boundary/quic.zig", .reason = "the boundary does not refuse QUIC datagrams with it yet: vm/gvproxy sends only header-only UDP denial notices, and it is an RFC 9001/9369 parser that fuzz targets run (`ending-the-encrypted-connection`)" },
    .{ .path = "src/helper/daemon/deadline.zig", .reason = "the engine does not end operations whose deadline passed through it yet; only the daemon's tests and sim/helper_sim.zig name it (`computers-linux-main-on-a-mac`)" },
    .{ .path = "src/helper/daemon/signin.zig", .reason = "the shipped helper opens a sign-in's port with src/helper/signin/ and runner/managed_signin.zig; this one is named only by the daemon's tests and sim/helper_sim.zig" },
    .{ .path = "src/helper/runner/contract_probe.zig", .reason = "the probes of the helper's socket that runner_test.zig and test/driver_contract_test.zig run; it ships nothing" },
    .{ .path = "src/helper/runner/artifacts.zig", .reason = "the registry the tests hold the helper's files to; it writes nothing itself" },
    .{ .path = "src/helper/boundary/fuzz_targets.zig", .reason = "the boundary's fuzz targets, which only fuzz_test.zig runs" },
    .{ .path = "src/helper/boundary/test/relay_fuzz.zig", .reason = "a fuzz the boundary's tests run" },
    .{ .path = "src/helper/decoders/rmap/lockstep.zig", .reason = "what the tests and fuzz targets compare the reading maps with" },
    .{ .path = "src/helper/decoders/trace.zig", .reason = "the readings as text the tests and fuzz targets compare" },
    .{ .path = "src/helper/decoders/events.zig", .reason = "the events a wire reader gives as text, which the readers' tests and fuzz targets compare" },
    .{ .path = "src/io/sim_sys.zig", .reason = "the machine in memory that tests and simulators run on in place of `sys.real`" },
    .{ .path = "src/io/testdir.zig", .reason = "the private directories tests write in" },
    .{ .path = "src/ssh/testconf.zig", .reason = "the SSH settings the tests of the managed entry and of the proxy read" },
};

/// The file that declares `Command`, what the engine asks a helper.
const control_file = "src/helper/daemon/control.zig";

/// Commands of `control.Command` that nothing that ships sends yet, each with why. The check
/// fails once one is sent, or is gone, so the list only shrinks.
const unsent_quarantine = [_]struct { name: []const u8, reason: []const u8 }{
    .{ .name = "register_launch", .reason = "the engine does not register a run's launch token with the helper's matcher yet (`B15`)" },
};

/// What the check of what ships found: the problems, and the rows of a quarantine that no longer
/// hold.
pub const ShipsReport = struct {
    unreached: usize = 0,
    unsent: usize = 0,
    stale: usize = 0,

    pub fn failed(self: *const ShipsReport) bool {
        return self.unreached != 0 or self.unsent != 0 or self.stale != 0;
    }
};

/// Whether `path` is a file of tests: named `_test.zig`, or the core's file of tests.
fn isTestFile(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "_test.zig") or std.mem.eql(u8, path, "src/core_test.zig");
}

/// The first and last tokens of each test at the top of the file, and of each constant, variable
/// and function there that only tests name: a corpus, a helper of a test. Only what is `pub`,
/// `export` or a `comptime` block, or is named from one of these, is part of what the file gives.
fn testOnlyRanges(gpa: std.mem.Allocator, tree: *const Ast) !std.ArrayList([2]Ast.TokenIndex) {
    const decls = tree.rootDecls();
    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_name.deinit(gpa);
    const given = try gpa.alloc(bool, decls.len);
    defer gpa.free(given);
    var ways: std.ArrayList(usize) = .empty;
    defer ways.deinit(gpa);
    for (decls, given, 0..) |decl, *g, i| {
        var fn_buf: [1]Ast.Node.Index = undefined;
        g.* = tree.nodeTag(decl) != .test_decl;
        if (tree.fullVarDecl(decl)) |v| {
            try by_name.put(gpa, tree.tokenSlice(v.ast.mut_token + 1), i);
            g.* = v.visib_token != null or v.extern_export_token != null;
        } else if (tree.fullFnProto(&fn_buf, decl)) |f| {
            if (f.name_token) |t| try by_name.put(gpa, tree.tokenSlice(t), i);
            g.* = f.visib_token != null or f.extern_export_inline_token != null;
        }
        if (g.*) try ways.append(gpa, i);
    }
    // A name of a field, an enum value or a local spelled as a declaration's counts as a use of it:
    // what is taken for a test's alone is never what ships.
    while (ways.pop()) |i| {
        for (tree.firstToken(decls[i])..tree.lastToken(decls[i]) + 1) |token| {
            const t: Ast.TokenIndex = @intCast(token);
            if (tree.tokenTag(t) != .identifier) continue;
            const named = by_name.get(tree.tokenSlice(t)) orelse continue;
            if (given[named]) continue;
            given[named] = true;
            try ways.append(gpa, named);
        }
    }
    var out: std.ArrayList([2]Ast.TokenIndex) = .empty;
    errdefer out.deinit(gpa);
    for (decls, given) |decl, g| {
        if (!g) try out.append(gpa, .{ tree.firstToken(decl), tree.lastToken(decl) });
    }
    return out;
}

fn inRanges(ranges: []const [2]Ast.TokenIndex, token: Ast.TokenIndex) bool {
    for (ranges) |r| {
        if (token >= r[0] and token <= r[1]) return true;
    }
    return false;
}

/// The file an `@import` of `target` in the file at `from` names: a path beside it, or the root
/// of a module of `build.zig`. Null for `std`, the build's options and anything not in `files`.
fn importTarget(gpa: std.mem.Allocator, files: *const Files, modules: []const Module, from: []const u8, target: []const u8) !?[]const u8 {
    if (std.mem.endsWith(u8, target, ".zig")) {
        const dir = std.fs.path.dirname(from) orelse "";
        const joined = try std.fs.path.resolveAllocPosix(gpa, &.{ dir, target });
        defer gpa.free(joined);
        for (files.paths.items) |p| {
            if (std.mem.eql(u8, p, joined)) return p;
        }
        return null;
    }
    for (modules) |m| {
        if (!std.mem.eql(u8, m.name, target)) continue;
        for (files.paths.items) |p| {
            if (std.mem.eql(u8, p, m.root)) return p;
        }
    }
    return null;
}

/// An `@import` of a file outside the tests: the file it names, and the name of the top-level
/// constant it is bound to, if it is one. The compiler reads a top-level declaration only when
/// something uses it, so such an import counts only once its name is used.
const Import = struct {
    target: []const u8,
    name: ?[]const u8,
    public: bool,
    decl: [2]Ast.TokenIndex,
    followed: bool = false,
};

/// Names read one after the other through a `.`, `a.b.c`: what the first is, a name or the file an
/// `@import` names, and the names after it.
const Chain = struct {
    root: union(enum) { name: []const u8, file: []const u8 },
    path: []const []const u8,
};

/// A file of the walk: its imports, the names it uses outside its tests, what it reads through a
/// `.`, and its top-level constants bound to such a read.
const Walked = struct {
    imports: std.ArrayList(Import) = .empty,
    /// Identifiers read as values or types outside the tests, with their tokens: never the name of
    /// a field, a parameter, a label or a declaration.
    names: std.ArrayList(struct { name: []const u8, token: Ast.TokenIndex }) = .empty,
    /// Every `a.b` outside the tests whose left side is names through `.`: `boundary.quic`.
    accesses: std.ArrayList(struct { chain: Chain, field: []const u8 }) = .empty,
    /// Top-level constants bound to such names: `const control = helper_daemon.control;`.
    aliases: std.ArrayList(struct { name: []const u8, public: bool, chain: Chain }) = .empty,

    fn deinit(self: *Walked, gpa: std.mem.Allocator) void {
        self.imports.deinit(gpa);
        self.names.deinit(gpa);
        for (self.accesses.items) |a| gpa.free(a.chain.path);
        self.accesses.deinit(gpa);
        for (self.aliases.items) |a| gpa.free(a.chain.path);
        self.aliases.deinit(gpa);
    }

    /// Whether the file uses `name` outside the declaration at `decl`.
    fn uses(self: *const Walked, name: []const u8, decl: [2]Ast.TokenIndex) bool {
        for (self.names.items) |n| {
            if (n.token >= decl[0] and n.token <= decl[1]) continue;
            if (std.mem.eql(u8, n.name, name)) return true;
        }
        return false;
    }
};

/// The file a string literal given to `@import` names, if `node` is such a call.
fn importedFile(gpa: std.mem.Allocator, files: *const Files, modules: []const Module, path: []const u8, tree: *const Ast, node: Ast.Node.Index) !?[]const u8 {
    switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => {},
        else => return null,
    }
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return null;
    var buf: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buf, node).?;
    if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return null;
    const literal = tree.tokenSlice(tree.nodeMainToken(params[0]));
    return importTarget(gpa, files, modules, path, literal[1 .. literal.len - 1]);
}

/// `node` as names through `.`, from a name or an `@import` of a file of the tree; null for
/// anything else.
fn chainOf(gpa: std.mem.Allocator, files: *const Files, modules: []const Module, path: []const u8, tree: *const Ast, node: Ast.Node.Index) !?Chain {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var n = unwrapGrouped(tree, node);
    var depth: usize = 0;
    while (tree.nodeTag(n) == .field_access and depth < 64) : (depth += 1) {
        const lhs, const field = tree.nodeData(n).node_and_token;
        try names.append(gpa, tree.tokenSlice(field));
        n = unwrapGrouped(tree, lhs);
    }
    const root: @FieldType(Chain, "root") = if (tree.nodeTag(n) == .identifier)
        .{ .name = tree.tokenSlice(tree.nodeMainToken(n)) }
    else if (try importedFile(gpa, files, modules, path, tree, n)) |file|
        .{ .file = file }
    else
        return null;
    std.mem.reverse([]const u8, names.items);
    return .{ .root = root, .path = try names.toOwnedSlice(gpa) };
}

fn walkFile(gpa: std.mem.Allocator, files: *const Files, modules: []const Module, path: []const u8, source: [:0]const u8) !Walked {
    var w: Walked = .{};
    errdefer w.deinit(gpa);
    var tree = try Ast.parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);
    var tests = try testOnlyRanges(gpa, &tree);
    defer tests.deinit(gpa);
    // Names are slices of `source`, which outlives the walk.
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (node == .root or inRanges(tests.items, tree.firstToken(node))) continue;
        switch (tree.nodeTag(node)) {
            .identifier => {
                const t = tree.nodeMainToken(node);
                try w.names.append(gpa, .{ .name = tree.tokenSlice(t), .token = t });
                continue;
            },
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                const chain = (try chainOf(gpa, files, modules, path, &tree, lhs)) orelse continue;
                errdefer gpa.free(chain.path);
                try w.accesses.append(gpa, .{ .chain = chain, .field = tree.tokenSlice(field) });
                continue;
            },
            else => {},
        }
        const target = (try importedFile(gpa, files, modules, path, &tree, node)) orelse continue;
        const at = tree.nodeMainToken(node);
        var import: Import = .{ .target = target, .name = null, .public = false, .decl = .{ at, at } };
        for (tree.rootDecls()) |decl| {
            const var_decl = tree.fullVarDecl(decl) orelse continue;
            if (at < tree.firstToken(decl) or at > tree.lastToken(decl)) continue;
            import.name = tree.tokenSlice(var_decl.ast.mut_token + 1);
            import.public = var_decl.visib_token != null;
            import.decl = .{ tree.firstToken(decl), tree.lastToken(decl) };
        }
        try w.imports.append(gpa, import);
    }
    for (tree.rootDecls()) |decl| {
        const var_decl = tree.fullVarDecl(decl) orelse continue;
        const init = unwrapGrouped(&tree, var_decl.ast.init_node.unwrap() orelse continue);
        if (tree.nodeTag(init) != .field_access) continue;
        const chain = (try chainOf(gpa, files, modules, path, &tree, init)) orelse continue;
        errdefer gpa.free(chain.path);
        try w.aliases.append(gpa, .{ .name = tree.tokenSlice(var_decl.ast.mut_token + 1), .public = var_decl.visib_token != null, .chain = chain });
    }
    return w;
}

/// The walks of the files of the tree, each made once, when first asked.
const Walks = struct {
    gpa: std.mem.Allocator,
    files: *const Files,
    modules: []const Module,
    map: std.StringHashMapUnmanaged(*Walked) = .empty,

    fn deinit(self: *Walks) void {
        var it = self.map.valueIterator();
        while (it.next()) |w| {
            w.*.deinit(self.gpa);
            self.gpa.destroy(w.*);
        }
        self.map.deinit(self.gpa);
    }

    fn get(self: *Walks, path: []const u8) !*Walked {
        if (self.map.get(path)) |w| return w;
        const w = try self.gpa.create(Walked);
        errdefer self.gpa.destroy(w);
        w.* = try walkFile(self.gpa, self.files, self.modules, path, self.files.get(path).?);
        errdefer w.deinit(self.gpa);
        try self.map.put(self.gpa, path, w);
        return w;
    }

    /// The file `chain`, read in the file at `from`, names: through its imports, and the `pub`
    /// imports and constants of each file it reaches; null when it names no file.
    fn resolve(self: *Walks, from: []const u8, chain: Chain, depth: usize) anyerror!?[]const u8 {
        if (depth > 16) return null;
        var file = switch (chain.root) {
            .file => |f| f,
            .name => |n| (try self.member(from, n, false, depth)) orelse return null,
        };
        for (chain.path) |m| file = (try self.member(file, m, true, depth)) orelse return null;
        return file;
    }

    /// The file the top-level constant `name` of the file at `in` names, if it is an import or a
    /// constant bound to one; only a `pub` one when it is read from another file.
    fn member(self: *Walks, in: []const u8, name: []const u8, public: bool, depth: usize) anyerror!?[]const u8 {
        const w = try self.get(in);
        for (w.imports.items) |import| {
            const n = import.name orelse continue;
            if (std.mem.eql(u8, n, name) and (import.public or !public)) return import.target;
        }
        for (w.aliases.items) |alias| {
            if (std.mem.eql(u8, alias.name, name) and (alias.public or !public)) return self.resolve(in, alias.chain, depth + 1);
        }
        return null;
    }
};

/// The files of the tree that what ships is built from: from the roots, every import outside the
/// tests, and outside what only they name (`testOnlyRanges`), whose name is used, in its file or,
/// when it is `pub`, read through `.` from a file reached that names its file: `parent.sub`, never
/// a field or an enum value of the same name.
fn reachShipped(gpa: std.mem.Allocator, walks: *Walks, reached: *std.StringHashMapUnmanaged(void)) !void {
    const files = walks.files;
    var roots: std.StringHashMapUnmanaged(void) = .empty;
    defer roots.deinit(gpa);
    for (production_roots) |root| {
        for (files.paths.items) |p| {
            if (!std.mem.eql(u8, p, root)) continue;
            try reached.put(gpa, p, {});
            try roots.put(gpa, p, {});
        }
    }
    var changed = true;
    while (changed) {
        changed = false;
        var now: std.ArrayList([]const u8) = .empty;
        defer now.deinit(gpa);
        var keys = reached.keyIterator();
        while (keys.next()) |k| try now.append(gpa, k.*);
        for (now.items) |path| {
            const w = try walks.get(path);
            for (w.imports.items) |*import| {
                if (import.followed) continue;
                const used = if (import.name) |name| blk: {
                    // A root's declarations are what it gives: `main`, or the library's exports.
                    if (roots.contains(path) and import.public) break :blk true;
                    if (w.uses(name, import.decl)) break :blk true;
                    if (!import.public) break :blk false;
                    for (now.items) |other_path| {
                        const other = try walks.get(other_path);
                        for (other.accesses.items) |access| {
                            if (!std.mem.eql(u8, access.field, name)) continue;
                            const parent = (try walks.resolve(other_path, access.chain, 0)) orelse continue;
                            if (std.mem.eql(u8, parent, path)) break :blk true;
                        }
                    }
                    break :blk false;
                } else true;
                if (!used) continue;
                import.followed = true;
                changed = true;
                try reached.put(gpa, import.target, {});
            }
        }
    }
}

/// The files of `src/`, not tests, that nothing that ships reaches, but those of
/// `unreached_quarantine`; and the rows of the quarantine that no longer hold.
fn unreachedFiles(files: *const Files, reached: *const std.StringHashMapUnmanaged(void), say: bool, report: *ShipsReport) void {
    for (files.paths.items) |path| {
        if (!std.mem.startsWith(u8, path, "src/") or isTestFile(path) or reached.contains(path)) continue;
        const quarantined = for (unreached_quarantine) |q| {
            if (std.mem.eql(u8, q.path, path)) break true;
        } else false;
        if (quarantined) continue;
        report.unreached += 1;
        if (say) std.debug.print("{s}: nothing Ravine ships imports it: import it where it is used, make it a test, or delete it\n", .{path});
    }
    var reached_it = reached.keyIterator();
    while (reached_it.next()) |path| {
        if (!std.mem.startsWith(u8, path.*, "src/")) continue;
        if (zoneOf(path.*["src/".len..]) != .tests) continue;
        report.unreached += 1;
        if (say) std.debug.print("{s}: what Ravine ships imports a tests-zone file\n", .{path.*});
    }
    for (unreached_quarantine) |q| {
        if (files.get(q.path) != null and !reached.contains(q.path)) continue;
        report.stale += 1;
        if (say) std.debug.print("{s}: listed as unreached, and it is reached or gone: remove it from unreached_quarantine\n", .{q.path});
    }
}

/// A function that takes a command: its name, how many parameters it has, and which one is the
/// command.
const CommandParam = struct { name: []const u8, params: usize, index: usize };

/// Whether the type `node` is `Command` of the helper's control protocol, behind pointers and `?`:
/// a name `command_names` holds, or `.Command` read from a name of `control.zig`.
fn isCommandType(walks: *Walks, path: []const u8, tree: *const Ast, node: Ast.Node.Index, command_names: *const Names) !bool {
    var n = unwrapGrouped(tree, node);
    var depth: usize = 0;
    while (depth < 8) : (depth += 1) {
        switch (tree.nodeTag(n)) {
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => n = unwrapGrouped(tree, tree.fullPtrType(n).?.ast.child_type),
            .optional_type => n = unwrapGrouped(tree, tree.nodeData(n).node),
            else => break,
        }
    }
    switch (tree.nodeTag(n)) {
        .identifier => return command_names.contains(tree.tokenSlice(tree.nodeMainToken(n))),
        .field_access => {
            const lhs, const field = tree.nodeData(n).node_and_token;
            if (!std.mem.eql(u8, tree.tokenSlice(field), "Command")) return false;
            const chain = (try chainOf(walks.gpa, walks.files, walks.modules, path, tree, lhs)) orelse return false;
            defer walks.gpa.free(chain.path);
            const file = (try walks.resolve(path, chain, 0)) orelse return false;
            return std.mem.eql(u8, file, control_file);
        },
        else => return false,
    }
}

/// The functions of `tree` that take a command, added to `out`.
fn commandParams(gpa: std.mem.Allocator, walks: *Walks, path: []const u8, tree: *const Ast, command_names: *const Names, out: *std.ArrayList(CommandParam)) !void {
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (node == .root or tree.nodeTag(node) != .fn_decl) continue;
        var buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buf, tree.nodeData(node).node_and_node[0]) orelse continue;
        const name_token = proto.name_token orelse continue;
        var count: usize = 0;
        var params = proto.iterate(tree);
        while (params.next()) |_| count += 1;
        params = proto.iterate(tree);
        var index: usize = 0;
        while (params.next()) |param| : (index += 1) {
            const param_type = param.type_expr orelse continue;
            if (!try isCommandType(walks, path, tree, param_type, command_names)) continue;
            try out.append(gpa, .{ .name = tree.tokenSlice(name_token), .params = count, .index = index });
        }
    }
}

/// The command a value given where a command is taken names: `.name`, or `.{ .name = ... }`.
fn commandValue(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    const n = unwrapGrouped(tree, node);
    switch (tree.nodeTag(n)) {
        .enum_literal => return std.mem.trim(u8, tree.tokenSlice(tree.nodeMainToken(n)), "@\""),
        .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma => {
            var buf: [2]Ast.Node.Index = undefined;
            const init = tree.fullStructInit(&buf, n).?;
            if (init.ast.fields.len != 1) return null;
            return std.mem.trim(u8, tree.tokenSlice(tree.firstToken(init.ast.fields[0]) - 2), "@\"");
        },
        else => return null,
    }
}

/// Adds to `sent` the commands the file at `path` sends outside its tests and what only they name
/// (`testOnlyRanges`): as a frame written out, `"{\"name\":...}"`; and, in a file that imports
/// `control.zig` or is it, as a value made as a `Command`, `control.Command{ .name = ... }` or
/// `control.Command.name`, given where a function of the file or of `control.zig` takes a
/// `Command`, or bound to a constant or a variable of that type. Any other enum value or union of
/// the same name is something else's.
fn sentIn(gpa: std.mem.Allocator, walks: *Walks, path: []const u8, source: [:0]const u8, commands: *const Names, control_params: []const CommandParam, sent: *Names) !void {
    var tree = try Ast.parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);
    var tests = try testOnlyRanges(gpa, &tree);
    defer tests.deinit(gpa);
    var it = commands.keyIterator();
    while (it.next()) |command| {
        const frame = try std.fmt.allocPrint(gpa, "{{\\\"{s}\\\":", .{command.*});
        defer gpa.free(frame);
        for (0..tree.tokens.len) |i| {
            const t: Ast.TokenIndex = @intCast(i);
            if (tree.tokenTag(t) != .string_literal or inRanges(tests.items, t)) continue;
            if (std.mem.indexOf(u8, tree.tokenSlice(t), frame) != null) try sent.put(gpa, command.*, {});
        }
    }
    // The names this file gives to `control.zig`'s `Command`.
    var command_names: Names = .empty;
    defer command_names.deinit(gpa);
    const is_control = std.mem.eql(u8, path, control_file);
    if (is_control) try command_names.put(gpa, "Command", {});
    const w = try walks.get(path);
    var imports_control = is_control;
    for (w.imports.items) |import| {
        if (std.mem.eql(u8, import.target, control_file)) imports_control = true;
    }
    for (w.aliases.items) |alias| {
        const file = (try walks.resolve(path, alias.chain, 0)) orelse {
            // `const Command = control.Command;`: the chain up to its last name is the file.
            if (alias.chain.path.len == 0 or !std.mem.eql(u8, alias.chain.path[alias.chain.path.len - 1], "Command")) continue;
            const parent: Chain = .{ .root = alias.chain.root, .path = alias.chain.path[0 .. alias.chain.path.len - 1] };
            const parent_file = (try walks.resolve(path, parent, 0)) orelse continue;
            if (std.mem.eql(u8, parent_file, control_file)) try command_names.put(gpa, alias.name, {});
            continue;
        };
        if (std.mem.eql(u8, file, control_file)) imports_control = true;
    }
    if (!imports_control) return;
    var params: std.ArrayList(CommandParam) = .empty;
    defer params.deinit(gpa);
    try params.appendSlice(gpa, control_params);
    if (!is_control) try commandParams(gpa, walks, path, &tree, &command_names, &params);
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (node == .root or inRanges(tests.items, tree.nodeMainToken(node))) continue;
        switch (tree.nodeTag(node)) {
            // `control.Command{ .name = ... }`.
            .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => {
                var buf: [2]Ast.Node.Index = undefined;
                const init = tree.fullStructInit(&buf, node).?;
                const type_expr = init.ast.type_expr.unwrap() orelse continue;
                if (init.ast.fields.len != 1 or !try isCommandType(walks, path, &tree, type_expr, &command_names)) continue;
                try putCommand(gpa, commands, sent, std.mem.trim(u8, tree.tokenSlice(tree.firstToken(init.ast.fields[0]) - 2), "@\""));
            },
            // `control.Command.name`.
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                if (!try isCommandType(walks, path, &tree, lhs, &command_names)) continue;
                try putCommand(gpa, commands, sent, std.mem.trim(u8, tree.tokenSlice(field), "@\""));
            },
            // `const cmd: control.Command = .name;`.
            .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
                const v = tree.fullVarDecl(node).?;
                const type_node = v.ast.type_node.unwrap() orelse continue;
                const init = v.ast.init_node.unwrap() orelse continue;
                if (!try isCommandType(walks, path, &tree, type_node, &command_names)) continue;
                if (commandValue(&tree, init)) |name| try putCommand(gpa, commands, sent, name);
            },
            // `client.send(.name)`, `ask(client, id, .{ .name = ... })`.
            .call_one, .call_one_comma, .call, .call_comma => {
                var buf: [1]Ast.Node.Index = undefined;
                const call = tree.fullCall(&buf, node).?;
                const callee = unwrapGrouped(&tree, call.ast.fn_expr);
                const callee_name = switch (tree.nodeTag(callee)) {
                    .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
                    .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
                    else => continue,
                };
                for (params.items) |p| {
                    if (!std.mem.eql(u8, p.name, callee_name)) continue;
                    // Called through an instance, the first parameter is the instance.
                    const offset: usize = if (call.ast.params.len + 1 == p.params) 1 else if (call.ast.params.len == p.params) 0 else continue;
                    if (p.index < offset) continue;
                    if (commandValue(&tree, call.ast.params[p.index - offset])) |name| try putCommand(gpa, commands, sent, name);
                }
            },
            else => {},
        }
    }
}

/// Adds `name` to `sent` when it is a command.
fn putCommand(gpa: std.mem.Allocator, commands: *const Names, sent: *Names, name: []const u8) !void {
    if (commands.getKey(name)) |key| try sent.put(gpa, key, {});
}

/// The commands of `control.Command` that no file that ships sends, but those of
/// `unsent_quarantine`; and the rows of the quarantine that no longer hold.
fn unsentCommands(gpa: std.mem.Allocator, walks: *Walks, files: *const Files, reached: *const std.StringHashMapUnmanaged(void), say: bool, report: *ShipsReport) !void {
    const control = files.get(control_file) orelse {
        report.unsent += 1;
        if (say) std.debug.print("{s}: not found: the check of the helper's commands reads Command there\n", .{control_file});
        return;
    };
    var commands: Names = .empty;
    defer freeNames(gpa, &commands);
    try collectUnionFields(gpa, control, "Command", &commands);
    if (commands.count() == 0) {
        report.unsent += 1;
        if (say) std.debug.print("{s}: declares no Command union\n", .{control_file});
        return;
    }
    // The functions of `control.zig` that take a command: `Client.send`.
    var control_params: std.ArrayList(CommandParam) = .empty;
    defer control_params.deinit(gpa);
    var control_tree = try Ast.parse(gpa, control, .{ .mode = .zig });
    defer control_tree.deinit(gpa);
    var command_names: Names = .empty;
    defer command_names.deinit(gpa);
    try command_names.put(gpa, "Command", {});
    try commandParams(gpa, walks, control_file, &control_tree, &command_names, &control_params);
    var sent: Names = .empty;
    defer sent.deinit(gpa);
    for (files.paths.items, files.sources.items) |path, source| {
        if (!reached.contains(path) or isTestFile(path)) continue;
        try sentIn(gpa, walks, path, source, &commands, control_params.items, &sent);
    }
    var it = commands.keyIterator();
    while (it.next()) |command| {
        const name = command.*;
        const quarantined = for (unsent_quarantine) |q| {
            if (std.mem.eql(u8, q.name, name)) break true;
        } else false;
        const is_sent = sent.contains(name);
        if (is_sent and quarantined) {
            report.stale += 1;
            if (say) std.debug.print("{s}: Command.{s} is sent: remove it from unsent_quarantine\n", .{ control_file, name });
        } else if (!is_sent and !quarantined) {
            report.unsent += 1;
            if (say) std.debug.print("{s}: nothing Ravine ships sends Command.{s}: send it where it is needed, or remove it and its handlers\n", .{ control_file, name });
        }
    }
    for (unsent_quarantine) |q| {
        if (commands.contains(q.name)) continue;
        report.stale += 1;
        if (say) std.debug.print("{s}: Command.{s} is listed as unsent and is gone: remove it from unsent_quarantine\n", .{ control_file, q.name });
    }
}

/// The checks of what ships over the tree: `rules` says which run, all of them for the real tree
/// and one for a planted tree.
pub fn checkShipped(gpa: std.mem.Allocator, files: *const Files, rules: std.EnumSet(TreeRule), say: bool) !ShipsReport {
    var report: ShipsReport = .{};
    var modules: std.ArrayList(Module) = .empty;
    defer {
        for (modules.items) |*m| m.deinit(gpa);
        modules.deinit(gpa);
    }
    if (files.get("build.zig")) |build| {
        var build_tree = try Ast.parse(gpa, build, .{ .mode = .zig });
        defer build_tree.deinit(gpa);
        try modulesOf(gpa, &build_tree, &modules);
    }
    var walks: Walks = .{ .gpa = gpa, .files = files, .modules = modules.items };
    defer walks.deinit();
    var reached: std.StringHashMapUnmanaged(void) = .empty;
    defer reached.deinit(gpa);
    try reachShipped(gpa, &walks, &reached);
    if (rules.contains(.unreached_prod_file)) unreachedFiles(files, &reached, say, &report);
    if (rules.contains(.uncalled_control_command)) try unsentCommands(gpa, &walks, files, &reached, say, &report);
    return report;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) {
        std.debug.print("usage: source-check <src dir> <engine dir> <planted dir>\n", .{});
        std.process.exit(2);
    }
    const report = try run(init.gpa, init.io, args[1], args[2], args[3]);
    const missing = rulesWithoutPlant(&report);
    const z = report.zone_files;
    std.debug.print("source check: {d} files of src ({d} core, {d} protocol, {d} loop, {d} recorder, {d} drivers, {d} client, {d} appcore, {d} command, {d} receipts, {d} io, {d} helper, {d} program, {d} tests), {d} refused forms; {d} planted files, {d} missed; {d} rules without a planted file\n", .{
        report.src_files,     z.get(.core),          z.get(.protocol), z.get(.loop),    z.get(.recorder),
        z.get(.drivers),      z.get(.client),        z.get(.appcore),  z.get(.command), z.get(.receipts),
        z.get(.io),           z.get(.helper),        z.get(.program),  z.get(.tests),   report.src_findings,
        report.planted_count, report.planted_missed, missing,
    });
    const t = report.tests;
    std.debug.print("every check runs: {d} modules, {d} run their tests, {d} of them reaching none; {d} files hold tests, {d} that nothing runs; {d} skips not listed; {d} tests inside a container; {d} links; {d} tests behind a comment outside src\n", .{
        t.modules, t.test_roots, t.empty_roots, t.test_files, t.orphans, t.unlisted_skips, t.nested_tests, t.links, t.commented_tests,
    });
    const ships = report.ships;
    std.debug.print("what ships: {d} files of src nothing ships imports, {d} commands nothing sends, {d} rows of a quarantine that no longer hold\n", .{ ships.unreached, ships.unsent, ships.stale });
    if (report.src_files == 0 or report.src_findings != 0 or report.quarantine_stale != 0 or report.planted_missed != 0 or missing != 0 or t.failed() or ships.failed()) {
        std.process.exit(1);
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const paths = @import("paths");

fn findingsOf(path: []const u8, source: [:0]const u8) !std.ArrayList(Finding) {
    var findings: std.ArrayList(Finding) = .empty;
    try checkSource(testing.allocator, path, source, &findings);
    return findings;
}

test "the tree passes, every planted file is refused for its rule in every zone, and every test runs" {
    const report = try run(testing.allocator, testing.io, paths.src_dir, paths.engine_dir, paths.planted_dir);
    try testing.expect(report.src_files > 0);
    for (std.enums.values(Zone)) |zone| try testing.expect(report.zone_files.get(zone) > 0);
    try testing.expectEqual(@as(usize, 0), report.src_findings);
    try testing.expectEqual(@as(usize, 0), report.quarantine_stale);
    try testing.expectEqual(@as(usize, 0), report.planted_missed);
    try testing.expectEqual(@as(usize, 0), rulesWithoutPlant(&report));
    try testing.expect(report.tests.test_roots > 0 and report.tests.test_files > 0);
    try testing.expect(!report.tests.failed());
    try testing.expect(!report.ships.failed());
}

test "words in comments and strings are not code, and allowed forms pass" {
    var findings = try findingsOf("state.zig",
        \\//! A `switch` with `else`, `catch unreachable` and std.debug.print in a comment.
        \\const std = @import("std");
        \\const api = @import("../protocol/api.zig");
        \\const ids = @import("ids.zig");
        \\const words = "catch unreachable; else => TODO";
        \\const E = enum { a, b };
        \\fn f(e: E) u8 {
        \\    return switch (e) {
        \\        .a => 1,
        \\        .b => 2,
        \\    };
        \\}
        \\fn g(x: error{A}!u8) error{B}!u8 {
        \\    return x catch |err| switch (err) {
        \\        error.A => error.B,
        \\    };
        \\}
        \\fn h(a: E, b: E, r: *const Row) bool {
        \\    return a == b and r.id == r.other;
        \\}
        \\fn k(in: *const Input) void {
        \\    const copy = in.*;
        \\    _ = copy;
        \\    std.debug.assert(true);
        \\}
        \\test "tests are not read" {
        \\    _ = 1 +% 1;
        \\    const x: u8 = @intCast(@as(u16, 1));
        \\    _ = x;
        \\}
        \\
    );
    defer findings.deinit(testing.allocator);
    for (findings.items) |f| std.debug.print("unexpected: {s} at {d}\n", .{ @tagName(f.rule), f.line });
    try testing.expectEqual(@as(usize, 0), findings.items.len);
}

test "the forms close to a refused one, and not refused, pass" {
    var findings = try findingsOf("state.zig",
        \\const std = @import("std");
        \\const zstd = std;
        \\const Row = struct { id: u64, on: bool };
        \\const E = enum { a, b };
        \\fn find(rows: []Row, id: u64) ?*Row {
        \\    for (rows) |*r| {
        \\        if (r.id == id) return r;
        \\    }
        \\    return null;
        \\}
        \\// A missing row said in an `else`, and a row looked for with more to do after it.
        \\fn stop(rows: []Row, id: u64) void {
        \\    if (find(rows, id)) |row| {
        \\        row.on = false;
        \\    } else {
        \\        // Gone since: nothing to stop.
        \\    }
        \\}
        \\fn mark(rows: []Row, id: u64) u8 {
        \\    if (find(rows, id)) |row| row.on = true;
        \\    return 1;
        \\}
        \\// A missing row that is a failure, and a value compared with null to say so.
        \\fn need(rows: []Row, id: u64) error{Missing}!void {
        \\    if (find(rows, id) == null) return error.Missing;
        \\}
        \\fn present(rows: []Row, id: u64) bool {
        \\    return find(rows, id) != null;
        \\}
        \\// A name looked up among the tags is no comparison with one of them.
        \\fn named(name: []const u8) ?E {
        \\    inline for (@typeInfo(E).@"enum".field_names) |field| {
        \\        if (std.mem.eql(u8, name, field)) return @field(E, field);
        \\    }
        \\    return null;
        \\}
        \\fn same(a: E, name: []const u8) bool {
        \\    return std.mem.eql(u8, @tagName(a), name);
        \\}
        \\// Bytes wiped, and a check that stops on a broken assumption.
        \\fn wipe(x: *u64) void {
        \\    std.crypto.secureZero(u8, std.mem.asBytes(x));
        \\    zstd.debug.assert(x.* == 0);
        \\}
        \\// A field of a value named at compile time, and a text that starts with another.
        \\fn flag(r: Row, comptime f: []const u8) bool {
        \\    return @field(r, f);
        \\}
        \\fn prefixed(name: []const u8) bool {
        \\    return std.mem.startsWith(u8, name, "a");
        \\}
        \\const Plain = union { a: u8, b: u16 };
        \\const Pair = extern struct { a: u32, b: u32 };
        \\// A text searched, counted and ordered that is no tag's name; a tag's name measured
        \\// and not compared; the largest of a vector; a failure named and switched on.
        \\fn searched(text: []const u8) bool {
        \\    return std.mem.find(u8, text, "a") != null and std.mem.count(u8, text, "b") == 1 and std.mem.lessThan(u8, text, "c");
        \\}
        \\fn width(a: E) usize {
        \\    return @tagName(a).len + 1;
        \\}
        \\fn largest(v: @Vector(4, u8)) u8 {
        \\    return @reduce(.Max, v);
        \\}
        \\fn parsed(s: []const u8) error{Bad}!u32 {
        \\    return std.fmt.parseInt(u32, s, 10) catch |err| switch (err) {
        \\        error.Overflow, error.InvalidCharacter => error.Bad,
        \\    };
        \\}
        \\fn one(s: []const u8) error{Bad}!u32 {
        \\    const n = std.fmt.parseInt(u32, s, 10) catch |err| switch (err) {
        \\        error.Overflow, error.InvalidCharacter => return error.Bad,
        \\    };
        \\    return n + @as(u32, 1);
        \\}
        \\
    );
    defer findings.deinit(testing.allocator);
    for (findings.items) |f| std.debug.print("unexpected: {s} at {d}\n", .{ @tagName(f.rule), f.line });
    try testing.expectEqual(@as(usize, 0), findings.items.len);
}

test "std under another name, and a part of it through @field, are std" {
    var findings = try findingsIn(.loop, "loop/x.zig",
        \\const zstd = @import("std");
        \\const again = zstd;
        \\fn f(path: [:0]const u8) void {
        \\    again.posix.unlink(path) catch |err| switch (err) {
        \\        else => {},
        \\    };
        \\    _ = @field(again, "Thread");
        \\    @field(zstd, "debug").print("x", .{});
        \\}
        \\
    );
    defer findings.deinit(testing.allocator);
    var direct: usize = 0;
    for (findings.items) |f| {
        if (f.rule == .direct_os_call) direct += 1;
    }
    // `posix` and `Thread`; `debug.print` is a rule of the core, the protocol and the command.
    try testing.expectEqual(@as(usize, 2), direct);

    // What only makes a path or writes to memory, under any name of std and through `@field`.
    var allowed = try findingsIn(.loop, "loop/x.zig",
        \\const zstd = @import("std");
        \\fn parts(buf: []u8) void {
        \\    _ = zstd.fs.path.basename("a/b");
        \\    _ = @field(zstd, "fs").path.basename("a/b");
        \\    var w: zstd.Io.Writer = .fixed(buf);
        \\    _ = &w;
        \\}
        \\
    );
    defer allowed.deinit(testing.allocator);
    for (allowed.items) |f| std.debug.print("unexpected: {s} at {d}\n", .{ @tagName(f.rule), f.line });
    try testing.expectEqual(@as(usize, 0), allowed.items.len);
}

test "a comparison with a constant is not a tag comparison" {
    var findings = try findingsOf("core.zig",
        \\const Limits = struct {
        \\    pub const max = 64;
        \\};
        \\const State = enum { running, paused };
        \\fn full(n: usize, limits: Limits) bool {
        \\    _ = limits;
        \\    return n == Limits.max and n != std.math.maxInt(u8);
        \\}
        \\const std = @import("std");
        \\
    );
    defer findings.deinit(testing.allocator);
    for (findings.items) |f| std.debug.print("unexpected: {s} at {d}\n", .{ @tagName(f.rule), f.line });
    try testing.expectEqual(@as(usize, 0), findings.items.len);
}

test "the exempt files are exempt by their path under the core, and only for what they do" {
    const source =
        \\fn f(x: u16) u8 {
        \\    return @intCast(x +% 1);
        \\}
        \\
    ;
    var in_checked = try findingsOf("checked.zig", source);
    defer in_checked.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), in_checked.items.len);
    var nested = try findingsOf("sub/checked.zig", source);
    defer nested.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), nested.items.len);

    const builds =
        \\fn f() Input {
        \\    return .{ .seal = .validated, .body = undefined };
        \\}
        \\
    ;
    var in_input = try findingsOf("input.zig", builds);
    defer in_input.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), in_input.items.len);
    var outside = try findingsOf("sub/input.zig", builds);
    defer outside.deinit(testing.allocator);
    try testing.expectEqual(Rule.input_built_outside, outside.items[0].rule);
}

test "imports stay in the core, but for the protocol" {
    const gpa = testing.allocator;
    try testing.expect(try allowedImport(gpa, "core.zig", "ids.zig"));
    try testing.expect(try allowedImport(gpa, "core.zig", "../protocol/api.zig"));
    try testing.expect(try allowedImport(gpa, "sub/x.zig", "../ids.zig"));
    try testing.expect(try allowedImport(gpa, "sub/x.zig", "../../protocol/api.zig"));
    try testing.expect(try allowedImport(gpa, "core.zig", "sub/x.zig"));
    try testing.expect(!try allowedImport(gpa, "core.zig", "../loop/net.zig"));
    try testing.expect(!try allowedImport(gpa, "core.zig", "../protocol/../loop/net.zig"));
    try testing.expect(!try allowedImport(gpa, "sub/x.zig", "../../loop/net.zig"));
    try testing.expect(!try allowedImport(gpa, "core.zig", "/etc/x.zig"));
    try testing.expect(!try allowedImport(gpa, "core.zig", "../../engine.zig"));
}

fn findingsIn(zone: Zone, path: []const u8, source: [:0]const u8) !std.ArrayList(Finding) {
    var findings: std.ArrayList(Finding) = .empty;
    try checkSourceIn(testing.allocator, zone, path, source, &findings);
    return findings;
}

fn rulesOf(findings: []const Finding) std.EnumSet(Rule) {
    var set: std.EnumSet(Rule) = .empty;
    for (findings) |f| set.insert(f.rule);
    return set;
}

test "an assignment through an optional is read, never a stop of the check" {
    // The `.?` is refused, and nothing else: the `Input` beside it is not taken as changed.
    var findings = try findingsOf("core.zig",
        \\const Row = struct { y: u8 };
        \\fn f(x: ?*Row, in: *const Input) void {
        \\    x.?.y = 1;
        \\    _ = in;
        \\}
        \\
    );
    defer findings.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), findings.items.len);
    try testing.expectEqual(Rule.unchecked_unwrap, findings.items[0].rule);
}

test "the helper is held to its list" {
    const source =
        \\const std = @import("std");
        \\const State = enum { a, b };
        \\fn f(s: State, x: error{A}!u8) u8 {
        \\    std.debug.print("{d}", .{x catch unreachable});
        \\    std.log.info("x", .{});
        \\    if (s == .a) @panic("a");
        \\    if (std.meta.eql(s, .b)) unreachable;
        \\    _ = std.posix.getpid();
        \\    return switch (s) {
        \\        else => 1,
        \\    };
        \\}
        \\fn g(at: ?usize) usize {
        \\    return at.?;
        \\}
        \\
    ;
    var findings = try findingsIn(.helper, "helper/x.zig", source);
    defer findings.deinit(testing.allocator);
    const found = rulesOf(findings.items);
    for ([_]Rule{ .print_or_log, .tag_comparison, .panic, .meta_eql, .bare_unreachable, .catch_unreachable, .unchecked_unwrap }) |rule| {
        testing.expect(found.contains(rule)) catch |err| {
            std.debug.print("the helper let through {s}\n", .{@tagName(rule)});
            return err;
        };
    }
    // Each line is a print, a stop or a comparison under a name the check must follow.
    const Case = struct { rule: Rule, source: [:0]const u8 };
    const aliased = [_]Case{
        .{ .rule = .print_or_log, .source = "const std = @import(\"std\");\nconst d = std.debug;\nfn f() void {\n    d.print(\"x\", .{});\n}\n" },
        .{ .rule = .print_or_log, .source = "const std = @import(\"std\");\nconst d = std.debug;\nconst e = d;\nfn f() void {\n    @field(e, \"print\")(\"x\", .{});\n}\n" },
        .{ .rule = .print_or_log, .source = "const std = @import(\"std\");\nfn f() void {\n    _ = std.Io.File.stderr();\n}\n" },
        .{ .rule = .print_or_log, .source = "const std = @import(\"std\");\nfn f(io: std.Io) void {\n    _ = io.lockStderr(&.{}, null);\n}\n" },
        .{ .rule = .panic, .source = "const std = @import(\"std\");\nconst d = std.debug;\nfn f() void {\n    d.panic(\"x\", .{});\n}\n" },
        .{ .rule = .panic, .source = "const std = @import(\"std\");\nfn f() void {\n    std.debug.defaultPanic(\"x\", null);\n}\n" },
        .{ .rule = .meta_eql, .source = "const std = @import(\"std\");\nconst inspect = std.meta;\nfn f(a: u8) bool {\n    return inspect.eql(a, 1);\n}\n" },
        .{ .rule = .meta_eql, .source = "const std = @import(\"std\");\nfn f(a: u8) bool {\n    return @field(std.meta, \"e\" ++ \"ql\")(a, 1);\n}\n" },
    };
    for (aliased) |case| {
        var case_findings = try findingsIn(.helper, "helper/x.zig", case.source);
        defer case_findings.deinit(testing.allocator);
        testing.expect(rulesOf(case_findings.items).contains(case.rule)) catch |err| {
            std.debug.print("the helper let through {s}:\n{s}\n", .{ @tagName(case.rule), case.source });
            return err;
        };
    }
    // A name for `std.debug` in one function is not a parameter of the same name in another.
    var scoped = try findingsIn(.helper, "helper/x.zig",
        \\const std = @import("std");
        \\fn f() void {
        \\    const d = std.debug;
        \\    d.assert(true);
        \\}
        \\fn g(d: Printer) void {
        \\    d.print("x", .{});
        \\}
        \\
    );
    defer scoped.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), scoped.items.len);
    // The helper may reach the system, and an `else` prong is the core's rule.
    try testing.expect(!found.contains(.direct_os_call) and !found.contains(.io_import) and !found.contains(.else_prong));
    try testing.expectEqual(Zone.helper, zoneOf("helper/agent.zig"));
    try testing.expectEqual(Zone.appcore, zoneOf("appcore/presenter.zig"));
}

test "the core and the protocol reach only the listed parts of std" {
    const allowed =
        \\const std = @import("std");
        \\const zstd = std;
        \\const mem = std.mem;
        \\const Sha256 = std.crypto.hash.sha2.Sha256;
        \\const testing = std.testing;
        \\fn f(a: []const u8, b: []const u8, x: *u64) bool {
        \\    std.debug.assert(a.len < std.math.maxInt(u32));
        \\    zstd.crypto.secureZero(u8, std.mem.asBytes(x));
        \\    _ = @field(std, "fmt").bufPrint;
        \\    _ = std.ascii.isDigit(a[0]) and std.enums.values(enum { a }).len == 1;
        \\    return mem.eql(u8, a, b) and @field(std, "debug").assert == std.debug.assert;
        \\}
        \\test "only tests name testing" {
        \\    try testing.expect(true);
        \\    const s = std;
        \\    _ = s;
        \\}
        \\// A parameter named as a test's name for `std` is not `std`; another file's declarations
        \\// may be read by a name built at compile time: it shows only what it makes `pub`.
        \\fn g(s: []const u8) usize {
        \\    return s.len + @field(ids, "x" ++ "y");
        \\}
        \\const ids = @import("ids.zig");
        \\
    ;
    for ([_]Zone{ .core, .protocol }) |zone| {
        var findings = try findingsIn(zone, plantedPath(zone), allowed);
        defer findings.deinit(testing.allocator);
        for (findings.items) |f| std.debug.print("unexpected in {s}: {s} at {d}\n", .{ @tagName(zone), @tagName(f.rule), f.line });
        try testing.expectEqual(@as(usize, 0), findings.items.len);
    }

    // Each line is one way to reach past the list.
    const refused = [_][:0]const u8{
        "const std = @import(\"std\");\nconst J = std.json.Value;\n",
        "const std = @import(\"std\");\nconst d = std.debug;\n",
        "const std = @import(\"std\");\nconst p = std.debug.print;\n",
        "const std = @import(\"std\");\nconst T = std.crypto.tls;\n",
        "const std = @import(\"std\");\nconst P = @field(std, \"deb\" ++ \"ug\");\n",
        "const std = @import(\"std\");\nconst S = @TypeOf(std);\n",
        "const std = @import(\"std\");\nconst S = .{std};\n",
        "const zstd = @import(\"std\");\nconst again = zstd;\nconst J = again.json;\n",
        "const J = @import(\"std\").json;\n",
        "const S = @TypeOf(@import(\"std\"));\n",
        "const std = @import(\"std\");\nconst t = std.testing;\nfn f() void {\n    _ = t.allocator;\n}\n",
        "const std = @import(\"std\");\npub const t = std.testing;\n",
        "pub const std = @import(\"std\");\n",
        "const std = @import(\"std\");\npub const mem = std.mem;\n",
        "const std = @import(\"std\");\npub const eql = @field(std, \"mem\").eql;\n",
        "const S = struct {\n    const s = @import(\"std\");\n};\n",
        "fn f() void {\n    const s = @import(\"std\");\n    _ = s;\n}\n",
        "const std = @import(\"std\");\nfn f() void {\n    const s = std;\n    _ = s.json;\n}\n",
        "const std = @import(\"std\");\nconst J = @This().std.json;\n",
        "const std = @import(\"std\");\nconst Self = @This();\nconst J = Self.std.json;\n",
        "const std = @import(\"std\");\nconst J = @field(@This(), \"st\" ++ \"d\").json;\n",
        "const std = @import(\"std\");\nconst Self = @This();\nconst J = @field(Self, \"st\" ++ \"d\").json;\n",
        "const std = @import(\"std\");\nconst me = @import(\"planted.zig\");\nconst J = @field(me, \"st\" ++ \"d\").json;\n",
    };
    for (refused) |source| {
        for ([_]Zone{ .core, .protocol }) |zone| {
            var findings = try findingsIn(zone, plantedPath(zone), source);
            defer findings.deinit(testing.allocator);
            testing.expect(rulesOf(findings.items).contains(.std_unlisted)) catch |err| {
                std.debug.print("not refused in {s}:\n{s}\n", .{ @tagName(zone), source });
                return err;
            };
        }
    }

    // Elsewhere, `std` is held only to the rules of the place.
    var loop = try findingsIn(.loop, "loop/x.zig", refused[0]);
    defer loop.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), loop.items.len);
}

test "valid Zig close to a name for std passes" {
    // A field named as the file's name for `std`, on a value that is not the file.
    var field = try findingsIn(.core, "planted.zig",
        \\const s = @import("std");
        \\const Pair = struct { s: u8 };
        \\fn f(p: Pair) bool {
        \\    return p.s == 1 and s.mem.eql(u8, "a", "a");
        \\}
        \\
    );
    defer field.deinit(testing.allocator);
    for (field.items) |f| std.debug.print("unexpected: {s} at {d}\n", .{ @tagName(f.rule), f.line });
    try testing.expectEqual(@as(usize, 0), field.items.len);

    // A name for `std.debug` in one branch is not the same name in the other.
    var branch = try findingsIn(.helper, "helper/x.zig",
        \\const std = @import("std");
        \\fn f(ok: bool, p: Printer) void {
        \\    if (ok) {
        \\        const d = std.debug;
        \\        d.assert(true);
        \\    } else {
        \\        const d = p;
        \\        d.print("x", .{});
        \\    }
        \\}
        \\
    );
    defer branch.deinit(testing.allocator);
    for (branch.items) |f| std.debug.print("unexpected: {s} at {d}\n", .{ @tagName(f.rule), f.line });
    try testing.expectEqual(@as(usize, 0), branch.items.len);

    // A container's name for `std` is not a parameter of the same name outside it.
    var nested = try findingsIn(.loop, "loop/x.zig",
        \\const S = struct {
        \\    const loop = @import("std");
        \\};
        \\fn f(loop: Runner) void {
        \\    loop.posix.run();
        \\}
        \\
    );
    defer nested.deinit(testing.allocator);
    for (nested.items) |f| std.debug.print("unexpected: {s} at {d}\n", .{ @tagName(f.rule), f.line });
    try testing.expectEqual(@as(usize, 0), nested.items.len);

    // A local named `io_file` is no name for `std.Io.File`.
    var local = try findingsIn(.helper, "helper/x.zig",
        \\const std = @import("std");
        \\fn f(io_file: Sink) void {
        \\    io_file.stderr();
        \\}
        \\
    );
    defer local.deinit(testing.allocator);
    for (local.items) |f| std.debug.print("unexpected: {s} at {d}\n", .{ @tagName(f.rule), f.line });
    try testing.expectEqual(@as(usize, 0), local.items.len);

    // Written `@"..."`, a union `Event` is `Event`: what changes a client's view by hand is found.
    var event = try findingsIn(.client, "client/x.zig",
        \\const @"Ev\x65nt" = union(enum) { ready: u8 };
        \\fn f(e: Event) void {
        \\    switch (e) {
        \\        .ready => {},
        \\    }
        \\}
        \\
    );
    defer event.deinit(testing.allocator);
    try testing.expect(rulesOf(event.items).contains(.projection_mutation));

    // Written `@"..."`, escapes and all, a name is the same name, both ways. `zig fmt`, which
    // `check-source` runs, writes these without quotes, so they are tested here and not planted.
    const Case = struct { rule: Rule, source: [:0]const u8 };
    for ([_]Case{
        .{ .rule = .std_unlisted, .source = "const @\"s\" = @import(\"std\");\nconst J = s.json;\n" },
        .{ .rule = .std_unlisted, .source = "const s = @import(\"std\");\nconst J = @\"s\".json;\n" },
        .{ .rule = .std_unlisted, .source = "const std = @import(\"std\");\nconst J = std.@\"js\\x6fn\";\n" },
        .{ .rule = .unchecked_shift, .source = "const std = @import(\"std\");\nconst M = std.@\"math\";\nfn f(x: u64, n: i8) u64 {\n    return M.shr(u64, x, n);\n}\n" },
        .{ .rule = .meta_eql, .source = "const std = @import(\"std\");\nconst M = std.@\"meta\";\nfn f(a: u8) bool {\n    return M.eql(a, 1);\n}\n" },
    }) |case| {
        var quoted = try findingsIn(.core, "planted.zig", case.source);
        defer quoted.deinit(testing.allocator);
        testing.expect(rulesOf(quoted.items).contains(case.rule)) catch |err| {
            std.debug.print("not refused for {s}:\n{s}\n", .{ @tagName(case.rule), case.source });
            return err;
        };
    }
}

test "the core takes an optional as present and shifts at run time only in checked.zig" {
    const source =
        \\pub fn f(at: ?usize, x: *u64, n: u6) u64 {
        \\    x.* <<= 1;
        \\    return (@as(u64, at.?) << n) + (1 << 4) + std.math.shl(u64, 1, n);
        \\}
        \\const std = @import("std");
        \\
    ;
    var core = try findingsOf("core.zig", source);
    defer core.deinit(testing.allocator);
    var unwraps: usize = 0;
    var shifts: usize = 0;
    for (core.items) |f| switch (f.rule) {
        .unchecked_unwrap => unwraps += 1,
        .unchecked_shift => shifts += 1,
        else => {},
    };
    // `<<=`, `<<` on a value, and `std.math.shl`; `1 << 4` is a constant.
    try testing.expectEqual(@as(usize, 1), unwraps);
    try testing.expectEqual(@as(usize, 3), shifts);

    // `std.math.shr`, and `std.math` under another name or through `@field`.
    for ([_][:0]const u8{
        "const std = @import(\"std\");\nfn f(x: u64, n: i8) u64 {\n    return std.math.shr(u64, x, n);\n}\n",
        "const std = @import(\"std\");\nconst m = std.math;\nfn f(x: u64, n: u8) u64 {\n    return m.shl(u64, x, n);\n}\n",
        "const std = @import(\"std\");\nfn f(x: u64, n: u8) u64 {\n    return @field(std.math, \"sh\" ++ \"l\")(u64, x, n);\n}\n",
    }) |shift| {
        var found = try findingsOf("core.zig", shift);
        defer found.deinit(testing.allocator);
        testing.expect(rulesOf(found.items).contains(.unchecked_shift)) catch |err| {
            std.debug.print("not refused:\n{s}\n", .{shift});
            return err;
        };
    }

    var in_checked = try findingsOf("checked.zig", source);
    defer in_checked.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), in_checked.items.len);

    // The shift is the core's rule alone; the helper refuses `.?` too.
    for ([_]Zone{ .protocol, .loop, .helper, .command }) |zone| {
        var other = try findingsIn(zone, plantedPath(zone), source);
        defer other.deinit(testing.allocator);
        const found = rulesOf(other.items);
        try testing.expect(!found.contains(.unchecked_shift));
        try testing.expectEqual(zone == .helper, found.contains(.unchecked_unwrap));
    }
}

test "the core and the protocol never import what writes record lines" {
    const gpa = testing.allocator;
    for ([_][2][]const u8{
        .{ "core/x.zig", "recorder" },
        .{ "core/x.zig", "engine" },
        .{ "core/x.zig", "../recorder/segment.zig" },
        .{ "core/sub/x.zig", "../../loop/recording.zig" },
        .{ "core/x.zig", "../receipts/export.zig" },
        .{ "core/x.zig", "../main_engine.zig" },
        .{ "core/x.zig", "../core/../recorder/recorder.zig" },
        .{ "core/x.zig", "../../x.zig" },
        .{ "core/x.zig", "/etc/x.zig" },
        .{ "protocol/api.zig", "../io/io.zig" },
    }) |leaves| try testing.expect(try leavesCoreAndProtocol(gpa, leaves[0], leaves[1]));
    for ([_][2][]const u8{
        .{ "core/x.zig", "ids.zig" },
        .{ "core/x.zig", "recorder/../ids.zig" },
        .{ "core/x.zig", "../protocol/api.zig" },
        .{ "protocol/api.zig", "../core/ids.zig" },
        .{ "protocol/api.zig", "build_options" },
    }) |stays| try testing.expect(!try leavesCoreAndProtocol(gpa, stays[0], stays[1]));

    const source = "const recorder = @import(\"recorder\");\n";
    for ([_]Zone{ .core, .protocol }) |zone| {
        var findings = try findingsIn(zone, plantedPath(zone), source);
        defer findings.deinit(testing.allocator);
        try testing.expect(rulesOf(findings.items).contains(.record_line_import));
    }
    // The loop writes record lines: importing the recorder is its work.
    var loop = try findingsIn(.loop, "loop/x.zig", source);
    defer loop.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), loop.items.len);

    // The protocol imports its own files, the core's and the build's options, and nothing else:
    // what it imports, the core reaches.
    var bridge = try findingsIn(.protocol, "protocol/api.zig", "const io = @import(\"../io/io.zig\");\n");
    defer bridge.deinit(testing.allocator);
    try testing.expect(rulesOf(bridge.items).contains(.foreign_import));
    var own = try findingsIn(.protocol, "protocol/api.zig", "const ids = @import(\"../core/ids.zig\");\nconst options = @import(\"build_options\");\n");
    defer own.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), own.items.len);
}

test "the module of the core and the protocol imports no module" {
    const gpa = testing.allocator;
    var files: Files = .{};
    defer files.deinit(gpa);
    try smallTree(&files, &.{});
    try testing.expectEqual(@as(usize, 0), (try checkTree(gpa, &files, false)).build_problems);
    gpa.free(files.sources.items[0]);
    files.sources.items[0] = try gpa.dupeSentinel(u8,
        \\const modules = [_]Mod{
        \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{"recorder"} },
        \\    .{ .name = "suite", .root = "test/suite.zig", .imports = &.{"engine"} },
        \\};
        \\fn engineModule(b: *Build) *Module {
        \\    return b.createModule(.{ .root_source_file = b.path("src/engine.zig") });
        \\}
        \\
    , 0);
    const report = try checkTree(gpa, &files, false);
    try testing.expectEqual(@as(usize, 1), report.build_problems);
    try testing.expect(report.failed());

    // The row lists no import, and the function that makes the module adds one, or other
    // options, or is gone.
    for ([_][:0]const u8{
        "    mod.addImport(\"recorder\", recorder);\n",
        "    mod.@\"add\\x49mport\"(\"recorder\", recorder);\n",
        "    mod.addOptions(\"paths\", paths);\n",
        "    _ = b.createModule(.{ .root_source_file = b.path(\"x.zig\"), .imports = &.{} });\n",
    }) |line| {
        gpa.free(files.sources.items[0]);
        files.sources.items[0] = try std.fmt.allocPrintSentinel(gpa,
            \\const modules = [_]Mod{{
            \\    .{{ .name = "engine", .root = "src/engine.zig", .imports = &.{{}} }},
            \\}};
            \\fn engineModule(b: *Build) *Module {{
            \\    const mod = b.createModule(.{{ .root_source_file = b.path("src/engine.zig") }});
            \\{s}    return mod;
            \\}}
            \\
        , .{line}, 0);
        try testing.expectEqual(@as(usize, 1), (try checkTree(gpa, &files, false)).build_problems);
    }
    gpa.free(files.sources.items[0]);
    files.sources.items[0] = try gpa.dupeSentinel(u8, "const modules = [_]Mod{\n    .{ .name = \"engine\", .root = \"src/engine.zig\", .imports = &.{} },\n};\n", 0);
    try testing.expectEqual(@as(usize, 1), (try checkTree(gpa, &files, false)).build_problems);
}

test "each place is held to its own list" {
    const source =
        \\const std = @import("std");
        \\const sys = @import("io").sys;
        \\const State = enum { a, b };
        \\fn f(s: State, x: error{A}!u8) u8 {
        \\    const n = x catch 0;
        \\    if (s == .a) return n;
        \\    _ = sys.awakeNs();
        \\    return switch (s) {
        \\        else => 1,
        \\    };
        \\}
        \\fn g(text: []const u8) u64 {
        \\    return parseU64(text) orelse 0;
        \\}
        \\fn parseU64(text: []const u8) ?u64 {
        \\    _ = text;
        \\    return null;
        \\}
        \\
    ;
    // The loop: no tag comparison, no system call but through `sys.Sys`, no failed parse as 0;
    // an `else` prong and a `catch` of one value are the core's rules only.
    var loop = try findingsIn(.loop, "loop/x.zig", source);
    defer loop.deinit(testing.allocator);
    const in_loop = rulesOf(loop.items);
    try testing.expect(in_loop.contains(.tag_comparison));
    try testing.expect(in_loop.contains(.direct_os_call));
    try testing.expect(in_loop.contains(.failure_as_zero));
    try testing.expect(!in_loop.contains(.else_prong));
    try testing.expect(!in_loop.contains(.catch_wildcard));
    // The receipts compare tags and reach the system freely; a failed parse as 0 is refused.
    var receipts = try findingsIn(.receipts, "receipts/x.zig", source);
    defer receipts.deinit(testing.allocator);
    const in_receipts = rulesOf(receipts.items);
    try testing.expect(!in_receipts.contains(.tag_comparison));
    try testing.expect(!in_receipts.contains(.direct_os_call));
    try testing.expect(in_receipts.contains(.failure_as_zero));
    // The core refuses all but the system call, which its imports already refuse.
    var core = try findingsIn(.core, "x.zig", source);
    defer core.deinit(testing.allocator);
    const in_core = rulesOf(core.items);
    try testing.expect(in_core.contains(.else_prong) and in_core.contains(.tag_comparison) and in_core.contains(.catch_wildcard));
    try testing.expect(!in_core.contains(.direct_os_call));
    // The command: no tag comparison, no `else` prong, no failed parse as 0; it reaches the
    // system freely, and a `catch` may name its failure without a `switch`.
    var command = try findingsIn(.command, "command/x.zig", source);
    defer command.deinit(testing.allocator);
    const in_command = rulesOf(command.items);
    try testing.expect(in_command.contains(.tag_comparison));
    try testing.expect(in_command.contains(.else_prong));
    try testing.expect(in_command.contains(.failure_as_zero));
    try testing.expect(!in_command.contains(.direct_os_call));
    try testing.expect(!in_command.contains(.catch_wildcard));
    // A file of tests only is held to none of them.
    var tests = try findingsIn(.tests, "core_test.zig", source);
    defer tests.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), tests.items.len);
}

test "only the loop's server holds the pipe that wakes it, and the recorder never does" {
    const source =
        \\const sys = @import("io").sys;
        \\var wake: sys.Wake = undefined;
        \\var buf: sys.PathBuf = undefined;
        \\
    ;
    var server = try findingsIn(.loop, "loop/server.zig", source);
    defer server.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), server.items.len);
    var other = try findingsIn(.loop, "loop/store.zig", source);
    defer other.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), other.items.len);
    try testing.expectEqual(Rule.direct_os_call, other.items[0].rule);
}

test "the parts of std that only make a path or write to memory are not system calls" {
    var findings = try findingsIn(.recorder, "recorder/x.zig",
        \\const std = @import("std");
        \\fn f(p: []const u8, w: *std.Io.Writer) ?[]const u8 {
        \\    _ = w;
        \\    return std.fs.path.dirname(p);
        \\}
        \\
    );
    defer findings.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), findings.items.len);
}

/// The files of a small engine: a `build.zig` that lists two modules, one whose tests run.
fn smallTree(files: *Files, extra: []const [2][]const u8) !void {
    const gpa = testing.allocator;
    try files.add(gpa, "build.zig",
        \\const modules = [_]Mod{
        \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
        \\    .{ .name = "support", .root = "test/support.zig", .imports = &.{}, .tested = false },
        \\    .{ .name = "suite", .root = "test/suite.zig", .imports = &.{ "engine", "support" } },
        \\};
        \\fn engineModule(b: *Build) *Module {
        \\    const mod = b.createModule(.{ .root_source_file = b.path("src/engine.zig") });
        \\    mod.addOptions("build_options", b.addOptions());
        \\    return mod;
        \\}
        \\
    );
    try files.add(gpa, "src/engine.zig",
        \\pub const core = @import("core/core.zig");
        \\test {
        \\    _ = core;
        \\}
        \\
    );
    try files.add(gpa, "src/core/core.zig",
        \\pub const state = @import("state.zig");
        \\test {
        \\    _ = state;
        \\}
        \\
    );
    try files.add(gpa, "src/core/state.zig", "test \"a state\" {}\n");
    try files.add(gpa, "test/support.zig", "pub fn help() void {}\n");
    try files.add(gpa, "test/suite.zig",
        \\const engine = @import("engine");
        \\test "a suite" {
        \\    _ = engine.core.state;
        \\}
        \\
    );
    for (extra) |e| try files.add(gpa, e[0], e[1]);
}

test "a file whose tests nothing runs is found, and is not once a test names it" {
    const gpa = testing.allocator;
    {
        var files: Files = .{};
        defer files.deinit(gpa);
        try smallTree(&files, &.{});
        const report = try checkTree(gpa, &files, false);
        try testing.expectEqual(@as(usize, 2), report.test_roots);
        try testing.expectEqual(@as(usize, 4), report.test_files);
        try testing.expect(!report.failed());
    }
    {
        // A file of the core with tests that core.zig imports and no test names: orphaned, as
        // `invariants.zig` was.
        var files: Files = .{};
        defer files.deinit(gpa);
        try smallTree(&files, &.{.{ "src/core/moves.zig", "test \"a move\" {}\n" }});
        const report = try checkTree(gpa, &files, false);
        try testing.expectEqual(@as(usize, 1), report.orphans);
        try testing.expect(report.failed());
    }
    {
        // A test of the support module runs nowhere: it is not a test root.
        var files: Files = .{};
        defer files.deinit(gpa);
        try smallTree(&files, &.{});
        files.sources.items[4] = blk: {
            gpa.free(files.sources.items[4]);
            break :blk try gpa.dupeSentinel(u8, "test \"helped\" {}\n", 0);
        };
        const report = try checkTree(gpa, &files, false);
        try testing.expectEqual(@as(usize, 1), report.orphans);
    }
    {
        // Named by a test, through a file reached: it runs.
        var files: Files = .{};
        defer files.deinit(gpa);
        try smallTree(&files, &.{
            .{ "src/core/moves.zig", "test \"a move\" {}\n" },
            .{ "test/more.zig", "test {\n    _ = @import(\"../src/core/moves.zig\");\n}\n" },
        });
        // `more.zig` is reached by nothing, so neither is what it names.
        try testing.expectEqual(@as(usize, 2), (try checkTree(gpa, &files, false)).orphans);
        files.sources.items[5] = blk: {
            gpa.free(files.sources.items[5]);
            break :blk try gpa.dupeSentinel(u8, "const engine = @import(\"engine\");\ntest {\n    _ = engine.core.state;\n    _ = @import(\"more.zig\");\n}\n", 0);
        };
        try testing.expectEqual(@as(usize, 0), (try checkTree(gpa, &files, false)).orphans);
    }
}

test "a module whose tests run and that reaches no test fails the check" {
    const gpa = testing.allocator;
    var files: Files = .{};
    defer files.deinit(gpa);
    try smallTree(&files, &.{});
    // The suite's own test goes, and nothing it names holds one.
    gpa.free(files.sources.items[5]);
    files.sources.items[5] = try gpa.dupeSentinel(u8, "const engine = @import(\"engine\");\n", 0);
    const report = try checkTree(gpa, &files, false);
    try testing.expectEqual(@as(usize, 1), report.empty_roots);
    try testing.expect(report.failed());
}

test "a skipped test is listed with its reason, or the check fails" {
    const gpa = testing.allocator;
    var files: Files = .{};
    defer files.deinit(gpa);
    try smallTree(&files, &.{});
    files.sources.items[5] = blk: {
        gpa.free(files.sources.items[5]);
        break :blk try gpa.dupeSentinel(u8, "const engine = @import(\"engine\");\ntest \"a suite\" {\n    _ = engine.core.state;\n    return error.SkipZigTest;\n}\n", 0);
    };
    const report = try checkTree(gpa, &files, false);
    try testing.expectEqual(@as(usize, 1), report.unlisted_skips);
    try testing.expect(report.failed());
}

test "a test behind a comment is refused" {
    var findings = try findingsIn(.io, "io/x.zig",
        \\// test "it works" {
        \\//     _ = 1;
        \\// }
        \\test {
        \\    // _ = @import("other.zig");
        \\}
        \\// A test of this kind is a comment about tests, not one.
        \\
    );
    defer findings.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), findings.items.len);
    for (findings.items) |f| try testing.expectEqual(Rule.commented_out_test, f.rule);
}

test "a test behind a comment in a suite, a simulator or a check is refused too" {
    const gpa = testing.allocator;
    var files: Files = .{};
    defer files.deinit(gpa);
    try smallTree(&files, &.{
        .{ "test/quiet.zig", "// test \"a suite\" {\n// }\n" },
        .{ "sim/quiet.zig", "pub const quiet = 1;\n    // _ = @import(\"other.zig\");\n" },
    });
    const report = try checkTree(gpa, &files, false);
    try testing.expectEqual(@as(usize, 0), report.orphans + report.build_problems);
    try testing.expect(report.failed());
}

test "a test of one module naming a file of another runs none of that file's tests" {
    // `zig build test` runs the tests of a module's own files alone: a test of `suite` that
    // names `dep.inner` through `@import("dep")` reaches across the module's boundary, and the
    // tests of `inner.zig` run only with a module of their own whose tests run.
    const gpa = testing.allocator;
    var files: Files = .{};
    defer files.deinit(gpa);
    try files.add(gpa, "build.zig",
        \\const modules = [_]Mod{
        \\    .{ .name = "dep", .root = "src/dep.zig", .imports = &.{}, .tested = false },
        \\    .{ .name = "suite", .root = "test/suite.zig", .imports = &.{"dep"} },
        \\};
        \\
    );
    try files.add(gpa, "src/dep.zig", "pub const inner = @import(\"inner.zig\");\n");
    try files.add(gpa, "src/inner.zig", "test \"inner\" {}\n");
    try files.add(gpa, "test/suite.zig",
        \\const dep = @import("dep");
        \\test "a suite" {
        \\    _ = dep.inner;
        \\}
        \\
    );
    const report = try checkTree(gpa, &files, false);
    try testing.expectEqual(@as(usize, 1), report.orphans);
    try testing.expect(report.failed());
}

test "the loop and the recorder name the real machine only as the server's default and in the functions that take none" {
    const gpa = testing.allocator;
    const Case = struct { zone: Zone, path: []const u8, source: [:0]const u8, refused: usize };
    const cases = [_]Case{
        // Every function that takes no machine, called through its owner or bare.
        .{ .zone = .loop, .path = "loop/x.zig", .refused = 7, .source =
        \\const recorder = @import("recorder");
        \\const datadir = @import("datadir.zig");
        \\pub fn f() !void {
        \\    _ = try datadir.open("/d");
        \\    _ = try recorder.Scope.open(gpa, "/d", 0);
        \\    _ = try recorder.verify(gpa, "/d", 0);
        \\    _ = try recorder.query(gpa, "/d", 0, .{}, out);
        \\    _ = try recorder.readHeadFile(gpa, "/d");
        \\    _ = try datadir.checkPrivateFile(3);
        \\    _ = try verify(gpa, "/d", 0);
        \\}
        \\
        },
        // The server's options give the real machine by default; nothing calls it.
        .{ .zone = .loop, .path = "loop/server.zig", .refused = 2, .source =
        \\const sys = @import("io").sys;
        \\pub const Options = struct {
        \\    ops: *const sys.Sys = &sys.real,
        \\};
        \\pub fn now() !u64 {
        \\    _ = &sys.real;
        \\    return sys.real.awakeNs();
        \\}
        \\
        },
        // A function that takes no machine is one `return` of its twin; nothing else.
        .{ .zone = .recorder, .path = "recorder/recorder.zig", .refused = 1, .source =
        \\const sys = @import("io").sys;
        \\pub fn verify(gpa: Allocator, dir: [:0]const u8, computer: u64) ReadError!Report {
        \\    return verifyWithSys(gpa, &sys.real, dir, computer);
        \\}
        \\pub fn query(gpa: Allocator, dir: [:0]const u8) QueryError!Page {
        \\    const ops = &sys.real;
        \\    return queryWithSys(gpa, ops, dir);
        \\}
        \\
        },
    };
    for (cases) |case| {
        var findings: std.ArrayList(Finding) = .empty;
        defer findings.deinit(gpa);
        try checkSourceIn(gpa, case.zone, case.path, case.source, &findings);
        var refused: usize = 0;
        for (findings.items) |f| refused += @intFromBool(f.rule == .direct_os_call);
        testing.expectEqual(case.refused, refused) catch |err| {
            std.debug.print("{s}: {d} refused\n", .{ case.path, refused });
            return err;
        };
    }
}

test "a tag of an enum a file declares is a tag in that file, as the check of the tree reads it" {
    // The check of `src/` hands each file the enums of the core and the protocol; one a file of
    // the loop declares for itself is as much a tag there.
    const gpa = testing.allocator;
    var none: Names = .empty;
    var findings: std.ArrayList(Finding) = .empty;
    defer findings.deinit(gpa);
    try checkSourceWith(gpa, .loop, "loop/x.zig",
        \\const Which = enum { a, b };
        \\pub fn isA(w: Which) bool {
        \\    return w == Which.a;
        \\}
        \\
    , &none, &none, &findings);
    try testing.expect(rulesOf(findings.items).contains(.tag_comparison));
}

test "a test inside a container is refused: it runs only when a test names the container" {
    const gpa = testing.allocator;
    // In a file a root reaches, beside a test of its own; and alone, in a file nothing reaches.
    for ([_][2][]const u8{
        .{ "src/core/state.zig", "const Helper = struct {\n    test \"never run\" {}\n};\ntest \"a state\" {}\n" },
        .{ "src/core/moves.zig", "pub const Moves = struct {\n    test \"never run\" {}\n};\n" },
    }) |file| {
        var files: Files = .{};
        defer files.deinit(gpa);
        try smallTree(&files, &.{});
        if (files.get(file[0]) != null) {
            for (files.paths.items, 0..) |p, i| if (std.mem.eql(u8, p, file[0])) {
                gpa.free(files.sources.items[i]);
                files.sources.items[i] = try gpa.dupeSentinel(u8, file[1], 0);
            };
        } else try files.add(gpa, file[0], file[1]);
        const report = try checkTree(gpa, &files, false);
        testing.expect(report.failed()) catch |err| {
            std.debug.print("{s}: a test inside a container passed the check\n", .{file[0]});
            return err;
        };
    }
}

test "a file of src reached through a link is refused, never skipped" {
    // The compiler follows a link; a check that skips it reads none of what it builds.
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "engine/src/protocol");
    try tmp.dir.createDirPath(io, "engine/src/loop");
    for ([_][]const u8{ "engine/test", "engine/sim", "engine/check/planted", "elsewhere" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "engine/build.zig", .data = "const modules = [_]Mod{};\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "engine/src/protocol/api.zig", .data = "pub const A = enum { a };\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/save.zig", .data = "pub fn save() void {\n    write() catch {};\n}\nfn write() error{A}!void {}\n" });
    try tmp.dir.symLink(io, "../../../elsewhere/save.zig", "engine/src/loop/save.zig", .{});
    var base_buf: [256]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "{s}/{s}", .{ TmpBase.path, &tmp.sub_path });
    var src_buf: [300]u8 = undefined;
    var engine_buf: [300]u8 = undefined;
    var planted_buf: [300]u8 = undefined;
    const report = try run(
        gpa,
        io,
        try std.fmt.bufPrint(&src_buf, "{s}/engine/src", .{base}),
        try std.fmt.bufPrint(&engine_buf, "{s}/engine", .{base}),
        try std.fmt.bufPrint(&planted_buf, "{s}/engine/check/planted", .{base}),
    );
    try testing.expect(report.src_findings > 0);
}

test "a directory of src or of the tests reached through a link is refused, never skipped" {
    // A link to a directory is walked by neither walker, whatever its name: the compiler still
    // builds what a file imports through it, and runs the tests it holds.
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "engine/src/protocol");
    try tmp.dir.createDirPath(io, "engine/src/core");
    for ([_][]const u8{ "engine/test", "engine/sim", "engine/check/planted", "elsewhere", "tests_elsewhere" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "engine/build.zig", .data = "const modules = [_]Mod{};\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "engine/src/protocol/api.zig", .data = "pub const A = enum { a };\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/narrow.zig", .data = "pub fn narrow(x: u64) u8 {\n    return @truncate(x);\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tests_elsewhere/hidden_test.zig", .data = "test \"never run\" {}\n" });
    try tmp.dir.symLink(io, "../../../elsewhere", "engine/src/core/linked", .{});
    try tmp.dir.symLink(io, "../../tests_elsewhere", "engine/test/more", .{});
    var base_buf: [256]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "{s}/{s}", .{ TmpBase.path, &tmp.sub_path });
    var src_buf: [300]u8 = undefined;
    var engine_buf: [300]u8 = undefined;
    var planted_buf: [300]u8 = undefined;
    const report = try run(
        gpa,
        io,
        try std.fmt.bufPrint(&src_buf, "{s}/engine/src", .{base}),
        try std.fmt.bufPrint(&engine_buf, "{s}/engine", .{base}),
        try std.fmt.bufPrint(&planted_buf, "{s}/engine/check/planted", .{base}),
    );
    try testing.expect(report.src_findings > 0);
    // The link in `src/` and the one in `test/`.
    try testing.expectEqual(@as(usize, 2), report.tests.links);
}

test "tiny-profile exclusions are refused whenever a module or protocol depends on limits_profile or core" {
    const gpa = testing.allocator;
    const base_build =
        \\const suite_imports = [_][]const u8{"engine"};
        \\const modules = [_]Mod{
        \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
        \\    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false },
        \\    .{ .name = "rec", .root = "src/rec/rec.zig", .imports = &.{ "engine", "io" }, .tiny = false },
        \\    .{ .name = "loop", .root = "src/loop/loop.zig", .imports = &.{"engine"} },
        \\};
        \\fn engineModule(b: *Build) *Module {
        \\    const mod = b.createModule(.{ .root_source_file = b.path("src/engine.zig") });
        \\    mod.addOptions("build_options", b.addOptions());
        \\    return mod;
        \\}
        \\
    ;
    const addBase = struct {
        fn f(files: *Files, build_src: []const u8, api_src: []const u8, rec_src: []const u8, rec_helper_src: []const u8) !void {
            try files.add(gpa, "build.zig", build_src);
            try files.add(gpa, "src/engine.zig", "pub const api = @import(\"protocol/api.zig\");\npub const core = @import(\"core/core.zig\");\ntest { _ = api; _ = core; }\n");
            try files.add(gpa, "src/protocol/api.zig", api_src);
            try files.add(gpa, "src/core/ids.zig", "pub const Id = u64;\n");
            try files.add(gpa, "src/core/core.zig", "test \"core\" {}\n");
            try files.add(gpa, "src/io/io.zig", "const api = @import(\"engine\").api;\ntest \"io\" { _ = api; }\n");
            try files.add(gpa, "src/rec/rec.zig", rec_src);
            try files.add(gpa, "src/rec/helper.zig", rec_helper_src);
            try files.add(gpa, "src/loop/loop.zig", "const engine = @import(\"engine\");\ntest \"loop\" { _ = engine.core; }\n");
        }
    }.f;
    const good_api =
        \\const ids = @import("../core/ids.zig");
        \\pub const limits_profile = @import("build_options").limits_profile;
        \\pub const Id = ids.Id;
        \\
    ;
    const good_rec =
        \\const api = @import("engine").api;
        \\const helper = @import("helper.zig");
        \\test "rec" { _ = api; _ = helper; }
        \\
    ;
    const good_helper = "pub const x: u8 = 1;\n";

    // Valid `.tiny = false` setup passes.
    {
        var files: Files = .{};
        defer files.deinit(gpa);
        try addBase(&files, base_build, good_api, good_rec, good_helper);
        const report = try checkTree(gpa, &files, false);
        try testing.expectEqual(@as(usize, 0), report.build_problems);
        try testing.expect(!report.failed());
    }

    // Bad `build.zig` exclusions: marking `engine`, importing a `.tiny = true` module,
    // non-literal `.imports`, or `.ravine_bin = true`.
    for ([_][]const u8{
        // `engine` marked `.tiny = false`.
        \\const modules = [_]Mod{
        \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{}, .tiny = false },
        \\    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false },
        \\    .{ .name = "rec", .root = "src/rec/rec.zig", .imports = &.{ "engine", "io" }, .tiny = false },
        \\    .{ .name = "loop", .root = "src/loop/loop.zig", .imports = &.{"engine"} },
        \\};
        \\fn engineModule(b: *Build) *Module { return b.createModule(.{}); }
        ,
        // `rec` imports tiny-tested `loop`.
        \\const modules = [_]Mod{
        \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
        \\    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false },
        \\    .{ .name = "loop", .root = "src/loop/loop.zig", .imports = &.{"engine"} },
        \\    .{ .name = "rec", .root = "src/rec/rec.zig", .imports = &.{"loop"}, .tiny = false },
        \\};
        \\fn engineModule(b: *Build) *Module { return b.createModule(.{}); }
        ,
        // `rec` uses non-literal `&suite_imports`.
        \\const suite_imports = [_][]const u8{"engine"};
        \\const modules = [_]Mod{
        \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
        \\    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false },
        \\    .{ .name = "rec", .root = "src/rec/rec.zig", .imports = &suite_imports, .tiny = false },
        \\    .{ .name = "loop", .root = "src/loop/loop.zig", .imports = &.{"engine"} },
        \\};
        \\fn engineModule(b: *Build) *Module { return b.createModule(.{}); }
        ,
        // `rec` has `.ravine_bin = true`.
        \\const modules = [_]Mod{
        \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
        \\    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false },
        \\    .{ .name = "rec", .root = "src/rec/rec.zig", .imports = &.{"engine"}, .tiny = false, .ravine_bin = true },
        \\    .{ .name = "loop", .root = "src/loop/loop.zig", .imports = &.{"engine"} },
        \\};
        \\fn engineModule(b: *Build) *Module { return b.createModule(.{}); }
        ,
        // Parenthesized `.header = (true)` and `.tiny = (false)` still caught.
        \\const modules = [_]Mod{
        \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
        \\    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false },
        \\    .{ .name = "rec", .root = "src/rec/rec.zig", .imports = &.{"engine"}, .tiny = (false), .header = (true) },
        \\    .{ .name = "loop", .root = "src/loop/loop.zig", .imports = &.{"engine"} },
        \\};
        \\fn engineModule(b: *Build) *Module { return b.createModule(.{}); }
        ,
        // Non-literal boolean flag is refused.
        \\const flag = false;
        \\const modules = [_]Mod{
        \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
        \\    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false },
        \\    .{ .name = "rec", .root = "src/rec/rec.zig", .imports = &.{"engine"}, .tiny = flag },
        \\    .{ .name = "loop", .root = "src/loop/loop.zig", .imports = &.{"engine"} },
        \\};
        \\fn engineModule(b: *Build) *Module { return b.createModule(.{}); }
        ,
    }) |bad_build| {
        var files: Files = .{};
        defer files.deinit(gpa);
        try addBase(&files, bad_build, good_api, good_rec, good_helper);
        const report = try checkTree(gpa, &files, false);
        try testing.expect(report.build_problems > 0);
        try testing.expect(report.failed());
    }

    // Bad usage inside a `.tiny = false` module or its transitively imported helper file.
    for ([_][]const u8{
        "const core = @import(\"engine\").core;\npub const x = core;\n",
        "const engine = @import(\"engine\");\npub const x = engine.api;\n",
        "const api = @import(\"engine\").api;\npub const x = api.limits_profile;\n",
        "const opts = @import(\"build_options\");\npub const x = opts;\n",
        "const api = @import(\"engine\").api;\npub const x = @field(api, \"limits_profile\");\n",
        "const api = @import(\"engine\").api;\npub const x = @field(api, \"limits_\" ++ \"profile\");\n",
        "const api = @import(\"engine\").api;\nconst a2 = api;\nconst k = \"limits_\" ++ \"profile\";\npub const x = @field(a2, k);\n",
        "const lim = @import(\"../core/limits.zig\");\npub const x = lim;\n",
    }) |bad_helper| {
        var files: Files = .{};
        defer files.deinit(gpa);
        try addBase(&files, base_build, good_api, good_rec, bad_helper);
        const report = try checkTree(gpa, &files, false);
        try testing.expect(report.build_problems > 0);
        try testing.expect(report.failed());
    }

    // Bad usage inside `src/protocol/api.zig` itself.
    for ([_][]const u8{
        "pub const limits_profile = @import(\"build_options\").limits_profile;\npub const n = if (limits_profile == .tiny) 1 else 2;\n",
        "pub const limits_profile = @import(\"build_options\").limits_profile;\nconst Self = @This();\nconst k = \"limits_\" ++ \"profile\";\npub const n = @field(Self, k);\n",
        "const lim = @import(\"../core/limits.zig\");\npub const x = lim;\n",
    }) |bad_api| {
        var files: Files = .{};
        defer files.deinit(gpa);
        try addBase(&files, base_build, bad_api, good_rec, good_helper);
        const report = try checkTree(gpa, &files, false);
        try testing.expect(report.build_problems > 0);
        try testing.expect(report.failed());
    }
}

test "grouped test roots satisfy every-check-runs, reject duplicate ownership, and enforce tiny exclusions" {
    const gpa = testing.allocator;
    const good_api =
        \\const ids = @import("../core/ids.zig");
        \\pub const limits_profile = @import("build_options").limits_profile;
        \\pub const Id = ids.Id;
        \\
    ;
    const grouped_build =
        \\const modules = [_]Mod{
        \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
        \\    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tested = false, .tiny = false },
        \\    .{ .name = "rec", .root = "src/rec/rec.zig", .imports = &.{ "engine", "io" }, .tested = false, .tiny = false },
        \\    .{ .name = "loop", .root = "src/loop/loop.zig", .imports = &.{"engine"} },
        \\    .{ .name = "fast_non_tiny", .root = "src/fast_non_tiny_test.zig", .imports = &.{ "engine", "io" }, .tiny = false },
        \\};
        \\fn engineModule(b: *Build) *Module {
        \\    const mod = b.createModule(.{ .root_source_file = b.path("src/engine.zig") });
        \\    mod.addOptions("build_options", b.addOptions());
        \\    return mod;
        \\}
        \\
    ;
    const default_io = "const api = @import(\"engine\").api;\ntest \"io\" { _ = api; }\n";
    const default_loop = "const engine = @import(\"engine\");\ntest \"loop\" { _ = engine.core; }\n";
    const addGrouped = struct {
        fn f(files: *Files, build_src: []const u8, group_src: []const u8, io_src: []const u8, loop_src: []const u8) !void {
            try files.add(gpa, "build.zig", build_src);
            try files.add(gpa, "src/engine.zig", "pub const api = @import(\"protocol/api.zig\");\npub const core = @import(\"core/core.zig\");\ntest { _ = api; _ = core; }\n");
            try files.add(gpa, "src/protocol/api.zig", good_api);
            try files.add(gpa, "src/core/ids.zig", "pub const Id = u64;\n");
            try files.add(gpa, "src/core/core.zig", "test \"core\" {}\n");
            try files.add(gpa, "src/io/io.zig", io_src);
            try files.add(gpa, "src/rec/rec.zig", "const api = @import(\"engine\").api;\ntest \"rec\" { _ = api; }\n");
            try files.add(gpa, "src/loop/loop.zig", loop_src);
            try files.add(gpa, "src/fast_non_tiny_test.zig", group_src);
        }
    }.f;

    // Valid grouped `.tiny = false` root reaches `io` and `rec` without duplicating `loop`.
    {
        var files: Files = .{};
        defer files.deinit(gpa);
        try addGrouped(&files, grouped_build, "test {\n    _ = @import(\"io/io.zig\");\n    _ = @import(\"rec/rec.zig\");\n}\n", default_io, default_loop);
        const report = try checkTree(gpa, &files, false);
        try testing.expectEqual(@as(usize, 0), report.build_problems);
        try testing.expectEqual(@as(usize, 0), report.orphans);
        try testing.expect(!report.failed());
    }

    // Putting a `core`-using file into a `.tiny = false` grouped root is refused even when there is
    // no duplicate ownership (so this specifically proves `checkTinyExclusions` catches it).
    {
        const tiny_viol_build =
            \\const modules = [_]Mod{
            \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
            \\    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tested = false, .tiny = false },
            \\    .{ .name = "rec", .root = "src/rec/rec.zig", .imports = &.{ "engine", "io" }, .tested = false, .tiny = false },
            \\    .{ .name = "loop", .root = "src/loop/loop.zig", .imports = &.{"engine"}, .tested = false },
            \\    .{ .name = "fast_non_tiny", .root = "src/fast_non_tiny_test.zig", .imports = &.{ "engine", "io" }, .tiny = false },
            \\};
            \\fn engineModule(b: *Build) *Module {
            \\    const mod = b.createModule(.{ .root_source_file = b.path("src/engine.zig") });
            \\    mod.addOptions("build_options", b.addOptions());
            \\    return mod;
            \\}
            \\
        ;
        var files: Files = .{};
        defer files.deinit(gpa);
        try addGrouped(&files, tiny_viol_build, "test {\n    _ = @import(\"io/io.zig\");\n    _ = @import(\"rec/rec.zig\");\n    _ = @import(\"loop/loop.zig\");\n}\n", default_io, default_loop);
        const report = try checkTree(gpa, &files, false);
        try testing.expectEqual(@as(usize, 1), report.build_problems);
        try testing.expect(report.failed());
    }

    // Two `.tested = true` roots sharing a test-less helper file pass without false positives.
    {
        var files: Files = .{};
        defer files.deinit(gpa);
        try addGrouped(
            &files,
            grouped_build,
            "test {\n    _ = @import(\"io/io.zig\");\n    _ = @import(\"rec/rec.zig\");\n    _ = @import(\"shared_helper.zig\");\n}\n",
            default_io,
            "const engine = @import(\"engine\");\nconst h = @import(\"../shared_helper.zig\");\ntest \"loop\" { _ = engine.core; _ = h; }\n",
        );
        try files.add(gpa, "src/shared_helper.zig", "pub const value: usize = 1;\n");
        const report = try checkTree(gpa, &files, false);
        try testing.expectEqual(@as(usize, 0), report.build_problems);
        try testing.expect(!report.failed());
    }

    // Duplicate test-file reach (direct or transitive) across two `.tested = true` roots is refused.
    {
        const dup_build =
            \\const modules = [_]Mod{
            \\    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
            \\    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false },
            \\    .{ .name = "rec", .root = "src/rec/rec.zig", .imports = &.{ "engine", "io" }, .tested = false, .tiny = false },
            \\    .{ .name = "loop", .root = "src/loop/loop.zig", .imports = &.{"engine"} },
            \\    .{ .name = "fast_non_tiny", .root = "src/fast_non_tiny_test.zig", .imports = &.{ "engine", "io" }, .tiny = false },
            \\};
            \\fn engineModule(b: *Build) *Module {
            \\    const mod = b.createModule(.{ .root_source_file = b.path("src/engine.zig") });
            \\    mod.addOptions("build_options", b.addOptions());
            \\    return mod;
            \\}
            \\
        ;
        var files: Files = .{};
        defer files.deinit(gpa);
        try addGrouped(&files, dup_build, "test {\n    _ = @import(\"io/io.zig\");\n    _ = @import(\"rec/rec.zig\");\n}\n", default_io, default_loop);
        const report = try checkTree(gpa, &files, false);
        try testing.expect(report.build_problems > 0);
        try testing.expect(report.failed());
    }
    {
        var files: Files = .{};
        defer files.deinit(gpa);
        try addGrouped(
            &files,
            grouped_build,
            "test {\n    _ = @import(\"io/io.zig\");\n    _ = @import(\"rec/rec.zig\");\n}\n",
            "const api = @import(\"engine\").api;\nconst s = @import(\"../shared_test.zig\");\ntest \"io\" { _ = api; _ = s; }\n",
            "const engine = @import(\"engine\");\nconst s = @import(\"../shared_test.zig\");\ntest \"loop\" { _ = engine.core; _ = s; }\n",
        );
        try files.add(gpa, "src/shared_test.zig", "pub const value: usize = 1;\ntest \"shared\" {}\n");
        const report = try checkTree(gpa, &files, false);
        try testing.expect(report.build_problems > 0);
        try testing.expect(report.failed());
    }
}

/// Where `testing.tmpDir` makes its directories, from the directory a test runs in.
const TmpBase = struct {
    const path = ".zig-cache/tmp";
};

fn countIn(zone: Zone, path: []const u8, source: [:0]const u8, rule: Rule) !usize {
    var findings = try findingsIn(zone, path, source);
    defer findings.deinit(testing.allocator);
    var n: usize = 0;
    for (findings.items) |f| n += @intFromBool(f.rule == rule);
    return n;
}

test "a function of the core that calls itself is refused, by its name or through its own type" {
    const refused = [_][:0]const u8{
        "pub fn depth(n: u32) u32 {\n    if (n == 0) return 0;\n    return 1 + depth(n - 1);\n}\n",
        "pub const T = struct {\n    const Self = @This();\n    kids: []const Self,\n    pub fn size(self: *const Self) u32 {\n        return self.size();\n    }\n};\n",
        "pub const T = struct {\n    pub fn size(t: T, n: u32) u32 {\n        return T.size(t, n);\n    }\n};\n",
        "pub const T = struct {\n    pub fn size(t: ?*T) u32 {\n        return @This().size(t);\n    }\n};\n",
        // The same type handed on is the same function: it recurses at run time.
        "fn walk(comptime T: type, v: u32) u32 {\n    return walk(T, v);\n}\n",
        // Through a nested block and a capture of another name.
        "fn f(x: ?u32) u32 {\n    if (x) |y| {\n        return f(y);\n    }\n    return 0;\n}\n",
        // A method of a field of the own type is the same function.
        "pub const T = struct {\n    inner: *T,\n    pub fn size(self: *const T) u32 {\n        return self.inner.size();\n    }\n};\n",
        // Through a capture of the own type's elements, and nothing else.
        "pub const Tree = struct {\n    const Self = @This();\n    kids: []const Self,\n    pub fn size(self: *const Self) u32 {\n        var all: u32 = 1;\n        for (self.kids) |*kid| all += kid.size();\n        return all;\n    }\n};\n",
        "pub const Tree = struct {\n    kids: [2]?*Tree,\n    pub fn size(self: *const Tree) u32 {\n        var all: u32 = 1;\n        for (self.kids, 0..) |k, i| {\n            _ = i;\n            if (k) |kid| all += kid.size();\n        }\n        return all;\n    }\n};\n",
        // Through a local of the own type, typed or not.
        "pub const L = struct {\n    const Self = @This();\n    next: ?*const Self,\n    pub fn size(self: *const Self) u32 {\n        const next = self.next orelse return 1;\n        return 1 + next.size();\n    }\n};\n",
        "pub const L = struct {\n    next: ?*const L,\n    pub fn size(self: *const L) u32 {\n        const next: *const L = self.next orelse return 1;\n        return 1 + next.size();\n    }\n};\n",
        // Through a value whose type the file does not show, in a function of a container.
        "const other = @import(\"other.zig\");\npub const L = struct {\n    pub fn size(self: *const L) u32 {\n        _ = self;\n        return other.make().size();\n    }\n};\n",
        // Through `@call`, by name or through the own type.
        "pub fn depth(n: u32) u32 {\n    if (n == 0) return 0;\n    return 1 + @call(.auto, depth, .{n - 1});\n}\n",
        "pub const T = struct {\n    pub fn size(t: *const T) u32 {\n        return @call(.never_inline, T.size, .{t});\n    }\n};\n",
    };
    for (refused) |source| {
        try testing.expectEqual(@as(usize, 1), try countIn(.core, "core.zig", source, .direct_recursion));
        // Only the core is held to it.
        for ([_]Zone{ .protocol, .loop, .recorder, .helper, .command, .program, .tests }) |zone| {
            try testing.expectEqual(@as(usize, 0), try countIn(zone, "planted.zig", source, .direct_recursion));
        }
    }
    const passes = [_][:0]const u8{
        // Another function of the same name, on another type.
        "pub const A = struct {\n    pub fn size(a: A, b: B) u32 {\n        _ = a;\n        return b.size();\n    }\n};\npub const B = struct {\n    pub fn size(b: B) u32 {\n        _ = b;\n        return 0;\n    }\n};\n",
        // A method of a field of another type, of a local of another type, and of an import.
        "pub const T = struct {\n    items: List,\n    pub fn deinit(self: *T) void {\n        self.items.deinit();\n    }\n};\nconst List = struct {\n    pub fn deinit(l: *List) void {\n        _ = l;\n    }\n};\n",
        "pub const T = struct {\n    pub fn size(self: *const T) u32 {\n        _ = self;\n        const b: B = .{};\n        return b.size();\n    }\n};\nconst B = struct {\n    pub fn size(b: B) u32 {\n        _ = b;\n        return 0;\n    }\n};\n",
        "const mod = @import(\"mod.zig\");\npub const T = struct {\n    pub fn size(self: *const T) u32 {\n        _ = self;\n        return mod.size();\n    }\n};\n",
        // `@call` of another function, and a function of no container through a value of any type.
        "pub fn depth(n: u32) u32 {\n    return @call(.auto, other, .{n});\n}\nfn other(n: u32) u32 {\n    return n;\n}\n",
        "fn append(list: anytype, item: u32) void {\n    list.append(item);\n}\n",
        // Another type for a `comptime` type parameter is another function, made by the compiler.
        "fn walk(comptime T: type, v: u32) u32 {\n    return switch (@typeInfo(T)) {\n        .optional => |o| walk(o.child, v),\n        else => v,\n    };\n}\n",
        // A name bound again by a capture is that value, not the function.
        "fn f(xs: []const *const fn () u32) u32 {\n    for (xs) |f| {\n        return f();\n    }\n    return 0;\n}\n",
        // A test may recurse: it does not ship.
        "fn g() u32 {\n    return 0;\n}\ntest \"t\" {\n    _ = g();\n}\nfn h(n: u32) u32 {\n    return n;\n}\n",
    };
    for (passes) |source| try testing.expectEqual(@as(usize, 0), try countIn(.core, "core.zig", source, .direct_recursion));
}

test "an assertion of two conditions is refused wherever the engine ships, and one each is not" {
    const refused = [_][:0]const u8{
        "const std = @import(\"std\");\npub fn f(a: bool, b: bool) void {\n    std.debug.assert(a and b);\n}\n",
        "const std = @import(\"std\");\nconst assert = std.debug.assert;\npub fn f(a: bool, b: bool) void {\n    assert((a and b));\n}\n",
        "const std = @import(\"std\");\npub fn f(a: u32) void {\n    comptime std.debug.assert(a > 0 and a < 9);\n}\n",
    };
    for (refused) |source| {
        for ([_]Zone{ .core, .protocol, .loop, .recorder, .drivers, .client, .appcore, .command, .receipts, .io, .helper, .program }) |zone| {
            try testing.expectEqual(@as(usize, 1), try countIn(zone, plantedPath(zone), source, .compound_assert));
        }
        try testing.expectEqual(@as(usize, 0), try countIn(.tests, "core_test.zig", source, .compound_assert));
    }
    const passes = [_][:0]const u8{
        "const std = @import(\"std\");\npub fn f(a: bool, b: bool) void {\n    std.debug.assert(a);\n    std.debug.assert(b);\n}\n",
        "const std = @import(\"std\");\npub fn f(a: bool, b: bool) void {\n    std.debug.assert(a or b);\n}\n",
        "const std = @import(\"std\");\npub fn f(a: bool, b: bool) bool {\n    return a and b;\n}\ntest \"t\" {\n    std.debug.assert(f(true, true) and true);\n}\n",
    };
    for (passes) |source| try testing.expectEqual(@as(usize, 0), try countIn(.helper, "helper/x.zig", source, .compound_assert));
}

test "a usize or isize is refused in what the protocol sends and in the recorder's laid-out structs" {
    // Every container of the protocol is sent as it is: a struct's field, a union's payload, an
    // enum's tag type.
    const protocol_refused = [_][:0]const u8{
        "pub const A = struct {\n    len: usize,\n};\n",
        "pub const A = struct {\n    lens: []const isize,\n};\n",
        "pub const E = union(enum) {\n    gap: usize,\n    line: u64,\n};\n",
        "pub const K = enum(usize) {\n    a,\n    b,\n};\n",
        "pub const A = struct {\n    at: ?usize = null,\n};\n",
        // Through a name of the file bound to the type, and through one bound to that.
        "const Len = usize;\npub const A = struct {\n    len: Len,\n};\n",
        "const Len = isize;\nconst Lens = []const Len;\npub const A = struct {\n    lens: Lens,\n};\n",
        // The tag type of a tagged union, by name and through a name of the file.
        "pub const E = union(enum(usize)) {\n    gap: u64,\n    line: u32,\n};\n",
        "const Tag = usize;\npub const E = union(enum(Tag)) {\n    gap: u64,\n    line: u32,\n};\n",
    };
    for (protocol_refused) |source| {
        try testing.expectEqual(@as(usize, 1), try countIn(.protocol, "protocol/api.zig", source, .arch_sized_int_in_wire));
        // The recorder writes only its `extern` and `packed` structs as they are; the core sends nothing.
        try testing.expectEqual(@as(usize, 0), try countIn(.recorder, "recorder/r.zig", source, .arch_sized_int_in_wire));
        try testing.expectEqual(@as(usize, 0), try countIn(.core, "core.zig", source, .arch_sized_int_in_wire));
    }
    for ([_][:0]const u8{
        "pub const H = extern struct {\n    len: usize,\n};\n",
        "pub const H = packed struct {\n    at: isize,\n};\n",
        "const Len = usize;\npub const H = extern struct {\n    len: Len,\n};\n",
        "const Len = usize;\nconst Lens = [4]Len;\npub const H = extern struct {\n    lens: Lens,\n};\n",
    }) |source| {
        try testing.expectEqual(@as(usize, 1), try countIn(.recorder, "recorder/r.zig", source, .arch_sized_int_in_wire));
        try testing.expectEqual(@as(usize, 1), try countIn(.protocol, "protocol/api.zig", source, .arch_sized_int_in_wire));
        try testing.expectEqual(@as(usize, 0), try countIn(.loop, "loop/l.zig", source, .arch_sized_int_in_wire));
    }
    // The codec's cursors are never encoded; a usize in a default, a function or a local is no field.
    const passes =
        \\pub const BufferWriter = struct {
        \\    buf: []u8,
        \\    pos: usize = 0,
        \\};
        \\pub const Reader = struct {
        \\    bytes: []const u8,
        \\    pos: usize = 0,
        \\};
        \\pub const A = struct {
        \\    len: u32 = @as(u32, @intCast(@sizeOf(usize))),
        \\    pub fn at(a: A, i: usize) usize {
        \\        const j: usize = i;
        \\        return a.len + j;
        \\    }
        \\};
        \\
    ;
    try testing.expectEqual(@as(usize, 0), try countIn(.protocol, "protocol/api.zig", passes, .arch_sized_int_in_wire));
    // A value made from the type is no name of it, and a name after a `.` is another's member.
    const values =
        \\const std = @import("std");
        \\const word = @sizeOf(usize);
        \\const Len = usize;
        \\pub const A = struct {
        \\    bytes: [word]u8,
        \\    max: std.math.IntFittingRange(0, word),
        \\    other: api.Len,
        \\};
        \\const api = struct {
        \\    const Len = u32;
        \\};
        \\
    ;
    try testing.expectEqual(@as(usize, 0), try countIn(.protocol, "protocol/api.zig", values, .arch_sized_int_in_wire));
}

test "a quarantined count holds only while the file holds exactly that many" {
    const rows = [_]QuarantinedFinding{
        .{ .path = "recorder/recorder.zig", .rule = .compound_assert, .count = 1, .reason = "a row for this test" },
    };
    var seen: [rows.len]usize = undefined;
    for (rows, &seen) |q, *n| n.* = q.count;
    try testing.expectEqual(@as(usize, 0), staleRowsIn(&rows, &seen, "src", false));
    // One more: a new one is refused. One fewer: the row must shrink, and go at 0.
    seen[0] += 1;
    try testing.expectEqual(@as(usize, 1), staleRowsIn(&rows, &seen, "src", false));
    seen[0] -= 2;
    try testing.expectEqual(@as(usize, 1), staleRowsIn(&rows, &seen, "src", false));
    try testing.expectEqual(@as(?usize, 0), quarantinedFindingIn(&rows, "recorder/recorder.zig", .compound_assert));
    try testing.expectEqual(@as(?usize, null), quarantinedFindingIn(&rows, "recorder/recorder.zig", .tag_comparison));
    try testing.expectEqual(@as(?usize, null), quarantinedFindingIn(&rows, "loop/server.zig", .compound_assert));
}

test "no file of src/ is quarantined for a refused form" {
    try testing.expectEqual(@as(usize, 0), quarantined_findings.len);
    try testing.expectEqual(@as(?usize, null), quarantinedFinding("recorder/recorder.zig", .compound_assert));
}

fn shippedTree(extra: []const [2][]const u8, rules: std.EnumSet(TreeRule)) !ShipsReport {
    const gpa = testing.allocator;
    var files: Files = .{};
    defer files.deinit(gpa);
    for (extra) |e| try files.add(gpa, e[0], e[1]);
    return checkShipped(gpa, &files, rules, false);
}

test "a file of src that nothing shipped builds in is refused; one imported and used is not" {
    const only: std.EnumSet(TreeRule) = .initOne(.unreached_prod_file);
    const root =
        \\const used = @import("used.zig");
        \\const unused = @import("unused.zig");
        \\const mod = @import("mod");
        \\pub fn main() void {
        \\    used.run();
        \\    mod.part.run();
        \\}
        \\test {
        \\    _ = @import("tested.zig");
        \\}
        \\
    ;
    const base = [_][2][]const u8{
        .{ "build.zig", "const modules = [_]Mod{\n    .{ .name = \"mod\", .root = \"src/mod/mod.zig\", .imports = &.{} },\n};\n" },
        .{ "src/main_engine.zig", root },
        .{ "src/used.zig", "pub fn run() void {}\n" },
        .{ "src/mod/mod.zig", "pub const part = @import(\"part.zig\");\npub const idle = @import(\"idle.zig\");\n" },
        .{ "src/mod/part.zig", "pub fn run() void {}\n" },
        .{ "src/mod/part_test.zig", "test \"a\" {}\n" },
    };
    // A module named through build.zig, and a `pub` import named as a field elsewhere, are built in.
    try testing.expectEqual(@as(usize, 0), (try shippedTree(&base, only)).unreached);
    // Imported by a constant nothing names, by a test only, or by nothing: refused, each.
    for ([_][2][]const u8{
        .{ "src/unused.zig", "pub fn run() void {}\n" },
        .{ "src/tested.zig", "pub fn run() void {}\n" },
        .{ "src/orphan.zig", "pub fn run() void {}\n" },
        .{ "src/mod/idle.zig", "pub fn run() void {}\n" },
    }) |file| {
        const with = base ++ [_][2][]const u8{file};
        try testing.expectEqual(@as(usize, 1), (try shippedTree(&with, only)).unreached);
    }
    // Imported by what a test alone calls: refused. The same function called by what ships: not.
    for ([_]struct { []const u8, usize }{ .{ "", 1 }, .{ "    _ = made();\n", 0 } }) |case| {
        const calls, const want = case;
        const source = try std.fmt.allocPrintSentinel(testing.allocator, "const stand_in = @import(\"stand_in.zig\");\npub fn main() void {{\n{s}}}\nfn made() u8 {{\n    return stand_in.one();\n}}\ntest {{\n    _ = made();\n}}\n", .{calls}, 0);
        defer testing.allocator.free(source);
        const helped = [_][2][]const u8{
            .{ "src/main_engine.zig", source },
            .{ "src/stand_in.zig", "pub fn one() u8 {\n    return 1;\n}\n" },
        };
        try testing.expectEqual(want, (try shippedTree(&helped, only)).unreached);
    }
    // A field of a container named like an import, an enum value named like a `pub` import, and
    // a field of another value named like it, use neither: the files are refused.
    const by_name = [_][2][]const u8{
        .{ "src/main_engine.zig", "const unused = @import(\"unused.zig\");\nconst parent = @import(\"parent.zig\");\nconst Opts = struct {\n    unused: bool = false,\n};\nconst Mode = enum { sub, other };\npub fn main() void {\n    const opts: Opts = .{};\n    _ = opts.unused;\n    var mode: Mode = .other;\n    mode = .sub;\n    parent.run();\n}\n" },
        .{ "src/unused.zig", "pub fn run() void {}\n" },
        .{ "src/parent.zig", "pub const sub = @import(\"sub.zig\");\npub fn run() void {}\n" },
        .{ "src/sub.zig", "pub fn run() void {}\n" },
    };
    try testing.expectEqual(@as(usize, 2), (try shippedTree(&by_name, only)).unreached);
    // Read through the file that imports it, under another name or through `@import` itself, it is.
    for ([_][]const u8{
        "const p = @import(\"parent.zig\");\npub fn main() void {\n    p.sub.run();\n}\n",
        "const sub = @import(\"parent.zig\").sub;\npub fn main() void {\n    sub.run();\n}\n",
        "pub fn main() void {\n    @import(\"parent.zig\").sub.run();\n}\n",
    }) |root_source| {
        const read = [_][2][]const u8{
            .{ "src/main_engine.zig", root_source },
            .{ "src/parent.zig", "pub const sub = @import(\"sub.zig\");\npub fn run() void {}\n" },
            .{ "src/sub.zig", "pub fn run() void {}\n" },
        };
        try testing.expectEqual(@as(usize, 0), (try shippedTree(&read, only)).unreached);
    }
    // What ships may never import a `.tests`-zone file (which skips shipped-code rules).
    const imports_test = [_][2][]const u8{
        .{ "src/main_engine.zig", "const helper = @import(\"core_test.zig\");\npub fn main() void {\n    helper.run();\n}\n" },
        .{ "src/core_test.zig", "pub fn run() void {}\n" },
    };
    try testing.expectEqual(@as(usize, 1), (try shippedTree(&imports_test, only)).unreached);
    // Every root counts: the helper, its guard, the command and the client's library.
    for ([_][]const u8{ "src/main_helper.zig", "src/helper/daemon/gvguard_main.zig", "src/command/command.zig", "src/client/c.zig" }) |other_root| {
        const lib = try std.fs.path.join(testing.allocator, &.{ std.fs.path.dirname(other_root).?, "lib.zig" });
        defer testing.allocator.free(lib);
        const with = [_][2][]const u8{ .{ other_root, "pub const lib = @import(\"lib.zig\");\n" }, .{ lib, "pub fn run() void {}\n" } };
        try testing.expectEqual(@as(usize, 0), (try shippedTree(&with, only)).unreached);
    }
}

test "the unreached quarantine expires once a listed file is built in, or gone" {
    const only: std.EnumSet(TreeRule) = .initOne(.unreached_prod_file);
    const quic = "src/helper/boundary/quic.zig";
    const unreached = [_][2][]const u8{
        .{ "src/main_helper.zig", "pub fn main() void {}\n" },
        .{ quic, "pub fn classify() void {}\n" },
    };
    const reached = [_][2][]const u8{
        .{ "src/main_helper.zig", "const quic = @import(\"helper/boundary/quic.zig\");\npub fn main() void {\n    quic.classify();\n}\n" },
        .{ quic, "pub fn classify() void {}\n" },
    };
    const gone = [_][2][]const u8{.{ "src/main_helper.zig", "pub fn main() void {}\n" }};
    const at_rest = try shippedTree(&unreached, only);
    try testing.expectEqual(@as(usize, 0), at_rest.unreached);
    try testing.expectEqual(at_rest.stale + 1, (try shippedTree(&reached, only)).stale);
    try testing.expectEqual(at_rest.stale + 1, (try shippedTree(&gone, only)).stale);
}

test "a command of the helper that nothing shipped sends is refused; one sent in any form is not" {
    const only: std.EnumSet(TreeRule) = .initOne(.uncalled_control_command);
    // Every row of the list but `register_launch` names a command these trees do not have.
    const others = unsent_quarantine.len - 1;
    const control =
        \\pub const Command = union(enum) {
        \\    ping: void,
        \\    stop: void,
        \\    @"resume": void,
        \\    fork: struct { id: u64 },
        \\    register_launch: struct { run: u32 },
        \\};
        \\pub const take = "{\"stop\":{}}\n";
        \\
    ;
    const sender =
        \\const control = @import("helper/daemon/control.zig");
        \\pub fn main() void {
        \\    send(.ping);
        \\    send(.@"resume");
        \\    send(.{ .fork = .{ .id = 1 } });
        \\    _ = control.take;
        \\}
        \\fn send(cmd: control.Command) void {
        \\    _ = cmd;
        \\}
        \\
    ;
    const all = [_][2][]const u8{ .{ control_file, control }, .{ "src/main_engine.zig", sender } };
    const at_rest = try shippedTree(&all, only);
    try testing.expectEqual(@as(usize, 0), at_rest.unsent);
    try testing.expectEqual(others, at_rest.stale);
    // Read in a prong or a comparison, sent by a test, or sent by a file nothing ships: not sent.
    const reads =
        \\const control = @import("helper/daemon/control.zig");
        \\pub fn main() void {
        \\    send(.ping);
        \\    send(.@"resume");
        \\    _ = control.take;
        \\}
        \\fn send(cmd: control.Command) void {
        \\    switch (cmd) {
        \\        .fork => {},
        \\        else => {},
        \\    }
        \\    if (cmd == .fork) return;
        \\}
        \\test "t" {
        \\    send(.{ .fork = .{ .id = 1 } });
        \\}
        \\
    ;
    const unsent = [_][2][]const u8{
        .{ control_file, control },
        .{ "src/main_engine.zig", reads },
        .{ "src/other.zig", "const control = @import(\"helper/daemon/control.zig\");\npub fn f() void {\n    _ = control.Command{ .fork = .{ .id = 1 } };\n}\n" },
    };
    try testing.expectEqual(@as(usize, 1), (try shippedTree(&unsent, only)).unsent);
    // A frame or a value only a test's corpus or helper holds is not sent; the same one named by
    // what the file gives is.
    const corpus =
        \\pub const Command = union(enum) {
        \\    ping: void,
        \\    fork: struct { id: u64 },
        \\    register_launch: void,
        \\};
        \\const seeds = [_][]const u8{"{\"fork\":{\"id\":1}}"};
        \\fn read() usize {
        \\    return seeds.len;
        \\}
        \\const ping = "{\"ping\":{}}";
        \\pub fn hello() []const u8 {
        \\    return ping;
        \\}
        \\
    ;
    const engine = "pub const control = @import(\"helper/daemon/control.zig\");\n";
    const by_test = [_][2][]const u8{ .{ control_file, corpus ++ "test \"t\" {\n    _ = read();\n}\n" }, .{ "src/main_engine.zig", engine } };
    try testing.expectEqual(@as(usize, 1), (try shippedTree(&by_test, only)).unsent);
    const by_code = [_][2][]const u8{ .{ control_file, corpus ++ "pub fn go() void {\n    _ = read();\n}\n" }, .{ "src/main_engine.zig", engine } };
    try testing.expectEqual(@as(usize, 0), (try shippedTree(&by_code, only)).unsent);
    // The quarantined command, once sent, must leave the list.
    const sent_launch = [_][2][]const u8{
        .{ control_file, control },
        .{ "src/main_engine.zig", sender },
        .{ "src/launch.zig", "pub const frame = \"{\\\"register_launch\\\":{\\\"run\\\":1}}\\n\";\n" },
        .{ "src/main_helper.zig", "pub const launch = @import(\"launch.zig\");\n" },
    };
    try testing.expectEqual(others + 1, (try shippedTree(&sent_launch, only)).stale);
    // An enum value or a union of another type named like a command sends nothing, even in a
    // file that imports the control protocol, nor does a function named `control`.
    const unrelated =
        \\const control = @import("helper/daemon/control.zig");
        \\const Move = enum { start, stop, fork, status };
        \\const Shape = union(enum) { fork: u32, line: u32 };
        \\pub fn main() void {
        \\    send(.ping);
        \\    send(.@"resume");
        \\    _ = control.take;
        \\    var m: Move = .start;
        \\    m = .fork;
        \\    m = .status;
        \\    const s: Shape = .{ .fork = 1 };
        \\    _ = s;
        \\    _ = m;
        \\}
        \\fn send(cmd: control.Command) void {
        \\    _ = cmd;
        \\}
        \\
    ;
    const core_like = "fn control(a: u32, m: Move) void {\n    _ = a;\n    _ = m;\n}\nconst Move = enum { stop, fork };\npub fn run() void {\n    control(1, .fork);\n}\n";
    const unsent_fork = [_][2][]const u8{
        .{ control_file, control },
        .{ "src/main_engine.zig", unrelated },
        .{ "src/main_helper.zig", "pub const core = @import(\"core.zig\");\n" },
        .{ "src/core.zig", core_like },
    };
    try testing.expectEqual(@as(usize, 1), (try shippedTree(&unsent_fork, only)).unsent);
    // As a `Command` made by its type, bound to a constant of it, or given to `Client`'s method.
    const client_control =
        \\pub const Command = union(enum) {
        \\    ping: void,
        \\    stop: void,
        \\    fork: struct { id: u64 },
        \\    status: void,
        \\    register_launch: void,
        \\};
        \\pub const Client = struct {
        \\    pub fn send(cl: *Client, cmd: Command) void {
        \\        _ = cl;
        \\        _ = cmd;
        \\    }
        \\};
        \\pub const take = "{\"register_launch\":{}}\n";
        \\
    ;
    const typed =
        \\const helper_daemon = @import("helper/daemon/daemon.zig");
        \\const control = helper_daemon.control;
        \\const Command = control.Command;
        \\pub fn main() void {
        \\    var client: control.Client = .{};
        \\    client.send(.ping);
        \\    _ = control.Command{ .fork = .{ .id = 1 } };
        \\    const stop: Command = .stop;
        \\    _ = stop;
        \\    _ = Command.status;
        \\}
        \\
    ;
    const sent_typed = [_][2][]const u8{
        .{ control_file, client_control },
        .{ "src/helper/daemon/daemon.zig", "pub const control = @import(\"control.zig\");\n" },
        .{ "src/main_engine.zig", typed },
    };
    const typed_report = try shippedTree(&sent_typed, only);
    try testing.expectEqual(@as(usize, 0), typed_report.unsent);
    // `register_launch` is sent by the frame, so its row is stale.
    try testing.expectEqual(others + 1, typed_report.stale);
    // Without the file that declares the commands, the check cannot pass.
    try testing.expectEqual(@as(usize, 1), (try shippedTree(&.{.{ "src/main_engine.zig", sender }}, only)).unsent);
}
