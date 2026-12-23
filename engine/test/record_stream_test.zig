//! The lines of a computer's sources, sent by the helper's link (`managed_record.zig`) to a live
//! engine over `{data}/run/record.sock` (`record_server.zig`), and read back through the engine's
//! reads: the record, its checkpoints' cutoffs, receipts, their export and the hosts of a
//! computer (`lines-bypass-the-core`, `sources-number-their-lines-v2`).

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const receipts = @import("receipts");
const recorder = @import("recorder");
const loop = @import("loop");
const client = @import("client");
const support = @import("support");
const runner = @import("helper_runner");
const daemon = @import("helper_daemon");
const storage = @import("storage");

const api = engine.api;
const sys = io.sys;
const socket = io.socket;
const rec = runner.managed_record;
const ring_drain = daemon.ring_drain;
const testing = std.testing;
const gpa = testing.allocator;

const secret_value = "streamsecretvalue77";

/// An engine on a directory of the test, with a Keychain in memory.
const Bench = struct {
    tmp: support.TmpDir,
    mock: drivers.MockDriver = .{},
    kc: io.keychain.Memory = .init(gpa),
    kc_iface: io.keychain.Keychain = undefined,
    driver: drivers.Driver = undefined,
    running: ?*support.Running = null,
    reads: ?*client.ReadClient = null,
    calls: ?*client.Client = null,

    /// Starts the engine with the mock driver, or with `driver`.
    fn start(self: *Bench, name: []const u8, driver: ?drivers.Driver) !void {
        return self.startIdle(name, driver, 10 * 60 * 1000);
    }

    /// As `start`, a peer that sends nothing for `idle_ms` closed.
    fn startIdle(self: *Bench, name: []const u8, driver: ?drivers.Driver, idle_ms: u32) !void {
        self.kc_iface = self.kc.keychain();
        self.driver = driver orelse self.mock.driver();
        self.tmp = try support.TmpDir.make(name);
        self.running = try support.Running.start(gpa, .{ .data = self.tmp.path(), .driver = driver orelse self.mock.driver(), .clock_interval_ms = 3_600_000, .keychain = &self.kc_iface, .idle_timeout_ms = idle_ms, .ops = &support.no_flush_sys });
        self.reads = try client.ReadClient.open(gpa, self.tmp.path(), .{});
        self.calls = try client.Client.open(gpa, self.tmp.path(), .{});
    }

    fn deinit(self: *Bench) void {
        if (self.calls) |c| c.close();
        if (self.reads) |r| r.close();
        if (self.running) |r| r.stop(gpa) catch |err| std.debug.print("stop: {t}\n", .{err});
        self.tmp.remove();
        self.kc.deinit();
    }

    fn call(self: *Bench, c: api.MutationCall) !void {
        const got = try self.calls.?.call(&c);
        try testing.expect(got == .accepted);
        try waitIdle(self.tmp.path());
    }

    fn setupMain(self: *Bench) !u64 {
        const got = try self.calls.?.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
        try waitIdle(self.tmp.path());
        return @backingInt(got.accepted.computer.computer);
    }

    /// As `setupMain`, the computer started: its helper may run from here on.
    fn startMain(self: *Bench) !u64 {
        const main = try self.setupMain();
        try self.call(.{ .computers = .{ .start = .{ .computer = @fromBackingInt(main) } } });
        return main;
    }

    /// Stops the engine, and starts another on the same data and the same driver.
    fn restart(self: *Bench) !void {
        try self.stopEngine();
        try self.startEngine();
    }

    fn stopEngine(self: *Bench) !void {
        self.calls.?.close();
        self.calls = null;
        self.reads.?.close();
        self.reads = null;
        const r = self.running.?;
        self.running = null;
        try r.stop(gpa);
    }

    fn startEngine(self: *Bench) !void {
        self.running = try support.Running.start(gpa, .{ .data = self.tmp.path(), .driver = self.driver, .clock_interval_ms = 3_600_000, .keychain = &self.kc_iface, .ops = &support.no_flush_sys });
        self.reads = try client.ReadClient.open(gpa, self.tmp.path(), .{});
        self.calls = try client.Client.open(gpa, self.tmp.path(), .{});
    }

    /// Every line of `computer`'s record, as `record.query` hands them out, page after page.
    fn record(self: *Bench, arena: std.mem.Allocator, computer: u64) ![]const u8 {
        var all: std.ArrayList(u8) = .empty;
        var after: ?u64 = null;
        while (true) {
            const q: api.RecordQuery = .{ .computer = @fromBackingInt(computer), .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = 500, .after_seq = after };
            const r = try self.reads.?.readReply(&.{ .record = .{ .query = q } });
            defer gpa.destroy(r);
            const page = switch (client.replyAs(.record_query, r)) {
                .answer => |p| p,
                .refused, .other => return error.TestUnexpectedResult,
            };
            try all.appendSlice(arena, page.lines.slice());
            after = page.next_seq orelse break;
        }
        return all.items;
    }
};

/// Lines of `text` that hold every one of `needles`.
fn linesWith(text: []const u8, needles: []const []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        for (needles) |needle| {
            if (std.mem.indexOf(u8, line, needle) == null) break;
        } else n += 1;
    }
    return n;
}

/// The longest a test waits for what must come. On a disk that other programs keep busy, one
/// rename of the engine's has taken ten seconds.
const wait_max_ns = 60 * std.time.ns_per_s;

/// Waits until the engine of the data folder `data` has nothing under way.
fn waitIdle(data: []const u8) !void {
    const deadline = (try sys.tryAwakeNs()) + wait_max_ns;
    while (true) return support.waitIdle(data) catch |err| switch (err) {
        error.Timeout => if ((try sys.tryAwakeNs()) < deadline) continue else err,
        else => err,
    };
}

/// Waits until the recorder acknowledged every line of each of `streams`.
fn waitHeld(link: *rec.Link, streams: []const rec.Stream) !void {
    const deadline = (try sys.tryAwakeNs()) + wait_max_ns;
    var backoff: support.Backoff = .{};
    while ((try sys.tryAwakeNs()) < deadline) {
        var all = true;
        for (streams) |s| {
            const n = link.snapshot(s);
            if (!n.welcomed or n.acked != n.next_n - 1 or n.len != 0) all = false;
        }
        if (all) return;
        backoff.wait();
    }
    return error.Timeout;
}

/// A line of the boundary as `boundary.record.Record` writes it.
fn boundary(link: *rec.Link, comptime fields: []const u8) void {
    const hook = link.boundaryHook();
    hook.line_fn(hook.ctx, "{\"t\":1,\"computer\":\"00000000000000aa\"," ++ fields ++ "}\n");
}

fn kernelRecord(kind: ring_drain.Kind, pser: u32, text: []const u8, gap_before: u32) ring_drain.Record {
    return .{
        .ring = .proc,
        .seq = 0,
        .kind = kind,
        .flags = 0,
        .gap_before = gap_before,
        .gap_more = false,
        .generation = 0,
        .stale = false,
        .ts = 0,
        .pid = 42,
        .pser = pser,
        .ino = 0,
        .gen = 0,
        .tid = 3,
        .dev = 0,
        .aux32 = 0,
        .aux = 0,
        .text = text,
        .text_whole = true,
        .passed_over_before = 0,
    };
}

fn fileFact(ino: u64, size: u64) storage.observer.Event {
    return .{ .fact = .{ .commit = 7, .fact = .{ .op = .create, .file = .{ .dev = 1, .ino = ino, .gen = 1 }, .size = size }, .checksum_unchecked = false } };
}

const all_streams = [_]rec.Stream{ .boundary, .disk_tap, .kernel_ring, .program_account };

test "of the reasons the helper's observer gives, the log written back alone is no loss to who reads the record" {
    const observer = @import("storage").observer;
    for (std.enums.values(observer.GapReason)) |reason| {
        try testing.expectEqual(reason != .written_back, @import("engine").api.StoredKind.diskGapIsLoss(@tagName(reason)));
    }
}

