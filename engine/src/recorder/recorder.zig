//! The recorder (`processes`): a module of the engine with a boundary of its own, that keeps each
//! scope's record as append-only segments of JSON lines chained by SHA-256. It writes only by
//! appending. A scope's `head` file names its last durable line; on start the recorder cuts only
//! what a stop left after that line, from the first frame that does not read, and stops with
//! `Damaged` on any damage at or before it, or in a closed segment. `query`, `head` and `verify` only read: they never change a
//! byte of a segment, and they check the chain of every segment they read, and the time of every
//! line. A scope whose directory is not there is damage to a reader, never an empty record.
//!
//! A scope's writer also keeps, in memory only, where its lines are (`Block`): the engine reads a
//! page, a checkpoint's line or a receipt's lines from the blocks that hold them, each checked
//! against hashes the writer holds, never the record from its first line (`Scope.walk`). Nothing
//! of it is written: the record's files are the same, byte for byte, and a start makes it again
//! from them.
//!
//! Every call goes through a `sys.Sys`: the functions that take none use the machine itself.
//! The root of the `recorder` module.

const std = @import("std");
const io = @import("io");
const api = @import("engine").api;

pub const segment = @import("segment.zig");
/// For the tests of the recorder and of the modules above it alone.
pub const parallel_test = @import("parallel_test.zig");
pub const counts = @import("counts.zig");
pub const named = @import("named.zig");
pub const search = @import("search.zig");
pub const own_fields = @import("fields.zig");

const sys = io.sys;
const json = io.json;

pub const zero_hash: [32]u8 = @splat(0);
/// A segment is closed and the next one begun past this size.
pub const segment_size_max_default: u64 = 64 << 20;

pub const Is = enum { fact, report };

/// Where a line comes from (`kinds-of-lines`). The source alone says whether the line is a fact or
/// a report: the caller never says it, so no caller can write a fact whose source is a program
/// inside the computer.
pub const Source = union(enum) {
    /// An event of the engine, by its number in its history: a fact.
    engine_event: struct { seq: u64, history: u128 },
    /// Something Ravine sees from outside the computer: a fact.
    outside_fact: Outside,
    /// Something a program inside the computer told Ravine: a report, never a fact.
    inside_report: Inside,

    /// Who sees from outside the computer.
    pub const Outside = enum(u8) { boundary, disk_tap, comparer, recorder };
    /// Who reports from inside the computer.
    pub const Inside = enum(u8) { kernel_ring, probe, cli_report };

    /// Whether a line from this source is a fact or a report.
    pub fn is(source: Source) Is {
        return switch (source) {
            .engine_event, .outside_fact => .fact,
            .inside_report => .report,
        };
    }

    /// The version of line the source is written in: version 2 adds sources inside the computer,
    /// `{"inside":...}`, and every other line stays version 1, as it was.
    pub fn lineVersion(source: Source) u16 {
        return switch (source) {
            .engine_event, .outside_fact => 1,
            .inside_report => 2,
        };
    }
};

pub const Head = struct {
    seq: u64,
    hash: [32]u8,
    segment: u32,
};

pub const OpenError = error{ Damaged, VersionUnsupported, WriteFailed, ReadFailed, OutOfMemory, NameTooLong };
pub const AppendError = error{ WriteFailed, OutOfMemory, LineTooLong };

// ---------------------------------------------------------------------------------------------
// The chain, as every reader checks it
// ---------------------------------------------------------------------------------------------

const ChainError = error{ Damaged, VersionUnsupported, OutOfMemory };

/// The receipt section a line belongs to, matching `receipts/export.zig:sectionOf`.
pub const Section = enum(u3) {
    model_calls = 0,
    tool_calls = 1,
    file_diffs = 2,
    hosts = 3,
    gaps = 4,
    boundary = 5,
    engine = 6,
    reports = 7,
};

pub const all_sections: u8 = 0xff;

pub fn sectionBit(s: Section) u8 {
    return @as(u8, 1) << @backingInt(s);
}

fn sectionOf(k: api.StoredKind, is_report: bool, from_engine: bool) Section {
    return switch (k.shown(is_report, from_engine)) {
        .report => .reports,
        .gap => .gaps,
        .fact => switch (k) {
            .model_call => .model_calls,
            .tool_call => .tool_calls,
            .file_change => .file_diffs,
            .host_reached => .hosts,
            .gap, .disk_gap, .silence => .gaps,
            .report, .other => .reports,
            .control, .event, .mark, .caller, .keychain_store, .log_written_back => .engine,
            .first_seen_host, .lookup, .handshake_failed, .request_refused, .foreign_credential, .secret_swapped => .boundary,
            .placeholder_seen, .request, .reply_refused, .request_body_not_read, .reply_cut, .secret_removed => .boundary,
            .reply, .reply_rewritten, .websocket, .network => .boundary,
            .held, .hold_ended, .yes_spent, .yes_not_kept, .host_reconnected, .host_not_reached, .request_cut => .boundary,
            .service, .service_call, .header_set, .header_removed, .service_reconnected => .boundary,
        },
    };
}

/// Walks a scope's segments in order, checking that each header follows the segment before and
/// that each line follows the line before.
const Chain = struct {
    computer: u64,
    scope_buf: [24]u8 = undefined,
    scope_len: u8 = 0,
    prev: [32]u8 = zero_hash,
    next_seq: u64 = 1,
    lines: u64 = 0,
    /// The last line whose source is an engine event.
    last_engine_event: u64 = 0,

    fn init(computer: u64) Chain {
        var c: Chain = .{ .computer = computer };
        const s = scopeName(&c.scope_buf, computer);
        if (s.ptr != &c.scope_buf) @memcpy(c.scope_buf[0..s.len], s);
        c.scope_len = @intCast(s.len);
        return c;
    }

    fn initAt(computer: u64, prev: [32]u8, next_seq: u64) Chain {
        var c = init(computer);
        c.prev = prev;
        c.next_seq = next_seq;
        return c;
    }

    fn name(c: *const Chain) []const u8 {
        return c.scope_buf[0..c.scope_len];
    }

    fn header(c: *Chain, n: u32, bytes: []const u8) ChainError!void {
        if (!try c.follows(n, bytes)) return error.Damaged;
    }

    /// Whether the header `bytes`, of segment `n` of this scope, names the last line read as the
    /// one before its first. A header of another scope, or of another segment, is damage.
    fn follows(c: *const Chain, n: u32, bytes: []const u8) ChainError!bool {
        if (bytes.len < segment.header_size) return error.Damaged;
        const h = try segment.decodeHeader(bytes[0..segment.header_size]);
        if (h.segment != n or h.computer != c.computer) return error.Damaged;
        return h.first_seq == c.next_seq and std.mem.eql(u8, &h.prev, &c.prev);
    }

    /// Reads `bytes` as the next line of the chain, and moves the chain past it. A line of another
    /// number, link or scope is damage. So is one whose time is not one `json.rfc3339` writes, a real
    /// instant between 1970 and the year 2262: every reader refuses it the same way.
    fn next(c: *Chain, arena: std.mem.Allocator, bytes: []const u8) ChainError!struct { head: segment.LineHead, time_ns: i64 } {
        const lh = try segment.parseLineHead(arena, bytes);
        const prev_hex = segment.hexOf(&c.prev);
        if (lh.seq != c.next_seq or !std.mem.eql(u8, lh.prev, &prev_hex) or !std.mem.eql(u8, lh.computer, c.name())) {
            return error.Damaged;
        }
        const time_ns = json.parseRfc3339(lh.time) orelse return error.Damaged;
        c.prev = segment.lineHash(bytes);
        c.next_seq += 1;
        c.lines += 1;
        return .{ .head = lh, .time_ns = time_ns };
    }

    /// `next`, and what the line says. `n` and `offset` are where its frame is: its segment, and
    /// where it starts there.
    fn line(c: *Chain, arena: std.mem.Allocator, n: u32, offset: u64, bytes: []const u8) ChainError!Line {
        const read = try c.next(arena, bytes);
        const lh = &read.head;
        if (lh.source.engine_event) |e| c.last_engine_event = e;
        const is_report = std.mem.eql(u8, lh.is, "report");
        const kind = api.StoredKind.ofLine(lh.kind, bytes);
        return .{
            .at = .{ .seq = lh.seq, .segment = n, .offset = offset, .len = @intCast(bytes.len), .hash = c.prev },
            .time_ns = read.time_ns,
            .kind = kind.queryKind(is_report),
            .section = sectionOf(kind, is_report, !is_report and lh.source_is_engine),
            .is_report = is_report,
            .is_valid_class = is_report or std.mem.eql(u8, lh.is, "fact"),
            .read_whole = lh.read_whole,
            .clean_json = lh.clean_json,
            .counted = lh.counted,
            .kind_name = lh.kind,
            .bytes = bytes,
        };
    }

    /// As `line`, without classifying `StoredKind`/`Section` (unused by full-record verification).
    /// Returns whether `arena` may have been written to (true only when the full reader ran).
    fn verifyLine(c: *Chain, arena: std.mem.Allocator, bytes: []const u8) ChainError!bool {
        return !(try c.next(arena, bytes)).head.read_whole;
    }
};

/// Whether a start goes on when lines the head names are there and changed, or their file was taken
/// away, as it does when they never reached the disk: it sets aside what it finds there, and says
/// how many lines are missing and why. When false such a record is damaged and does not open.
pub const mends_changed = true;

/// Options for `Scope.openWithSysOptions`.
pub const OpenOptions = struct {
    /// `mends_changed`, which a test sets to hold either answer.
    mends_changed: bool = mends_changed,
    /// Whether the last segment and the head are written again whatever the head says: an engine
    /// that took a failed flush as done can have left lines there that only the system's cache
    /// still holds. A disk with no room for that does not stop the start (`Scope.doubted`).
    distrust: bool = false,
    /// Flush the parent directory after creating/finding the scope directory. Set to `false` when
    /// opening many sibling scopes under one parent directory and flushing that parent once after.
    flush_parent: bool = true,
    /// The size of the parts asked for one by one where a read of the segments failed: small, for a
    /// test whose segments are.
    sector_size: u64 = sector_size_default,
    /// A fault planted for a test, to show it catches it: segments set aside whose renames a
    /// failed flush may have dropped stay under the names only the system's cache then holds.
    /// Never set in the engine.
    leaves_renamed: bool = false,
};

/// Reusable open read descriptor for a segment file, closed when switching segments or on `close`.
pub const SegmentFd = struct {
    ops: ?*const sys.Sys = null,
    fd: sys.Fd = -1,
    segment: u32 = 0,
    computer: u64 = 0,
    dir: sys.PathBuf = undefined,
    dir_len: usize = 0,

    pub fn close(self: *SegmentFd) void {
        if (self.fd >= 0) {
            if (self.ops) |ops| ops.close(self.fd);
            self.fd = -1;
            self.segment = 0;
            self.dir_len = 0;
        }
    }

    fn ensure(self: *SegmentFd, scope: *const Scope, n: u32) error{ ReadFailed, NameTooLong }!sys.Fd {
        if (self.fd >= 0 and self.segment == n and self.computer == scope.computer and self.ops == scope.ops and
            self.dir_len == scope.dir_len and std.mem.eql(u8, self.dir[0..self.dir_len], scope.dir[0..scope.dir_len]))
        {
            return self.fd;
        }
        self.close();
        const fd = try scope.openReadSegment(n);
        self.ops = scope.ops;
        self.fd = fd;
        self.segment = n;
        self.computer = scope.computer;
        @memcpy(self.dir[0..scope.dir_len], scope.dir[0..scope.dir_len]);
        self.dir_len = scope.dir_len;
        return fd;
    }
};

/// 1-block verified cache for sequential `Scope.query` / `Scope.walk` paging. Still reads the
/// block bytes from disk and checks them byte-for-byte against the cached verified block before
/// reusing the parsed `Line` table, skipping CRC-32C, SHA-256, JSON, and RFC 3339 re-verification
/// while detecting any on-disk tampering or truncation.
pub const BlockCache = struct {
    valid: bool = false,
    dir: sys.PathBuf = undefined,
    dir_len: usize = 0,
    computer: u64 = 0,
    segment: u32 = 0,
    offset: u64 = 0,
    len: u64 = 0,
    prev: [32]u8 = zero_hash,
    hash_after: [32]u8 = zero_hash,
    bytes: std.ArrayList(u8) = .empty,
    check_buf: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(Line) = .empty,
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *BlockCache, gpa: std.mem.Allocator) void {
        self.bytes.deinit(gpa);
        self.check_buf.deinit(gpa);
        self.lines.deinit(gpa);
        if (self.arena) |*a| a.deinit();
        self.* = .{};
    }

    fn matches(self: *const BlockCache, scope: *const Scope, b: *const Block, hash_after: [32]u8) bool {
        if (!self.valid) return false;
        if (self.computer != scope.computer or self.segment != b.segment or self.offset != b.offset or self.len != b.len) return false;
        if (self.dir_len != scope.dir_len or !std.mem.eql(u8, self.dir[0..self.dir_len], scope.dir[0..scope.dir_len])) return false;
        return std.mem.eql(u8, &self.prev, &b.prev) and std.mem.eql(u8, &self.hash_after, &hash_after);
    }
};

const stream_buf_cap: usize = 256 << 10;

/// What a read around the parts a disk does not give found.
pub const Around = struct {
    len: usize,
    /// Where in the file the first part that was not given begins.
    unread: ?u64 = null,
    /// How many parts were asked for by themselves and not given.
    unread_parts: usize = 0,
};

/// The size of the parts a disk gives or does not give, each by itself.
pub const sector_size_default = 4096;

/// The most parts not given that one read asks for: a drive may take seconds to refuse each.
pub const unread_max_default = 16;

/// Reads the bytes of `fd` from `offset` on into `buf`, as many as there are. A part of
/// `sector_size` the disk does not give, asked for by itself, is zeros: no line of the record holds
/// a zero byte. So is all that comes after `unread_max` of them, which is not asked for.
pub fn readAround(ops: *const sys.Sys, fd: sys.Fd, buf: []u8, offset: u64, sector_size: u64, unread_max: usize) sys.ReadError!Around {
    if (ops.preadFull(fd, buf, offset)) |len| return .{ .len = len } else |err| switch (err) {
        error.ReadFailed => {},
    }
    const there = buf[0..@intCast(@min(buf.len, (try ops.fstat(fd)).size -| offset))];
    var got: Around = .{ .len = 0 };
    while (got.len < there.len) {
        if (got.unread_parts == unread_max) {
            @memset(there[got.len..], 0);
            got.len = there.len;
            break;
        }
        const at = offset + got.len;
        const part = there[got.len..][0..@intCast(@min(there.len - got.len, sector_size - at % sector_size))];
        // Twice, so that one read that fails loses no line of a part that is given.
        const len = ops.preadFull(fd, part, at) catch ops.preadFull(fd, part, at) catch |err| switch (err) {
            error.ReadFailed => blk: {
                @memset(part, 0);
                got.unread_parts += 1;
                if (got.unread == null) got.unread = at;
                break :blk part.len;
            },
        };
        got.len += len;
        if (len < part.len) break;
    }
    return got;
}

/// Streams frames sequentially from an open segment fd using a reusable bounded buffer.
const SegmentStream = struct {
    ops: *const sys.Sys,
    fd: sys.Fd,
    buf: *std.ArrayList(u8),
    filled: usize,
    pos: usize,
    eof: bool,
    file_offset: u64,
    on_unread: OnUnread,
    /// Where the first part the disk did not give begins.
    unread: ?u64 = null,
    /// Whether a read failed: where the file's own place is then is not known.
    strayed: bool = false,

    /// What a part of the file the disk does not give is.
    const OnUnread = union(enum) {
        /// The end of the read, which failed.
        fail,
        /// Zeros, read past in parts of this size (`readAround`).
        pass: u64,
    };

    const Next = union(enum) {
        line: struct { offset: u64, bytes: []const u8 },
        end,
        torn: u64,
        damaged: u64,
    };

    fn begin(gpa: std.mem.Allocator, ops: *const sys.Sys, fd: sys.Fd, buf: *std.ArrayList(u8), on_unread: OnUnread) error{ OutOfMemory, ReadFailed }!SegmentStream {
        const info = try ops.fstat(fd);
        const capped: usize = @intCast(@min(info.size, stream_buf_cap));
        const want = @max(segment.header_size + 1, @min(stream_buf_cap, capped + 1));
        if (buf.items.len < want) try buf.resize(gpa, want);
        var stream: SegmentStream = .{
            .ops = ops,
            .fd = fd,
            .buf = buf,
            .filled = 0,
            .pos = segment.header_size,
            .eof = false,
            .file_offset = 0,
            .on_unread = on_unread,
        };
        try stream.fill(buf.items[0..@min(buf.items.len, want)]);
        return stream;
    }

    /// Reads what follows the bytes held into `room`, the room after them.
    fn fill(self: *SegmentStream, room: []u8) error{ReadFailed}!void {
        const got: Around = blk: {
            if (!self.strayed) {
                if (self.ops.readFull(self.fd, room)) |len| break :blk .{ .len = len } else |err| switch (err) {
                    error.ReadFailed => self.strayed = true,
                }
            }
            switch (self.on_unread) {
                .fail => return error.ReadFailed,
                // No line is read past the first part not given: nothing after it is asked for.
                .pass => |sector_size| break :blk try readAround(self.ops, self.fd, room, self.file_offset + self.filled, sector_size, 1),
            }
        };
        if (self.unread == null) self.unread = got.unread;
        self.filled += got.len;
        if (got.len < room.len or self.unread != null) self.eof = true;
    }

    fn headerBytes(self: *const SegmentStream) []const u8 {
        return self.buf.items[0..@min(self.filled, segment.header_size)];
    }

    fn refill(self: *SegmentStream, gpa: std.mem.Allocator, min_need: usize) error{ OutOfMemory, ReadFailed }!void {
        const rem = self.filled - self.pos;
        if (rem >= min_need or self.eof) return;
        if (self.pos > 0) {
            if (rem > 0) std.mem.copyForwards(u8, self.buf.items[0..rem], self.buf.items[self.pos..self.filled]);
            self.file_offset += self.pos;
            self.filled = rem;
            self.pos = 0;
        }
        if (min_need > self.buf.items.len) {
            try self.buf.resize(gpa, min_need);
        }
        try self.fill(self.buf.items[self.filled..]);
    }

    fn next(self: *SegmentStream, gpa: std.mem.Allocator) error{ OutOfMemory, ReadFailed }!Next {
        if (self.pos > self.filled) return .{ .torn = 0 };
        try self.refill(gpa, segment.frame_header_size);
        const rem = self.filled - self.pos;
        if (rem == 0) return .end;
        const at = self.file_offset + self.pos;
        if (rem < segment.frame_header_size) return .{ .torn = at };
        const hdr = self.buf.items[self.pos..][0..segment.frame_header_size];
        const len = std.mem.readInt(u32, hdr[0..4], .little);
        const crc = std.mem.readInt(u32, hdr[4..8], .little);
        if (len == 0) return .{ .torn = at };
        if (len > segment.line_size_max) return .{ .damaged = at };
        const need = segment.frame_header_size + @as(usize, len);
        try self.refill(gpa, need);
        if (self.filled - self.pos < need) return .{ .torn = at };
        const line = self.buf.items[self.pos + segment.frame_header_size .. self.pos + need];
        if (io.crc32c.of(line) != crc) return .{ .damaged = at };
        self.pos += need;
        return .{ .line = .{ .offset = at, .bytes = line } };
    }
};

/// What is between a segment's number and the number of a line, the first missing or the next to
/// write, in the name of a file set aside (`Scope.setAside`).
pub const kept_infix = ".lost-";

/// Why a line the head names is not read.
const Loss = enum {
    /// Its bytes never reached the disk.
    not_written,
    /// They did, and are others now, or the file that held them was taken away.
    changed,
    /// The disk does not give them.
    unreadable,

    fn cause(l: Loss) []const u8 {
        return switch (l) {
            .not_written => "not_on_disk",
            .changed => "changed",
            .unreadable => "unreadable",
        };
    }
};

/// What `rest`, the bytes a segment holds where its next line should be, says of that line. The
/// file ends before the line does, its length is zero, or a part of it reads as zeros: a line is
/// JSON and holds no zero byte.
fn lossOf(rest: []const u8) Loss {
    if (rest.len < segment.frame_header_size) return .not_written;
    const len = std.mem.readInt(u32, rest[0..4], .little);
    const after = rest[segment.frame_header_size..];
    if (len == 0 or len > after.len) return .not_written;
    return if (std.mem.indexOfScalar(u8, after[0..len], 0) != null) .not_written else .changed;
}

/// What a segment holds where its next line should be (`Scope.readRest`).
const Rest = struct {
    /// The parts the disk did not give are zeros.
    bytes: []u8,
    /// Whether there is one.
    unread: bool,
    /// Whether the next line has a part in one.
    line_unread: bool,

    fn deinit(r: *const Rest, gpa: std.mem.Allocator) void {
        gpa.free(r.bytes);
    }

    fn loss(r: *const Rest) Loss {
        return if (r.line_unread) .unreadable else lossOf(r.bytes);
    }
};

/// The fields of the line that says lines are missing from the record (`Scope.mend`). Those of them
/// the engine still knows are written again after it, under other numbers: `missing` counts them too.
const Missing = struct {
    first: u64,
    /// The last line known to have been there.
    head: Head,
    loss: Loss,
    /// The file that holds what was found where they should be, null when nothing was.
    kept: ?[]const u8,

    pub fn writeFields(m: Missing, jw: *json.Stringify) json.Error!void {
        try jw.objectField("missing");
        try jw.write(m.head.seq + 1 - m.first);
        try jw.objectField("first_line");
        try jw.write(m.first);
        try jw.objectField("cause");
        try jw.write(m.loss.cause());
        try jw.objectField("named");
        try jw.beginObject();
        try jw.objectField("seq");
        try jw.write(m.head.seq);
        try jw.objectField("hash");
        const hex = segment.hexOf(&m.head.hash);
        try jw.write(@as([]const u8, &hex));
        try jw.endObject();
        try jw.objectField("kept");
        try jw.write(m.kept);
    }
};

/// What only a line that says lines are missing (`Missing`) holds, as JSON.
pub const mended_mark = "\"named\":{";

fn isMendedGapCandidate(line: *const Line) bool {
    return !line.is_report and std.mem.eql(u8, line.kind_name, "gap") and std.mem.indexOf(u8, line.bytes, mended_mark) != null;
}

