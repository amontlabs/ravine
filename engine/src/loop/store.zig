//! The engine's durable state: two saved states written in turn, and a log of the inputs since
//! the last save, one slot of `limits.log_slot_size` bytes each (`formats-carry-versions`).
//!
//! An input that changed the state is written to its slot and flushed before anything it
//! produced leaves the engine. Every `save_every` slots the whole state is saved to the older of
//! the two files and flushed; writing then starts again at the log's first slot, over the slots
//! of the saves before, as the codec's replay expects.
//!
//! A save is written whole to `engine/state.tmp`, flushed, renamed over the older file and the
//! directory flushed: a stop at any point leaves the older file as it was, or the new one whole,
//! so a stop during the first save of a new data directory leaves no save at all, never a
//! damaged one.
//!
//! On start the log is written again whole under a new entry, the newer valid save is read and
//! the slots written after it are replayed; a torn last slot is dropped, since nothing it produced
//! left the engine. Then the state is saved anew: a start cannot tell what it read from the disk
//! from what it read from the system's cache, which a flush that failed may have kept there and
//! never written. A save found damaged while slots written after it remain, or a save with no log
//! beside it, stops the engine with a named failure, never a state that silently forgot inputs.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const datadir = @import("datadir.zig");

const core = engine.core;
const codec = core.codec;
const limits = core.limits;
const sys = io.sys;

const slot_size = limits.log_slot_size;

pub const OpenError = datadir.StartError || error{ OutOfMemory, LogDamaged, CountersExhausted, ClockFailed };

const Which = enum { a, b };

fn fileName(w: Which) []const u8 {
    return switch (w) {
        .a => "engine/state.a",
        .b => "engine/state.b",
    };
}

/// Where a save is written before it is renamed into place.
const tmp_name = "engine/state.tmp";

fn other(w: Which) Which {
    return switch (w) {
        .a => .b,
        .b => .a,
    };
}

