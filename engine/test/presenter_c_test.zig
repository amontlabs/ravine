//! A presenter through the C interface, as a window uses it: it follows a real engine on its socket, waits on
//! one descriptor and nothing else, shows, asks, reads, and closes. Reached from `c_api_test.zig`.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const ravine = @import("ravine_client");
const h = @import("ravine_client_h");
const support = @import("support");

const api = engine.api;
const sys = io.sys;
const testing = std.testing;
const gpa = testing.allocator;

/// A window: a presenter, and the buffer it reads into, which grows when it is told to.
const Window = struct {
    p: ravine.RavinePresenter,
    wake: i32,
    seen: ravine.RavineVersions = std.mem.zeroes(ravine.RavineVersions),
    buf: std.ArrayList(u8) = .empty,
    /// How many times a read had to be asked again with a longer buffer.
    grown: usize = 0,

    fn open(data: []const u8) !Window {
        const config = try std.fmt.allocPrint(gpa, "{{\"hosts\":[{{\"data_dir\":\"{s}\"}}]}}", .{data});
        defer gpa.free(config);
        var p: ravine.RavinePresenter = 0;
        try testing.expectEqual(0, ravine.ravine_presenter_open(config.ptr, config.len, &p));
        return .{ .p = p, .wake = ravine.ravine_presenter_wake_fd(p) };
    }

    fn deinit(w: *Window) void {
        w.buf.deinit(gpa);
    }

    /// Waits on the descriptor until something moved on.
    fn waitWake(w: *Window) !void {
        if (!try io.socket.pollReadable(w.wake, 10_000)) return error.NeverWoken;
        const before = w.seen.total;
        try testing.expectEqual(0, ravine.ravine_presenter_poll_versions(w.p, &w.seen));
        try testing.expect(w.seen.total > before);
        try testing.expect(w.seen.dirty_mask != 0);
    }

    fn show(w: *Window, view: []const u8) !void {
        try testing.expectEqual(0, ravine.ravine_presenter_show(w.p, view.ptr, view.len));
    }

    fn act(w: *Window, action: []const u8, secret: []u8) !u64 {
        var id: u64 = 0;
        try testing.expectEqual(0, ravine.ravine_presenter_act(w.p, action.ptr, action.len, secret.ptr, secret.len, &id));
        try testing.expect(id > 0);
        return id;
    }

    fn read(w: *Window, query: []const u8) ![]const u8 {
        var len: usize = 0;
        while (true) {
            const code = ravine.ravine_presenter_read(w.p, query.ptr, query.len, w.buf.items.ptr, w.buf.items.len, &len);
            if (code == 0) return w.buf.items[0..len];
            if (code != h.RAVINE_BUFFER_TOO_SMALL) return error.NotRead;
            // Another may have been longer meanwhile, and the length is that of one answer to the byte.
            try testing.expect(len > w.buf.items.len);
            try w.buf.resize(gpa, len);
            w.grown += 1;
        }
    }

    /// Waits until the answer to `query` holds `text`, reading it only when the window is woken.
    fn waitRead(w: *Window, query: []const u8, text: []const u8) ![]const u8 {
        while (true) {
            const got = try w.read(query);
            if (std.mem.indexOf(u8, got, text) != null) return got;
            w.waitWake() catch |err| {
                std.debug.print("{s}\nlacks {s}\n", .{ got, text });
                return err;
            };
        }
    }
};

const actions_query = "{\"kind\":\"actions\",\"data\":{}}";

/// Waits until action `id` ended done: its id is among those ended, and it is not under way.
fn waitDone(w: *Window, id: u64) !void {
    while (true) {
        const got = try std.json.parseFromSlice(std.json.Value, gpa, try w.read(actions_query), .{});
        defer got.deinit();
        for (got.value.object.get("ended").?.array.items) |a| if (a.object.get("id").?.integer == @as(i64, @intCast(id))) {
            return testing.expectEqualStrings("done", a.object.get("end").?.string);
        };
        try w.waitWake();
    }
}