/// What `line` says of a record mended before it, if it is a line that says lines are missing
/// (`Missing`): the first of them, and the hash of the line the head named then.
fn mendedFrom(arena: std.mem.Allocator, line: *const Line) error{OutOfMemory}!?struct { first: u64, hash: [32]u8 } {
    if (!isMendedGapCandidate(line)) return null;
    const Said = struct { first_line: u64, named: struct { hash: []const u8 } };
    const said = std.json.parseFromSliceLeaky(Said, arena, line.bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var hash: [32]u8 = undefined;
    if (said.named.hash.len != 2 * hash.len) return null;
    _ = std.fmt.hexToBytes(&hash, said.named.hash) catch return null;
    return .{ .first = said.first_line, .hash = hash };
}

/// The most scopes flushed together: more are taken so many at a time.
const together_max = 8;

/// Commits those of `scopes`, all of one machine, that have lines to make durable (`Scope.commit`), with
/// one flush of the drive for all their lines and new heads, then one for each folder.
pub fn commitTogether(scopes: []const *Scope) AppendError!void {
    var group: [together_max]*Scope = undefined;
    var n: usize = 0;
    for (scopes) |s| {
        if (!s.dirty) continue;
        group[n] = s;
        n += 1;
        if (n < group.len) continue;
        try commitGroup(&group);
        n = 0;
    }
    if (n > 0) try commitGroup(group[0..n]);
}

fn commitGroup(group: []const *Scope) error{WriteFailed}!void {
    const ops = group[0].ops;
    var staged: [together_max]sys.Sys.Staged = undefined;
    const heads = staged[0..group.len];
    for (group, heads, 0..) |s, *h, n| s.stageHead(h) catch |err| {
        for (heads[0..n]) |*before| ops.unstage(before);
        // Nothing was handed over: each scope's lines are flushed by themselves, and stay when that passes.
        for (group) |x| x.flushLines();
        return err;
    };
    flushTogether(group, heads) catch |err| {
        // Nobody knows what the drive holds of what it was handed, and a flush that passes after one that
        // failed would not say it: every line is to be written again.
        for (group, heads) |s, *h| {
            ops.unstage(h);
            s.flushFailed();
        }
        return err;
    };
    for (group) |s| s.linesDurable();
    for (group, heads, 1..) |s, *h, next| {
        s.head_file_unsure = true;
        ops.place(h) catch |err| {
            for (heads[next..]) |*rest| ops.unstage(rest);
            return err;
        };
    }
    for (group) |s| {
        try ops.flushDir(s.dirZ());
        s.head_file = s.head().?;
        s.head_file_unsure = false;
        s.dirty = false;
        s.doubted = false;
    }
}

/// Hands over every scope's lines and all the heads but the last, whose flush makes them durable.
fn flushTogether(group: []const *Scope, heads: []const sys.Sys.Staged) error{WriteFailed}!void {
    const ops = group[0].ops;
    const last = heads[heads.len - 1].fd;
    for (group) |s| {
        try s.openToWrite();
        if (!s.skips_flush) try handOver(ops, s.fd, last);
    }
    for (heads[0 .. heads.len - 1]) |*h| try handOver(ops, h.fd, last);
    try ops.flush(last);
}

/// Hands `fd` over for the flush of `last` to come, or flushes it when they are not surely on one device:
/// that is asked of the files themselves, for a folder may be a link to another device's.
fn handOver(ops: *const sys.Sys, fd: sys.Fd, last: sys.Fd) error{WriteFailed}!void {
    const mine = ops.fstat(fd) catch return ops.flush(fd);
    const other = ops.fstat(last) catch return ops.flush(fd);
    return if (mine.dev == other.dev) ops.handOver(fd) else ops.flush(fd);
}

fn isNewFileName(name: []const u8) bool {
    const prefix = ".new-";
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    const hex = name[prefix.len..];
    if (hex.len == 0 or hex.len > 16) return false;
    for (hex) |ch| {
        const digit = ch >= '0' and ch <= '9';
        const letter = ch >= 'a' and ch <= 'f';
        if (!digit and !letter) return false;
    }
    return true;
}

/// The writer of one scope.
pub const Scope = struct {
    gpa: std.mem.Allocator,
    /// The machine the scope's files are on.
    ops: *const sys.Sys,
    dir: sys.PathBuf,
    dir_len: usize,
    computer: u64,
    segment_size_max: u64,
    /// The longest line a source may write, by what a reader is handed at once. The engine's own
    /// lines are its own to keep short.
    source_line_max: usize = segment.line_size_max,
    /// The open segment, or -1 when none is open: before the first line, or after `closeFd`.
    fd: sys.Fd = -1,
    segment: u32 = 0,
    /// The segment that holds the last written line (may precede `segment` if a new empty segment
    /// header was written right before a crash).
    head_segment: u32 = 0,
    size: u64 = 0,
    next_seq: u64 = 1,
    prev: [32]u8 = zero_hash,
    /// The time of the last line written, as it was written and as every reader checks it.
    last_time_ns: ?i64 = null,
    /// The number of the last engine event a line of this scope holds, 0 for none. A report
    /// written after it does not move it.
    last_engine_event: u64 = 0,
    dirty: bool = false,
    /// The line the `head` file named when this writer last read or wrote it, null when there was
    /// no file: what the file must still say.
    head_file: ?Head = null,
    /// A write of the `head` file failed since: the file names that line, or one written later.
    head_file_unsure: bool = false,
    /// The segment may hold bytes past `size`, a part of a line whose write failed or lines taken
    /// back (`goBack`): they are cut off before another line, or another segment, follows.
    cut_due: bool = false,
    /// The last line a flush made durable, and the scope as it stood then: what a failed flush
    /// goes back to.
    mark: Mark = .{},
    /// Whether the disk surely holds the last segment as this writer sees it: a flush of it passed
    /// since the writer opened it, wrote in it or cut it. Only then does another segment follow.
    /// Its header names the last line of the one before, and a cut a stop undoes would put another
    /// line there.
    settled: bool = false,
    /// The flushes of lines that passed, and the times the scope went back since its start: what
    /// holds a place in the record compares them with those it last saw.
    flushes: u64 = 0,
    backs: u64 = 0,
    /// A line that says lines are missing (`mend`) stands after the last line of an engine event:
    /// the events before it can be among those missing.
    mended_last: bool = false,
    /// A start asked to distrust the record (`OpenOptions.distrust`) could not write it again, and
    /// no commit wrote its head since.
    doubted: bool = false,
    /// A fault planted for the loop's simulator, to show it catches it: a failed flush is
    /// forgotten, its lines kept as if the next one covered them. Never set in the engine.
    forgets_failed_flush: bool = false,
    /// Another: the head is written with no flush of the lines it names. Never set in the engine.
    skips_flush: bool = false,
    /// Where the scope's lines are, in order: every line is in exactly one block.
    blocks: std.ArrayList(Block) = .empty,
    /// The buffers a line is made in. With them a line's write allocates nothing: the engine
    /// keeps one for all its scopes, made at its start (`Scratch`). Without them each line is
    /// made in memory taken for it, as a tool or a test that writes a scope does.
    scratch: ?*Scratch = null,
    /// Times the room for one more block could not be made after a line: the next lines go on in
    /// the last block, past `block_size`, and the segment is not closed until there is room.
    blocks_unreserved: u64 = 0,
    /// Lines in this scope written as reports (`is_report`), maintained across appends, recovery,
    /// and rollback so callers can show exact report counts without reading the whole record.
    report_count: u64 = 0,
    /// What the lines read as the scope was opened say of its sources' counts. They are never taken
    /// back. Null for the engine's own scope, whose lines no source numbers, and when one of them
    /// could not be read for it: a hello then reads the scope from its first line. Heap-allocated
    /// so `Scope` stays small on app-sized thread stacks.
    standing: ?*counts.Standing = null,

    pub fn dirZ(self: *const Scope) [:0]const u8 {
        return self.dir[0..self.dir_len :0];
    }

    /// Opens the scope at `dir`, making it if it is not there, and finds where its record stops.
    pub fn open(gpa: std.mem.Allocator, dir: []const u8, computer: u64) OpenError!Scope {
        return openWithSys(gpa, &sys.real, dir, computer);
    }

    /// `open`, on the machine `ops`.
    pub fn openWithSys(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: []const u8, computer: u64) OpenError!Scope {
        return openWithSysOptions(gpa, ops, dir, computer, .{});
    }

    /// `openWithSys`, with options controlling parent-directory flushing when opening many scopes.
    pub fn openWithSysOptions(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: []const u8, computer: u64, opts: OpenOptions) OpenError!Scope {
        var scope: Scope = .{
            .gpa = gpa,
            .ops = ops,
            .dir = undefined,
            .dir_len = 0,
            .computer = computer,
            .segment_size_max = segment_size_max_default,
        };
        const dz = try sys.pathZ(&scope.dir, "{s}", .{dir});
        scope.dir_len = dz.len;
        const found = if (ops.stat(dz)) |_| true else |err| switch (err) {
            error.NotFound => false,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        if (!found) try ops.mkdirPrivate(dz);
        if (opts.flush_parent) {
            // The directory's entry is flushed into its parent whether it was made now or found: an
            // entry that a run before this one made, and stopped before it flushed, reads from the
            // system's cache as if it were durable, and a crash would take it with every line in it.
            const parent = std.fs.path.dirname(dz) orelse ".";
            var pbuf: sys.PathBuf = undefined;
            try flushNewDir(ops, try sys.pathZ(&pbuf, "{s}", .{parent}), dz, !found);
        }
        // One directory listing cleans up any unfinished `.new-*` files and collects segment numbers.
        const names = ops.listDir(gpa, dz) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer sys.freeNames(gpa, names);
        var segs: std.ArrayList(u32) = .empty;
        defer segs.deinit(gpa);
        for (names) |name| {
            if (isNewFileName(name)) {
                var ubuf: sys.PathBuf = undefined;
                try ops.unlink(try sys.pathZ(&ubuf, "{s}/{s}", .{ dz, name }));
            } else if (segment.segmentNumber(name)) |num| {
                try segs.append(gpa, num);
            }
        }
        std.mem.sort(u32, segs.items, {}, std.sort.asc(u32));
        errdefer scope.close();
        try scope.recover(segs.items, opts);
        // Room for the next blocks is made at the start, so that no line written allocates.
        try scope.blocks.ensureUnusedCapacity(gpa, blocks_reserve_init);
        return scope;
    }

    pub fn close(self: *Scope) void {
        self.closeFd();
        self.clearStanding();
        self.blocks.deinit(self.gpa);
        self.blocks = .empty;
    }

    fn clearStanding(self: *Scope) void {
        if (self.standing) |s| self.gpa.destroy(s);
        self.standing = null;
    }

    /// Closes the open segment; the next append opens it again.
    pub fn closeFd(self: *Scope) void {
        if (self.fd >= 0) self.ops.close(self.fd);
        self.fd = -1;
    }

    fn segmentPath(self: *const Scope, buf: *sys.PathBuf, n: u32) error{NameTooLong}![:0]const u8 {
        var name_buf: [32]u8 = undefined;
        return sys.pathZ(buf, "{s}/{s}", .{ self.dirZ(), segment.segmentName(&name_buf, n) });
    }

    fn openReadSegment(self: *const Scope, n: u32) error{ ReadFailed, NameTooLong }!sys.Fd {
        return openSegmentForRead(self.ops, self.dirZ(), n);
    }

    /// What reading a scope's segments in order found, at its start.
    const Recovery = struct {
        chain: Chain,
        /// The line the head names, 0 when there is no head, and the segment and hash of that
        /// line as read.
        committed: u64,
        committed_segment: u32 = 0,
        committed_hash: ?[32]u8 = null,
        last_time_ns: ?i64 = null,
        last_line_segment: u32 = 0,
        /// The line the head names, and whether a line read says that one is missing: the head is
        /// then one from before the record was mended.
        head: ?Head,
        mended_head: bool = false,
        /// The last line read that says so: its number, and the first line it says is missing.
        mended: ?struct { seq: u64, first: u64 } = null,
        arena: std.heap.ArenaAllocator,
        stream_buf: std.ArrayList(u8) = .empty,

        fn deinit(r: *Recovery) void {
            r.stream_buf.deinit(r.arena.child_allocator);
            r.arena.deinit();
        }
    };

    /// The scope at its last durable line.
    pub const Mark = struct {
        next_seq: u64 = 1,
        prev: [32]u8 = zero_hash,
        last_time_ns: ?i64 = null,
        last_engine_event: u64 = 0,
        mended_last: bool = false,
        head_segment: u32 = 0,
        size: u64 = 0,
        blocks_len: usize = 0,
        last_block: ?Block = null,
        report_count: u64 = 0,
    };

    /// Notes that every line written is durable.
    fn setMark(self: *Scope) void {
        self.mark = .{
            .next_seq = self.next_seq,
            .prev = self.prev,
            .last_time_ns = self.last_time_ns,
            .last_engine_event = self.last_engine_event,
            .mended_last = self.mended_last,
            .head_segment = self.head_segment,
            .size = self.size,
            .blocks_len = self.blocks.items.len,
            .last_block = self.blocks.getLastOrNull(),
            .report_count = self.report_count,
        };
    }

    /// Takes back the lines written since the last flush that passed, after one that failed: the
    /// system may have dropped them, while reads still show them and no later flush would write
    /// them. None was acknowledged, and each source still holds its own.
    fn goBack(self: *Scope) void {
        self.backs += 1;
        const m = &self.mark;
        self.next_seq = m.next_seq;
        self.prev = m.prev;
        self.last_time_ns = m.last_time_ns;
        self.last_engine_event = m.last_engine_event;
        self.mended_last = m.mended_last;
        self.head_segment = m.head_segment;
        // No segment was begun since: that waits for a flush of the one before (`settled`).
        self.size = m.size;
        self.blocks.shrinkRetainingCapacity(m.blocks_len);
        if (m.last_block) |b| self.blocks.items[m.blocks_len - 1] = b;
        self.report_count = m.report_count;
        self.dirty = m.next_seq - 1 > if (self.head_file) |h| h.seq else 0;
        self.cut_due = true;
        self.cutTail() catch |err| switch (err) {
            // Cut before the next line instead.
            error.WriteFailed => {},
        };
    }

    /// How a segment read at the start ends.
    const SegmentEnd = union(enum) {
        /// Begun and not finished: its header never made it to disk whole, so no line of it was
        /// ever committed.
        header_torn,
        /// Its header is not one this writer wrote whole, or is of another scope or segment.
        header_changed,
        /// The disk does not give its header.
        header_unread,
        /// Its header is whole, and names another line than the last one read as the line before
        /// it.
        not_next,
        /// After its last whole line, where the file ends too.
        whole: u64,
        /// After its last whole line, with bytes past it that are no line of the record.
        cut: u64,
    };

    /// A segment that ends in bytes that are no line, and where its last line ends.
    const Tail = struct { segment: u32, end: u64 };

    fn recover(self: *Scope, segments: []const u32, opts: OpenOptions) OpenError!void {
        const ops = self.ops;
        self.clearStanding();
        if (self.computer != 0) {
            const s = try self.gpa.create(counts.Standing);
            s.* = .{};
            self.standing = s;
        }
        const head_file = readHeadFileWithSys(self.gpa, ops, self.dirZ()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged, error.NameTooLong => return error.Damaged,
            error.ReadFailed => return error.ReadFailed,
        };
        if (segments.len == 0 and head_file == null) return;
        self.head_file = head_file;
        var r: Recovery = .{
            .chain = .init(self.computer),
            .committed = if (head_file) |h| h.seq else 0,
            .head = head_file,
            .arena = .init(self.gpa),
        };
        defer r.deinit();
        const chain = &r.chain;
        var tails: std.ArrayList(Tail) = .empty;
        defer tails.deinit(self.gpa);
        // The segments that continue the record, then what stops it before the last one.
        const Stop = union(enum) { none, taken, segment: struct { n: u32, how: std.meta.Tag(SegmentEnd) } };
        const stop: Stop = for (segments, 1..) |n, expected| {
            if (n != expected) break .taken;
            switch (try self.recoverSegment(&r, n, opts)) {
                .whole => |end| {
                    self.segment = n;
                    self.size = end;
                },
                // The segment after this one follows its last line, or there is none: were it
                // otherwise, `not_next` says so of the next one.
                .cut => |end| {
                    try tails.append(self.gpa, .{ .segment = n, .end = end });
                    self.segment = n;
                    self.size = end;
                },
                inline .header_torn, .header_changed, .header_unread, .not_next => |_, how| break .{ .segment = .{ .n = n, .how = how } },
            }
        } else if (segments.len == 0) .taken else .none;
        self.next_seq = chain.next_seq;
        self.prev = chain.prev;
        self.head_segment = r.last_line_segment;
        self.last_engine_event = chain.last_engine_event;
        self.last_time_ns = r.last_time_ns;
        // The head names a line the segments must hold, in the same segment and with the same hash.
        const found = if (head_file) |h|
            (if (r.committed_hash) |ch| r.committed_segment == h.segment and std.mem.eql(u8, &ch, &h.hash) else false)
        else
            true;
        const mending = !found and !r.mended_head;
        if (mending) {
            // Another line stands where the head's was.
            if (chain.lines >= r.committed) return error.Damaged;
            // The lines lost stood after the last one read: in its segment, when that one ends in
            // bytes that are no line. The segments after it that follow the same line and hold none
            // were not begun, and are set aside like any other.
            for (tails.items, 1..) |t, count| {
                if (t.segment < r.last_line_segment) continue;
                self.segment = t.segment;
                self.size = t.end;
                tails.shrinkRetainingCapacity(count);
                break;
            }
            const rest = try self.readRest(segments, opts);
            defer rest.deinit(self.gpa);
            const loss: Loss = switch (stop) {
                .none => rest.loss(),
                .taken => .changed,
                .segment => |at| switch (at.how) {
                    .header_changed => .changed,
                    .header_unread => .unreadable,
                    .header_torn, .not_next => rest.loss(),
                    .whole, .cut => unreachable,
                },
            };
            // The file of the very line the head names is not there: a segment's entry is on the
            // disk before a line is written in it.
            const taken = std.mem.indexOfScalar(u32, segments, head_file.?.segment) == null;
            const why: Loss = if (taken) .changed else loss;
            switch (why) {
                .not_written => {},
                .changed, .unreadable => if (!opts.mends_changed) return error.Damaged,
            }
            try self.mend(segments, &rest, head_file.?, why, opts);
        } else switch (stop) {
            .none => {},
            // Nothing after was ever acknowledged, for the head names a line before it. A segment
            // that was not begun, whose removal a stop undid, holds no line and is removed. Others
            // are set aside: they went on from lines never made durable, or a mending that stopped,
            // or whose renames a stop undid, left them there. The next line goes on at the end of
            // the last segment read, never over a header.
            .segment, .taken => {
                const last = segments[segments.len - 1];
                var pbuf: sys.PathBuf = undefined;
                const p = try self.segmentPath(&pbuf, last);
                const info = ops.stat(p) catch return error.ReadFailed;
                const from_mending = if (r.mended) |m| m.seq == chain.lines else false;
                const is_last = switch (stop) {
                    .segment => |at| at.n == last,
                    .none, .taken => false,
                };
                if (!from_mending and is_last and info.size <= segment.header_size) {
                    try ops.unlink(p);
                    try ops.flushDir(self.dirZ());
                } else {
                    const first = if (from_mending) r.mended.?.first else self.next_seq;
                    // With no line read the first segment is one of those set aside whole.
                    if (self.segment > 0) {
                        const rest = try self.readRest(segments, opts);
                        defer rest.deinit(self.gpa);
                        var kept_buf: [48]u8 = undefined;
                        _ = try self.keepRest(&kept_buf, rest.bytes, first);
                    }
                    try self.setAside(segments, first, opts);
                }
            },
        }
        // Lines past the head, or a segment begun after the head's, were written by a run that
        // stopped before its next head: a flush of theirs may have failed and dropped them, the
        // segment's bytes or its entry (`fail_dropping`), while the system's cache still shows
        // them, and no later flush would make them durable. The last segment is written again
        // whole, under a new entry, and flushed with the scope's directory before a head names a
        // line of it. Segments before it were flushed whole, with their entries, before the next
        // one was begun.
        const again = self.segment > 0 and (!found or chain.lines > r.committed or self.segment > r.committed_segment);
        const distrusts = opts.distrust and self.segment > 0 and !again;
        // A mending wrote the segment with its own line.
        const written = if (again) mending or try self.rewriteSegment(self.segment) else distrusts and try self.rewriteIfRoom();
        // Bytes past a segment's lines are cut where they are when the head names its last line:
        // written again for that alone, the segment would lose lines acknowledged when the flush
        // of its new entry failed and the machine stopped. A segment written again leaves them out.
        for (tails.items) |t| {
            if (written and t.segment == self.segment) continue;
            const fd = try self.openSegmentToWrite(t.segment);
            defer ops.close(fd);
            try ops.truncate(fd, t.end);
            try ops.flush(fd);
        }
        self.settled = written;
        var doubted = distrusts and !written;
        self.setMark();
        // Lines kept past the head were never acknowledged: they are flushed and named in the
        // head before anything is served from them.
        if (!found or chain.lines > r.committed) {
            if (self.head_segment > 0 and self.head_segment != self.segment) {
                const fd = try self.openSegmentToWrite(self.head_segment);
                defer ops.close(fd);
                try ops.flush(fd);
            }
            self.dirty = true;
            try self.openSegment();
            self.commit() catch |err| switch (err) {
                error.WriteFailed, error.LineTooLong => return error.WriteFailed,
                error.OutOfMemory => return error.OutOfMemory,
            };
        } else if (distrusts and self.next_seq > 1) {
            self.dirty = true;
            self.commit() catch |err| switch (err) {
                // The head there is names the same line: the next commit writes it again.
                error.WriteFailed, error.LineTooLong => doubted = true,
                error.OutOfMemory => return error.OutOfMemory,
            };
            self.closeFd();
        }
        self.doubted = doubted;
        // What the start went back for was nobody's place: no source had one yet.
        self.backs = 0;
    }

    /// Writes the last segment again; false when that failed and left it as it was. When it failed
    /// once the new file was in its place the start fails: what is written in it after would go
    /// with an entry that may never reach the disk.
    fn rewriteIfRoom(self: *Scope) OpenError!bool {
        var pbuf: sys.PathBuf = undefined;
        const p = try self.segmentPath(&pbuf, self.segment);
        const before = self.ops.stat(p) catch return error.ReadFailed;
        return self.rewriteSegment(self.segment) catch |err| switch (err) {
            error.WriteFailed => {
                const now = self.ops.stat(p) catch return error.ReadFailed;
                return if (now.dev == before.dev and now.ino == before.ino) false else error.WriteFailed;
            },
            else => |e| return e,
        };
    }

    /// Reads segment `n`, the next one of the chain, and notes each of its lines.
    fn recoverSegment(self: *Scope, r: *Recovery, n: u32, opts: OpenOptions) OpenError!SegmentEnd {
        const fd = try self.openReadSegment(n);
        defer self.ops.close(fd);
        var stream = try SegmentStream.begin(self.gpa, self.ops, fd, &r.stream_buf, .{ .pass = opts.sector_size });
        const header = stream.headerBytes();
        if (header.len < segment.header_size or (stream.eof and stream.filled == segment.header_size and headerDamaged(header))) return .header_torn;
        if (stream.unread) |at| if (at < segment.header_size) return .header_unread;
        const next = r.chain.follows(n, header) catch |err| switch (err) {
            error.Damaged => return .header_changed,
            error.VersionUnsupported, error.OutOfMemory => |e| return e,
        };
        if (!next) return .not_next;
        var end: u64 = segment.header_size;
        var arena_dirty = false;
        defer if (arena_dirty) {
            _ = r.arena.reset(.retain_capacity);
        };
        while (true) {
            if (arena_dirty) {
                _ = r.arena.reset(.retain_capacity);
                arena_dirty = false;
            }
            switch (try stream.next(self.gpa)) {
                .line => |l| {
                    const prev = r.chain.prev;
                    const engine_event = r.chain.last_engine_event;
                    try self.blocks.ensureUnusedCapacity(self.gpa, 1);
                    // A whole frame whose checksum holds was written whole: one with a wrong number
                    // or link is damage, never a write cut short. After the head it is a line never
                    // acknowledged, that followed one taken back since; at the end of a closed
                    // segment the next one follows, it is none. The record ends before it.
                    const line = r.chain.line(r.arena.allocator(), n, l.offset, l.bytes) catch |err| switch (err) {
                        error.Damaged => {
                            _ = r.arena.reset(.retain_capacity);
                            return .{ .cut = end };
                        },
                        error.VersionUnsupported, error.OutOfMemory => |e| return e,
                    };
                    if (!line.read_whole) arena_dirty = true;
                    self.noteLine(&line, prev);
                    if (self.standing) |s| {
                        if (s.take(r.arena.allocator(), &line)) |used| {
                            if (used) arena_dirty = true;
                        } else |_| {
                            self.clearStanding();
                            arena_dirty = true;
                        }
                    }
                    end = l.offset + segment.frame_header_size + l.bytes.len;
                    r.last_time_ns = line.time_ns;
                    r.last_line_segment = n;
                    if (r.chain.last_engine_event != engine_event) self.mended_last = false;
                    if (isMendedGapCandidate(&line)) {
                        arena_dirty = true;
                        if (try mendedFrom(r.arena.allocator(), &line)) |said| {
                            self.mended_last = true;
                            r.mended = .{ .seq = line.at.seq, .first = said.first };
                            if (r.head) |h| r.mended_head = r.mended_head or std.mem.eql(u8, &h.hash, &said.hash);
                        }
                    }
                    if (r.chain.lines == r.committed) {
                        r.committed_segment = n;
                        r.committed_hash = r.chain.prev;
                    }
                },
                .end => return .{ .whole = end },
                // A frame that does not read is where the cut goes, whatever bytes follow it:
                // nothing was flushed between the lines written after the head, so a stop can
                // leave any part of them, in any order. At or before the head it is damage.
                .torn, .damaged => |at| {
                    std.debug.assert(at >= end);
                    return .{ .cut = end };
                },
            }
        }
    }

    /// The bytes of the last segment read past its last line, empty when it ends there; the whole of
    /// the first segment when its header does not read, for no line was read then.
    fn readRest(self: *const Scope, segments: []const u32, opts: OpenOptions) OpenError!Rest {
        const n = @max(self.segment, 1);
        if (std.mem.indexOfScalar(u32, segments, n) == null) return .{ .bytes = try self.gpa.alloc(u8, 0), .unread = false, .line_unread = false };
        const fd = try self.openReadSegment(n);
        defer self.ops.close(fd);
        const size = (try self.ops.fstat(fd)).size;
        const bytes = try self.gpa.alloc(u8, @intCast(size -| self.size));
        errdefer self.gpa.free(bytes);
        const got = try readAround(self.ops, fd, bytes, self.size, opts.sector_size, unread_max_default);
        if (got.len != bytes.len) return error.ReadFailed;
        const at = got.unread orelse return .{ .bytes = bytes, .unread = false, .line_unread = false };
        // Where the line would end. A length the disk did not give is zero, and ends in its part.
        const line_end = segment.frame_header_size + @as(u64, if (bytes.len < 4) 0 else std.mem.readInt(u32, bytes[0..4], .little));
        return .{ .bytes = bytes, .unread = true, .line_unread = at - self.size < line_end };
    }

    /// Goes on from the last line read, when the head names one, `named_head`, that is not there.
    /// One line says how many are missing, and what stands after the last line read, `rest` in its
    /// segment and the segments after it, is set aside: every line there went on from the lost ones.
    /// A segment with a part the disk does not give is set aside whole: that part may be given again.
    ///
    /// Each step is on the disk before the next, and a start that stops in the middle leaves the
    /// next one its work: the same last line, or the line that says what is missing, which knows a
    /// head from before it by the line that head names (`mendedFrom`), with segments after it that
    /// do not follow.
    fn mend(self: *Scope, segments: []const u32, rest: *const Rest, named_head: Head, loss: Loss, opts: OpenOptions) OpenError!void {
        const ops = self.ops;
        const first = self.next_seq;
        var kept_buf: [48]u8 = undefined;
        var kept = if (rest.unread) try self.keptName(&kept_buf, @max(self.segment, 1), first, null) else try self.keepRest(&kept_buf, rest.bytes, first);
        if (kept == null) for (segments) |n| if (n > self.segment) {
            kept = try self.keptName(&kept_buf, n, first, null);
            break;
        };

        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        const time_ns = ops.wallNs() catch self.last_time_ns orelse 0;
        if (self.segment == 0) {
            var header: [segment.header_size]u8 = undefined;
            segment.encodeHeader(.{ .computer = self.computer, .segment = 1, .first_seq = self.next_seq, .prev = self.prev }, &header);
            aw.writer.writeAll(&header) catch return error.OutOfMemory;
            self.segment = 1;
            self.size = segment.header_size;
        } else {
            const fd = try self.openReadSegment(self.segment);
            defer ops.close(fd);
            const lines = aw.writer.writableSlice(@intCast(self.size)) catch return error.OutOfMemory;
            if (try ops.preadFull(fd, lines, 0) != lines.len) return error.ReadFailed;
        }
        const zeros: [segment.frame_header_size]u8 = @splat(0);
        aw.writer.writeAll(&zeros) catch return error.OutOfMemory;
        var jw: json.Stringify = .{ .writer = &aw.writer };
        const said: Missing = .{ .first = first, .head = named_head, .loss = loss, .kept = kept };
        writeLine(&jw, self, time_ns, "gap", .{ .outside_fact = .recorder }, said) catch return error.OutOfMemory;
        const frame = aw.written()[@intCast(self.size)..];
        const bytes = frame[segment.frame_header_size..];
        segment.encodeFrameHeader(bytes, frame[0..segment.frame_header_size]);
        try self.blocks.ensureUnusedCapacity(self.gpa, 1);
        if (rest.unread) try self.swapSegment(kept.?, aw.written()) else {
            var name_buf: [32]u8 = undefined;
            ops.writeFileAtomic(self.dirZ(), segment.segmentName(&name_buf, self.segment), aw.written()) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                error.NameTooLong => return error.NameTooLong,
            };
        }
        const line: Line = .{
            .at = .{ .seq = self.next_seq, .segment = self.segment, .offset = self.size, .len = @intCast(bytes.len), .hash = segment.lineHash(bytes) },
            .time_ns = time_ns,
            .kind = api.StoredKind.of("gap").queryKind(false),
            .section = sectionOf(api.StoredKind.of("gap"), false, false),
            .is_report = false,
            .bytes = bytes,
        };
        self.noteLine(&line, self.prev);
        self.size += frame.len;
        self.prev = line.at.hash;
        self.head_segment = self.segment;
        self.next_seq += 1;
        self.last_time_ns = time_ns;
        self.mended_last = true;
        try self.setAside(segments, first, opts);
    }

    /// Puts `bytes` in the place of the last segment in one step, and that segment's file, whole,
    /// under the name `kept`. A stop before that step leaves `bytes` there, which nothing names.
    ///
    /// When the flush after it fails the names go back, for the reason they do in `setAside`.
    fn swapSegment(self: *const Scope, kept: []const u8, bytes: []const u8) OpenError!void {
        const ops = self.ops;
        var own_buf: sys.PathBuf = undefined;
        var kept_buf: sys.PathBuf = undefined;
        const own_path = try self.segmentPath(&own_buf, self.segment);
        const kept_path = try sys.pathZ(&kept_buf, "{s}/{s}", .{ self.dirZ(), kept });
        ops.writeFileAtomic(self.dirZ(), kept, bytes) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        _ = try ops.renameOrSwap(kept_path, own_path);
        ops.flushDir(self.dirZ()) catch |err| {
            _ = ops.renameOrSwap(kept_path, own_path) catch |again| switch (again) {
                // It stays where it is: under its new name.
                error.WriteFailed => {},
            };
            return err;
        };
    }

    /// Copies `rest`, what the last segment read holds past its lines, into a file beside it, whose
    /// name it returns; null when there is nothing. `first` is as for `setAside`.
    fn keepRest(self: *const Scope, buf: *[48]u8, rest: []const u8, first: u64) OpenError!?[]const u8 {
        if (rest.len == 0) return null;
        const name = try self.keptName(buf, @max(self.segment, 1), first, rest);
        self.ops.writeFileAtomic(self.dirZ(), name, rest) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        return name;
    }

    /// Renames the segments after the last one read to names no reader takes for a segment. Any of
    /// them a stop leaves, the next start sets aside again. `first` is the number of the line they
    /// stood in place of: the first missing, or the next to write.
    ///
    /// When a call fails every segment gets its name back, for the next start to set aside: the
    /// failed flush may have dropped the renames, and no later one would make them durable. The disk
    /// would still name the old segment where a new one of that number then goes, over its bytes.
    fn setAside(self: *const Scope, segments: []const u32, first: u64, opts: OpenOptions) OpenError!void {
        const Renamed = struct { segment: u32, buf: [48]u8, len: usize };
        var renamed: std.ArrayList(Renamed) = .empty;
        defer renamed.deinit(self.gpa);
        try renamed.ensureTotalCapacityPrecise(self.gpa, segments.len);
        errdefer if (!opts.leaves_renamed) for (renamed.items) |*r| {
            self.renameKept(r.segment, r.buf[0..r.len], .back) catch |err| switch (err) {
                // It stays where it is: under its new name.
                error.WriteFailed, error.NameTooLong => {},
            };
        };
        for (segments) |n| {
            if (n <= self.segment) continue;
            var r: Renamed = .{ .segment = n, .buf = undefined, .len = 0 };
            r.len = (try self.keptName(&r.buf, n, first, null)).len;
            try self.renameKept(n, r.buf[0..r.len], .aside);
            renamed.appendAssumeCapacity(r);
        }
        try self.ops.flushDir(self.dirZ());
    }

    /// Gives segment `n` the name `kept` beside the record, or its own name back.
    fn renameKept(self: *const Scope, n: u32, kept: []const u8, way: enum { aside, back }) error{ WriteFailed, NameTooLong }!void {
        var own_buf: sys.PathBuf = undefined;
        var kept_buf: sys.PathBuf = undefined;
        const own_path = try self.segmentPath(&own_buf, n);
        const kept_path = try sys.pathZ(&kept_buf, "{s}/{s}", .{ self.dirZ(), kept });
        switch (way) {
            .aside => try self.ops.rename(own_path, kept_path),
            .back => try self.ops.rename(kept_path, own_path),
        }
    }

    /// A name to set segment `n` aside under, or what follows its lines, that no reader of the
    /// record takes for a segment. `first` is as for `setAside`. A name that is taken holds what an
    /// earlier start set aside: it is used again only for the same bytes, `same`, as a start that
    /// stopped in the middle left them.
    fn keptName(self: *const Scope, buf: *[48]u8, n: u32, first: u64, same: ?[]const u8) OpenError![]const u8 {
        var again: u32 = 1;
        while (true) : (again += 1) {
            const name = (if (again == 1)
                std.fmt.bufPrint(buf, "{d:0>6}" ++ kept_infix ++ "{d}", .{ n, first })
            else
                std.fmt.bufPrint(buf, "{d:0>6}" ++ kept_infix ++ "{d}-{d}", .{ n, first, again })) catch |err| switch (err) {
                error.NoSpaceLeft => return error.NameTooLong,
            };
            var pbuf: sys.PathBuf = undefined;
            const p = try sys.pathZ(&pbuf, "{s}/{s}", .{ self.dirZ(), name });
            const info = self.ops.stat(p) catch |err| switch (err) {
                error.NotFound => return name,
                error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
                error.NameTooLong => return error.NameTooLong,
            };
            const bytes = same orelse continue;
            if (info.size != bytes.len) continue;
            const there = self.ops.readFileAlloc(self.gpa, p, bytes.len + 1) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // One set aside for a part the disk does not give.
                error.ReadFailed => continue,
                error.NotFound, error.AccessDenied, error.OpenFailed, error.TooLarge, error.AlreadyExists, error.NameTooLong => return error.ReadFailed,
            };
            defer self.gpa.free(there);
            if (std.mem.eql(u8, there, bytes)) return name;
        }
    }

    /// Writes segment `n` again, its bytes up to `size`, beside it, flushed, renamed over it, and
    /// the scope's directory flushed. Always true.
    fn rewriteSegment(self: *Scope, n: u32) OpenError!bool {
        const ops = self.ops;
        const bytes = try self.gpa.alloc(u8, @intCast(self.size));
        defer self.gpa.free(bytes);
        {
            // What the file holds past them is not asked of the disk, which may not give it.
            const fd = try self.openReadSegment(n);
            defer ops.close(fd);
            if (try ops.preadFull(fd, bytes, 0) != bytes.len) return error.ReadFailed;
        }
        var name_buf: [32]u8 = undefined;
        ops.writeFileAtomic(self.dirZ(), segment.segmentName(&name_buf, n), bytes) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        return true;
    }

    fn openSegment(self: *Scope) error{ WriteFailed, NameTooLong }!void {
        if (self.fd >= 0 or self.segment == 0) return;
        self.fd = try self.openSegmentToWrite(self.segment);
    }

    fn openSegmentToWrite(self: *const Scope, n: u32) error{ WriteFailed, NameTooLong }!sys.Fd {
        var pbuf: sys.PathBuf = undefined;
        return self.ops.open(try self.segmentPath(&pbuf, n), .read_write_create) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
        };
    }

    /// Begins the segment after the last one, which is durable (`settled`).
    fn beginSegment(self: *Scope) AppendError!void {
        const ops = self.ops;
        std.debug.assert(self.segment == 0 or self.settled);
        const n = std.math.add(u32, self.segment, 1) catch |err| switch (err) {
            error.Overflow => return error.WriteFailed,
        };
        var pbuf: sys.PathBuf = undefined;
        const p = self.segmentPath(&pbuf, n) catch |err| switch (err) {
            error.NameTooLong => return error.WriteFailed,
        };
        const fd = self.createSegment(p) catch |err| switch (err) {
            // A segment that was not begun and could not be taken away: it holds no line.
            error.AlreadyExists => blk: {
                try ops.unlink(p);
                break :blk self.createSegment(p) catch |again| switch (again) {
                    error.AlreadyExists, error.WriteFailed => return error.WriteFailed,
                };
            },
            error.WriteFailed => return error.WriteFailed,
        };
        // A segment not begun whole is taken away: it is created again, never written over.
        errdefer {
            ops.close(fd);
            ops.unlink(p) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        }
        var header: [segment.header_size]u8 = undefined;
        segment.encodeHeader(.{ .computer = self.computer, .segment = n, .first_seq = self.next_seq, .prev = self.prev }, &header);
        try ops.pwriteAll(fd, &header, 0);
        try ops.flush(fd);
        try ops.flushDir(self.dirZ());
        self.closeFd();
        self.fd = fd;
        self.segment = n;
        self.size = segment.header_size;
        self.setMark();
    }

    fn createSegment(self: *const Scope, p: [:0]const u8) error{ AlreadyExists, WriteFailed }!sys.Fd {
        return self.ops.open(p, .create_exclusive) catch |err| switch (err) {
            error.AlreadyExists => error.AlreadyExists,
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong => error.WriteFailed,
        };
    }

    /// Appends one line. It is durable once `commit` returns. Whether it is a fact or a report
    /// comes from `source` alone.
    ///
    /// `fields` writes the line's own fields after the ones every line carries, through
    /// `writeFields(self, *json.Stringify)`. It writes text it does not trust through a filter
    /// that takes out a secret's value: only string values, so the line's JSON stays whole. With
    /// `scratch` the line is made in its buffers and nothing is allocated: a filter that takes
    /// memory takes it from `Scratch.allocator`, and a line that does not fit is `LineTooLong`.
    pub fn append(self: *Scope, time_ns: i64, kind: []const u8, source: Source, fields: anytype) AppendError!void {
        if (self.scratch) |sc| {
            sc.reset();
            var w: std.Io.Writer = .fixed(sc.line[segment.frame_header_size..]);
            defer sc.wipe(segment.frame_header_size + w.end);
            var jw: json.Stringify = .{ .writer = &w };
            // A line that does not fit in the buffer, or whose filtered text does not fit in
            // the scratch, is longer than a line may be.
            writeLine(&jw, self, time_ns, kind, source, fields) catch |err| switch (err) {
                error.WriteFailed => return error.LineTooLong,
            };
            try self.appendFramed(sc.line[0 .. segment.frame_header_size + w.end], @max(time_ns, 0), kind, source);
        } else {
            var aw: std.Io.Writer.Allocating = .init(self.gpa);
            defer {
                std.crypto.secureZero(u8, aw.writer.buffer);
                aw.deinit();
            }
            const zeros: [segment.frame_header_size]u8 = @splat(0);
            aw.writer.writeAll(&zeros) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
            };
            var jw: json.Stringify = .{ .writer = &aw.writer };
            writeLine(&jw, self, time_ns, kind, source, fields) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
            };
            try self.appendFramed(aw.written(), @max(time_ns, 0), kind, source);
        }
        // The time as the line holds it: `json.rfc3339` writes one before 1970 as 1970.
        self.last_time_ns = @max(time_ns, 0);
        switch (source) {
            .engine_event => |e| {
                self.last_engine_event = e.seq;
                self.mended_last = false;
            },
            .outside_fact, .inside_report => {},
        }
    }

    /// Writes a line, which starts after the room for its frame's header, with that header in one
    /// call of the system. It allocates nothing: room for more blocks is reserved after a line,
    /// never before it.
    fn appendFramed(self: *Scope, frame: []u8, time_ns: i64, kind_name: []const u8, source: Source) AppendError!void {
        const bytes = frame[segment.frame_header_size..];
        if (bytes.len > switch (source) {
            .engine_event => segment.line_size_max,
            .outside_fact, .inside_report => @min(self.source_line_max, segment.line_size_max),
        }) return error.LineTooLong;
        segment.encodeFrameHeader(bytes, frame[0..segment.frame_header_size]);
        if (self.cut_due) try self.cutTail();
        const room = self.blocks.capacity > self.blocks.items.len;
        const full = self.size > segment.header_size and self.size + frame.len > self.segment_size_max;
        if (self.segment == 0 or (full and room and self.settled)) {
            // The first segment's first line always has room: it is made when the scope opens.
            std.debug.assert(room);
            try self.beginSegment();
        } else {
            self.openSegment() catch |err| switch (err) {
                error.WriteFailed, error.NameTooLong => return error.WriteFailed,
            };
        }
        self.settled = false;
        self.ops.pwriteAll(self.fd, frame, self.size) catch |err| switch (err) {
            error.WriteFailed => {
                self.cut_due = true;
                self.cutTail() catch |cut_err| switch (cut_err) {
                    // Cut before the next line instead.
                    error.WriteFailed => {},
                };
                return error.WriteFailed;
            },
        };
        const is_report = isReport(source.is());
        const kind = api.StoredKind.ofLine(kind_name, bytes);
        const line: Line = .{
            .at = .{ .seq = self.next_seq, .segment = self.segment, .offset = self.size, .len = @intCast(bytes.len), .hash = segment.lineHash(bytes) },
            .time_ns = time_ns,
            .kind = kind.queryKind(is_report),
            .section = sectionOf(kind, is_report, switch (source) {
                .engine_event => true,
                .outside_fact, .inside_report => false,
            }),
            .is_report = is_report,
            .bytes = bytes,
        };
        self.noteLine(&line, self.prev);
        self.size += frame.len;
        self.prev = line.at.hash;
        self.head_segment = self.segment;
        self.next_seq += 1;
        self.dirty = true;
        self.reserveBlocks();
    }

    /// Cuts the last segment to its lines (`cut_due`).
    fn cutTail(self: *Scope) error{WriteFailed}!void {
        self.settled = false;
        self.openSegment() catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => return error.WriteFailed,
        };
        try self.ops.truncate(self.fd, self.size);
        self.cut_due = false;
    }

    /// Makes room for the next blocks once the last one is used, growing smoothly up to
    /// `blocks_reserve`. A failure is counted and the lines go on without it (`appendFramed`).
    fn reserveBlocks(self: *Scope) void {
        if (self.blocks.capacity > self.blocks.items.len) return;
        const grow = @min(blocks_reserve, @max(blocks_reserve_init, self.blocks.items.len));
        self.blocks.ensureUnusedCapacity(self.gpa, grow) catch |err| switch (err) {
            error.OutOfMemory => self.blocks_unreserved += 1,
        };
    }

    /// Flushes the lines appended since the last commit, and the scope's `head`, which names the last.
    /// When that flush fails the scope goes back to its last durable line (`backs`): the lines written
    /// since are to be written again. They stay when the new head cannot be written or put in place, and
    /// the next commit writes it.
    pub fn commit(self: *Scope) AppendError!void {
        return commitTogether(&.{self});
    }

    fn openToWrite(self: *Scope) error{WriteFailed}!void {
        self.openSegment() catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => return error.WriteFailed,
        };
    }

    /// Flushes the lines by themselves, when they were not handed over.
    fn flushLines(self: *Scope) void {
        self.openToWrite() catch return self.flushFailed();
        if (!self.skips_flush) self.ops.flush(self.fd) catch return self.flushFailed();
        self.linesDurable();
    }

    fn flushFailed(self: *Scope) void {
        if (!self.forgets_failed_flush) self.goBack();
    }

    fn linesDurable(self: *Scope) void {
        self.flushes += 1;
        self.settled = true;
        self.setMark();
    }

    /// Writes the new `head` beside the one there.
    fn stageHead(self: *Scope, out: *sys.Sys.Staged) error{WriteFailed}!void {
        const h = self.head().?;
        var buf: [160]u8 = undefined;
        const hex = segment.hexOf(&h.hash);
        const text = std.fmt.bufPrint(&buf, "{{\"v\":1,\"seq\":{d},\"hash\":\"{s}\",\"segment\":{d}}}\n", .{ h.seq, &hex, h.segment }) catch |err| switch (err) {
            error.NoSpaceLeft => return error.WriteFailed,
        };
        self.ops.stageFile(out, self.dirZ(), "head", text) catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => return error.WriteFailed,
        };
    }

    /// Whether the `head` file, which names `found`, is as this writer left it.
    fn knowsHeadFile(self: *const Scope, found: ?Head) bool {
        const left = self.head_file orelse return found == null or self.head_file_unsure;
        const f = found orelse return false;
        return matchesHead(left, f) or (self.head_file_unsure and f.seq > left.seq);
    }

    /// The scope's last line, or null before its first.
    pub fn head(self: *const Scope) ?Head {
        if (self.next_seq == 1) return null;
        return .{ .seq = self.next_seq - 1, .hash = self.prev, .segment = self.head_segment };
    }

    fn isMomentMarkLine(line: *const Line) bool {
        if (!line.is_report) return false;
        if (std.mem.indexOf(u8, line.bytes, "\"kind\":\"control\"") == null) return false;
        if (std.mem.indexOf(u8, line.bytes, "\"control\":\"checkpoint_moment\"") == null) return false;
        return std.mem.indexOf(u8, line.bytes, "\"inside\":\"kernel_ring\"") != null or
            std.mem.indexOf(u8, line.bytes, "\"inside\":\"cli_report\"") != null;
    }

    /// Notes where `line`, which follows the line of hash `prev`, is: in the last block, when it
    /// follows that block's last line in the same segment and the block is not full, or else
    /// first in a block of its own. Room for one block more is made before.
    fn noteLine(self: *Scope, line: *const Line, prev: [32]u8) void {
        if (line.is_report and !isMomentMarkLine(line)) self.report_count += 1;
        const frame_len = segment.frame_header_size + @as(u64, line.at.len);
        const kinds = kindBit(line.kind);
        const sections = sectionBit(line.section);
        const flags: u8 = if (line.at.len > long_line) block_has_long_line else 0;
        if (self.blocks.items.len > 0) {
            const last = &self.blocks.items[self.blocks.items.len - 1];
            const room = self.blocks.capacity > self.blocks.items.len;
            if (last.segment == line.at.segment and (last.len < block_size or !room)) {
                std.debug.assert(last.offset + last.len == line.at.offset);
                std.debug.assert(last.seq + last.lines == line.at.seq);
                last.len += frame_len;
                last.lines += 1;
                last.min_time_ns = @min(last.min_time_ns, line.time_ns);
                last.max_time_ns = @max(last.max_time_ns, line.time_ns);
                last.kinds |= kinds;
                last.sections |= sections;
                last.flags |= flags;
                return;
            }
        }
        self.blocks.appendAssumeCapacity(.{
            .seq = line.at.seq,
            .lines = 1,
            .segment = line.at.segment,
            .offset = line.at.offset,
            .len = frame_len,
            .prev = prev,
            .min_time_ns = line.time_ns,
            .max_time_ns = line.time_ns,
            .kinds = kinds,
            .sections = sections,
            .flags = flags,
        });
    }

    /// The hash the line after block `i` names as the one before it: the next block's `prev`,
    /// or the scope's last line's for the last block.
    fn hashAfter(self: *const Scope, i: usize) [32]u8 {
        if (i + 1 < self.blocks.items.len) return self.blocks.items[i + 1].prev;
        return self.prev;
    }

    /// The block that holds line `seq`, which the scope holds.
    fn blockOf(self: *const Scope, seq: u64) usize {
        const blocks = self.blocks.items;
        std.debug.assert(blocks.len > 0);
        std.debug.assert(seq >= 1);
        std.debug.assert(seq < self.next_seq);
        var lo: usize = 0;
        var hi: usize = blocks.len;
        // The last block whose first line is at or before `seq`.
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (blocks[mid].seq <= seq) lo = mid else hi = mid;
        }
        return lo;
    }

    /// Calls `visit` on each line from line `from` on that `filter` lets through, in order, until
    /// `visit` says no more or the record ends. Only the blocks that may hold such a line are
    /// read, each whole and checked before any line of it is handed to `visit`: its frames, the
    /// number, link, scope and time of each line, from the hash the block starts after to the
    /// one the next block, or the scope's last line, names. A line handed out is a line this
    /// scope wrote, or read at its start; a block whose bytes changed, or that is shorter, is
    /// `Damaged`. What the record holds past the scope's last line is never read.
    pub fn walk(self: *const Scope, gpa: std.mem.Allocator, from: u64, filter: Filter, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *const Line) QueryError!bool) QueryError!void {
        return self.walkWith(gpa, from, filter, null, null, ctx, visit);
    }

    /// `walk`, keeping the open segment in `seg_fd_opt` and the last block read in `cache_opt`
    /// for the caller's next walk.
    pub fn walkWith(
        self: *const Scope,
        gpa: std.mem.Allocator,
        from: u64,
        filter: Filter,
        seg_fd_opt: ?*SegmentFd,
        cache_opt: ?*BlockCache,
        ctx: anytype,
        comptime visit: fn (@TypeOf(ctx), *const Line) QueryError!bool,
    ) QueryError!void {
        if (from == 0 or from >= self.next_seq) return;
        const blocks = self.blocks.items;
        var own_cache: BlockCache = .{};
        defer own_cache.deinit(gpa);
        const cache = cache_opt orelse &own_cache;
        var own_seg_fd: SegmentFd = .{};
        defer own_seg_fd.close();
        const seg_fd = seg_fd_opt orelse &own_seg_fd;
        var i = self.blockOf(from);
        while (i < blocks.len) : (i += 1) {
            const b = &blocks[i];
            if (!filter.mayHold(b)) continue;
            const lines = try self.readBlock(gpa, seg_fd, cache, b, self.hashAfter(i));
            const last_match = blk: {
                var j = lines.len;
                while (j > 0) {
                    j -= 1;
                    if (lines[j].at.seq >= from and filter.lets(&lines[j])) break :blk j;
                }
                continue;
            };
            for (lines[0 .. last_match + 1], 0..) |*line, li| {
                if (line.at.seq < from or !filter.lets(line)) continue;
                if (li == last_match) {
                    var last_line = line.*;
                    last_line.block_end = true;
                    if (!try visit(ctx, &last_line)) return;
                } else {
                    if (!try visit(ctx, line)) return;
                }
            }
        }
    }

    /// The lines of block `b`, which ends at the line of hash `after`, checked whole, or the ones
    /// `cache` holds when the disk still has the bytes they were read from. Valid until `cache`
    /// reads another block.
    fn readBlock(self: *const Scope, gpa: std.mem.Allocator, seg_fd: *SegmentFd, cache: *BlockCache, b: *const Block, after: [32]u8) QueryError![]const Line {
        const fd = try seg_fd.ensure(self, b.segment);
        if (cache.matches(self, b, after)) {
            try self.readBlockBytes(gpa, fd, b, &cache.check_buf);
            if (std.mem.eql(u8, cache.check_buf.items, cache.bytes.items)) return cache.lines.items;
            // The disk's bytes changed: the full check below says so.
        }
        cache.valid = false;
        try self.readBlockBytes(gpa, fd, b, &cache.bytes);
        if (cache.arena == null) cache.arena = .init(gpa);
        const arena = &cache.arena.?;
        _ = arena.reset(.retain_capacity);
        try self.verifyBlock(gpa, arena.allocator(), b, after, cache.bytes.items, &cache.lines);
        @memcpy(cache.dir[0..self.dir_len], self.dir[0..self.dir_len]);
        cache.dir_len = self.dir_len;
        cache.computer = self.computer;
        cache.segment = b.segment;
        cache.offset = b.offset;
        cache.len = b.len;
        cache.prev = b.prev;
        cache.hash_after = after;
        cache.valid = true;
        return cache.lines.items;
    }

    fn readBlockBytes(self: *const Scope, gpa: std.mem.Allocator, fd: sys.Fd, b: *const Block, buf: *std.ArrayList(u8)) QueryError!void {
        try buf.resize(gpa, @intCast(b.len));
        if (try self.ops.preadFull(fd, buf.items, b.offset) != buf.items.len) return error.Damaged;
    }

    fn verifyBlock(
        self: *const Scope,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        b: *const Block,
        expected_after: [32]u8,
        raw: []const u8,
        out_lines: *std.ArrayList(Line),
    ) QueryError!void {
        var chain = Chain.initAt(self.computer, b.prev, b.seq);
        var frames: segment.Frames = .{ .bytes = raw, .pos = 0 };
        out_lines.clearRetainingCapacity();
        try out_lines.ensureTotalCapacity(gpa, @intCast(b.lines));
        while (true) {
            switch (frames.next()) {
                .line => |l| {
                    if (out_lines.items.len == b.lines) return error.Damaged;
                    var line = try chain.line(arena, b.segment, b.offset + l.offset, l.bytes);
                    line.block_end_seq = b.seq + b.lines - 1;
                    out_lines.appendAssumeCapacity(line);
                },
                .end => break,
                .torn, .damaged => return error.Damaged,
            }
        }
        if (out_lines.items.len != b.lines or !std.mem.eql(u8, &chain.prev, &expected_after)) return error.Damaged;
    }

    /// Line `at.seq`, read where `at` says it is and checked against the hash `at` holds, which
    /// a `walk` handed out. The caller frees it.
    pub fn readLine(self: *const Scope, gpa: std.mem.Allocator, at: Located) QueryError![]u8 {
        var seg_fd: SegmentFd = .{};
        defer seg_fd.close();
        return self.readLineWith(gpa, &seg_fd, at);
    }

    /// `readLine`, reusing a caller-owned `SegmentFd` across reads from the same segment.
    pub fn readLineWith(self: *const Scope, gpa: std.mem.Allocator, seg_fd: *SegmentFd, at: Located) QueryError![]u8 {
        const fd = try seg_fd.ensure(self, at.segment);
        const bytes = try gpa.alloc(u8, segment.frame_header_size + @as(usize, at.len));
        errdefer gpa.free(bytes);
        const got = try self.ops.preadFull(fd, bytes, at.offset);
        if (got != bytes.len) return error.Damaged;
        var frames: segment.Frames = .{ .bytes = bytes, .pos = 0 };
        switch (frames.next()) {
            .line => |l| if (l.bytes.len != at.len or !std.mem.eql(u8, &segment.lineHash(l.bytes), &at.hash)) return error.Damaged,
            .end, .torn, .damaged => return error.Damaged,
        }
        std.mem.copyForwards(u8, bytes[0..at.len], bytes[segment.frame_header_size..]);
        return gpa.realloc(bytes, at.len);
    }

    /// The lines that match `q`, read from the blocks that may hold them, each as it is stored,
    /// then a newline, as `query` hands them out from the record read whole. Every line read is
    /// checked against the hashes the scope holds (`walk`).
    pub fn query(self: *const Scope, gpa: std.mem.Allocator, q: Query, out: *std.ArrayList(u8)) QueryError!Page {
        return self.queryCached(gpa, q, null, out);
    }

    /// `query`, optionally reusing a caller-owned `BlockCache`.
    pub fn queryCached(self: *const Scope, gpa: std.mem.Allocator, q: Query, cache: ?*BlockCache, out: *std.ArrayList(u8)) QueryError!Page {
        var pager: Pager = .{ .gpa = gpa, .q = q, .out = out };
        if (q.limit) |lim| if (lim == 0) return pager.page;
        const from = if (q.after_seq) |a| std.math.add(u64, a, 1) catch return pager.page else 1;
        try self.walkWith(gpa, from, .{ .since_ns = q.since_ns, .until_ns = q.until_ns, .kinds = kindsOf(q) }, null, cache, &pager, Pager.take);
        return pager.page;
    }

    /// Reads matching lines newest-first from disk, stopping at `limit`, `byte_budget`, or
    /// `block_budget` verified blocks, and appends them to `out` in ascending `seq` order.
    pub fn browse(self: *const Scope, gpa: std.mem.Allocator, q: BrowseQuery, out: *std.ArrayList(u8)) QueryError!BrowsePage {
        return self.browseCached(gpa, q, null, out);
    }

    /// `browse`, optionally reusing a caller-owned `BlockCache`.
    pub fn browseCached(self: *const Scope, gpa: std.mem.Allocator, q: BrowseQuery, cache_opt: ?*BlockCache, out: *std.ArrayList(u8)) QueryError!BrowsePage {
        var page: BrowsePage = .{
            .total_lines = self.next_seq - 1,
            .report_count = self.report_count,
        };
        if (q.limit) |lim| if (lim == 0) return page;
        const blocks = self.blocks.items;
        if (blocks.len == 0 or self.next_seq <= 1) return page;
        const lo_seq: u64 = if (q.after_seq) |a| std.math.add(u64, a, 1) catch return page else 1;
        const hi_seq: u64 = @min(q.before_seq orelse self.next_seq, self.next_seq);
        if (lo_seq >= hi_seq) return page;

        const filter: Filter = .{
            .since_ns = q.since_ns,
            .until_ns = q.until_ns,
            .kinds = kindsOf(.{ .kinds = q.kinds, .is = q.is }),
        };
        const needle = q.search orelse "";

        const Picked = struct { off: usize, len: usize, seq: u64, clean_json: bool };
        var picked: std.ArrayList(Picked) = .empty;
        defer picked.deinit(gpa);
        var picked_bytes: std.ArrayList(u8) = .empty;
        defer picked_bytes.deinit(gpa);

        var own_cache: BlockCache = .{};
        defer own_cache.deinit(gpa);
        const cache = cache_opt orelse &own_cache;
        var own_seg_fd: SegmentFd = .{};
        defer own_seg_fd.close();
        var redact_arena: std.heap.ArenaAllocator = .init(gpa);
        defer redact_arena.deinit();

        var used: usize = 0;
        var blocks_scanned: usize = 0;
        var bi = self.blockOf(hi_seq - 1);
        outer: while (true) {
            const b = &blocks[bi];
            if (b.seq + b.lines <= lo_seq) break;
            if (filter.mayHold(b)) {
                const lines = try self.readBlock(gpa, &own_seg_fd, cache, b, self.hashAfter(bi));
                var j = lines.len;
                while (j > 0) {
                    j -= 1;
                    const line = &lines[j];
                    if (line.at.seq >= hi_seq) continue;
                    if (line.at.seq < lo_seq) break :outer;
                    if (!filter.lets(line)) continue;
                    if (needle.len > 0) {
                        // Redact own-field names and verify leak status BEFORE matching `needle` so
                        // search can neither match a redacted secret nor act as a boolean oracle.
                        var match_bytes = line.bytes;
                        if (q.guard) |g| {
                            if (own_fields.mayChange(line.bytes)) {
                                _ = redact_arena.reset(.retain_capacity);
                                if (try own_fields.handedOut(redact_arena.allocator(), line.bytes, g)) |redacted| {
                                    match_bytes = redacted;
                                }
                            }
                        }
                        if (q.leak_check) |check| {
                            if (try check(q.leak_ctx.?, match_bytes, line.clean_json)) {
                                page.leaked = true;
                                break :outer;
                            }
                        }
                        if (!containsAsciiIgnoreCase(match_bytes, needle) and !json.holdsText(match_bytes, needle)) continue;
                    }
                    const full = if (q.limit) |lim| picked.items.len >= lim else false;
                    const over = if (q.byte_budget) |budget| used + line.bytes.len + 1 > budget else false;
                    if (full or over) {
                        if (picked.items.len == 0 and over) {
                            page.oversized = true;
                            page.next_before_seq = line.at.seq;
                        } else if (picked.items.len > 0) {
                            page.next_before_seq = picked.items[picked.items.len - 1].seq;
                        }
                        break :outer;
                    }
                    const off = picked_bytes.items.len;
                    try picked_bytes.appendSlice(gpa, line.bytes);
                    try picked.append(gpa, .{
                        .off = off,
                        .len = line.bytes.len,
                        .seq = line.at.seq,
                        .clean_json = line.clean_json,
                    });
                    used += line.bytes.len + 1;
                }
                blocks_scanned += 1;
            }
            if (bi == 0 or b.seq <= lo_seq) break;
            if (q.block_budget > 0 and blocks_scanned >= q.block_budget) {
                page.next_before_seq = b.seq;
                break;
            }
            bi -= 1;
        }

        if (picked.items.len > 0) {
            try out.ensureUnusedCapacity(gpa, used);
            var k = picked.items.len;
            while (k > 0) {
                k -= 1;
                const p = picked.items[k];
                out.appendSliceAssumeCapacity(picked_bytes.items[p.off .. p.off + p.len]);
                out.appendAssumeCapacity('\n');
                if (!p.clean_json) page.all_clean_json = false;
            }
            page.lines = picked.items.len;
        }
        return page;
    }

    /// `verify` of the scope's files, against what this writer knows of them: they must end at the
    /// line it last wrote, and the `head` file must be there and name the line it last named, so
    /// lines taken away whole, and a head taken away or put back to an earlier line, show. Lines
    /// written since the last commit are past the one `head` names, and the scope is whole with
    /// them.
    pub fn verify(self: *const Scope) ReadError!Report {
        var report = try verifyFiles(self.gpa, self.ops, self.dirZ(), self.computer, self);
        switch (report.outcome) {
            .intact => {},
            .damaged, .version_unsupported, .torn_tail => return report,
        }
        const mine = self.head();
        const same = if (mine) |m| matchesHead(report.head, m) else report.head == null;
        if (!same) {
            report.outcome = .damaged;
            report.bad_segment = report.segments;
            report.bad_offset = 0;
        }
        return report;
    }
};

