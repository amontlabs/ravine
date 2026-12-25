//! The bridge from the report rings and the journal's observer to the matcher, on slots written
//! byte for byte as Ravine's kernel writes `struct ravine_rec` and `struct ravine_piece`
//! (`vm/kernel/patches/0001` to `0007`) and read by the real `ring_drain.Reader`.

const std = @import("std");
const daemon = @import("helper_daemon");
const matcher = @import("matcher");
const storage = @import("storage");
const rm = @import("ring_matcher.zig");

const ring_drain = daemon.ring_drain;
const types = matcher.types;
const testing = std.testing;
const gpa = testing.allocator;

const proc = 0;
const file = 1;
/// The root disk's block devices: the filesystem's (7) and the whole disk's.
const root_devs = [_]u32{ 7, 0x0fe0_0001 };

/// One record as the kernel fills `struct ravine_rec`, before it is put in a slot.
const Rec = struct {
    kind: u16,
    flags: u16 = 0,
    drops: u32 = 0,
    ts: u64 = 0,
    pid: u32 = 0,
    pser: u32 = 0,
    ino: u64 = 0,
    gen: u32 = 0,
    tid: u32 = 0,
    dev: u32 = 0,
    aux32: u32 = 0,
    aux: u64 = 0,
    text: []const u8 = "",
};

fn kind(k: ring_drain.Kind) u16 {
    return @backingInt(k);
}

/// The region of Ravine's kernel, with a ring of 64 slots for processes and 128 for files, and the
/// kernel's side of it: reservations, slots, pieces and the head word.
const Kernel = struct {
    buf: []align(8) u8,
    seq: [2]u32 = .{ 0, 0 },
    /// The host generation the kernel's reservations see: the head word's top byte.
    generation: u8 = 0,

    const n0 = 64;
    const n1 = 128;

    fn init() error{OutOfMemory}!Kernel {
        const buf = try gpa.alignedAlloc(u8, .@"8", ring_drain.data_off_min + (n0 + n1) * ring_drain.rec_size);
        @memset(buf, 0);
        wr(u64, buf, 0, ring_drain.magic);
        wr(u32, buf, 8, ring_drain.version);
        wr(u32, buf, 12, ring_drain.rec_size);
        wr(u32, buf, 16, ring_drain.rings);
        wr(u64, buf, 56, ring_drain.data_off_min);
        wr(u64, buf, 64, ring_drain.data_off_min + n0 * ring_drain.rec_size);
        wr(u64, buf, 72, n0);
        wr(u64, buf, 80, n1);
        return .{ .buf = buf };
    }

    fn deinit(k: *Kernel) void {
        gpa.free(k.buf);
    }

    fn region(k: *Kernel) ring_drain.Region {
        return k.buf;
    }

    fn headAt(ring: usize) usize {
        return ring_drain.ring_ctl_off + ring * ring_drain.ring_ctl_size + ring_drain.head_off;
    }

    /// Reserves a record and its pieces, writes them, and commits them, as `ravine_emit_text`.
    fn emit(k: *Kernel, ring: usize, r: Rec) void {
        // The host's generation, as `bumpGeneration` left it in the head word.
        k.generation = @intCast(rd(u64, k.buf, headAt(ring)) >> 56);
        const n: u32 = @intCast((r.text.len + ring_drain.piece_bytes - 1) / ring_drain.piece_bytes);
        const seq = k.seq[ring];
        var rec: [ring_drain.rec_size]u8 = @splat(0);
        wr(u16, &rec, 8, r.kind);
        wr(u16, &rec, 10, r.flags | @as(u16, @intCast(n << 8)));
        wr(u32, &rec, 12, r.drops | (@as(u32, k.generation) << 24));
        wr(u64, &rec, 16, r.ts);
        wr(u32, &rec, 24, r.pid);
        wr(u32, &rec, 28, r.pser);
        wr(u64, &rec, 32, r.ino);
        wr(u32, &rec, 40, r.gen);
        wr(u32, &rec, 44, r.tid);
        wr(u32, &rec, 48, r.dev);
        wr(u32, &rec, 52, r.aux32);
        wr(u64, &rec, 56, r.aux);
        k.put(ring, seq, &rec);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            var piece: [ring_drain.rec_size]u8 = @splat(0);
            const take = @min(ring_drain.piece_bytes, r.text.len - i * ring_drain.piece_bytes);
            wr(u16, &piece, 8, ring_drain.piece_kind);
            wr(u16, &piece, 10, @as(u16, @intCast(i)) | (@as(u16, @intCast(take)) << 8));
            @memcpy(piece[16..][0..take], r.text[i * ring_drain.piece_bytes ..][0..take]);
            k.put(ring, seq + 1 + i, &piece);
        }
        k.seq[ring] = seq + n + 1;
        wr(u64, k.buf, headAt(ring), @as(u64, k.seq[ring]) | (@as(u64, k.generation) << 56));
    }

    fn put(k: *Kernel, ring: usize, seq: u32, rec: *[ring_drain.rec_size]u8) void {
        wr(u64, rec, 0, @as(u64, seq) + 1);
        const nslots: u32 = if (ring == proc) n0 else n1;
        const off = rd(u64, k.buf, 56 + 8 * ring) + (seq % nslots) * ring_drain.rec_size;
        @memcpy(k.buf[@intCast(off)..][0..ring_drain.rec_size], rec);
    }
};

fn rd(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

fn wr(comptime T: type, bytes: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], v, .little);
}

/// A 32-bit field holding an IPv4 address as the kernel copies `__be32`: its bytes in memory are
/// the address in order.
fn be32(a: u8, b: u8, c: u8, d: u8) u32 {
    return std.mem.readInt(u32, &[4]u8{ a, b, c, d }, .little);
}

/// The matcher's form of an IPv4 address, as its own tests write it.
fn ip4(a: u8, b: u8, c: u8, d: u8) u128 {
    return 0xffff_0000_0000 | (@as(u128, a) << 24) | (@as(u128, b) << 16) | (@as(u128, c) << 8) | d;
}

/// A matcher, the kernel's region, the reader and the bridge, as the helper holds them.
const Rig = struct {
    m: *matcher.Matcher,
    k: Kernel,
    reader: ring_drain.Reader,
    b: rm.Bridge,
    heard: rm.Heard,

    fn init(r: *Rig) !void {
        r.m = try gpa.create(matcher.Matcher);
        errdefer gpa.destroy(r.m);
        try r.m.init(7, 0, 7);
        r.k = try Kernel.init();
        errdefer r.k.deinit();
        r.reader = try ring_drain.Reader.init(r.k.region());
        r.b = try rm.Bridge.init(r.m, 100, .{ .devs = &root_devs, .bytes = 1 << 40 });
        r.heard = .{};
        r.b.heard = &r.heard;
    }

    fn deinit(r: *Rig) void {
        r.heard.reports.deinit(gpa);
        r.heard.losses.deinit(gpa);
        r.k.deinit();
        gpa.destroy(r.m);
    }

    fn drain(r: *Rig) void {
        _ = r.b.drainRings(&r.reader, r.k.region(), 1024);
    }

    fn reports(r: *Rig) []const types.Report {
        return r.heard.reports.items;
    }

    fn gaps(r: *Rig) []const rm.Heard.Loss {
        return r.heard.losses.items;
    }
};

fn nameText(n: *const types.Name) []const u8 {
    return n.slice();
}