pub const Store = struct {
    gpa: std.mem.Allocator,
    dir: *const datadir.DataDir,
    /// The machine the data directory was opened on: every call of the store goes through it.
    ops: *const sys.Sys,
    /// The state as of the last flushed input. The engine applies inputs to it in place.
    state: *core.State,
    save: u64,
    /// Slots written since the last save.
    slots: u64,
    log_fd: sys.Fd,
    newest: Which,
    save_every: u32,
    state_buf: []u8,
    slot_buf: *[slot_size]u8,
    /// True when the store allocated `state` and `state_buf` itself and owns freeing them.
    owns_buffers: bool = true,
    /// What the start found, for the engine's status.
    replayed: usize = 0,
    /// The wall time of the last input written or replayed, or of the start when none was: the
    /// time the record gives events it writes late, after a stop or a want of memory.
    last_wall_ns: i64 = 0,
    dropped_torn_tail: bool = false,
    /// True when startup replayed an older saved state or log slot format and upgraded it on disk.
    migrated: bool = false,
    /// Whether a saved file or a slot of the log may be of a format the build before does not read.
    newest_format: bool = false,

    /// Caller-owned `state` and `state_buf` (`state_buf.len == codec.state_size_max`), for
    /// simulators and tests that reopen the store thousands of times without repeatedly mapping
    /// and unmapping multi-megabyte buffers. Reused `state` and `state_buf` are poisoned with
    /// `0xAA` on open so un-decoded fields still fail recovery checks as they would on fresh
    /// safe-mode memory.
    pub const Buffers = struct {
        state: *core.State,
        state_buf: []u8,
    };

    pub fn open(gpa: std.mem.Allocator, dir: *const datadir.DataDir, save_every: u32) OpenError!Store {
        return openWithBuffers(gpa, dir, save_every, null);
    }

    pub fn openWithBuffers(gpa: std.mem.Allocator, dir: *const datadir.DataDir, save_every: u32, buffers: ?Buffers) OpenError!Store {
        const owns_buffers = buffers == null;
        const state = if (buffers) |b| b.state else try gpa.create(core.State);
        errdefer if (owns_buffers) gpa.destroy(state);
        const state_buf = if (buffers) |b| b.state_buf else try gpa.alloc(u8, codec.state_size_max);
        errdefer if (owns_buffers) gpa.free(state_buf);
        std.debug.assert(state_buf.len == codec.state_size_max);
        if (!owns_buffers) {
            @memset(std.mem.asBytes(state), 0xAA);
            @memset(state_buf, 0xAA);
        }
        const slot_buf = try gpa.create([slot_size]u8);
        errdefer gpa.destroy(slot_buf);

        const ops = dir.ops;
        var buf: sys.PathBuf = undefined;
        const log_path = try dir.sub(&buf, "engine/log");
        const log_found = if (ops.stat(log_path)) |_| true else |err| switch (err) {
            error.NotFound => false,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        // The log's entry is flushed before the first save is written: a save with no log
        // beside it is a log taken away, with the inputs in it, never a new data directory.
        if (!log_found) for ([_]Which{ .a, .b }) |w| {
            var save_buf: sys.PathBuf = undefined;
            if (ops.stat(try dir.sub(&save_buf, fileName(w)))) |_| return error.LogDamaged else |err| switch (err) {
                error.NotFound => {},
                error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
                error.NameTooLong => return error.NameTooLong,
            }
        };
        // A save cut short by a stop is never read: its file goes before anything is read.
        var tmp_buf: sys.PathBuf = undefined;
        try ops.unlink(try dir.sub(&tmp_buf, tmp_name));
        // What a run before this one wrote and did not flush (a slot of the log, the log's entry,
        // a save renamed into place) reads from the system's cache as if it were durable; what a
        // flush that failed dropped (`fail_dropping`) reads so too, and no later flush makes it
        // durable. So the start trusts none of it: the log is written again whole, under a new
        // entry, and flushed with the engine's directory before anything is read from it; once
        // the state is loaded it is saved anew. Nothing served from what was found, or
        // acknowledged after it, goes in a crash.
        const log_bytes = try readLog(gpa, ops, log_path, log_found);
        defer gpa.free(log_bytes);
        var engine_buf: sys.PathBuf = undefined;
        try ops.writeFileAtomic(try dir.sub(&engine_buf, "engine"), "log", log_bytes);
        const log_fd = ops.open(log_path, .read_write_create) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        errdefer ops.close(log_fd);
        try datadir.checkPrivateFileWithSys(ops, log_fd);

        var store: Store = .{
            .gpa = gpa,
            .dir = dir,
            .ops = ops,
            .state = state,
            .save = 0,
            .slots = 0,
            .log_fd = log_fd,
            .newest = .a,
            .save_every = save_every,
            .state_buf = state_buf,
            .slot_buf = slot_buf,
            .owns_buffers = owns_buffers,
        };
        switch (try store.load(log_bytes)) {
            // A new state was saved already.
            .fresh => {},
            .loaded => try store.saveNow(),
        }
        return store;
    }

    /// The log's bytes as they read, empty when there is none.
    fn readLog(gpa: std.mem.Allocator, ops: *const sys.Sys, log_path: [:0]const u8, found: bool) OpenError![]u8 {
        if (!found) return gpa.alloc(u8, 0);
        const fd = ops.open(log_path, .read) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        defer ops.close(fd);
        return (try readPrivate(gpa, ops, fd, std.math.maxInt(usize))).?;
    }

    /// The bytes of an open file that must be this user's alone, or null when it holds more than
    /// `most`. The file checked is the one read: its descriptor is, not its path again.
    fn readPrivate(gpa: std.mem.Allocator, ops: *const sys.Sys, fd: sys.Fd, most: usize) OpenError!?[]u8 {
        try datadir.checkPrivateFileWithSys(ops, fd);
        const info = try ops.fstat(fd);
        if (info.size > most) return null;
        const bytes = try gpa.alloc(u8, @intCast(info.size));
        errdefer gpa.free(bytes);
        if (try ops.preadFull(fd, bytes, 0) != bytes.len) return error.ReadFailed;
        return bytes;
    }

    pub fn deinit(self: *Store) void {
        self.ops.close(self.log_fd);
        self.gpa.destroy(self.slot_buf);
        if (self.owns_buffers) {
            self.gpa.free(self.state_buf);
            self.gpa.destroy(self.state);
        }
    }

    const RawFound = union(enum) {
        missing,
        damaged,
        raw: []u8,
    };

    /// The bytes of one saved state file.
    fn readSavedBytes(self: *Store, w: Which) OpenError!RawFound {
        var buf: sys.PathBuf = undefined;
        const p = try self.dir.sub(&buf, fileName(w));
        const fd = self.ops.open(p, .read) catch |err| switch (err) {
            error.NotFound => return .missing,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        defer self.ops.close(fd);
        const bytes = try readPrivate(self.gpa, self.ops, fd, codec.state_size_max) orelse return .damaged;
        return .{ .raw = bytes };
    }

    const Loaded = enum { fresh, loaded };

    const Candidate = struct { which: Which, bytes: []const u8, save_hint: u64 };

    fn peekSaveHint(bytes: []const u8) u64 {
        if (bytes.len < codec.state_header_size) return 0;
        return std.mem.readInt(u64, bytes[64..72], .little);
    }

    /// Rejects any saved file carrying a checksum-verified unsupported format version (even when
    /// the sibling file has a higher save number), without doing a full state decode for known
    /// formats.
    fn checkUnsupportedVersion(self: *Store, bytes: []const u8) OpenError!bool {
        if (bytes.len < codec.state_header_size) return false;
        const fmt = std.mem.readInt(u16, bytes[8..10], .little);
        if (std.mem.indexOfScalar(u16, &codec.state_formats_read, fmt) != null) return false;
        _ = codec.decodeState(bytes, self.state) catch |err| switch (err) {
            error.StateDamaged => return true,
            error.VersionUnsupported => return error.VersionUnsupported,
        };
        return false;
    }

    fn load(self: *Store, log: []const u8) OpenError!Loaded {
        const a = try self.readSavedBytes(.a);
        defer switch (a) {
            .raw => |bytes| self.gpa.free(bytes),
            .missing, .damaged => {},
        };
        const b = try self.readSavedBytes(.b);
        defer switch (b) {
            .raw => |bytes| self.gpa.free(bytes),
            .missing, .damaged => {},
        };

        var cands: [2]Candidate = undefined;
        var n_cands: usize = 0;
        var saw_damaged = false;
        for ([_]struct { w: Which, found: RawFound }{
            .{ .w = .a, .found = a },
            .{ .w = .b, .found = b },
        }) |item| switch (item.found) {
            .missing => {},
            .damaged => saw_damaged = true,
            .raw => |bytes| {
                if (try self.checkUnsupportedVersion(bytes)) {
                    saw_damaged = true;
                    continue;
                }
                if (codec.savedFormat(bytes) == codec.state_format_version) self.newest_format = true;
                cands[n_cands] = .{ .which = item.w, .bytes = bytes, .save_hint = peekSaveHint(bytes) };
                n_cands += 1;
            },
        };

        if (n_cands == 0) {
            if (saw_damaged or log.len != 0) return error.StateDamaged;
            try self.fresh();
            return .fresh;
        }
        // Try the higher save number first (`.a` wins ties) so the common startup path decodes
        // the saved state exactly once inside `codec.replay`, instead of decoding a, b, and replay.
        if (n_cands == 2 and cands[1].save_hint > cands[0].save_hint) {
            std.mem.swap(Candidate, &cands[0], &cands[1]);
        }

        const count = (log.len + slot_size - 1) / slot_size;
        const slices = try self.gpa.alloc([]const u8, count);
        defer self.gpa.free(slices);
        for (slices, 0..) |*s, i| s.* = log[i * slot_size .. @min(log.len, (i + 1) * slot_size)];

        var chosen: Which = undefined;
        var result: codec.Replayed = undefined;
        for (cands[0..n_cands], 0..) |cand, i| {
            if (codec.replay(.none, self.state, cand.bytes, slices)) |r| {
                chosen = cand.which;
                result = r;
                break;
            } else |err| switch (err) {
                error.StateDamaged => if (i + 1 < n_cands) continue else return error.StateDamaged,
                error.LogDamaged => return error.LogDamaged,
                error.VersionUnsupported => return error.VersionUnsupported,
                error.CountersExhausted => return error.CountersExhausted,
            }
        }
        self.save = result.saved.save;
        self.newest = chosen;
        self.slots = result.applied;
        self.replayed = result.applied;
        self.dropped_torn_tail = result.dropped_torn_tail;
        self.migrated = result.migrated;
        if (result.newest_slots) self.newest_format = true;
        self.last_wall_ns = try self.ops.wallNs();
        if (result.applied > 0) {
            if (codec.decodeSlotHeader(slices[result.applied - 1])) |slot| {
                self.last_wall_ns = slot.wall_ns;
            } else |err| switch (err) {
                // Replay read this slot whole.
                error.Torn, error.LogDamaged, error.VersionUnsupported => {},
            }
        }
        return .loaded;
    }

    fn fresh(self: *Store) OpenError!void {
        self.last_wall_ns = try self.ops.wallNs();
        var id: [16]u8 = undefined;
        try self.ops.randomBytes(&id);
        self.state.init(@fromBackingInt(std.mem.readInt(u128, &id, .little)));
        // Never reuse a computer ID that already has a surviving folder or record scope on disk
        // after engine state loss/rebuild (`B20a`).
        const max_seen = try self.maxExistingComputerId();
        if (max_seen >= self.state.next.computer) {
            self.state.next.computer = std.math.add(u64, max_seen, 1) catch return error.CountersExhausted;
        }
        // The first save is written to `a`: `newest` names `b` so that the save goes to `a`.
        self.newest = .b;
        self.save = 0;
        try self.saveNow();
    }

    /// The highest id of a computer whose folder or record remains, 0 when none does. Every
    /// history keeps its records in a directory of its own (`recording.zig`), and a record made
    /// before histories had one lies in `record/` itself: both are read.
    fn maxExistingComputerId(self: *const Store) OpenError!u64 {
        var max_id = @max(try self.maxIdInDir("computers", parseHexComputerFolder), try self.maxIdInDir("record", parseRecordComputerScope));
        const names = try self.namesIn("record");
        defer sys.freeNames(self.gpa, names);
        for (names) |name| {
            if (!isHistoryDir(name)) continue;
            var rel_buf: [64]u8 = undefined;
            const rel = std.fmt.bufPrint(&rel_buf, "record/{s}", .{name}) catch |err| switch (err) {
                error.NoSpaceLeft => unreachable, // a history's name has 33 bytes
            };
            max_id = @max(max_id, try self.maxIdInDir(rel, parseRecordComputerScope));
        }
        return max_id;
    }

    /// The names in `rel` of the data directory, none when it is not there. Freed with
    /// `sys.freeNames`.
    fn namesIn(self: *const Store, rel: []const u8) OpenError![][]u8 {
        var dir_buf: sys.PathBuf = undefined;
        return self.ops.listDir(self.gpa, try self.dir.sub(&dir_buf, rel)) catch |err| switch (err) {
            error.NotFound => &.{},
            error.OutOfMemory => return error.OutOfMemory,
            error.NameTooLong => return error.NameTooLong,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        };
    }

    fn maxIdInDir(self: *const Store, rel: []const u8, comptime parse: fn ([]const u8) ?u64) OpenError!u64 {
        const names = try self.namesIn(rel);
        defer sys.freeNames(self.gpa, names);
        var max_id: u64 = 0;
        for (names) |name| {
            if (parse(name)) |cid| max_id = @max(max_id, cid);
        }
        return max_id;
    }

    /// Whether `name` is the directory of a history's records: `h` and 32 hex digits.
    fn isHistoryDir(name: []const u8) bool {
        if (name.len != 33 or name[0] != 'h') return false;
        for (name[1..]) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return false,
        };
        return true;
    }

    fn parseHexComputerFolder(name: []const u8) ?u64 {
        if (name.len != 18 or !std.mem.startsWith(u8, name, "c-")) return null;
        return std.fmt.parseInt(u64, name[2..], 16) catch null;
    }

    fn parseRecordComputerScope(name: []const u8) ?u64 {
        if (name.len < 2 or name[0] != 'c' or name[1] == '0') return null;
        for (name[1..]) |ch| if (ch < '0' or ch > '9') return null;
        return std.fmt.parseInt(u64, name[1..], 10) catch null;
    }

    /// Writes the input `body`, which `apply` just carried out, to its slot, and flushes it.
    /// `by_new_rule` is what its outputs say (`core.Outputs`).
    /// Returns the wall time the slot holds. A clock that cannot be read fails the write: a slot
    /// never holds a made-up time.
    pub fn append(self: *Store, body: *const core.input.Body, by_new_rule: bool) error{WriteFailed}!i64 {
        const wall_ns = self.ops.wallNs() catch |err| switch (err) {
            error.ClockFailed => return error.WriteFailed,
        };
        const awake_ns = self.ops.awakeNs() catch |err| switch (err) {
            error.ClockFailed => return error.WriteFailed,
        };
        const slot: codec.Slot = .{
            .input = self.state.last_input,
            .save = self.save,
            .history = self.state.history,
            .wall_ns = wall_ns,
            .awake_ns = awake_ns,
        };
        const written = codec.encodeSlot(slot, body, by_new_rule, self.slot_buf) catch |err| switch (err) {
            // A slot holds the largest input: the codec checks it when compiling.
            error.NoSpace => return error.WriteFailed,
        };
        if (codec.slotFormatOf(body, by_new_rule) == codec.slot_format_version) self.newest_format = true;
        @memset(self.slot_buf[written.len..], 0);
        try self.ops.pwriteAll(self.log_fd, self.slot_buf, self.slots * slot_size);
        try self.ops.flush(self.log_fd);
        self.slots += 1;
        self.last_wall_ns = wall_ns;
        return wall_ns;
    }

    /// Saves when the log is long, and at once when the directory holds a format that nothing the
    /// engine holds needs any more: from then on the build before opens it.
    pub fn saveIfDue(self: *Store) error{WriteFailed}!void {
        if (self.slots >= self.save_every or self.leavesNewest()) try self.saveNow();
    }

    /// Whether the build before is kept from the directory by what it holds of the past alone.
    fn leavesNewest(self: *const Store) bool {
        return self.newest_format and codec.formatOf(self.state) != codec.state_format_version;
    }

    /// Saves the whole state; the next slot is the log's first. The build before refuses a directory
    /// where either saved file or any slot of the log, one of an older save too, is of a format it
    /// does not know. So once the state needs none, both files are written and then the log is
    /// emptied (`OldOpens`): no slot of it follows either of them.
    pub fn saveNow(self: *Store) error{WriteFailed}!void {
        try self.saveOnce();
        if (!self.leavesNewest()) return;
        try self.saveOnce();
        try self.ops.truncate(self.log_fd, 0);
        try self.ops.flush(self.log_fd);
        self.newest_format = false;
    }

    /// Saves the whole state in place of the older file.
    fn saveOnce(self: *Store) error{WriteFailed}!void {
        const ops = self.ops;
        const next = std.math.add(u64, self.save, 1) catch |err| switch (err) {
            error.Overflow => return error.WriteFailed,
        };
        const bytes = codec.encodeState(self.state, next, self.state_buf) catch |err| switch (err) {
            error.NoSpace => return error.WriteFailed,
        };
        const target = other(self.newest);
        var tmp_buf: sys.PathBuf = undefined;
        const tmp = self.dir.sub(&tmp_buf, tmp_name) catch |err| switch (err) {
            error.NameTooLong => return error.WriteFailed,
        };
        var dst_buf: sys.PathBuf = undefined;
        const dst = self.dir.sub(&dst_buf, fileName(target)) catch |err| switch (err) {
            error.NameTooLong => return error.WriteFailed,
        };
        var dir_buf: sys.PathBuf = undefined;
        const engine_dir = self.dir.sub(&dir_buf, "engine") catch |err| switch (err) {
            error.NameTooLong => return error.WriteFailed,
        };
        // A file left by a save that failed is written over: the name is fixed and the
        // directory is the engine's alone.
        const fd = ops.open(tmp, .write_create) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
        };
        {
            defer ops.close(fd);
            try ops.writeAll(fd, bytes);
            try ops.flush(fd);
        }
        try ops.rename(tmp, dst);
        try ops.flushDir(engine_dir);
        self.save = next;
        self.newest = target;
        self.slots = 0;
        if (codec.formatOf(self.state) == codec.state_format_version) self.newest_format = true;
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const SimSys = io.sim_sys.SimSys;
const Effect = io.sim_sys.Effect;

test {
    _ = datadir;
}

/// A format of the engine's files that this build does not read, being newer.
pub const Newer = struct {
    what: enum { state, log },
    format: u16,

    /// The newest format of it this build reads.
    pub fn reads(n: Newer) u16 {
        return switch (n.what) {
            .state => codec.state_format_version,
            .log => codec.slot_format_version,
        };
    }
};

/// What a newer Ravine wrote in the data directory `data`, for whoever is told that the directory is
/// refused (`VersionUnsupported`): the saved states first, then the log. Null when neither says so.
/// Nothing is checked but the format each names.
pub fn newerFormat(ops: *const sys.Sys, data: []const u8) ?Newer {
    var newest: ?u16 = null;
    for ([_]Which{ .a, .b }) |w| {
        var header: [codec.state_header_size]u8 = undefined;
        if (!readAt(ops, data, fileName(w), &header, 0)) continue;
        const format = codec.savedFormat(&header);
        if (format > codec.state_format_version) newest = @max(newest orelse 0, format);
    }
    if (newest) |format| return .{ .what = .state, .format = format };
    var at: u64 = 0;
    var header: [codec.slot_header_size]u8 = undefined;
    while (readAt(ops, data, "engine/log", &header, at)) : (at += slot_size) {
        const format = codec.slotFormat(&header);
        if (format > codec.slot_format_version) newest = @max(newest orelse 0, format);
    }
    return .{ .what = .log, .format = newest orelse return null };
}

/// Fills `buf` from `offset` of `rel` in `data`; false when it cannot be, whole.
fn readAt(ops: *const sys.Sys, data: []const u8, rel: []const u8, buf: []u8, offset: u64) bool {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/{s}", .{ data, rel }) catch return false;
    const fd = ops.open(path, .read) catch return false;
    defer ops.close(fd);
    return (ops.preadFull(fd, buf, offset) catch return false) == buf.len;
}

/// Applies to `state` an input that always changes it, and returns it for the log.
fn register(alloc: std.mem.Allocator, state: *core.State) !core.input.Body {
    const body: core.input.Body = .{ .register = .{ .origin = .host } };
    const in = try core.input.fromLog(&body);
    const out = try alloc.create(core.Outputs);
    defer alloc.destroy(out);
    try core.apply(state, &in, out);
    try testing.expect(out.changed);
    return body;
}

/// The state a history reaches after its first `inputs` registers.
fn expectedDigestInto(alloc: std.mem.Allocator, state: *core.State, history: engine.api.HistoryId, inputs: u64) ![32]u8 {
    @memset(std.mem.asBytes(state), 0xAA);
    state.init(history);
    while (state.last_input < inputs) _ = try register(alloc, state);
    return engine.api.digest(core.State, state);
}

const History = struct {
    const inputs_total = 7;
    const save_every = 2;

    /// Inputs whose slot was flushed: what the engine may have acknowledged.
    committed: u64 = 0,
    /// The inputs the store held when a run last opened it: what the engine may have served.
    seen: u64 = 0,
    /// The inputs a run commits before it returns, as an engine the machine stops just after it
    /// acknowledged them, or just after it started for 0; every input when null.
    stop_after: ?u64 = null,

    /// Opens the data directory and its store, and writes inputs until `inputs_total` are in,
    /// saving every `save_every`, so that saves go to `a` and `b` in turn; then saves.
    fn runWith(h: *History, alloc: std.mem.Allocator, ops: *const sys.Sys, buffers: ?Store.Buffers) !void {
        var dir = try datadir.openWithSys(ops, "/data");
        defer dir.release();
        var store = try Store.openWithBuffers(alloc, &dir, save_every, buffers);
        defer store.deinit();
        h.seen = store.state.last_input;
        if (h.stop_after == 0) return;
        var made: u64 = 0;
        while (store.state.last_input < inputs_total) {
            const body = try register(alloc, store.state);
            _ = try store.append(&body, false);
            h.committed = store.state.last_input;
            made += 1;
            if (h.stop_after) |stop| if (made == stop) return;
            try store.saveIfDue();
        }
        try store.saveNow();
    }

    fn run(h: *History, ops: *const sys.Sys) !void {
        return h.runWith(testing.allocator, ops, null);
    }

    const Found = struct { inputs: u64, dropped_torn_tail: bool };

    /// Opens the store again and checks it holds every input committed or served, at most one
    /// more, and exactly the state those inputs make.
    fn checkWith(h: *const History, alloc: std.mem.Allocator, ops: *const sys.Sys, buffers: ?Store.Buffers, expect_state: ?*core.State) !Found {
        var dir = try datadir.openWithSys(ops, "/data");
        defer dir.release();
        var store = try Store.openWithBuffers(alloc, &dir, save_every, buffers);
        defer store.deinit();
        const n = store.state.last_input;
        if (n < h.committed or n < h.seen or n > h.committed + 1) {
            std.debug.print("committed {d}, seen {d}, found {d}\n", .{ h.committed, h.seen, n });
            return error.TestUnexpectedResult;
        }
        const owned = expect_state == null;
        const st = expect_state orelse try alloc.create(core.State);
        defer if (owned) alloc.destroy(st);
        const want = try expectedDigestInto(alloc, st, store.state.history, n);
        try testing.expectEqualSlices(u8, &want, &engine.api.digest(core.State, store.state));
        return .{ .inputs = n, .dropped_torn_tail = store.dropped_torn_tail };
    }

    fn check(h: *const History, ops: *const sys.Sys) !Found {
        return h.checkWith(testing.allocator, ops, null, null);
    }
};

/// What a sweep of every call found.
const Sweep = struct { runs: u64 = 0, struck: u64 = 0 };

/// The calls of a history run with no fault, all of them and by kind.
fn cleanRun() !struct { calls: u64, op_calls: std.EnumArray(io.sim_sys.Op, u64) } {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var h: History = .{};
    try h.run(&ops);
    try testing.expectEqual(@as(u64, History.inputs_total), h.committed);
    try sim.expectNoLeaks();
    return .{ .calls = sim.calls, .op_calls = sim.op_calls };
}

fn sweepOne(alloc: std.mem.Allocator, buffers: Store.Buffers, expect_state: *core.State, seed: u64, k: u64, effect: Effect) !bool {
    var sim: SimSys = .init(alloc, .{ .seed = seed *% 7919 +% k });
    defer sim.deinit();
    sim.fault = .{ .at = k, .effect = effect };
    const ops = sim.ops();
    var h: History = .{};
    if (h.runWith(alloc, &ops, buffers)) |_| {} else |err| switch (err) {
        error.WriteFailed, error.ReadFailed, error.ClockFailed => {},
        else => {
            std.debug.print("call {d} {t}: the run failed with {t}\n", .{ k, effect, err });
            return err;
        },
    }
    const struck = sim.struck;
    try testing.expectEqual(@as(usize, 0), sim.openFds());
    sim.restart();
    _ = h.checkWith(alloc, &ops, buffers, expect_state) catch |err| {
        std.debug.print("call {d} {t}: the store did not open again: {t}\n", .{ k, effect, err });
        return err;
    };
    // The store goes on from there to the end, and keeps all of it.
    try h.runWith(alloc, &ops, buffers);
    try testing.expectEqual(History.Found{ .inputs = History.inputs_total, .dropped_torn_tail = false }, try h.checkWith(alloc, &ops, buffers, expect_state));
    try sim.expectNoLeaks();
    return struck;
}

fn durableStartOne(alloc: std.mem.Allocator, buffers: Store.Buffers, expect_state: *core.State, k: u64, effect: Effect, how: io.sim_sys.Crash, stop: ?u64) !void {
    var sim: SimSys = .init(alloc, .{ .seed = k });
    defer sim.deinit();
    sim.fault = .{ .at = k, .effect = effect };
    const ops = sim.ops();
    var h: History = .{};
    h.runWith(alloc, &ops, buffers) catch |err| switch (err) {
        error.WriteFailed, error.ReadFailed, error.ClockFailed => {},
        else => return err,
    };
    try testing.expect(sim.struck and !sim.crashed);
    h.stop_after = stop;
    h.runWith(alloc, &ops, buffers) catch |err| {
        std.debug.print("call {d} {t}: the start after it failed with {t}\n", .{ k, effect, err });
        return err;
    };
    sim.crashAs(how);
    sim.restart();
    h.stop_after = null;
    _ = h.checkWith(alloc, &ops, buffers, expect_state) catch |err| {
        std.debug.print("call {d} {t}, then {t} after {?d} inputs: {t}\n", .{ k, effect, how, stop, err });
        return err;
    };
    try h.runWith(alloc, &ops, buffers);
    try testing.expectEqual(History.Found{ .inputs = History.inputs_total, .dropped_torn_tail = false }, try h.checkWith(alloc, &ops, buffers, expect_state));
    try sim.expectNoLeaks();
}

/// Runs `step` on each of `total_tasks` tasks, on workers that each have buffers of a store of
/// their own.
fn runStoreWorkers(
    comptime Thread: type,
    total_tasks: usize,
    ctx: anytype,
    comptime step: fn (@TypeOf(ctx), std.mem.Allocator, Store.Buffers, *core.State, usize) anyerror!bool,
) !Sweep {
    const parallel = @import("recorder").parallel_test;
    const n_workers = parallel.workersFor(Thread, total_tasks);
    const Ctx = @TypeOf(ctx);
    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        runs: u64 = 0,
        struck: u64 = 0,
        err: ?anyerror = null,

        fn run(self: *@This(), c: Ctx, tot: usize, next: *std.atomic.Value(usize), fail_flag: *std.atomic.Value(bool)) void {
            var pool = parallel.PoolAllocator.init(self.dbg.allocator());
            defer pool.deinit();
            const alloc = pool.allocator();
            const st = alloc.create(core.State) catch |err| {
                self.err = err;
                fail_flag.store(true, .release);
                return;
            };
            defer alloc.destroy(st);
            const sb = alloc.alloc(u8, codec.state_size_max) catch |err| {
                self.err = err;
                fail_flag.store(true, .release);
                return;
            };
            defer alloc.free(sb);
            const exp = alloc.create(core.State) catch |err| {
                self.err = err;
                fail_flag.store(true, .release);
                return;
            };
            defer alloc.destroy(exp);
            const buffers: Store.Buffers = .{ .state = st, .state_buf = sb };
            while (!fail_flag.load(.acquire)) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= tot) return;
                const struck = step(c, alloc, buffers, exp, idx) catch |err| {
                    self.err = err;
                    fail_flag.store(true, .release);
                    return;
                };
                self.runs += 1;
                self.struck += @intFromBool(struck);
            }
        }
    };
    const State = struct {
        states: [parallel.workers_max]Worker = @splat(.{}),
        ctx: Ctx,
        tot: usize,
        next: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),

        fn work(raw: *anyopaque, i: usize) void {
            const s: *@This() = @ptrCast(@alignCast(raw));
            s.states[i].run(s.ctx, s.tot, &s.next, &s.failed);
        }
    };
    var st: State = .{ .ctx = ctx, .tot = total_tasks };
    try parallel.onThreads(Thread, n_workers, &st, State.work);
    // Deinit each worker's DebugAllocator serially after join so leak reporting cannot race on
    // Zig's test runner log counter.
    var leaked = false;
    for (st.states[0..n_workers]) |*s| {
        switch (s.dbg.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
    }
    var found: Sweep = .{};
    for (st.states[0..n_workers]) |*s| {
        if (s.err) |err| return err;
        found.runs += s.runs;
        found.struck += s.struck;
    }
    if (leaked) return error.MemoryLeak;
    return found;
}

