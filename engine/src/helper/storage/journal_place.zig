//! `journal.place`: where the disk's journal was when a run last followed all that its log holds. By it a
//! start knows whether the log it finds was followed.
//!
//! A guest's root can write a journal of its own into a file, whose data it is for the observer, and have
//! the disk name that file as its journal: the next start writes its log back, and nobody followed it. That
//! start says so by one `journal` gap, before it says that the log was written back.
//!
//! The file is one line: the runs of the journal's blocks in the order of the log, each as its first block
//! and how many, then the newest checkpoint as that was written (`32+4096 90000+100 since 7`), or `nobody`.
//! The runs are there themselves, and no number made of them, which a guest could find another journal for.
//!
//! The order of the writes (`Observer.placeAtStart`, `Observer.keepPlace`). Each is on the drive before
//! what comes after it. When the helper ends between two, the next start says one gap too many at most, and
//! never one too few. A power loss is not held to that: the disk may then be older than this file, so a log
//! that the guest had ended, and had not flushed, may be back, and nothing says so:
//!
//! 1. A start that finds a log the file does not say was followed says the gap, and writes `nobody`. Only
//!    then does the guest run.
//! 2. Once the guest's kernel is done with that log, by the superblock it writes, the runs are written: what
//!    the log holds from then on is told by this run, or is a gap of it. A start that finds an empty log
//!    writes them before the guest runs.
//! 3. The write that moves the journal is a gap, and is answered once `nobody` is written: what the guest
//!    writes after it is followed by nobody, also when it moves the journal back.
//! 4. A run whose observer does not start, or cannot read the journal, writes `nobody` before the guest runs.
//! 5. A restore of a checkpoint that is not newer than the runs are writes `nobody` before the disk it brings
//!    back is live: that one may be from a time when nobody followed its log, wherever its journal is.
//!
//! So a move is said by the run that sees it and by the next start that finds a log, and by none after it.
//!
//! A fork's disk has an empty log: the host wrote it back as it made the disk. Where nobody followed that
//! log in the parent, the fork's file says `nobody, written back`, and its first start says the gap.
//!
//! A file that cannot be read says nothing of any log: the start says the gap whatever log it finds. One
//! that cannot be written is a gap too, as the next start may believe what it said before.

const std = @import("std");
const io_mod = @import("io.zig");
const chain = @import("chain.zig");

const StorageIo = io_mod.StorageIo;
const Error = io_mod.Error;

const nobody = "nobody";
/// The line of a fork whose parent's log nobody followed, which the host wrote back.
pub const forked_unfollowed = "nobody, written back\n";

/// The most runs a journal has here (`Observer.openJournal`), and room for each as it is written.
pub const runs_max = 64;
const run_text_max = 32;
const since_text = " since ";
const since_max = since_text.len + 21;

/// The runs of a journal's blocks, as the file has them.
pub const Text = struct {
    buf: [runs_max * run_text_max + since_max]u8 = undefined,
    len: usize = 0,

    pub fn slice(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }

    /// Adds the run that comes next in the order of the log. There is room for `runs_max` of them.
    pub fn add(t: *Text, first: u64, len: u64) void {
        const sep: []const u8 = if (t.len == 0) "" else " ";
        const one = std.fmt.bufPrint(t.buf[t.len..], "{s}{d}+{d}", .{ sep, first, len }) catch |err| switch (err) {
            error.NoSpaceLeft => return,
        };
        t.len += one.len;
    }
};

/// What the file says.
pub const Last = union(enum) {
    /// There is none: the disk's first start, or its first since computers have one.
    none,
    nobody,
    /// Nobody followed the log that the host wrote back as it made this disk.
    written_back,
    /// All that the log of these runs holds was followed.
    followed: []const u8,
};

/// What the file says, and up to which checkpoint it does not speak for the log.
const Said = struct { last: Last, since: u64 = 0 };

fn read(s: StorageIo, text: *Text) Error!Said {
    const h = s.open(chain.journal_place) catch |err| switch (err) {
        error.NotFound => return .{ .last = .none },
        error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
    };
    defer s.close(h);
    text.len = try s.pread(h, &text.buf, 0);
    const line = std.mem.trimEnd(u8, text.slice(), "\n");
    if (std.mem.eql(u8, line, nobody)) return .{ .last = .nobody };
    if (std.mem.eql(u8, text.slice(), forked_unfollowed)) return .{ .last = .written_back };
    const end = std.mem.indexOf(u8, line, since_text) orelse return error.Failed;
    const since = std.fmt.parseInt(u64, line[end + since_text.len ..], 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => return error.Failed,
    };
    return .{ .last = .{ .followed = line[0..end] }, .since = since };
}