test "a helper's lines reach the record over record.sock: facts, reports, gaps, a secret's value replaced, cutoffs, receipts and hosts" {
    var b: Bench = .{ .tmp = undefined };
    try b.start("record-stream", null);
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main = try b.setupMain();
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    try b.call(.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value = try api.SecretValue.init(secret_value) } } });

    const link = try rec.Link.create(gpa, b.tmp.path(), main, .{ .retry_ms = 20, .heartbeat_ms = 200 });
    var link_alive = true;
    defer if (link_alive) link.destroy();
    try link.start();

    // Before the first checkpoint.
    boundary(link, "\"kind\":\"connection\",\"id\":1,\"host\":\"pypi.org\",\"address\":\"151.101.0.223:443\",\"way\":\"passed\",\"ech\":false,\"sent\":120,\"received\":4096");
    boundary(link, "\"kind\":\"connection\",\"id\":2,\"host\":\"evil.example\",\"address\":\"10.0.0.9:443\",\"way\":\"refused\",\"why\":\"not-allowed\",\"ech\":false");
    boundary(link, "\"kind\":\"model\",\"id\":3,\"request\":1,\"side\":\"reply\",\"fact\":\"tool_use Bash ls\"");
    boundary(link, "\"kind\":\"model\",\"id\":3,\"request\":1,\"side\":\"request\",\"fact\":\"model claude-x tokens 12\"");
    // Unverified program account (B6): must land as a report on its own inside stream, never a fact.
    boundary(link, "\"kind\":\"model\",\"id\":3,\"request\":1,\"side\":\"request\",\"fact\":\"program.messages=3\"");
    // The value of a secret the boundary did not know of: the recorder's filter takes it out.
    boundary(link, "\"kind\":\"first-seen-host\",\"host\":\"" ++ secret_value ++ ".example\"");
    _ = link.diskEvent(fileFact(12, 5), null);
    _ = link.diskEvent(.{ .gap = .{ .reason = .table_full, .block = 9 } }, null);
    const tap = link.kernelTap();
    const exec = kernelRecord(.exec, 7, "make\x00all\x00", 0);
    tap.record(tap.ctx, &exec);
    // Two records the kernel dropped before this one: an exact gap of two.
    const exit = kernelRecord(.exit, 7, "", 2);
    tap.record(tap.ctx, &exit);
    try waitHeld(link, &all_streams);

    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = try api.Label.init("first") } } });
    // After it.
    boundary(link, "\"kind\":\"connection\",\"id\":4,\"host\":\"files.pythonhosted.org\",\"address\":\"151.101.1.63:443\",\"way\":\"passed\",\"ech\":false,\"sent\":80,\"received\":900");
    boundary(link, "\"kind\":\"closed\",\"id\":4,\"host\":\"files.pythonhosted.org\",\"requests\":2,\"sent\":80,\"received\":900");
    _ = link.diskEvent(fileFact(13, 77), null);
    try waitHeld(link, &all_streams);
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = try api.Label.init("second") } } });

    const text = try b.record(arena, main);
    // The boundary's facts, as the receipts read them.
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"host_reached\"", "\"is\":\"fact\"", "\"host\":\"pypi.org\"", "\"way\":\"passed\"", "\"bytes_out\":120", "\"bytes_in\":4096" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"host_reached\"", "\"host\":\"evil.example\"", "\"way\":\"refused\"", "\"denied\":true" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"host_reached\"", "\"host\":\"files.pythonhosted.org\"", "\"way\":\"closed\"", "\"requests\":2" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"tool_call\"", "\"fact\":\"tool_use Bash ls\"" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"model_call\"", "\"side\":\"request\"" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"program_account\"", "\"is\":\"report\"", "\"inside\":\"cli_report\"" }));
    try testing.expectEqual(@as(usize, 0), linesWith(text, &.{ "\"kind\":\"program_account\"", "\"is\":\"fact\"" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"first_seen_host\"", "\"outside\":\"boundary\"" }));
    // The disk tap's.
    try testing.expectEqual(@as(usize, 2), linesWith(text, &.{ "\"kind\":\"file_change\"", "\"outside\":\"disk_tap\"", "\"op\":\"create\"", "\"is\":\"fact\"" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"disk_gap\"", "\"reason\":\"table_full\"" }));
    // The kernel's reports, and the two it dropped as a gap of exactly two.
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"process\"", "\"is\":\"report\"", "\"inside\":\"kernel_ring\"", "\"op\":\"exec\"", "\"argv\":[\"make\",\"all\"]" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"process\"", "\"is\":\"report\"", "\"op\":\"exit\"" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"gap\"", "\"first\":2", "\"missing\":2" }));
    // Every count opened with a mark naming its source.
    try testing.expectEqual(@as(usize, 4), linesWith(text, &.{ "\"mark\":\"count_open\"", "\"source_version\":1" }));
    // The secret's value never reached the record.
    try testing.expect(std.mem.indexOf(u8, text, secret_value) == null);
    // Each checkpoint names the last line of each count before its moment.
    try testing.expectEqual(@as(usize, 2), linesWith(text, &.{ "\"kind\":\"computer_checkpoint\"", "\"source_counts\":[" }));

    // The receipt between the two checkpoints holds the facts after the first, and none before.
    const r = try b.reads.?.readReply(&.{ .receipts = .{ .get = .{ .between = .{ .computer = @fromBackingInt(main), .from = @fromBackingInt(1), .to = @fromBackingInt(2) } } } });
    defer gpa.destroy(r);
    const receipt = switch (client.replyAs(.receipts_get, r)) {
        .answer => |x| x,
        .refused, .other => return error.TestUnexpectedResult,
    };
    var host_facts: usize = 0;
    var file_facts: usize = 0;
    for (receipt.facts.constSlice()) |f| switch (f.kind) {
        .host_reached => host_facts += 1,
        .file_change => file_facts += 1,
        .model_call, .tool_call, .gap => {},
    };
    try testing.expectEqual(@as(usize, 2), host_facts);
    try testing.expectEqual(@as(usize, 1), file_facts);
    // Its export holds the lines of its span.
    const got = try b.reads.?.read(&.{ .receipts = .{ .@"export" = .{ .target = .{ .between = .{ .computer = @fromBackingInt(main), .from = @fromBackingInt(1), .to = @fromBackingInt(2) } }, .format = .markdown, .include_record = true, .include_diffs = false, .dest_path = null } } });
    defer got.deinit(gpa);
    const exported = switch (got) {
        .bytes => |t| t,
        .reply => return error.TestUnexpectedResult,
    };
    try testing.expect(std.mem.indexOf(u8, exported, "files.pythonhosted.org") != null);
    try testing.expect(std.mem.indexOf(u8, exported, "pypi.org\"") == null);
    try testing.expect(std.mem.indexOf(u8, exported, secret_value) == null);

    // The hosts the boundary saw the computer reach, and refused it.
    const hr = try b.reads.?.readReply(&.{ .network = .{ .list_hosts = .{ .computer = @fromBackingInt(main) } } });
    defer gpa.destroy(hr);
    const lists = switch (client.replyAs(.network_list_hosts, hr)) {
        .answer => |x| x,
        .refused, .other => return error.TestUnexpectedResult,
    };
    try expectHosts(&.{ "pypi.org", "files.pythonhosted.org" }, lists.seen.constSlice());
    try expectHosts(&.{"evil.example"}, lists.denied.constSlice());
    try expectHosts(&.{}, lists.allowed.constSlice());
    // With the mock driver: no SSH, and no file changes to compare checkpoints by.
    try expectRefused(&b, .{ .computers = .{ .ssh_info = .{ .computer = @fromBackingInt(main) } } }, .not_supported_in_mvp);
    try expectRefused(&b, .{ .checkpoints = .{ .diff = .{ .computer = @fromBackingInt(main), .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = null } } }, .not_supported_in_mvp);
    const got_main = try b.reads.?.readReply(&.{ .computers = .{ .get = .{ .computer = @fromBackingInt(main) } } });
    defer gpa.destroy(got_main);
    switch (client.replyAs(.computers_get, got_main)) {
        .answer => |row| try testing.expectEqual(@as(usize, 0), row.ssh_alias.slice().len),
        .refused, .other => return error.TestUnexpectedResult,
    }

    // The link stops: each count ends with its final number.
    link.destroy();
    link_alive = false;
    const ended = try b.record(arena, main);
    try testing.expectEqual(@as(usize, all_streams.len), linesWith(ended, &.{"\"mark\":\"count_end\""}));
    try testing.expectEqual(@as(usize, 0), linesWith(ended, &.{"\"cause\":\"source_died\""}));
}

fn expectHosts(want: []const []const u8, got: []const api.Host) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g.slice());
}

fn expectRefused(b: *Bench, call: api.ReadCall, code: api.ErrorCode) !void {
    const r = try b.reads.?.readReply(&call);
    defer gpa.destroy(r);
    switch (r.*) {
        .refused => |c| try testing.expectEqual(code, c),
        else => return error.TestUnexpectedResult,
    }
}

/// One frame to the recorder: its envelope and a frame of `recorder.counts`.
fn sendFrame(fd: sys.Fd, computer: u64, origin: [2]u8, frame: []const u8) !void {
    var buf: [256]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], @intCast(10 + frame.len), .little);
    std.mem.writeInt(u64, buf[4..12], computer, .little);
    buf[12] = origin[0];
    buf[13] = origin[1];
    @memcpy(buf[14..][0..frame.len], frame);
    try socket.sendAll(fd, buf[0 .. 14 + frame.len]);
}

/// An answer of the recorder as the link carries it: for `computer` and `origin`, what it is and
/// its first two numbers.
fn readAnswer(fd: sys.Fd, computer: u64, origin: [2]u8) !struct { what: u8, a: u64, b: u64 } {
    var reply: [rec.reply_size]u8 = undefined;
    try testing.expectEqual(reply.len, try socket.recvFull(fd, &reply));
    try testing.expectEqual(@as(u32, rec.reply_body_size), std.mem.readInt(u32, reply[0..4], .little));
    try testing.expectEqual(computer, std.mem.readInt(u64, reply[4..12], .little));
    try testing.expectEqualSlices(u8, &origin, reply[12..14]);
    return .{ .what = reply[14], .a = std.mem.readInt(u64, reply[15..23], .little), .b = std.mem.readInt(u64, reply[23..31], .little) };
}

fn hello(buf: *[21]u8, process: u64) []const u8 {
    buf[0] = 1;
    std.mem.writeInt(u64, buf[1..9], process, .little);
    std.mem.writeInt(u32, buf[9..13], 1, .little);
    std.mem.writeInt(u64, buf[13..21], 0, .little);
    return buf;
}

test "a source whose process ends without its final number leaves a gap of unknown size; a frame of no computer, or as the recorder, is refused" {
    var b: Bench = .{ .tmp = undefined };
    try b.start("record-died", null);
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main = try b.setupMain();
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/run/record.sock", .{b.tmp.path()});
    const probe = [2]u8{ 1, 1 };

    {
        const fd = try socket.connect(path);
        defer sys.close(fd);
        socket.setTimeouts(fd, 5000);
        var h: [21]u8 = undefined;
        try sendFrame(fd, main, probe, hello(&h, 77));
        const welcome = try readAnswer(fd, main, probe);
        try testing.expectEqual(@as(u8, 1), welcome.what);
        const count = welcome.a;
        var line: [64]u8 = undefined;
        line[0] = 2;
        std.mem.writeInt(u64, line[1..9], count, .little);
        std.mem.writeInt(u64, line[9..17], 1, .little);
        line[17] = 4;
        @memcpy(line[18..22], "note");
        @memcpy(line[22..29], "{\"x\":1}");
        try sendFrame(fd, main, probe, line[0..29]);
        const ack = try readAnswer(fd, main, probe);
        try testing.expectEqual(@as(u8, 2), ack.what);
        try testing.expectEqual(count, ack.a);
        try testing.expectEqual(@as(u64, 1), ack.b);
        // The process ends here, its count not ended.
    }
    const deadline = (try sys.tryAwakeNs()) + 5 * std.time.ns_per_s;
    var backoff: support.Backoff = .{};
    while (true) {
        const text = try b.record(arena, main);
        if (linesWith(text, &.{ "\"kind\":\"gap\"", "\"cause\":\"source_died\"", "\"after\":1", "\"missing\":null" }) == 1) break;
        if ((try sys.tryAwakeNs()) > deadline) return error.Timeout;
        backoff.wait();
    }
    try testing.expectEqual(@as(usize, 1), linesWith(try b.record(arena, main), &.{ "\"kind\":\"note\"", "\"is\":\"report\"", "\"inside\":\"probe\"" }));

    // A computer the engine does not hold, and a source that claims to be the recorder: closed
    // before anything is written.
    for ([_]struct { u64, [2]u8 }{ .{ main + 1000, probe }, .{ main, .{ 0, 3 } }, .{ main, .{ 2, 0 } } }) |bad| {
        const fd = try socket.connect(path);
        defer sys.close(fd);
        socket.setTimeouts(fd, 5000);
        var h: [21]u8 = undefined;
        try sendFrame(fd, bad[0], bad[1], hello(&h, 78));
        var reply: [rec.reply_size]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try socket.recvFull(fd, &reply));
    }
    // Only the probe's count was ever opened.
    try testing.expectEqual(@as(usize, 1), linesWith(try b.record(arena, main), &.{"\"mark\":\"count_open\""}));
}

/// A driver's SSH for the test: every name an alias, through Ravine's entries file.
fn testSshInfo(_: *anyopaque, _: engine.core.ids.ComputerId, name: []const u8) ?api.SshInfo {
    var cmd: [64]u8 = undefined;
    return .{
        .ssh_alias = api.SshAlias.init(name) catch return null,
        .user = api.SshUser.init("ravine") catch return null,
        .config_installed = false,
        .ssh_command = api.SshCommand.init(std.fmt.bufPrint(&cmd, "ssh -F entries {s}", .{name}) catch return null) catch return null,
    };
}

fn testSshAlias(_: *anyopaque, _: engine.core.ids.ComputerId, name: []const u8) ?api.SshAlias {
    return api.SshAlias.init(name) catch null;
}