test "every kind of report is read as the kernel writes it" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();

    // Ring 0: fork (a process, then a thread), exec, exit (a process, then a thread), cgroup,
    // ptrace, memwrite.
    r.k.emit(proc, .{ .kind = kind(.fork), .pid = 200, .pser = 41, .ino = 9_000, .gen = 200, .tid = 40, .dev = 100, .aux32 = 100, .aux = 77 });
    r.k.emit(proc, .{ .kind = kind(.fork), .flags = ring_drain.f_thread, .pid = 201, .pser = 41, .gen = 200, .tid = 41, .dev = 200, .aux32 = 200 });
    r.k.emit(proc, .{ .kind = kind(.exec), .pid = 200, .pser = 41, .ino = 12, .gen = 3, .tid = 2, .dev = 8, .aux32 = 200, .aux = 11 | (11 << 32), .text = "/bin/ls\x00-l\x00" });
    r.k.emit(proc, .{ .kind = kind(.exit), .pid = 200, .pser = 41, .ino = 9_000, .gen = 200, .aux32 = 0 });
    r.k.emit(proc, .{ .kind = kind(.exit), .flags = ring_drain.f_thread, .pid = 201, .pser = 41 });
    r.k.emit(proc, .{ .kind = kind(.cgroup), .pid = 200, .pser = 41, .ino = 5, .gen = 200, .tid = 40, .dev = 100, .aux = 6 });
    r.k.emit(proc, .{ .kind = kind(.ptrace), .pid = 300, .pser = 50, .ino = 9_000, .gen = 200, .tid = 41, .dev = 200, .aux32 = 1 });
    r.k.emit(proc, .{ .kind = kind(.memwrite), .pid = 300, .pser = 50, .ino = 9_000, .gen = 200, .tid = 42, .dev = 202, .aux32 = 2, .aux = 4096 });
    // Ring 1: every file kind, sync, blkwrite and each kind of socket.
    const fk = .{ .dev = 7, .ino = 30, .gen = 5, .tid = 900 };
    r.k.emit(file, .{ .kind = kind(.create), .pser = 41, .ino = fk.ino, .gen = fk.gen, .tid = fk.tid, .dev = fk.dev, .aux32 = 1, .aux = 2, .text = "notes.txt" });
    r.k.emit(file, .{ .kind = kind(.link), .pser = 41, .ino = fk.ino, .gen = fk.gen, .tid = fk.tid, .dev = fk.dev, .aux32 = 2, .aux = 2, .text = "copy.txt" });
    r.k.emit(file, .{ .kind = kind(.unlink), .pser = 41, .ino = fk.ino, .gen = fk.gen, .tid = fk.tid, .dev = fk.dev, .aux32 = 1, .aux = 2, .text = "copy.txt" });
    r.k.emit(file, .{ .kind = kind(.rename_over), .pser = 41, .ino = 31, .gen = 1, .tid = fk.tid, .dev = fk.dev, .aux = 2, .text = "plan.txt" });
    var rename_text: [64]u8 = undefined;
    const rename_len = renameText(&rename_text, "plan.txt", "notes.txt", 0x1122_3344_5566_7788);
    r.k.emit(file, .{ .kind = kind(.rename), .pser = 41, .ino = fk.ino, .gen = fk.gen, .tid = fk.tid, .dev = fk.dev, .aux32 = 1, .aux = 12, .text = rename_text[0..rename_len] });
    r.k.emit(file, .{ .kind = kind(.tmpfile), .pser = 41, .ino = 40, .gen = 2, .tid = fk.tid, .dev = fk.dev });
    r.k.emit(file, .{ .kind = kind(.setattr), .pser = 41, .ino = fk.ino, .gen = fk.gen, .tid = fk.tid, .dev = fk.dev, .aux32 = 1 | 4 | 8, .aux = 0o100600 | (123 << 16) });
    r.k.emit(file, .{ .kind = kind(.setattr), .pser = 41, .ino = fk.ino, .gen = fk.gen, .tid = fk.tid, .dev = fk.dev, .aux32 = 8 | 32, .aux = 0o100600 | (((1 << 48) - 1) << 16) });
    r.k.emit(file, .{ .kind = kind(.write), .pser = 41, .ino = fk.ino, .gen = fk.gen, .tid = fk.tid, .dev = fk.dev });
    r.k.emit(file, .{ .kind = kind(.mmap_write), .pser = 41, .ino = fk.ino, .gen = fk.gen, .tid = fk.tid, .dev = fk.dev });
    r.k.emit(file, .{ .kind = kind(.mmap_shared), .pser = 41, .ino = fk.ino, .gen = fk.gen, .tid = fk.tid, .dev = fk.dev, .aux32 = 3 });
    r.k.emit(file, .{ .kind = kind(.blkwrite), .pser = 41, .ino = 1 << 20, .dev = 0x0fe0_0001, .aux32 = 3, .aux = 8192 });
    r.drain();

    const reps = r.reports();
    var at: usize = 0;
    // fork: the report is the creator's (tid), the child is pser.
    try testing.expectEqual(@as(types.Serial, 40), reps[at].pser);
    try testing.expectEqual(@as(types.Serial, 41), reps[at].body.fork.child);
    try testing.expect(!reps[at].body.fork.thread);
    at += 1;
    try testing.expect(reps[at].body.fork.thread);
    try testing.expectEqual(@as(types.Serial, 41), reps[at].pser);
    at += 1;
    try testing.expectEqualStrings("/bin/ls\x00-l\x00", reps[at].body.exec.argv.slice());
    try testing.expectEqual(@as(types.Serial, 41), reps[at].pser);
    at += 1;
    try testing.expectEqual(types.Body.exit, reps[at].body);
    at += 1;
    // The thread's exit and the cgroup move give no report.
    try testing.expectEqual(@as(types.Serial, 41), reps[at].body.touch.target);
    try testing.expectEqual(@as(types.Serial, 50), reps[at].pser);
    at += 1;
    try testing.expectEqual(@as(types.Serial, 42), reps[at].body.touch.target);
    at += 1;
    const key: types.FileKey = .{ .dev = 7, .ino = 30, .gen = 5 };
    const ops = [_]types.NameOp{ .create, .link, .unlink };
    const names = [_][]const u8{ "notes.txt", "copy.txt", "copy.txt" };
    for (ops, names) |op, name| {
        const nm = reps[at].body.name;
        try testing.expectEqual(op, nm.op);
        try testing.expect(nm.file.eql(key));
        try testing.expectEqual(@as(types.Tid, 900), nm.tid);
        try testing.expectEqual(@as(u64, 2), nm.entry.parent);
        try testing.expectEqualStrings(name, nameText(&nm.entry.name));
        try testing.expectEqual(@as(?types.Entry, null), nm.old);
        at += 1;
    }
    try testing.expectEqual(types.NameOp.rename_over, reps[at].body.name.op);
    try testing.expectEqual(@as(u64, 31), reps[at].body.name.file.ino);
    at += 1;
    const rn = reps[at].body.name;
    try testing.expectEqual(types.NameOp.rename, rn.op);
    try testing.expectEqualStrings("plan.txt", nameText(&rn.entry.name));
    try testing.expectEqual(@as(u64, 12), rn.entry.parent);
    const old = rn.old orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("notes.txt", nameText(&old.name));
    try testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), old.parent);
    at += 1;
    try testing.expectEqual(types.NameOp.tmpfile, reps[at].body.name.op);
    try testing.expectEqual(@as(u64, 40), reps[at].body.name.file.ino);
    at += 1;
    try testing.expectEqual(@as(?u16, 0o100600 & 0xffff), reps[at].body.setattr.mode);
    try testing.expectEqual(@as(?u64, 123), reps[at].body.setattr.size);
    try testing.expect(reps[at].body.setattr.file.eql(key));
    try testing.expectEqual(types.Also{ .size = true, .owner = true }, reps[at].body.setattr.also);
    at += 1;
    // A size at the kernel's limit says only "this or more".
    try testing.expectEqual(@as(?u64, null), reps[at].body.setattr.size);
    try testing.expectEqual(types.Also{ .size = true, .time = true }, reps[at].body.setattr.also);
    at += 1;
    try testing.expect(!reps[at].body.write.mapped);
    try testing.expect(reps[at].body.write.file.eql(key));
    at += 1;
    try testing.expect(reps[at].body.write.mapped);
    at += 1;
    try testing.expect(reps[at].body.write.mapped);
    at += 1;
    try testing.expectEqual(@as(u64, 1 << 20), reps[at].body.blkwrite.offset);
    try testing.expectEqual(@as(u64, 8192), reps[at].body.blkwrite.len);
    at += 1;
    try testing.expectEqual(reps.len, at);
    try testing.expectEqual(@as(u64, 1), r.b.stats.thread_exits);
    try testing.expectEqual(@as(u64, 1), r.b.stats.cgroup);
    try testing.expectEqual(@as(u64, 0), r.b.stats.malformed);
    // Every record took a number, none was lost, and the matcher hears every one is drained.
    try testing.expectEqual(@as(types.Number, 8 + 12), r.b.kernelNext());
    try testing.expectEqual(@as(usize, 0), r.gaps().len);
    try testing.expectEqual(@as(types.Number, 20), (try r.m.counts.infoConst(0)).drained);
    // The two rings are read on one scale: ring 0's records first, as drained.
    for (reps[1..], reps[0 .. reps.len - 1]) |b, a| try testing.expect(b.n > a.n);
}

/// A rename's text as patch 0001 writes it.
fn renameText(out: []u8, new: []const u8, old: []const u8, old_dir: u64) usize {
    @memcpy(out[0..new.len], new);
    out[new.len] = 0;
    @memcpy(out[new.len + 1 ..][0..old.len], old);
    out[new.len + 1 + old.len] = 0;
    const at = new.len + old.len + 2;
    std.mem.writeInt(u64, out[at..][0..8], old_dir, .little);
    return at + 8;
}

test "a rename's text is read exactly, and one written otherwise is lost, never guessed" {
    var buf: [2 * types.limits.name + 16]u8 = undefined;
    const n = renameText(&buf, "b", "a", 0x00ff_0000_0000_0001);
    const ok = rm.renameOf(buf[0..n], true) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("b", ok.new.slice());
    try testing.expectEqualStrings("a", ok.old.slice());
    try testing.expectEqual(@as(u64, 0x00ff_0000_0000_0001), ok.old_dir);
    // The old directory's bytes may hold zeros: they are read by place, not as text.
    const zero_dir = renameText(&buf, "new", "old", 0);
    try testing.expectEqual(@as(u64, 0), (rm.renameOf(buf[0..zero_dir], true) orelse return error.TestUnexpectedResult).old_dir);
    const bad = [_][]const u8{
        "",
        "b\x00a\x00",
        "b\x00a\x00\x01\x02\x03",
        "ba\x00\x01\x02\x03\x04\x05\x06\x07\x08",
        "b\x00a\x00c\x00\x01\x02\x03\x04\x05\x06\x07\x08",
        "\x00a\x00\x01\x02\x03\x04\x05\x06\x07\x08",
        "b\x00\x00\x01\x02\x03\x04\x05\x06\x07\x08",
    };
    for (bad) |t| try testing.expectEqual(@as(?rm.Rename, null), rm.renameOf(t, true));
    try testing.expectEqual(@as(?rm.Rename, null), rm.renameOf(buf[0..n], false));
    // A name longer than the matcher keeps.
    const long: [types.limits.name + 1]u8 = @splat('x');
    const m = renameText(&buf, &long, "a", 1);
    try testing.expectEqual(@as(?rm.Rename, null), rm.renameOf(buf[0..m], true));

    // Through the rings: a rename that cannot be read is lost at its number.
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.k.emit(file, .{ .kind = kind(.rename), .pser = 1, .ino = 30, .dev = 7, .text = "b\x00a\x00\x01" });
    r.k.emit(file, .{ .kind = kind(.create), .pser = 1, .ino = 30, .dev = 7, .text = &long });
    r.k.emit(file, .{ .kind = kind(.unlink), .pser = 1, .ino = 30, .dev = 7 });
    r.drain();
    try testing.expectEqual(@as(usize, 0), r.reports().len);
    try testing.expectEqual(@as(u64, 3), r.b.stats.names_lost);
    const gaps = r.gaps();
    try testing.expectEqual(@as(usize, 3), gaps.len);
    for (gaps, 0..) |g, i| {
        try testing.expectEqual(@as(types.Number, i), g.from);
        try testing.expectEqual(@as(types.Number, 1), g.len);
        try testing.expectEqual(types.Ring.act, g.ring);
    }
}

