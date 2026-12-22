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
pub const counts = @import("counts.zig");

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
pub const is_fact_bit: u8 = 1 << 0;
pub const is_report_bit: u8 = 1 << 1;
pub const all_is: u8 = is_fact_bit | is_report_bit;

pub fn sectionBit(s: Section) u8 {
    return @as(u8, 1) << @backingInt(s);
}

pub fn isBit(is_report: bool) u8 {
    return if (is_report) is_report_bit else is_fact_bit;
}

pub fn sectionOf(is_report: bool, from_engine: bool, kind: []const u8) Section {
    const k = api.StoredKind.of(kind);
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
            .control, .event, .mark, .caller, .keychain_store => .engine,
            .first_seen_host, .lookup, .handshake_failed, .request_refused, .foreign_credential, .secret_swapped => .boundary,
            .placeholder_seen, .request, .reply_refused, .request_body_not_read, .reply_cut, .secret_removed => .boundary,
            .reply, .reply_rewritten, .websocket, .network => .boundary,
            .held, .hold_ended, .yes_spent, .host_reconnected => .boundary,
            .service, .service_call, .header_set, .header_removed => .boundary,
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
        if (bytes.len < segment.header_size) return error.Damaged;
        const h = segment.decodeHeader(bytes[0..segment.header_size]) catch |err| switch (err) {
            error.Damaged => return error.Damaged,
            error.VersionUnsupported => return error.VersionUnsupported,
        };
        if (h.segment != n or h.computer != c.computer or h.first_seq != c.next_seq or !std.mem.eql(u8, &h.prev, &c.prev)) return error.Damaged;
    }

    const Read = struct {
        head: segment.LineHead,
        time_ns: i64,
        kind: KindIndex,
        section: Section,
        is_report: bool,
        is_valid_class: bool,
    };

    /// A line whose time is not one `json.rfc3339` writes, a real instant between 1970 and the
    /// year 2262, is damage like a wrong link: every reader refuses it the same way.
    fn line(c: *Chain, arena: std.mem.Allocator, bytes: []const u8) ChainError!Read {
        const lh = segment.parseLineHead(arena, bytes) catch |err| switch (err) {
            error.Damaged => return error.Damaged,
            error.VersionUnsupported => return error.VersionUnsupported,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const prev_hex = segment.hexOf(&c.prev);
        if (lh.seq != c.next_seq or !std.mem.eql(u8, lh.prev, &prev_hex) or !std.mem.eql(u8, lh.computer, c.name())) {
            return error.Damaged;
        }
        const time_ns = json.parseRfc3339(lh.time) orelse return error.Damaged;
        c.prev = segment.lineHash(bytes);
        c.next_seq += 1;
        c.lines += 1;
        if (lh.source.engine_event) |e| c.last_engine_event = e;
        const is_rep = std.mem.eql(u8, lh.is, "report");
        const is_valid = is_rep or std.mem.eql(u8, lh.is, "fact");
        return .{
            .head = lh,
            .time_ns = time_ns,
            .kind = kindIndex(is_rep, lh.kind),
            .section = sectionOf(is_rep, !is_rep and lh.source_is_engine, lh.kind),
            .is_report = is_rep,
            .is_valid_class = is_valid,
        };
    }
};