test "a failure or a crash at any call never bricks the store, nor loses a committed input" {
    const seeds = [_]u64{ 1, 2, 3 };
    const calls_total: usize = @intCast((try cleanRun()).calls);
    const effects = std.enums.values(Effect);
    const total_tasks: usize = seeds.len * calls_total * effects.len;
    const found = try runStoreWorkers(std.Thread, total_tasks, calls_total, struct {
        fn step(calls_n: usize, alloc: std.mem.Allocator, buffers: Store.Buffers, exp: *core.State, idx: usize) !bool {
            const e_idx = idx % effects.len;
            const rem = idx / effects.len;
            const k: u64 = (rem % calls_n) + 1;
            const seed = seeds[rem / calls_n];
            return sweepOne(alloc, buffers, exp, seed, k, effects[e_idx]);
        }
    }.step);
    try testing.expectEqual(found.runs, found.struck);
}

test "a slot cut short by a crash is dropped, and every slot before it kept" {
    // Cuts inside the slot's checksum, before its input's number, at the end of its header, and
    // in its body: a register's slot is a header and two bytes.
    const cuts = [_]u64{ 1, 31, 40, codec.slot_header_size - 1, codec.slot_header_size + 1 };
    for (1..History.inputs_total + 1) |i| for (cuts) |cut| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.fault = .{ .at = i, .op = .pwrite, .effect = .torn, .cut = cut };
        const ops = sim.ops();
        var h: History = .{};
        try testing.expectError(error.WriteFailed, h.run(&ops));
        try testing.expectEqual(@as(u64, i - 1), h.committed);
        sim.restart();
        // Dropped; or, when the bytes of an older slot left under the cut match the new ones,
        // whole and replayed as the input it is. A cut before the input's number always tears.
        const found = try h.check(&ops);
        try testing.expect(found.dropped_torn_tail != (found.inputs == i));
        if (cut <= 40) try testing.expect(found.dropped_torn_tail);
        try h.run(&ops);
        try testing.expect(!(try h.check(&ops)).dropped_torn_tail);
        try sim.expectNoLeaks();
    };
}