test "IPv4 and IPv6 flows are read in network order, ports in host order" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const v6: [16]u8 = .{ 0x26, 0x06, 0x47, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x11, 0x11 };
    const v6_lo = std.mem.readInt(u64, v6[0..8], .little);
    const v6_hi = std.mem.readInt(u64, v6[8..16], .little);
    const v6_want: u128 = 0x2606_4700_0000_0000_0000_0000_0000_1111;
    const src = be32(192, 168, 127, 2);
    const dst = be32(1, 1, 1, 1);
    r.k.emit(file, .{ .kind = kind(.tcp_syn), .pser = 5, .ino = @as(u64, src) | (@as(u64, dst) << 32), .gen = 40000 | (443 << 16), .tid = 0xdead_beef, .dev = 4026531840 });
    r.k.emit(file, .{ .kind = kind(.tcp_syn), .flags = ring_drain.f_v6, .pser = 5, .ino = v6_lo, .aux = v6_hi, .gen = 40001 | (443 << 16), .tid = 7 });
    r.k.emit(file, .{ .kind = kind(.udp_send), .pser = 6, .ino = @as(u64, src) | (@as(u64, be32(8, 8, 8, 8)) << 32), .gen = 41000 | (53 << 16) });
    // The device's report of a UDP packet after translation: the socket's own port in aux.
    r.k.emit(file, .{ .kind = kind(.egress), .flags = ring_drain.f_udp, .ino = @as(u64, be32(192, 168, 127, 3)) | (@as(u64, be32(8, 8, 8, 8)) << 32), .gen = 40945 | (53 << 16), .dev = 2, .aux32 = 17, .aux = @as(u64, src) | (41000 << 32) });
    r.k.emit(file, .{ .kind = kind(.egress), .flags = ring_drain.f_v6, .ino = v6_lo, .aux = v6_hi, .gen = 40002 | (443 << 16), .tid = 99, .dev = 2, .aux32 = 6 });
    r.k.emit(file, .{ .kind = kind(.connect), .pser = 5, .ino = dst, .gen = 1, .dev = 1, .aux32 = (2 << 16) | 443 });
    r.k.emit(file, .{ .kind = kind(.connect), .flags = ring_drain.f_v6, .pser = 5, .ino = v6_lo, .aux = v6_hi, .dev = 2, .aux32 = (10 << 16) | 53 });
    // A raw socket's connect joins nothing; a UDP send never says IPv6; a family that is not the
    // flag's; a protocol the device report never holds.
    r.k.emit(file, .{ .kind = kind(.connect), .pser = 5, .ino = dst, .dev = 3, .aux32 = (2 << 16) | 1 });
    r.k.emit(file, .{ .kind = kind(.udp_send), .flags = ring_drain.f_v6, .pser = 6 });
    r.k.emit(file, .{ .kind = kind(.connect), .flags = ring_drain.f_v6, .pser = 5, .dev = 1, .aux32 = (2 << 16) | 1 });
    r.k.emit(file, .{ .kind = kind(.egress), .ino = 0, .dev = 2, .aux32 = 1 });
    r.k.emit(file, .{ .kind = kind(.rawsock), .pser = 5, .gen = 255, .dev = 1, .aux32 = (17 << 16) | 3 });
    r.drain();

    const reps = r.reports();
    try testing.expectEqual(@as(usize, 7), reps.len);
    const syn = reps[0].body.tcp_syn;
    try testing.expectEqual(ip4(192, 168, 127, 2), syn.flow.src);
    try testing.expectEqual(ip4(1, 1, 1, 1), syn.flow.dst);
    try testing.expectEqual(@as(u16, 40000), syn.flow.sport);
    try testing.expectEqual(@as(u16, 443), syn.flow.dport);
    try testing.expectEqual(@as(u32, 0xdead_beef), syn.isn);
    const syn6 = reps[1].body.tcp_syn;
    try testing.expectEqual(v6_want, syn6.flow.dst);
    try testing.expectEqual(@as(u128, 0), syn6.flow.src);
    try testing.expectEqual(@as(u16, 40001), syn6.flow.sport);
    const udp = reps[2].body.udp_send;
    try testing.expectEqual(ip4(8, 8, 8, 8), udp.flow.dst);
    try testing.expectEqual(@as(u16, 41000), udp.flow.sport);
    try testing.expectEqual(@as(u16, 53), udp.flow.dport);
    const eg = reps[3].body.egress;
    try testing.expectEqual(types.Proto.udp, eg.proto);
    try testing.expectEqual(ip4(192, 168, 127, 3), eg.flow.src);
    try testing.expectEqual(@as(?u16, 41000), eg.original_sport);
    try testing.expectEqual(@as(types.Serial, 0), reps[3].pser);
    const eg6 = reps[4].body.egress;
    try testing.expectEqual(types.Proto.tcp, eg6.proto);
    try testing.expectEqual(v6_want, eg6.flow.dst);
    try testing.expectEqual(@as(u32, 99), eg6.isn);
    try testing.expectEqual(@as(?u16, null), eg6.original_sport);
    const c4 = reps[5].body.connect;
    try testing.expectEqual(types.Proto.tcp, c4.proto);
    try testing.expectEqual(ip4(1, 1, 1, 1), c4.flow.dst);
    try testing.expectEqual(@as(u16, 443), c4.flow.dport);
    const c6 = reps[6].body.connect;
    try testing.expectEqual(types.Proto.udp, c6.proto);
    try testing.expectEqual(v6_want, c6.flow.dst);
    try testing.expectEqual(@as(u16, 53), c6.flow.dport);
    try testing.expectEqual(@as(u64, 1), r.b.stats.connect_other);
    try testing.expectEqual(@as(u64, 1), r.b.stats.rawsock);
    try testing.expectEqual(@as(u64, 3), r.b.stats.malformed);
    // Each malformed record is lost at its own number.
    try testing.expectEqual(@as(usize, 3), r.gaps().len);
    try testing.expectEqual(@as(types.Number, 8), r.gaps()[0].from);
}

test "a serial of 0 stays 0: a gap in the chain of creators, never another process" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.k.emit(proc, .{ .kind = kind(.fork), .pser = 0, .tid = 0xffff_ffff });
    r.k.emit(proc, .{ .kind = kind(.fork), .pser = 0, .tid = 0 });
    r.k.emit(proc, .{ .kind = kind(.exec), .pser = 0, .text = "sh\x00" });
    r.drain();
    const reps = r.reports();
    try testing.expectEqual(@as(types.Serial, 0), reps[0].body.fork.child);
    try testing.expectEqual(@as(types.Serial, 0xffff_ffff), reps[0].pser);
    try testing.expectEqual(@as(types.Serial, 0), reps[1].pser);
    try testing.expectEqual(@as(types.Serial, 0), reps[2].pser);
    try testing.expectEqual(@as(u32, 0), ring_drain.serialOf(1 << 32));
}

test "drops and slots passed over are lost in their ring before the record, at their numbers" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.k.emit(proc, .{ .kind = kind(.exit), .pser = 1 });
    r.k.emit(proc, .{ .kind = kind(.exit), .pser = 2, .drops = 3 });
    r.k.emit(file, .{ .kind = kind(.write), .pser = 3, .drops = ring_drain.drops_max, .flags = ring_drain.f_drops_more });
    r.drain();
    const gaps = r.gaps();
    try testing.expectEqual(@as(usize, 2), gaps.len);
    try testing.expectEqual(types.Ring.lifecycle, gaps[0].ring);
    try testing.expectEqual(@as(types.Number, 1), gaps[0].from);
    try testing.expectEqual(@as(types.Number, 3), gaps[0].len);
    try testing.expectEqual(types.Ring.act, gaps[1].ring);
    try testing.expectEqual(@as(types.Number, 5), gaps[1].from);
    // At its limit, the count is "at least": one more is counted.
    try testing.expectEqual(@as(types.Number, ring_drain.drops_max + 1), gaps[1].len);
    const reps = r.reports();
    try testing.expectEqual(@as(types.Number, 0), reps[0].n);
    try testing.expectEqual(@as(types.Number, 4), reps[1].n);
    try testing.expectEqual(@as(types.Number, 5 + ring_drain.drops_max + 1), reps[2].n);
    try testing.expectEqual(@as(u64, 1), r.b.stats.dropped_more);

    // A record passed over: its slots are lost before the next record.
    var direct: Rig = undefined;
    try direct.init();
    defer direct.deinit();
    var rec = record(.write);
    rec.passed_over_before = 4;
    rec.gap_before = 2;
    direct.b.onRecord(&rec);
    try testing.expectEqual(@as(types.Number, 6), direct.reports()[0].n);
    try testing.expectEqual(@as(types.Number, 6), direct.gaps()[0].len);
    try testing.expectEqual(@as(u64, 4), direct.b.stats.passed_over);
}

/// A record as the reader hands it, with every field zero.
fn record(k: ring_drain.Kind) ring_drain.Record {
    return .{
        .ring = switch (k) {
            .fork, .exec, .exit, .cgroup, .ptrace, .memwrite => .proc,
            else => .file,
        },
        .seq = 0,
        .kind = k,
        .flags = 0,
        .gap_before = 0,
        .gap_more = false,
        .generation = 0,
        .stale = false,
        .ts = 0,
        .pid = 0,
        .pser = 1,
        .ino = 0,
        .gen = 0,
        .tid = 0,
        .dev = 0,
        .aux32 = 0,
        .aux = 0,
        .text = "",
        .text_whole = true,
        .passed_over_before = 0,
    };
}

test "arguments past what the matcher keeps are cut after the last whole one, and the report kept" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var args: [300]u8 = undefined;
    var at: usize = 0;
    var i: usize = 0;
    while (at + 11 <= args.len) : (i += 1) {
        _ = std.fmt.bufPrint(args[at..][0..10], "arg-{d:0>6}", .{i}) catch return error.TestUnexpectedResult;
        args[at + 10] = 0;
        at += 11;
    }
    r.k.emit(proc, .{ .kind = kind(.exec), .flags = ring_drain.f_trunc, .pser = 9, .aux = at | (5000 << 32), .text = args[0..at] });
    // The kernel's own cut, mid-argument, and an exec whose arguments could not be read.
    r.k.emit(proc, .{ .kind = kind(.exec), .flags = ring_drain.f_trunc, .pser = 9, .text = "/ravine-run\x00--token\x00abc" });
    r.k.emit(proc, .{ .kind = kind(.exec), .flags = ring_drain.f_fault, .pser = 9 });
    r.drain();
    const reps = r.reports();
    try testing.expectEqual(@as(usize, 3), reps.len);
    const argv = reps[0].body.exec.argv.slice();
    try testing.expect(argv.len <= types.limits.text);
    try testing.expectEqual(@as(usize, (types.limits.text / 11) * 11), argv.len);
    try testing.expectEqualStrings(args[0..argv.len], argv);
    try testing.expectEqual(@as(u8, 0), argv[argv.len - 1]);
    try testing.expectEqualStrings("/ravine-run\x00--token\x00", reps[1].body.exec.argv.slice());
    try testing.expectEqual(@as(usize, 0), reps[2].body.exec.argv.slice().len);
    try testing.expectEqual(@as(u64, 2), r.b.stats.argv_cut);
    try testing.expectEqual(@as(usize, 0), r.gaps().len);
}