fn diskFact(op: @import("matcher").types.FileOp, ino: u64, size: u64) storage.observer.Event {
    return .{ .fact = .{ .commit = 7, .fact = .{ .op = op, .file = .{ .dev = 1, .ino = ino, .gen = 1 }, .size = size }, .checksum_unchecked = false } };
}

/// `ev`, of the transaction after those `diskFact` is of.
fn nextCommit(ev: storage.observer.Event) storage.observer.Event {
    var next = ev;
    next.fact.commit += 1;
    return next;
}

test "a driver with SSH and the disk tap: ssh_info, the alias, and checkpoints compared by the file changes between them" {
    var b: Bench = .{ .tmp = undefined };
    var d = b.mock.driver();
    d.ssh_info_fn = testSshInfo;
    d.ssh_alias_fn = testSshAlias;
    d.supports_diff = true;
    try b.start("record-diff", d);
    defer b.deinit();
    const main = try b.setupMain();

    const r = try b.reads.?.readReply(&.{ .computers = .{ .ssh_info = .{ .computer = @fromBackingInt(main) } } });
    defer gpa.destroy(r);
    switch (client.replyAs(.computers_ssh_info, r)) {
        .answer => |info| {
            try testing.expectEqualStrings("main", info.ssh_alias.slice());
            try testing.expectEqualStrings("ssh -F entries main", info.ssh_command.slice());
        },
        .refused, .other => return error.TestUnexpectedResult,
    }
    const l = try b.reads.?.readReply(&.{ .computers = .{ .list = {} } });
    defer gpa.destroy(l);
    switch (client.replyAs(.computers_list, l)) {
        .answer => |list| try testing.expectEqualStrings("main", list.rows.constSlice()[0].ssh_alias.slice()),
        .refused, .other => return error.TestUnexpectedResult,
    }

    const link = try rec.Link.create(gpa, b.tmp.path(), main, .{ .retry_ms = 20, .heartbeat_ms = 200 });
    defer link.destroy();
    try link.start();
    _ = link.diskEvent(diskFact(.create, 12, 5), null);
    _ = link.diskEvent(diskFact(.create, 13, 1), null);
    try waitHeld(link, &.{.disk_tap});
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } });
    _ = link.diskEvent(diskFact(.write, 12, 9), null);
    _ = link.diskEvent(diskFact(.unlink, 13, 0), null);
    _ = link.diskEvent(diskFact(.create, 15, 4), null);
    // Made and gone between the two: no row.
    _ = link.diskEvent(diskFact(.create, 16, 2), null);
    _ = link.diskEvent(nextCommit(diskFact(.unlink, 16, 0)), null);
    // A name linked to a file is a path made.
    _ = link.diskEvent(nextCommit(diskFact(.link, 18, 6)), null);
    try waitHeld(link, &.{.disk_tap});
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } });
    // After the second: no row either.
    _ = link.diskEvent(diskFact(.create, 17, 2), null);
    try waitHeld(link, &.{.disk_tap});
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } });

    const Want = struct { path: []const u8, kind: api.DiffKind, before: ?u64, after: ?u64 };
    const want = [_]Want{
        .{ .path = "<inode 12>", .kind = .changed, .before = 5, .after = 9 },
        .{ .path = "<inode 13>", .kind = .removed, .before = 1, .after = null },
        .{ .path = "<inode 15>", .kind = .added, .before = null, .after = 4 },
        .{ .path = "<inode 18>", .kind = .added, .before = null, .after = 6 },
    };
    for ([_]?u32{ null, 1 }) |after| {
        const dr = try b.reads.?.readReply(&.{ .checkpoints = .{ .diff = .{ .computer = @fromBackingInt(main), .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = after } } });
        defer gpa.destroy(dr);
        const rows = switch (client.replyAs(.checkpoints_diff, dr)) {
            .answer => |x| x.rows.constSlice(),
            .refused, .other => return error.TestUnexpectedResult,
        };
        const from: usize = if (after) |a| a else 0;
        try testing.expectEqual(want.len - from, rows.len);
        for (want[from..], rows) |w, row| {
            try testing.expectEqualStrings(w.path, row.path.slice());
            try testing.expectEqual(w.kind, row.kind);
            try testing.expectEqual(w.before, row.size_before);
            try testing.expectEqual(w.after, row.size_after);
        }
    }
    try expectRefused(&b, .{ .checkpoints = .{ .diff = .{ .computer = @fromBackingInt(main), .from = @fromBackingInt(1), .to = @fromBackingInt(9), .after = null } } }, .unknown_checkpoint);
}

/// What the engine says of the files that differ between checkpoints `from` and `to` of
/// `computer`: what is missing of them first, then the inodes of the files added.
const Told = struct {
    gaps: []const []const u8,
    added: []const u64,

    fn of(b: *Bench, arena: std.mem.Allocator, computer: u64, from: u64, to: u64) !Told {
        const d: api.Diff = .{ .computer = @fromBackingInt(computer), .from = @fromBackingInt(from), .to = @fromBackingInt(to), .after = null };
        // Another reading of the same diff, left at its first page.
        var left = client.Pages(.checkpoints_diff).init(b.reads.?, d);
        defer left.deinit();
        _ = try left.next();
        var gaps: std.ArrayList([]const u8) = .empty;
        switch (try client.diffGaps(b.reads.?, &d)) {
            .ok => |found| for (found.?.facts.constSlice()) |*f| {
                try testing.expectEqual(api.FactKind.gap, f.kind);
                try gaps.append(arena, try arena.dupe(u8, f.text.slice()));
            },
            .refused => return error.TestUnexpectedResult,
        }
        var added: std.ArrayList(u64) = .empty;
        var pages = client.Pages(.checkpoints_diff).init(b.reads.?, d);
        defer pages.deinit();
        while (try pages.next()) |got| for (got.ok.rows.constSlice()) |*row| {
            try testing.expectEqual(api.DiffKind.added, row.kind);
            const path = row.path.slice();
            try added.append(arena, try std.fmt.parseInt(u64, path["<inode ".len .. path.len - 1], 10));
        };
        return .{ .gaps = gaps.items, .added = added.items };
    }
};

/// While held, the link keeps the disk tap's lines, as when the recorder is behind.
fn holdDisk(link: *rec.Link, held: bool) void {
    link.mutex.lock();
    link.streams[1].welcomed = !held;
    link.mutex.unlock();
    link.wake.signal();
}

fn diffDriver(b: *Bench) drivers.Driver {
    var d = b.mock.driver();
    d.supports_diff = true;
    return d;
}

test "a checkpoint's diff and receipt hold the files it holds though their lines come after its own, say so until they come, and the next holds none of them" {
    var b: Bench = .{ .tmp = undefined };
    try b.start("record-late", diffDriver(&b));
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main = try b.startMain();
    const link = try rec.Link.create(gpa, b.tmp.path(), main, .{ .retry_ms = 20, .heartbeat_ms = 200, .moments = true });
    defer link.destroy();
    link.diskAt(0);
    try link.start();
    try waitHeld(link, &.{.disk_tap});
    link.diskAt(1);
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } });
    try waitHeld(link, &.{.disk_tap});

    // The recorder is behind: the helper holds the lines of these files while checkpoint 2 is
    // taken, and its line is written.
    holdDisk(link, true);
    for (20..30) |ino| _ = link.diskEvent(diskFact(.create, ino, 1), null);
    link.diskAt(2);
    // Made after the moment, before the checkpoint's line.
    _ = link.diskEvent(diskFact(.create, 40, 1), null);
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = try api.Label.init("late") } } });
    {
        const told = try Told.of(&b, arena, main, 1, 2);
        try testing.expectEqual(@as(usize, 0), told.added.len);
        try testing.expectEqual(@as(usize, 1), told.gaps.len);
        try testing.expectEqualStrings("{\"missing\":null,\"cause\":\"not_yet_recorded\",\"source\":{\"outside\":\"disk_tap\"}}", told.gaps[0]);
    }
    holdDisk(link, false);
    try waitHeld(link, &.{.disk_tap});
    const two = try Told.of(&b, arena, main, 1, 2);
    try testing.expectEqualSlices(u64, &.{ 20, 21, 22, 23, 24, 25, 26, 27, 28, 29 }, two.added);
    try testing.expectEqual(@as(usize, 0), two.gaps.len);
    link.diskAt(3);
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } });
    try waitHeld(link, &.{.disk_tap});
    const three = try Told.of(&b, arena, main, 2, 3);
    try testing.expectEqualSlices(u64, &.{40}, three.added);
    try testing.expectEqual(@as(usize, 0), three.gaps.len);

    // The receipt holds them too, and ends with the checkpoint's own line.
    const r = try b.reads.?.readReply(&.{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(2) } } });
    defer gpa.destroy(r);
    const receipt = switch (client.replyAs(.receipts_get, r)) {
        .answer => |x| x,
        .refused, .other => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(usize, 10), receipt.facts.len);
    try testing.expectEqualStrings("Until checkpoint 2, late", receipt.summary.title.slice());
}

/// While held, the link keeps the lines of every source.
fn holdAll(link: *rec.Link, held: bool) void {
    link.mutex.lock();
    for (&link.streams) |*s| s.welcomed = !held;
    link.mutex.unlock();
    link.wake.signal();
}

/// What the receipt of checkpoint `id` says of a program that started, called a tool, reached a host
/// and wrote a file: the letters of the hosts, tools, programs and files it lists, sorted, then the
/// sources it says are missing lines.
fn receiptLetters(b: *Bench, arena: std.mem.Allocator, computer: u64, id: u64) ![]const u8 {
    const lines = try receipts.parseLines(arena, try b.record(arena, computer));
    const r = try receipts.receiptAlongOf(arena, "c1", lines, try receipts.causalMarks(arena, lines), null, id, true);
    // The engine cuts out of its index what the receipts module cuts out of the whole record.
    const got = try b.reads.?.read(&.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(id) }, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } });
    defer got.deinit(gpa);
    var name_buf: [24]u8 = undefined;
    var named = r;
    named.computer = recorder.scopeName(&name_buf, computer);
    try testing.expectEqualStrings(try receipts.render(arena, &named, .markdown, true, true), got.bytes);
    try testing.expect(std.mem.indexOf(u8, got.bytes, rec.moment_control) == null);
    var out: std.ArrayList(u8) = .empty;
    for (r.lines) |*l| {
        if (receipts.strField(l.object, "host")) |host| try out.append(arena, host[0]);
        if (receipts.strField(l.object, "fact")) |fact| try out.append(arena, fact["tool_use ".len]);
        if (l.object.get("argv")) |argv| try out.append(arena, argv.array.items[0].string[0]);
        if (receipts.intField(l.object, "ino")) |ino| try out.append(arena, @intCast(ino));
    }
    std.mem.sort(u8, out.items, {}, std.sort.asc(u8));
    var buf: [receipts.unsaid_max][]const u8 = undefined;
    for (receipts.unsaidTexts(&r.unsaid, &buf)) |_| try out.append(arena, '?');
    return out.items;
}