/// Lines of a scope that follow one another in one segment, `len` bytes from `offset`, the first
/// numbered `seq`. A block is begun at each segment's first line and once the last one holds
/// `block_size` bytes or more, so a reader reads one block, never a segment, to reach a line.
/// Held in memory only: about 0.1% of the record's size.
pub const Block = struct {
    seq: u64,
    lines: u64,
    segment: u32,
    offset: u64,
    len: u64,
    /// The hash of the line before the block's first, zero for the record's first line.
    prev: [32]u8,
    /// The earliest and the latest time its lines hold, as they hold it.
    min_time_ns: i64,
    max_time_ns: i64,
    /// The kinds of its lines, a bit of `KindIndex` each.
    kinds: u8,
    /// The receipt sections of its lines, a bit of `Section` each (packed in trailing padding).
    sections: u8 = all_sections,
    /// Per-block flags (`block_has_long_line`), packed in the remaining trailing padding byte.
    flags: u8 = 0,
};

/// A line longer than this is long: a panel's fold counts it rather than reads it.
const long_line = 64 << 10;
pub const block_has_long_line: u8 = 1 << 0;

comptime {
    std.debug.assert(@sizeOf(Block) == 88);
}

pub const block_size = 64 << 10;
/// Initial block reservation on open; grows smoothly up to `blocks_reserve`.
const blocks_reserve_init = 16;
/// Maximum blocks a scope reserves at a time: 64 MiB of lines.
const blocks_reserve = 1024;

/// The buffers a line is made in, made once (`Scope.scratch`): the line itself (prefixed with
/// room for its 8-byte frame header so each append is one `pwrite`), and the memory a filter
/// takes for the text it changes. One is enough for every scope of one writer, which writes one
/// line at a time.
pub const Scratch = struct {
    gpa: std.mem.Allocator,
    line: []u8,
    filter_bytes: []u8,
    fba: std.heap.FixedBufferAllocator,

    /// A secret's value taken out of a string can make it longer, by its placeholder: room for
    /// a line of strings each that much longer.
    const filter_size = 4 * segment.line_size_max;

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!*Scratch {
        const sc = try gpa.create(Scratch);
        errdefer gpa.destroy(sc);
        const line = try gpa.alloc(u8, segment.frame_header_size + segment.line_size_max + 1);
        errdefer gpa.free(line);
        const filter_bytes = try gpa.alloc(u8, filter_size);
        sc.* = .{ .gpa = gpa, .line = line, .filter_bytes = filter_bytes, .fba = .init(filter_bytes) };
        return sc;
    }

    pub fn deinit(sc: *Scratch) void {
        sc.wipe(sc.line.len);
        const gpa = sc.gpa;
        gpa.free(sc.line);
        gpa.free(sc.filter_bytes);
        gpa.destroy(sc);
    }

    /// The memory a filter takes the text it changes from, for one line: given back when the
    /// next line begins.
    pub fn allocator(sc: *Scratch) std.mem.Allocator {
        return sc.fba.allocator();
    }

    fn reset(sc: *Scratch) void {
        sc.fba.reset();
    }

    /// Wipes what the last line left: text that may have held a secret's value before the
    /// filter took it out.
    fn wipe(sc: *Scratch, line_used: usize) void {
        std.crypto.secureZero(u8, sc.line[0..line_used]);
        std.crypto.secureZero(u8, sc.filter_bytes[0..sc.fba.end_index]);
        sc.fba.reset();
    }
};

/// Where a line of a scope is, and its hash: what `Scope.readLine` reads it again with.
pub const Located = struct {
    seq: u64,
    segment: u32,
    /// Where its frame starts in its segment.
    offset: u64,
    len: u32,
    hash: [32]u8,
};

/// A line `Scope.walk` hands out: where it is, its time, its kind, and its bytes as stored, valid
/// until `walk`'s visitor returns.
pub const Line = struct {
    at: Located,
    time_ns: i64,
    kind: KindIndex,
    section: Section = .reports,
    is_report: bool = false,
    is_valid_class: bool = true,
    /// These three as `segment.LineHead` has them.
    read_whole: bool = false,
    clean_json: bool = false,
    counted: ?segment.Counted = null,
    kind_name: []const u8 = "",
    /// True on the last line of this block handed to a `walk` visitor.
    block_end: bool = false,
    /// Last `seq` contained in the block that holds this line.
    block_end_seq: u64 = 0,
    bytes: []const u8,
};

/// The lines a walk hands out: in a span of time, and of some kinds and sections.
pub const Filter = struct {
    since_ns: ?i64 = null,
    until_ns: ?i64 = null,
    /// A bit of `KindIndex` for each kind let through.
    kinds: u8 = all_kinds,
    /// A bit of `Section` for each receipt section let through.
    sections: u8 = all_sections,
    /// When true, never skip a block/line exceeding 64 KiB (used by panel folds for exact `skipped` counts).
    keep_long_lines: bool = false,

    fn lets(f: Filter, l: *const Line) bool {
        if (f.since_ns) |since| if (l.time_ns < since) return false;
        if (f.until_ns) |until| if (l.time_ns >= until) return false;
        if (f.keep_long_lines and l.bytes.len > long_line) return true;
        if (f.kinds & kindBit(l.kind) == 0) return false;
        return f.sections & sectionBit(l.section) != 0;
    }

    /// Whether a line of `b` may be let through: a block of none of the kinds/sections, or whose
    /// times all fall outside the span, holds none.
    fn mayHold(f: Filter, b: *const Block) bool {
        if (f.since_ns) |since| if (b.max_time_ns < since) return false;
        if (f.until_ns) |until| if (b.min_time_ns >= until) return false;
        if (f.keep_long_lines and (b.flags & block_has_long_line) != 0) return true;
        if (f.kinds & b.kinds == 0) return false;
        return f.sections & b.sections != 0;
    }
};

const all_kinds: u8 = (1 << (@backingInt(KindIndex.report) + 1)) - 1;

fn kindBit(k: KindIndex) u8 {
    return @as(u8, 1) << @intCast(@backingInt(k));
}