/// Options for `Scope.openWithSysOptions`.
pub const OpenOptions = struct {
    /// Flush the parent directory after creating/finding the scope directory. Set to `false` when
    /// opening many sibling scopes under one parent directory and flushing that parent once after.
    flush_parent: bool = true,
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

/// Streams frames sequentially from an open segment fd using a reusable bounded buffer.
const SegmentStream = struct {
    ops: *const sys.Sys,
    fd: sys.Fd,
    buf: *std.ArrayList(u8),
    filled: usize,
    pos: usize,
    eof: bool,
    file_offset: u64,

    const Next = union(enum) {
        line: struct { offset: u64, bytes: []const u8 },
        end,
        torn: u64,
        damaged: u64,
    };

    fn begin(gpa: std.mem.Allocator, ops: *const sys.Sys, fd: sys.Fd, buf: *std.ArrayList(u8)) error{ OutOfMemory, ReadFailed }!SegmentStream {
        const info = ops.fstat(fd) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        const capped: usize = @intCast(@min(info.size, stream_buf_cap));
        const want = @max(segment.header_size + 1, @min(stream_buf_cap, capped + 1));
        if (buf.items.len < want) try buf.resize(gpa, want);
        const read_len = @min(buf.items.len, want);
        const got = ops.readFull(fd, buf.items[0..read_len]) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        return .{
            .ops = ops,
            .fd = fd,
            .buf = buf,
            .filled = got,
            .pos = segment.header_size,
            .eof = got < read_len,
            .file_offset = 0,
        };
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
        const room = self.buf.items[self.filled..];
        const got = self.ops.readFull(self.fd, room) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        self.filled += got;
        if (got < room.len) self.eof = true;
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
        if (api.crc32c(line) != crc) return .{ .damaged = at };
        self.pos += need;
        return .{ .line = .{ .offset = at, .bytes = line } };
    }
};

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
    /// Where the scope's lines are, in order: every line is in exactly one block.
    blocks: std.ArrayList(Block) = .empty,
    /// The buffers a line is made in. With them a line's write allocates nothing: the engine
    /// keeps one for all its scopes, made at its start (`Scratch`). Without them each line is
    /// made in memory taken for it, as a tool or a test that writes a scope does.
    scratch: ?*Scratch = null,
    /// Times the room for one more block could not be made after a line: the next lines go on in
    /// the last block, past `block_size`, and the segment is not closed until there is room.
    blocks_unreserved: u64 = 0,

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
        try scope.recover(segs.items);
        // Room for the next blocks is made at the start, so that no line written allocates.
        try scope.blocks.ensureUnusedCapacity(gpa, blocks_reserve_init);
        return scope;
    }

    pub fn close(self: *Scope) void {
        self.closeFd();
        self.blocks.deinit(self.gpa);
        self.blocks = .empty;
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
        var pbuf: sys.PathBuf = undefined;
        return self.ops.open(try self.segmentPath(&pbuf, n), .read) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
    }

    fn recover(self: *Scope, segments: []const u32) OpenError!void {
        const ops = self.ops;
        const head_file = readHeadFileWithSys(self.gpa, ops, self.dirZ()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged, error.NameTooLong => return error.Damaged,
            error.ReadFailed => return error.ReadFailed,
        };
        if (segments.len == 0) {
            if (head_file != null) return error.Damaged;
            return;
        }
        for (segments, 1..) |n, expected| {
            if (n != expected) return error.Damaged;
        }
        const committed: u64 = if (head_file) |h| h.seq else 0;
        var chain = Chain.init(self.computer);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var stream_buf: std.ArrayList(u8) = .empty;
        defer stream_buf.deinit(self.gpa);
        var last_time_ns: ?i64 = null;
        // Where the segment read last ends: a segment begun after it and never finished is
        // removed, and the next line goes on at this end, never over its header.
        var prev_end: u64 = 0;
        var last_line_segment: u32 = 0;
        // The segment and hash of the line the head names, 0/null when there is no head.
        var committed_segment: u32 = 0;
        var committed_hash: ?[32]u8 = null;
        for (segments, 0..) |n, i| {
            const is_last = i + 1 == segments.len;
            var pbuf: sys.PathBuf = undefined;
            const p = try self.segmentPath(&pbuf, n);
            var header_torn = false;
            var good_end: u64 = segment.header_size;
            var cut_at: ?u64 = null;
            {
                const fd = ops.open(p, .read) catch |err| switch (err) {
                    error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
                    error.NameTooLong => return error.NameTooLong,
                };
                defer ops.close(fd);
                var stream = SegmentStream.begin(self.gpa, ops, fd, &stream_buf) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ReadFailed => return error.ReadFailed,
                };
                // A segment begun and not finished: its header never made it to disk whole, so no
                // line of it was ever committed.
                const hbytes = stream.headerBytes();
                header_torn = stream.filled < segment.header_size or (stream.eof and stream.filled == segment.header_size and headerDamaged(hbytes));
                if (!header_torn) {
                    chain.header(n, hbytes) catch |err| switch (err) {
                        error.Damaged => return error.Damaged,
                        error.VersionUnsupported => return error.VersionUnsupported,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    cut_at = walk: while (true) {
                        _ = arena.reset(.retain_capacity);
                        const next = stream.next(self.gpa) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.ReadFailed => return error.ReadFailed,
                        };
                        switch (next) {
                            .line => |l| {
                                const prev = chain.prev;
                                try self.blocks.ensureUnusedCapacity(self.gpa, 1);
                                const read = chain.line(arena.allocator(), l.bytes) catch |err| switch (err) {
                                    // A whole frame whose checksum holds was written whole: a wrong
                                    // number or link in it is damage, never a write cut short.
                                    error.Damaged => return error.Damaged,
                                    error.VersionUnsupported => return error.VersionUnsupported,
                                    error.OutOfMemory => return error.OutOfMemory,
                                };
                                last_time_ns = read.time_ns;
                                self.noteLine(n, l.offset, segment.frame_header_size + l.bytes.len, prev, read.head.seq, read.time_ns, read.kind, read.section, read.is_report);
                                good_end = l.offset + segment.frame_header_size + l.bytes.len;
                                last_line_segment = n;
                                if (chain.lines == committed) {
                                    committed_segment = n;
                                    committed_hash = chain.prev;
                                }
                            },
                            .end => break :walk null,
                            // A frame that does not read is where the cut goes, whatever bytes follow it:
                            // nothing was flushed between the lines written after the head, so a stop
                            // can leave any part of them, in any order. At or before the head it is
                            // damage, below.
                            .torn, .damaged => |at| break :walk at,
                        }
                    };
                }
            }
            if (header_torn) {
                if (!is_last or chain.lines < committed) return error.Damaged;
                try ops.unlink(p);
                var dbuf: sys.PathBuf = undefined;
                try ops.flushDir(try sys.pathZ(&dbuf, "{s}", .{self.dirZ()}));
                self.segment = n - 1;
                self.size = prev_end;
                break;
            }
            if (cut_at) |at| {
                // Only the last segment can end in a write cut short, and only after the head.
                if (!is_last or chain.lines < committed) return error.Damaged;
                const fd = ops.open(p, .read_write_create) catch |err| switch (err) {
                    error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
                };
                defer ops.close(fd);
                std.debug.assert(at >= good_end);
                try ops.truncate(fd, good_end);
                try ops.flush(fd);
            }
            prev_end = good_end;
            self.segment = n;
            self.size = good_end;
        }
        // The head names a line the segments must hold, with the same hash.
        if (chain.lines < committed) return error.Damaged;
        if (head_file) |h| {
            const ch = committed_hash orelse return error.Damaged;
            if (!std.mem.eql(u8, &ch, &h.hash)) return error.Damaged;
        }
        self.next_seq = chain.next_seq;
        self.prev = chain.prev;
        self.head_segment = last_line_segment;
        self.last_engine_event = chain.last_engine_event;
        self.last_time_ns = last_time_ns;
        // Lines past the head, or a segment begun after the head's, were written by a run that
        // stopped before its next head: a flush of theirs may have failed and dropped them, the
        // segment's bytes or its entry (`fail_dropping`), while the system's cache still shows
        // them, and no later flush would make them durable. The last segment is written again
        // whole, under a new entry, and flushed with the scope's directory before a head names a
        // line of it. Segments before it were flushed whole, with their entries, before the next
        // one was begun.
        if (self.segment > 0 and (chain.lines > committed or self.segment > committed_segment)) {
            try self.rewriteSegment(self.segment);
        }
        // Lines kept past the head were never acknowledged: they are flushed and named in the
        // head before anything is served from them.
        if (chain.lines > committed) {
            if (self.head_segment > 0 and self.head_segment != self.segment) {
                var hbuf: sys.PathBuf = undefined;
                const hfd = ops.open(try self.segmentPath(&hbuf, self.head_segment), .read_write_create) catch |err| switch (err) {
                    error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
                };
                defer ops.close(hfd);
                try ops.flush(hfd);
            }
            self.dirty = true;
            try self.openSegment();
            self.commit() catch |err| switch (err) {
                error.WriteFailed, error.LineTooLong => return error.WriteFailed,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
    }

    /// Writes segment `n` again, its bytes up to `size`, beside it, flushed, renamed over it, and
    /// the scope's directory flushed.
    fn rewriteSegment(self: *Scope, n: u32) OpenError!void {
        const ops = self.ops;
        var pbuf: sys.PathBuf = undefined;
        const p = try self.segmentPath(&pbuf, n);
        const bytes = ops.readFileAlloc(self.gpa, p, std.math.maxInt(u32)) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.ReadFailed, error.TooLarge, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer self.gpa.free(bytes);
        if (bytes.len < self.size) return error.ReadFailed;
        var name_buf: [32]u8 = undefined;
        ops.writeFileAtomic(self.dirZ(), segment.segmentName(&name_buf, n), bytes[0..@intCast(self.size)]) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
    }

    fn openSegment(self: *Scope) error{ WriteFailed, NameTooLong }!void {
        if (self.fd >= 0 or self.segment == 0) return;
        var pbuf: sys.PathBuf = undefined;
        self.fd = self.ops.open(try self.segmentPath(&pbuf, self.segment), .read_write_create) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
        };
    }

    fn beginSegment(self: *Scope) AppendError!void {
        const ops = self.ops;
        if (self.fd >= 0) {
            try ops.flush(self.fd);
            self.closeFd();
        }
        const n = std.math.add(u32, self.segment, 1) catch |err| switch (err) {
            error.Overflow => return error.WriteFailed,
        };
        var pbuf: sys.PathBuf = undefined;
        const p = self.segmentPath(&pbuf, n) catch |err| switch (err) {
            error.NameTooLong => return error.WriteFailed,
        };
        const fd = ops.open(p, .create_exclusive) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
        };
        errdefer ops.close(fd);
        var header: [segment.header_size]u8 = undefined;
        segment.encodeHeader(.{ .computer = self.computer, .segment = n, .first_seq = self.next_seq, .prev = self.prev }, &header);
        try ops.pwriteAll(fd, &header, 0);
        try ops.flush(fd);
        try ops.flushDir(self.dirZ());
        self.fd = fd;
        self.segment = n;
        self.size = segment.header_size;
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
        const is = source.is();
        const is_rep = isReport(is);
        const from_engine = switch (source) {
            .engine_event => true,
            .outside_fact, .inside_report => false,
        };
        const kind_idx = kindIndex(is_rep, kind);
        const sec = sectionOf(is_rep, from_engine, kind);
        if (self.scratch) |sc| {
            sc.reset();
            var w: std.Io.Writer = .fixed(sc.line[segment.frame_header_size..]);
            defer sc.wipe(segment.frame_header_size + w.end);
            var jw: json.Stringify = .{ .writer = &w };
            // A line that does not fit in the buffer, or whose filtered text does not fit in
            // the scratch, is longer than a line may be.
            writeLine(&jw, self, time_ns, is, kind, source, fields) catch |err| switch (err) {
                error.WriteFailed => return error.LineTooLong,
            };
            const line_len = w.end;
            if (line_len > segment.line_size_max) return error.LineTooLong;
            segment.encodeFrameHeader(sc.line[segment.frame_header_size..][0..line_len], sc.line[0..segment.frame_header_size]);
            try self.appendFramed(sc.line[0 .. segment.frame_header_size + line_len], @max(time_ns, 0), kind_idx, sec, is_rep);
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
            writeLine(&jw, self, time_ns, is, kind, source, fields) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
            };
            const frame = aw.written();
            const line = frame[segment.frame_header_size..];
            if (line.len > segment.line_size_max) return error.LineTooLong;
            segment.encodeFrameHeader(line, frame[0..segment.frame_header_size]);
            try self.appendFramed(frame, @max(time_ns, 0), kind_idx, sec, is_rep);
        }
        // The time as the line holds it: `json.rfc3339` writes one before 1970 as 1970.
        self.last_time_ns = @max(time_ns, 0);
        switch (source) {
            .engine_event => |e| self.last_engine_event = e.seq,
            .outside_fact, .inside_report => {},
        }
    }

    /// Writes one line's complete frame (8-byte frame header + line bytes) in a single syscall.
    /// It allocates nothing: room for more blocks is reserved after a line, never before it.
    fn appendFramed(self: *Scope, frame: []const u8, time_ns: i64, kind: KindIndex, section: Section, is_report: bool) AppendError!void {
        const line = frame[segment.frame_header_size..];
        const frame_len = frame.len;
        const room = self.blocks.capacity > self.blocks.items.len;
        const full = self.size > segment.header_size and self.size + frame_len > self.segment_size_max;
        if (self.segment == 0 or (full and room)) {
            // The first segment's first line always has room: it is made when the scope opens.
            std.debug.assert(room);
            try self.beginSegment();
        } else {
            self.openSegment() catch |err| switch (err) {
                error.WriteFailed, error.NameTooLong => return error.WriteFailed,
            };
        }
        try self.ops.pwriteAll(self.fd, frame, self.size);
        self.noteLine(self.segment, self.size, frame_len, self.prev, self.next_seq, time_ns, kind, section, is_report);
        self.size += frame_len;
        self.prev = segment.lineHash(line);
        self.head_segment = self.segment;
        self.next_seq += 1;
        self.dirty = true;
        self.reserveBlocks();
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

    /// Flushes the lines appended since the last commit, then writes the scope's `head`.
    pub fn commit(self: *Scope) AppendError!void {
        if (!self.dirty) return;
        self.openSegment() catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => return error.WriteFailed,
        };
        try self.ops.flush(self.fd);
        const h = self.head().?;
        var buf: [160]u8 = undefined;
        const hex = segment.hexOf(&h.hash);
        const text = std.fmt.bufPrint(&buf, "{{\"v\":1,\"seq\":{d},\"hash\":\"{s}\",\"segment\":{d}}}\n", .{ h.seq, &hex, h.segment }) catch |err| switch (err) {
            error.NoSpaceLeft => return error.WriteFailed,
        };
        self.ops.writeFileAtomic(self.dirZ(), "head", text) catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => return error.WriteFailed,
        };
        self.dirty = false;
    }

    /// The scope's last line, or null before its first.
    pub fn head(self: *const Scope) ?Head {
        if (self.next_seq == 1) return null;
        return .{ .seq = self.next_seq - 1, .hash = self.prev, .segment = self.head_segment };
    }

    /// Notes where line `seq` is: in the last block, when it follows that block's last line in
    /// the same segment and the block is not full, or else first in a block of its own. Room for
    /// one block more is made before.
    fn noteLine(self: *Scope, n: u32, offset: u64, frame_len: u64, prev: [32]u8, seq: u64, time_ns: i64, kind: KindIndex, section: Section, is_report: bool) void {
        const bit = kindBit(kind);
        const sbit = sectionBit(section);
        const ibit = isBit(is_report);
        const fbit: u8 = if (frame_len > segment.frame_header_size + 65536) block_has_long_line else 0;
        if (self.blocks.items.len > 0) {
            const last = &self.blocks.items[self.blocks.items.len - 1];
            const room = self.blocks.capacity > self.blocks.items.len;
            if (last.segment == n and (last.len < block_size or !room)) {
                std.debug.assert(last.offset + last.len == offset);
                std.debug.assert(last.seq + last.lines == seq);
                last.len += frame_len;
                last.lines += 1;
                last.min_time_ns = @min(last.min_time_ns, time_ns);
                last.max_time_ns = @max(last.max_time_ns, time_ns);
                last.kinds |= bit;
                last.sections |= sbit;
                last.is_mask |= ibit;
                last.flags |= fbit;
                return;
            }
        }
        self.blocks.appendAssumeCapacity(.{
            .seq = seq,
            .lines = 1,
            .segment = n,
            .offset = offset,
            .len = frame_len,
            .prev = prev,
            .min_time_ns = time_ns,
            .max_time_ns = time_ns,
            .kinds = bit,
            .sections = sbit,
            .is_mask = ibit,
            .flags = fbit,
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

    /// `walk`, optionally reusing a caller-owned `SegmentFd` and/or 1-block verified `BlockCache`.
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
        var local_buf: std.ArrayList(u8) = .empty;
        defer local_buf.deinit(gpa);
        var local_lines: std.ArrayList(Line) = .empty;
        defer local_lines.deinit(gpa);
        var local_arena: std.heap.ArenaAllocator = .init(gpa);
        defer local_arena.deinit();
        var local_seg_fd: SegmentFd = .{};
        defer local_seg_fd.close();
        const seg_fd = seg_fd_opt orelse &local_seg_fd;
        var i = self.blockOf(from);
        while (i < blocks.len) : (i += 1) {
            const b = &blocks[i];
            if (!filter.mayHold(b)) continue;
            const fd = try seg_fd.ensure(self, b.segment);
            const expected_after = self.hashAfter(i);
            const verified_lines: []const Line = blk: {
                if (cache_opt) |cache| {
                    if (cache.matches(self, b, expected_after)) {
                        try cache.check_buf.resize(gpa, @intCast(b.len));
                        const got = self.ops.preadFull(fd, cache.check_buf.items, b.offset) catch |err| switch (err) {
                            error.ReadFailed => return error.ReadFailed,
                        };
                        if (got != cache.check_buf.items.len) return error.Damaged;
                        if (std.mem.eql(u8, cache.check_buf.items, cache.bytes.items)) {
                            break :blk cache.lines.items;
                        }
                        // Disk bytes changed: invalidate cache and run full verification to return Damaged.
                        cache.valid = false;
                    }
                    cache.valid = false;
                    try cache.bytes.resize(gpa, @intCast(b.len));
                    const got = self.ops.preadFull(fd, cache.bytes.items, b.offset) catch |err| switch (err) {
                        error.ReadFailed => return error.ReadFailed,
                    };
                    if (got != cache.bytes.items.len) return error.Damaged;
                    if (cache.arena == null) cache.arena = .init(gpa);
                    const carena = &cache.arena.?;
                    _ = carena.reset(.retain_capacity);
                    try self.verifyBlock(gpa, carena.allocator(), b, expected_after, cache.bytes.items, &cache.lines);
                    @memcpy(cache.dir[0..self.dir_len], self.dir[0..self.dir_len]);
                    cache.dir_len = self.dir_len;
                    cache.computer = self.computer;
                    cache.segment = b.segment;
                    cache.offset = b.offset;
                    cache.len = b.len;
                    cache.prev = b.prev;
                    cache.hash_after = expected_after;
                    cache.valid = true;
                    break :blk cache.lines.items;
                }
                try local_buf.resize(gpa, @intCast(b.len));
                const got = self.ops.preadFull(fd, local_buf.items, b.offset) catch |err| switch (err) {
                    error.ReadFailed => return error.ReadFailed,
                };
                if (got != local_buf.items.len) return error.Damaged;
                _ = local_arena.reset(.retain_capacity);
                try self.verifyBlock(gpa, local_arena.allocator(), b, expected_after, local_buf.items, &local_lines);
                break :blk local_lines.items;
            };
            var last_match: usize = verified_lines.len;
            var j = verified_lines.len;
            while (j > 0) {
                j -= 1;
                const cand = &verified_lines[j];
                if (cand.at.seq >= from and filter.lets(cand)) {
                    last_match = j;
                    break;
                }
            }
            if (last_match == verified_lines.len) continue;
            for (verified_lines[0 .. last_match + 1], 0..) |*line, li| {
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
                    const read = chain.line(arena, l.bytes) catch |err| switch (err) {
                        error.Damaged => return error.Damaged,
                        error.VersionUnsupported => return error.VersionUnsupported,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    out_lines.appendAssumeCapacity(.{
                        .at = .{ .seq = read.head.seq, .segment = b.segment, .offset = b.offset + l.offset, .len = @intCast(l.bytes.len), .hash = chain.prev },
                        .time_ns = read.time_ns,
                        .kind = read.kind,
                        .section = read.section,
                        .is_report = read.is_report,
                        .is_valid_class = read.is_valid_class,
                        .clean_json = read.head.clean_json,
                        .counted = read.head.counted,
                        .kind_name = read.head.kind,
                        .block_end_seq = b.seq + b.lines - 1,
                        .bytes = l.bytes,
                    });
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
        const got = self.ops.preadFull(fd, bytes, at.offset) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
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
        const is_mask: u8 = if (q.is) |want| switch (want) {
            .fact => is_fact_bit,
            .report => is_report_bit,
        } else all_is;
        try self.walkWith(gpa, from, .{ .since_ns = q.since_ns, .until_ns = q.until_ns, .kinds = kindsOf(q), .is_mask = is_mask }, null, cache, &pager, Pager.take);
        return pager.page;
    }

    /// `verify` of the scope's files, which must also end at the line this writer last wrote:
    /// lines taken away whole, with the `head` file, still show against it.
    pub fn verify(self: *const Scope) ReadError!Report {
        var report = try verifyWithSys(self.gpa, self.ops, self.dirZ(), self.computer);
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
    /// Whether its lines include facts (`is_fact_bit`) and/or reports (`is_report_bit`).
    is_mask: u8 = all_is,
    /// Per-block flags (`block_has_long_line`), packed in the remaining trailing padding byte.
    flags: u8 = 0,
};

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
    clean_json: bool = false,
    /// As `segment.LineHead.counted`.
    counted: ?segment.Counted = null,
    kind_name: []const u8 = "",
    /// True on the last line of this block handed to a `walk` visitor.
    block_end: bool = false,
    /// Last `seq` contained in the block that holds this line.
    block_end_seq: u64 = 0,
    bytes: []const u8,
};

/// The lines a walk hands out: in a span of time, and of some kinds, sections, or fact/report class.
pub const Filter = struct {
    since_ns: ?i64 = null,
    until_ns: ?i64 = null,
    /// A bit of `KindIndex` for each kind let through.
    kinds: u8 = all_kinds,
    /// A bit of `Section` for each receipt section let through.
    sections: u8 = all_sections,
    /// `is_fact_bit` and/or `is_report_bit`.
    is_mask: u8 = all_is,
    /// When true, never skip a block/line exceeding 64 KiB (used by panel folds for exact `skipped` counts).
    keep_long_lines: bool = false,

    fn lets(f: Filter, l: *const Line) bool {
        if (f.since_ns) |since| if (l.time_ns < since) return false;
        if (f.until_ns) |until| if (l.time_ns >= until) return false;
        if (f.keep_long_lines and l.bytes.len > 65536) return true;
        if (f.kinds & kindBit(l.kind) == 0) return false;
        if (f.sections & sectionBit(l.section) == 0) return false;
        return f.is_mask & isBit(l.is_report) != 0;
    }

    /// Whether a line of `b` may be let through: a block of none of the kinds/sections, or whose
    /// times all fall outside the span, holds none.
    fn mayHold(f: Filter, b: *const Block) bool {
        if (f.since_ns) |since| if (b.max_time_ns < since) return false;
        if (f.until_ns) |until| if (b.min_time_ns >= until) return false;
        if (f.keep_long_lines and (b.flags & block_has_long_line) != 0) return true;
        if (f.kinds & b.kinds == 0) return false;
        if (f.sections & b.sections == 0) return false;
        if (f.is_mask & b.is_mask == 0) return false;
        return true;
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
fn flushNewDir(ops: *const sys.Sys, parent: [:0]const u8, p: [:0]const u8, made: bool) error{WriteFailed}!void {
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

fn writeLine(jw: *json.Stringify, scope: *const Scope, time_ns: i64, is: Is, kind: []const u8, source: Source, fields: anytype) json.Error!void {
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
    try jw.write(@tagName(is));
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
    for (segments, 1..) |n, expected| {
        report.segments += 1;
        if (n != expected) return fail(&report, .damaged, n, 0);
        const fd = try openSegmentForRead(ops, dir, n);
        defer ops.close(fd);
        var stream = try SegmentStream.begin(gpa, ops, fd, &stream_buf);
        const hbytes = stream.headerBytes();
        if (stream.filled < segment.header_size) return fail(&report, if (n == segments.len) .torn_tail else .damaged, n, 0);
        chain.header(n, hbytes) catch |err| switch (err) {
            error.Damaged => return fail(&report, .damaged, n, 0),
            error.VersionUnsupported => return fail(&report, .version_unsupported, n, 0),
            error.OutOfMemory => return error.OutOfMemory,
        };
        while (true) {
            _ = arena.reset(.retain_capacity);
            switch (try stream.next(gpa)) {
                .line => |l| {
                    const read = chain.line(arena.allocator(), l.bytes) catch |err| switch (err) {
                        error.Damaged => return fail(&report, .damaged, n, l.offset),
                        error.VersionUnsupported => return fail(&report, .version_unsupported, n, l.offset),
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    report.lines += 1;
                    report.head = .{ .seq = read.head.seq, .hash = chain.prev, .segment = n };
                },
                .end => break,
                .torn => |at| {
                    // A tail cut short is only after the line the head names, in the last
                    // segment: one before it took lines that were committed.
                    const before_head = if (head_file) |hf| report.lines < hf.seq else false;
                    return fail(&report, if (n == segments.len and !before_head) .torn_tail else .damaged, n, at);
                },
                .damaged => |at| return fail(&report, .damaged, n, at),
            }
        }
    }
    // The last line is the one the head names, in the segment it names: lines cut from the
    // end, lines added past it, or another chain in their place all show against it.
    if (head_file) |hf| {
        if (!matchesHead(report.head, hf)) return fail(&report, .damaged, @intCast(segments.len), 0);
    }
    return report;
}

fn openSegmentForRead(ops: *const sys.Sys, dir: [:0]const u8, n: u32) ReadError!sys.Fd {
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
    /// Whether the last line must be the one the scope's head names. Only recovery, which finds
    /// lines past the head on purpose, reads without it.
    check_head: bool = true,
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
    /// True when every line appended to the page passed `segment.parseLineHead`'s canonical flat
    /// JSON validator (no escapes, unique keys, depth <= 2, valid envelope & checkpoint).
    all_clean_json: bool = true,
};

pub const QueryError = ReadError || error{ Damaged, VersionUnsupported };

/// Appends the lines of a scope that match `q` to `out`, each as it is stored, then a newline.
/// Every line read is checked against the chain, so a damaged record is refused, never handed
/// out in part as if whole. A scope whose directory is not there is `Damaged`.
pub fn query(gpa: std.mem.Allocator, dir: [:0]const u8, computer: u64, q: Query, out: *std.ArrayList(u8)) QueryError!Page {
    return queryWithSys(gpa, &sys.real, dir, computer, q, out);
}

/// `query`, on the machine `ops`.
pub fn queryWithSys(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, computer: u64, q: Query, out: *std.ArrayList(u8)) QueryError!Page {
    const head_file = if (q.check_head) readHeadFileWithSys(gpa, ops, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
        error.Damaged, error.NameTooLong => return error.Damaged,
    } else null;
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
        var stream = try SegmentStream.begin(gpa, ops, fd, &stream_buf);
        const hbytes = stream.headerBytes();
        // A segment being begun has no header yet, and no line.
        if (stream.filled < segment.header_size and n == segments.len) break;
        chain.header(n, hbytes) catch |err| switch (err) {
            error.Damaged => return error.Damaged,
            error.VersionUnsupported => return error.VersionUnsupported,
            error.OutOfMemory => return error.OutOfMemory,
        };
        while (true) {
            _ = arena.reset(.retain_capacity);
            switch (try stream.next(gpa)) {
                .line => |l| {
                    const read = chain.line(arena.allocator(), l.bytes) catch |err| switch (err) {
                        error.Damaged => return error.Damaged,
                        error.VersionUnsupported => return error.VersionUnsupported,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    const lh = read.head;
                    last = .{ .seq = lh.seq, .hash = chain.prev, .segment = n };
                    if (page_full) continue;
                    if (q.after_seq) |a| if (lh.seq <= a) continue;
                    const t = read.time_ns;
                    if (q.since_ns) |since| if (t < since) continue;
                    if (q.until_ns) |until| if (t >= until) continue;
                    const is_report = read.is_report;
                    if (q.is) |want| switch (want) {
                        .fact => if (is_report) continue,
                        .report => if (!is_report) continue,
                    };
                    if (q.kinds) |mask| {
                        const bit: u64 = @as(u64, 1) << @backingInt(read.kind);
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
                    if (!lh.clean_json) page.all_clean_json = false;
                    used += l.bytes.len + 1;
                    page.lines += 1;
                    last_seq = lh.seq;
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
    comptime Worker: type,
    total_tasks: usize,
    ctx: anytype,
    cpus: usize,
    spawn_workers: @import("recorder_test.zig").ParallelSpawn,
) !struct { runs: u64, fail: ?Worker } {
    const workers_max = 16;
    const n_workers = @min(workers_max, @min(@max(total_tasks, 1), @max(cpus, 1)));
    const Ctx = @TypeOf(ctx);
    const State = struct {
        states: [workers_max]Worker = @splat(.{}),
        ctx: Ctx,
        task_count: usize,
        next: std.atomic.Value(usize) = .init(0),
        stop: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),

        fn step(raw: *anyopaque, i: usize) void {
            const st: *@This() = @ptrCast(@alignCast(raw));
            const w = &st.states[i];
            var pool = @import("recorder_test.zig").PoolAllocator.init(w.dbg.allocator());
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
    try spawn_workers(n_workers, &st, State.step);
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

        fn step(self: *@This(), alloc: std.mem.Allocator, _: *@import("recorder_test.zig").PoolAllocator, calls_n: u64, idx: usize) !void {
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
    const res = try runFaultWorkers(Worker, total_tasks, total, std.Thread.getCpuCount() catch 4, struct {
        fn spawn(n: usize, c: *anyopaque, s: @import("recorder_test.zig").WorkerStep) !void {
            var threads: [16]std.Thread = undefined;
            var spawned: usize = 0;
            defer for (0..spawned) |i| threads[i].join();
            for (0..n) |i| {
                threads[i] = try std.Thread.spawn(.{}, struct {
                    fn call(step_fn: @import("recorder_test.zig").WorkerStep, p: *anyopaque, idx: usize) void {
                        step_fn(p, idx);
                    }
                }.call, .{ s, c, i });
                spawned += 1;
            }
        }
    }.spawn);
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

        fn step(self: *@This(), alloc: std.mem.Allocator, _: *@import("recorder_test.zig").PoolAllocator, _: void, idx: usize) !void {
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
    const res = try runFaultWorkers(Worker, total_tasks, {}, std.Thread.getCpuCount() catch 4, struct {
        fn spawn(n: usize, c: *anyopaque, s: @import("recorder_test.zig").WorkerStep) !void {
            var threads: [16]std.Thread = undefined;
            var spawned: usize = 0;
            defer for (0..spawned) |i| threads[i].join();
            for (0..n) |i| {
                threads[i] = try std.Thread.spawn(.{}, struct {
                    fn call(step_fn: @import("recorder_test.zig").WorkerStep, p: *anyopaque, idx: usize) void {
                        step_fn(p, idx);
                    }
                }.call, .{ s, c, i });
                spawned += 1;
            }
        }
    }.spawn);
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

test "zeros past the head are a tail cut short, and zeros at or before it are damage" {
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
        try testing.expectError(error.Damaged, Scope.openWithSys(gpa, &ops, "/rec/c1", 1));
        try testing.expectEqualSlices(u8, bytes, sim.contents(seg).?);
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
    const spawn = struct {
        fn f(n: usize, c: *anyopaque, s: @import("recorder_test.zig").WorkerStep) !void {
            var threads: [16]std.Thread = undefined;
            var spawned: usize = 0;
            defer for (0..spawned) |i| threads[i].join();
            for (0..n) |i| {
                threads[i] = try std.Thread.spawn(.{}, struct {
                    fn call(step_fn: @import("recorder_test.zig").WorkerStep, p: *anyopaque, idx: usize) void {
                        step_fn(p, idx);
                    }
                }.call, .{ s, c, i });
                spawned += 1;
            }
        }
    }.f;
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        // Segments of 200 KiB, of several blocks each.
        scope.segment_size_max = 200 << 10;
        try writePadded(&scope, 1, 1500, r, null);
        try @import("recorder_test.zig").expectSameReadsParallel(&ops, &scope, r, t0, std.Thread.getCpuCount() catch 4, spawn);
        try writePadded(&scope, 1501, 3000, r, null);
        try @import("recorder_test.zig").expectSameReadsParallel(&ops, &scope, r, t0, std.Thread.getCpuCount() catch 4, spawn);
        try testing.expect(scope.segment > 2 and scope.blocks.items.len > scope.segment);
    }
    // Started again: the blocks are made from the files.
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try @import("recorder_test.zig").expectSameReadsParallel(&ops, &scope, r, t0, std.Thread.getCpuCount() catch 4, spawn);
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
        const spawn_a = struct {
            fn f(n: usize, c: *anyopaque, s: @import("recorder_test.zig").WorkerStep) !void {
                var threads: [16]std.Thread = undefined;
                var spawned: usize = 0;
                defer for (0..spawned) |i| threads[i].join();
                for (0..n) |i| {
                    threads[i] = try std.Thread.spawn(.{}, struct {
                        fn call(step_fn: @import("recorder_test.zig").WorkerStep, p: *anyopaque, idx: usize) void {
                            step_fn(p, idx);
                        }
                    }.call, .{ s, c, i });
                    spawned += 1;
                }
            }
        }.f;
        try @import("recorder_test.zig").expectSameReadsParallel(&ops, &scope, r, t0, std.Thread.getCpuCount() catch 4, spawn_a);
    }
    // Started again: the blocks made from the files are the blocks written.
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try expectBlocksWhole(&scope);
    try @import("recorder_test.zig").expectSameReadsParallel(&ops, &scope, r, t0, std.Thread.getCpuCount() catch 4, struct {
        fn f(n: usize, c: *anyopaque, s: @import("recorder_test.zig").WorkerStep) !void {
            var threads: [16]std.Thread = undefined;
            var spawned: usize = 0;
            defer for (0..spawned) |i| threads[i].join();
            for (0..n) |i| {
                threads[i] = try std.Thread.spawn(.{}, struct {
                    fn call(step_fn: @import("recorder_test.zig").WorkerStep, p: *anyopaque, idx: usize) void {
                        step_fn(p, idx);
                    }
                }.call, .{ s, c, i });
                spawned += 1;
            }
        }
    }.f);
    try sim.expectNoLeaks();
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

        fn step(self: *@This(), gpa: std.mem.Allocator, pool: *@import("recorder_test.zig").PoolAllocator, _: void, idx: usize) !void {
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
    const res = try runFaultWorkers(Worker, total_tasks, {}, std.Thread.getCpuCount() catch 4, struct {
        fn spawn(n: usize, c: *anyopaque, s: @import("recorder_test.zig").WorkerStep) !void {
            var threads: [16]std.Thread = undefined;
            var spawned: usize = 0;
            defer for (0..spawned) |i| threads[i].join();
            for (0..n) |i| {
                threads[i] = try std.Thread.spawn(.{}, struct {
                    fn call(step_fn: @import("recorder_test.zig").WorkerStep, p: *anyopaque, idx: usize) void {
                        step_fn(p, idx);
                    }
                }.call, .{ s, c, i });
                spawned += 1;
            }
        }
    }.spawn);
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

/// The reference of how a stored line is sorted, written out name by name: what
/// `api.StoredKind` must agree with on every name.
const KindModel = struct {
    const facts = [_][]const u8{
        "model_call", "tool_call",       "file_change",           "host_reached",   "control",
        "mark",       "keychain_store",  "first_seen_host",       "lookup",         "handshake_failed",
        "caller",     "request_refused", "foreign_credential",    "secret_swapped", "placeholder_seen",
        "request",    "reply_refused",   "request_body_not_read", "reply_cut",      "secret_removed",
        "reply",      "reply_rewritten", "websocket",             "network",        "held",
        "hold_ended", "yes_spent",       "host_reconnected",      "service",        "service_call",
        "header_set", "header_removed",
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
