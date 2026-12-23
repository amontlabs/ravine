//! `journal.place`: where the disk's journal was when a run last followed all that its log holds. By it a
//! start knows whether the log it finds was followed.
//!
//! A guest's root can write a journal of its own into a file, whose data it is for the observer, and have
//! the disk name that file as its journal: the next start writes its log back, and nobody followed it. That
//! start says so by one `journal` gap, before it says that the log was written back.
//!
//! The file is one line: the runs of the journal's blocks in the order of the log, each as its first block
//! and how many (`32+4096 90000+100`), or `nobody`. The runs are there themselves, and no number made of
//! them, which a guest could find another journal for.
//!
//! The order of the writes (`Observer.placeAtStart`, `Observer.keepPlace`). Each is on the drive before
//! what comes after it, so that a crash between two costs one gap too many at most, and never one:
//!
//! 1. A start that finds a log the file does not say was followed says the gap, and writes `nobody`. Only
//!    then does the guest run.
//! 2. Once the guest's kernel is done with that log, by the superblock it writes, the runs are written: what
//!    the log holds from then on is told by this run, or is a gap of it. A start that finds an empty log
//!    writes them before the guest runs.
//! 3. The write that moves the journal is a gap, and is answered once `nobody` is written: what the guest
//!    writes after it is followed by nobody, also when it moves the journal back.
//! 4. A run whose observer does not start, or cannot read the journal, writes `nobody` before the guest runs.
//!
//! So a move is said by the run that sees it and by the next start that finds a log, and by none after it.
//!
//! A file that cannot be read says nothing of any log: the start says the gap whatever log it finds. One
//! that cannot be written is a gap too, as the next start may believe what it said before.

const std = @import("std");
const io_mod = @import("io.zig");
const chain = @import("chain.zig");

const StorageIo = io_mod.StorageIo;
const Error = io_mod.Error;

const nobody = "nobody";

/// The most runs a journal has here (`Observer.openJournal`), and room for each as it is written.
pub const runs_max = 64;
const run_text_max = 32;

/// The runs of a journal's blocks, as the file has them.
pub const Text = struct {
    buf: [runs_max * run_text_max + 1]u8 = undefined,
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
    /// All that the log of these runs holds was followed.
    followed: []const u8,
};

fn read(s: StorageIo, text: *Text) Error!Last {
    const h = s.open(chain.journal_place) catch |err| switch (err) {
        error.NotFound => return .none,
        error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
    };
    defer s.close(h);
    text.len = try s.pread(h, &text.buf, 0);
    const line = std.mem.trimEnd(u8, text.slice(), "\n");
    return if (std.mem.eql(u8, line, nobody)) .nobody else .{ .followed = line };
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
    ctx: *anyopaque,
    /// Hears why the file could not be read, or written.
    failed: *const fn (*anyopaque, what: []const u8, err: Error) void,

    /// What the file says, its runs in `text`; null when it cannot be read.
    pub fn last(k: *const Keeper, text: *Text) ?Last {
        return read(k.s, text) catch |err| {
            k.failed(k.ctx, "read", err);
            return null;
        };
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
        const end = std.fmt.bufPrint(line.buf[line.len..], "\n", .{}) catch |err| switch (err) {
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
    const old = "32+16\n";
    for (std.enums.values(io_mod.Crash)) |how| for ([_]bool{ false, true }) |there| for (1..40) |call| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, call);
        defer sim.deinit();
        const k: Keeper = .{ .s = sim.storage(), .ctx = &sim, .failed = quiet };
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
        const is_new = if (now) |n| std.mem.eql(u8, n, "90+100 7+3\n") else false;
        const is_old = if (now) |n| there and std.mem.eql(u8, n, old) else !there;
        try testing.expect(if (done) is_new else is_new or is_old);
        if (done) break;
    } else return error.TestUnexpectedResult;
}