fn isReport(is: Is) bool {
    return switch (is) {
        .fact => false,
        .report => true,
    };
}

/// The kinds `q` asks for, facts or reports among them.
fn kindsOf(q: Query) u8 {
    var mask: u8 = if (q.kinds) |k| @intCast(k & all_kinds) else all_kinds;
    if (q.is) |want| switch (want) {
        .fact => mask &= ~kindBit(.report),
        .report => mask &= kindBit(.report),
    };
    return mask;
}

/// The page `Scope.query` makes of the lines a walk hands it, as `queryWithSys` makes its own:
/// lines up to the limit and the byte budget, and, when a line that matches is left out, the
/// last line handed out as where the next page starts after.
const Pager = struct {
    gpa: std.mem.Allocator,
    q: Query,
    out: *std.ArrayList(u8),
    page: Page = .{ .lines = 0, .next_seq = null },
    used: usize = 0,
    last_seq: u64 = 0,

    fn take(p: *Pager, line: *const Line) QueryError!bool {
        const full = if (p.q.limit) |lim| p.page.lines >= lim else false;
        const over = if (p.q.byte_budget) |budget| p.used + line.bytes.len + 1 > budget else false;
        if (full or over) {
            p.page.next_seq = p.last_seq;
            return false;
        }
        try p.out.appendSlice(p.gpa, line.bytes);
        try p.out.append(p.gpa, '\n');
        if (!line.clean_json) p.page.all_clean_json = false;
        p.used += line.bytes.len + 1;
        p.page.lines += 1;
        p.last_seq = line.at.seq;
        return true;
    }
};

/// Flushes `parent`, into which the directory `p` was just made when `made`. A flush that fails
/// may have dropped the entry while the system's cache still shows it (`fail_dropping`): a run
/// after this one would find the directory, take it for durable, and nothing would ever flush its
/// entry again. So the directory, still empty, is removed before the failure is returned, and the
/// next run makes it anew.
pub fn flushNewDir(ops: *const sys.Sys, parent: [:0]const u8, p: [:0]const u8, made: bool) error{WriteFailed}!void {
    ops.flushDir(parent) catch |err| switch (err) {
        error.WriteFailed => {
            if (made) ops.rmdir(p) catch |rm_err| switch (rm_err) {
                // The flush already failed and says so.
                error.WriteFailed => {},
            };
            return error.WriteFailed;
        },
    };
}

fn headerDamaged(bytes: []const u8) bool {
    _ = segment.decodeHeader(bytes[0..segment.header_size]) catch |err| switch (err) {
        error.Damaged => return true,
        error.VersionUnsupported => return false,
    };
    return false;
}

fn writeLine(jw: *json.Stringify, scope: *const Scope, time_ns: i64, kind: []const u8, source: Source, fields: anytype) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(source.lineVersion());
    try jw.objectField("seq");
    try jw.write(scope.next_seq);
    try jw.objectField("prev");
    const hex = segment.hexOf(&scope.prev);
    try jw.write(@as([]const u8, &hex));
    try jw.objectField("time");
    var tbuf: [30]u8 = undefined;
    try jw.write(json.rfc3339(&tbuf, time_ns));
    try jw.objectField("computer");
    var cbuf: [24]u8 = undefined;
    try jw.write(scopeName(&cbuf, scope.computer));
    try jw.objectField("source");
    try jw.beginObject();
    switch (source) {
        .engine_event => |e| {
            try jw.objectField("engine_event");
            try jw.write(e.seq);
            try jw.objectField("history");
            try json.writeHistory(jw, @fromBackingInt(e.history));
        },
        .outside_fact => |who| {
            try jw.objectField("outside");
            try jw.write(@tagName(who));
        },
        .inside_report => |who| {
            try jw.objectField("inside");
            try jw.write(@tagName(who));
        },
    }
    try jw.endObject();
    try jw.objectField("is");
    try jw.write(@tagName(source.is()));
    try jw.objectField("kind");
    try jw.write(kind);
    try fields.writeFields(jw);
    try jw.endObject();
}

/// `engine` for the engine's scope, `c<id>` for a computer's.
pub fn scopeName(buf: *[24]u8, computer: u64) []const u8 {
    if (computer == 0) return "engine";
    return std.fmt.bufPrint(buf, "c{d}", .{computer}) catch |err| switch (err) {
        error.NoSpaceLeft => "engine",
    };
}

/// The segment numbers in `dir`, sorted. A directory that is not there is `NotFound`, one that
/// cannot be read `ReadFailed`, and only a directory with no segment in it has none.
pub fn listSegments(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8) error{ OutOfMemory, ReadFailed, NotFound }![]u32 {
    const names = ops.listDir(gpa, dir) catch |err| switch (err) {
        error.NotFound => return error.NotFound,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.ReadFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer sys.freeNames(gpa, names);
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    for (names) |n| {
        if (segment.segmentNumber(n)) |num| try out.append(gpa, num);
    }
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------------------------
// Reading: verify and query never change a byte
// ---------------------------------------------------------------------------------------------

pub const Outcome = enum {
    /// Every header, frame, number and link of the chain checks out, up to the head and past it.
    intact,
    /// A byte changed, or lines are missing: a checksum, a number, a link or the head does not
    /// match.
    damaged,
    /// A segment or a line of a format this build does not read.
    version_unsupported,
    /// The last frame, after the line the head names, stops before its end or holds no line: what
    /// a stop mid-write leaves, before the engine cuts it.
    torn_tail,
};

pub const Report = struct {
    outcome: Outcome,
    segments: u32,
    lines: u64,
    /// The scope's last line as read, or null when it has none.
    head: ?Head,
    /// Where the first problem is, when there is one.
    bad_segment: ?u32,
    bad_offset: ?u64,
};

pub const ReadError = error{ OutOfMemory, ReadFailed, NameTooLong };

/// Checks every segment header, frame checksum, line number, link and time of the chain of a
/// scope, and that the scope's `head` names a line it holds. A scope whose directory is not
/// there is damaged: a record that was written and then taken away is never read as empty.
pub fn verify(gpa: std.mem.Allocator, dir: [:0]const u8, computer: u64) ReadError!Report {
    return verifyWithSys(gpa, &sys.real, dir, computer);
}

/// `verify`, on the machine `ops`.
pub fn verifyWithSys(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, computer: u64) ReadError!Report {
    return verifyFiles(gpa, ops, dir, computer, null);
}

/// `verifyWithSys`, or, for the scope's `writer`, with lines past the one the `head` file names:
/// that line is then one of the chain, and the one the writer knows the file to name.
fn verifyFiles(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, computer: u64, writer: ?*const Scope) ReadError!Report {
    var report: Report = .{ .outcome = .intact, .segments = 0, .lines = 0, .head = null, .bad_segment = null, .bad_offset = null };
    const segments = listSegments(gpa, ops, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
        error.NotFound => {
            report.outcome = .damaged;
            return report;
        },
    };
    defer gpa.free(segments);
    const head_file = readHeadFileWithSys(gpa, ops, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
        // A head that does not read is damage like any other.
        error.Damaged, error.NameTooLong => {
            report.outcome = .damaged;
            return report;
        },
    };
    var chain = Chain.init(computer);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var stream_buf: std.ArrayList(u8) = .empty;
    defer stream_buf.deinit(gpa);
    const fail = struct {
        fn at(r: *Report, outcome: Outcome, seg: u32, offset: u64) Report {
            r.outcome = outcome;
            r.bad_segment = seg;
            r.bad_offset = offset;
            return r.*;
        }
    }.at;
    // Whether the line the head names was read, as it names it.
    var head_read = false;
    for (segments, 1..) |n, expected| {
        report.segments += 1;
        if (n != expected) return fail(&report, .damaged, n, 0);
        const fd = try openSegmentForRead(ops, dir, n);
        defer ops.close(fd);
        var stream = try SegmentStream.begin(gpa, ops, fd, &stream_buf, .fail);
        const hbytes = stream.headerBytes();
        if (stream.filled < segment.header_size) return fail(&report, tornOutcome(&report, n == segments.len, head_file), n, 0);
        chain.header(n, hbytes) catch |err| switch (err) {
            error.Damaged => return fail(&report, .damaged, n, 0),
            error.VersionUnsupported => return fail(&report, .version_unsupported, n, 0),
            error.OutOfMemory => return error.OutOfMemory,
        };
        while (true) {
            // What the writer took back, or a part of a line it could not write, is no line: it
            // cuts it before its next.
            if (writer) |w| if (w.cut_due and n == w.segment and stream.file_offset + stream.pos == w.size) break;
            switch (try stream.next(gpa)) {
                .line => |l| {
                    const used_arena = chain.verifyLine(arena.allocator(), l.bytes) catch |err| switch (err) {
                        error.Damaged => return fail(&report, .damaged, n, l.offset),
                        error.VersionUnsupported => return fail(&report, .version_unsupported, n, l.offset),
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    if (used_arena) _ = arena.reset(.retain_capacity);
                    report.lines += 1;
                    report.head = .{ .seq = chain.lines, .hash = chain.prev, .segment = n };
                    if (head_file) |hf| if (chain.lines == hf.seq and n == hf.segment and std.mem.eql(u8, &chain.prev, &hf.hash)) {
                        head_read = true;
                    };
                },
                .end => break,
                .torn => |at| return fail(&report, tornOutcome(&report, n == segments.len, head_file), n, at),
                .damaged => |at| return fail(&report, .damaged, n, at),
            }
        }
    }
    // The last line is the one the head names, in the segment it names: lines cut from the
    // end, lines added past it, or another chain in their place all show against it.
    const whole = if (writer) |w|
        w.knowsHeadFile(head_file) and (head_file == null or head_read)
    else if (head_file) |hf|
        matchesHead(report.head, hf)
    else
        true;
    if (!whole) return fail(&report, .damaged, @intCast(segments.len), 0);
    return report;
}

/// What a segment that ends inside its header or a frame is, once `report.lines` lines were read:
/// a tail cut short is only after the line the head names, in the last segment. One before it
/// took lines that were committed.
fn tornOutcome(report: *const Report, last_segment: bool, head_file: ?Head) Outcome {
    const before_head = if (head_file) |hf| report.lines < hf.seq else false;
    return if (last_segment and !before_head) .torn_tail else .damaged;
}

fn openSegmentForRead(ops: *const sys.Sys, dir: [:0]const u8, n: u32) error{ ReadFailed, NameTooLong }!sys.Fd {
    var name_buf: [32]u8 = undefined;
    var path_buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&path_buf, "{s}/{s}", .{ dir, segment.segmentName(&name_buf, n) });
    return ops.open(p, .read) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
}

pub const Query = struct {
    since_ns: ?i64 = null,
    until_ns: ?i64 = null,
    /// Only lines whose `kindIndex` has its bit set; all when null.
    kinds: ?u64 = null,
    /// Only facts, or only reports; both when null.
    is: ?Is = null,
    limit: ?u32 = null,
    /// Only lines after this one.
    after_seq: ?u64 = null,
    /// The most bytes of lines, with their newlines, to hand out.
    byte_budget: ?usize = null,
};

/// The kinds of line a query can ask for, by bit: what a computer did, seen from outside, what
/// Ravine did, and what a program inside reported.
pub const KindIndex = api.RecordKind;

/// The bit of a line that says `is_report` and names `kind`, as `api.StoredKind` sorts it.
pub fn kindIndex(is_report: bool, kind: []const u8) KindIndex {
    return api.StoredKind.of(kind).queryKind(is_report);
}

pub const Page = struct {
    lines: u64,
    /// The last line handed out, when more lines match after it.
    next_seq: ?u64,
    /// True when every line appended to the page passed `segment.parseLineHead`'s canonical
    /// JSON validator (`segment.LineHead.clean_json`).
    all_clean_json: bool = true,
};

pub const BrowseQuery = struct {
    since_ns: ?i64 = null,
    until_ns: ?i64 = null,
    kinds: ?u64 = null,
    is: ?Is = null,
    limit: ?u32 = null,
    /// Exclusive lower bound: only lines with `seq > after_seq`.
    after_seq: ?u64 = null,
    /// Exclusive upper bound: only lines with `seq < before_seq` (null = from the newest line).
    before_seq: ?u64 = null,
    /// What a line has to hold, capital or small in ASCII: as the line is stored, or as a person reads its
    /// texts (`io.json.holdsText`).
    search: ?[]const u8 = null,
    /// Maximum bytes of lines (including trailing newlines) to return in one page.
    byte_budget: ?usize = null,
    /// Maximum blocks read from disk per call (0 = unlimited). Keeps rare searches from stalling
    /// the single-threaded engine loop while guaranteeing strictly decreasing `next_before_seq`.
    block_budget: usize = 64,
    /// Optional secret guard applied to own-field names before matching `search`.
    guard: ?*const search.Guard = null,
    /// Optional leak predicate checked on every scanned line before matching `search` so a
    /// non-matching search cannot distinguish a leaking line from a non-leaking one.
    leak_check: ?*const fn (ctx: *const anyopaque, raw: []const u8, clean_json: bool) error{OutOfMemory}!bool = null,
    leak_ctx: ?*const anyopaque = null,
};

pub const BrowsePage = struct {
    lines: u64 = 0,
    /// Pass as `before_seq` on the next call to continue scanning older lines; null at start of span.
    next_before_seq: ?u64 = null,
    /// Total lines currently stored in this scope (`next_seq - 1`).
    total_lines: u64 = 0,
    /// Total visible report lines (`is_report`, excluding internal `checkpoint_moment` marks).
    report_count: u64 = 0,
    /// True when a single matching line exceeded `byte_budget` with no earlier line emitted.
    oversized: bool = false,
    /// True when `leak_check` refused a scanned line during search.
    leaked: bool = false,
    all_clean_json: bool = true,
};

/// Case-insensitive ASCII substring search (non-ASCII bytes compare verbatim).
pub fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const first_lo = std.ascii.toLower(needle[0]);
    const first_hi = std.ascii.toUpper(needle[0]);
    var i: usize = 0;
    const end = haystack.len - needle.len + 1;
    while (i < end) : (i += 1) {
        const b = haystack[i];
        if (b != first_lo and b != first_hi) continue;
        var matched = true;
        for (needle[1..], 1..) |nb, k| {
            if (std.ascii.toLower(haystack[i + k]) != std.ascii.toLower(nb)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

pub const QueryError = ReadError || error{ Damaged, VersionUnsupported };

/// Appends the lines of a scope that match `q` to `out`, each as it is stored, then a newline.
/// Every line read is checked against the chain, so a damaged record is refused, never handed
/// out in part as if whole. A scope whose directory is not there is `Damaged`.
pub fn query(gpa: std.mem.Allocator, dir: [:0]const u8, computer: u64, q: Query, out: *std.ArrayList(u8)) QueryError!Page {
    return queryWithSys(gpa, &sys.real, dir, computer, q, out);
}

/// `query`, on the machine `ops`.
pub fn queryWithSys(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, computer: u64, q: Query, out: *std.ArrayList(u8)) QueryError!Page {
    const head_file = readHeadFileWithSys(gpa, ops, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
        error.Damaged, error.NameTooLong => return error.Damaged,
    };
    var last: ?Head = null;
    // Lines past the page are still read, to check the chain and the head to its end.
    var page_full = if (q.limit) |lim| lim == 0 else false;
    const segments = listSegments(gpa, ops, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
        error.NotFound => return error.Damaged,
    };
    defer gpa.free(segments);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var stream_buf: std.ArrayList(u8) = .empty;
    defer stream_buf.deinit(gpa);
    var chain = Chain.init(computer);
    var page: Page = .{ .lines = 0, .next_seq = null };
    var last_seq: u64 = 0;
    var used: usize = 0;
    for (segments, 1..) |n, expected| {
        if (n != expected) return error.Damaged;
        const fd = try openSegmentForRead(ops, dir, n);
        defer ops.close(fd);
        var stream = try SegmentStream.begin(gpa, ops, fd, &stream_buf, .fail);
        const hbytes = stream.headerBytes();
        // A segment being begun has no header yet, and no line.
        if (stream.filled < segment.header_size and n == segments.len) break;
        try chain.header(n, hbytes);
        while (true) {
            _ = arena.reset(.retain_capacity);
            switch (try stream.next(gpa)) {
                .line => |l| {
                    const line = try chain.line(arena.allocator(), n, l.offset, l.bytes);
                    const seq = line.at.seq;
                    last = .{ .seq = seq, .hash = line.at.hash, .segment = n };
                    if (page_full) continue;
                    if (q.after_seq) |a| if (seq <= a) continue;
                    if (q.since_ns) |since| if (line.time_ns < since) continue;
                    if (q.until_ns) |until| if (line.time_ns >= until) continue;
                    if (q.is) |want| if (line.is_report != isReport(want)) continue;
                    if (q.kinds) |mask| {
                        const bit: u64 = @as(u64, 1) << @backingInt(line.kind);
                        if (mask & bit == 0) continue;
                    }
                    const full = if (q.limit) |lim| page.lines >= lim else false;
                    const over = if (q.byte_budget) |budget| used + l.bytes.len + 1 > budget else false;
                    if (full or over) {
                        page.next_seq = last_seq;
                        page_full = true;
                        continue;
                    }
                    try out.appendSlice(gpa, l.bytes);
                    try out.append(gpa, '\n');
                    if (!line.clean_json) page.all_clean_json = false;
                    used += l.bytes.len + 1;
                    page.lines += 1;
                    last_seq = seq;
                },
                .end => break,
                // The engine cuts a torn tail when it starts; one seen here is still being
                // written, after the last committed line.
                .torn => if (n == segments.len) break else return error.Damaged,
                .damaged => return error.Damaged,
            }
        }
    }
    if (head_file) |hf| if (!matchesHead(last, hf)) return error.Damaged;
    return page;
}

/// Whether the last line read is the one the head names.
fn matchesHead(last: ?Head, head: Head) bool {
    const l = last orelse return false;
    return l.seq == head.seq and l.segment == head.segment and std.mem.eql(u8, &l.hash, &head.hash);
}

pub const HeadFileError = ReadError || error{Damaged};

/// Reads a scope's `head` file: the last line the recorder made durable, or null when there is
/// none. A head that cannot be read is `ReadFailed`; one that reads and does not hold a head is
/// `Damaged`.
pub fn readHeadFile(gpa: std.mem.Allocator, dir: [:0]const u8) HeadFileError!?Head {
    return readHeadFileWithSys(gpa, &sys.real, dir);
}

pub fn readHeadFileWithSys(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8) HeadFileError!?Head {
    var path_buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&path_buf, "{s}/head", .{dir});
    const bytes = ops.readFileAlloc(gpa, p, 4096) catch |err| switch (err) {
        error.NotFound => return null,
        error.TooLarge => return error.Damaged,
        error.AccessDenied, error.OpenFailed, error.ReadFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer gpa.free(bytes);
    const H = struct { v: u16, seq: u64, hash: []const u8, segment: u32 };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const h = std.json.parseFromSliceLeaky(H, arena.allocator(), bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Damaged,
    };
    if (h.v != 1 or h.hash.len != 64 or h.seq == 0) return error.Damaged;
    var hash: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&hash, h.hash) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidLength, error.NoSpaceLeft => return error.Damaged,
    };
    return .{ .seq = h.seq, .hash = hash, .segment = h.segment };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const SimSys = io.sim_sys.SimSys;

test {
    _ = segment;
    _ = counts;
    _ = named;
    _ = search;
    _ = own_fields;
}

const t0: i64 = 1_764_288_000_000_000_000;

/// A source that writes lines that are `is`.
fn sourceOf(is: Is) Source {
    return switch (is) {
        .fact => .{ .outside_fact = .recorder },
        .report => .{ .inside_report = .probe },
    };
}

/// A line's own field: its number, so a reader can tell each line apart.
const Numbered = struct {
    n: u64,

    pub fn writeFields(self: Numbered, jw: *json.Stringify) json.Error!void {
        try jw.objectField("n");
        try jw.write(self.n);
    }
};

/// Every line of a scope, as a reader is handed them, each checked against the line written.
fn expectLines(ops: *const sys.Sys, dir: [:0]const u8, count: u64) !void {
    return expectLinesWith(testing.allocator, ops, dir, count);
}

fn expectLinesWith(alloc: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, count: u64) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const page = try queryWithSys(alloc, ops, dir, 1, .{}, &out);
    try testing.expectEqual(count, page.lines);
    var it = std.mem.splitScalar(u8, out.items, '\n');
    var seq: u64 = 1;
    while (it.next()) |l| : (seq += 1) {
        if (l.len == 0) break;
        var want_buf: [64]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, ",\"n\":{d}}}", .{seq});
        try testing.expect(std.mem.endsWith(u8, l, want));
    }
    try testing.expectEqual(count + 1, seq);
}

const Writer = struct {
    const lines_total = 9;
    /// Small enough that the lines fill three segments.
    const segment_size = 900;

    /// Lines whose commit returned: what the engine may have let out.
    committed: u64 = 0,
    /// The last line of the scope when a run last opened it: what a reader may have been handed.
    seen: u64 = 0,
    /// The commits a run makes before it returns, as a writer the machine stops just after it
    /// let them out, or just after it opened the scope for 0; every commit when null.
    stop_after: ?u64 = null,

    fn run(w: *Writer, ops: *const sys.Sys) !void {
        return w.runWith(testing.allocator, ops);
    }

    fn runWith(w: *Writer, alloc: std.mem.Allocator, ops: *const sys.Sys) !void {
        var scope = try Scope.openWithSys(alloc, ops, "/rec/c1", 1);
        defer scope.close();
        scope.segment_size_max = segment_size;
        w.seen = if (scope.head()) |h| h.seq else 0;
        if (w.stop_after == 0) return;
        var made: u64 = 0;
        while (scope.next_seq <= lines_total) {
            const n = scope.next_seq;
            try scope.append(t0 + @as(i64, @intCast(n)), "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n });
            if (n % 2 == 0) {
                try scope.commit();
                w.committed = n;
                made += 1;
                if (w.stop_after) |stop| if (made == stop) return;
            }
        }
        try scope.commit();
        w.committed = lines_total;
    }

    /// Opens the scope again: it holds every line committed or seen, perhaps lines written after
    /// them whole, each as it was written, and reads intact.
    fn check(w: *const Writer, ops: *const sys.Sys) !u64 {
        return w.checkWith(testing.allocator, ops);
    }

    fn checkWith(w: *const Writer, alloc: std.mem.Allocator, ops: *const sys.Sys) !u64 {
        var scope = try Scope.openWithSys(alloc, ops, "/rec/c1", 1);
        defer scope.close();
        const n = if (scope.head()) |h| h.seq else 0;
        if (n < w.committed or n < w.seen or n > lines_total) return error.TestUnexpectedResult;
        const report = try scope.verify();
        try testing.expectEqual(Outcome.intact, report.outcome);
        try testing.expectEqual(n, report.lines);
        try expectLinesWith(alloc, ops, "/rec/c1", n);
        return n;
    }
};

/// The calls of a writer's run with no fault, all of them and by kind.
fn cleanRun() !struct { calls: u64, op_calls: std.EnumArray(io.sim_sys.Op, u64) } {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    const calls = sim.calls;
    const op_calls = sim.op_calls;
    try testing.expectEqual(@as(u64, Writer.lines_total), try w.check(&ops));
    const segs = try listSegments(testing.allocator, &ops, "/rec/c1");
    defer testing.allocator.free(segs);
    try testing.expect(segs.len >= 3);
    try sim.expectNoLeaks();
    return .{ .calls = calls, .op_calls = op_calls };
}

/// Runs `total_tasks` across up to 16 worker threads, each with its own `DebugAllocator` and
/// `PoolAllocator`, stopping on the earliest failing index.
fn runFaultWorkers(
    comptime Thread: type,
    comptime Worker: type,
    total_tasks: usize,
    ctx: anytype,
) !struct { runs: u64, fail: ?Worker } {
    const n_workers = parallel_test.workersFor(Thread, total_tasks);
    const Ctx = @TypeOf(ctx);
    const State = struct {
        states: [parallel_test.workers_max]Worker = @splat(.{}),
        ctx: Ctx,
        task_count: usize,
        next: std.atomic.Value(usize) = .init(0),
        stop: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),

        fn step(raw: *anyopaque, i: usize) void {
            const st: *@This() = @ptrCast(@alignCast(raw));
            const w = &st.states[i];
            var pool = parallel_test.PoolAllocator.init(w.dbg.allocator());
            defer pool.deinit();
            const alloc = pool.allocator();
            while (true) {
                const idx = st.next.fetchAdd(1, .monotonic);
                if (idx >= st.task_count or idx >= st.stop.load(.acquire)) return;
                w.step(alloc, &pool, st.ctx, idx) catch |err| {
                    w.err = err;
                    w.fail_idx = idx;
                    _ = st.stop.fetchMin(idx, .acq_rel);
                    return;
                };
                w.local_runs += 1;
            }
        }
    };
    var st: State = .{ .ctx = ctx, .task_count = total_tasks };
    try parallel_test.onThreads(Thread, n_workers, &st, State.step);
    var leaked = false;
    for (st.states[0..n_workers]) |*s| {
        switch (s.dbg.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
    }
    var runs: u64 = 0;
    var best_idx: usize = std.math.maxInt(usize);
    var best_worker: ?usize = null;
    for (st.states[0..n_workers], 0..) |*s, i| {
        runs += s.local_runs;
        if (s.err != null and s.fail_idx < best_idx) {
            best_idx = s.fail_idx;
            best_worker = i;
        }
    }
    if (best_worker) |bi| return .{ .runs = runs, .fail = st.states[bi] };
    if (leaked) return error.MemoryLeak;
    return .{ .runs = runs, .fail = null };
}

test "a failure or a crash at any call of the recorder never loses a committed line" {
    const total = (try cleanRun()).calls;
    const effects = std.enums.values(io.sim_sys.Effect);
    const seeds = [_]u64{ 1, 2 };
    const total_tasks: usize = @intCast(seeds.len * total * effects.len);

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        local_runs: u64 = 0,
        fail_idx: usize = std.math.maxInt(usize),
        fail_k: u64 = 0,
        fail_effect: io.sim_sys.Effect = .fail,
        fail_committed: u64 = 0,
        fail_on_check: bool = false,
        err: ?anyerror = null,

        fn step(self: *@This(), alloc: std.mem.Allocator, _: *parallel_test.PoolAllocator, calls_n: u64, idx: usize) !void {
            const per_seed: usize = @intCast(calls_n * effects.len);
            const seed = seeds[idx / per_seed];
            const rem = idx % per_seed;
            const k: u64 = @intCast(rem / effects.len + 1);
            const effect = effects[rem % effects.len];
            var sim: SimSys = .init(alloc, .{ .seed = seed *% 104_729 +% k });
            defer sim.deinit();
            sim.mkdirDurable("/rec");
            sim.fault = .{ .at = k, .effect = effect };
            const ops = sim.ops();
            var w: Writer = .{};
            if (w.runWith(alloc, &ops)) |_| {} else |err| switch (err) {
                error.WriteFailed, error.ReadFailed => {},
                else => {
                    self.fail_k = k;
                    self.fail_effect = effect;
                    return err;
                },
            }
            try testing.expect(sim.struck);
            try testing.expectEqual(@as(usize, 0), sim.openFds());
            sim.restart();
            _ = w.checkWith(alloc, &ops) catch |err| {
                self.fail_k = k;
                self.fail_effect = effect;
                self.fail_committed = w.committed;
                self.fail_on_check = true;
                return err;
            };
            try w.runWith(alloc, &ops);
            try testing.expectEqual(@as(u64, Writer.lines_total), try w.checkWith(alloc, &ops));
            try sim.expectNoLeaks();
        }
    };
    const res = try runFaultWorkers(std.Thread, Worker, total_tasks, total);
    if (res.fail) |s| {
        if (s.fail_on_check) {
            std.debug.print("call {d} {t}: committed {d}, the scope does not read: {t}\n", .{ s.fail_k, s.fail_effect, s.fail_committed, s.err.? });
        } else if (s.fail_k != 0) {
            std.debug.print("call {d} {t}: the run failed with {t}\n", .{ s.fail_k, s.fail_effect, s.err.? });
        }
        return s.err.?;
    }
    try testing.expectEqual(total * 2 * effects.len, res.runs);
}

test "a frame cut short by a crash is cut on start, and the next line follows the last whole one" {
    // Cuts in the frame's header, and in its line.
    for ([_]u64{ 3, segment.frame_header_size + 10 }) |cut| for (1..6) |i| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        // Each line is two writes, its frame's header then its line; segment headers are more.
        sim.fault = .{ .at = i, .op = .pwrite, .effect = .torn, .cut = cut };
        const ops = sim.ops();
        var w: Writer = .{};
        try testing.expectError(error.WriteFailed, w.run(&ops));
        sim.restart();
        const before = try verifyWithSys(testing.allocator, &ops, "/rec/c1", 1);
        try testing.expect(before.outcome == .torn_tail or before.outcome == .intact);
        _ = try w.check(&ops);
        try w.run(&ops);
        try testing.expectEqual(@as(u64, Writer.lines_total), try w.check(&ops));
        try sim.expectNoLeaks();
    };
}

test "a scope taken away, whole or file by file, is damaged to every reader" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
    defer scope.close();
    try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);

    // Every file gone, the directory kept: the files alone say nothing was written, the writer
    // knows better.
    const names = try ops.listDir(testing.allocator, "/rec/c1");
    defer sys.freeNames(testing.allocator, names);
    for (names) |n| {
        var buf: sys.PathBuf = undefined;
        sim.removeDurable(try sys.pathZ(&buf, "/rec/c1/{s}", .{n}));
    }
    const files_only = try verifyWithSys(testing.allocator, &ops, "/rec/c1", 1);
    try testing.expectEqual(Outcome.intact, files_only.outcome);
    try testing.expectEqual(@as(u64, 0), files_only.lines);
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);

    // The directory gone.
    sim.removeDurable("/rec/c1");
    const gone = try verifyWithSys(testing.allocator, &ops, "/rec/c1", 1);
    try testing.expectEqual(Outcome.damaged, gone.outcome);
    try testing.expectEqual(@as(u64, 0), gone.lines);
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectError(error.Damaged, queryWithSys(testing.allocator, &ops, "/rec/c1", 1, .{}, &out));
    try testing.expectError(error.NotFound, listSegments(testing.allocator, &ops, "/rec/c1"));
}

/// A line's own field: text of any length.
const Texted = struct {
    text: []const u8,

    pub fn writeFields(self: Texted, jw: *json.Stringify) json.Error!void {
        try jw.objectField("text");
        try jw.write(self.text);
    }
};