test "a window follows an engine on its socket, asks it for a computer and a secret, and reads what came of it" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-presenter");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    errdefer r.stop(gpa) catch {};

    var w: Window = try .open(tmp.path());
    defer w.deinit();
    errdefer _ = ravine.ravine_presenter_close(w.p, h.RAVINE_QUIT_DETACH, 0);
    try testing.expect(w.wake >= 0);
    _ = try w.waitRead("{\"kind\":\"fleet\"}", "\"phase\":\"live\"");
    // A length told is that of the answer: the window asked again once, for each longer one.
    try testing.expect(w.grown > 0);

    const setup = "{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"computers\",\"data\":{\"kind\":\"setup\",\"data\":{\"name\":\"dev\",\"network_mode\":\"limited\"}}}}}";
    try waitDone(&w, try w.act(setup, &.{}));
    _ = try w.waitRead("{\"kind\":\"projection\",\"data\":{}}", "\"name\":\"dev\"");
    try testing.expect(w.seen.projection > 0);

    var value = "TOPSECRET_ALPHA_9999".*;
    const add = "{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"secrets\",\"data\":{\"kind\":\"add\",\"data\":{\"name\":\"KEY\",\"allowed_hosts\":[\"a.dev\"]}}}}}";
    const added = try w.act(add, &value);
    try testing.expect(std.mem.allEqual(u8, &value, 0));
    try waitDone(&w, added);
    const said = try w.read(actions_query);
    try testing.expect(std.mem.indexOf(u8, said, "TOPSECRET") == null);
    // Wiped too where nothing is asked, whatever is wrong.
    var id: u64 = 9;
    for ([_]struct { ravine.RavinePresenter, []const u8, ?*u64 }{ .{ w.p + 1, add, &id }, .{ 0, "{}", &id }, .{ w.p, "{", &id }, .{ w.p, add, null }, .{ w.p, "{\"host\":4,\"do\":{\"kind\":\"reconnect\"}}", &id } }) |case| {
        value = "TOPSECRET_ALPHA_9999".*;
        try testing.expect(ravine.ravine_presenter_act(case[0], case[1].ptr, case[1].len, &value, value.len, case[2]) != 0);
        try testing.expect(std.mem.allEqual(u8, &value, 0));
        try testing.expectEqual(0, id);
    }

    // The record of the computer, drawn and listed once it is read.
    try w.show("{\"computer\":1,\"lens\":\"network\",\"docks\":[{\"kind\":\"secrets\"}],\"poll_fleet\":true}");
    _ = try w.waitRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":50}}", "computer_added");
    var meta: ravine.RavineFeedMeta = undefined;
    try testing.expectEqual(0, ravine.ravine_presenter_feed_meta(w.p, 0, 1, &meta));
    try testing.expect(meta.lines > 0);
    var columns: [4]ravine.RavineGrainCol = undefined;
    var len: usize = 0;
    const asked: ravine.RavineGrainReq = .{ .computer = 1, .t0_ns = meta.first_ns, .t1_ns = std.math.maxInt(i64), .from_checkpoint = 0, .to_checkpoint = 0, .host = 0, .keeps_later = true };
    try testing.expectEqual(0, ravine.ravine_presenter_grain_project(w.p, &asked, &columns, columns.len, &len));
    try testing.expectEqual(4, len);
    try testing.expect(columns[0].flags & h.RAVINE_GRAIN_CONTROL != 0);
    var counts: ravine.RavineStratumCounts = undefined;
    try testing.expectEqual(0, ravine.ravine_presenter_stratum_counts(w.p, 0, 1, try sys.tryWallNs(), &counts, null, 0, &len));
    try testing.expect(!counts.is_idle);
    _ = try w.waitRead("{\"kind\":\"network\",\"data\":{\"computer\":1}}", "\"value\":{\"v\":10,\"allowed\":[");
    _ = try w.waitRead("{\"kind\":\"aux\",\"data\":{\"ask\":{\"kind\":\"secrets\"}}}", "\"name\":\"KEY\"");
    _ = try w.waitRead("{\"kind\":\"history_rows\",\"data\":{\"count\":20}}", "dev");

    // What is asked of this Mac is done off the window's thread, and handed out once.
    const local = try std.fmt.allocPrint(gpa, "{{\"do\":{{\"kind\":\"local\",\"data\":{{\"op\":\"hosts_read\",\"args\":{{\"data_dir\":\"{s}\"}}}}}}}}", .{tmp.path()});
    defer gpa.free(local);
    var query: [80]u8 = undefined;
    const job = try std.fmt.bufPrint(&query, "{{\"kind\":\"job_result\",\"data\":{{\"id\":{d}}}}}", .{try w.act(local, &.{})});
    while (true) {
        const got = w.read(job) catch break;
        if (std.mem.indexOf(u8, got, "\"state\":\"ended\"") == null) {
            try w.waitWake();
            continue;
        }
        try testing.expect(std.mem.indexOf(u8, got, "\"result\":{\"v\":10,\"whole\":true,\"hosts\":[]") != null);
        try testing.expectError(error.NotRead, w.read(job));
        break;
    }

    // An engine that stops and starts again is followed again, and nothing is asked of the one gone.
    try r.stop(gpa);
    _ = try w.waitRead("{\"kind\":\"fleet\"}", "\"phase\":\"disconnected\"");
    try testing.expectEqual(@backingInt(api.ErrorCode.engine_unreachable), ravine.ravine_presenter_act(w.p, setup, setup.len, null, 0, &id));
    const again = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    _ = try w.waitRead("{\"kind\":\"fleet\"}", "\"phase\":\"live\"");
    _ = try w.waitRead("{\"kind\":\"projection\",\"data\":{}}", "\"name\":\"dev\"");
    try testing.expectEqual(0, ravine.ravine_presenter_close(w.p, h.RAVINE_QUIT_DETACH, 5_000));
    try testing.expectEqual(-1, ravine.ravine_presenter_wake_fd(w.p));
    try testing.expect(!sys.isOpen(w.wake));
    try again.stop(gpa);
}