test "a host reached, a tool called and a program started just before a checkpoint are in its receipt with the file they made, though their lines come late, and in no later one" {
    var b: Bench = .{ .tmp = undefined };
    try b.start("record-sources", diffDriver(&b));
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main = try b.startMain();
    const create: api.MutationCall = .{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } };
    const link = try rec.Link.create(gpa, b.tmp.path(), main, .{ .retry_ms = 20, .heartbeat_ms = 200, .moments = true });
    defer link.destroy();
    link.diskAt(0);
    try link.start();
    try waitHeld(link, &all_streams);
    const tap = link.kernelTap();
    // The recorder is behind while the program works and the checkpoint is taken.
    holdAll(link, true);
    for ([_]struct { *const [1:0]u8, *const [1:0]u8, []const u8, u8 }{ .{ "c", "t", "h", 'f' }, .{ "D", "U", "I", 'G' } }, 1..) |did, id| {
        const exec = kernelRecord(.exec, 7, did[0], 0);
        tap.record(tap.ctx, &exec);
        const hook = link.boundaryHook();
        var buf: [256]u8 = undefined;
        hook.line_fn(hook.ctx, try std.fmt.bufPrint(&buf, "{{\"t\":1,\"computer\":\"00000000000000aa\",\"kind\":\"model\",\"id\":3,\"side\":\"reply\",\"fact\":\"tool_use {s}\"}}\n", .{did[1]}));
        hook.line_fn(hook.ctx, try std.fmt.bufPrint(&buf, "{{\"t\":1,\"computer\":\"00000000000000aa\",\"kind\":\"connection\",\"id\":1,\"host\":\"{s}.example\",\"way\":\"ended\"}}\n", .{did[2]}));
        _ = link.diskEvent(diskFact(.create, did[3], 1), null);
        // The disk's moment, then what the program does before the checkpoint's line is written.
        if (id == 1) link.diskAt(1);
    }
    try b.call(create);
    try testing.expectEqualStrings("????", try receiptLetters(&b, arena, main, 1));
    holdAll(link, false);
    try waitHeld(link, &all_streams);
    try testing.expectEqualStrings("cfht", try receiptLetters(&b, arena, main, 1));
    link.diskAt(2);
    try b.call(create);
    try waitHeld(link, &all_streams);
    try testing.expectEqualStrings("DGIU", try receiptLetters(&b, arena, main, 2));
    link.diskAt(3);
    try b.call(create);
    try waitHeld(link, &all_streams);
    try testing.expectEqualStrings("", try receiptLetters(&b, arena, main, 3));
}

test "a helper from before its lines named checkpoints is cut as it was, and one updated between two checkpoints leaves out no file of either" {
    var b: Bench = .{ .tmp = undefined };
    try b.start("record-updated", diffDriver(&b));
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main = try b.startMain();
    const create: api.MutationCall = .{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } };
    {
        const old = try rec.Link.create(gpa, b.tmp.path(), main, .{ .retry_ms = 20, .heartbeat_ms = 200 });
        defer old.destroy();
        try old.start();
        _ = old.diskEvent(diskFact(.create, 1, 1), null);
        try waitHeld(old, &.{.disk_tap});
        try b.call(create);
        _ = old.diskEvent(diskFact(.create, 2, 1), null);
        try waitHeld(old, &.{.disk_tap});
        try b.call(create);
        _ = old.diskEvent(diskFact(.create, 3, 1), null);
        try waitHeld(old, &.{.disk_tap});
    }
    const link = try rec.Link.create(gpa, b.tmp.path(), main, .{ .retry_ms = 20, .heartbeat_ms = 200, .moments = true });
    defer link.destroy();
    link.diskAt(2);
    _ = link.diskEvent(diskFact(.create, 4, 1), null);
    link.diskAt(3);
    _ = link.diskEvent(diskFact(.create, 5, 1), null);
    try link.start();
    try waitHeld(link, &.{.disk_tap});
    try b.call(create);
    link.diskAt(4);
    try b.call(create);
    try waitHeld(link, &.{.disk_tap});
    for ([_][]const u64{ &.{2}, &.{ 3, 4 }, &.{5} }, 1..) |want, from| {
        const told = try Told.of(&b, arena, main, from, from + 1);
        try testing.expectEqualSlices(u64, want, told.added);
        try testing.expectEqual(@as(usize, 0), told.gaps.len);
    }
}

test "a file made after a moment whose mark found no room, and dropped before the mark, is said missing in the checkpoint that holds it" {
    var b: Bench = .{ .tmp = undefined };
    try b.start("record-late-mark", diffDriver(&b));
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main = try b.startMain();
    const create: api.MutationCall = .{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } };
    const link = try rec.Link.create(gpa, b.tmp.path(), main, .{ .retry_ms = 20, .heartbeat_ms = 50, .entries_max = 8, .disk_scale = 1, .moments = true });
    defer link.destroy();
    link.diskAt(0);
    try link.start();
    try waitHeld(link, &.{.disk_tap});
    link.diskAt(1);
    try b.call(create);
    try waitHeld(link, &.{.disk_tap});
    // The recorder is behind, and lines that keep room of their own fill the ring to its end.
    holdDisk(link, true);
    for (0..8) |_| _ = link.diskEvent(.{ .gap = .{ .reason = .journal } }, null);
    link.diskAt(2);
    _ = link.diskEvent(diskFact(.create, 20, 1), null);
    try b.call(create);
    holdDisk(link, false);
    try waitHeld(link, &.{.disk_tap});
    link.diskAt(3);
    try b.call(create);
    try waitHeld(link, &.{.disk_tap});
    // The file is checkpoint 3's; its line took a number, and nothing else.
    const told = try Told.of(&b, arena, main, 2, 3);
    try testing.expectEqual(@as(usize, 0), told.added.len);
    try testing.expectEqual(@as(usize, 1), told.gaps.len);
    try testing.expect(std.mem.endsWith(u8, told.gaps[0], "\"missing\":1}"));
}

/// A computer that runs, with a helper of its own the test drives, for the sequences below.
const Run = struct {
    b: Bench = .{ .tmp = undefined },
    main: u64 = 0,
    link: ?*rec.Link = null,
    arena: std.heap.ArenaAllocator = .init(gpa),
    /// The checkpoints taken.
    taken: u64 = 0,

    fn begin(r: *Run, name: []const u8) !void {
        try r.b.start(name, diffDriver(&r.b));
        r.main = try r.b.startMain();
    }

    fn end(r: *Run) void {
        if (r.link) |l| l.destroy();
        r.b.deinit();
        r.arena.deinit();
    }

    /// A helper started on a disk whose newest checkpoint is `since`, its link started or not. One
    /// whose link fails tries again only when told to (`again`).
    fn helper(r: *Run, since: u64, heard: bool) !void {
        const link = try rec.Link.create(gpa, r.b.tmp.path(), r.main, .{ .retry_ms = 60_000, .heartbeat_ms = 50, .moments = true });
        r.link = link;
        link.diskAt(since);
        if (!heard) return;
        try link.start();
        try waitHeld(link, &.{.disk_tap});
    }

    fn again(r: *Run) !void {
        const link = r.link.?;
        link.next_try_ns = 0;
        link.wake.signal();
        try waitHeld(link, &.{.disk_tap});
    }

    /// The computer powers off: libkrun ends the helper's process there, its counts not ended.
    fn powerOff(r: *Run) void {
        r.link.?.opts.end_wait_ms = 0;
        r.link.?.destroy();
        r.link = null;
    }

    fn call(r: *Run, comptime what: []const u8) !void {
        try r.b.call(.{ .computers = @unionInit(api.ComputersMutation, what, .{ .computer = @fromBackingInt(r.main) }) });
    }

    fn file(r: *Run, ino: u64, since: u64) void {
        r.link.?.diskAt(since);
        _ = r.link.?.diskEvent(diskFact(.create, ino, 1), null);
    }

    /// The next checkpoint: taken by the helper when there is one.
    fn checkpoint(r: *Run) !void {
        r.taken += 1;
        if (r.link) |l| l.diskAt(r.taken);
        try r.b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(r.main), .label = null } } });
    }

    /// What the diff from `from` to `to` says: its files' inodes, and of its gaps `?` for lines
    /// that may still come, `!` for a helper gone with no line of the record to say so, and `-` for
    /// each line that says one.
    fn says(r: *Run, from: u64, to: u64) ![]const u8 {
        const arena = r.arena.allocator();
        const told = try Told.of(&r.b, arena, r.main, from, to);
        var out: std.ArrayList(u8) = .empty;
        for (told.added) |ino| try out.print(arena, "{d} ", .{ino});
        for (told.gaps) |g| try out.append(arena, if (std.mem.eql(u8, g, receipts.waitsText(.disk_tap))) '?' else if (std.mem.eql(u8, g, receipts.lostText(.disk_tap))) '!' else '-');
        return out.items;
    }

    /// Whether the receipt of checkpoint `id`, as Markdown, says that a file change may be missing.
    fn receiptSays(r: *Run, id: u64, words: []const u8) !bool {
        const got = try r.b.reads.?.read(&.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(id) }, .format = .markdown, .include_record = false, .include_diffs = false, .dest_path = null } } });
        defer got.deinit(gpa);
        return std.mem.indexOf(u8, got.bytes, words) != null;
    }
};

test "while a count that ended with its helper alive is not taken up again, each checkpoint says that lines may still come" {
    for ([_]enum { cut, refused }{ .cut, .refused }) |how| {
        var r: Run = .{};
        try r.begin(switch (how) {
            .cut => "record-cut",
            .refused => "record-refused",
        });
        defer r.end();
        try r.helper(0, true);
        try r.checkpoint();
        try waitHeld(r.link.?, &.{.disk_tap});
        switch (how) {
            // The connection ends, and the helper does not try again yet.
            .cut => _ = std.c.shutdown(r.link.?.fd, std.c.SHUT.RDWR),
            // A line that does not read: the recorder ends the count, and hears the source no more
            // though the link stays.
            .refused => r.link.?.put(.disk_tap, "file_change", "{"),
        }
        const until = (try sys.tryAwakeNs()) + wait_max_ns;
        while (linesWith(try r.b.record(r.arena.allocator(), r.main), &.{ "\"kind\":\"gap\"", "\"missing\":null" }) == 0) {
            if ((try sys.tryAwakeNs()) > until) return error.Timeout;
            sys.sleepMs(2);
        }
        try r.checkpoint();
        try r.checkpoint();
        r.file(40, 3);
        try r.checkpoint();
        for (1..4) |from| try testing.expectEqualStrings("?-", try r.says(from, from + 1));
        try testing.expect(try r.receiptSays(4, "still on their way"));
        switch (how) {
            .cut => {
                // Heard again: the file is where it belongs, and what the count lost is told once.
                try r.again();
                for ([_][]const u8{ "-", "", "40 " }, 1..) |want, from| try testing.expectEqualStrings(want, try r.says(from, from + 1));
            },
            .refused => {
                // The computer stops without it: a gap in each, and nothing is on its way.
                r.powerOff();
                try r.call("stop");
                for (1..4) |from| try testing.expectEqualStrings("-", try r.says(from, from + 1));
            },
        }
    }
}