test "lines written and not yet committed leave a scope whole to its writer, and a line taken from under them does not" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
    defer scope.close();
    // Before the first commit, and after one, with the lines past it in one segment or more.
    scope.segment_size_max = 900;
    var n: u64 = 0;
    for ([_]u64{ 1, 1, 9 }) |count| {
        for (0..count) |_| {
            n += 1;
            try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = n });
        }
        const report = try scope.verify();
        try testing.expectEqual(Outcome.intact, report.outcome);
        try testing.expectEqual(n, report.lines);
        try scope.commit();
        try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
    }
    try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = n + 1 });

    // A head that names a line of another chain, one past the last, or none that reads.
    const head_text = try testing.allocator.dupe(u8, sim.contents("/rec/c1/head").?);
    defer testing.allocator.free(head_text);
    const hash_at = std.mem.indexOf(u8, head_text, "\"hash\":\"").? + "\"hash\":\"".len;
    const other = try testing.allocator.dupe(u8, head_text);
    defer testing.allocator.free(other);
    other[hash_at] = if (other[hash_at] == '0') '1' else '0';
    sim.writeDurable("/rec/c1/head", other);
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);
    const past = try std.mem.replaceOwned(u8, testing.allocator, head_text, "\"seq\":11", "\"seq\":19");
    defer testing.allocator.free(past);
    try testing.expect(!std.mem.eql(u8, past, head_text));
    sim.writeDurable("/rec/c1/head", past);
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);
    sim.writeDurable("/rec/c1/head", "{}");
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);
    sim.writeDurable("/rec/c1/head", head_text);
    try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
    // To a reader of the files alone, a line past the head is one the writer never said it wrote.
    try testing.expectEqual(Outcome.damaged, (try verifyWithSys(testing.allocator, &ops, "/rec/c1", 1)).outcome);
}

test "a head file put back to an earlier line, or taken away, shows to the scope's writer whether a line waits or not" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
    defer scope.close();
    const head_path = "/rec/c1/head";
    var heads: [3][]u8 = undefined;
    for (&heads, 1..) |*text, n| {
        try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = n });
        try scope.commit();
        text.* = try testing.allocator.dupe(u8, sim.contents(head_path).?);
    }
    defer for (heads) |text| testing.allocator.free(text);

    // As the writer wrote it, and as another writer finds it at its start.
    var again = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
    defer again.close();
    for ([_]*Scope{ &again, &scope }) |writer| {
        for ([_]bool{ false, true }) |waits| {
            if (waits) try writer.append(t0, "gap", sourceOf(.fact), Numbered{ .n = 4 });
            try testing.expectEqual(Outcome.intact, (try writer.verify()).outcome);
            for (heads[0..2]) |old| {
                sim.writeDurable(head_path, old);
                try testing.expectEqual(Outcome.damaged, (try writer.verify()).outcome);
            }
            sim.removeDurable(head_path);
            try testing.expectEqual(Outcome.damaged, (try writer.verify()).outcome);
            sim.writeDurable(head_path, heads[2]);
            try testing.expectEqual(Outcome.intact, (try writer.verify()).outcome);
        }
        // The line of the first writer goes, for the second to write its own.
        if (writer == &again) {
            const fd = try again.openSegmentToWrite(1);
            defer ops.close(fd);
            try ops.truncate(fd, scope.size);
        }
    }

    // A head whose write failed may be in place or not: the file is then the one before it or the
    // new one, and nothing earlier.
    for ([_]io.sim_sys.Op{ .rename, .flush_dir }) |op| {
        sim.fault = .{ .at = sim.op_calls.get(op) + 1, .op = op, .effect = .fail };
        try testing.expectError(error.WriteFailed, scope.commit());
        try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
        const now = try testing.allocator.dupe(u8, sim.contents(head_path).?);
        defer testing.allocator.free(now);
        sim.writeDurable(head_path, heads[1]);
        try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);
        sim.removeDurable(head_path);
        try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);
        sim.writeDurable(head_path, now);
    }
    try scope.commit();
    try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
    sim.writeDurable(head_path, heads[2]);
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);
}

test "a last segment cut inside its header is damage when the head names a line of it, and a tail cut short when it does not" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    const segs = try listSegments(testing.allocator, &ops, "/rec/c1");
    defer testing.allocator.free(segs);
    var buf: sys.PathBuf = undefined;
    var name_buf: [32]u8 = undefined;
    const last = try sys.pathZ(&buf, "/rec/c1/{s}", .{segment.segmentName(&name_buf, segs[segs.len - 1])});
    var header: [10]u8 = undefined;
    @memcpy(&header, sim.contents(last).?[0..header.len]);
    sim.writeDurable(last, &header);
    try testing.expectEqual(Outcome.damaged, (try verifyWithSys(testing.allocator, &ops, "/rec/c1", 1)).outcome);
    // The writer's start goes on without the lines that are not there.
    {
        var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
        defer scope.close();
        try testing.expect(scope.mended_last);
    }

    var next_buf: sys.PathBuf = undefined;
    var sim2: SimSys = .init(testing.allocator, .{});
    defer sim2.deinit();
    sim2.mkdirDurable("/rec");
    const ops2 = sim2.ops();
    var w2: Writer = .{};
    try w2.run(&ops2);
    sim2.writeDurable(try sys.pathZ(&next_buf, "/rec/c1/{s}", .{segment.segmentName(&name_buf, segs[segs.len - 1] + 1)}), &header);
    try testing.expectEqual(Outcome.torn_tail, (try verifyWithSys(testing.allocator, &ops2, "/rec/c1", 1)).outcome);
}

test "a line whose write failed part way leaves nothing of it under the lines written after, in its segment or the next" {
    // The line after the one that failed is shorter, or so long that it begins a segment.
    for ([_]usize{ 1, 700 }) |next_len| for ([_]u64{ 3, segment.frame_header_size + 10, segment.frame_header_size + 350 }) |cut| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        const ops = sim.ops();
        const text: [700]u8 = @splat('x');
        {
            var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
            defer scope.close();
            scope.segment_size_max = 1100;
            try scope.append(t0, "gap", sourceOf(.fact), Texted{ .text = "first" });
            try scope.commit();
            // The disk fills while a line is written: its source is refused, and the next
            // source's line comes once there is room.
            sim.fault = .{ .at = sim.op_calls.get(.pwrite) + 1, .op = .pwrite, .effect = .fail_partial, .cut = cut };
            try testing.expectError(error.WriteFailed, scope.append(t0, "gap", sourceOf(.fact), Texted{ .text = text[0..200] }));
            try testing.expect(sim.struck);
            try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
            try scope.append(t0, "gap", sourceOf(.fact), Texted{ .text = text[0..next_len] });
            try scope.commit();
            const report = try scope.verify();
            try testing.expectEqual(Outcome.intact, report.outcome);
            try testing.expectEqual(@as(u64, 2), report.lines);
        }
        sim.crash();
        sim.restart();
        var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
        defer scope.close();
        try testing.expectEqual(@as(u64, 2), scope.head().?.seq);
        try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
    };
}

test "a segment that could not be begun is begun once there is room" {
    for ([_]struct { op: io.sim_sys.Op, effect: io.sim_sys.Effect }{
        .{ .op = .pwrite, .effect = .fail }, .{ .op = .pwrite, .effect = .fail_partial },
        .{ .op = .flush, .effect = .fail },  .{ .op = .flush_dir, .effect = .fail },
    }) |fault| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        const ops = sim.ops();
        const text: [700]u8 = @splat('x');
        {
            var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
            defer scope.close();
            scope.segment_size_max = 1000;
            try scope.append(t0, "gap", sourceOf(.fact), Texted{ .text = &text });
            try scope.commit();
            // The segment before was flushed by the commit: the next flush is of the new header.
            sim.fault = .{ .at = sim.op_calls.get(fault.op) + 1, .op = fault.op, .effect = fault.effect, .cut = 5 };
            try testing.expectError(error.WriteFailed, scope.append(t0, "gap", sourceOf(.fact), Texted{ .text = &text }));
            try testing.expect(sim.struck);
            try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
            try scope.append(t0, "gap", sourceOf(.fact), Texted{ .text = &text });
            try scope.commit();
            try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
        }
        sim.crash();
        sim.restart();
        var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
        defer scope.close();
        try testing.expectEqual(@as(u64, 2), scope.head().?.seq);
    }
}

test "a segment that could not be begun and is back after a stop is taken away: the lines before it are the record" {
    // The disk fails while a segment is begun: its file is taken away, and that is not flushed. A
    // shorter line then goes on in the segment before, and the machine stops, keeping any part of
    // what was not flushed: the file can be back, after a line it does not follow.
    var back: u32 = 0;
    for ([_]io.sim_sys.Fault{
        .{ .at = 0, .op = .flush_dir, .effect = .fail },
        .{ .at = 0, .op = .flush_dir, .effect = .fail_dropping },
        .{ .at = 0, .op = .flush, .effect = .fail },
    }) |fault| for (0..300) |seed| {
        var sim: SimSys = .init(testing.allocator, .{ .seed = seed });
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        const ops = sim.ops();
        const text: [700]u8 = @splat('x');
        {
            var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
            defer scope.close();
            scope.segment_size_max = 1100;
            try scope.append(t0, "gap", sourceOf(.fact), Texted{ .text = &text });
            try scope.commit();
            sim.fault = fault;
            sim.fault.?.at = sim.op_calls.get(fault.op.?) + 1;
            try testing.expectError(error.WriteFailed, scope.append(t0, "gap", sourceOf(.fact), Texted{ .text = &text }));
            try testing.expect(sim.struck);
            try scope.append(t0, "gap", sourceOf(.fact), Texted{ .text = "short" });
        }
        sim.crashAs(.out_of_order);
        sim.restart();
        back += @intFromBool(sim.exists("/rec/c1/000002.ravinerec"));
        {
            var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
            defer scope.close();
            const seq = scope.head().?.seq;
            try testing.expect(seq == 1 or seq == 2);
            try scope.append(t0, "gap", sourceOf(.fact), Texted{ .text = &text });
            try scope.commit();
            const report = try scope.verify();
            try testing.expectEqual(Outcome.intact, report.outcome);
            try testing.expectEqual(seq + 1, report.lines);
        }
        try sim.expectNoLeaks();
    };
    // Some of those stops did bring the file back.
    try testing.expect(back > 20);
}

/// The frames of `bytes`, a segment's whole file: where each one ends.
fn frameEnds(bytes: []const u8, ends: []usize) void {
    var frames: segment.Frames = .{ .bytes = bytes };
    for (ends) |*e| {
        const l = frames.next().line;
        e.* = l.offset + segment.frame_header_size + l.bytes.len;
    }
}

test "after the line the head names, a whole line that does not follow ends the record there, and one before it is damage" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    const seg = "/rec/c1/000001.ravinerec";
    // Two records of the same two lines first, whose later lines are as long in each.
    var files: [2][]u8 = undefined;
    for (&files, [_][]const u8{ "/a", "/b" }, [_]u64{ 3, 6 }) |*f, dir, from| {
        sim.mkdirDurable(dir);
        var dir_buf: sys.PathBuf = undefined;
        var scope = try Scope.openWithSys(gpa, &ops, try sys.pathZ(&dir_buf, "{s}/c1", .{dir}), 1);
        defer scope.close();
        for ([_]u64{ 1, 2, from, from + 1 }) |n| try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = n });
        try scope.commit();
        f.* = try gpa.dupe(u8, sim.contents(try sys.pathZ(&dir_buf, "{s}/c1/000001.ravinerec", .{dir})).?);
    }
    defer for (files) |f| gpa.free(f);
    var ends: [4]usize = undefined;
    frameEnds(files[0], &ends);
    // Line 3 of one and line 4 of the other: written again after they were taken back, and kept in
    // part by a stop.
    const mixed = try gpa.dupe(u8, files[0]);
    defer gpa.free(mixed);
    @memcpy(mixed[ends[2]..], files[1][ends[2]..]);
    var buf: [160]u8 = undefined;
    for ([_]u64{ 2, 3, 4 }) |named_line| {
        sim.mkdirDurable("/rec/c1");
        sim.writeDurable(seg, mixed);
        const at = ends[named_line - 2 ..][0..2];
        const hex = segment.hexOf(&segment.lineHash(mixed[at[0] + segment.frame_header_size .. at[1]]));
        sim.writeDurable("/rec/c1/head", try std.fmt.bufPrint(&buf, "{{\"v\":1,\"seq\":{d},\"hash\":\"{s}\",\"segment\":1}}\n", .{ named_line, &hex }));
        if (named_line == 4) {
            try testing.expectEqual(Outcome.damaged, (try verifyWithSys(gpa, &ops, "/rec/c1", 1)).outcome);
            try testing.expectError(error.Damaged, Scope.openWithSysOptions(gpa, &ops, "/rec/c1", 1, .{ .mends_changed = false }));
            try testing.expectEqualSlices(u8, mixed, sim.contents(seg).?);
            continue;
        }
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        try testing.expectEqual(@as(u64, 3), scope.head().?.seq);
        try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
        try testing.expectEqualSlices(u8, mixed[0..ends[2]], sim.contents(seg).?);
    }
    try sim.expectNoLeaks();
}

test "bytes past the last line of a closed segment are cut when the next segment follows that very line" {
    const gpa = testing.allocator;
    // What an engine left there that began a segment over a part of a line it could not write.
    for ([_]usize{ 1, segment.frame_header_size, 300 }) |len| for ([_]u8{ 0, 'x' }) |byte| {
        var sim: SimSys = .init(gpa, .{});
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        const ops = sim.ops();
        var w: Writer = .{};
        try w.run(&ops);
        const segs = try listSegments(gpa, &ops, "/rec/c1");
        defer gpa.free(segs);
        try testing.expect(segs.len >= 3);
        for ([_][]const u8{ "/rec/c1/000001.ravinerec", "/rec/c1/000002.ravinerec" }) |seg| {
            const whole = sim.contents(seg).?;
            const hurt = try gpa.alloc(u8, whole.len + len);
            defer gpa.free(hurt);
            @memcpy(hurt[0..whole.len], whole);
            @memset(hurt[whole.len..], byte);
            sim.writeDurable(seg, hurt);
        }
        try testing.expectEqual(Outcome.damaged, (try verifyWithSys(gpa, &ops, "/rec/c1", 1)).outcome);
        try testing.expectEqual(@as(u64, Writer.lines_total), try w.check(&ops));
        sim.crash();
        sim.restart();
        try testing.expectEqual(Outcome.intact, (try verifyWithSys(gpa, &ops, "/rec/c1", 1)).outcome);
        try sim.expectNoLeaks();
    };
}

test "a directory that cannot be read, or a head that cannot, is a failure and not damage" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    // An empty scope has no segment and reads intact.
    sim.mkdirDurable("/rec/c2");
    const empty = try listSegments(testing.allocator, &ops, "/rec/c2");
    defer testing.allocator.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
    try testing.expectEqual(Outcome.intact, (try verifyWithSys(testing.allocator, &ops, "/rec/c2", 2)).outcome);

    sim.chmod("/rec/c1", 0);
    try testing.expectError(error.ReadFailed, listSegments(testing.allocator, &ops, "/rec/c1"));
    try testing.expectError(error.ReadFailed, verifyWithSys(testing.allocator, &ops, "/rec/c1", 1));
    sim.chmod("/rec/c1", 0o700);

    // The head's file fails to open: the read failed, and nothing says the record is damaged.
    sim.fault = .{ .at = sim.op_calls.get(.open) + 1, .op = .open, .effect = .fail };
    try testing.expectError(error.ReadFailed, verifyWithSys(testing.allocator, &ops, "/rec/c1", 1));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    sim.fault = .{ .at = sim.op_calls.get(.open) + 1, .op = .open, .effect = .fail };
    try testing.expectError(error.ReadFailed, queryWithSys(testing.allocator, &ops, "/rec/c1", 1, .{}, &out));
    // A head that reads and holds no head is damage.
    sim.writeDurable("/rec/c1/head", "{\"v\":1,\"seq\":0}");
    try testing.expectEqual(Outcome.damaged, (try verifyWithSys(testing.allocator, &ops, "/rec/c1", 1)).outcome);
    try testing.expectError(error.Damaged, Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1));
    try sim.expectNoLeaks();
}

test "a start after a failed call makes what it finds durable before it commits more" {
    // The writer stopped on a failed call, and opens the scope again on the same machine with
    // its cache intact: what the failed run left there reads as if durable. Then the machine
    // stops, just after the scope opened, after one more commit, or after all of them.
    const total = (try cleanRun()).calls;
    const effects = [_]io.sim_sys.Effect{ .fail, .fail_partial, .fail_dropping };
    const crashes = std.enums.values(io.sim_sys.Crash);
    const stops = [_]?u64{ 0, 1, null };
    const per_k = effects.len * crashes.len * stops.len;
    const total_tasks: usize = @intCast(total * per_k);

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        local_runs: u64 = 0,
        fail_idx: usize = std.math.maxInt(usize),
        fail_k: u64 = 0,
        fail_effect: io.sim_sys.Effect = .fail,
        fail_how: io.sim_sys.Crash = .lose_all,
        fail_stop: ?u64 = null,
        fail_committed: u64 = 0,
        fail_kind: enum { none, start, check } = .none,
        err: ?anyerror = null,

        fn step(self: *@This(), alloc: std.mem.Allocator, _: *parallel_test.PoolAllocator, _: void, idx: usize) !void {
            const k: u64 = @intCast(idx / per_k + 1);
            var rem = idx % per_k;
            const stop = stops[rem % stops.len];
            rem /= stops.len;
            const how = crashes[rem % crashes.len];
            rem /= crashes.len;
            const effect = effects[rem];
            var sim: SimSys = .init(alloc, .{ .seed = k });
            defer sim.deinit();
            sim.mkdirDurable("/rec");
            sim.fault = .{ .at = k, .effect = effect };
            const ops = sim.ops();
            var w: Writer = .{};
            w.runWith(alloc, &ops) catch |err| switch (err) {
                error.WriteFailed, error.ReadFailed => {},
                else => return err,
            };
            try testing.expect(sim.struck and !sim.crashed);
            w.stop_after = stop;
            w.runWith(alloc, &ops) catch |err| {
                self.fail_k = k;
                self.fail_effect = effect;
                self.fail_kind = .start;
                return err;
            };
            sim.crashAs(how);
            sim.restart();
            w.stop_after = null;
            _ = w.checkWith(alloc, &ops) catch |err| {
                self.fail_k = k;
                self.fail_effect = effect;
                self.fail_how = how;
                self.fail_stop = stop;
                self.fail_committed = w.committed;
                self.fail_kind = .check;
                return err;
            };
            try w.runWith(alloc, &ops);
            try testing.expectEqual(@as(u64, Writer.lines_total), try w.checkWith(alloc, &ops));
            try sim.expectNoLeaks();
        }
    };
    const res = try runFaultWorkers(std.Thread, Worker, total_tasks, {});
    if (res.fail) |s| {
        switch (s.fail_kind) {
            .start => std.debug.print("call {d} {t}: the start after it failed with {t}\n", .{ s.fail_k, s.fail_effect, s.err.? }),
            .check => std.debug.print("call {d} {t}, then {t} after {?d} commits: committed {d}, the scope does not read: {t}\n", .{ s.fail_k, s.fail_effect, s.fail_how, s.fail_stop, s.fail_committed, s.err.? }),
            .none => {},
        }
        return s.err.?;
    }
    try testing.expectEqual(total * 3 * crashes.len * 3, res.runs);
}

test "a flush that fails stops the writer, and a crash after it loses no committed line" {
    // A failed flush may have dropped what it covered: the writer never takes it as done.
    const clean = try cleanRun();
    for ([_]io.sim_sys.Op{ .flush, .flush_dir }) |op| for (1..clean.op_calls.get(op) + 1) |k| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        sim.fault = .{ .at = k, .op = op, .effect = .fail_dropping };
        const ops = sim.ops();
        var w: Writer = .{};
        try testing.expectError(error.WriteFailed, w.run(&ops));
        try testing.expect(sim.struck);
        sim.crash();
        sim.restart();
        _ = try w.check(&ops);
        try w.run(&ops);
        try testing.expectEqual(@as(u64, Writer.lines_total), try w.check(&ops));
        try sim.expectNoLeaks();
    };
}

/// A machine that counts its flushes, not what is handed over, and says `far_fd` is of another device.
const Flushes = struct {
    var under: sys.Sys = undefined;
    var vtable: sys.Sys.VTable = undefined;
    var full: usize = 0;
    var far_fd: sys.Fd = -1;

    fn over(machine: sys.Sys) sys.Sys {
        under = machine;
        vtable = machine.vtable.*;
        vtable.flush = flush;
        vtable.flushDir = flushDir;
        vtable.fstat = fstat;
        return .{ .ctx = machine.ctx, .vtable = &vtable };
    }
    fn flush(_: *anyopaque, fd: sys.Fd) sys.WriteError!void {
        full += 1;
        return under.flush(fd);
    }
    fn flushDir(_: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        full += 1;
        return under.flushDir(path);
    }
    fn fstat(_: *anyopaque, fd: sys.Fd) sys.ReadError!sys.Info {
        var info = try under.fstat(fd);
        info.dev += @intFromBool(fd == far_fd);
        return info;
    }
};

test "scopes committed together share the flush of their lines and heads, but for one on another device" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = Flushes.over(sim.ops());
    var scopes: [together_max + 1]Scope = undefined;
    var all: [scopes.len]*Scope = undefined;
    for (&scopes, &all, 0..) |*s, *at, i| {
        var name: [16]u8 = undefined;
        s.* = try Scope.openWithSys(testing.allocator, &ops, try std.fmt.bufPrint(&name, "/rec/c{d}", .{i}), i);
        at.* = s;
    }
    defer for (&scopes) |*s| s.close();
    // Two groups, a folder for each scope, and then the lines of the first by themselves.
    for ([_]usize{ 2, 3 }) |flushes| {
        for (&scopes) |*s| try s.append(1, "note", .{ .outside_fact = .boundary }, Empty{});
        if (flushes == 3) Flushes.far_fd = scopes[0].fd;
        Flushes.full = 0;
        for (0..2) |_| try commitTogether(&all); // The second has no line to make durable.
        try testing.expectEqual(flushes + scopes.len, Flushes.full);
    }
    for (&scopes) |*s| try testing.expectEqual(@as(u64, 2), (try s.verify()).lines);
}

const Empty = struct {
    pub fn writeFields(_: Empty, _: *json.Stringify) json.Error!void {}
};

/// Two scopes that write lines and commit them together, each call of the machine struck in turn.
const Together = struct {
    const dirs = [_][:0]const u8{ "/rec/c1", "/rec/engine" };

    sim: SimSys,
    ops: sys.Sys = undefined,
    scopes: [2]Scope = undefined,
    /// The last line of each scope a commit that returned made durable.
    kept: [2]u64 = @splat(0),

    fn init(t: *Together, seed: u64) !void {
        t.* = .{ .sim = .init(testing.allocator, .{ .seed = seed }) };
        t.sim.mkdirDurable("/rec");
        t.ops = t.sim.ops();
        for (&t.scopes, dirs, 0..) |*s, dir, i| s.* = try Scope.openWithSys(testing.allocator, &t.ops, dir, i);
    }

    fn run(t: *Together) !void {
        // Lines of both, of one, of both again, and of none but those a failure left.
        for ([_][2]usize{ .{ 2, 1 }, .{ 0, 2 }, .{ 1, 1 }, .{ 0, 0 }, .{ 1, 0 } }) |lines| {
            for (&t.scopes, lines) |*s, n| for (0..n) |_| {
                s.append(1, "note", .{ .outside_fact = .boundary }, Empty{}) catch |err| try testing.expectEqual(error.WriteFailed, err);
            };
            if (commitTogether(&.{ &t.scopes[0], &t.scopes[1] })) {
                for (&t.scopes, &t.kept) |*s, *k| k.* = s.next_seq - 1;
            } else |err| try testing.expectEqual(error.WriteFailed, err);
            // A line taken as durable stays, whatever failed since.
            for (&t.scopes, t.kept) |*s, k| try testing.expect(s.mark.next_seq > k);
        }
    }

    /// The machine stops: each head on the disk names at least the last line a commit that returned
    /// kept, and each scope opens on a whole record that holds it.
    fn check(t: *Together, how: io.sim_sys.Crash) !void {
        defer t.sim.deinit();
        for (&t.scopes) |*s| s.close();
        try t.sim.expectNoLeaks();
        if (!t.sim.crashed) t.sim.crashAs(how);
        t.sim.restart();
        t.sim.fault = null;
        for (dirs, t.kept, 0..) |dir, k, i| {
            const h = try readHeadFileWithSys(testing.allocator, &t.ops, dir);
            try testing.expect((if (h) |x| x.seq else 0) >= k);
            var s = try Scope.openWithSys(testing.allocator, &t.ops, dir, i);
            defer s.close();
            try testing.expect(s.next_seq > k);
            if (s.next_seq > 1) try testing.expectEqual(Outcome.intact, (try s.verify()).outcome);
        }
    }
};

test "of scopes committed together none loses a line a commit kept, whichever call fails and however the machine stops" {
    var clean: Together = undefined;
    try clean.init(0);
    const from = clean.sim.calls;
    try clean.run();
    const calls = clean.sim.calls;
    try testing.expectEqual([2]u64{ 4, 4 }, clean.kept);
    try clean.check(.lose_all);
    var struck: usize = 0;
    for (from + 1..calls + 1) |at| for (std.enums.values(io.sim_sys.Effect), 0..) |effect, e| {
        var t: Together = undefined;
        try t.init(at);
        t.sim.fault = .{ .at = at, .effect = effect };
        try t.run();
        struck += @intFromBool(t.sim.struck);
        const how: io.sim_sys.Crash = @fromBackingInt(@as(u2, @truncate(at + e)));
        t.check(how) catch |err| {
            std.debug.print("call {d} {t}, then {t}\n", .{ at, effect, how });
            return err;
        };
    };
    try testing.expect(struck > 500);
}

/// A machine with a part of one file its disk does not give: each read that reaches it fails, by
/// whatever name the file has then. Every other call is the simulated machine's.
const BadSector = struct {
    const size = 64;

    sim: *SimSys,
    under: sys.Sys = undefined,
    vtable: sys.Sys.VTable = undefined,
    ino: ?u64 = null,
    from: u64 = 0,
    /// Where the next `readFull` of each file reads.
    places: [16]struct { fd: sys.Fd = -1, at: u64 = 0 } = @splat(.{}),

    fn init(b: *BadSector, sim: *SimSys) void {
        b.* = .{ .sim = sim };
        b.under = sim.ops();
        b.vtable = b.under.vtable.*;
        // The other calls are given the simulated machine they were made for.
        b.vtable.open = open;
        b.vtable.close = close;
        b.vtable.readFull = readFull;
        b.vtable.preadFull = preadFull;
    }

    fn ops(b: *BadSector) sys.Sys {
        current = b;
        return .{ .ctx = b.under.ctx, .vtable = &b.vtable };
    }

    /// The sector of the file at `path` that begins at `from` is not given from now on.
    fn strike(b: *BadSector, path: [:0]const u8, from: u64) !void {
        b.ino = (try b.under.stat(path)).ino;
        b.from = from;
    }

    fn hits(b: *const BadSector, fd: sys.Fd, at: u64, len: usize) bool {
        const ino = b.ino orelse return false;
        if (at >= b.from + size or at + len <= b.from) return false;
        // Which file it is is no call of the program's.
        const calls = b.sim.calls;
        const op_calls = b.sim.op_calls;
        const fault = b.sim.fault;
        b.sim.fault = null;
        defer {
            b.sim.calls = calls;
            b.sim.op_calls = op_calls;
            b.sim.fault = fault;
        }
        const info = b.under.fstat(fd) catch return false;
        return info.ino == ino;
    }

    threadlocal var current: *BadSector = undefined;

    fn open(ctx: *anyopaque, path: [:0]const u8, mode: sys.OpenMode) sys.OpenError!sys.Fd {
        const fd = try current.under.vtable.open(ctx, path, mode);
        for (&current.places) |*p| {
            if (p.fd != -1) continue;
            p.* = .{ .fd = fd };
            return fd;
        }
        @panic("more files open than the bad sector follows");
    }

    fn close(ctx: *anyopaque, fd: sys.Fd) void {
        for (&current.places) |*p| if (p.fd == fd) {
            p.fd = -1;
        };
        current.under.vtable.close(ctx, fd);
    }

    fn readFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8) sys.ReadError!usize {
        const got = try current.under.vtable.readFull(ctx, fd, buf);
        const place = for (&current.places) |*p| {
            if (p.fd == fd) break p;
        } else unreachable;
        defer place.at += got;
        return if (current.hits(fd, place.at, got)) error.ReadFailed else got;
    }

    fn preadFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8, offset: u64) sys.ReadError!usize {
        const got = try current.under.vtable.preadFull(ctx, fd, buf, offset);
        return if (current.hits(fd, offset, got)) error.ReadFailed else got;
    }
};

/// The lines the head names lost from the disk in one place, and what the start then finds.
const Hole = struct {
    /// The first line lost, and how.
    line: u64,
    how: How,

    const How = enum { zeros, cut_before, cut_inside, half_written, changed, header_zeros, taken, unread, header_unread };

    fn cause(h: Hole) []const u8 {
        return switch (h.how) {
            .zeros, .cut_before, .cut_inside, .half_written, .header_zeros => "not_on_disk",
            .changed, .taken => "changed",
            .unread, .header_unread => "unreadable",
        };
    }

    /// Where what is lost begins: the bytes from there on, and the segments after, are set aside.
    const At = struct { segment: u32, offset: usize };

    /// Makes the hole in the record `Writer` wrote on `sim`: null when the line cannot be lost so.
    /// What the disk does not give goes in `bad`.
    fn make(h: Hole, alloc: std.mem.Allocator, sim: *SimSys, scope: *const Scope, bad: *BadSector) !?At {
        var pbuf: sys.PathBuf = undefined;
        const block = &scope.blocks.items[scope.blockOf(h.line)];
        const path = try sys.pathZ(&pbuf, "/rec/c1/{d:0>6}.ravinerec", .{block.segment});
        const bytes = try alloc.dupe(u8, sim.contents(path).?);
        defer alloc.free(bytes);
        var at: usize = segment.header_size;
        var end: usize = at;
        var frames: segment.Frames = .{ .bytes = bytes };
        for (block.seq..h.line + 1) |_| {
            const l = frames.next().line;
            at = l.offset;
            end = l.offset + segment.frame_header_size + l.bytes.len;
        }
        // A block begins where its segment does: the lines are few.
        const first = h.line == block.seq;
        const hole_at: At = .{ .segment = block.segment, .offset = at };
        switch (h.how) {
            .zeros => @memset(bytes[at..end], 0),
            .cut_before => {
                sim.writeDurable(path, bytes[0..at]);
                return hole_at;
            },
            .cut_inside => {
                sim.writeDurable(path, bytes[0 .. at + 20]);
                return hole_at;
            },
            .half_written => @memset(bytes[at + 60 .. end], 0),
            .changed => bytes[end - 3] ^= 1,
            // The segment that begins with the line has no header, or is not there.
            .header_zeros => {
                if (!first) return null;
                const zeros: [segment.header_size]u8 = @splat(0);
                sim.writeDurable(path, &zeros);
                return .{ .segment = block.segment, .offset = 0 };
            },
            .taken => {
                if (!first) return null;
                sim.removeDurable(path);
                return hole_at;
            },
            // The file is kept whole, by its other name. The part not given has none of another line.
            .unread => {
                const from = std.mem.alignForward(usize, at, BadSector.size);
                try testing.expect(from + BadSector.size <= end);
                try bad.strike(path, from);
                return .{ .segment = block.segment, .offset = 0 };
            },
            .header_unread => {
                if (!first) return null;
                try bad.strike(path, 0);
                return .{ .segment = block.segment, .offset = 0 };
            },
        }
        sim.writeDurable(path, bytes);
        return hole_at;
    }
};