/// Puts another letter in the first line of the record of computer 1 on disk: its hash is no longer its own.
fn damageRecord(data: []const u8, history: []const u8) !void {
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/record/h{s}/c1", .{ data, history });
    const names = try sys.listDir(gpa, dir);
    defer sys.freeNames(gpa, names);
    for (names) |name| if (std.mem.endsWith(u8, name, ".ravinerec")) {
        var file_buf: sys.PathBuf = undefined;
        const file = try sys.pathZ(&file_buf, "{s}/{s}", .{ dir, name });
        const bytes = try sys.readFileAlloc(gpa, file, 1 << 22);
        defer gpa.free(bytes);
        const at = std.mem.indexOf(u8, bytes, "computer_added") orelse continue;
        const fd = try sys.open(file, .write_existing);
        defer sys.close(fd);
        return sys.pwriteAll(fd, "X", at);
    };
    return error.NoLine;
}

test "a window reads how a receipt is cut, the files since, the names History takes and who waits, and has a record checked" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-presenter-parity");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    errdefer r.stop(gpa) catch {};
    var w: Window = try .open(tmp.path());
    defer w.deinit();
    errdefer _ = ravine.ravine_presenter_close(w.p, h.RAVINE_QUIT_DETACH, 0);
    const fleet = "{\"kind\":\"fleet\"}";
    _ = try w.waitRead(fleet, "\"phase\":\"live\"");
    const checkpoint = "{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"checkpoints\",\"data\":{\"kind\":\"create\",\"data\":{\"computer\":1,\"label\":null}}}}}";
    for ([_][]const u8{
        "{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"computers\",\"data\":{\"kind\":\"setup\",\"data\":{\"name\":\"dev\",\"network_mode\":\"limited\"}}}}}",
        "{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"computers\",\"data\":{\"kind\":\"start\",\"data\":{\"computer\":1}}}}}",
        checkpoint,
        checkpoint,
    }) |text| try waitDone(&w, try w.act(text, &.{}));
    _ = try w.waitRead(fleet, "\"waiting_asks\":0");
    try testing.expect(std.mem.indexOf(u8, try w.read(fleet), "\"held_asks\":[]") != null);

    // A request of the computer waits for an answer, as its helper says it.
    var history: [32]u8 = undefined;
    const helper_gen: u32 = gen: {
        const got = try std.json.parseFromSlice(std.json.Value, gpa, try w.read("{\"kind\":\"projection\",\"data\":{}}"), .{});
        defer got.deinit();
        const state = got.value.object;
        @memcpy(&history, state.get("history").?.string);
        break :gen @intCast(state.get("computers").?.array.items[0].object.get("helper_gen").?.integer);
    };
    try mock.observe(.{ .held = .{
        .computer = @fromBackingInt(1),
        .helper_gen = helper_gen,
        .fingerprint = @splat(0xab),
        .host = try .init("api.example.com"),
        .port = 0,
        .method = try .init("GET"),
        .path = try .init("/v1"),
        .body_sha256 = null,
        .rule_version = 1,
    } });
    _ = try w.waitRead(fleet, "\"waiting_asks\":1");
    _ = try w.waitRead(fleet, "\"host\":\"api.example.com\"");
    // A second held ask advances computer 1's ask_revision beyond the first held line's revision.
    try mock.observe(.{ .held = .{
        .computer = @fromBackingInt(1),
        .helper_gen = helper_gen,
        .fingerprint = @splat(0xcd),
        .host = try .init("api2.example.com"),
        .port = 0,
        .method = try .init("GET"),
        .path = try .init("/v2"),
        .body_sha256 = null,
        .rule_version = 1,
    } });
    _ = try w.waitRead(fleet, "\"waiting_asks\":2,\"ask_revision\":2");

    // What the lines read say of the receipts, of the files since the last and of History.
    try w.show("{\"computer\":1}");
    const to_first = "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"to\":1,\"count\":5}}";
    _ = try w.waitRead(to_first, "\"receipt_status\":\"cut\",\"segments\":[{\"computer\":1,\"name\":\"dev\",\"after\":0,\"through\":");
    const never_taken = "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"to\":99,\"count\":5}}";
    try testing.expect(std.mem.endsWith(u8, try w.read(never_taken), "\"receipt_status\":\"unknown\",\"segments\":[]}"));
    const since = "{\"kind\":\"since_checkpoint\",\"data\":{\"computer\":1}}";
    const nothing = "\"file_changes\":[],\"file_gaps\":[],\"file_gap_count\":0,\"unreadable_count\":0,\"is_cut\":false,\"other_counts\":[]}";
    try testing.expectEqualStrings("{\"v\":10,\"checkpoint\":2," ++ nothing, try w.waitRead(since, "\"checkpoint\":2,"));
    var since_zero_len: usize = 0;
    const since_zero = "{\"kind\":\"since_checkpoint\",\"data\":{\"computer\":0}}";
    try testing.expectEqual(@backingInt(api.ErrorCode.unknown_computer), ravine.ravine_presenter_read(w.p, since_zero, since_zero.len, null, 0, &since_zero_len));
    try testing.expectEqualStrings("{\"v\":10,\"gap_times\":[]}", try w.read("{\"kind\":\"grain_gaps\",\"data\":{\"computer\":1}}"));
    const entries = "{\"kind\":\"history_rows\",\"data\":{\"count\":20}}";
    _ = try w.waitRead(entries, "\"line_seq\":1,\"record_of\":1,\"computer\":1,");
    _ = try w.waitRead(entries, "\"computer_names\":{\"1\":\"dev\"}");
    // Adding a secret reads record 0 (which holds every engine event); computer 1's entries must keep record_of: 1.
    var secret_val = "SECRET_FOR_RECORD_ZERO".*;
    try waitDone(&w, try w.act("{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"secrets\",\"data\":{\"kind\":\"add\",\"data\":{\"name\":\"KEY\",\"allowed_hosts\":[\"a.dev\"]}}}}}", &secret_val));
    _ = try w.waitRead(entries, "\"record_of\":null,\"computer\":null,\"category\":\"boundary\",\"title\":\"Added secret KEY\"");
    try testing.expect(std.mem.indexOf(u8, try w.read(entries), "\"line_seq\":1,\"record_of\":1,\"computer\":1,") != null);

    // Checked when the window asks, and found damaged once it is.
    const verify = "{\"do\":{\"kind\":\"verify_record\",\"data\":{\"computer\":1}}}";
    const verify_none = "{\"do\":{\"kind\":\"verify_record\",\"data\":{\"computer\":9}}}";
    var id: u64 = 9;
    try testing.expectEqual(@backingInt(api.ErrorCode.unknown_computer), ravine.ravine_presenter_act(w.p, verify_none, verify_none.len, null, 0, &id));
    try damageRecord(tmp.path(), &history);
    try testing.expect(std.mem.indexOf(u8, try w.read(fleet), "\"check\"") == null);
    id = 9;
    try testing.expectEqual(0, ravine.ravine_presenter_act(w.p, verify, verify.len, null, 0, &id));
    try testing.expectEqual(0, id);
    _ = try w.waitRead(fleet, "\"check\":{\"is_unchecked\":false,\"bad_seq\":1,");
    try testing.expectEqual(0, ravine.ravine_presenter_close(w.p, h.RAVINE_QUIT_DETACH, 5_000));
    try r.stop(gpa);
}