test "a sync's head is the number below which its ring's records came" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.k.emit(proc, .{ .kind = kind(.exit), .pser = 1 });
    r.k.emit(file, .{ .kind = kind(.write), .pser = 1, .ino = 30, .dev = 7 });
    r.k.emit(file, .{ .kind = kind(.create), .pser = 1, .ino = 31, .dev = 7, .text = "a-name-of-more-than-one-piece-of-forty-eight-bytes" });
    // The file ring's head when the fsync began: past the write, before the create's three slots.
    const head = r.k.seq[file];
    r.k.emit(file, .{ .kind = kind(.write), .pser = 1, .ino = 30, .dev = 7, .drops = 2 });
    r.k.emit(file, .{ .kind = kind(.sync), .pser = 1, .ino = 30, .dev = 7, .aux32 = 77, .aux = head | (@as(u64, 5) << 32) });
    r.drain();
    const reps = r.reports();
    const sync = reps[reps.len - 1].body.sync;
    try testing.expectEqual(@as(types.Tid, 77), sync.next_tid);
    // Numbers: exit 0, write 1, create 2, the two drops 3 and 4, write 5, sync 6. The drops may
    // have come after the fsync began: the head stays below them.
    try testing.expectEqual(@as(types.Number, 3), sync.head);
    // A head older than every record kept reads from the count's start.
    var old = record(.sync);
    old.seq = 5000;
    old.aux = 0;
    r.b.seqs.evicted = true;
    r.b.onRecord(&old);
    const reps2 = r.reports();
    try testing.expectEqual(@as(types.Number, 0), reps2[reps2.len - 1].body.sync.head);
}

test "a table of the matcher full loses the report at its number, and no loss stops the drain" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    // Every place holds a report still open.
    r.m.report_len = types.limits.reports;
    r.m.report_live = types.limits.reports;
    var w = record(.write);
    w.dev = 7;
    r.b.onRecord(&w);
    try testing.expectEqual(@as(u64, 1), r.b.stats.too_many);
    try testing.expectEqual(@as(usize, 1), r.gaps().len);
    try testing.expectEqual(@as(types.Number, 1), (try r.m.counts.infoConst(0)).drained);
    // As many losses again as the matcher keeps gaps, none beside another: each is held, and
    // every number is said drained.
    var other = record(.cgroup);
    other.ring = .proc;
    for (0..2 * types.limits.gaps) |_| {
        r.b.onRecord(&other);
        r.b.onRecord(&w);
    }
    try testing.expectEqual(@as(u64, 1 + 2 * types.limits.gaps), r.b.stats.too_many);
    try testing.expectEqual(@as(u64, 0), r.b.stats.matcher_other);
    try testing.expectEqual(r.b.kernelNext(), (try r.m.counts.infoConst(0)).drained);
    var n: types.Number = 0;
    while (n < r.b.kernelNext()) : (n += 2) try testing.expect(r.m.counts.gapIn(0, n, n + 1));
    // A text longer than the matcher keeps never reaches it: a name is lost, arguments are cut.
    var big = record(.create);
    const long: [types.limits.name + 1]u8 = @splat('n');
    big.text = &long;
    r.m.report_len = 0;
    r.m.report_live = 0;
    r.m.counts.gap_len = 0;
    r.b.onRecord(&big);
    try testing.expectEqual(@as(u64, 1), r.b.stats.names_lost);
    // A kind no report has, and a piece handed as a record, are lost.
    var odd = record(.write);
    odd.kind = @fromBackingInt(30);
    r.b.onRecord(&odd);
    odd.kind = .piece;
    r.b.onRecord(&odd);
    try testing.expectEqual(@as(u64, 2), r.b.stats.malformed);
    try testing.expectEqual(@as(usize, 1 + 2 * types.limits.gaps + 3), r.gaps().len);
}

/// A fact of the disk source.
fn fileFact(op: types.FileOp, ino: u64, block: u64) types.FileFact {
    var f: types.FileFact = .{ .op = op, .file = .{ .dev = 7, .ino = ino, .gen = 1 } };
    f.ranges[0] = .{ .start = block, .len = 1 };
    f.range_count = 1;
    return f;
}

fn ev(commit: types.Tid, f: types.FileFact) storage.observer.Event {
    return .{ .fact = .{ .commit = commit, .fact = f, .checksum_unchecked = false } };
}

test "the observer's facts go in by commit, with the mark after the drain, data in place with the next commit" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.k.emit(file, .{ .kind = kind(.write), .pser = 1, .ino = 11, .dev = 7, .tid = 5 });
    // Data written in place before commit 5 is applied.
    r.b.onDiskEvent(ev(0, fileFact(.write, 11, 30)));
    r.b.onDiskEvent(ev(5, fileFact(.change, 11, 4)));
    r.b.onDiskEvent(.{ .fact = .{ .commit = 5, .fact = fileFact(.unowned, 0, 2), .checksum_unchecked = true } });
    r.b.onDiskEvent(.{ .commit = 5 });
    r.b.onDiskEvent(ev(6, fileFact(.change, 12, 4)));
    r.b.onDiskEvent(.{ .commit = 6 });
    // A fact of a commit not applied yet waits.
    r.b.onDiskEvent(ev(7, fileFact(.change, 13, 4)));
    // None is one to decide before the helper drained.
    try testing.expectEqual(@as(usize, 0), r.m.factsSlice().len);
    r.drain();
    r.b.flushFacts();
    const facts = r.m.factsSlice();
    try testing.expectEqual(@as(usize, 4), facts.len);
    // In the order of their lines, the one written in place first.
    for (facts, [_]u64{ 100, 101, 102, 103 }) |f, line| {
        try testing.expectEqual(line, f.line);
        try testing.expectEqual(@as(types.Number, 1), f.mark);
    }
    try testing.expectEqual(@as(types.Tid, 5), facts[0].commit);
    try testing.expectEqual(types.FileOp.write, facts[0].body.file.op);
    try testing.expectEqual(@as(types.Tid, 6), facts[3].commit);
    try testing.expectEqual(@as(types.Tid, 6), (try r.m.counts.infoConst(0)).delivered);
    try testing.expectEqual(@as(u64, 1), r.b.stats.disk_unchecked);
    // Commit 7 is applied: its fact goes in with the next flush.
    r.b.onDiskEvent(.{ .commit = 7 });
    r.drain();
    r.b.flushFacts();
    try testing.expectEqual(@as(usize, 5), r.m.factsSlice().len);
    try testing.expectEqual(@as(types.Tid, 7), r.m.factsSlice()[4].commit);
    try testing.expectEqual(@as(types.Tid, 7), (try r.m.counts.infoConst(0)).delivered);
    try testing.expectEqual(@as(u64, 3), r.b.stats.disk_commits_seen);
}

test "data in place joins the next commit even when that commit gives no fact" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.b.onDiskEvent(ev(0, fileFact(.write, 11, 30)));
    // A quiet commit: the data is on the disk by it, not by a later one.
    r.b.onDiskEvent(.{ .commit = 8 });
    r.b.onDiskEvent(ev(9, fileFact(.change, 11, 4)));
    r.b.onDiskEvent(.{ .commit = 9 });
    r.b.flushFacts();
    const facts = r.m.factsSlice();
    try testing.expectEqual(@as(usize, 2), facts.len);
    try testing.expectEqual(@as(types.Tid, 8), facts[0].commit);
    try testing.expectEqual(types.FileOp.write, facts[0].body.file.op);
    try testing.expectEqual(@as(types.Tid, 9), facts[1].commit);
    // A quiet commit with nothing in place is still delivered.
    r.b.onDiskEvent(.{ .commit = 10 });
    r.b.flushFacts();
    try testing.expectEqual(@as(types.Tid, 10), (try r.m.counts.infoConst(0)).delivered);
    try testing.expectEqual(@as(u64, 3), r.b.stats.disk_commits_seen);
}

test "a gap of the disk source is a disk gap of its commit, and the boundary's facts stay matched" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.b.onDiskEvent(.{ .gap = .{ .reason = .transaction, .commit = 7 } });
    try testing.expectEqual(@as(u64, 1), r.b.stats.disk_gaps);
    try testing.expect(r.m.counts.diskGapUpTo(0, 7));
    try testing.expect(!r.m.counts.diskGapUpTo(0, 6));
    // No ring lost anything for it.
    try testing.expectEqual(@as(usize, 0), r.gaps().len);
    // A gap of a block written in place reaches the commit after the last one applied.
    r.b.onDiskEvent(.{ .commit = 3 });
    var other: Rig = undefined;
    try other.init();
    defer other.deinit();
    other.b.onDiskEvent(.{ .commit = 3 });
    other.b.onDiskEvent(.{ .gap = .{ .reason = .metadata_outside_journal, .block = 9 } });
    try testing.expect(other.m.counts.diskGapUpTo(0, 4));
    try testing.expect(!other.m.counts.diskGapUpTo(0, 3));
}

test "a log the kernel found and wrote back whole leaves no commit of the run in doubt" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.b.onDiskEvent(.{ .gap = .{ .reason = .written_back, .commit = 6 } });
    try testing.expect(!r.m.counts.diskGapUpTo(0, 50));
    // Doubt about a block of a transaction reaches that one, and it still waits for its commit.
    r.b.onDiskEvent(.{ .gap = .{ .reason = .names_unknown, .block = 9, .commit = 7 } });
    try testing.expect(r.m.counts.diskGapUpTo(0, 7));
    try testing.expect(!r.m.counts.diskGapUpTo(0, 6));
    r.b.flushFacts();
    try testing.expect((try r.m.counts.infoConst(0)).delivered < 7);
}

test "facts past what the matcher holds are a gap at their lines, and delivered goes on" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const many = types.limits.facts + 100;
    for (0..many) |i| r.b.onDiskEvent(ev(if (i % 2 == 0) 9 else 0, fileFact(.unowned, 0, i)));
    r.b.onDiskEvent(.{ .commit = 9 });
    r.b.flushFacts();
    try testing.expectEqual(@as(types.Tid, 9), (try r.m.counts.infoConst(0)).delivered);
    // The disk source lost nothing: the commits after it are not in doubt for good.
    try testing.expect(!r.m.counts.diskGapUpTo(0, 9));
    _ = try r.m.decide();
    var at = r.m.untaken();
    var line: u64 = 100;
    while (r.m.next(&at)) |said| : (line += 1) {
        try testing.expectEqual(line, said.fact.line);
        try testing.expect(said.fact.opinion.eql(.{ .unattributed = .gap }));
    }
    try testing.expectEqual(@as(u64, 100 + many), line);
}

test "a bridge needs the root disk's size" {
    const m = try gpa.create(matcher.Matcher);
    defer gpa.destroy(m);
    try m.init(7, 0, 7);
    try testing.expectError(error.EmptyDisk, rm.Bridge.init(m, 0, .{ .devs = &root_devs, .bytes = 0 }));
}