test "a checkpoint of a helper the engine has not heard yet says that lines may still come, and holds its files once they have" {
    for ([_]bool{ false, true }) |engine_away| {
        var r: Run = .{};
        try r.begin(if (engine_away) "record-boots-alone" else "record-unheard");
        defer r.end();
        if (engine_away) {
            // The helper boots with the engine down, and tries it again later.
            try r.b.stopEngine();
            try r.helper(0, false);
            try r.link.?.start();
            try r.b.startEngine();
        } else try r.helper(0, false);
        try r.checkpoint();
        r.file(60, 1);
        try r.checkpoint();
        try testing.expectEqualStrings("?", try r.says(1, 2));
        try testing.expect(try r.receiptSays(2, "still on their way"));
        if (engine_away) try r.again() else {
            try r.link.?.start();
            try waitHeld(r.link.?, &.{.disk_tap});
        }
        r.file(61, 2);
        try r.checkpoint();
        try waitHeld(r.link.?, &.{.disk_tap});
        try testing.expectEqualStrings("60 ", try r.says(1, 2));
        try testing.expectEqualStrings("61 ", try r.says(2, 3));
    }
}

test "a helper gone that the engine never heard is a gap in each checkpoint of its time, and in no later one" {
    var r: Run = .{};
    try r.begin("record-never-heard");
    defer r.end();
    try r.helper(0, false);
    try r.checkpoint();
    r.file(60, 1);
    try r.checkpoint();
    r.powerOff();
    try r.call("stop");
    try testing.expectEqualStrings("!", try r.says(1, 2));
    try testing.expect(try r.receiptSays(2, "stopped before every line was in the record"));
    try r.call("start");
    try r.helper(2, true);
    try r.checkpoint();
    try r.checkpoint();
    try waitHeld(r.link.?, &.{.disk_tap});
    // What it wrote after checkpoint 2 is of the next one.
    try testing.expectEqualStrings("!", try r.says(2, 3));
    try testing.expectEqualStrings("", try r.says(3, 4));
}

test "an ordinary stop, and an ordinary restore, leave a gap in the checkpoint before them and in no later one" {
    var r: Run = .{};
    try r.begin("record-ordinary");
    defer r.end();
    try r.helper(0, true);
    try r.checkpoint();
    r.file(20, 1);
    try waitHeld(r.link.?, &.{.disk_tap});
    r.powerOff();
    try r.call("stop");
    // The save of a restore to checkpoint 1.
    r.taken += 1;
    try r.b.call(.{ .checkpoints = .{ .restore = .{ .computer = @fromBackingInt(r.main), .checkpoint = @fromBackingInt(1) } } });
    try r.call("start");
    try r.helper(2, true);
    r.file(30, 2);
    try r.checkpoint();
    try waitHeld(r.link.?, &.{.disk_tap});
    try testing.expectEqualStrings("20 -", try r.says(1, 2));
    try testing.expectEqualStrings("30 ", try r.says(1, 3));
    // A checkpoint of the stopped computer, and one after the next start.
    r.powerOff();
    try r.call("stop");
    try r.checkpoint();
    try r.call("start");
    try r.helper(4, true);
    try r.checkpoint();
    try waitHeld(r.link.?, &.{.disk_tap});
    try testing.expectEqualStrings("-", try r.says(3, 4));
    try testing.expectEqualStrings("", try r.says(4, 5));
    // Over both, the gap is told once.
    try testing.expectEqualStrings("-", try r.says(3, 5));
}

test "a Mac that lost its power leaves a gap, and nothing on its way, in the checkpoint of the stopped computer" {
    var r: Run = .{};
    try r.begin("record-power-cut");
    defer r.end();
    try r.helper(0, true);
    try r.checkpoint();
    r.file(20, 1);
    try waitHeld(r.link.?, &.{.disk_tap});
    // The engine goes, and the helper with it: no one ends its count.
    try r.b.stopEngine();
    r.powerOff();
    try r.b.startEngine();
    try r.call("stop");
    try r.checkpoint();
    try r.checkpoint();
    try testing.expectEqualStrings("20 !", try r.says(1, 2));
    try testing.expectEqualStrings("", try r.says(2, 3));
    try testing.expect(!try r.receiptSays(2, "still on their way"));
    // The next helper's hello ends that count: a line of the record says it from then on.
    try r.call("start");
    try r.helper(3, true);
    try testing.expectEqualStrings("20 -", try r.says(1, 2));
    try testing.expectEqualStrings("", try r.says(2, 3));
}

/// A computer whose files, checkpoints and helpers are made at random, its helper's link and the
/// engine being the real ones, held after each step to what each checkpoint holds.
const History = struct {
    const Files = std.StaticBitSet(512);
    const cps_max = 40;

    b: *Bench,
    computer: u64,
    random: std.Random,
    /// The helper of the computer's run, its process; whether its link was started, and its lines
    /// kept back; and whether the engine takes the computer for running.
    link: ?*rec.Link = null,
    heard: bool = false,
    held_back: bool = false,
    runs: bool = false,
    /// The checkpoints taken when it started.
    started_at: usize = 0,
    /// The files on the disk, each made once, by inode.
    disk: Files = .empty,
    made: usize = 0,
    /// The newest checkpoint the disk's store holds, and the one the computer is at.
    newest: u64 = 0,
    at: u64 = 0,
    /// What each checkpoint holds, the one it was taken after, and whether it may say a gap.
    holds: [cps_max]Files = @splat(.empty),
    parent: [cps_max]u64 = @splat(0),
    gapped: std.StaticBitSet(cps_max + 2) = .empty,
    taken: usize = 0,

    /// A gap may be said by the next checkpoint, and by the one after it when `past`.
    fn mayMiss(h: *History, past: bool) void {
        h.gapped.set(h.taken + 1);
        if (past) h.gapped.set(h.taken + 2);
    }

    /// A helper with lines the recorder did not take, or a mark that found no room, may leave a gap
    /// in any checkpoint of its time.
    fn mayMissUnread(h: *History, link: *rec.Link) void {
        link.mutex.lock();
        const tap = &link.streams[1];
        const read = tap.acked + 1 == tap.next_n and link.marks[1] == .in;
        link.mutex.unlock();
        if (!h.heard or !read) for (h.started_at + 1..h.taken + 1) |id| h.gapped.set(id);
    }

    fn call(h: *History, comptime what: []const u8) !void {
        try h.b.call(.{ .computers = @unionInit(api.ComputersMutation, what, .{ .computer = @fromBackingInt(h.computer) }) });
    }

    fn start(h: *History) !void {
        if (h.link != null) return;
        // One that powered off by itself is known stopped before it is started.
        if (h.runs) try h.call("stop");
        try h.call("start");
        h.runs = true;
        try h.launch();
    }

    /// The helper of a start: heard at once, or only later, as when the engine is away.
    fn launch(h: *History) !void {
        // Room for few lines, so that a held link fills it.
        h.link = try rec.Link.create(gpa, h.b.tmp.path(), h.computer, .{ .retry_ms = 5, .heartbeat_ms = 20, .entries_max = 12, .disk_scale = 1, .moments = true });
        h.heard = false;
        h.started_at = h.taken;
        h.link.?.diskAt(h.newest);
        if (h.random.boolean()) try h.hear();
    }

    fn hear(h: *History) !void {
        const link = h.link orelse return;
        if (h.heard) return;
        try link.start();
        h.heard = true;
        // Its lines are read before anything else is asked, or while it is.
        if (h.random.boolean()) try waitHeld(link, &.{.disk_tap});
    }

    fn hold(h: *History, on: bool) !void {
        const link = h.link orelse return;
        if (!h.heard) return;
        if (on) try waitHeld(link, &.{.disk_tap});
        holdDisk(link, on);
        h.held_back = on;
    }

    /// The computer powers off, and its helper's process ends there, with what its ring holds.
    fn powerOff(h: *History) void {
        const link = h.link orelse return;
        link.opts.end_wait_ms = 0;
        h.mayMiss(false);
        h.mayMissUnread(link);
        h.forget(link);
    }

    /// The helper ends its counts itself, each line taken.
    fn endsClean(h: *History) !void {
        const link = h.link orelse return;
        try h.hear();
        try h.hold(false);
        try waitHeld(link, &.{.disk_tap});
        h.forget(link);
    }

    fn forget(h: *History, link: *rec.Link) void {
        // A process never heard says nothing as it ends: its link had no thread.
        link.destroy();
        h.link = null;
        h.held_back = false;
    }

    /// The connection ends with the helper alive: the recorder ends its counts, and the lines it
    /// did not acknowledge, some of which it holds, come again in new ones.
    fn cutLink(h: *History) void {
        const link = h.link orelse return;
        if (!h.heard) return;
        h.mayMiss(true);
        h.mayMissUnread(link);
        _ = std.c.shutdown(link.fd, std.c.SHUT.RDWR);
    }

    /// A file made: the store's newest checkpoint is told with it, as the hook does.
    fn make(h: *History) void {
        const link = h.link orelse return;
        if (h.made == Files.bit_length) return;
        const dropped = link.snapshot(.disk_tap).dropped;
        link.diskAt(h.newest);
        _ = link.diskEvent(diskFact(.create, h.made, 1), null);
        h.disk.set(h.made);
        h.made += 1;
        if (link.snapshot(.disk_tap).dropped > dropped) h.mayMiss(true);
    }

    fn makeSome(h: *History, most: usize) void {
        for (0..h.random.uintLessThan(usize, most)) |_| h.make();
    }

    /// The helper takes checkpoint `id`: files made after its moment come before the mark is
    /// asked for, or after.
    fn moment(h: *History, id: u64) void {
        h.holds[id] = h.disk;
        h.parent[id] = h.at;
        h.newest = id;
        h.makeSome(3);
        if (h.link) |l| l.diskAt(id);
        h.makeSome(3);
    }

    fn checkpoint(h: *History) !void {
        if (h.taken + 1 == cps_max) return;
        const id = h.taken + 1;
        // Gone, and the engine does not know yet: the record does not say who took it.
        if (h.runs and h.link == null) h.gapped.set(id + 1);
        h.moment(id);
        try h.b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(h.computer), .label = null } } });
        h.taken = id;
        h.at = id;
    }

    /// The driver holds one effect: waits for it.
    fn effectHeld(h: *History) !void {
        const until = (try sys.tryAwakeNs()) + wait_max_ns;
        var backoff: support.Backoff = .{};
        while (true) {
            h.b.mock.mutex.lock();
            const n = h.b.mock.held_len;
            h.b.mock.mutex.unlock();
            if (n == 1) return;
            if ((try sys.tryAwakeNs()) > until) return error.Timeout;
            backoff.wait();
        }
    }

    /// The computer goes back to an older checkpoint: the save is taken as it runs, if it does,
    /// then it is stopped, and one that ran is started from the older disk before the engine says
    /// that it went back.
    fn restore(h: *History) !void {
        if (h.taken == 0 or h.taken + 1 == cps_max) return;
        const target = 1 + h.random.uintLessThan(u64, h.taken);
        const saved = h.taken + 1;
        if (h.runs and h.link == null) h.gapped.set(saved + 1);
        h.b.mock.mode = .hold;
        const got = try h.b.calls.?.call(&.{ .checkpoints = .{ .restore = .{ .computer = @fromBackingInt(h.computer), .checkpoint = @fromBackingInt(target) } } });
        try testing.expect(got == .accepted);
        try h.effectHeld();
        h.moment(saved);
        _ = h.b.mock.release(.ok);
        try h.effectHeld();
        // One not heard before the save may be heard now.
        if (h.random.boolean()) try h.hear();
        // Put away with the disk, and with them what the helper lost of them.
        h.makeSome(4);
        h.powerOff();
        h.taken = saved;
        h.disk = h.holds[target];
        h.at = target;
        if (h.runs) {
            try h.launch();
            h.makeSome(3);
        }
        h.b.mock.mode = .complete;
        _ = h.b.mock.release(.ok);
        try waitIdle(h.b.tmp.path());
    }

    fn step(h: *History) !void {
        switch (h.random.uintLessThan(u8, 20)) {
            0...6 => for (0..1 + h.random.uintLessThan(usize, 4)) |_| h.make(),
            7, 8, 9, 10 => try h.checkpoint(),
            11, 12 => if (h.held_back) try h.hold(false) else try h.hold(true),
            13, 14 => {
                h.powerOff();
                // The engine sees it stopped, now or before the next start.
                if (h.runs and h.random.boolean()) {
                    try h.call("stop");
                    h.runs = false;
                }
            },
            15 => try h.endsClean(),
            16, 17 => try h.restore(),
            18 => h.cutLink(),
            else => if (h.random.uintLessThan(u8, 4) == 0) try h.b.restart(),
        }
        if (h.random.uintLessThan(u8, 3) == 0) try h.hear();
        if (h.link == null and h.random.boolean()) try h.start();
    }

    /// Each receipt the engine exports, which reads a part of the record, is the one the receipts
    /// module cuts out of the whole of it.
    fn checkReceipts(h: *History, arena: std.mem.Allocator) !void {
        const lines = try receipts.parseLines(arena, try h.b.record(arena, h.computer));
        const all = try receipts.causalMarks(arena, lines);
        try testing.expectEqual(h.taken, all.len);
        var name_buf: [24]u8 = undefined;
        for (all) |c| {
            // The one that ends at the checkpoint, and one from as far back as three before it.
            const parents = h.parent[0..];
            const back = parents[parents[parents[@intCast(c.mark.checkpoint)]]];
            for ([_]?u64{ null, back }) |from| {
                if (from == 0) continue;
                const r = try receipts.receiptAlongOf(arena, recorder.scopeName(&name_buf, h.computer), lines, all, from, c.mark.checkpoint, true);
                const target: api.ReceiptGet = if (from) |f|
                    .{ .between = .{ .computer = @fromBackingInt(h.computer), .from = @fromBackingInt(f), .to = @fromBackingInt(c.mark.checkpoint) } }
                else
                    .{ .by_id = @fromBackingInt(c.mark.checkpoint) };
                const got = try h.b.reads.?.read(&.{ .receipts = .{ .@"export" = .{ .target = target, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } });
                defer got.deinit(gpa);
                try testing.expectEqualStrings(try receipts.render(arena, &r, .markdown, true, true), got.bytes);
                var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
                for (r.lines) |*l| try testing.expect(!(try seen.getOrPut(arena, l.seq)).found_existing);
            }
        }
    }

    /// Every checkpoint's diff with its parent claims only files it holds and its parent does not,
    /// and says a gap when it leaves one out; once every line has come, only one that may miss a
    /// file says any.
    fn check(h: *History, arena: std.mem.Allocator, settled: bool) !void {
        // Lines still come for the newest alone; at the end, every one is held to it.
        const from = if (settled) 1 else @max(1, h.taken -| 1);
        for (from..h.taken + 1) |id| {
            if (h.parent[id] == 0) continue;
            const told = try Told.of(h.b, arena, h.computer, h.parent[id], id);
            var missing = h.holds[id].differenceWith(h.holds[h.parent[id]]);
            for (told.added) |ino| {
                if (!missing.isSet(ino)) {
                    std.debug.print("checkpoint {d} after {d}: its diff has file {d}, which is not of its span or is there twice\n", .{ id, h.parent[id], ino });
                    return error.TestUnexpectedResult;
                }
                missing.unset(ino);
            }
            if (missing.count() > 0 and told.gaps.len == 0) {
                std.debug.print("checkpoint {d} after {d}: its diff leaves out {d} files and says nothing\n", .{ id, h.parent[id], missing.count() });
                return error.TestUnexpectedResult;
            }
            if (settled and told.gaps.len > 0 and !h.gapped.isSet(id)) {
                std.debug.print("checkpoint {d} after {d}: nothing of its span was lost and its diff says {s}\n", .{ id, h.parent[id], told.gaps[0] });
                return error.TestUnexpectedResult;
            }
        }
    }
};

