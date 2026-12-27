//! What the engine's tests share: a short private directory for an engine's data, an engine
//! running on a thread of the test, and a search of every file under a directory.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const client_mod = @import("client");
const recorder = @import("recorder");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const socket = io.socket;

/// A directory for one test, removed with everything in it at the end. It is made under
/// `$ATELIER_TMP` when that is short enough for a socket path, else under `/tmp`.
pub const TmpDir = struct {
    buf: sys.PathBuf,
    len: usize,

    pub fn make(name: []const u8) !TmpDir {
        var rnd: [4]u8 = undefined;
        try sys.randomBytes(&rnd);
        const given = blk: {
            if (sys.getenv("ATELIER_TMP")) |t| {
                if (t.len < 40) break :blk t;
            }
            break :blk "/tmp";
        };
        // The base with its links resolved (`/tmp` is a link on a Mac): an export refuses a
        // path through a link.
        var given_buf: sys.PathBuf = undefined;
        var real_buf: [sys.path_max]u8 = undefined;
        const base = try sys.realpath(try sys.pathZ(&given_buf, "{s}", .{given}), &real_buf);
        var d: TmpDir = .{ .buf = undefined, .len = 0 };
        const p = try sys.pathZ(&d.buf, "{s}/ravine-{s}-{x}", .{ std.mem.trimEnd(u8, base, "/"), name, std.mem.readInt(u32, &rnd, .little) });
        d.len = p.len;
        try sys.mkdirPrivate(p);
        return d;
    }

    pub fn path(self: *const TmpDir) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    /// A path under the directory.
    pub fn sub(self: *const TmpDir, buf: *sys.PathBuf, rel: []const u8) ![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ self.path(), rel });
    }

    pub fn remove(self: *const TmpDir) void {
        removeTree(std.testing.allocator, self.path());
    }

    pub fn removeWith(self: *const TmpDir, gpa: std.mem.Allocator) void {
        removeTree(gpa, self.path());
    }
};

/// A recipe with a package, a host and a secret, and the lock `ravine recipe add` makes of it.
const recipe_source =
    \\system = "ubuntu-26.04"
    \\[packages]
    \\git = "latest"
    \\[rules]
    \\allow = ["github.com"]
    \\[secrets]
    \\require = ["GITHUB_TOKEN"]
    \\