test "a raw write counts only on the root disk, with a range that fits" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    // A loop device's raw write is not the root disk's.
    r.k.emit(file, .{ .kind = kind(.blkwrite), .pser = 1, .ino = 4096, .dev = 0x0700_0000, .aux = 4096 });
    // No length; a range past 64 bits; a range past the disk.
    r.k.emit(file, .{ .kind = kind(.blkwrite), .pser = 1, .ino = 4096, .dev = 7, .aux = 0 });
    r.k.emit(file, .{ .kind = kind(.blkwrite), .pser = 1, .ino = std.math.maxInt(u64) - 10, .dev = 7, .aux = 4096 });
    r.k.emit(file, .{ .kind = kind(.blkwrite), .pser = 1, .ino = 1 << 40, .dev = 7, .aux = 1 });
    // One that starts on the disk and spans past its end.
    r.k.emit(file, .{ .kind = kind(.blkwrite), .pser = 1, .ino = (1 << 40) - 4096, .dev = 7, .aux = 8192 });
    // The partition's own device and the whole disk's both are the root disk.
    r.k.emit(file, .{ .kind = kind(.blkwrite), .pser = 1, .ino = 8192, .dev = 7, .aux = 4096 });
    r.k.emit(file, .{ .kind = kind(.blkwrite), .pser = 1, .ino = (1 << 40) - 4096, .dev = 0x0fe0_0001, .aux = 4096 });
    r.drain();
    const reps = r.reports();
    try testing.expectEqual(@as(usize, 2), reps.len);
    try testing.expectEqual(@as(u64, 8192), reps[0].body.blkwrite.offset);
    try testing.expectEqual(@as(u64, (1 << 40) - 4096), reps[1].body.blkwrite.offset);
    try testing.expectEqual(@as(u64, 1), r.b.stats.other_dev_blkwrites);
    try testing.expectEqual(@as(u64, 4), r.b.stats.malformed);
    try testing.expectEqual(@as(usize, 4), r.gaps().len);
}

test "a restore counts in the old count every record no record will say" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const moment: types.Moment = .{ .count = 0, .kernel = 0, .kernel_at_line = 0, .commit = 0, .boundary = 0 };
    try r.m.checkpoint(moment);
    r.k.emit(proc, .{ .kind = kind(.exit), .pser = 1 });
    // A header reserved and never committed: the head is three slots past it.
    const h0 = Kernel.headAt(proc);
    wr(u64, r.k.buf, h0, rd(u64, r.k.buf, h0) + 3);
    // Drops the kernel counted in the file ring's head for a record that will not come.
    const h1 = Kernel.headAt(file);
    wr(u64, r.k.buf, h1, rd(u64, r.k.buf, h1) | (@as(u64, 4) << 32));
    // A record whose second piece never came.
    r.k.emit(file, .{ .kind = kind(.create), .pser = 1, .ino = 30, .dev = 7, .text = "a-name-of-more-than-one-piece-of-forty-eight-bytes" });
    wr(u64, r.k.buf, @intCast(rd(u64, r.k.buf, 64) + 2 * ring_drain.rec_size), 0);
    wr(u64, r.k.buf, h1, rd(u64, r.k.buf, h1) | (@as(u64, 4) << 32));
    const c = try r.b.onRestoreOrFork(&r.reader, r.k.region(), moment, 0);
    try testing.expectEqual(@as(types.Count, 1), c);
    try testing.expectEqual(@as(usize, 1), r.reports().len);
    // Three reserved slots in ring 0; in ring 1 the record's whole reservation of three slots,
    // each counted as a record, and the head's four drops.
    try testing.expectEqual(@as(u64, 3 + 3 + 4), r.b.stats.finish_lost);
    var lifecycle: u64 = 0;
    var act: u64 = 0;
    for (r.gaps()) |g| {
        try testing.expectEqual(@as(types.Count, 0), g.count);
        switch (g.ring) {
            .lifecycle => lifecycle += g.len,
            .act => act += g.len,
        }
    }
    try testing.expectEqual(@as(u64, 3), lifecycle);
    try testing.expectEqual(@as(u64, 7), act);
    // Every number of the old count is drained or lost before it closed.
    try testing.expectEqual(@as(types.Number, 1 + 10), (try r.m.counts.infoConst(0)).drained);
}

test "a restore the matcher cannot open a count for moves nothing" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.k.emit(proc, .{ .kind = kind(.exit), .pser = 1 });
    const moment: types.Moment = .{ .count = 0, .kernel = 0, .kernel_at_line = 0, .commit = 0, .boundary = 0 };
    r.m.counts.len = types.limits.counts;
    try testing.expectError(error.TooMany, r.b.onRestoreOrFork(&r.reader, r.k.region(), moment, 0));
    r.m.counts.len = 1;
    try testing.expectError(error.UnknownCount, r.b.onRestoreOrFork(&r.reader, r.k.region(), .{ .count = 5, .kernel = 0, .kernel_at_line = 0, .commit = 0, .boundary = 0 }, 0));
    // The record is still in the ring, unread.
    try testing.expectEqual(@as(usize, 0), r.reports().len);
    try testing.expectEqual(@as(u64, 0), r.reader.cursor[proc]);
}

test "a restore drains the paused guest's ring, opens a count, and leaves earlier records stale" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.k.emit(proc, .{ .kind = kind(.exit), .pser = 1 });
    r.drain();
    const moment: types.Moment = .{ .count = 0, .kernel = r.b.kernelNext(), .kernel_at_line = r.b.kernelNext(), .commit = 0, .boundary = 0 };
    try r.m.checkpoint(moment);
    // The guest goes on past the moment, then pauses; one record is left in the ring, and one
    // more is reserved and written while the generation is still the old one.
    r.k.emit(file, .{ .kind = kind(.write), .pser = 2, .ino = 30, .dev = 7 });
    r.k.emit(proc, .{ .kind = kind(.exit), .pser = 3 });
    r.b.onDiskEvent(.{ .fact = .{ .commit = 0, .fact = fileFact(.unowned, 0, 40), .checksum_unchecked = false } });
    const c = try r.b.onRestoreOrFork(&r.reader, r.k.region(), moment, 0);
    try testing.expectEqual(@as(types.Count, 1), c);
    try testing.expectEqual(@as(types.Count, 1), r.b.count);
    try testing.expectEqual(@as(usize, 3), r.reports().len);
    try testing.expectEqual(@as(types.Count, 0), r.reports()[2].count);
    try testing.expectEqual(@as(u64, 1), r.b.stats.disk_orphans);
    try testing.expectEqual(moment.kernel, r.b.kernelNext());
    // A record whose reservation saw the old generation is stale: not fed, its drops lost.
    const gen_before = r.k.generation;
    r.k.generation = gen_before;
    var stale_rec: [ring_drain.rec_size]u8 = @splat(0);
    wr(u16, &stale_rec, 8, kind(.exit));
    wr(u32, &stale_rec, 12, 2 | (@as(u32, gen_before) << 24));
    wr(u32, &stale_rec, 28, 4);
    r.k.put(proc, r.k.seq[proc], &stale_rec);
    r.k.seq[proc] += 1;
    // And a record of the new generation.
    r.k.emit(proc, .{ .kind = kind(.exit), .pser = 5 });
    r.drain();
    try testing.expectEqual(@as(u64, 1), r.b.stats.stale_skipped);
    try testing.expectEqual(@as(u64, 2), r.b.stats.stale_lost);
    const reps = r.reports();
    try testing.expectEqual(@as(usize, 4), reps.len);
    try testing.expectEqual(@as(types.Count, 1), reps[3].count);
    try testing.expectEqual(@as(types.Serial, 5), reps[3].pser);
    try testing.expectEqual(moment.kernel + 2, reps[3].n);
    // A restore the matcher refuses changes nothing: the generation stays.
    const gen_now = r.reader.generation;
    try testing.expectError(error.DiskNotDelivered, r.b.onRestoreOrFork(&r.reader, r.k.region(), moment, 1000));
    try testing.expectEqual(gen_now, r.reader.generation);
}

fn publishedTail(r: *Rig, ring: usize) u64 {
    return rd(u64, r.k.buf, ring_drain.ring_ctl_off + ring * ring_drain.ring_ctl_size + ring_drain.tail_off);
}

test "a restore refused leaves the old guest's reserved slots pinned before the tail" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const moment: types.Moment = .{ .count = 0, .kernel = 0, .kernel_at_line = 0, .commit = 0, .boundary = 0 };
    try r.m.checkpoint(moment);
    // A vCPU paused with slot 0 of the file ring reserved; a record committed after it.
    const h1 = Kernel.headAt(file);
    wr(u64, r.k.buf, h1, rd(u64, r.k.buf, h1) + 1);
    r.k.seq[file] += 1;
    r.k.emit(file, .{ .kind = kind(.write), .pser = 1, .ino = 30, .dev = 7 });
    // Refused before the rings move: the disk is not delivered.
    try testing.expectError(error.DiskNotDelivered, r.b.onRestoreOrFork(&r.reader, r.k.region(), moment, 5));
    try testing.expectEqual(@as(u64, 0), r.reader.cursor[file]);
    try testing.expectEqual(@as(usize, 0), r.reports().len);
    // The count closed, as a restore closes it, and the generation not changed: the record past
    // the hole was read, and the tail stays before the slot the paused vCPU still owns.
    const gen = r.reader.generation;
    _ = r.reader.finishCount(r.k.region(), r.b.sink());
    try testing.expectEqual(@as(usize, 1), r.reports().len);
    try testing.expectEqual(@as(u64, 2), r.reader.cursor[file]);
    try testing.expectEqual(@as(u64, 0), publishedTail(&r, file));
    try testing.expectEqual(gen, r.reader.generation);
}

test "after a restore, a transaction under way at the checkpoint is judged once it commits" {
    // Taken after a commit, or before any was seen: which transactions were under way is not known then.
    for ([_]bool{ true, false }) |seen| {
        var r: Rig = undefined;
        try r.init();
        defer r.deinit();
        const value = "vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv";
        try r.m.procs.launch(1, "A", value);
        r.k.emit(proc, .{ .kind = kind(.fork), .pser = 100, .tid = 1 });
        r.k.emit(proc, .{ .kind = kind(.exec), .pser = 100, .text = "/usr/local/bin/ravine-run\x00--token\x00" ++ value ++ "\x00A\x00sh\x00" });
        if (seen) r.b.onDiskEvent(.{ .commit = 4 });
        r.drain();
        r.b.flushFacts();
        r.b.checkpoint(0);
        const moment = r.m.counts.moments[0];
        _ = try r.b.onRestoreOrFork(&r.reader, r.k.region(), moment, 4 * @as(types.Tid, @intFromBool(seen)));
        // The restored guest goes on in the transaction it was in, and no other follows.
        r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
        r.b.onDiskEvent(ev(5, fileFact(.write, 11, 30)));
        r.b.onDiskEvent(.{ .commit = 5 });
        r.drain();
        r.b.flushFacts();
        _ = try r.m.decide();
        const opinion = r.m.ofFact(0) orelse return error.NotJudged;
        try testing.expect(opinion.eql(.{ .matched = 1 }));
    }
}