test "random files, checkpoints, restores, power-offs, links cut, helpers not heard yet and engines started again: a diff never claims a file of another span, and never leaves one out without a word" {
    for (0..4) |seed| {
        var name_buf: [32]u8 = undefined;
        var b: Bench = .{ .tmp = undefined };
        try b.start(try std.fmt.bufPrint(&name_buf, "record-moments-{d}", .{seed}), diffDriver(&b));
        defer b.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        var h: History = .{ .b = &b, .computer = try b.setupMain(), .random = prng.random() };
        defer if (h.link) |l| l.destroy();
        errdefer std.debug.print("seed {d}\n", .{seed});
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        for (0..45) |_| {
            try h.step();
            _ = arena_state.reset(.retain_capacity);
            try h.check(arena_state.allocator(), false);
        }
        try h.start();
        try h.hear();
        try h.hold(false);
        try waitHeld(h.link.?, &.{.disk_tap});
        try h.check(arena_state.allocator(), true);
        try h.checkReceipts(arena_state.allocator());
    }
}

/// A program whose acts each rest on those before it, on paper: the link, the reader of the kernel's
/// rings and the reader of receipts are the real ones, and the test is the guest's kernel, the
/// recorder and the engine, one step at a time. After each step its receipts are held to what was
/// done (`check`), as the model of the sources' moment has it.
const Paper = struct {
    const Kind = enum { process, send, host, account, file };
    const kinds = std.enums.values(Kind);
    const cps_max = 6;
    const nslots = 4;
    const region_len = ring_drain.data_off_min + 2 * nslots * ring_drain.rec_size;

    /// An act: the checkpoints given before it and asked for by then, and the newest on the disk.
    const Act = struct { kind: Kind, lo: u64, hi: u64, disk: u64 };

    /// The laws a receipt keeps, by the one it broke.
    const Broken = error{ WrongClaim, SilentMiss, CauseMissing, ToldTwice, MissingForNothing, OutOfMemory, TestUnexpectedResult };

    arena: std.mem.Allocator,
    random: std.Random,
    planted: rec.Planted,
    region: []align(8) u8,
    text: std.ArrayList(u8) = .empty,
    seq: u64 = 0,
    /// The helper that runs, and whether the record has heard it.
    link: ?*rec.Link = null,
    heard: bool = false,
    reader: ?ring_drain.Reader = null,
    /// The kernel's rings: the next place of each, and the reports dropped since its last one; and a
    /// place reserved whose report is not written yet.
    next: [2]u32 = .{ 0, 0 },
    drops: [2]u32 = .{ 0, 0 },
    unwritten: ?struct { at: usize, rec: [ring_drain.rec_size]u8 } = null,
    /// The recorder's count of each source, the last number it holds, and whose each count is.
    count: [rec.stream_count]u64 = @splat(0),
    held: [rec.stream_count]u64 = @splat(0),
    count_of: std.ArrayList(receipts.tap.Which) = .empty,
    acts: std.ArrayList(Act) = .empty,
    asked: u64 = 0,
    on_disk: u64 = 0,
    given: u64 = 0,
    /// Something was lost, or may have been: a receipt may then say so.
    lossy: bool = false,
    /// Nothing ends a count, holds up a report or ends a wait early: with those, what one gap should
    /// say, another often does.
    calm: bool,

    fn whichOf(kind: Kind) receipts.tap.Which {
        return switch (kind) {
            .process, .send => .kernel_ring,
            .host => .boundary,
            .account => .program_account,
            .file => .disk_tap,
        };
    }

    fn write(p: *Paper, source: []const u8, kind: []const u8, comptime fields: []const u8, args: anytype) !void {
        p.seq += 1;
        const inside = std.mem.startsWith(u8, source, "{\"inside\"");
        const v: u8, const is: []const u8 = if (inside) .{ 2, "report" } else .{ 1, "fact" };
        try p.text.print(p.arena, "{{\"v\":{d},\"seq\":{d},\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{s},\"is\":\"{s}\",\"kind\":\"{s}\"," ++ fields ++ "}}\n", .{ v, p.seq, source, is, kind } ++ args);
    }

    const by_engine = "{\"engine_event\":1}";
    const by_recorder = "{\"outside\":\"recorder\"}";

    // --- The computer.

    fn start(p: *Paper) !void {
        try p.write(by_engine, "computer_state", "\"computer_id\":1,\"state\":\"running\"", .{});
        const link = try rec.Link.create(gpa, "/nowhere-ravine-test", 1, .{ .bytes_max = 16 * 1024, .entries_max = 16, .disk_scale = 1, .boundary_scale = 1, .moments = true, .moment_wait_ms = std.math.maxInt(u32), .planted = p.planted });
        p.link = link;
        p.heard = false;
        link.diskAt(p.on_disk);
        @memset(p.region, 0);
        p.next = .{ 0, 0 };
        p.drops = .{ 0, 0 };
        p.unwritten = null;
        p.reader = null;
        link.readsRings(p.region);
        if (p.random.boolean()) p.layOut();
        if (p.random.boolean()) try p.hear();
    }

    fn layOut(p: *Paper) void {
        const put = std.mem.writeInt;
        put(u32, p.region[8..12], ring_drain.version, .little);
        put(u32, p.region[12..16], ring_drain.rec_size, .little);
        put(u32, p.region[16..20], ring_drain.rings, .little);
        put(u64, p.region[56..64], ring_drain.data_off_min, .little);
        put(u64, p.region[64..72], ring_drain.data_off_min + nslots * ring_drain.rec_size, .little);
        put(u64, p.region[72..80], nslots, .little);
        put(u64, p.region[80..88], nslots, .little);
        put(u64, p.region[0..8], ring_drain.magic, .little);
    }

    fn word(p: *Paper, ring: usize, off: usize) *[8]u8 {
        return p.region[ring_drain.ring_ctl_off + ring * ring_drain.ring_ctl_size + off ..][0..8];
    }

    /// The kernel reports act `id` in `ring`, or drops the report when the ring is full. It may leave
    /// the place it reserved unwritten for now.
    fn report(p: *Paper, ring: usize, kind: ring_drain.Kind, id: usize) void {
        if (std.mem.readInt(u64, p.region[0..8], .little) != ring_drain.magic) p.layOut();
        const tail: u32 = @truncate(std.mem.readInt(u64, p.word(ring, ring_drain.tail_off), .little));
        const seq = p.next[ring];
        if (seq -% tail >= nslots) {
            p.drops[ring] += 1;
            p.lossy = true;
        } else {
            var r: [ring_drain.rec_size]u8 = @splat(0);
            std.mem.writeInt(u64, r[0..8], @as(u64, seq) + 1, .little);
            std.mem.writeInt(u16, r[8..10], @backingInt(kind), .little);
            std.mem.writeInt(u32, r[12..16], p.drops[ring], .little);
            std.mem.writeInt(u32, r[24..28], @intCast(id), .little);
            const at = ring_drain.data_off_min + (ring * nslots + seq % nslots) * ring_drain.rec_size;
            if (!p.calm and p.unwritten == null and p.random.uintLessThan(u8, 8) == 0) {
                p.unwritten = .{ .at = at, .rec = r };
                p.lossy = true;
            } else @memcpy(p.region[at..][0..r.len], &r);
            p.next[ring] = seq + 1;
            p.drops[ring] = 0;
        }
        std.mem.writeInt(u64, p.word(ring, ring_drain.head_off), p.next[ring] | @as(u64, p.drops[ring]) << 32, .little);
    }

    fn act(p: *Paper, kind: Kind) !void {
        const link = p.link orelse return;
        const id = p.acts.items.len;
        var buf: [160]u8 = undefined;
        const hook = link.boundaryHook();
        const dropped = p.droppedLines();
        switch (kind) {
            .process => p.report(0, .exec, id),
            .send => p.report(1, .connect, id),
            .host => hook.line_fn(hook.ctx, try std.fmt.bufPrint(&buf, "{{\"t\":1,\"computer\":\"01\",\"kind\":\"connection\",\"id\":{d},\"host\":\"a\",\"way\":\"ended\"}}\n", .{id})),
            .account => hook.line_fn(hook.ctx, try std.fmt.bufPrint(&buf, "{{\"t\":1,\"computer\":\"01\",\"kind\":\"model\",\"id\":{d},\"fact\":\"program.a\"}}\n", .{id})),
            .file => {
                link.diskAt(p.on_disk);
                _ = link.diskEvent(diskFact(.create, id, 1), null);
            },
        }
        p.lossy = p.lossy or p.droppedLines() > dropped;
        try p.acts.append(p.arena, .{ .kind = kind, .lo = p.given, .hi = p.asked, .disk = p.on_disk });
    }

    // --- The helper.

    fn droppedLines(p: *Paper) u64 {
        const link = p.link orelse return 0;
        var n: u64 = 0;
        for (&link.streams) |*s| n += s.dropped;
        return n;
    }

    fn readRings(p: *Paper, whole: bool) void {
        const link = p.link orelse return;
        if (p.reader == null) p.reader = ring_drain.Reader.init(p.region) catch null;
        const dropped = p.droppedLines();
        if (p.reader) |*reader| for ([_]ring_drain.Ring{ .proc, .file }) |ring| {
            if (!whole and p.random.boolean()) continue;
            _ = reader.drain(p.region, ring, if (whole) 64 else 1 + p.random.uintLessThan(usize, 6), link.kernelTap());
        };
        // The bound may fire at any time.
        const fires = !p.calm and !whole and p.random.uintLessThan(u8, 6) == 0;
        link.opts.moment_wait_ms = if (fires) 0 else std.math.maxInt(u32);
        link.ringsRead(if (p.reader) |*reader| .of(reader) else null);
        p.lossy = p.lossy or p.droppedLines() > dropped;
    }

    /// The last report of `ring` is not written yet: its place alone is reserved.
    fn holdLast(p: *Paper, ring: usize) void {
        const at = ring_drain.data_off_min + (ring * nslots + (p.next[ring] - 1) % nslots) * ring_drain.rec_size;
        const slot = p.region[at..][0..ring_drain.rec_size];
        p.unwritten = .{ .at = at, .rec = slot.* };
        @memset(slot, 0);
    }

    /// The report whose place was reserved is written, however late.
    fn writeLate(p: *Paper) void {
        const u = p.unwritten orelse return;
        @memcpy(p.region[u.at..][0..u.rec.len], &u.rec);
        p.unwritten = null;
    }

    // --- The recorder.

    fn sourceOf(i: usize) receipts.tap.Which {
        return switch (@as(rec.Stream, @fromBackingInt(@intCast(i)))) {
            .boundary => .boundary,
            .disk_tap => .disk_tap,
            .kernel_ring => .kernel_ring,
            .program_account => .program_account,
        };
    }

    /// The helper says hello: a count of each source opens, a new one of a source heard before.
    fn hear(p: *Paper) !void {
        const link = p.link orelse return;
        if (p.heard) return;
        p.heard = true;
        for (&link.streams, 0..) |*s, i| {
            const which = sourceOf(i);
            try p.count_of.append(p.arena, which);
            const id = p.count_of.items.len;
            try p.write(by_recorder, "mark", "\"mark\":\"count_open\",\"count\":{{\"id\":{d},\"source\":{s}}},\"process\":{d},\"source_version\":2", .{ id, which.json(), link.process >> 1 });
            if (s.count) |old| s.answer(.{ .stream = @fromBackingInt(@intCast(i)), .what = .{ .stale = .{ .count = old } } }, link.process);
            s.answer(.{ .stream = @fromBackingInt(@intCast(i)), .what = .{ .welcome = .{ .count = id, .last_held = 0, .process = link.process } } }, link.process);
            p.count[i] = id;
            p.held[i] = 0;
        }
    }

    /// The recorder takes at most `most` lines of source `i`, the last number after them, and says
    /// what it holds, or not yet.
    fn deliver(p: *Paper, i: usize, most: usize, says: bool) !void {
        const link = p.link orelse return;
        if (!p.heard) return;
        // As the link does before it sends: a mark there was no room for goes in.
        link.mutex.lock();
        link.mark(@fromBackingInt(@intCast(i)));
        link.mutex.unlock();
        const s = &link.streams[i];
        var taken: usize = 0;
        for (0..s.len) |k| {
            const e = &s.entries[(s.head + k) % s.entries.len];
            if (e.n <= p.held[i]) continue;
            if (taken == most) break;
            taken += 1;
            try p.missing(i, e.n - 1);
            const body = s.bytes[@intCast(e.off % s.bytes.len)..][0..e.len];
            const fields = body[1 + @as(usize, body[0]) ..];
            try p.write(sourceOf(i).json(), body[1..][0..body[0]], "\"count\":{{\"id\":{d},\"n\":{d}}},{s}", .{ p.count[i], e.n, fields[1 .. fields.len - 1] });
            p.held[i] = e.n;
        } else try p.missing(i, s.next_n - 1);
        if (says) s.answer(.{ .stream = @fromBackingInt(@intCast(i)), .what = .{ .ack = .{ .count = p.count[i], .last = p.held[i] } } }, link.process);
    }

    /// The numbers of source `i` up to `upto` that no line came for.
    fn missing(p: *Paper, i: usize, upto: u64) !void {
        if (upto <= p.held[i]) return;
        try p.write(by_recorder, "gap", "\"count\":{{\"id\":{d}}},\"first\":{d},\"missing\":{d}", .{ p.count[i], p.held[i] + 1, upto - p.held[i] });
        p.held[i] = upto;
    }

    /// Every count ends with no last number: its link broke, or its helper is gone.
    fn countsDie(p: *Paper) !void {
        if (!p.heard) return;
        p.heard = false;
        p.lossy = true;
        for (p.count, p.held) |id, held_n| try p.write(by_recorder, "gap", "\"count\":{{\"id\":{d}}},\"after\":{d},\"missing\":null,\"cause\":\"source_died\"", .{ id, held_n });
    }

    fn powerOff(p: *Paper) !void {
        const link = p.link orelse return;
        // A moment taken that no one said: the store holds it, and the engine's answer never comes.
        p.lossy = true;
        try p.countsDie();
        try p.write(by_engine, "computer_state", "\"computer_id\":1,\"state\":\"stopped\"", .{});
        link.destroy();
        p.link = null;
    }

    // --- The engine.

    /// The next step of a checkpoint: asked for, the disk's moment, then said to the link and given.
    fn checkpoint(p: *Paper) !void {
        const link = p.link orelse return;
        if (p.asked == p.given) {
            if (p.asked == cps_max) return;
            p.asked += 1;
            try p.write(by_engine, "operation_started", "\"op\":1,\"computer_id\":1,\"operation_kind\":\"create_checkpoint\"", .{});
        } else if (p.on_disk < p.asked) {
            p.on_disk = p.asked;
        } else {
            link.diskAt(p.asked);
            p.given = p.asked;
            try p.write(by_engine, "computer_checkpoint", "\"checkpoint\":{d},\"parent\":{?d},\"taken\":true", .{ p.given, if (p.given == 1) null else p.given - 1 });
        }
    }

    fn step(p: *Paper) !void {
        switch (p.random.uintLessThan(u8, 40)) {
            // Often the same again: a ring or a stream fills.
            0...12 => {
                const kind = kinds[p.random.uintLessThan(usize, kinds.len)];
                for (0..1 + p.random.uintLessThan(usize, 5)) |_| try p.act(kind);
            },
            13...19 => p.readRings(false),
            20...27 => try p.deliver(p.random.uintLessThan(usize, rec.stream_count), 1 + p.random.uintLessThan(usize, 5), p.random.boolean()),
            28...35 => try p.checkpoint(),
            36 => p.writeLate(),
            37 => try p.hear(),
            38 => if (!p.calm and p.random.boolean()) try p.countsDie(),
            // Never between a checkpoint's moment and its line: that one is the live tests'.
            else => if (!p.calm and p.asked == p.given and p.random.uintLessThan(u8, 3) == 0) {
                try p.powerOff();
                try p.start();
            },
        }
    }

    /// Everything on its way comes.
    fn settle(p: *Paper) !void {
        while (p.asked > p.given) try p.checkpoint();
        try p.checkpoint();
        while (p.asked > p.given) try p.checkpoint();
        try p.hear();
        p.writeLate();
        // As many reads as a place that was never written holds one up, and more.
        for (0..4 * ring_drain.stall_drains_max) |_| p.readRings(true);
        for (0..2) |_| for (0..rec.stream_count) |i| try p.deliver(i, 1000, true);
    }

    /// Whether receipt `r` says that lines of `which` may be missing.
    fn lacks(p: *const Paper, r: *const receipts.Receipt, which: receipts.tap.Which) bool {
        const said = r.unsaid.of.get(which);
        if (said.waits or said.lost) return true;
        for (r.lines) |*l| {
            if (!std.mem.eql(u8, l.kind, "gap")) continue;
            const id = receipts.intField(l.object.get("count").?.object, "id").?;
            if (p.count_of.items[@intCast(id - 1)] == which) return true;
        }
        return false;
    }

    /// Holds every receipt to what was done:
    /// - it claims no act of another span: none from after its checkpoint was given, or from before the
    ///   one before it was asked for, and of files exactly its own;
    /// - an act from before a checkpoint was asked for is in its receipt or an earlier one, or one that
    ///   may hold it says that its source lacks lines;
    /// - what it shows, it shows with all that was done before, or says what it lacks;
    /// - no act is in two;
    /// - once everything came and nothing was lost, none lacks anything.
    fn check(p: *Paper, settled: bool) Broken!void {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const lines = receipts.parseLines(arena, p.text.items) catch return error.TestUnexpectedResult;
        const all = receipts.causalMarks(arena, lines) catch return error.TestUnexpectedResult;
        const in = try arena.alloc(u64, p.acts.items.len);
        @memset(in, 0);
        // The first receipt that lacks lines of each source, and each receipt that does.
        var first: std.EnumArray(receipts.tap.Which, u64) = .initFill(std.math.maxInt(u64));
        var lacking: [cps_max + 2]std.EnumSet(receipts.tap.Which) = @splat(.empty);
        for (1..p.given + 1) |x| {
            const r = receipts.receiptAlongOf(arena, "c1", lines, all, null, x, true) catch return error.TestUnexpectedResult;
            for (r.lines) |*l| {
                if (receipts.tap.Which.of(l) == null) continue;
                const field = if (std.mem.eql(u8, l.kind, "file_change")) "ino" else if (l.is_fact or std.mem.eql(u8, l.kind, "program_account")) "id" else "pid";
                const id: usize = @intCast(receipts.intField(l.object, field) orelse return error.TestUnexpectedResult);
                const a = &p.acts.items[id];
                if (a.lo > x - 1 or a.hi < x - 1 or (a.kind == .file and a.disk != x - 1)) return error.WrongClaim;
                if (in[id] != 0 and in[id] != x) return error.ToldTwice;
                in[id] = x;
            }
            for (std.enums.values(receipts.tap.Which)) |w| if (p.lacks(&r, w)) {
                lacking[x].insert(w);
                first.set(w, @min(first.get(w), x));
            };
        }
        for (p.acts.items, in) |*a, told| {
            if (a.hi < p.given and told == 0) {
                for (a.lo + 1..a.hi + 2) |y| {
                    if (lacking[y].contains(whichOf(a.kind))) break;
                } else return error.SilentMiss;
            }
        }
        // By the latest receipt that shows something, all done before it is shown or said missing.
        for (in, 0..) |x, id| if (x != 0) for (p.acts.items[0..id], in[0..id]) |*c, told| {
            if ((told == 0 or told > x) and first.get(whichOf(c.kind)) > x) return error.CauseMissing;
        };
        if (settled and !p.lossy) for (1..p.given + 1) |x| if (lacking[x].count() > 0) return error.MissingForNothing;
    }

    /// One history, and the first law a receipt of it broke.
    fn run(seed: u64, planted: rec.Planted) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        const region = try gpa.alignedAlloc(u8, .@"8", region_len);
        defer gpa.free(region);
        var p: Paper = .{ .arena = arena.allocator(), .random = prng.random(), .planted = planted, .region = region, .calm = seed % 2 == 0 };
        defer if (p.link) |l| l.destroy();
        try p.start();
        for (0..70) |i| {
            try p.step();
            if (i % 14 == 13) try p.check(false);
        }
        try p.settle();
        try p.check(true);
    }
};