;
pub const recipe_lock =
    \\{
    \\  "lock_version": 2,
    \\  "system": "ubuntu-26.04",
    \\  "nix_version": "2.31.3",
    \\  "nixpkgs": [
    \\    {
    \\      "id": "a",
    \\      "branch": "nixpkgs-unstable",
    \\      "rev": "0000000000000000000000000000000000000000",
    \\      "nar_hash": "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    \\    }
    \\  ],
    \\  "packages": [
    \\    {
    \\      "name": "git",
    \\      "origin": "nixpkgs",
    \\      "asks": "latest",
    \\      "version": "2.49.0",
    \\      "nixpkgs": "a",
    \\      "licence": "free",
    \\      "arm64": {
    \\        "prebuilt": true
    \\      },
    \\      "x86_64": {
    \\        "prebuilt": true
    \\      }
    \\    }
    \\  ],
    \\  "recipe_sha256": "de3763f83aaa1f1da7b13fc8fef561a491c6248a51f63aa10344616fcae8f61c",
    \\  "content_hash": "40bcf0808dedee3709069e8137c735afe7b99112bb05cdb0531ed47ceb9e08f2"
    \\}
    \\
;

/// Writes `recipe_source` as the recipe registered under `name` in `data`, with `lock` as its lock.
pub fn registerRecipe(data: []const u8, name: []const u8, lock: []const u8) !void {
    var buf: sys.PathBuf = undefined;
    for ([_][]const u8{ "", "/definitions" }) |rel| try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/recipes{s}", .{ data, rel }));
    const dir = try sys.pathZ(&buf, "{s}/recipes/definitions/{s}", .{ data, name });
    try sys.mkdirPrivate(dir);
    try sys.writeFileAtomic(dir, "recipe.toml", recipe_source);
    try sys.writeFileAtomic(dir, "lock.json", lock);
}

pub fn removeTree(gpa: std.mem.Allocator, p: [:0]const u8) void {
    const info = sys.stat(p) catch return;
    switch (info.kind) {
        .directory => {
            const names = sys.listDir(gpa, p) catch return;
            defer sys.freeNames(gpa, names);
            for (names) |n| {
                var buf: sys.PathBuf = undefined;
                const child = sys.pathZ(&buf, "{s}/{s}", .{ p, n }) catch continue;
                removeTree(gpa, child);
            }
            _ = std.c.rmdir(p.ptr);
        },
        .file, .socket, .symlink, .other => sys.unlink(p) catch {},
    }
}

/// The first file under `dir` that holds `needle`, written into `found`, or null.
pub fn findInFiles(gpa: std.mem.Allocator, dir: [:0]const u8, needle: []const u8, found: *sys.PathBuf) !?[]const u8 {
    const names = try sys.listDir(gpa, dir);
    defer sys.freeNames(gpa, names);
    for (names) |n| {
        var buf: sys.PathBuf = undefined;
        const child = try sys.pathZ(&buf, "{s}/{s}", .{ dir, n });
        const info = try sys.stat(child);
        switch (info.kind) {
            .directory => if (try findInFiles(gpa, child, needle, found)) |f| return f,
            .file => {
                const bytes = try sys.readFileAlloc(gpa, child, 1 << 30);
                defer gpa.free(bytes);
                if (std.mem.indexOf(u8, bytes, needle) != null) {
                    @memcpy(found[0..child.len], child);
                    return found[0..child.len];
                }
            },
            .socket, .symlink, .other => {},
        }
    }
    return null;
}

/// An engine running its loop on a thread of the test.
pub const Running = struct {
    engine: *loop.Engine,
    thread: std.Thread,
    result: loop.RunError!void = {},
    /// Whether the loop has returned, by itself or asked to.
    returned: std.atomic.Value(bool) = .init(false),

    pub fn start(gpa: std.mem.Allocator, opts: loop.Options) !*Running {
        const self = try gpa.create(Running);
        errdefer gpa.destroy(self);
        self.* = .{ .engine = try loop.Engine.start(gpa, opts), .thread = undefined };
        errdefer self.engine.deinit(.crash);
        self.thread = try std.Thread.spawn(.{}, runLoop, .{self});
        return self;
    }

    fn runLoop(self: *Running) void {
        self.result = self.engine.run();
        self.returned.store(true, .release);
    }

    /// Whether the loop returned by itself within `ms`.
    pub fn returnedWithin(self: *Running, ms: u32) bool {
        const t0 = sys.tryAwakeNs() catch 0;
        const limit_ns = @as(u64, ms) * std.time.ns_per_ms;
        var backoff: Backoff = .{};
        while (!self.returned.load(.acquire)) {
            if ((sys.tryAwakeNs() catch 0) -| t0 >= limit_ns) return false;
            backoff.wait();
        }
        return true;
    }

    /// Stops the engine cleanly and frees it. The loop has returned, so its state is one
    /// between two inputs: it is held to its invariants. A broken invariant is reported before
    /// the loop's own failure, so a failure a test expects never hides one.
    pub fn stop(self: *Running, gpa: std.mem.Allocator) !void {
        self.engine.requestStop();
        self.thread.join();
        const result = self.result;
        const held = self.engine.state().check();
        self.engine.deinit(.clean);
        gpa.destroy(self);
        try held;
        try result;
    }

    /// Stops the engine as a crash would: no save, the log left to replay. As `stop`, a broken
    /// invariant is reported first, even when the loop stopped with a failure the test expects.
    pub fn kill(self: *Running, gpa: std.mem.Allocator) !void {
        self.engine.requestStop();
        self.thread.join();
        const result = self.result;
        const held = self.engine.state().check();
        self.engine.deinit(.crash);
        gpa.destroy(self);
        try held;
        try result;
    }

    /// Waits for the engine to stop by itself, as `crash_after_flushes` makes it, and frees it
    /// without saving, as a crash would leave it.
    pub fn waitCrash(self: *Running, gpa: std.mem.Allocator) !void {
        self.thread.join();
        const result = self.result;
        const held = self.engine.state().check();
        self.engine.deinit(.crash);
        gpa.destroy(self);
        try held;
        try std.testing.expectError(error.Crashed, result);
    }
};

/// Sleeps `us` microseconds.
pub fn sleepUs(us: u32) void {
    const ts: std.c.timespec = .{
        .sec = @intCast(us / 1_000_000),
        .nsec = @intCast(@as(u64, us % 1_000_000) * std.time.ns_per_us),
    };
    _ = std.c.nanosleep(&ts, null);
}

/// Adaptive polling backoff starting at 50 us and capping at 5 ms.
pub const Backoff = struct {
    step: u8 = 0,
    const delays_us = [_]u32{ 50, 100, 250, 500, 1_000, 2_000, 5_000 };

    pub fn wait(self: *Backoff) void {
        const delay = delays_us[@min(@as(usize, self.step), delays_us.len - 1)];
        if (self.step < delays_us.len - 1) self.step += 1;
        sleepUs(delay);
    }
};

/// Waits until `cond` holds, for at most `ms`.
pub fn waitFor(ms: u32, ctx: anytype, comptime cond: fn (@TypeOf(ctx)) bool) !void {
    const t0 = sys.tryAwakeNs() catch 0;
    const limit_ns = @as(u64, ms) * std.time.ns_per_ms;
    var backoff: Backoff = .{};
    while (!cond(ctx)) {
        if ((sys.tryAwakeNs() catch 0) -| t0 >= limit_ns) return error.Timeout;
        backoff.wait();
    }
}

/// Waits until the engine whose data is at `data` has no operation under way, as the engine
/// itself answers: a status is answered between two inputs, never in the middle of one. After
/// it, nothing changes the engine's state until the test calls it again. Uses a read-only
/// connection so waiting does not append a session to the log, emit events, or evict sessions.
pub fn waitIdle(data: []const u8) !void {
    const cl = try client_mod.ReadClient.open(std.testing.allocator, data, .{});
    defer cl.close();
    const t0 = sys.tryAwakeNs() catch 0;
    var backoff: Backoff = .{};
    while (true) {
        const p = switch (try cl.snapshot()) {
            .ok => |p| p,
            .refused => return error.TestUnexpectedResult,
        };
        const ops = p.operations.len;
        std.testing.allocator.destroy(p);
        if (ops == 0) return;
        if ((sys.tryAwakeNs() catch 0) -| t0 >= 30 * std.time.ns_per_s) return error.Timeout;
        backoff.wait();
    }
}

/// The lines the boundary writes of model calls, as `managed_record.zig` maps them: the line of
/// each request, which names the reading map that read it, then each fact the map read of it,
/// as `facts.asText` writes it. Two calls to Anthropic on one connection, the first turning on
/// web search and the second web fetch, and one call to OpenAI's Responses on another.
pub const model_calls = [_]struct { kind: []const u8, fields: []const u8 }{
    .{ .kind = "request", .fields = "method=\"POST\";path=\"/v1/messages\";format=\"anthropic-messages\";id=1;request=1;host=\"api.anthropic.com\"" },
    .{ .kind = "model_call", .fields = "id=1;request=1;side=\"request\";fact=\"model_asked=claude-fable-5-2\"" },
    .{ .kind = "model_call", .fields = "id=1;request=1;side=\"request\";fact=\"tool_declared index=0 runs=provider kind=web_search_20250305 name=web_search\"" },
    .{ .kind = "model_call", .fields = "id=1;request=1;side=\"reply\";fact=\"model_answered=claude-fable-5-2-20261101\"" },
    .{ .kind = "model_call", .fields = "id=1;request=1;side=\"reply\";fact=\"tokens.input=1200\"" },
    .{ .kind = "model_call", .fields = "id=1;request=1;side=\"reply\";fact=\"tokens.cache_read=800\"" },
    .{ .kind = "model_call", .fields = "id=1;request=1;side=\"reply\";fact=\"tokens.output=340\"" },
    .{ .kind = "tool_call", .fields = "id=1;request=1;side=\"reply\";fact=\"tool_call index=0 runs=provider kind=server_tool_use id=srvtoolu_01 name=web_search\"" },
    .{ .kind = "model_call", .fields = "id=1;request=1;side=\"reply\";fact=\"stop=end_turn\"" },
    .{ .kind = "request", .fields = "method=\"POST\";path=\"/v1/messages\";format=\"anthropic-messages\";id=1;request=2;host=\"api.anthropic.com\"" },
    .{ .kind = "model_call", .fields = "id=1;request=2;side=\"request\";fact=\"tool_declared index=0 runs=provider kind=web_fetch_20250910 name=web_fetch\"" },
    .{ .kind = "model_call", .fields = "id=1;request=2;side=\"reply\";fact=\"model_answered=claude-sonnet-5-5\"" },
    .{ .kind = "model_call", .fields = "id=1;request=2;side=\"reply\";fact=\"tokens.input=100\"" },
    .{ .kind = "model_call", .fields = "id=1;request=2;side=\"reply\";fact=\"tokens.output=20\"" },
    .{ .kind = "tool_call", .fields = "id=1;request=2;side=\"reply\";fact=\"tool_call index=0 runs=program kind=tool_use id=toolu_01 name=read_file\"" },
    .{ .kind = "model_call", .fields = "id=1;request=2;side=\"reply\";fact=\"stop=tool_use\"" },
    .{ .kind = "request", .fields = "method=\"POST\";path=\"/v1/responses\";format=\"openai-responses\";id=2;request=1;host=\"api.openai.com\"" },
    .{ .kind = "model_call", .fields = "id=2;request=1;side=\"reply\";fact=\"model_answered=gpt-6\"" },
    .{ .kind = "model_call", .fields = "id=2;request=1;side=\"reply\";fact=\"tokens.output=999\"" },
};

/// What the shipped Anthropic panel (`extensions/anthropic/traffic.json`) shows of
/// `model_calls`: its table of models, as the engine writes it.
pub const model_calls_models_rows = "\"rows\":[[\"claude-fable-5-2-20261101\",1,1200,800,340,1],[\"claude-sonnet-5-5\",1,100,0,20,0]]";

/// Fields of a line, `name=value;...`, each value written as it is: JSON.
const RawFields = struct {
    text: []const u8,

    pub fn writeFields(f: RawFields, jw: *io.json.Stringify) io.json.Error!void {
        var it = std.mem.splitScalar(u8, f.text, ';');
        while (it.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            try jw.objectField(pair[0..eq]);
            try jw.beginWriteRaw();
            try jw.writer.writeAll(pair[eq + 1 ..]);
            jw.endWriteRaw();
        }
    }
};

/// Appends `model_calls` to the record of `computer`, in the data at `data` of the engine of
/// `history`, which is stopped: the engine reads them when it starts again, as lines a helper
/// sent while it was away.
pub fn writeModelCalls(gpa: std.mem.Allocator, data: []const u8, history: u128, computer: u64) !void {
    var buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&buf, "{s}/record/h{x:0>32}/c{d}", .{ data, history, computer });
    var scope = try recorder.Scope.open(gpa, dir, computer);
    defer scope.close();
    const t: i64 = 1_800_000_000_000_000_000;
    for (model_calls) |l| try scope.append(t, l.kind, .{ .outside_fact = .boundary }, RawFields{ .text = l.fields });
    try scope.commit();
}