test "a window that closes stops the computers and the engine of this Mac when told to" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-quit");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .managed_by_app = true, .ops = &support.no_flush_sys });
    errdefer r.stop(gpa) catch {};
    var w: Window = try .open(tmp.path());
    defer w.deinit();
    _ = try w.waitRead("{\"kind\":\"fleet\"}", "\"phase\":\"live\"");
    try waitDone(&w, try w.act("{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"computers\",\"data\":{\"kind\":\"setup\",\"data\":{\"name\":\"dev\",\"network_mode\":\"open\"}}}}}", &.{}));
    try waitDone(&w, try w.act("{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"computers\",\"data\":{\"kind\":\"start\",\"data\":{\"computer\":1}}}}}", &.{}));
    _ = try w.waitRead("{\"kind\":\"fleet\"}", "\"state\":\"running\"");
    try testing.expectEqual(0, ravine.ravine_presenter_close(w.p, h.RAVINE_QUIT_STOP_ALL, 20_000));
    // The engine ended by itself, its computer stopped first.
    for (0..2_000) |_| {
        if (r.returned.load(.acquire)) break;
        sys.sleepMs(5);
    }
    try testing.expect(r.returned.load(.acquire));
    try testing.expectEqual(.stopped, r.engine.state().computers.constSlice()[0].state);
    try r.stop(gpa);
}

