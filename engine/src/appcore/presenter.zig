//! What a window shows of the engines it follows: a feed for each computer of each host, which the C
//! interface reads into memory the window keeps, at the pace the window draws. Whoever reads a host's
//! records settles them into its feeds (`feed.Reading`).

const std = @import("std");
const io = @import("io");
const feed = @import("feed.zig");
const grain = @import("grain.zig");
const line_places = @import("line_places.zig");
const receipt_cut = @import("receipt_cut.zig");
const record_log = @import("record_log.zig");
const stratum = @import("stratum.zig");

const Feed = feed.Feed;

/// What a bench is asked for (`RavineGrainReq`).
pub const GrainRequest = extern struct {
    computer: u64,
    /// The first moment drawn and the last.
    t0_ns: i64,
    t1_ns: i64,
    /// The receipt drawn: from this checkpoint, 0 for the one before, to this one. Both 0 for the record.
    from_checkpoint: u64,
    to_checkpoint: u64,
    host: u32,
    /// The last column holds what came after `t1_ns` too.
    keeps_later: bool,
    reserved: [3]u8 = @splat(0),
};

pub const Error = error{ OutOfMemory, UnknownComputer, UnknownReceipt };

pub const Presenter = struct {
    gpa: std.mem.Allocator,
    hosts: []std.AutoArrayHashMapUnmanaged(u64, *Feed),

    /// Opens one of the hosts `config` lists, a JSON object: `{"hosts":[{},...]}`.
    pub fn open(gpa: std.mem.Allocator, config: []const u8) error{ Damaged, OutOfMemory }!Presenter {
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        const listed = try line_places.arrayOf(try io.json.objectOf(state.allocator(), config), "hosts");
        for (listed) |host| _ = try line_places.objectOf(host);
        const hosts = try gpa.alloc(std.AutoArrayHashMapUnmanaged(u64, *Feed), listed.len);
        @memset(hosts, .empty);
        return .{ .gpa = gpa, .hosts = hosts };
    }

    pub fn close(p: *Presenter) void {
        for (p.hosts) |*feeds| {
            for (feeds.values()) |f| {
                f.deinit(p.gpa);
                p.gpa.destroy(f);
            }
            feeds.deinit(p.gpa);
        }
        p.gpa.free(p.hosts);
        p.* = undefined;
    }

    /// The feed of `computer` on host `host`, made when there is none.
    pub fn follow(p: *Presenter, host: u32, computer: u64) error{OutOfMemory}!*Feed {
        const of = try p.hosts[host].getOrPut(p.gpa, computer);
        if (of.found_existing) return of.value_ptr.*;
        errdefer _ = p.hosts[host].pop();
        of.value_ptr.* = try p.gpa.create(Feed);
        of.value_ptr.*.* = .{ .computer = computer };
        return of.value_ptr.*;
    }

    fn feedOf(p: *const Presenter, host: u32, computer: u64) error{UnknownComputer}!*const Feed {
        if (host >= p.hosts.len) return error.UnknownComputer;
        return p.hosts[host].get(computer) orelse error.UnknownComputer;
    }

    pub fn meta(p: *const Presenter, host: u32, computer: u64) error{UnknownComputer}!feed.Meta {
        return (try p.feedOf(host, computer)).meta();
    }

    /// Fills `columns` with the bench asked for. That of a record allocates nothing.
    pub fn project(p: *const Presenter, asked: *const GrainRequest, columns: []grain.Column) Error!void {
        const f = try p.feedOf(asked.host, asked.computer);
        if (asked.to_checkpoint == 0) return f.grain.project(columns, asked.t0_ns, asked.t1_ns, asked.keeps_later);
        var state: std.heap.ArenaAllocator = .init(p.gpa);
        defer state.deinit();
        const arena = state.allocator();
        const cuts = try p.cut(arena, asked.host, asked.computer, asked.from_checkpoint, asked.to_checkpoint);
        var of: grain.Grain = .{};
        var lines: usize = 0;
        for (cuts) |*c| lines += c.log.entries.list.items.len;
        try of.reserve(arena, lines);
        of.addCuts(cuts);
        of.project(columns, asked.t0_ns, asked.t1_ns, asked.keeps_later);
    }

    /// What the aperture shows of the computer at `now_ns` (`stratum.live`).
    pub fn live(p: *const Presenter, host: u32, computer: u64, now_ns: i64, counts: *stratum.Counts, out: *[stratum.slots_max]stratum.Particle) error{UnknownComputer}!usize {
        return (try p.feedOf(host, computer)).live(now_ns, counts, out);
    }

    /// What the aperture shows of a receipt of the computer (`stratum.receipt`).
    pub fn receipt(p: *const Presenter, host: u32, computer: u64, from: u64, to: u64, counts: *stratum.Counts, out: *[stratum.slots_max]stratum.Slot) Error!usize {
        var state: std.heap.ArenaAllocator = .init(p.gpa);
        defer state.deinit();
        return stratum.receipt(try p.cut(state.allocator(), host, computer, from, to), computer, to, counts, out);
    }

    /// The lines held of a receipt, cut from the records of the computer and of those it was forked from.
    fn cut(p: *const Presenter, arena: std.mem.Allocator, host: u32, computer: u64, from: u64, to: u64) Error![]const record_log.Cut {
        var records: std.ArrayList(receipt_cut.Record) = .empty;
        const segments = while (true) {
            const answer: receipt_cut.Answer = try .cut(arena, records.items, computer, if (from == 0) null else from, to);
            switch (answer.outcome) {
                .cut => break answer.segments,
                .unknown, .not_on_the_way => return error.UnknownReceipt,
                // It never asks for one it was given.
                .needs_record => {
                    const log = &(try p.feedOf(host, answer.computer.?)).log;
                    try records.append(arena, log.record(arena, answer.computer.?, log.origin()) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Damaged => return error.UnknownReceipt,
                    });
                },
            }
        };
        const cuts = try arena.alloc(record_log.Cut, segments.len);
        for (cuts, segments) |*c, segment| {
            const places = for (records.items) |*r| {
                if (r.computer == segment.computer) break r.told.places;
            } else &.{};
            c.* = .{ .log = &(try p.feedOf(host, segment.computer)).log, .segment = segment, .places = places };
        }
        return cuts;
    }
};