/// Whether the log that the disk had at `checkpoint` was followed, as far as the file says.
fn followedAt(s: StorageIo, checkpoint: u64) Error!bool {
    var text: Text = .{};
    const said = try read(s, &text);
    return switch (said.last) {
        .none => true,
        .nobody, .written_back => false,
        .followed => checkpoint > said.since,
    };
}

/// Whether a fork of `checkpoint` holds what a log gave that nobody followed, or may.
pub fn doubted(s: StorageIo, checkpoint: u64) bool {
    return !(followedAt(s, checkpoint) catch |err| switch (err) {
        error.NoSpace, error.NotFound, error.AlreadyExists, error.Failed, error.Crashed => false,
    });
}

/// A restore of `checkpoint` is about to make the disk of that time the live one.
pub fn restoring(s: StorageIo, checkpoint: u64) Error!void {
    var text: Text = .{};
    const said = read(s, &text) catch |err| switch (err) {
        // The next start does not read it either, and says so.
        error.NoSpace, error.NotFound, error.AlreadyExists, error.Failed => return,
        error.Crashed => return err,
    };
    switch (said.last) {
        // A fork that has not started says the gap at its first start, whatever log that finds. `nobody`
        // would have it say none, for the log it has is empty.
        .none, .nobody, .written_back => {},
        .followed => if (checkpoint <= said.since) try put(s, nobody ++ "\n"),
    }
}

/// After a crash the file is the old one or the new one; it is the new one once this returns.
fn put(s: StorageIo, text: []const u8) Error!void {
    try s.unlinkIfThere(chain.journal_place_tmp);
    {
        const h = try s.create(chain.journal_place_tmp, true);
        defer s.close(h);
        try s.pwrite(h, text, 0);
        try s.fullsync(h);
    }
    try s.rename(chain.journal_place_tmp, chain.journal_place);
    try s.syncDir();
}

/// The file of a computer that runs, for its observer.
pub const Keeper = struct {
    s: StorageIo,
    /// The store's newest checkpoint.
    newest: *const u64,
    ctx: *anyopaque,
    /// Hears why the file could not be read, or written.
    failed: *const fn (*anyopaque, what: []const u8, err: Error) void,

    /// What the file says, its runs in `text`; null when it cannot be read.
    pub fn last(k: *const Keeper, text: *Text) ?Last {
        const said = read(k.s, text) catch |err| {
            k.failed(k.ctx, "read", err);
            return null;
        };
        return said.last;
    }

    /// Writes that the log of the journal of these runs is followed, or with null that nobody follows one.
    /// False when it could not.
    pub fn keep(k: *const Keeper, runs: ?*const Text) bool {
        k.write(runs) catch |err| {
            k.failed(k.ctx, "written", err);
            return false;
        };
        return true;
    }

    fn write(k: *const Keeper, runs: ?*const Text) Error!void {
        const t = runs orelse return put(k.s, nobody ++ "\n");
        var line = t.*;
        // Nothing says that nobody followed the log before the file's first line.
        const since = if (try k.s.exists(chain.journal_place)) k.newest.* else 0;
        const end = std.fmt.bufPrint(line.buf[line.len..], since_text ++ "{d}\n", .{since}) catch |err| switch (err) {
            error.NoSpaceLeft => return error.Failed,
        };
        line.len += end.len;
        try put(k.s, line.slice());
    }
};

const testing = std.testing;

/// Hears nothing.
pub fn quiet(_: *anyopaque, _: []const u8, _: Error) void {}

test "after a crash at every call of a write, the file is what it was or what was written" {
    const old = "32+16 since 0\n";
    const newest: u64 = 7;
    for (std.enums.values(io_mod.Crash)) |how| for ([_]bool{ false, true }) |there| for (1..40) |call| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, call);
        defer sim.deinit();
        const k: Keeper = .{ .s = sim.storage(), .newest = &newest, .ctx = &sim, .failed = quiet };
        if (there) try sim.writeDurable(chain.journal_place, old);
        // Left by a write that was cut, and longer than what comes.
        try sim.writeDurable(chain.journal_place_tmp, "1+2 3+4 5+6 7+8 9+10 11+12\n");
        sim.fault = .{ .at = call, .effect = .crash, .crash = how };
        var runs: Text = .{};
        runs.add(90, 100);
        runs.add(7, 3);
        const wrote = k.write(&runs);
        const done = !sim.struck;
        sim.restart();
        if (done) try wrote;
        const now = sim.contents(chain.journal_place);
        const is_new = if (now) |n| std.mem.eql(u8, n, if (there) "90+100 7+3 since 7\n" else "90+100 7+3 since 0\n") else false;
        const is_old = if (now) |n| there and std.mem.eql(u8, n, old) else !there;
        try testing.expect(if (done) is_new else is_new or is_old);
        if (done) break;
    } else return error.TestUnexpectedResult;
}