test "the presenter's functions refuse what they are not given, and its numbers are those of the header" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    const presenter = ravine.appcore.presenter;
    const topics = [_]c_int{ h.RAVINE_TOPIC_FLEET, h.RAVINE_TOPIC_PROJECTION, h.RAVINE_TOPIC_ACTIONS, h.RAVINE_TOPIC_RECORD, h.RAVINE_TOPIC_HISTORY, h.RAVINE_TOPIC_AUX, h.RAVINE_TOPIC_JOBS };
    for (std.enums.values(presenter.Topic), topics) |topic, bit| try testing.expectEqual(@as(u64, 1) << @backingInt(topic), @as(u64, @intCast(bit)));
    for (std.enums.values(presenter.Quit), [_]c_int{ h.RAVINE_QUIT_DETACH, h.RAVINE_QUIT_STOP_IDLE, h.RAVINE_QUIT_STOP_ALL }) |quit, of_header| try testing.expectEqual(@as(c_int, @backingInt(quit)), of_header);
    try testing.expectEqual(1012, h.RAVINE_BUFFER_TOO_SMALL);
    try testing.expectEqual(1012, @backingInt(ravine.Code.buffer_too_small));

    const invalid = @backingInt(ravine.Code.invalid_argument);
    const none = @backingInt(ravine.Code.invalid_handle);
    const config = "{\"hosts\":[{}]}";
    var p: ravine.RavinePresenter = 0;
    for ([_][]const u8{ "{\"hosts\":[{\"data\":\"/d\"}]}", "{\"hosts\":[],\"later\":1}" }) |bad| try testing.expectEqual(invalid, ravine.ravine_presenter_open(bad.ptr, bad.len, &p));
    try testing.expectEqual(0, ravine.ravine_presenter_open(config, config.len, &p));
    var versions: ravine.RavineVersions = undefined;
    var id: u64 = 0;
    var len: usize = 0;
    var out: [16]u8 = undefined;
    for ([_]u64{ 0, p + 1 }) |other| {
        try testing.expectEqual(-1, ravine.ravine_presenter_wake_fd(other));
        try testing.expectEqual(none, ravine.ravine_presenter_poll_versions(other, &versions));
        try testing.expectEqual(none, ravine.ravine_presenter_show(other, "{}", 2));
        try testing.expectEqual(none, ravine.ravine_presenter_act(other, "{}", 2, null, 0, &id));
        try testing.expectEqual(none, ravine.ravine_presenter_read(other, "{}", 2, &out, out.len, &len));
        try testing.expectEqual(none, ravine.ravine_presenter_close(other, 0, 0));
    }
    try testing.expectEqual(invalid, ravine.ravine_presenter_poll_versions(p, null));
    try testing.expectEqual(invalid, ravine.ravine_presenter_show(p, null, 2));
    for ([_][]const u8{ "", "[]", "{\"lens\":\"later\"}", "{\"later\":1}" }) |bad| try testing.expectEqual(invalid, ravine.ravine_presenter_show(p, bad.ptr, bad.len));
    try testing.expectEqual(invalid, ravine.ravine_presenter_act(p, null, 2, null, 0, &id));
    try testing.expectEqual(invalid, ravine.ravine_presenter_act(p, "{}", 2, null, 3, &id));
    const start = "{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"computers\",\"data\":{\"kind\":\"start\",\"data\":{\"computer\":1}}}}}";
    try testing.expectEqual(@backingInt(api.ErrorCode.engine_unreachable), ravine.ravine_presenter_act(p, start, start.len, null, 0, &id));
    try testing.expectEqual(invalid, ravine.ravine_presenter_read(p, "{\"kind\":\"fleet\"}", 16, null, 3, &len));
    try testing.expectEqual(invalid, ravine.ravine_presenter_read(p, "{\"kind\":\"fleet\"}", 16, &out, out.len, null));
    try testing.expectEqual(invalid, ravine.ravine_presenter_read(p, "{\"kind\":\"later\"}", 16, &out, out.len, &len));
    try testing.expectEqual(h.RAVINE_BUFFER_TOO_SMALL, ravine.ravine_presenter_read(p, "{\"kind\":\"fleet\"}", 16, null, 0, &len));
    try testing.expect(len > out.len);
    try testing.expectEqual(invalid, ravine.ravine_presenter_close(p, 3, 0));
    try testing.expectEqual(0, ravine.ravine_presenter_close(p, h.RAVINE_QUIT_STOP_ALL, 0));
}