test "a restore after any number of quiet commits is not refused for them" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const moment: types.Moment = .{ .count = 0, .kernel = 0, .kernel_at_line = 0, .commit = 0, .boundary = 0 };
    try r.m.checkpoint(moment);
    // More than the matcher keeps between two flushes.
    const many = types.limits.commits + 1;
    var t: types.Tid = 1;
    while (t <= many) : (t += 1) r.b.onDiskEvent(.{ .commit = t });
    try testing.expect(!r.m.counts.diskGapUpTo(0, many));
    r.b.flushFacts();
    try testing.expectEqual(@as(types.Tid, many), (try r.m.counts.infoConst(0)).delivered);
    const c = try r.b.onRestoreOrFork(&r.reader, r.k.region(), moment, many);
    try testing.expectEqual(@as(types.Count, 1), c);
}

test "a restore numbers the reports left in the ring below the mark of the facts held, which they account for" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const value = "vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv";
    try r.m.procs.launch(1, "A", value);
    const moment: types.Moment = .{ .count = 0, .kernel = 0, .kernel_at_line = 0, .commit = 0, .boundary = 0 };
    try r.m.checkpoint(moment);
    // Run A's process starts and writes a file; its reports are still in the ring when the
    // computer pauses, and the disk's fact of the write is held by the bridge.
    r.k.emit(proc, .{ .kind = kind(.fork), .pser = 100, .tid = 1 });
    r.k.emit(proc, .{ .kind = kind(.exec), .pser = 100, .text = "/usr/local/bin/ravine-run\x00--token\x00" ++ value ++ "\x00A\x00sh\x00" });
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
    r.b.onDiskEvent(ev(5, fileFact(.write, 11, 30)));
    r.b.onDiskEvent(.{ .commit = 5 });
    _ = try r.b.onRestoreOrFork(&r.reader, r.k.region(), moment, 5);
    const facts = r.m.factsSlice();
    try testing.expectEqual(@as(usize, 1), facts.len);
    // Every report of the old count is numbered below the fact's mark.
    for (r.reports()) |rep_| try testing.expect(rep_.n < facts[0].mark);
    _ = try r.m.decide();
    const opinion = r.m.ofFact(0) orelse return error.TestUnexpectedResult;
    try testing.expect(opinion.eql(.{ .matched = 1 }));
}

test "a gap of no commit applied never makes a commit delivered" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const moment: types.Moment = .{ .count = 0, .kernel = 0, .kernel_at_line = 0, .commit = 0, .boundary = 0 };
    try r.m.checkpoint(moment);
    r.b.onDiskEvent(.{ .commit = 3 });
    r.b.flushFacts();
    // A partial block written in place: a gap reaching commit 4, which is not applied.
    r.b.onDiskEvent(.{ .gap = .{ .reason = .partial_block, .block = 9 } });
    try testing.expect(r.m.counts.diskGapUpTo(0, 4));
    r.b.flushFacts();
    try testing.expectEqual(@as(types.Tid, 3), (try r.m.counts.infoConst(0)).delivered);
    try testing.expectError(error.DiskNotDelivered, r.b.onRestoreOrFork(&r.reader, r.k.region(), moment, 4));
    // A fact of a commit not applied yet waits for that commit's event.
    r.b.onDiskEvent(ev(6, fileFact(.unowned, 0, 1)));
    r.b.flushFacts();
    try testing.expectEqual(@as(usize, 0), r.m.factsSlice().len);
    try testing.expectEqual(@as(types.Tid, 3), (try r.m.counts.infoConst(0)).delivered);
    r.b.onDiskEvent(.{ .commit = 6 });
    r.b.flushFacts();
    try testing.expectEqual(@as(types.Tid, 6), (try r.m.counts.infoConst(0)).delivered);
}

test "a transaction the observer gave up is delivered as a gap, and a restore at it goes on" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const moment: types.Moment = .{ .count = 0, .kernel = 0, .kernel_at_line = 0, .commit = 0, .boundary = 0 };
    try r.m.checkpoint(moment);
    r.b.onDiskEvent(.{ .commit = 3 });
    r.b.flushFacts();
    // A block of a table, in a transaction still to come: delivered stays at 3.
    r.b.onDiskEvent(.{ .gap = .{ .reason = .table_full, .commit = 4, .block = 9 } });
    r.b.flushFacts();
    try testing.expectEqual(@as(types.Tid, 3), (try r.m.counts.infoConst(0)).delivered);
    // Transaction 4 refused and given up: no commit of it will come.
    r.b.onDiskEvent(.{ .gap = .{ .reason = .transaction, .commit = 4 } });
    r.b.flushFacts();
    try testing.expect(r.m.counts.diskGapUpTo(0, 4));
    try testing.expectEqual(@as(types.Tid, 4), (try r.m.counts.infoConst(0)).delivered);
    _ = try r.b.onRestoreOrFork(&r.reader, r.k.region(), moment, 4);
}

test "a file report under the root disk's other device number is held against the disk's facts" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    // virtio-blk's major is given out at boot: the kernel names the root disk 0x0fe0_0001 here,
    // the disk source names its files by 7.
    r.k.emit(file, .{ .kind = kind(.write), .pser = 1, .ino = 11, .gen = 1, .dev = 0x0fe0_0001, .tid = 5 });
    // A file on another disk keeps its own device.
    r.k.emit(file, .{ .kind = kind(.write), .pser = 1, .ino = 11, .gen = 1, .dev = 99, .tid = 5 });
    r.b.onDiskEvent(ev(5, fileFact(.change, 11, 4)));
    r.b.onDiskEvent(.{ .commit = 5 });
    r.drain();
    r.b.flushFacts();
    const reps = r.reports();
    const facts = r.m.factsSlice();
    try testing.expectEqual(@as(usize, 1), facts.len);
    try testing.expect(reps[0].body.write.file.eql(facts[0].body.file.file.?));
    try testing.expectEqual(@as(u32, 99), reps[1].body.write.file.dev);
}

test "B1: adjacent and overlapping in-place writes beyond 1 MiB poison no commit with a disk gap" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const value = "vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv";
    try r.m.procs.launch(1, "A", value);
    r.k.emit(proc, .{ .kind = kind(.fork), .pser = 100, .tid = 1 });
    r.k.emit(proc, .{ .kind = kind(.exec), .pser = 100, .text = "/usr/local/bin/ravine-run\x00--token\x00" ++ value ++ "\x00A\x00sh\x00" });
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });

    // Feed 512 4 KiB blocks (2 MiB) out-of-order and overlapping, then commit 5 and a follow-on
    // commit 6 to verify next_line stays aligned with emitted events.
    var blk: u64 = 1000;
    while (blk < 1512) : (blk += 2) r.b.onDiskEvent(ev(0, fileFact(.write, 11, blk)));
    blk = 1001;
    while (blk < 1512) : (blk += 2) r.b.onDiskEvent(ev(0, fileFact(.write, 11, blk)));
    // Overlapping re-write of blocks 1200..1210.
    var overlap = fileFact(.write, 11, 1200);
    overlap.ranges[0].len = 10;
    r.b.onDiskEvent(ev(0, overlap));

    r.b.onDiskEvent(.{ .commit = 5 });
    r.b.onDiskEvent(ev(6, fileFact(.change, 11, 1000)));
    r.b.onDiskEvent(.{ .commit = 6 });
    r.drain();
    r.b.flushFacts();

    try testing.expect(!r.m.counts.diskGapUpTo(0, 5));
    const facts = r.m.factsSlice();
    try testing.expectEqual(@as(usize, 514), facts.len);
    for (facts, 100..) |*f, line| try testing.expectEqual(line, f.line);

    _ = try r.m.decide();
    for (0..513) |i| {
        const opinion = r.m.ofFact(@intCast(i)) orelse return error.TestUnexpectedResult;
        try testing.expect(opinion.eql(.{ .matched = 1 }));
    }
}

test "a drain and a flush with nothing new never make the matcher look at its open reports again" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
    // A commit lost and applied: every later flush has it as the newest delivered.
    r.b.onDiskEvent(.{ .gap = .{ .reason = .transaction, .block = 0, .commit = 4 } });
    r.drain();
    r.b.flushFacts();
    try testing.expect(r.m.unsettled);
    _ = try r.m.decide();
    try testing.expectEqual(@as(types.Tid, 4), (try r.m.counts.infoConst(0)).delivered);
    r.drain();
    r.b.flushFacts();
    try testing.expect(!r.m.unsettled);
    // A record read, or a commit applied, does.
    r.k.emit(proc, .{ .kind = kind(.cgroup), .pser = 100 });
    r.drain();
    try testing.expect(r.m.unsettled);
    _ = try r.m.decide();
    r.b.onDiskEvent(.{ .commit = 5 });
    r.drain();
    r.b.flushFacts();
    try testing.expect(r.m.unsettled);
    try testing.expectEqual(@as(types.Tid, 5), (try r.m.counts.infoConst(0)).delivered);
}

test "a fact's line is the one it took on the disk tap, whatever took lines before it" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    // Line 100: a gap, which is a line of the tap like a fact.
    r.b.onDiskEvent(.{ .gap = .{ .reason = .evicted, .commit = 3, .ino = 9 } });
    // Line 101 is written in place and joins commit 5 with line 102.
    r.b.onDiskEvent(ev(0, fileFact(.write, 11, 30)));
    r.b.onDiskEvent(ev(5, fileFact(.change, 11, 4)));
    r.b.onDiskEvent(.{ .commit = 5 });
    r.drain();
    r.b.flushFacts();
    // Lines 103 to 1127 are facts of one commit, and 1128 a gap.
    for (0..1025) |i| r.b.onDiskEvent(ev(6, fileFact(.change, 20 + i, 1000 + i)));
    r.b.onDiskEvent(.{ .gap = .{ .reason = .evicted, .commit = 6, .ino = 9 } });
    r.b.onDiskEvent(.{ .commit = 6 });
    r.drain();
    r.b.flushFacts();
    r.b.onDiskEvent(ev(7, fileFact(.change, 12, 4)));
    r.b.onDiskEvent(.{ .commit = 7 });
    r.drain();
    r.b.flushFacts();
    const facts = r.m.factsSlice();
    try testing.expectEqual(@as(usize, 2 + 1025 + 1), facts.len);
    try testing.expectEqual(types.FileOp.write, facts[0].body.file.op);
    try testing.expectEqual(@as(types.Tid, 5), facts[0].commit);
    for (facts[0 .. facts.len - 1], 101..) |*f, line| try testing.expectEqual(line, f.line);
    try testing.expectEqual(types.FileOp.change, facts[1].body.file.op);
    try testing.expectEqual(@as(u64, 1129), facts[facts.len - 1].line);
}