test "a save left half written by a stop is removed on start and never read" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var h: History = .{};
    try h.run(&ops);
    sim.writeDurable("/data/engine/state.tmp", "a save cut short");
    try testing.expectEqual(@as(u64, History.inputs_total), (try h.check(&ops)).inputs);
    try testing.expect(!sim.exists("/data/engine/state.tmp"));
    try sim.expectNoLeaks();
}

test "a crash while the first save is written leaves a data directory that opens" {
    for (std.enums.values(Effect)) |effect| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        // The first write of a fresh data directory, after its layout, is its first save.
        sim.fault = .{ .at = 2, .op = .write, .effect = effect };
        const ops = sim.ops();
        var h: History = .{};
        try testing.expectError(error.WriteFailed, h.run(&ops));
        try testing.expect(sim.struck);
        sim.restart();
        try testing.expectEqual(History.Found{ .inputs = 0, .dropped_torn_tail = false }, try h.check(&ops));
        try sim.expectNoLeaks();
    }
}

test "a start after a failed call makes what it finds durable before it commits more" {
    // The engine stopped on a failed call, and starts again on the same machine with its cache
    // intact: what the failed run left there reads as if durable. Then the machine stops, just
    // after the start, after one more input committed, or after all of them.
    const total = (try cleanRun()).calls;
    const effs = [_]Effect{ .fail, .fail_partial, .fail_dropping };
    const crashes = std.enums.values(io.sim_sys.Crash);
    const stops = [_]?u64{ 0, 1, null };
    const total_tasks: usize = @as(usize, @intCast(total)) * effs.len * crashes.len * stops.len;
    const found = try runStoreWorkers(std.Thread, total_tasks, {}, struct {
        fn step(_: void, alloc: std.mem.Allocator, buffers: Store.Buffers, exp: *core.State, idx: usize) !bool {
            const s_idx = idx % stops.len;
            const r1 = idx / stops.len;
            const c_idx = r1 % crashes.len;
            const r2 = r1 / crashes.len;
            const e_idx = r2 % effs.len;
            const k: u64 = (r2 / effs.len) + 1;
            try durableStartOne(alloc, buffers, exp, k, effs[e_idx], crashes[c_idx], stops[s_idx]);
            return true;
        }
    }.step);
    try testing.expectEqual(total * 3 * crashes.len * 3, found.runs);
}

