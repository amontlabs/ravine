//! `journal.place`: where the disk's journal was at its first start, by which a later start knows a log
//! that was moved there (`observer.zig`).
//!
//! The file is one line: the runs of the journal's blocks in the order of the log, each as its first block
//! and how many (`32+4096 90000+100`). They are there themselves, and no number made of them, which a guest
//! could find another journal for.

const std = @import("std");

/// The most runs a journal has here (`Observer.openJournal`), and room for each as it is written.
pub const runs_max = 64;
const run_text_max = 32;
pub const text_max = runs_max * run_text_max;

/// The runs of a journal's blocks, as the file has them.
pub const Text = struct {
    buf: [text_max]u8 = undefined,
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