/// What a `FakeEngine` does with one request it gets.
pub const RequestAnswer = union(enum) {
    /// Closes the connection unanswered: as an engine that stopped once the call was carried out.
    close,
    /// Answers with this reply, under the request's number.
    reply: api.Reply,
    /// Answers with a reply whose body does not read.
    garbage,
};

/// An engine a test scripts: it speaks the engine's protocol on the socket of a data directory
/// and sends what the test tells it to, right or wrong. For clients that must cope with an engine
/// that misbehaves, which the real one never does.
pub const FakeEngine = struct {
    gpa: std.mem.Allocator,
    listen_fd: sys.Fd,
    thread: std.Thread,
    stop_requested: std.atomic.Value(bool) = .init(false),
    /// Set by `closeConnections`, and cleared once every connection is closed.
    close_requested: std.atomic.Value(bool) = .init(false),
    mutex: sys.Mutex = .{},
    /// The whole state it answers a snapshot with. Changed only with `mutex` held.
    projection: *core.projection.Projection,
    /// What it sends after each `follow` it gets: the n-th follow gets the n-th batch.
    follows: []const []const api.EventRecord,
    follows_seen: usize = 0,
    /// The role each `hello` gave, in order.
    roles: [16]api.ClientRole = undefined,
    roles_len: usize = 0,
    conns: [8]sys.Fd = @splat(-1),
    wake: sys.Wake,
    buf: *socket.FrameBuf,
    /// What it does with the n-th request it gets. Past the list, a request is refused with
    /// `not_supported_in_mvp`.
    requests: []const RequestAnswer = &.{},
    requests_seen: usize = 0,
    /// The session and the number of each of the first requests it got, in order.
    seen: [16][2]u64 = undefined,
    /// Sessions are numbered from 1, in the order of the registers.
    registers_seen: u64 = 0,
    /// Fills the answer to a read and says true, or false for a read answered with the whole
    /// state. Without it every read is. Set before any comes, and called on the engine's thread.
    answer_read: ?*const fn (call: *const api.ReadCall, out: *api.ReplyBody) bool = null,

    pub fn start(gpa: std.mem.Allocator, data: [:0]const u8, history: api.HistoryId, follows: []const []const api.EventRecord) !*FakeEngine {
        var run_buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&run_buf, "{s}/run", .{data}));
        var sock_buf: sys.PathBuf = undefined;
        const self = try gpa.create(FakeEngine);
        errdefer gpa.destroy(self);
        const projection = try gpa.create(core.projection.Projection);
        errdefer gpa.destroy(projection);
        const state = try gpa.create(core.State);
        defer gpa.destroy(state);
        state.init(history);
        projection.fill(state);
        const wake = try sys.Wake.init();
        errdefer {
            var w = wake;
            w.deinit();
        }
        self.* = .{
            .gpa = gpa,
            .listen_fd = try socket.listen(try loop.datadir.socketPathOf(&sock_buf, data)),
            .thread = undefined,
            .projection = projection,
            .follows = follows,
            .wake = wake,
            .buf = try gpa.create(socket.FrameBuf),
        };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    pub fn stop(self: *FakeEngine) void {
        self.stop_requested.store(true, .release);
        self.wake.signal();
        self.thread.join();
        self.wake.deinit();
        for (self.conns) |fd| if (fd >= 0) sys.close(fd);
        sys.close(self.listen_fd);
        self.gpa.destroy(self.buf);
        self.gpa.destroy(self.projection);
        self.gpa.destroy(self);
    }

    /// The roles the clients gave so far.
    pub fn rolesSeen(self: *FakeEngine, out: *[16]api.ClientRole) []const api.ClientRole {
        self.mutex.lock();
        defer self.mutex.unlock();
        out.* = self.roles;
        return out[0..self.roles_len];
    }

    /// Makes it answer the requests it gets as `answers` say, in order. Called before any comes.
    pub fn answerRequests(self: *FakeEngine, answers: []const RequestAnswer) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.requests = answers;
    }

    /// The session and number of every request it got so far, up to the first 16.
    pub fn requestsSeen(self: *FakeEngine, out: *[16][2]u64) []const [2]u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        out.* = self.seen;
        return out[0..@min(self.requests_seen, out.len)];
    }

    /// How many `follow` messages it got so far.
    pub fn followsSeen(self: *FakeEngine) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.follows_seen;
    }

    /// Whether it got two `follow` messages: a follower followed, then started again.
    pub fn followedTwice(self: *FakeEngine) bool {
        return self.followsSeen() >= 2;
    }

    /// Closes every connection it holds, as an engine closes the connections that sat idle too
    /// long, and returns once they are closed.
    pub fn closeConnections(self: *FakeEngine) void {
        self.close_requested.store(true, .release);
        self.wake.signal();
        var backoff: Backoff = .{};
        while (self.close_requested.load(.acquire)) backoff.wait();
    }

    fn serve(self: *FakeEngine) void {
        while (!self.stop_requested.load(.acquire)) {
            if (self.close_requested.load(.acquire)) {
                for (&self.conns) |*slot| {
                    if (slot.* >= 0) sys.close(slot.*);
                    slot.* = -1;
                }
                self.close_requested.store(false, .release);
            }
            var fds: [10]std.c.pollfd = undefined;
            fds[0] = .{ .fd = self.listen_fd, .events = std.c.POLL.IN, .revents = 0 };
            var n: usize = 1;
            for (self.conns) |fd| {
                if (fd < 0) continue;
                fds[n] = .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 };
                n += 1;
            }
            const conn_end = n;
            fds[n] = .{ .fd = self.wake.read_fd, .events = std.c.POLL.IN, .revents = 0 };
            n += 1;
            if (std.c.poll(&fds, @intCast(n), 20) <= 0) continue;
            if (fds[conn_end].revents != 0) self.wake.drain();
            if (fds[0].revents != 0) {
                if (socket.acceptNext(self.listen_fd) catch null) |fd| {
                    socket.setTimeouts(fd, 2000);
                    for (&self.conns) |*slot| {
                        if (slot.* < 0) {
                            slot.* = fd;
                            break;
                        }
                    } else sys.close(fd);
                }
            }
            for (fds[1..conn_end]) |pfd| {
                if (pfd.revents == 0) continue;
                self.onFrame(pfd.fd) catch self.drop(pfd.fd);
            }
        }
    }

    fn drop(self: *FakeEngine, fd: sys.Fd) void {
        for (&self.conns) |*slot| {
            if (slot.* == fd) {
                sys.close(fd);
                slot.* = -1;
            }
        }
    }

    fn onFrame(self: *FakeEngine, fd: sys.Fd) !void {
        var count: u64 = 0;
        const msg = switch (socket.readFrame(fd, self.buf, &count)) {
            .message => |m| m,
            .closed, .bad, .refuse => return error.Closed,
        };
        switch (msg.header.kind) {
            // Sent with `mutex` free: a client that stops reading holds the send, and a test asks
            // `followsSeen` meanwhile.
            .follow => return self.sendFollow(fd),
            .hello, .welcome, .register, .registered, .request, .reply, .read, .state, .events, .resync, .error_msg, .stop_engine => {},
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        switch (msg.header.kind) {
            .hello => {
                var hello: api.Hello = undefined;
                try socket.decodeBody(.hello, &msg, &hello);
                if (self.roles_len < self.roles.len) {
                    self.roles[self.roles_len] = hello.role;
                    self.roles_len += 1;
                }
                const welcome: api.Welcome = .{ .version = api.version, .history = self.projection.history, .last_event = self.projection.seq, .nonce = @splat(0) };
                try socket.sendMessage(fd, self.buf, .welcome, 0, 0, &socket.no_nonce, &welcome);
            },
            .register => {
                self.registers_seen += 1;
                const registered: api.Registered = .{ .session = @fromBackingInt(self.registers_seen) };
                try socket.sendMessage(fd, self.buf, .registered, self.registers_seen, 0, &socket.no_nonce, &registered);
            },
            .read => {
                const answer_read = self.answer_read orelse return self.sendState(fd);
                const read = try self.gpa.create(api.Read);
                defer self.gpa.destroy(read);
                try socket.decodeBody(.read, &msg, read);
                const reply = try self.gpa.create(api.ReplyBody);
                defer self.gpa.destroy(reply);
                if (!answer_read(&read.call, reply)) return self.sendState(fd);
                try socket.sendMessage(fd, self.buf, .reply, 0, msg.header.number, &socket.no_nonce, reply);
            },
            .request => {
                const nth = self.requests_seen;
                self.requests_seen += 1;
                if (nth < self.seen.len) self.seen[nth] = .{ msg.header.session, msg.header.number };
                const answer: RequestAnswer = if (nth < self.requests.len) self.requests[nth] else .{ .reply = .{ .refused = .not_supported_in_mvp } };
                switch (answer) {
                    .close => return error.Closed,
                    .garbage => {
                        // A reply of a case the protocol does not have.
                        self.buf[api.header_size] = 0xff;
                        try socket.sendRaw(fd, self.buf, .reply, msg.header.session, msg.header.number, &socket.no_nonce, 1);
                    },
                    .reply => |r| {
                        const reply = try self.gpa.create(api.ReplyBody);
                        defer self.gpa.destroy(reply);
                        reply.* = .{ .call = r };
                        try socket.sendMessage(fd, self.buf, .reply, msg.header.session, msg.header.number, &socket.no_nonce, reply);
                    },
                }
            },
            .follow, .welcome, .registered, .reply, .state, .events, .resync, .error_msg, .stop_engine => return error.Closed,
        }
    }

    /// The batch of events this `follow` gets, if there is one.
    fn sendFollow(self: *FakeEngine, fd: sys.Fd) !void {
        const nth = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            defer self.follows_seen += 1;
            break :blk self.follows_seen;
        };
        if (nth >= self.follows.len) return;
        const events = try self.gpa.create(api.Events);
        defer self.gpa.destroy(events);
        var left = self.follows[nth];
        while (left.len > 0) {
            const take = @min(left.len, api.events_per_message_max);
            events.* = .{ .history = self.projection.history, .records = .{} };
            for (left[0..take]) |r| try events.records.append(r);
            try socket.sendMessage(fd, self.buf, .events, 0, 0, &socket.no_nonce, events);
            left = left[take..];
        }
    }

    /// The whole state, as the engine sends it: in `state` messages.
    fn sendState(self: *FakeEngine, fd: sys.Fd) !void {
        const Projection = core.projection.Projection;
        const bytes_buf = try self.gpa.alloc(u8, comptime api.maxEncodedSize(Projection));
        defer self.gpa.free(bytes_buf);
        const bytes = try api.encodeToBuffer(Projection, self.projection, bytes_buf);
        const size = @FieldType(api.StateChunk, "bytes").capacity;
        const count = @max(1, (bytes.len + size - 1) / size);
        const chunk = try self.gpa.create(api.StateChunk);
        defer self.gpa.destroy(chunk);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            chunk.* = .{
                .history = self.projection.history,
                .event_seq = self.projection.seq,
                .index = @intCast(i),
                .count = @intCast(count),
                .bytes = try @FieldType(api.StateChunk, "bytes").init(bytes[i * size .. @min(bytes.len, (i + 1) * size)]),
            };
            try socket.sendMessage(fd, self.buf, .state, 0, 0, &socket.no_nonce, chunk);
        }
    }
};