/// Checks the record of `Writer` mended after `hole`: the lines before it as they were, one line
/// that says how many are missing, and `more` after it. The bytes that were there, `held` of each
/// segment, are all in the files kept aside.
fn expectMended(alloc: std.mem.Allocator, ops: *const sys.Sys, sim: *const SimSys, hole: Hole, held: []const []const u8, more: u64) !void {
    const report = try verifyWithSys(alloc, ops, "/rec/c1", 1);
    try testing.expectEqual(Outcome.intact, report.outcome);
    try testing.expectEqual(hole.line + more, report.lines);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    _ = try queryWithSys(alloc, ops, "/rec/c1", 1, .{}, &out);
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.items, "\n"), '\n');
    var buf: [256]u8 = undefined;
    for (1..hole.line) |n| try testing.expect(std.mem.endsWith(u8, it.next().?, try std.fmt.bufPrint(&buf, ",\"n\":{d}}}", .{n})));
    const said = it.next().?;
    const want = try std.fmt.bufPrint(&buf, "\"source\":{{\"outside\":\"recorder\"}},\"is\":\"fact\",\"kind\":\"gap\",\"missing\":{d},\"first_line\":{d},\"cause\":\"{s}\",\"named\":{{\"seq\":{d},", .{ Writer.lines_total + 1 - hole.line, hole.line, hole.cause(), Writer.lines_total });
    try testing.expect(std.mem.indexOf(u8, said, want) != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "\"missing\""));

    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names = try ops.listDir(arena, "/rec/c1");
    std.mem.sort([]u8, names, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    if (std.mem.eql(u8, hole.cause(), "unreadable")) {
        // A stop before the file was swapped leaves another beside it, which the line does not name.
        for (held, 0..) |bytes, i| for (names) |name| {
            if (std.mem.indexOf(u8, name, ".lost-") == null) continue;
            if (!std.mem.eql(u8, bytes, sim.contents(try std.fmt.bufPrint(&buf, "/rec/c1/{s}", .{name})).?)) continue;
            if (i == 0) try testing.expect(std.mem.indexOf(u8, said, try std.fmt.bufPrint(&buf, "\"kept\":\"{s}\"", .{name})) != null);
            break;
        } else return error.TestUnexpectedResult;
        return;
    }
    var kept: std.ArrayList(u8) = .empty;
    for (names) |name| {
        if (std.mem.indexOf(u8, name, ".lost-") == null) continue;
        if (kept.items.len == 0) try testing.expect(std.mem.indexOf(u8, said, try std.fmt.bufPrint(&buf, "\"kept\":\"{s}\"", .{name})) != null);
        try kept.appendSlice(arena, sim.contents(try std.fmt.bufPrint(&buf, "/rec/c1/{s}", .{name})).?);
    }
    if (kept.items.len == 0) try testing.expect(std.mem.endsWith(u8, said, "\"kept\":null}"));
    try testing.expectEqualSlices(u8, try std.mem.concat(arena, u8, held), kept.items);
}

test "a record whose head names lines that are not there is mended once, whatever call of the mending fails or stops" {
    const effects = std.enums.values(io.sim_sys.Effect);
    const hows = std.enums.values(Hole.How);
    // More calls than a mending makes: a call past its last strikes nothing.
    const calls_max = 100;
    const per_hole = calls_max * effects.len + 1;
    var clean: SimSys = .init(testing.allocator, .{});
    defer clean.deinit();
    clean.mkdirDurable("/rec");
    const clean_ops = clean.ops();
    // The first line, the first of the second segment and the one after it, and the last.
    var lines: [4]u64 = undefined;
    {
        var w: Writer = .{};
        try w.run(&clean_ops);
        var scope = try Scope.openWithSys(testing.allocator, &clean_ops, "/rec/c1", 1);
        defer scope.close();
        const second = for (scope.blocks.items) |b| {
            if (b.segment == 2) break b.seq;
        } else unreachable;
        lines = .{ 1, second, second + 1, Writer.lines_total };
    }
    const Ctx = struct { clean: *const SimSys, lines: *const [4]u64 };

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        local_runs: u64 = 0,
        fail_idx: usize = std.math.maxInt(usize),
        err: ?anyerror = null,
        struck: u64 = 0,

        fn holeOf(ctx: Ctx, idx: usize) Hole {
            const h = idx / per_hole;
            return .{ .line = ctx.lines[h / hows.len], .how = hows[h % hows.len] };
        }

        fn step(self: *@This(), alloc: std.mem.Allocator, _: *parallel_test.PoolAllocator, ctx: Ctx, idx: usize) !void {
            const hole = holeOf(ctx, idx);
            var sim = try ctx.clean.clone(alloc);
            defer sim.deinit();
            sim.prng = .init(idx);
            var bad: BadSector = undefined;
            bad.init(&sim);
            const ops = bad.ops();
            const at = blk: {
                var scope = try Scope.openWithSysOptions(alloc, &ops, "/rec/c1", 1, .{ .sector_size = BadSector.size });
                defer scope.close();
                break :blk try hole.make(alloc, &sim, &scope, &bad) orelse return;
            };
            var held_arena: std.heap.ArenaAllocator = .init(alloc);
            defer held_arena.deinit();
            var held: std.ArrayList([]const u8) = .empty;
            for (try listSegments(held_arena.allocator(), &ops, "/rec/c1")) |n| {
                var pbuf: sys.PathBuf = undefined;
                const bytes = sim.contents(try sys.pathZ(&pbuf, "/rec/c1/{d:0>6}.ravinerec", .{n})).?;
                if (n >= at.segment) try held.append(held_arena.allocator(), try held_arena.allocator().dupe(u8, if (n == at.segment) bytes[at.offset..] else bytes));
            }

            const fault = idx % per_hole;
            if (fault == 0) {
                // A check says what it could not read, and not that the record was changed.
                if (bad.ino != null) try testing.expectError(error.ReadFailed, verifyWithSys(alloc, &ops, "/rec/c1", 1)) else try testing.expect((try verifyWithSys(alloc, &ops, "/rec/c1", 1)).outcome != .intact);
                // The other answer for a line that changed: the start stops, and touches nothing.
                if (!std.mem.eql(u8, hole.cause(), "not_on_disk")) {
                    try testing.expectError(error.Damaged, Scope.openWithSysOptions(alloc, &ops, "/rec/c1", 1, .{ .mends_changed = false, .sector_size = BadSector.size }));
                    try testing.expectEqual(@as(usize, 0), sim.pendingCount());
                }
            } else {
                const effect = effects[(fault - 1) % effects.len];
                sim.fault = .{ .at = sim.calls + 1 + (fault - 1) / effects.len, .effect = effect };
                if (Scope.openWithSysOptions(alloc, &ops, "/rec/c1", 1, .{ .sector_size = BadSector.size })) |s| {
                    var opened = s;
                    opened.close();
                } else |err| try testing.expect(sim.struck and (err == error.WriteFailed or err == error.ReadFailed));
                if (!sim.struck) return;
                self.struck += 1;
                // The machine stops after a call that failed, too.
                if (!sim.crashed and idx % 2 == 0) sim.crashOutOfOrder(sim.prng.random());
                sim.restart();
            }
            {
                var scope = try Scope.openWithSysOptions(alloc, &ops, "/rec/c1", 1, .{ .sector_size = BadSector.size });
                defer scope.close();
                try expectMended(alloc, &ops, &sim, hole, held.items, 0);
                try testing.expect(scope.mended_last);
                try scope.append(t0 + 100, "gap", .{ .outside_fact = .recorder }, Numbered{ .n = 1 });
                try testing.expect(scope.mended_last);
                try scope.append(t0 + 101, "computer_state", .{ .engine_event = .{ .seq = 1, .history = 1 } }, Numbered{ .n = 2 });
                try testing.expect(!scope.mended_last);
                try scope.commit();
            }
            // What was mended stays so, and is not mended again.
            sim.crash();
            sim.restart();
            {
                var scope = try Scope.openWithSysOptions(alloc, &ops, "/rec/c1", 1, .{ .sector_size = BadSector.size });
                defer scope.close();
                try testing.expect(!scope.mended_last);
                try expectMended(alloc, &ops, &sim, hole, held.items, 2);
            }
            try sim.expectNoLeaks();
        }
    };
    const res = try runFaultWorkers(std.Thread, Worker, lines.len * hows.len * per_hole, Ctx{ .clean = &clean, .lines = &lines });
    if (res.fail) |s| {
        const hole = Worker.holeOf(.{ .clean = &clean, .lines = &lines }, s.fail_idx);
        std.debug.print("line {d} lost by {t}, fault {d}: {t}\n", .{ hole.line, hole.how, s.fail_idx % per_hole, s.err.? });
        return s.err.?;
    }
}

test "the segments a mending set aside are there after its directory flush failed, a start, a new segment and a power cut" {
    const gpa = testing.allocator;
    var clean: SimSys = .init(gpa, .{});
    defer clean.deinit();
    clean.mkdirDurable("/rec");
    const clean_ops = clean.ops();
    var w: Writer = .{};
    try w.run(&clean_ops);
    const second = try gpa.dupe(u8, clean.contents("/rec/c1/000002.ravinerec").?);
    defer gpa.free(second);
    // The first segment is gone: the head names line 9, in the third.
    clean.removeDurable("/rec/c1/000001.ravinerec");
    for (1..30) |k| {
        var sim = try clean.clone(gpa);
        defer sim.deinit();
        const ops = sim.ops();
        sim.struck = false;
        sim.fault = .{ .at = sim.op_calls.get(.flush_dir) + k, .op = .flush_dir, .effect = .fail_dropping };
        if (Scope.openWithSys(gpa, &ops, "/rec/c1", 1)) |s| {
            var opened = s;
            opened.close();
        } else |err| try testing.expectEqual(error.WriteFailed, err);
        if (!sim.struck) break;
        sim.fault = null;
        {
            // Started again, the engine writes on until it has begun a second segment.
            var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
            defer scope.close();
            scope.segment_size_max = Writer.segment_size;
            while (scope.segment < 2) {
                const n = scope.next_seq;
                try scope.append(t0 + 1000 + @as(i64, @intCast(n)), "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n });
                try scope.commit();
            }
        }
        sim.crash();
        sim.restart();
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        const files = try sim.files(gpa);
        defer {
            for (files) |f| gpa.free(f.path);
            gpa.free(files);
        }
        var kept = false;
        for (files) |f| {
            if (std.mem.indexOf(u8, f.path, kept_infix) != null and std.mem.eql(u8, f.bytes, second)) kept = true;
        }
        try testing.expect(kept);
    }
}

/// A record that loses lines it acknowledged, once or twice, and is started and written to through
/// failed calls and stops of the machine: what its files must hold then.
const MendedThrough = struct {
    alloc: std.mem.Allocator,
    sim: *SimSys,
    bad: *BadSector,
    r: std.Random,
    opts: OpenOptions,
    /// The lines a commit made durable, or a start, in order.
    lines: std.ArrayList(Said),
    /// The number the next line is given. No two have the same, so a line taken back is not taken
    /// for the one written in its place.
    next_n: u64,
    /// No start since the last lines were lost has passed.
    unmended: bool = false,
    /// What stood in each segment from the first line lost on.
    held: std.ArrayList([]u8) = .empty,
    faults: usize = 0,
    mended: u64 = 0,

    /// A line by its own number, or how many lines it says are missing, itself the first.
    const Said = union(enum) { n: u64, missing: u64 };

    /// Loses lines of the record of `clean`, all of it durable, once or twice, and lives on after
    /// each: the choices are the seed's.
    fn run(alloc: std.mem.Allocator, clean: *const SimSys, seed: u64, opts: OpenOptions) !void {
        var sim = try clean.clone(alloc);
        defer sim.deinit();
        sim.prng = .init(seed);
        var bad: BadSector = undefined;
        bad.init(&sim);
        const ops = bad.ops();
        var prng: std.Random.DefaultPrng = .init(seed);
        var m: MendedThrough = .{
            .alloc = alloc,
            .sim = &sim,
            .bad = &bad,
            .r = prng.random(),
            .opts = opts,
            .lines = .empty,
            .next_n = Writer.lines_total + 1,
        };
        defer m.deinit();
        for (1..Writer.lines_total + 1) |n| try m.lines.append(alloc, .{ .n = n });
        const losses: u64 = if (m.r.uintLessThan(usize, 3) == 0) 2 else 1;
        for (0..losses) |_| {
            try m.lose(&ops);
            for (0..m.r.intRangeAtMost(usize, 1, 3)) |_| try m.live(&ops);
        }
        try m.checkWhole(&ops);
        sim.crash();
        sim.restart();
        try m.checkWhole(&ops);
        try testing.expectEqual(losses, m.mended);
        try sim.expectNoLeaks();
    }

    fn deinit(m: *MendedThrough) void {
        m.lines.deinit(m.alloc);
        for (m.held.items) |bytes| m.alloc.free(bytes);
        m.held.deinit(m.alloc);
    }

    /// Takes lines away from the disk of a machine that is off, the record whole on it.
    fn lose(m: *MendedThrough, ops: *const sys.Sys) !void {
        m.sim.fault = null;
        try m.checkWhole(ops);
        m.sim.crash();
        m.sim.restart();
        var scope = try Scope.openWithSysOptions(m.alloc, ops, "/rec/c1", 1, m.opts);
        defer scope.close();
        var hole: Hole = .{ .line = m.r.intRangeAtMost(u64, 1, m.lines.items.len), .how = m.r.enumValue(Hole.How) };
        const at = try hole.make(m.alloc, m.sim, &scope, m.bad) orelse blk: {
            hole.how = .zeros;
            break :blk (try hole.make(m.alloc, m.sim, &scope, m.bad)).?;
        };
        const segs = try listSegments(m.alloc, ops, "/rec/c1");
        defer m.alloc.free(segs);
        for (segs) |n| {
            if (n < at.segment) continue;
            var pbuf: sys.PathBuf = undefined;
            const bytes = m.sim.contents(try sys.pathZ(&pbuf, "/rec/c1/{d:0>6}.ravinerec", .{n})).?;
            const lost = if (n == at.segment) bytes[at.offset..] else bytes;
            if (lost.len == 0) continue;
            try m.held.ensureUnusedCapacity(m.alloc, 1);
            m.held.appendAssumeCapacity(try m.alloc.dupe(u8, lost));
        }
        const missing = m.lines.items.len + 1 - hole.line;
        m.lines.shrinkRetainingCapacity(@intCast(hole.line - 1));
        try m.lines.append(m.alloc, .{ .missing = missing });
        m.unmended = true;
    }

    /// Picks the next call to strike, while any is left: half of them one of those a mending or a
    /// new segment rests on.
    fn plan(m: *MendedThrough) void {
        if (m.sim.fault != null and !m.sim.struck) return;
        m.sim.fault = null;
        m.sim.struck = false;
        if (m.faults == 0) return;
        m.faults -= 1;
        if (m.r.boolean()) {
            const ops = [_]io.sim_sys.Op{ .flush_dir, .flush_dir, .flush, .rename };
            const effects = [_]io.sim_sys.Effect{ .fail, .fail_dropping, .fail_dropping };
            const op = ops[m.r.uintLessThan(usize, ops.len)];
            const effect = effects[m.r.uintLessThan(usize, effects.len)];
            m.sim.fault = .{ .at = m.sim.op_calls.get(op) + 1 + m.r.uintLessThan(u64, 4), .op = op, .effect = effect };
        } else {
            m.sim.fault = .{ .at = m.sim.calls + 1 + m.r.uintLessThan(u64, 60), .effect = m.r.enumValue(io.sim_sys.Effect) };
        }
    }

    /// Starts on the record, again after a start that failed; null once the machine stops.
    fn start(m: *MendedThrough, ops: *const sys.Sys) !?Scope {
        for (0..20) |_| {
            m.plan();
            const scope = Scope.openWithSysOptions(m.alloc, ops, "/rec/c1", 1, m.opts) catch |err| switch (err) {
                error.WriteFailed, error.ReadFailed => {
                    try testing.expect(m.sim.struck);
                    if (m.sim.crashed) return null;
                    continue;
                },
                else => return err,
            };
            errdefer {
                var opened = scope;
                opened.close();
            }
            try m.follow(ops, m.unmended);
            m.mended += @intFromBool(m.unmended);
            m.unmended = false;
            return scope;
        }
        return error.TestUnexpectedResult;
    }

    /// Checks that the record holds every line of `lines`, and takes in those after them: they were
    /// written, and a stop kept them. There are none when `exactly`.
    fn follow(m: *MendedThrough, ops: *const sys.Sys, exactly: bool) !void {
        const fault = m.sim.fault;
        m.sim.fault = null;
        defer m.sim.fault = fault;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(m.alloc);
        _ = try queryWithSys(m.alloc, ops, "/rec/c1", 1, .{}, &out);
        var it = std.mem.tokenizeScalar(u8, out.items, '\n');
        var buf: [96]u8 = undefined;
        for (m.lines.items, 1..) |said, seq| {
            const want = switch (said) {
                .n => |n| try std.fmt.bufPrint(&buf, "\"kind\":\"gap\",\"n\":{d}}}", .{n}),
                .missing => |n| try std.fmt.bufPrint(&buf, "\"missing\":{d},\"first_line\":{d},", .{ n, seq }),
            };
            const line = it.next() orelse return error.TestUnexpectedResult;
            try testing.expect(std.mem.indexOf(u8, line, want) != null);
        }
        while (it.next()) |line| {
            try testing.expect(!exactly);
            const at = std.mem.lastIndexOf(u8, line, "\"kind\":\"gap\",\"n\":") orelse return error.TestUnexpectedResult;
            const n = try std.fmt.parseInt(u64, line[at + "\"kind\":\"gap\",\"n\":".len .. line.len - 1], 10);
            try testing.expect(n < m.next_n);
            try m.lines.append(m.alloc, .{ .n = n });
        }
    }

    /// A start, some lines, and an end: of the machine, or of the engine alone.
    fn live(m: *MendedThrough, ops: *const sys.Sys) !void {
        m.faults = m.r.uintLessThan(usize, 5);
        if (try m.start(ops)) |s| {
            var scope = s;
            defer scope.close();
            scope.segment_size_max = Writer.segment_size;
            for (0..m.r.uintLessThan(usize, 12)) |_| {
                if (m.sim.crashed) break;
                m.plan();
                const n = m.next_n;
                m.next_n += 1;
                scope.append(t0 + 1000 + @as(i64, @intCast(n)), "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n }) catch |err| switch (err) {
                    error.WriteFailed => continue,
                    else => return err,
                };
                if (m.r.boolean()) continue;
                scope.commit() catch |err| switch (err) {
                    error.WriteFailed => continue,
                    else => return err,
                };
                try m.follow(ops, false);
                try testing.expectEqual(scope.next_seq - 1, m.lines.items.len);
            }
        }
        if (!m.sim.crashed and m.r.uintLessThan(usize, 4) > 0) m.sim.crashAs(m.r.enumValue(io.sim_sys.Crash));
        m.sim.restart();
    }

    /// Starts with no fault, and checks that the record holds each line it must, and the files set
    /// aside every byte that stood from a lost line on.
    fn checkWhole(m: *MendedThrough, ops: *const sys.Sys) !void {
        m.sim.fault = null;
        m.faults = 0;
        {
            var scope = (try m.start(ops)).?;
            defer scope.close();
            try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
        }
        const files = try m.sim.files(m.alloc);
        defer {
            for (files) |f| m.alloc.free(f.path);
            m.alloc.free(files);
        }
        for (m.held.items) |bytes| {
            const kept = for (files) |f| {
                if (std.mem.indexOf(u8, f.path, kept_infix) != null and std.mem.eql(u8, f.bytes, bytes)) break true;
            } else false;
            try testing.expect(kept);
        }
    }
};

test "a record mended through failures and stops says each time how many lines are missing, and keeps every byte that stood after them" {
    const seeds = 1000;
    var clean: SimSys = .init(testing.allocator, .{});
    defer clean.deinit();
    clean.mkdirDurable("/rec");
    const clean_ops = clean.ops();
    var w: Writer = .{};
    try w.run(&clean_ops);
    const Ctx = struct { clean: *const SimSys, leaves_renamed: bool };
    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        local_runs: u64 = 0,
        fail_idx: usize = std.math.maxInt(usize),
        err: ?anyerror = null,

        fn step(_: *@This(), alloc: std.mem.Allocator, _: *parallel_test.PoolAllocator, ctx: Ctx, idx: usize) !void {
            try MendedThrough.run(alloc, ctx.clean, idx, .{ .leaves_renamed = ctx.leaves_renamed, .sector_size = BadSector.size });
        }
    };
    const res = try runFaultWorkers(std.Thread, Worker, seeds, Ctx{ .clean = &clean, .leaves_renamed = false });
    if (res.fail) |f| {
        std.debug.print("seed {d}: {t}\n", .{ f.fail_idx, f.err.? });
        return f.err.?;
    }
    try testing.expectEqual(@as(u64, seeds), res.runs);
    const planted = try runFaultWorkers(std.Thread, Worker, seeds, Ctx{ .clean = &clean, .leaves_renamed = true });
    try testing.expect(planted.fail != null);
}

test "a line lost before a segment that was not begun is kept, and called what it is" {
    const gpa = testing.allocator;
    // Whether the segment that is back holds a part of a line, too.
    for ([_][]const u8{ "", "part" }) |part| for ([_]Loss{ .changed, .not_written }) |loss| {
        var sim: SimSys = .init(gpa, .{});
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        const ops = sim.ops();
        const seg = "/rec/c1/000001.ravinerec";
        // A second segment could not be begun after line 3, and a stop brought its file back once
        // line 4 was acknowledged in the first.
        var header: [segment.header_size]u8 = undefined;
        {
            var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
            defer scope.close();
            for (1..4) |n| try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = n });
            segment.encodeHeader(.{ .computer = 1, .segment = 2, .first_seq = scope.next_seq, .prev = scope.prev }, &header);
            try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = 4 });
            try scope.commit();
        }
        const back = try std.mem.concat(gpa, u8, &.{ &header, part });
        defer gpa.free(back);
        sim.writeDurable("/rec/c1/000002.ravinerec", back);
        const hurt = try gpa.dupe(u8, sim.contents(seg).?);
        defer gpa.free(hurt);
        var ends: [4]usize = undefined;
        frameEnds(hurt, &ends);
        switch (loss) {
            .changed => hurt[ends[3] - 3] ^= 1,
            .not_written => @memset(hurt[ends[3] - 20 ..], 0),
            .unreadable => unreachable,
        }
        sim.writeDurable(seg, hurt);

        if (loss == .changed) {
            try testing.expectError(error.Damaged, Scope.openWithSysOptions(gpa, &ops, "/rec/c1", 1, .{ .mends_changed = false }));
            try testing.expectEqual(@as(usize, 0), sim.pendingCount());
        }
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
        try testing.expectEqual(@as(u64, 4), scope.head().?.seq);
        const said = try scope.readLine(gpa, .{ .seq = 4, .segment = scope.segment, .offset = ends[2], .len = @intCast(scope.size - ends[2] - segment.frame_header_size), .hash = scope.prev });
        defer gpa.free(said);
        var buf: [96]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, said, try std.fmt.bufPrint(&buf, "\"missing\":1,\"first_line\":4,\"cause\":\"{s}\"", .{loss.cause()})) != null);
        try testing.expect(std.mem.endsWith(u8, said, "\"kept\":\"000001.lost-4\"}"));
        try testing.expectEqualSlices(u8, hurt[ends[2]..], sim.contents("/rec/c1/000001.lost-4").?);
        try testing.expectEqualSlices(u8, back, sim.contents("/rec/c1/000002.lost-4").?);
        try testing.expect(!sim.exists("/rec/c1/000002.ravinerec"));
        // The record goes on, in a second segment of its own.
        scope.segment_size_max = scope.size;
        try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = 5 });
        try scope.commit();
        try testing.expectEqual(@as(u32, 2), scope.segment);
        try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
    };
}

test "segments that go on from a line never acknowledged are set aside with the bytes before them, none of them lost" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    // A byte of the second line changed, and the head gone: nothing says what was acknowledged.
    const first = try gpa.dupe(u8, sim.contents("/rec/c1/000001.ravinerec").?);
    defer gpa.free(first);
    var ends: [2]usize = undefined;
    frameEnds(first, &ends);
    first[ends[1] - 3] ^= 1;
    sim.writeDurable("/rec/c1/000001.ravinerec", first);
    sim.removeDurable("/rec/c1/head");
    const second = try gpa.dupe(u8, sim.contents("/rec/c1/000002.ravinerec").?);
    defer gpa.free(second);
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try testing.expectEqual(@as(u64, 1), scope.head().?.seq);
    try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
    try testing.expectEqualSlices(u8, first[ends[0]..], sim.contents("/rec/c1/000001.lost-2").?);
    try testing.expectEqualSlices(u8, second, sim.contents("/rec/c1/000002.lost-2").?);
}

/// The files set aside in the record's directory, in order of name: `name (bytes)` for each.
fn listKept(gpa: std.mem.Allocator, ops: *const sys.Sys) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const names = try ops.listDir(arena.allocator(), "/rec/c1");
    std.mem.sort([]u8, names, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (names) |name| {
        if (std.mem.indexOf(u8, name, kept_infix) == null) continue;
        var pbuf: sys.PathBuf = undefined;
        const info = try ops.stat(try sys.pathZ(&pbuf, "/rec/c1/{s}", .{name}));
        try out.print(gpa, "{s} ({d})\n", .{ name, info.size });
    }
    return out.toOwnedSlice(gpa);
}

test "a segment that does not follow is set aside under the line it stood after, not the one an earlier mending said was missing" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        var none: BadSector = undefined;
        none.init(&sim);
        _ = (try (Hole{ .line = 2, .how = .cut_before }).make(gpa, &sim, &scope, &none)).?;
    }
    var stray: [segment.header_size + 40]u8 = @splat('x');
    var path_buf: sys.PathBuf = undefined;
    const last = blk: {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        try testing.expectEqual(@as(u64, 2), scope.head().?.seq);
        scope.segment_size_max = Writer.segment_size;
        for (0..10) |n| try scope.append(t0 + 100, "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n });
        try scope.commit();
        segment.encodeHeader(.{ .computer = 1, .segment = scope.segment + 1, .first_seq = 5, .prev = @splat(7) }, stray[0..segment.header_size]);
        break :blk scope.segment + 1;
    };
    const before = try listKept(gpa, &ops);
    defer gpa.free(before);
    sim.writeDurable(try sys.pathZ(&path_buf, "/rec/c1/{d:0>6}.ravinerec", .{last}), &stray);
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try testing.expectEqual(@as(u64, 12), scope.head().?.seq);
    const after = try listKept(gpa, &ops);
    defer gpa.free(after);
    const added = try std.fmt.allocPrint(gpa, "{d:0>6}.lost-13 ({d})\n", .{ last, stray.len });
    defer gpa.free(added);
    const at = std.mem.indexOf(u8, after, added) orelse return error.TestUnexpectedResult;
    const others = try std.mem.concat(gpa, u8, &.{ after[0..at], after[at + added.len ..] });
    defer gpa.free(others);
    try testing.expectEqualStrings(before, others);
}

test "a first segment whose header does not read is set aside once" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    const first = try gpa.dupe(u8, sim.contents("/rec/c1/000001.ravinerec").?);
    defer gpa.free(first);
    first[0] ^= 1;
    sim.writeDurable("/rec/c1/000001.ravinerec", first);
    sim.removeDurable("/rec/c1/000002.ravinerec");
    sim.removeDurable("/rec/c1/000003.ravinerec");
    sim.removeDurable("/rec/c1/head");
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try testing.expectEqual(@as(?Head, null), scope.head());
    const kept = try listKept(gpa, &ops);
    defer gpa.free(kept);
    const want = try std.fmt.allocPrint(gpa, "000001.lost-1 ({d})\n", .{first.len});
    defer gpa.free(want);
    try testing.expectEqualStrings(want, kept);
    try testing.expectEqualSlices(u8, first, sim.contents("/rec/c1/000001.lost-1").?);
    try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = 1 });
    try scope.commit();
    try expectLines(&ops, "/rec/c1", 1);
}

/// A record left by an engine that took a failed flush of its lines as done, and stopped: the flush
/// `k` dropped its lines, which reads still show; none did for 0.
fn leftByOlder(alloc: std.mem.Allocator, sim: *SimSys, k: u64) !void {
    const ops = sim.ops();
    var scope = try Scope.openWithSys(alloc, &ops, "/rec/c1", 1);
    defer scope.close();
    scope.segment_size_max = Writer.segment_size;
    scope.forgets_failed_flush = true;
    if (k > 0) sim.fault = .{ .at = sim.op_calls.get(.flush) + k, .op = .flush, .effect = .fail_dropping };
    while (scope.next_seq <= Writer.lines_total) {
        const n = scope.next_seq;
        scope.append(t0 + @as(i64, @intCast(n)), "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n }) catch |err| switch (err) {
            error.WriteFailed => continue,
            else => return err,
        };
        if (n % 2 == 0 or n == Writer.lines_total) {
            scope.commit() catch |err| switch (err) {
                error.WriteFailed => {},
                else => return err,
            };
        }
    }
    if (scope.dirty) try scope.commit();
}