test "a program the kernel reports after its checkpoint's mark had to go in without it is in that checkpoint's receipt, once, though the recorder lost the count in between" {
    // Whether the recorder said it holds the lines from before that: those it did not come again.
    for ([_]bool{ true, false }) |says| {
        errdefer std.debug.print("lines acknowledged: {}\n", .{says});
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var prng: std.Random.DefaultPrng = .init(1);
        const region = try gpa.alignedAlloc(u8, .@"8", Paper.region_len);
        defer gpa.free(region);
        var p: Paper = .{ .arena = arena, .random = prng.random(), .planted = .{}, .region = region, .calm = true };
        defer if (p.link) |l| l.destroy();
        const kernel = @backingInt(rec.Stream.kernel_ring);
        try p.start();
        try p.hear();
        // Program 0 is reported, and program 1 has its place in the ring alone.
        try p.act(.process);
        p.readRings(true);
        try p.act(.process);
        p.holdLast(0);
        while (p.given < 1) try p.checkpoint();
        // The mark's time is up.
        p.link.?.opts.moment_wait_ms = 0;
        p.link.?.ringsRead(.of(&p.reader.?));
        try p.deliver(kernel, 1000, says);
        try p.countsDie();
        try p.hear();
        p.writeLate();
        p.readRings(true);
        try p.act(.process);
        p.readRings(true);
        try p.deliver(kernel, 1000, true);
        while (p.given < 2) try p.checkpoint();
        for ([_][]const u8{ "01", "2" }, 1..) |want, id| {
            const lines = try receipts.parseLines(arena, p.text.items);
            const r = try receipts.receiptAlongOf(arena, "c1", lines, try receipts.causalMarks(arena, lines), null, id, true);
            var got: std.ArrayList(u8) = .empty;
            for (r.lines) |*l| if (std.mem.eql(u8, l.kind, "process")) try got.print(arena, "{d}", .{receipts.intField(l.object, "pid").?});
            try testing.expectEqualStrings(want, got.items);
        }
    }
}