/// What the engine accepted; fails, naming the refusal, when it refused.
pub fn accepted(reply: api.Reply) !api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => |code| {
            std.debug.print("refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    };
}

/// Fails, printing both, unless `text` holds `needle`.
pub fn expectHolds(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) return;
    std.debug.print("expected to find\n{s}\nin\n{s}\n", .{ needle, text });
    return error.TestUnexpectedResult;
}

/// Fails, printing both, when `text` holds `needle`.
pub fn expectLacks(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) == null) return;
    std.debug.print("expected not to find\n{s}\nin\n{s}\n", .{ needle, text });
    return error.TestUnexpectedResult;
}

/// The characters that change how a terminal shows text without being seen: bidi controls,
/// zero-width and other format characters, line and paragraph separators, fillers that show as a
/// blank, variation selectors, and tags with the planes kept for more of them. Kept here,
/// apart from the code that escapes them, so a test holds that code to a list of its own.
fn invisible(cp: u21) bool {
    return cp == 0xad or cp == 0x34f or cp == 0x61c or cp == 0x115f or cp == 0x1160 or cp == 0x17b4 or cp == 0x17b5 or
        (cp >= 0x180b and cp <= 0x180f) or cp == 0x3164 or (cp >= 0xfe00 and cp <= 0xfe0f) or cp == 0xffa0 or
        (cp >= 0x1bca0 and cp <= 0x1bca3) or (cp >= 0x1d173 and cp <= 0x1d17a) or (cp >= 0x200b and cp <= 0x200f) or
        (cp >= 0x2028 and cp <= 0x202e) or (cp >= 0x2060 and cp <= 0x206f) or cp == 0xfeff or
        (cp >= 0xfff0 and cp <= 0xfffb) or (cp >= 0xe0000 and cp <= 0xe0fff);
}