test "the first start after an engine that forgot a failed flush saves the lines only the system's cache still holds, whatever call of it fails" {
    const gpa = testing.allocator;
    const Start = struct {
        /// Opens the record of `from` as that start does, `fault` calls after its first, again when
        /// that fails; commits one line more, and stops the machine. Whether every line is there
        /// then, null when the start could not do its work and said so.
        fn allThere(from: *const SimSys, distrust: bool, fault: ?io.sim_sys.Fault, struck: *bool) !?bool {
            var sim = try from.clone(gpa);
            defer sim.deinit();
            const ops = sim.ops();
            sim.struck = false;
            sim.fault = fault;
            if (sim.fault) |*f| f.at += sim.calls;
            const held, const said_doubted = blk: {
                var scope = for (0..2) |_| {
                    break Scope.openWithSysOptions(gpa, &ops, "/rec/c1", 1, .{ .distrust = distrust }) catch |err| switch (err) {
                        error.WriteFailed, error.ReadFailed => {
                            try testing.expect(sim.struck);
                            continue;
                        },
                        else => return err,
                    };
                } else return error.TestUnexpectedResult;
                defer scope.close();
                struck.* = sim.struck;
                sim.fault = null;
                const doubted = scope.doubted;
                try testing.expectEqual(@as(u64, Writer.lines_total), scope.head().?.seq);
                try scope.append(t0 + 100, "gap", .{ .outside_fact = .recorder }, Numbered{ .n = Writer.lines_total + 1 });
                try scope.commit();
                break :blk .{ scope.head().?.seq, doubted };
            };
            sim.crash();
            sim.restart();
            var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
            defer scope.close();
            try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
            const there = scope.head().?.seq == held and !scope.mended_last;
            return if (said_doubted and !there) null else there;
        }
    };
    var saved: u32 = 0;
    var struck_calls: u32 = 0;
    // Each flush of the engine before, in turn; none for 0.
    for (0..12) |k| {
        var clean: SimSys = .init(gpa, .{ .seed = k });
        defer clean.deinit();
        clean.mkdirDurable("/rec");
        try leftByOlder(gpa, &clean, k);
        if (k > 0 and !clean.struck) break;
        var struck = false;
        const before = (try Start.allThere(&clean, false, null, &struck)).?;
        const with = (try Start.allThere(&clean, true, null, &struck)).?;
        try testing.expect(before or k > 0);
        try testing.expect(with or !before);
        saved += @intFromBool(with and !before);
        for ([_]io.sim_sys.Effect{ .fail, .fail_partial, .fail_dropping }) |effect| {
            var at: u64 = 1;
            while (true) : (at += 1) {
                const there = try Start.allThere(&clean, true, .{ .at = at, .effect = effect }, &struck);
                if (!struck) break;
                struck_calls += 1;
                // A record that lost nothing before loses nothing now, whether the work was done.
                if (before) try testing.expectEqual(@as(?bool, true), there);
                if (there) |t| try testing.expectEqual(with, t);
            }
        }
    }
    try testing.expect(saved > 0);
    try testing.expect(struck_calls > 100);
}

test "a start whose own flush failed shuts no source of the record out" {
    const gpa = testing.allocator;
    var clean: SimSys = .init(gpa, .{});
    defer clean.deinit();
    clean.mkdirDurable("/rec");
    try leftByOlder(gpa, &clean, 0);
    var went_on: u32 = 0;
    for (1..10) |k| {
        var sim = try clean.clone(gpa);
        defer sim.deinit();
        const ops = sim.ops();
        sim.struck = false;
        sim.fault = .{ .at = sim.op_calls.get(.flush) + k, .op = .flush, .effect = .fail };
        var scope = Scope.openWithSysOptions(gpa, &ops, "/rec/c1", 1, .{ .distrust = true }) catch |err| {
            try testing.expectEqual(error.WriteFailed, err);
            continue;
        };
        defer scope.close();
        if (!sim.struck) break;
        went_on += 1;
        const log: counts.ScopeLog = .{ .scope = &scope, .guard = null, .refuses = true };
        try testing.expect(scope.doubted);
        try testing.expect(!log.shut());
        // A flush that fails after the start does.
        try scope.append(t0 + 100, "gap", .{ .outside_fact = .recorder }, Numbered{ .n = 1 });
        sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail };
        try testing.expectError(error.WriteFailed, scope.commit());
        try testing.expect(log.shut());
    }
    try testing.expect(went_on > 0);
}

test "a writer whose cut still waits calls its record whole, and counts no line it took back" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    for (1..3) |n| try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = n });
    try scope.commit();
    // A line whose flush failed, or a part of one, and then the cut of it: the disk is broken still.
    for ([_]usize{ 0, 20 }) |cut_short| {
        try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = 3 });
        const seg = "/rec/c1/000001.ravinerec";
        const bytes = try gpa.dupe(u8, sim.contents(seg).?);
        defer gpa.free(bytes);
        sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail };
        try testing.expectError(error.WriteFailed, scope.commit());
        sim.writeDurable(seg, bytes[0 .. bytes.len - cut_short]);
        scope.cut_due = true;
        const report = try scope.verify();
        try testing.expectEqual(Outcome.intact, report.outcome);
        try testing.expectEqual(@as(u64, 2), report.lines);
        try testing.expectEqual(@as(u64, 2), report.head.?.seq);
    }
    try scope.append(t0, "gap", sourceOf(.fact), Numbered{ .n = 3 });
    try scope.commit();
    try expectLines(&ops, "/rec/c1", 3);
}

test "a record whose every segment was taken away goes on after its head, and says how many lines are missing" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    const segs = try listSegments(gpa, &ops, "/rec/c1");
    defer gpa.free(segs);
    for (segs) |n| {
        var pbuf: sys.PathBuf = undefined;
        sim.removeDurable(try sys.pathZ(&pbuf, "/rec/c1/{d:0>6}.ravinerec", .{n}));
    }
    try testing.expectError(error.Damaged, Scope.openWithSysOptions(gpa, &ops, "/rec/c1", 1, .{ .mends_changed = false }));
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try expectMended(gpa, &ops, &sim, .{ .line = 1, .how = .taken }, &.{}, 0);
}

/// A writer the process keeps running after a call failed, as the engine does: it writes again the
/// lines its scope does not hold, and goes on.
const GoesOn = struct {
    w: Writer = .{},
    /// The commits that returned after the first fault struck.
    after: u64 = 0,

    /// Writes until every line is committed, or `stop_after` commits returned since the fault.
    /// `second` strikes that many calls after the first fault did.
    fn run(g: *GoesOn, alloc: std.mem.Allocator, sim: *SimSys, ops: *const sys.Sys, second: ?io.sim_sys.Fault, stop_after: u64) !void {
        var scope = blk: {
            for (0..3) |_| break :blk Scope.openWithSys(alloc, ops, "/rec/c1", 1) catch |err| switch (err) {
                // The start failed: the engine is started again.
                error.WriteFailed, error.ReadFailed => continue,
                else => return err,
            };
            return error.TestUnexpectedResult;
        };
        defer scope.close();
        scope.segment_size_max = Writer.segment_size;
        var next = second;
        var tries: usize = 0;
        while (scope.next_seq <= Writer.lines_total or g.w.committed < Writer.lines_total) {
            tries += 1;
            try testing.expect(tries < 200);
            if (sim.struck) if (next) |f| {
                sim.fault = f;
                sim.fault.?.at += sim.calls;
                next = null;
            };
            if (scope.next_seq <= Writer.lines_total) {
                const n = scope.next_seq;
                scope.append(t0 + @as(i64, @intCast(n)), "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n }) catch |err| switch (err) {
                    error.WriteFailed => {
                        try testing.expectEqual(n, scope.next_seq);
                        continue;
                    },
                    else => return err,
                };
                if (n % 2 != 0 and n != Writer.lines_total) continue;
            }
            const before = scope.next_seq;
            scope.commit() catch |err| switch (err) {
                error.WriteFailed => {
                    // Never behind a line acknowledged.
                    try testing.expect(scope.next_seq <= before and scope.next_seq > g.w.committed);
                    continue;
                },
                else => return err,
            };
            g.w.committed = scope.head().?.seq;
            // What a reader of the files finds is what the writer holds.
            if (!scope.cut_due) if (scope.verify()) |report| {
                try testing.expectEqual(Outcome.intact, report.outcome);
            } else |err| try testing.expectEqual(error.ReadFailed, err);
            g.after += @intFromBool(sim.struck);
            if (sim.struck and g.after == stop_after) return;
        }
    }
};

test "a writer goes on after a failed call, in the same process: every line committed after it is there after a stop" {
    const total = (try cleanRun()).calls;
    const effects = [_]io.sim_sys.Effect{ .fail, .fail_partial, .fail_dropping };
    const crashes = std.enums.values(io.sim_sys.Crash);
    // The machine stops just after each of the commits that can follow the fault.
    const stops = 6;
    // Alone, and with a second fault from the call after it to the eighth after it.
    const seconds = 9;
    const per_k = effects.len * crashes.len * stops * seconds;
    const total_tasks: usize = @intCast(total * per_k);

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        local_runs: u64 = 0,
        fail_idx: usize = std.math.maxInt(usize),
        fail_committed: u64 = 0,
        err: ?anyerror = null,

        fn step(self: *@This(), alloc: std.mem.Allocator, _: *parallel_test.PoolAllocator, _: void, idx: usize) !void {
            const c = caseOf(idx);
            var sim: SimSys = .init(alloc, .{ .seed = idx });
            defer sim.deinit();
            sim.mkdirDurable("/rec");
            sim.fault = .{ .at = c.k, .effect = c.effect };
            const ops = sim.ops();
            var g: GoesOn = .{};
            errdefer self.fail_committed = g.w.committed;
            try g.run(alloc, &sim, &ops, if (c.second == 0) null else .{ .at = c.second, .effect = c.effect }, c.stop);
            sim.fault = null;
            sim.crashAs(c.how);
            sim.restart();
            _ = try g.w.checkWith(alloc, &ops);
            try g.w.runWith(alloc, &ops);
            try testing.expectEqual(@as(u64, Writer.lines_total), try g.w.checkWith(alloc, &ops));
            try sim.expectNoLeaks();
        }

        fn caseOf(idx: usize) struct { k: u64, effect: io.sim_sys.Effect, how: io.sim_sys.Crash, stop: u64, second: u64 } {
            var rem = idx % per_k;
            const second = rem % seconds;
            rem /= seconds;
            const stop = rem % stops + 1;
            rem /= stops;
            const how = crashes[rem % crashes.len];
            return .{ .k = idx / per_k + 1, .effect = effects[rem / crashes.len], .how = how, .stop = stop, .second = second };
        }
    };
    const res = try runFaultWorkers(std.Thread, Worker, total_tasks, {});
    if (res.fail) |s| {
        const c = Worker.caseOf(s.fail_idx);
        std.debug.print("call {d} {t}, again {d} calls after, then {t} after {d} commits: committed {d}: {t}\n", .{ c.k, c.effect, c.second, c.how, c.stop, s.fail_committed, s.err.? });
        return s.err.?;
    }
    try testing.expectEqual(total_tasks, res.runs);
}

test "zeros past the head are a tail cut short, and zeros at or before it are damage to every reader, which the start mends" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    const seg = "/rec/c1/000001.ravinerec";
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        for (1..5) |n| try scope.append(t0 + @as(i64, @intCast(n)), "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n });
        try scope.commit();
    }
    const committed = try gpa.dupe(u8, sim.contents(seg).?);
    defer gpa.free(committed);
    var ends: [4]usize = undefined;
    {
        var frames: segment.Frames = .{ .bytes = committed };
        for (&ends) |*e| {
            const l = frames.next().line;
            e.* = l.offset + segment.frame_header_size + l.bytes.len;
        }
    }

    // The file grew past the last committed line before the bytes written there reached the
    // disk: its tail reads as zeros, a length of zero in the place of a frame.
    const grown = try gpa.alloc(u8, committed.len + 64);
    defer gpa.free(grown);
    @memcpy(grown[0..committed.len], committed);
    @memset(grown[committed.len..], 0);
    sim.writeDurable(seg, grown);
    try testing.expectEqual(Outcome.torn_tail, (try verifyWithSys(gpa, &ops, "/rec/c1", 1)).outcome);
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        try testing.expectEqual(@as(u64, 4), scope.head().?.seq);
        try testing.expectEqualSlices(u8, committed, sim.contents(seg).?);
        try scope.append(t0 + 5, "gap", .{ .outside_fact = .recorder }, Numbered{ .n = 5 });
        try scope.commit();
    }
    try expectLines(&ops, "/rec/c1", 5);

    // Zeros in the place of a committed line, the file's length kept; or the file cut after
    // the second line and grown with zeros: the head names lines the segment does not hold.
    const zeroed = try gpa.dupe(u8, committed);
    defer gpa.free(zeroed);
    @memset(zeroed[ends[1]..ends[2]], 0);
    const cut = try gpa.alloc(u8, ends[1] + 64);
    defer gpa.free(cut);
    @memcpy(cut[0..ends[1]], committed[0..ends[1]]);
    @memset(cut[ends[1]..], 0);
    for ([_][]const u8{ zeroed, cut }) |bytes| {
        sim.writeDurable(seg, bytes);
        var buf: [160]u8 = undefined;
        const hex = segment.hexOf(&segment.lineHash(committed[ends[2] + segment.frame_header_size .. ends[3]]));
        sim.writeDurable("/rec/c1/head", try std.fmt.bufPrint(&buf, "{{\"v\":1,\"seq\":4,\"hash\":\"{s}\",\"segment\":1}}\n", .{&hex}));
        try testing.expectEqual(Outcome.damaged, (try verifyWithSys(gpa, &ops, "/rec/c1", 1)).outcome);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try testing.expectError(error.Damaged, queryWithSys(gpa, &ops, "/rec/c1", 1, .{}, &out));
        try testing.expectEqualSlices(u8, bytes, sim.contents(seg).?);
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        // The two lines before the zeros, and the one that says two are missing.
        try testing.expectEqual(@as(u64, 3), scope.head().?.seq);
        try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
        try testing.expectEqualSlices(u8, bytes[ends[1]..], sim.contents("/rec/c1/000001.lost-3").?);
        sim.removeDurable("/rec/c1/000001.lost-3");
    }
    try sim.expectNoLeaks();
}

/// A line's own fields: its number, and text of `len` bytes so lines differ in size.
const Padded = struct {
    n: u64,
    len: usize,
    mark: u8 = 'x',

    pub fn writeFields(self: Padded, jw: *json.Stringify) json.Error!void {
        try jw.objectField("n");
        try jw.write(self.n);
        try jw.objectField("text");
        var buf: [512]u8 = @splat(self.mark);
        try jw.write(buf[0..self.len]);
    }
};

/// Appends lines `from` to `to` to `scope`: facts and reports of several kinds, of sizes drawn
/// from `r`, at times that mostly go on and sometimes go back. Line `odd`, if any, holds other
/// text.
fn writePadded(scope: *Scope, from: u64, to: u64, r: std.Random, odd: ?u64) !void {
    const kinds = [_][]const u8{ "tool_call", "model_call", "gap", "computer_note", "host_reached", "file_change" };
    var n = from;
    while (n <= to) : (n += 1) {
        const back: i64 = if (n % 13 == 0) 90 else 0;
        const time = t0 + (@as(i64, @intCast(n)) - back) * std.time.ns_per_s;
        const is: Is = if (n % 7 == 0) .report else .fact;
        const mark: u8 = if (odd != null and odd.? == n) 'y' else 'x';
        try scope.append(time, kinds[n % kinds.len], sourceOf(is), Padded{ .n = n, .len = r.uintLessThan(usize, 400), .mark = mark });
        if (n % 1000 == 0) try scope.commit();
    }
    try scope.commit();
}

/// Queries drawn from `r`, each read from the scope's blocks and from its files read whole: the
/// same pages, line for line.
fn expectSameReads(ops: *const sys.Sys, scope: *const Scope, r: std.Random) !void {
    return expectSameReadsWith(testing.allocator, ops, scope, r);
}

fn expectSameReadsWith(gpa: std.mem.Allocator, ops: *const sys.Sys, scope: *const Scope, r: std.Random) !void {
    const lines = scope.next_seq - 1;
    // The blocks hold every line, in order, each block in one segment.
    var seq: u64 = 1;
    for (scope.blocks.items) |b| {
        try testing.expectEqual(seq, b.seq);
        seq += b.lines;
    }
    try testing.expectEqual(scope.next_seq, seq);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    for (0..200) |_| {
        const span: i64 = @intCast(lines + 200);
        const q: Query = .{
            .since_ns = if (r.boolean()) t0 + r.intRangeAtMost(i64, -100, span) * std.time.ns_per_s else null,
            .until_ns = if (r.uintLessThan(u8, 3) == 0) t0 + r.intRangeAtMost(i64, -100, span) * std.time.ns_per_s else null,
            .kinds = if (r.uintLessThan(u8, 3) == 0) r.int(u64) else null,
            .is = switch (r.uintLessThan(u8, 3)) {
                0 => null,
                1 => .fact,
                else => .report,
            },
            .limit = if (r.boolean()) r.uintAtMost(u32, 300) else null,
            .after_seq = if (r.boolean()) r.uintAtMost(u64, lines + 2) else null,
            .byte_budget = if (r.boolean()) r.intRangeAtMost(usize, 1, 200_000) else null,
        };
        want.clearRetainingCapacity();
        got.clearRetainingCapacity();
        const want_page = try queryWithSys(gpa, ops, scope.dirZ(), scope.computer, q, &want);
        const got_page = try scope.query(gpa, q, &got);
        testing.expectEqual(want_page, got_page) catch |err| {
            std.debug.print("query {any}\n", .{q});
            return err;
        };
        try testing.expectEqualStrings(want.items, got.items);
    }
}

test "a scope's reads from its blocks are the reads of its whole record, as it writes and after a start" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        // Segments of 200 KiB, of several blocks each.
        scope.segment_size_max = 200 << 10;
        try writePadded(&scope, 1, 1500, r, null);
        try @import("recorder_test.zig").expectSameReadsParallel(std.Thread, &ops, &scope, r, t0);
        try writePadded(&scope, 1501, 3000, r, null);
        try @import("recorder_test.zig").expectSameReadsParallel(std.Thread, &ops, &scope, r, t0);
        try testing.expect(scope.segment > 2 and scope.blocks.items.len > scope.segment);
    }
    // Started again: the blocks are made from the files.
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try @import("recorder_test.zig").expectSameReadsParallel(std.Thread, &ops, &scope, r, t0);
    // A line read where a walk found it is the same line.
    const Last = struct {
        at: ?Located = null,
        fn take(l: *@This(), line: *const Line) QueryError!bool {
            if (line.at.seq == 1234) l.at = line.at;
            return line.at.seq < 1234;
        }
    };
    var last: Last = .{};
    try scope.walk(gpa, 1200, .{}, &last, Last.take);
    const bytes = try scope.readLine(gpa, last.at.?);
    defer gpa.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"seq\":1234,") != null);
    try sim.expectNoLeaks();
}

test "a block whose bytes changed or were cut is refused to its readers, and so is a record written again whole" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    sim.mkdirDurable("/forged");
    const ops = sim.ops();
    var prng: std.Random.DefaultPrng = .init(9);
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try writePadded(&scope, 1, 3000, prng.random(), null);
    const seg = "/rec/c1/000001.ravinerec";
    const good = try gpa.dupe(u8, sim.contents(seg).?);
    defer gpa.free(good);
    const page = struct {
        fn of(s: *const Scope, after: ?u64) QueryError!Page {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            return s.query(testing.allocator, .{ .after_seq = after, .limit = 10 }, &out);
        }
    }.of;
    // Where line 1500 is, read before any damage.
    const Find = struct {
        at: ?Located = null,
        fn take(f: *@This(), line: *const Line) QueryError!bool {
            f.at = line.at;
            return false;
        }
    };
    var find: Find = .{};
    try scope.walk(gpa, 1500, .{}, &find, Find.take);
    const at = find.at.?;

    // A byte of line 1500 changed: the pages that read its block are refused, and so is the
    // line read again; the first page, of another block, is handed out; `verify` finds it.
    const changed = try gpa.dupe(u8, good);
    defer gpa.free(changed);
    changed[at.offset + segment.frame_header_size + at.len - 3] ^= 1;
    sim.writeDurable(seg, changed);
    try testing.expectError(error.Damaged, page(&scope, 1499));
    try testing.expectError(error.Damaged, scope.readLine(gpa, at));
    _ = try page(&scope, null);
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);

    // The segment cut after line 2000: the last page is refused, the first handed out.
    var cut_at: Find = .{};
    sim.writeDurable(seg, good);
    try scope.walk(gpa, 2001, .{}, &cut_at, Find.take);
    sim.writeDurable(seg, good[0..@intCast(cut_at.at.?.offset)]);
    try testing.expectError(error.Damaged, page(&scope, 2990));
    _ = try page(&scope, null);

    // The same lines but line 1500, written again whole with a chain and a head of their own:
    // the files alone read as intact, and the scope, which holds the hashes it wrote, refuses
    // every page from line 1500 on.
    {
        var forged = try Scope.openWithSys(gpa, &ops, "/forged/c1", 1);
        defer forged.close();
        var again: std.Random.DefaultPrng = .init(9);
        try writePadded(&forged, 1, 3000, again.random(), 1500);
    }
    sim.writeDurable(seg, sim.contents("/forged/c1/000001.ravinerec").?);
    sim.writeDurable("/rec/c1/head", sim.contents("/forged/c1/head").?);
    try testing.expectEqual(Outcome.intact, (try verifyWithSys(gpa, &ops, "/rec/c1", 1)).outcome);
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(gpa);
    _ = try queryWithSys(gpa, &ops, "/rec/c1", 1, .{ .after_seq = 1499, .limit = 10 }, &whole);
    try testing.expectError(error.Damaged, page(&scope, 1499));
    try testing.expectError(error.Damaged, page(&scope, 2990));
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);
    _ = try page(&scope, null);
    // Every file a read opened is closed, failed or not; the writer's own is closed here.
    scope.closeFd();
    try sim.expectNoLeaks();
}

/// A line's own fields: its number, and a text as long as the test needs, longer than a block.
const Long = struct {
    n: u64,
    text: []const u8,

    pub fn writeFields(self: Long, jw: *json.Stringify) json.Error!void {
        try jw.objectField("n");
        try jw.write(self.n);
        try jw.objectField("text");
        try jw.write(self.text);
    }
};

/// The blocks of `scope` cover its lines in order, each in one segment, each frame right after
/// the one before: a block begins at a segment's first line, or once the one before it holds
/// `block_size` bytes.
fn expectBlocksWhole(scope: *const Scope) !void {
    var seq: u64 = 1;
    for (scope.blocks.items, 0..) |b, i| {
        try testing.expectEqual(seq, b.seq);
        try testing.expect(b.lines > 0 and b.len > 0);
        if (i == 0) {
            try testing.expectEqual(@as(u64, segment.header_size), b.offset);
        } else {
            const before = scope.blocks.items[i - 1];
            if (before.segment == b.segment) {
                try testing.expect(before.len >= block_size);
                try testing.expectEqual(before.offset + before.len, b.offset);
            } else {
                try testing.expect(b.segment > before.segment);
                try testing.expectEqual(@as(u64, segment.header_size), b.offset);
            }
        }
        seq += b.lines;
    }
    try testing.expectEqual(scope.next_seq, seq);
    if (scope.blocks.items.len > 0) {
        const last = scope.blocks.items[scope.blocks.items.len - 1];
        try testing.expectEqual(scope.head_segment, last.segment);
        if (last.segment == scope.segment) try testing.expectEqual(scope.size, last.offset + last.len);
    }
}

test "lines longer than a block, up to the longest a line may be, read from the blocks as from the files" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    // The text of the longest line, less what every line carries around it.
    const text = try gpa.alloc(u8, segment.line_size_max - 512);
    defer gpa.free(text);
    @memset(text, 'z');
    // Lines of a few bytes, one byte less than a block, one byte more, several blocks, and the
    // longest a line may be, which a segment of its own holds.
    const sizes = [_]usize{ 10, block_size - 300, block_size + 1, 3 * block_size, 300, 40, text.len, 10, block_size, 2 * block_size + 7, 50, text.len, 20, 30, block_size - 1 };
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        // A segment ends a little after the longest line: a block may end where its segment does.
        scope.segment_size_max = segment.line_size_max + 4096;
        for (0..3) |round| for (sizes, 0..) |len, i| {
            const n = scope.next_seq;
            const is: Is = if (n % 5 == 0) .report else .fact;
            try scope.append(t0 + @as(i64, @intCast(n)) * std.time.ns_per_s, "tool_call", sourceOf(is), Long{ .n = n, .text = text[0..len] });
            if ((round + i) % 4 == 0) try scope.commit();
        };
        try scope.commit();
        try testing.expect(scope.segment >= 4);
        try expectBlocksWhole(&scope);
        try @import("recorder_test.zig").expectSameReadsParallel(std.Thread, &ops, &scope, r, t0);
    }
    // Started again: the blocks made from the files are the blocks written.
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try expectBlocksWhole(&scope);
    try @import("recorder_test.zig").expectSameReadsParallel(std.Thread, &ops, &scope, r, t0);
    try sim.expectNoLeaks();
}

test "a scope that went back is the scope its last flush left, to its writer and to its readers" {
    const gpa = testing.allocator;
    const Left = struct {
        next_seq: u64,
        prev: [32]u8,
        last_time_ns: ?i64,
        last_engine_event: u64,
        segment: u32,
        head_segment: u32,
        size: u64,
        blocks: []Block,

        fn of(alloc: std.mem.Allocator, s: *const Scope) !@This() {
            return .{ .next_seq = s.next_seq, .prev = s.prev, .last_time_ns = s.last_time_ns, .last_engine_event = s.last_engine_event, .segment = s.segment, .head_segment = s.head_segment, .size = s.size, .blocks = try alloc.dupe(Block, s.blocks.items) };
        }
    };
    var backs: u64 = 0;
    for (0..8) |seed| {
        var sim: SimSys = .init(gpa, .{ .seed = seed });
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        const ops = sim.ops();
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        scope.segment_size_max = 150 << 10;
        const text = try arena.alloc(u8, 24 << 10);
        @memset(text, 'x');
        var left = try Left.of(arena, &scope);
        var event: u64 = 0;
        for (0..24) |_| {
            for (0..r.uintLessThan(usize, 5)) |_| {
                const engine = r.boolean();
                // An event taken back has the same number when it is written again.
                event = scope.last_engine_event + 1;
                try scope.append(t0 + @as(i64, r.uintLessThan(u32, 1000)), "gap", if (engine) .{ .engine_event = .{ .seq = event, .history = 1 } } else .{ .outside_fact = .recorder }, Texted{ .text = text[0..r.uintLessThan(usize, text.len)] });
            }
            if (scope.dirty and r.uintLessThan(u8, 3) == 0) {
                sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = if (r.boolean()) .fail else .fail_dropping };
                try testing.expectError(error.WriteFailed, scope.commit());
                backs += 1;
                // A segment begun since holds no line, and stays.
                if (scope.segment == left.segment) try testing.expectEqualDeep(left, try Left.of(arena, &scope));
                try testing.expectEqual(left.next_seq, scope.next_seq);
                try testing.expectEqual(left.last_engine_event, scope.last_engine_event);
                try testing.expectEqual(left.last_time_ns, scope.last_time_ns);
                try expectBlocksWhole(&scope);
                try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);
            } else try scope.commit();
            left = try Left.of(arena, &scope);
        }
        if (seed == 0) try expectSameReads(&ops, &scope, r);
    }
    try testing.expect(backs > 20);
}

test "a byte changed in one block refuses the reads of that block alone: the blocks before and after it read" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var prng: std.Random.DefaultPrng = .init(13);
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try writePadded(&scope, 1, 3000, prng.random(), null);
    const blocks = scope.blocks.items;
    try testing.expect(blocks.len >= 5);
    const seg = "/rec/c1/000001.ravinerec";
    const good = try gpa.dupe(u8, sim.contents(seg).?);
    defer gpa.free(good);
    const Count = struct {
        upto: u64,
        lines: u64 = 0,
        fn take(c: *@This(), line: *const Line) QueryError!bool {
            c.lines += 1;
            return line.at.seq < c.upto;
        }
    };
    for ([_]usize{ 1, blocks.len / 2, blocks.len - 2 }) |k| {
        const before = blocks[k - 1];
        const hit = blocks[k];
        const after = blocks[k + 1];
        const changed = try gpa.dupe(u8, good);
        defer gpa.free(changed);
        changed[@intCast(hit.offset + hit.len / 2)] ^= 0x20;
        sim.writeDurable(seg, changed);
        // Block k - 1 read to its last line, which reads no byte of block k.
        var first: Count = .{ .upto = before.seq + before.lines - 1 };
        try scope.walk(gpa, before.seq, .{}, &first, Count.take);
        try testing.expectEqual(before.lines, first.lines);
        // Block k, from any of its lines.
        var none: Count = .{ .upto = std.math.maxInt(u64) };
        try testing.expectError(error.Damaged, scope.walk(gpa, hit.seq, .{}, &none, Count.take));
        try testing.expectError(error.Damaged, scope.walk(gpa, hit.seq + hit.lines - 1, .{}, &none, Count.take));
        try testing.expectEqual(@as(u64, 0), none.lines);
        // Block k + 1 to the record's end, and a page of it.
        var rest: Count = .{ .upto = std.math.maxInt(u64) };
        try scope.walk(gpa, after.seq, .{}, &rest, Count.take);
        try testing.expectEqual(scope.next_seq - after.seq, rest.lines);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const page = try scope.query(gpa, .{ .after_seq = after.seq - 1, .limit = 5 }, &out);
        try testing.expectEqual(@as(u64, 5), page.lines);
        try testing.expectError(error.Damaged, scope.query(gpa, .{ .after_seq = hit.seq, .limit = 1 }, &out));
    }
    sim.writeDurable(seg, good);
    scope.closeFd();
    try sim.expectNoLeaks();
}