test "B4: readSaved checks permissions on the opened descriptor without path TOCTOU" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var h: History = .{};
    try h.run(&ops);
    sim.chmod("/data/engine/state.a", 0o644);
    {
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        if (Store.open(testing.allocator, &dir, History.save_every)) |opened| {
            var s = opened;
            s.deinit();
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.InsecurePermissions, err);
    }
    try sim.expectNoLeaks();
}

test "a flush that fails stops the history, and a crash after it loses nothing committed" {
    // A failed flush may have dropped what it covered: the store never takes it as done.
    const clean = try cleanRun();
    for ([_]io.sim_sys.Op{ .flush, .flush_dir }) |op| for (1..clean.op_calls.get(op) + 1) |k| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.fault = .{ .at = k, .op = op, .effect = .fail_dropping };
        const ops = sim.ops();
        var h: History = .{};
        try testing.expectError(error.WriteFailed, h.run(&ops));
        try testing.expect(sim.struck);
        sim.crash();
        sim.restart();
        _ = try h.check(&ops);
        try h.run(&ops);
        try testing.expectEqual(History.Found{ .inputs = History.inputs_total, .dropped_torn_tail = false }, try h.check(&ops));
        try sim.expectNoLeaks();
    };
}

test "a log taken away beside a save is damage, never an empty log" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    // Two saves, then one input in the log after the second.
    var h: History = .{ .stop_after = 3 };
    try h.run(&ops);
    try testing.expectEqual(@as(u64, 3), h.committed);
    sim.removeDurable("/data/engine/log");
    try testing.expectError(error.LogDamaged, h.check(&ops));
    try testing.expect(!sim.exists("/data/engine/log"));
    try sim.expectNoLeaks();
}