test "a job of this Mac takes the arguments its function has, and no other" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    const config = "{\"hosts\":[]}";
    var p: ravine.RavinePresenter = 0;
    try testing.expectEqual(0, ravine.ravine_presenter_open(config, config.len, &p));
    var w: Window = .{ .p = p, .wake = ravine.ravine_presenter_wake_fd(p) };
    defer w.deinit();
    defer _ = ravine.ravine_presenter_close(p, h.RAVINE_QUIT_DETACH, 0);
    const invalid = std.fmt.comptimePrint("\"code\":{d}", .{@backingInt(ravine.Code.invalid_argument)});
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "hosts_read", "{\"data_dir\":\"/nonexistent\"}", "\"code\":0" },
        .{ "hosts_read", "{\"data_dir\":\"/nonexistent\",\"later\":1}", invalid },
        .{ "hosts_read", "{\"data_dir\":1}", invalid },
        .{ "server_check", "{\"ssh_target\":\"-o\",\"remote_dir\":\"/d\"}", invalid },
        .{ "server_check", "{\"ssh_target\":\"a b\"}", "\"result\":\"invalid_target\"" },
        .{ "later", "{}", invalid },
    }) |case| {
        var buf: [256]u8 = undefined;
        const id = try w.act(try std.fmt.bufPrint(&buf, "{{\"do\":{{\"kind\":\"local\",\"data\":{{\"op\":\"{s}\",\"args\":{s}}}}}}}", .{ case[0], case[1] }), &.{});
        var query: [80]u8 = undefined;
        const asks = try std.fmt.bufPrint(&query, "{{\"kind\":\"job_result\",\"data\":{{\"id\":{d}}}}}", .{id});
        while (true) {
            // Read once it ended, it is forgotten.
            const got = try w.read(asks);
            if (std.mem.indexOf(u8, got, "\"state\":\"ended\"") == null) {
                try w.waitWake();
                continue;
            }
            errdefer std.debug.print("{s} {s}: {s}\n", .{ case[0], case[1], got });
            try testing.expect(std.mem.indexOf(u8, got, case[2]) != null);
            break;
        }
    }
}