test "random acts of every kind, a ring that wraps, places never written, no room, links that break and power-offs: no receipt shows an effect without its cause unless it says what it lacks" {
    for (0..150) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        try Paper.run(seed, .{});
    }
    // Each rule left out is caught.
    inline for (@typeInfo(rec.Planted).@"struct".field_names) |rule| {
        var planted: rec.Planted = .{};
        @field(planted, rule) = true;
        for (0..400) |seed| {
            Paper.run(seed, planted) catch |err| switch (err) {
                error.WrongClaim, error.SilentMiss, error.CauseMissing, error.ToldTwice, error.MissingForNothing => break,
                else => return err,
            };
        } else {
            std.debug.print("{s} was left out, and nothing caught it\n", .{rule});
            return error.TestUnexpectedResult;
        }
    }
}

test "a fork's diff from the checkpoint it was made of holds its files whose lines come late, and none of its parent's later ones" {
    var b: Bench = .{ .tmp = undefined };
    try b.start("record-fork-late", diffDriver(&b));
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const main = try b.startMain();
    const opts: rec.Options = .{ .retry_ms = 20, .heartbeat_ms = 200, .moments = true };
    const parent = try rec.Link.create(gpa, b.tmp.path(), main, opts);
    defer parent.destroy();
    parent.diskAt(0);
    _ = parent.diskEvent(diskFact(.create, 1, 1), null);
    try parent.start();
    parent.diskAt(1);
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } });
    _ = parent.diskEvent(diskFact(.create, 2, 1), null);
    try waitHeld(parent, &.{.disk_tap});
    const made = try b.calls.?.call(&.{ .checkpoints = .{ .fork = .{ .computer = @fromBackingInt(main), .checkpoint = @fromBackingInt(1), .name = try api.ComputerName.init("fork") } } });
    try waitIdle(b.tmp.path());
    const fork = @backingInt(made.accepted.computer.computer);
    try b.call(.{ .computers = .{ .start = .{ .computer = @fromBackingInt(fork) } } });
    // A fork's disk has no checkpoint of its own.
    const link = try rec.Link.create(gpa, b.tmp.path(), fork, opts);
    defer link.destroy();
    link.diskAt(0);
    try link.start();
    try waitHeld(link, &.{.disk_tap});
    holdDisk(link, true);
    _ = link.diskEvent(diskFact(.create, 3, 1), null);
    link.diskAt(2);
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(fork), .label = null } } });
    const early = try Told.of(&b, arena_state.allocator(), fork, 1, 2);
    try testing.expectEqual(@as(usize, 0), early.added.len);
    try testing.expectEqual(@as(usize, 1), early.gaps.len);
    holdDisk(link, false);
    try waitHeld(link, &.{.disk_tap});
    const told = try Told.of(&b, arena_state.allocator(), fork, 1, 2);
    try testing.expectEqualSlices(u64, &.{3}, told.added);
    try testing.expectEqual(@as(usize, 0), told.gaps.len);
}

test "the engine remembers no place of the opinions that their helper can still take back" {
    try testing.expect(rec.Opinions.append_max <= loop.Engine.OpinionPlaces.apart);
}

test "an engine whose record socket cannot be made does not start, and leaves no socket of its callers behind" {
    var tmp = try support.TmpDir.make("record-sock-fails");
    defer tmp.remove();
    var b1: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&b1, "run"));
    // A directory where the record's socket goes: it cannot be removed to make the socket.
    var b2: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&b2, "run/record.sock"));
    var mock: drivers.MockDriver = .{};
    try testing.expectError(error.ListenFailed, loop.Engine.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .keychain = null }));
    var b3: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try tmp.sub(&b3, "run/engine.sock")));
}

test "a source that sends nothing past the idle time is closed, its count left open to take up again" {
    var b: Bench = .{ .tmp = undefined };
    try b.startIdle("record-idle", null, 300);
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const main = try b.setupMain();
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/run/record.sock", .{b.tmp.path()});
    const probe = [2]u8{ 1, 1 };
    const fd = try socket.connect(path);
    defer sys.close(fd);
    socket.setTimeouts(fd, 5000);
    var h: [21]u8 = undefined;
    try sendFrame(fd, main, probe, hello(&h, 77));
    try testing.expectEqual(@as(u8, 1), (try readAnswer(fd, main, probe)).what);
    // Nothing more is sent: the engine closes the peer.
    var more: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try socket.recvFull(fd, &more));
    const text = try b.record(arena_state.allocator(), main);
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{"\"mark\":\"count_open\""}));
    try testing.expectEqual(@as(usize, 0), linesWith(text, &.{"\"cause\":\"source_died\""}));
}

test "an engine whose start fails on any allocation, the record's server among them, leaves no socket and frees all it took" {
    var tmp = try support.TmpDir.make("record-start-oom");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    var b1: sys.PathBuf = undefined;
    var b2: sys.PathBuf = undefined;
    const engine_sock = try tmp.sub(&b1, "run/engine.sock");
    const record_sock = try tmp.sub(&b2, "run/record.sock");
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        if (loop.Engine.start(failing.allocator(), .{ .data = tmp.path(), .driver = mock.driver(), .keychain = null, .ops = &support.no_flush_sys })) |e| {
            e.deinit(.clean);
            try testing.expect(fail_index > 0);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectError(error.NotFound, sys.stat(engine_sock));
            try testing.expectError(error.NotFound, sys.stat(record_sock));
        }
        try testing.expect(fail_index < 10_000);
    }
}