test "a new store's last wall time is the time it started" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var dir = try datadir.openWithSys(&ops, "/data");
    defer dir.release();
    var store = try Store.open(testing.allocator, &dir, History.save_every);
    defer store.deinit();
    try testing.expectEqual(@as(usize, 0), store.replayed);
    try testing.expectEqual(sim.wall_ns, store.last_wall_ns);
}

test "B20a: a new store gives no id of a computer whose record remains, in any history or at the top" {
    const cases = [_]struct { kept: []const []const u8, next: u64 }{
        .{ .kept = &.{}, .next = 1 },
        .{ .kept = &.{"/data/record/c7"}, .next = 8 },
        .{ .kept = &.{ "/data/record/h0000000000000000000000000000002a/c7", "/data/record/h0000000000000000000000000000002a/engine" }, .next = 8 },
        // The highest of every history, of the top and of the folders.
        .{ .kept = &.{ "/data/record/h0000000000000000000000000000002a/c12", "/data/record/hffffffffffffffffffffffffffffffff/c3", "/data/record/c5", "/data/computers/c-0000000000000009" }, .next = 13 },
        // A name that is neither a history's nor a computer's says nothing of an id.
        .{ .kept = &.{ "/data/record/h2a/c40", "/data/record/h0000000000000000000000000000002A/c41", "/data/record/h0000000000000000000000000000002a/c042" }, .next = 1 },
    };
    for (cases) |c| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        for (c.kept) |path| sim.mkdirDurable(path);
        const ops = sim.ops();
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        var store = try Store.open(testing.allocator, &dir, History.save_every);
        defer store.deinit();
        try testing.expectEqual(c.next, store.state.next.computer);
    }
}