/// An allocator that fails one allocation, and looks, at each block given back while it is told to, whether
/// another thread can use the table of the presenters open.
const Watching = struct {
    fail_at: usize,
    at: usize = 0,
    is_opening: bool = false,
    was_held: bool = false,

    fn allocator(w: *Watching) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *Watching = @ptrCast(@alignCast(ctx));
        defer _ = @atomicRmw(usize, &w.at, .Add, 1, .acq_rel);
        return if (@atomicLoad(usize, &w.at, .acquire) == w.fail_at) null else std.heap.smp_allocator.rawAlloc(len, alignment, ra);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const w: *Watching = @ptrCast(@alignCast(ctx));
        std.heap.smp_allocator.rawFree(memory, alignment, ra);
        if (!w.is_opening or w.was_held) return;
        const Other = struct {
            is_over: std.atomic.Value(bool) = .init(false),

            fn run(o: *@This()) void {
                _ = ravine.ravine_presenter_wake_fd(0);
                o.is_over.store(true, .release);
            }
        };
        // It outlives this when it waits: the table is free again soon after.
        const other = std.heap.smp_allocator.create(Other) catch return;
        other.* = .{};
        const thread = std.Thread.spawn(.{}, Other.run, .{other}) catch return;
        for (0..200) |_| {
            if (other.is_over.load(.acquire)) break;
            sys.sleepMs(1);
        }
        w.was_held = !other.is_over.load(.acquire);
        thread.detach();
    }
};

test "a presenter that cannot be opened is let go of while the others are used" {
    defer ravine.useAllocator(null);
    const config = "{\"hosts\":[{}]}";
    var at: usize = 0;
    while (true) : (at += 1) {
        var watching: Watching = .{ .fail_at = at };
        ravine.useAllocator(watching.allocator());
        var p: ravine.RavinePresenter = 0;
        watching.is_opening = true;
        const code = ravine.ravine_presenter_open(config, config.len, &p);
        watching.is_opening = false;
        errdefer std.debug.print("allocation {d} failed\n", .{at});
        try testing.expect(!watching.was_held);
        if (code == 0) {
            try testing.expectEqual(0, ravine.ravine_presenter_close(p, h.RAVINE_QUIT_DETACH, 0));
            break;
        }
        try testing.expectEqual(@backingInt(ravine.Code.out_of_memory), code);
    }
    try testing.expect(at > 3);
}