/// Where `out` holds what must not reach a terminal as it is: a control character but the
/// newline, DEL, a C1 control, a byte that is not UTF-8, or an invisible character; null when
/// it holds none.
pub fn unsafeForTerminal(out: []const u8) ?usize {
    var i: usize = 0;
    while (i < out.len) {
        const b = out[i];
        if (b == '\n' or (b >= 0x20 and b < 0x7f)) {
            i += 1;
            continue;
        }
        if (b < 0x80) return i;
        const len = std.unicode.utf8ByteSequenceLength(b) catch return i;
        if (i + len > out.len) return i;
        const cp = std.unicode.utf8Decode(out[i..][0..len]) catch return i;
        if (cp < 0xa0 or invisible(cp)) return i;
        i += len;
    }
    return null;
}

fn noopFlush(_: *anyopaque, _: sys.Fd) sys.WriteError!void {}
fn noopFlushDir(_: *anyopaque, _: [:0]const u8) sys.WriteError!void {}

const no_flush_vtable: sys.Sys.VTable = blk: {
    var vt = sys.real.vtable.*;
    vt.flush = noopFlush;
    vt.flushDir = noopFlushDir;
    vt.flushDirFd = noopFlush;
    vt.handOver = null;
    break :blk vt;
};

/// Same syscalls as `sys.real`, without `F_FULLFSYNC`/directory flushes, for tests that check
/// API or read behavior rather than power-loss durability.
pub const no_flush_sys: sys.Sys = .{ .ctx = sys.real.ctx, .vtable = &no_flush_vtable };

/// An allocator whose request `fail_at` for a new block fails: that one alone, or with `on` it and
/// every one after it. Alone, code that takes a failed allocation for "nothing there" succeeds,
/// and shows; with the rest failing too, the next allocation hides it. A block that cannot grow in
/// place is moved to a new one, so what grows is never made to fail.
pub const Failing = struct {
    child: std.mem.Allocator,
    on: bool,
    count: usize = 0,
    fail_at: usize = never,
    failed: bool = false,
    live: usize = 0,

    pub const never = std.math.maxInt(usize);

    pub fn allocator(f: *Failing) std.mem.Allocator {
        return .{ .ptr = f, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn of(ctx: *anyopaque) *Failing {
        return @ptrCast(@alignCast(ctx));
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const f = of(ctx);
        const i = f.count;
        f.count += 1;
        if (i == f.fail_at or (f.on and f.fail_at != never and i > f.fail_at)) {
            f.failed = true;
            return null;
        }
        const r = f.child.rawAlloc(len, alignment, ra) orelse return null;
        f.live += 1;
        return r;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        return of(ctx).child.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return of(ctx).child.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const f = of(ctx);
        f.child.rawFree(memory, alignment, ra);
        f.live -= 1;
    }
};