test "after a failure or a crash at any call, the blocks a start makes, and the lines written after it, read as the files do" {
    const total = (try cleanRun()).calls;
    const effects = std.enums.values(io.sim_sys.Effect);
    const total_tasks: usize = @intCast(total * effects.len);

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        local_runs: u64 = 0,
        fail_idx: usize = std.math.maxInt(usize),
        fail_k: u64 = 0,
        fail_effect: io.sim_sys.Effect = .fail,
        fail_phase: enum { none, start, after } = .none,
        err: ?anyerror = null,

        fn step(self: *@This(), gpa: std.mem.Allocator, pool: *parallel_test.PoolAllocator, _: void, idx: usize) !void {
            {
                const k: u64 = @intCast(idx / effects.len + 1);
                const effect = effects[idx % effects.len];
                var prng: std.Random.DefaultPrng = .init(17 +% @as(u64, @intCast(idx)) *% 0x9e3779b97f4a7c15);
                const r = prng.random();
                var sim: SimSys = .init(gpa, .{ .seed = 3 *% 104_729 +% k });
                defer sim.deinit();
                sim.mkdirDurable("/rec");
                sim.fault = .{ .at = k, .effect = effect };
                const ops = sim.ops();
                var w: Writer = .{};
                if (w.runWith(gpa, &ops)) |_| {} else |err| switch (err) {
                    error.WriteFailed, error.ReadFailed => {},
                    else => return err,
                }
                sim.restart();
                var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
                defer scope.close();
                scope.segment_size_max = Writer.segment_size;
                expectBlocksWhole(&scope) catch |err| {
                    self.fail_k = k;
                    self.fail_effect = effect;
                    self.fail_phase = .start;
                    return err;
                };
                try expectSameReadsWith(gpa, &ops, &scope, r);
                for (0..4) |_| {
                    const n = scope.next_seq;
                    try scope.append(t0 + @as(i64, @intCast(n)), "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n });
                }
                try scope.commit();
                expectBlocksWhole(&scope) catch |err| {
                    self.fail_k = k;
                    self.fail_effect = effect;
                    self.fail_phase = .after;
                    return err;
                };
                try expectSameReadsWith(gpa, &ops, &scope, r);
                scope.closeFd();
                try sim.expectNoLeaks();
            }
            if (pool.live_allocs != 0) return error.MemoryLeak;
        }
    };
    const res = try runFaultWorkers(std.Thread, Worker, total_tasks, {});
    if (res.fail) |s| {
        switch (s.fail_phase) {
            .start => std.debug.print("call {d} {t}: the blocks of a start\n", .{ s.fail_k, s.fail_effect }),
            .after => std.debug.print("call {d} {t}: the blocks of lines written after a start\n", .{ s.fail_k, s.fail_effect }),
            .none => {},
        }
        return s.err.?;
    }
    try testing.expectEqual(total * effects.len, res.runs);
}

test "the source alone makes a line a fact or a report, and a source inside the computer is written as one" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
    defer scope.close();
    const sources = [_]Source{
        .{ .engine_event = .{ .seq = 1, .history = 7 } },
        .{ .outside_fact = .boundary },
        .{ .outside_fact = .disk_tap },
        .{ .outside_fact = .comparer },
        .{ .outside_fact = .recorder },
        .{ .inside_report = .kernel_ring },
        .{ .inside_report = .probe },
        .{ .inside_report = .cli_report },
    };
    for (sources, 1..) |source, n| try scope.append(t0 + @as(i64, @intCast(n)), "tool_call", source, Numbered{ .n = n });
    try scope.commit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try queryWithSys(testing.allocator, &ops, "/rec/c1", 1, .{}, &out);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var it = std.mem.splitScalar(u8, out.items, '\n');
    for (sources) |source| {
        const l = it.next().?;
        const lh = try segment.parseLineHead(arena.allocator(), l);
        try testing.expectEqualStrings(@tagName(source.is()), lh.is);
        try testing.expectEqual(source.lineVersion(), lh.v);
        switch (source) {
            .engine_event => try testing.expect(lh.source.engine_event != null),
            .outside_fact => |who| {
                try testing.expectEqualStrings(@tagName(who), lh.source.outside.?);
                try testing.expect(lh.source.inside == null);
            },
            .inside_report => |who| {
                // A program inside is never named as outside the computer.
                try testing.expectEqualStrings(@tagName(who), lh.source.inside.?);
                try testing.expect(lh.source.outside == null);
            },
        }
    }
    // A query for facts hands out no line from inside, and one for reports only those.
    out.clearRetainingCapacity();
    const facts = try queryWithSys(testing.allocator, &ops, "/rec/c1", 1, .{ .is = .fact }, &out);
    try testing.expectEqual(@as(u64, 5), facts.lines);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"inside\"") == null);
}

test "B9: kindIndex classifies gap, disk_gap, and silence as gap for facts and report for reports" {
    try testing.expectEqual(KindIndex.gap, kindIndex(false, "gap"));
    try testing.expectEqual(KindIndex.gap, kindIndex(false, "disk_gap"));
    try testing.expectEqual(KindIndex.gap, kindIndex(false, "silence"));
    try testing.expectEqual(KindIndex.report, kindIndex(true, "disk_gap"));
    try testing.expectEqual(KindIndex.report, kindIndex(true, "silence"));
}

test "a query's kind bits keep their numbers, and every other name is control" {
    // The numbers are the protocol's (`api.RecordKind`): a client asks for kinds by them.
    const numbers = [_]struct { KindIndex, u6 }{
        .{ .model_call, 0 }, .{ .tool_call, 1 }, .{ .file_change, 2 }, .{ .host_reached, 3 },
        .{ .control, 4 },    .{ .gap, 5 },       .{ .report, 6 },
    };
    for (numbers) |n| try testing.expectEqual(n[1], @backingInt(n[0]));
    for ([_][]const u8{ "model_call", "tool_call", "file_change", "host_reached" }) |name| {
        try testing.expectEqualStrings(name, @tagName(kindIndex(false, name)));
    }
    for ([_][]const u8{ "control", "computer_added", "computer_checkpoint", "mark", "caller", "lookup", "report", "event", "other", "", "GAP", "gap " }) |name| {
        try testing.expectEqual(KindIndex.control, kindIndex(false, name));
        try testing.expectEqual(KindIndex.report, kindIndex(true, name));
    }
}

test "a log the kernel wrote back at its start is asked for with control, and any loss of the disk's with the gaps" {
    for ([_][]const u8{ "written_back", "journal", "paused_by_fault" }, [_]KindIndex{ .control, .gap, .gap }) |reason, want| {
        var buf: [160]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "{{\"is\":\"fact\",\"kind\":\"disk_gap\",\"reason\":\"{s}\",\"block\":0,\"commit\":7}}", .{reason});
        try testing.expectEqual(want, api.StoredKind.ofLine("disk_gap", line).queryKind(false));
        try testing.expectEqual(KindIndex.report, api.StoredKind.ofLine("disk_gap", line).queryKind(true));
        // Only a gap of the disk is sorted by its reason.
        try testing.expectEqual(KindIndex.gap, api.StoredKind.ofLine("gap", line).queryKind(false));
    }
    try testing.expectEqual(KindIndex.gap, api.StoredKind.ofLine("disk_gap", "{\"kind\":\"disk_gap\"}").queryKind(false));
}

/// The reference of how a stored line is sorted, written out name by name: what
/// `api.StoredKind` must agree with on every name.
const KindModel = struct {
    const facts = [_][]const u8{
        "model_call",          "tool_call",       "file_change",           "host_reached",     "control",
        "mark",                "keychain_store",  "first_seen_host",       "lookup",           "handshake_failed",
        "caller",              "request_refused", "foreign_credential",    "secret_swapped",   "placeholder_seen",
        "request",             "reply_refused",   "request_body_not_read", "reply_cut",        "secret_removed",
        "reply",               "reply_rewritten", "websocket",             "network",          "held",
        "hold_ended",          "yes_spent",       "host_reconnected",      "service",          "service_call",
        "header_set",          "header_removed",  "yes_not_kept",          "host_not_reached", "request_cut",
        "service_reconnected",
    };
    const gaps = [_][]const u8{ "gap", "disk_gap", "silence" };

    fn among(list: []const []const u8, name: []const u8) bool {
        for (list) |l| if (std.mem.eql(u8, l, name)) return true;
        return false;
    }

    fn isEvent(name: []const u8) bool {
        for (std.meta.fieldNames(api.Event)) |f| if (std.mem.eql(u8, f, name)) return true;
        return false;
    }

    fn shown(name: []const u8, is_report: bool, from_engine: bool) api.Shown {
        if (is_report) return .report;
        if (among(&gaps, name)) return .gap;
        if (among(&facts, name)) return .fact;
        if (isEvent(name) and from_engine) return .fact;
        return .report;
    }

    fn bit(name: []const u8, is_report: bool) KindIndex {
        if (is_report) return .report;
        if (among(&gaps, name)) return .gap;
        if (std.mem.eql(u8, name, "model_call")) return .model_call;
        if (std.mem.eql(u8, name, "tool_call")) return .tool_call;
        if (std.mem.eql(u8, name, "file_change")) return .file_change;
        if (std.mem.eql(u8, name, "host_reached")) return .host_reached;
        return .control;
    }
};

fn checkKindAgainstModel(shown: *const fn (api.StoredKind, bool, bool) api.Shown, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const pool = KindModel.facts ++ KindModel.gaps ++ [_][]const u8{
        "report", "event",  "other", "computer_added", "computer_checkpoint", "host_read", "mark",
        "caller", "silenc", "gap_",  "Disk_gap",       "agent_summary",       "process",   "",
    };
    var name_buf: [12]u8 = undefined;
    for (0..4000) |_| {
        const name: []const u8 = if (r.boolean()) pool[r.uintLessThan(usize, pool.len)] else blk: {
            // A name no one wrote yet: lower-case letters and `_`, as a source may write one.
            const len = r.uintAtMost(usize, name_buf.len);
            for (name_buf[0..len]) |*c| c.* = "abcdeglmnoprst_"[r.uintLessThan(usize, 15)];
            break :blk name_buf[0..len];
        };
        const is_report = r.boolean();
        const from_engine = r.boolean();
        const k = api.StoredKind.of(name);
        try testing.expectEqual(KindModel.shown(name, is_report, from_engine), shown(k, is_report, from_engine));
        try testing.expectEqual(KindModel.bit(name, is_report), k.queryKind(is_report));
        try testing.expectEqual(KindModel.bit(name, is_report), kindIndex(is_report, name));
    }
}

test "every stored kind, known or not, is sorted as the reference sorts it" {
    try checkKindAgainstModel(&api.StoredKind.shown, 0x5eed_6a9);
}

test "planted: a sorting that lets a kind no reader knows through as a fact is caught" {
    const Planted = struct {
        fn shown(k: api.StoredKind, is_report: bool, from_engine: bool) api.Shown {
            if (k == .other and !is_report) return .fact;
            return k.shown(is_report, from_engine);
        }
    };
    try testing.expectError(error.TestExpectedEqual, checkKindAgainstModel(&Planted.shown, 0x5eed_6a9));
}

/// Every kind the boundary's relay writes in `source`, its own code before its tests, as the
/// helper's runner names it in the record (`managed_record.boundaryLine`): `connection` and
/// `closed` are `host_reached`, `model` is `model_call` or `tool_call`, and any other kind keeps
/// its name, `-` written `_`. The relay writes a kind as `\"kind\":\"<kind>\"` or as the first
/// text of a `note`.
fn relayKinds(arena: std.mem.Allocator, source: []const u8) ![]const []const u8 {
    const code = source[0 .. std.mem.indexOf(u8, source, "\ntest \"") orelse source.len];
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "\\\"kind\\\":\\\"", "note(\"\\\"" }) |opens| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, code, at, opens)) |i| {
            const start = i + opens.len;
            const end = std.mem.indexOfPos(u8, code, start, "\\\"") orelse return error.TestUnexpectedResult;
            at = end;
            const raw = code[start..end];
            const names: []const []const u8 = if (std.mem.eql(u8, raw, "connection") or std.mem.eql(u8, raw, "closed"))
                &.{"host_reached"}
            else if (std.mem.eql(u8, raw, "model"))
                &.{ "model_call", "tool_call" }
            else
                &.{try std.mem.replaceOwned(u8, arena, raw, "-", "_")};
            for (names) |name| {
                for (out.items) |seen| {
                    if (std.mem.eql(u8, seen, name)) break;
                } else try out.append(arena, name);
            }
        }
    }
    return out.items;
}

/// The kinds of `kinds` that a stored line of the boundary would not show as a fact.
fn notFacts(arena: std.mem.Allocator, kinds: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (kinds) |k| {
        switch (api.StoredKind.of(k).shown(false, false)) {
            .fact => {},
            .report, .gap => try out.append(arena, k),
        }
    }
    return out.items;
}

test "every kind the boundary's relay writes is a fact of the record, never a report" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kinds = try relayKinds(arena, @embedFile("boundary_relay_text"));
    // The scan reads the relay as it is: every kind it is known to write is found.
    for ([_][]const u8{
        "request_refused",       "foreign_credential", "secret_swapped", "placeholder_seen", "request",         "reply_refused",
        "request_body_not_read", "reply_cut",          "secret_removed", "reply",            "reply_rewritten", "websocket",
        "host_reached",          "model_call",         "tool_call",      "first_seen_host",  "lookup",          "handshake_failed",
    }) |want| {
        for (kinds) |k| {
            if (std.mem.eql(u8, k, want)) break;
        } else {
            std.debug.print("the scan of the relay did not find {s}\n", .{want});
            return error.TestExpectedEqual;
        }
    }
    try testing.expectEqual(@as(usize, 0), (try notFacts(arena, kinds)).len);
    // The first version's boundary wrote `network`: it is still a fact.
    try testing.expectEqual(api.Shown.fact, api.StoredKind.of("network").shown(false, false));
    try testing.expectEqual(api.RecordKind.control, api.StoredKind.of("network").queryKind(false));
}

test "every kind the boundary's service channel writes is a fact of the record, never a report" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kinds = try relayKinds(arena, @embedFile("boundary_service_text"));
    // The scan reads the service channel as it is: every kind it is known to write is found.
    for ([_][]const u8{ "service", "service_call", "header_set", "header_removed", "reply_cut", "hold_ended", "reply" }) |want| {
        for (kinds) |k| {
            if (std.mem.eql(u8, k, want)) break;
        } else {
            std.debug.print("the scan of the service channel did not find {s}\n", .{want});
            return error.TestExpectedEqual;
        }
    }
    const missed = try notFacts(arena, kinds);
    for (missed) |k| std.debug.print("the service channel writes {s}, which the record shows as no fact\n", .{k});
    try testing.expectEqual(@as(usize, 0), missed.len);
}

test "planted: a kind the relay starts writing that the record does not know is caught" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const planted =
        \\        self.note("\"request-refused\",\"why\":\"{s}\"", .{why});
        \\        self.note("\"reply-delayed\",\"ms\":{d}", .{ms});
        \\        shared.record.write("\"kind\":\"connection\",\"id\":{d}", .{id});
        \\        shared.record.write("\"kind\":\"tunnel-opened\",\"id\":{d}", .{id});
        \\test "x" {
        \\    self.note("\"only-in-a-test\"", .{});
        \\}
    ;
    const kinds = try relayKinds(arena, planted);
    try testing.expectEqual(@as(usize, 4), kinds.len);
    const missed = try notFacts(arena, kinds);
    try testing.expectEqual(@as(usize, 2), missed.len);
    try testing.expectEqualStrings("tunnel_opened", missed[0]);
    try testing.expectEqualStrings("reply_delayed", missed[1]);
}

test "a search finds a command of several words, a quote and a backslash as they are read and typed" {
    const gpa = testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var scope = try Scope.openWithSys(gpa, &ops, "/search", 1);
    defer scope.close();
    const Command = struct {
        argv: []const []const u8,
        pub fn writeFields(self: @This(), jw: *json.Stringify) json.Error!void {
            try jw.objectField("argv");
            try jw.write(self.argv);
            try jw.objectField("op");
            try jw.write("exec");
            try jw.objectField("pid");
            try jw.write(7);
            try jw.objectField("path");
            try jw.write("/my hunter2\\xff");
            try jw.objectField("path_escaped");
            try jw.write(true);
        }
    };
    const command: Command = .{ .argv = &.{ "npm", "install", "--prefix", "my app", "", "say \"hi\"", "C:\\tmp", "k\":v" } };
    try scope.append(1_000_000, "process", .{ .inside_report = .kernel_ring }, command);
    try scope.commit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const found = [_][]const u8{ "npm install", "NPM Install --pre", "--prefix my app", "app say \"hi\" c:\\TMP", "my app", "tmp k\":v" };
    // As the line is stored, too.
    const stored = [_][]const u8{ "\"argv\":[\"npm\",\"install\"", "say \\\"hi", "c:\\\\tmp" };
    const other = [_][]const u8{ "npm  install", "npminstall", "install npm", "npm \"install", "npm\\install", "v ", "exec p" };
    for ([_][]const []const u8{ &found, &stored, &other }, [_]u64{ 1, 1, 0 }) |texts, lines| for (texts) |typed| {
        out.clearRetainingCapacity();
        errdefer std.debug.print("{s}\n", .{typed});
        try testing.expectEqual(lines, (try scope.browse(gpa, .{ .search = typed }, &out)).lines);
    };
    // What is taken out of a line is not found in it.
    const words: search.Words = .{ .words = &.{.{ "hunter2", "PLACE" }} };
    const guard = words.guard(gpa);
    for ([_][]const u8{ "my hunter2", "my PLACE" }, [_]u64{ 0, 1 }) |typed, lines| {
        out.clearRetainingCapacity();
        try testing.expectEqual(lines, (try scope.browse(gpa, .{ .search = typed, .guard = &guard }, &out)).lines);
    }
}

test "browse pages newest-first across blocks, skips non-matching blocks, searches case-insensitively, and tracks exact report_count" {
    const gpa = testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();

    var scope = try Scope.openWithSys(gpa, &ops, "/browse", 1);
    defer scope.close();
    scope.segment_size_max = 128 * 1024;

    const TextFields = struct {
        label: []const u8,
        pub fn writeFields(self: @This(), jw: *json.Stringify) json.Error!void {
            try jw.objectField("text");
            try jw.write(self.label);
        }
    };

    // Write 180 lines across multiple 64 KiB blocks: mix of facts and reports, with a rare needle early on.
    var expected_facts: usize = 0;
    var expected_reports: usize = 0;
    const pad: [600]u8 = @splat('x');
    var buf: [700]u8 = undefined;
    for (1..181) |i| {
        const is_rep = (i % 4 != 0);
        const label = if (i == 12)
            try std.fmt.bufPrint(&buf, "RareNeedle-Alpha-{s}", .{pad[0..]})
        else if (i == 140)
            try std.fmt.bufPrint(&buf, "rareneedle-beta-{s}", .{pad[0..]})
        else
            try std.fmt.bufPrint(&buf, "line-{d}-{s}", .{ i, pad[0..] });
        const src: Source = if (is_rep) .{ .inside_report = .kernel_ring } else .{ .outside_fact = .disk_tap };
        const kind = if (is_rep) "file" else "file_change";
        try scope.append(@intCast(1_000_000 + i), kind, src, TextFields{ .label = label });
        if (is_rep) expected_reports += 1 else expected_facts += 1;
    }
    try scope.commit();
    try testing.expect(scope.blocks.items.len >= 3);
    try testing.expectEqual(@as(u64, expected_reports), scope.report_count);

    // Reopen and verify report_count survives recovery identically.
    scope.close();
    scope = try Scope.openWithSys(gpa, &ops, "/browse", 1);
    try testing.expectEqual(@as(u64, expected_reports), scope.report_count);

    // Limit 0 returns exact counts with 0 lines.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const meta = try scope.browse(gpa, .{ .limit = 0 }, &out);
    try testing.expectEqual(@as(u64, 0), meta.lines);
    try testing.expectEqual(@as(u64, 180), meta.total_lines);
    try testing.expectEqual(@as(u64, expected_reports), meta.report_count);
    try testing.expectEqual(@as(?u64, null), meta.next_before_seq);

    // Page backward over facts only (limit 15) and confirm every fact is visited once in order.
    var seen_facts: std.ArrayList(u64) = .empty;
    defer seen_facts.deinit(gpa);
    var cursor: ?u64 = null;
    while (true) {
        out.clearRetainingCapacity();
        const p = try scope.browse(gpa, .{ .is = .fact, .limit = 15, .before_seq = cursor }, &out);
        var it = std.mem.splitScalar(u8, out.items, '\n');
        var prev_seq: u64 = 0;
        while (it.next()) |raw| {
            if (raw.len == 0) continue;
            const parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw, .{});
            defer parsed.deinit();
            const seq: u64 = @intCast(parsed.value.object.get("seq").?.integer);
            try testing.expect(seq > prev_seq);
            prev_seq = seq;
            try seen_facts.append(gpa, seq);
        }
        const next = p.next_before_seq orelse break;
        if (cursor) |c| try testing.expect(next < c);
        cursor = next;
    }
    try testing.expectEqual(expected_facts, seen_facts.items.len);

    // Case-insensitive search with block_budget = 1 forces multi-hop scan and finds both needles.
    var found_seqs: std.ArrayList(u64) = .empty;
    defer found_seqs.deinit(gpa);
    cursor = null;
    var hops: usize = 0;
    while (true) {
        out.clearRetainingCapacity();
        const p = try scope.browse(gpa, .{ .search = "RARENEEDLE", .limit = 10, .before_seq = cursor, .block_budget = 1 }, &out);
        hops += 1;
        var it = std.mem.splitScalar(u8, out.items, '\n');
        while (it.next()) |raw| {
            if (raw.len == 0) continue;
            const parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw, .{});
            defer parsed.deinit();
            try found_seqs.append(gpa, @intCast(parsed.value.object.get("seq").?.integer));
        }
        const next = p.next_before_seq orelse break;
        if (cursor) |c| try testing.expect(next < c);
        cursor = next;
    }
    try testing.expect(hops >= 2);
    try testing.expectEqualSlices(u64, &.{ 140, 12 }, found_seqs.items);

    // Bounded window [after_seq=10, before_seq=20] finds only seq 12.
    out.clearRetainingCapacity();
    const bounded = try scope.browse(gpa, .{ .after_seq = 10, .before_seq = 20, .search = "alpha" }, &out);
    try testing.expectEqual(@as(u64, 1), bounded.lines);
    try testing.expectEqual(@as(?u64, null), bounded.next_before_seq);

    // Internal `checkpoint_moment` marks from `kernel_ring` do not inflate `report_count`, and
    // failed-flush rollback (`goBack`) restores `report_count` to its last committed value.
    const MarkFields = struct {
        pub fn writeFields(_: @This(), jw: *json.Stringify) json.Error!void {
            try jw.objectField("control");
            try jw.write("checkpoint_moment");
        }
    };
    try scope.append(2_000_000, "control", .{ .inside_report = .kernel_ring }, MarkFields{});
    try scope.commit();
    try testing.expectEqual(@as(u64, expected_reports), scope.report_count);

    try scope.append(2_000_001, "file", .{ .inside_report = .kernel_ring }, TextFields{ .label = "rolled-back-report" });
    try testing.expectEqual(@as(u64, expected_reports + 1), scope.report_count);
    sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail };
    try testing.expectError(error.WriteFailed, scope.commit());
    sim.fault = null;
    try testing.expectEqual(@as(u64, expected_reports), scope.report_count);
}

test "Chain.verifyLine matches Chain.line across canonical, escaped, damaged and unsupported lines" {
    const gpa = testing.allocator;
    var arena_line: std.heap.ArenaAllocator = .init(gpa);
    defer arena_line.deinit();
    var arena_verify: std.heap.ArenaAllocator = .init(gpa);
    defer arena_verify.deinit();

    const zero_hex = segment.hexOf(&zero_hash);
    const l1 = try std.fmt.allocPrint(
        gpa,
        "{{\"v\":1,\"seq\":1,\"prev\":\"{s}\",\"time\":\"2026-12-24T12:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"api.github.com\"}}",
        .{zero_hex},
    );
    defer gpa.free(l1);
    const h1_hex = segment.hexOf(&segment.lineHash(l1));
    // An escape in the kind is the full reader's, which takes room for the kind in the arena.
    const l2 = try std.fmt.allocPrint(
        gpa,
        "{{\"v\":2,\"seq\":2,\"prev\":\"{s}\",\"time\":\"2026-12-24T12:00:01.000000000Z\",\"computer\":\"c1\",\"source\":{{\"inside\":\"probe\"}},\"is\":\"report\",\"kind\":\"fi\\u006ce\",\"path\":\"a\\nb\"}}",
        .{h1_hex},
    );
    defer gpa.free(l2);
    const h2_hex = segment.hexOf(&segment.lineHash(l2));

    var c_line = Chain.init(1);
    var c_verify = Chain.init(1);

    const parsed1 = try c_line.line(arena_line.allocator(), 1, segment.header_size, l1);
    const used1 = try c_verify.verifyLine(arena_verify.allocator(), l1);
    try testing.expect(!used1);
    try testing.expectEqual(parsed1.at.seq, c_verify.lines);
    try testing.expectEqualSlices(u8, &parsed1.at.hash, &c_verify.prev);

    const parsed2 = try c_line.line(arena_line.allocator(), 1, segment.header_size + 100, l2);
    const used2 = try c_verify.verifyLine(arena_verify.allocator(), l2);
    try testing.expect(used2);
    try testing.expectEqual(parsed2.at.seq, c_verify.lines);
    try testing.expectEqualSlices(u8, &parsed2.at.hash, &c_verify.prev);

    const bad_cases = [_]struct { bytes: []const u8, err: ChainError }{
        .{ .bytes = try std.fmt.allocPrint(gpa, "{{\"v\":1,\"seq\":99,\"prev\":\"{s}\",\"time\":\"2026-12-24T12:00:02.000000000Z\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"gap\"}}", .{h2_hex}), .err = error.Damaged },
        .{ .bytes = try std.fmt.allocPrint(gpa, "{{\"v\":1,\"seq\":3,\"prev\":\"{s}\",\"time\":\"2026-12-24T12:00:02.000000000Z\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"gap\"}}", .{zero_hex}), .err = error.Damaged },
        .{ .bytes = try std.fmt.allocPrint(gpa, "{{\"v\":1,\"seq\":3,\"prev\":\"{s}\",\"time\":\"2026-12-24T12:00:02.000000000Z\",\"computer\":\"c2\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"gap\"}}", .{h2_hex}), .err = error.Damaged },
        .{ .bytes = try std.fmt.allocPrint(gpa, "{{\"v\":1,\"seq\":3,\"prev\":\"{s}\",\"time\":\"not-a-timestamp\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"gap\"}}", .{h2_hex}), .err = error.Damaged },
        .{ .bytes = try std.fmt.allocPrint(gpa, "{{\"v\":9,\"seq\":3,\"prev\":\"{s}\",\"time\":\"2026-12-24T12:00:02.000000000Z\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"gap\"}}", .{h2_hex}), .err = error.VersionUnsupported },
    };
    defer for (bad_cases) |bc| gpa.free(bc.bytes);

    for (bad_cases) |bc| {
        try testing.expectError(bc.err, c_line.line(arena_line.allocator(), 1, 0, bc.bytes));
        try testing.expectError(bc.err, c_verify.verifyLine(arena_verify.allocator(), bc.bytes));
    }
}

test "Scope.recover rejects a head whose segment does not match where the committed line lives" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();

    var h2_hex: [64]u8 = undefined;
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        try scope.append(t0, "host_reached", .{ .outside_fact = .boundary }, Numbered{ .n = 1 });
        try scope.append(t0 + 1, "host_reached", .{ .outside_fact = .boundary }, Numbered{ .n = 2 });
        try scope.commit();
        const head = scope.head().?;
        try testing.expectEqual(@as(u64, 2), head.seq);
        try testing.expectEqual(@as(u32, 1), head.segment);
        h2_hex = segment.hexOf(&head.hash);
    }

    // Rewrite head with the exact seq and hash of line 2, but claiming segment 2 instead of 1.
    var bad_head_buf: [192]u8 = undefined;
    const bad_head = try std.fmt.bufPrint(&bad_head_buf, "{{\"v\":1,\"seq\":2,\"hash\":\"{s}\",\"segment\":2}}\n", .{&h2_hex});
    try ops.writeFileAtomic("/rec/c1", "head", bad_head);
    try testing.expectError(error.Damaged, Scope.openWithSys(gpa, &ops, "/rec/c1", 1));

    // Contrast: restoring segment 1 recovers cleanly.
    var ok_head_buf: [192]u8 = undefined;
    const ok_head = try std.fmt.bufPrint(&ok_head_buf, "{{\"v\":1,\"seq\":2,\"hash\":\"{s}\",\"segment\":1}}\n", .{&h2_hex});
    try ops.writeFileAtomic("/rec/c1", "head", ok_head);
    var ok_scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer ok_scope.close();
    try testing.expectEqual(@as(u64, 2), ok_scope.head().?.seq);
}

test "Chain.verifyLine rejects malformed is, source, and raw newlines matching downstream readers" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const zero_hex = segment.hexOf(&zero_hash);

    const malformed = [_][]const u8{
        try std.fmt.allocPrint(gpa, "{{\"v\":1,\"seq\":1,\"prev\":\"{s}\",\"time\":\"2026-12-24T12:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"bogus\",\"kind\":\"gap\"}}", .{zero_hex}),
        try std.fmt.allocPrint(gpa, "{{\"v\":1,\"seq\":1,\"prev\":\"{s}\",\"time\":\"2026-12-24T12:00:00.000000000Z\",\"computer\":\"c1\",\"is\":\"fact\",\"kind\":\"gap\"}}", .{zero_hex}),
        try std.fmt.allocPrint(gpa, "{{\"v\":1,\"seq\":1,\"prev\":\"{s}\",\"time\":\"2026-12-24T12:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{{}},\"is\":\"fact\",\"kind\":\"gap\"}}", .{zero_hex}),
        try std.fmt.allocPrint(gpa, "{{\"v\":1,\"seq\":1,\"prev\":\"{s}\",\"time\":\"2026-12-24T12:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\n\"kind\":\"gap\"}}", .{zero_hex}),
    };
    defer for (malformed) |m| gpa.free(m);

    for (malformed) |m| {
        var c_verify = Chain.init(1);
        var c_line = Chain.init(1);
        try testing.expectError(error.Damaged, c_verify.verifyLine(arena.allocator(), m));
        try testing.expectError(error.Damaged, c_line.line(arena.allocator(), 1, 0, m));
    }
}

test "holdsText matches leading-space queries without scanning repeated empty items quadratically" {
    const gpa = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"argv\":[\"\"");
    for (0..4000) |_| try buf.appendSlice(gpa, ",\"\"");
    try buf.appendSlice(gpa, ",\" x\",\"zq\"]}");
    try testing.expect(json.holdsText(buf.items, " x"));
    try testing.expect(json.holdsText(buf.items, " zq"));
    try testing.expect(!json.holdsText(buf.items, " absent"));
}