/// Run A, whose process is serial 100, in a rig with its launch given.
fn launchA(r: *Rig) !void {
    const value = "vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv";
    try r.m.procs.launch(1, "A", value);
    r.k.emit(proc, .{ .kind = kind(.fork), .pser = 100, .tid = 1 });
    r.k.emit(proc, .{ .kind = kind(.exec), .pser = 100, .text = "/usr/local/bin/ravine-run\x00--token\x00" ++ value ++ "\x00A\x00sh\x00" });
    r.drain();
}

test "a transaction that names thousands of files gives each fact its opinion, and hides none after it" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    // What one commit of an `npm ci` holds: run A writes each file, and each is a line of the tap.
    const files = 5000;
    for (0..files) |i| {
        r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 1000 + i, .gen = 1, .dev = 7, .tid = 5 });
        if (i % 64 == 63) r.drain();
    }
    for (0..files) |i| r.b.onDiskEvent(ev(5, fileFact(.write, 1000 + i, 9000 + i)));
    r.b.onDiskEvent(.{ .commit = 5 });
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 6 });
    r.b.onDiskEvent(ev(6, fileFact(.write, 11, 30)));
    r.b.onDiskEvent(.{ .commit = 6 });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
    try expectEachMatched(r.m, 100, files + 1);
}

/// Each of `n` lines of the disk tap from `line` on has one opinion, that it is run A's.
fn expectEachMatched(m: *matcher.Matcher, line: u64, n: u64) !void {
    var at = m.untaken();
    var next = line;
    while (m.next(&at)) |said| switch (said) {
        .fact => |f| {
            try testing.expectEqual(next, f.line);
            next += 1;
            try testing.expectEqual(types.FactOpinion{ .matched = 1 }, f.opinion);
        },
        .report => {},
    };
    try testing.expectEqual(line + n, next);
}

test "each block written in place has its own line's opinion, however many the next commit holds" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    // A database's pages: every other block, out of order, then those between, then some again.
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
    for (0..1000) |i| r.b.onDiskEvent(ev(0, fileFact(.write, 11, 4000 - 2 * i)));
    for (0..1000) |i| r.b.onDiskEvent(ev(0, fileFact(.write, 11, 2001 + 2 * i)));
    for (0..10) |i| r.b.onDiskEvent(ev(0, fileFact(.write, 11, 3000 + i)));
    r.b.onDiskEvent(ev(5, fileFact(.write, 11, 9)));
    r.b.onDiskEvent(.{ .commit = 5 });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
    try expectEachMatched(r.m, 100, 2011);
}

test "a commit is judged only once every report made before it was read, however many drains that takes" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    // The rings hold more than one drain reads: run A's write comes after 50 others.
    for (0..50) |i| r.k.emit(file, .{ .kind = kind(.write), .pser = 1, .ino = 400 + i, .gen = 1, .dev = 7, .tid = 4 });
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
    r.b.onDiskEvent(ev(5, fileFact(.write, 11, 30)));
    r.b.onDiskEvent(.{ .commit = 5 });
    var drains: u32 = 0;
    while (r.m.ofFact(0) == null) : (drains += 1) {
        try testing.expect(drains < 20);
        // The guest goes on, a report and a commit for each drain: neither holds the first back.
        r.k.emit(file, .{ .kind = kind(.write), .pser = 1, .ino = 500 + drains, .gen = 1, .dev = 7, .tid = 6 + drains });
        _ = r.b.drainRings(&r.reader, r.k.region(), 8);
        r.b.onDiskEvent(.{ .commit = 6 + drains });
        r.b.flushFacts();
        _ = try r.m.decide();
    }
    try testing.expect(drains > 2);
    try testing.expectEqual(types.FactOpinion{ .matched = 1 }, r.m.ofFact(0).?);
}

/// A guest that goes on while the rings are read: as the first record of a file is handed on, a
/// process starts and writes.
const Busy = struct {
    k: *Kernel,
    done: bool = false,

    fn sink(b: *Busy) ring_drain.Sink {
        return .{ .ctx = b, .record = record_ };
    }

    fn record_(ctx: *anyopaque, rec: *const ring_drain.Record) void {
        const b: *Busy = @ptrCast(@alignCast(ctx));
        switch (rec.ring) {
            .file => if (b.done) return,
            .proc => return,
        }
        b.done = true;
        b.k.emit(proc, .{ .kind = kind(.fork), .pser = 300, .tid = 100 });
        b.k.emit(file, .{ .kind = kind(.write), .pser = 300, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
    }
};

test "a process that starts and writes while the rings are read is known by its fork" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    var busy: Busy = .{ .k = &r.k };
    r.b.tap = busy.sink();
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 10, .gen = 1, .dev = 7, .tid = 5 });
    r.drain();
    try testing.expect(busy.done);
    r.drain();
    r.b.onDiskEvent(ev(5, fileFact(.write, 11, 30)));
    r.b.onDiskEvent(.{ .commit = 5 });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
    // Its fork is numbered before its write: it is run A's process.
    try testing.expectEqual(types.FactOpinion{ .matched = 1 }, r.m.ofFact(0).?);
}

/// Has the guest start a process and write from it while a file report is read, `left` times over.
const Starter = struct {
    k: *Kernel,
    left: u32,

    fn sink(s: *Starter) ring_drain.Sink {
        return .{ .ctx = s, .record = record_ };
    }

    fn record_(ctx: *anyopaque, rec: *const ring_drain.Record) void {
        const s: *Starter = @ptrCast(@alignCast(ctx));
        switch (rec.ring) {
            .file => if (s.left == 0) return,
            .proc => return,
        }
        s.left -= 1;
        s.k.emit(proc, .{ .kind = kind(.fork), .pser = 300 + s.left, .tid = 100 });
        s.k.emit(file, .{ .kind = kind(.write), .pser = 300 + s.left, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
    }
};

test "a process is known by its fork before its first write, also while a slot passed over is awaited" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    // A process report reserved and never written is passed over, and its slot awaited from then on.
    const at: usize = @intCast(rd(u64, r.k.buf, 56) + (r.k.seq[proc] % Kernel.n0) * ring_drain.rec_size);
    r.k.emit(proc, .{ .kind = kind(.fork), .pser = 200, .tid = 100 });
    wr(u64, r.k.buf, at, 0);
    for (0..ring_drain.stall_drains_max) |_| r.drain();
    try testing.expectEqual(@as(u64, 1), r.reader.stats.evicted);
    var starter: Starter = .{ .k = &r.k, .left = 4 };
    r.b.tap = starter.sink();
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 10, .gen = 1, .dev = 7, .tid = 5 });
    r.drain();
    r.drain();
    var forked: [4]bool = @splat(false);
    var writes: u32 = 0;
    for (r.reports()) |*rep| switch (rep.body) {
        .fork => |f| if (f.child >= 300) {
            forked[f.child - 300] = true;
        },
        .write => if (rep.pser >= 300) {
            writes += 1;
            try testing.expect(forked[rep.pser - 300]);
        },
        else => {},
    };
    try testing.expectEqual(@as(u32, 4), writes);
}

test "reports the full ring dropped are a gap before any later record says so, and are counted once" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    // The ring was full: the kernel counts three drops in its head, for the next record to carry.
    const h = Kernel.headAt(file);
    wr(u64, r.k.buf, h, rd(u64, r.k.buf, h) | (@as(u64, 3) << 32));
    r.b.onDiskEvent(ev(5, fileFact(.write, 11, 30)));
    r.b.onDiskEvent(.{ .commit = 5 });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
    try testing.expectEqual(types.FactOpinion{ .unattributed = .gap }, r.m.ofFact(0).?);
    // Two more are dropped, and then a record comes with all five.
    const before = r.b.kernelNext();
    wr(u64, r.k.buf, h, rd(u64, r.k.buf, h) & ~(@as(u64, 0xff_ffff) << 32));
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 12, .gen = 1, .dev = 7, .tid = 6, .drops = 5 });
    r.drain();
    try testing.expectEqual(before + 2 + 1, r.b.kernelNext());
}

/// Run B's database, syncing: a write of its own and a commit, at `ts` on the guest's clock.
fn databaseSyncs(r: *Rig, tid: types.Tid, ts: u64) !void {
    r.k.emit(file, .{ .kind = kind(.write), .ts = ts, .pser = 1, .ino = 700, .gen = 1, .dev = 7, .tid = tid });
    r.b.onDiskEvent(ev(tid, fileFact(.write, 700, 7000 + tid)));
    r.b.onDiskEvent(.{ .commit = tid });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
}