noinline fn applyValidatedRaw(state: *core.State, raw: *const core.input.Raw, out: *core.Outputs) !void {
    const in = try core.input.validate(raw);
    try core.apply(state, &in, out);
}

noinline fn encodeValidatedSlotV6(raw: *const core.input.Raw, slot: codec.Slot, out: *[slot_size]u8) !void {
    const in = try core.input.validate(raw);
    @memset(out, 0);
    _ = try codec.encodeSlotV6(slot, &in.body, out);
}

noinline fn encodeSealed(req: *const engine.api.SealedRequest, buf: []u8) ![]u8 {
    return engine.api.encodeToBuffer(engine.api.SealedRequest, req, buf);
}

test "a log with a slot of a newer format says so, and one without says nothing" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    try testing.expectEqual(null, newerFormat(&ops, "/data"));
    sim.mkdirDurable("/data");
    sim.mkdirDurable("/data/engine");
    const log = try testing.allocator.alloc(u8, 3 * slot_size);
    defer testing.allocator.free(log);
    @memset(log, 0);
    sim.writeDurable("/data/engine/log", log);
    try testing.expectEqual(null, newerFormat(&ops, "/data"));
    std.mem.writeInt(u16, log[slot_size + 32 ..][0..2], codec.slot_format_version + 1, .little);
    sim.writeDurable("/data/engine/log", log);
    try testing.expectEqual(Newer{ .what = .log, .format = codec.slot_format_version + 1 }, newerFormat(&ops, "/data"));
}