test "a write's data that lands 20 s later is the writer's, however many commits another program makes meanwhile" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    const second = std.time.ns_per_s;
    r.k.emit(file, .{ .kind = kind(.write), .ts = 100 * second, .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
    var tid: types.Tid = 5;
    while (tid < 405) : (tid += 1) try databaseSyncs(&r, tid, 100 * second + @as(u64, tid - 5) * second / 20);
    r.b.onDiskEvent(ev(405, fileFact(.write, 11, 30)));
    try databaseSyncs(&r, 405, 120 * second);
    try testing.expectEqual(types.FactOpinion{ .matched = 1 }, r.m.ofFact(r.m.nextFact() - 2).?);
}

test "data written back in place after 33 s is its writer's, when the next commit comes minutes later" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    const second = std.time.ns_per_s;
    r.k.emit(file, .{ .kind = kind(.write), .ts = 100 * second, .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
    // Programs come and go for two minutes, and change no file.
    try databaseSyncs(&r, 5, 100 * second);
    for (0..24) |k| {
        const i: u32 = @intCast(k);
        r.k.emit(proc, .{ .kind = kind(.fork), .ts = (105 + 5 * k) * second, .pser = 900 + i, .tid = 100 });
        r.drain();
        if (i == 6) r.b.onDiskEvent(ev(0, fileFact(.write, 11, 30)));
    }
    try databaseSyncs(&r, 6, 225 * second);
    try testing.expectEqual(types.FactOpinion{ .matched = 1 }, r.m.ofFact(r.m.nextFact() - 2).?);
}

test "a computer paused for an hour does not end the account of what was written before" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    const second = std.time.ns_per_s;
    r.k.emit(file, .{ .kind = kind(.write), .ts = 100 * second, .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
    try databaseSyncs(&r, 5, 101 * second);
    // Its clock goes on an hour later; the data lands with the first commits after.
    try databaseSyncs(&r, 6, 3700 * second);
    r.b.onDiskEvent(ev(7, fileFact(.write, 11, 30)));
    try databaseSyncs(&r, 7, 3705 * second);
    try testing.expectEqual(types.FactOpinion{ .matched = 1 }, r.m.ofFact(r.m.nextFact() - 2).?);
    // A minute of the computer's own time later, a landing is no longer its writer's.
    r.k.emit(file, .{ .kind = kind(.write), .ts = 3706 * second, .pser = 100, .ino = 12, .gen = 1, .dev = 7, .tid = 8 });
    var tid: types.Tid = 8;
    while (tid < 24) : (tid += 1) try databaseSyncs(&r, tid, (3706 + 5 * @as(u64, tid - 8)) * second);
    r.b.onDiskEvent(ev(24, fileFact(.write, 12, 31)));
    try databaseSyncs(&r, 24, 3790 * second);
    try testing.expectEqual(types.FactOpinion{ .unattributed = .no_report }, r.m.ofFact(r.m.nextFact() - 2).?);
}

test "a file the disk source forgot for room leaves the other files' opinions, and calls no one a liar" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    // File 90's blocks are forgotten for a newer file's. Run A writes it and another, and syncs
    // both: 90's data lands in place, said of no file.
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 90, .gen = 1, .dev = 7, .tid = 5 });
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 91, .gen = 1, .dev = 7, .tid = 5 });
    r.drain();
    r.b.onDiskEvent(.{ .gap = .{ .reason = .evicted, .commit = 5, .ino = 90 } });
    r.b.onDiskEvent(ev(5, fileFact(.write, 91, 30)));
    var lone = fileFact(.unowned, 0, 40);
    lone.file = null;
    r.b.onDiskEvent(ev(0, lone));
    r.b.onDiskEvent(.{ .commit = 5 });
    for ([_]u64{ 90, 91 }) |ino| r.k.emit(file, .{ .kind = kind(.sync), .pser = 100, .ino = ino, .gen = 1, .dev = 7, .aux32 = 5, .aux = 2 });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
    try testing.expectEqual(types.FactOpinion{ .matched = 1 }, r.m.ofFact(0).?);
    // Whose block that is, is not known.
    try testing.expectEqual(types.FactOpinion{ .unattributed = .gap }, r.m.ofFact(1).?);
    // Neither 90's write nor its sync is a lie: the disk source could not tell.
    const n = r.m.nextReport();
    try testing.expectEqual(types.ReportOpinion{ .none = .disk_gap }, r.m.ofReport(n - 2).?);
    try testing.expectEqual(types.ReportOpinion.matched, r.m.ofReport(n - 1).?);
    try testing.expectEqual(types.ReportOpinion{ .none = .disk_gap }, r.m.ofReport(n - 4).?);
    // A name made in a directory it forgot may not be said: no lie either.
    r.b.onDiskEvent(.{ .gap = .{ .reason = .table_full, .commit = 6, .ino = 60 } });
    r.k.emit(file, .{ .kind = kind(.create), .pser = 100, .ino = 92, .gen = 1, .dev = 7, .tid = 6, .aux = 60, .text = "here" });
    r.k.emit(file, .{ .kind = kind(.create), .pser = 100, .ino = 93, .gen = 1, .dev = 7, .tid = 6, .aux = 61, .text = "never" });
    r.b.onDiskEvent(.{ .commit = 6 });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
    try testing.expectEqual(types.ReportOpinion{ .none = .disk_gap }, r.m.ofReport(r.m.nextReport() - 2).?);
    try testing.expectEqual(types.ReportOpinion.mismatch, r.m.ofReport(r.m.nextReport() - 1).?);
    // A block written in place that no file held is still a hidden act when nothing was forgotten.
    var other: Rig = undefined;
    try other.init();
    defer other.deinit();
    other.b.onDiskEvent(ev(0, lone));
    other.b.onDiskEvent(.{ .commit = 5 });
    other.b.flushFacts();
    _ = try other.m.decide();
    try testing.expectEqual(types.FactOpinion{ .unattributed = .no_report }, other.m.ofFact(0).?);
}

/// The attributes a `setattr` names (`ATTR_MODE`, `ATTR_SIZE`), as Linux numbers them.
const attr_mode = 1;
const attr_size = 8;

fn modeAndSize(mode: u16, size: u64) u64 {
    return 0o100000 | @as(u64, mode) | (size << 16);
}

test "a mode set right after a write is no lie about the size, which the disk does not hold yet" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    // `echo hi > f; chmod 600 f`: the kernel's report of the mode gives the size too, 3, while the
    // inode on the disk says 0 until the data is written back.
    r.k.emit(file, .{ .kind = kind(.create), .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5, .aux = 2, .text = "f" });
    r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5 });
    r.k.emit(file, .{ .kind = kind(.setattr), .pser = 100, .ino = 11, .gen = 1, .dev = 7, .tid = 5, .aux32 = attr_mode, .aux = modeAndSize(0o600, 3) });
    var made = fileFact(.create, 11, 4);
    made.mode = 0o100600;
    made.entry = .{ .parent = 2, .name = try .of("f") };
    r.b.onDiskEvent(ev(5, made));
    r.b.onDiskEvent(.{ .commit = 5 });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
    const n = r.m.nextReport();
    try testing.expectEqual(types.ReportOpinion.matched, r.m.ofReport(n - 1).?);
    try testing.expectEqual(types.ReportOpinion.matched, r.m.ofReport(n - 3).?);
    try testing.expectEqual(types.FactOpinion{ .matched = 1 }, r.m.ofFact(0).?);
}

test "a file mapped to be written and synced with no change is no lie: a mapping is not a write" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    // Three files mapped shared; a page of the second is written through its mapping.
    for ([_]u64{ 72, 70, 71 }) |ino| r.k.emit(file, .{ .kind = kind(.mmap_shared), .pser = 100, .ino = ino, .gen = 1, .dev = 7, .tid = 5, .aux32 = 3 });
    r.k.emit(file, .{ .kind = kind(.mmap_write), .pser = 100, .ino = 71, .gen = 1, .dev = 7, .tid = 5 });
    for ([_]u64{ 70, 71 }) |ino| r.k.emit(file, .{ .kind = kind(.sync), .pser = 100, .ino = ino, .gen = 1, .dev = 7, .aux32 = 5, .aux = 4 });
    r.b.onDiskEvent(.{ .commit = 5 });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
    const n = r.m.nextReport();
    try testing.expectEqual(types.ReportOpinion{ .none = .nothing_to_compare }, r.m.ofReport(n - 2).?);
    // The page written never reached the disk: that is one.
    try testing.expectEqual(types.ReportOpinion.mismatch, r.m.ofReport(n - 1).?);
    try testing.expectEqual(types.ReportOpinion.mismatch, r.m.ofReport(n - 3).?);
    // What lands in the third, which nothing synced, was written through its mapping.
    r.b.onDiskEvent(ev(6, fileFact(.write, 72, 30)));
    r.b.onDiskEvent(.{ .commit = 6 });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
    try testing.expectEqual(types.FactOpinion{ .matched = 1 }, r.m.ofFact(0).?);
}

test "a file made in a directory the disk source forgot is a gap, not a hidden act" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    r.b.onDiskEvent(.{ .gap = .{ .reason = .evicted, .commit = 5, .ino = 60 } });
    r.k.emit(file, .{ .kind = kind(.create), .pser = 100, .ino = 92, .gen = 1, .dev = 7, .tid = 5, .aux = 60, .text = "here" });
    // Its inode is said, with no name, and the directory's own change.
    var made = fileFact(.create, 92, 4);
    made.metadata = true;
    r.b.onDiskEvent(ev(5, made));
    var dir = fileFact(.change, 60, 4);
    dir.what.mtime = true;
    dir.metadata = true;
    r.b.onDiskEvent(ev(5, dir));
    r.b.onDiskEvent(.{ .commit = 5 });
    r.drain();
    r.b.flushFacts();
    _ = try r.m.decide();
    try testing.expectEqual(types.FactOpinion{ .unattributed = .gap }, r.m.ofFact(0).?);
    try testing.expectEqual(types.FactOpinion{ .unattributed = .gap }, r.m.ofFact(1).?);
}

/// What came of one pass over both rings while the process ring holds a fork whose slot is reserved
/// and not written yet, and `writes` file reports wait behind it; the fork is written after that pass,
/// as its vCPU goes on.
fn stalledFork(writes: usize) !struct { evicted: u64, fork_heard: bool, lost: usize, author_unknown: bool } {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try launchA(&r);
    const at: usize = @intCast(rd(u64, r.k.buf, 56) + (r.k.seq[proc] % Kernel.n0) * ring_drain.rec_size);
    r.k.emit(proc, .{ .kind = kind(.fork), .pser = 300, .tid = 100 });
    const commit = rd(u64, r.k.buf, at);
    wr(u64, r.k.buf, at, 0);
    for (0..writes) |i| r.k.emit(file, .{ .kind = kind(.write), .pser = 100, .ino = 10 + i, .gen = 1, .dev = 7, .tid = 5 });
    r.drain();
    wr(u64, r.k.buf, at, commit);
    r.drain();
    r.k.emit(proc, .{ .kind = kind(.fork), .pser = 301, .tid = 100 });
    r.drain();
    var heard = false;
    for (r.reports()) |*rep| switch (rep.body) {
        .fork => |f| if (f.child == 300) {
            heard = true;
        },
        else => {},
    };
    const info = try r.m.counts.infoConst(r.b.count);
    return .{ .evicted = r.reader.stats.evicted, .fork_heard = heard, .lost = r.gaps().len, .author_unknown = info.lifecycle_gap != null };
}

test "a process report still being written during one pass is read by the next, however many file reports wait behind it" {
    for ([_]usize{ 0, 6, 7, 60 }) |writes| {
        const got = try stalledFork(writes);
        errdefer std.debug.print("{d} file reports: {any}\n", .{ writes, got });
        try testing.expect(got.fork_heard);
        try testing.expectEqual(@as(u64, 0), got.evicted);
        try testing.expectEqual(@as(usize, 0), got.lost);
        try testing.expect(!got.author_unknown);
    }
}

test "an address in the bytes the kernel gives it in reads as its numbers" {
    // 192.0.2.7, and the sixteen bytes 0 to 15 in their two halves.
    try testing.expectEqual(0xffff_c000_0207, rm.v4Of(0x0702_00c0));
    try testing.expectEqual(0x0001_0203_0405_0607_0809_0a0b_0c0d_0e0f, rm.v6Of(0x0706_0504_0302_0100, 0x0f0e_0d0c_0b0a_0908));
}