test "a v11 saved state and v6 log slot migrate cleanly to today's format on disk while a newer one and layout 2 fail closed" {
    const api = engine.api;
    const ids = core.ids;

    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();

    // Seed a real state with a computer, checkpoint, secret metadata, and history via Store + core.
    const history_id: ids.HistoryId = blk: {
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        var store = try Store.open(testing.allocator, &dir, 100);
        defer store.deinit();
        const hid = store.state.history;

        const out = try testing.allocator.create(core.Outputs);
        defer testing.allocator.destroy(out);
        const req_buf = try testing.allocator.create(api.SealedRequest);
        defer testing.allocator.destroy(req_buf);
        const call_buf = try testing.allocator.alloc(u8, 4096);
        defer testing.allocator.free(call_buf);
        const raw_buf = try testing.allocator.create(core.input.Raw);
        defer testing.allocator.destroy(raw_buf);

        raw_buf.* = .{ .frame = .{
            .origin = .host,
            .header = .{ .version = api.version, .kind = .register, .body_size = 0, .body_crc = api.crc32c(""), .session = 0, .number = 0 },
            .sealed = "",
        } };
        try applyValidatedRaw(store.state, raw_buf, out);
        const sess = store.state.sessions.items[0].id;

        var req_num: u64 = 1;
        req_buf.* = .{
            .history = hid,
            .call = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("box"), .network_mode = .limited } } },
        };
        const setup_bytes = try encodeSealed(req_buf, call_buf);
        raw_buf.* = .{ .frame = .{
            .origin = .host,
            .header = .{ .version = api.version, .kind = .request, .body_size = @intCast(setup_bytes.len), .body_crc = api.crc32c(setup_bytes), .session = ids.raw(sess), .number = req_num },
            .sealed = setup_bytes,
        } };
        req_num += 1;
        try applyValidatedRaw(store.state, raw_buf, out);
        const comp_id = store.state.computers.items[0].id;
        raw_buf.* = .{ .driver = .{ .effect = out.effects.items[0].id, .op = out.effects.items[0].op, .outcome = .ok } };
        try applyValidatedRaw(store.state, raw_buf, out);

        // Add a secret (metadata + digest in core state).
        req_buf.* = .{
            .history = hid,
            .call = .{ .secrets = .{ .add = .{
                .name = try api.SecretName.init("api-key"),
                .allowed_hosts = blk_h: {
                    var hs: api.SecretHosts = .{};
                    try hs.append(try api.Host.init("api.example.com"));
                    break :blk_h hs;
                },
                .value_digest = @splat(0x42),
            } } },
        };
        const sec_bytes = try encodeSealed(req_buf, call_buf);
        raw_buf.* = .{ .frame = .{
            .origin = .host,
            .header = .{ .version = api.version, .kind = .request, .body_size = @intCast(sec_bytes.len), .body_crc = api.crc32c(sec_bytes), .session = ids.raw(sess), .number = req_num },
            .sealed = sec_bytes,
        } };
        req_num += 1;
        try applyValidatedRaw(store.state, raw_buf, out);

        // Create and finish a checkpoint on `box`.
        req_buf.* = .{
            .history = hid,
            .call = .{ .checkpoints = .{ .create = .{ .computer = comp_id, .label = try api.Label.init("before-upgrade") } } },
        };
        const ck_bytes = try encodeSealed(req_buf, call_buf);
        raw_buf.* = .{ .frame = .{
            .origin = .host,
            .header = .{ .version = api.version, .kind = .request, .body_size = @intCast(ck_bytes.len), .body_crc = api.crc32c(ck_bytes), .session = ids.raw(sess), .number = req_num },
            .sealed = ck_bytes,
        } };
        req_num += 1;
        try applyValidatedRaw(store.state, raw_buf, out);
        raw_buf.* = .{ .driver = .{ .effect = out.effects.items[0].id, .op = out.effects.items[0].op, .outcome = .ok } };
        try applyValidatedRaw(store.state, raw_buf, out);

        // Persist this state as a genuine v11 save (save 5) in state.a, remove state.b, and
        // write one genuine v6 log slot after save 5 (allowing a host on `box`).
        const v11_buf = try testing.allocator.alloc(u8, codec.state_size_max);
        defer testing.allocator.free(v11_buf);
        const v11_bytes = try codec.encodeStateV11(store.state, 5, v11_buf);

        req_buf.* = .{
            .history = hid,
            .call = .{ .network = .{ .allow_host = .{ .computer = comp_id, .host = try api.Host.init("migrated.example") } } },
        };
        const allow_bytes = try encodeSealed(req_buf, call_buf);
        raw_buf.* = .{ .frame = .{
            .origin = .host,
            .header = .{ .version = api.version, .kind = .request, .body_size = @intCast(allow_bytes.len), .body_crc = api.crc32c(allow_bytes), .session = ids.raw(sess), .number = req_num },
            .sealed = allow_bytes,
        } };
        const v6_slot_buf = try testing.allocator.create([slot_size]u8);
        defer testing.allocator.destroy(v6_slot_buf);
        try encodeValidatedSlotV6(raw_buf, .{
            .input = store.state.last_input + 1,
            .save = 5,
            .history = hid,
            .wall_ns = 9_999,
            .awake_ns = 1_111,
        }, v6_slot_buf);

        try ops.writeFileAtomic("/data/engine", "state.a", v11_bytes);
        try ops.unlink("/data/engine/state.b");
        try ops.writeFileAtomic("/data/engine", "log", v6_slot_buf);
        break :blk hid;
    };

    // Reopen Store: must decode v11 + replay v6 slot, report migrated == true, preserve all state,
    // and atomically persist a checkpoint of the format this build writes to state.b!
    const expected_event_seq: u64 = blk: {
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        var store = try Store.open(testing.allocator, &dir, 100);
        defer store.deinit();

        try testing.expect(store.migrated);
        try testing.expectEqual(@as(usize, 1), store.replayed);
        try testing.expectEqual(history_id, store.state.history);
        try testing.expectEqual(@as(u16, 1), store.state.computers.len);
        try testing.expectEqualStrings("box", store.state.computers.items[0].name.slice());
        try testing.expect(store.state.computers.items[0].last_checkpoint != null);
        try testing.expectEqual(@as(u16, 1), store.state.secrets.len);
        try testing.expectEqualStrings("api-key", store.state.secrets.items[0].name.slice());
        try testing.expectEqual(@as(u16, 1), store.state.operations.len);
        try store.state.check();

        // Confirm the freshly persisted checkpoint (state.b, save 6) is written in that format!
        const persisted = sim.contents("/data/engine/state.b").?;
        try testing.expectEqual(codec.state_format_uncaused, std.mem.readInt(u16, persisted[8..10], .little));
        try testing.expectEqual(@as(u64, 6), std.mem.readInt(u64, persisted[64..72], .little));
        break :blk store.state.ring.last;
    };

    // Reopen a second time: loads that checkpoint directly (`migrated == false`), preserving everything.
    {
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        var store = try Store.open(testing.allocator, &dir, 100);
        defer store.deinit();

        try testing.expect(!store.migrated);
        try testing.expectEqual(history_id, store.state.history);
        try testing.expectEqual(expected_event_seq, store.state.ring.last);
        try testing.expectEqual(@as(u16, 1), store.state.computers.len);
        try testing.expectEqual(@as(u16, 1), store.state.secrets.len);
        try testing.expect(store.state.computers.items[0].last_checkpoint != null);
    }

    // A newer state format with valid checksum fails closed with error.VersionUnsupported.
    {
        const latest = try testing.allocator.dupe(u8, sim.contents("/data/engine/state.a").?);
        defer testing.allocator.free(latest);
        std.mem.writeInt(u16, latest[8..10], codec.state_format_version + 1, .little);
        codec.resealState(latest);
        try testing.expectEqual(null, newerFormat(&ops, "/data"));
        try ops.writeFileAtomic("/data/engine", "state.a", latest);
        try testing.expectEqual(Newer{ .what = .state, .format = codec.state_format_version + 1 }, newerFormat(&ops, "/data"));
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        if (Store.open(testing.allocator, &dir, 100)) |opened| {
            var unexpected = opened;
            unexpected.deinit();
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.VersionUnsupported, err);
    }

    // Newer data directory layout ("ravine-data 2\n") fails closed with error.VersionUnsupported.
    try ops.writeFileAtomic("/data", "LAYOUT", "ravine-data 2\n");
    if (datadir.openWithSys(&ops, "/data")) |opened| {
        var unexpected = opened;
        unexpected.release();
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.VersionUnsupported, err);
}
