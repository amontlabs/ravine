//! The connection a presenter follows an engine by (`presenter_engine.Engine`): a client for its calls and
//! reads, and a follower of its state. A cancel of another thread reaches both from before they connect.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const appcore = @import("appcore");
const client = @import("client");

const api = engine.api;
const sys = io.sys;
const presenter_engine = appcore.presenter_engine;
const Error = presenter_engine.Error;

pub const Live = struct {
    gpa: std.mem.Allocator,
    /// Texts of the host's, which outlives it.
    target: client.Target,
    opts: client.Options,
    /// Guards the two below against a cancel, and is held while nothing is waited on. The worker alone
    /// changes them.
    cancel_mu: sys.Mutex = .{},
    is_cancelled: bool = false,
    calls: ?*client.Client = null,
    follower: ?*client.Follower = null,

    pub fn create(gpa: std.mem.Allocator, target: client.Target, opts: client.Options) error{OutOfMemory}!presenter_engine.Engine {
        const live = try gpa.create(Live);
        live.* = .{ .gpa = gpa, .target = target, .opts = opts };
        return .{ .ctx = live, .vtable = &vtable };
    }

    const vtable: presenter_engine.Engine.VTable = .{
        .connect = connect,
        .disconnect = disconnect,
        .cancel = cancel,
        .destroy = destroy,
        .history = history,
        .version = version,
        .view = view,
        .poll = poll,
        .applied = applied,
        .waitFd = waitFd,
        .call = call,
        .read = read,
        .stop = stop,
    };

    fn of(ctx: *anyopaque) *Live {
        return @ptrCast(@alignCast(ctx));
    }

    fn connect(ctx: *anyopaque) Error!void {
        const live = of(ctx);
        disconnect(ctx);
        errdefer disconnect(ctx);
        const calls = try client.Client.createAt(live.gpa, live.target, live.opts);
        live.publish("calls", calls);
        try calls.connect();
        const follower = try client.Follower.createAt(live.gpa, live.target, live.opts);
        live.publish("follower", follower);
        try follower.connect();
    }

    /// Lets a cancel reach `made`, the one that came before too.
    fn publish(live: *Live, comptime name: []const u8, made: anytype) void {
        live.cancel_mu.lock();
        defer live.cancel_mu.unlock();
        @field(live, name) = made;
        if (live.is_cancelled) made.cancel();
    }

    fn disconnect(ctx: *anyopaque) void {
        const live = of(ctx);
        live.cancel_mu.lock();
        const calls = live.calls;
        const follower = live.follower;
        live.calls = null;
        live.follower = null;
        live.cancel_mu.unlock();
        if (calls) |c| c.close();
        if (follower) |f| f.close();
    }

    fn cancel(ctx: *anyopaque) void {
        const live = of(ctx);
        live.cancel_mu.lock();
        defer live.cancel_mu.unlock();
        live.is_cancelled = true;
        if (live.calls) |c| c.cancel();
        if (live.follower) |f| f.cancel();
    }

    fn destroy(ctx: *anyopaque) void {
        const live = of(ctx);
        disconnect(ctx);
        live.gpa.destroy(live);
    }

    fn history(ctx: *anyopaque) api.HistoryId {
        return of(ctx).calls.?.history();
    }

    fn version(ctx: *anyopaque) u16 {
        return of(ctx).calls.?.negotiatedVersion();
    }

    fn view(ctx: *anyopaque) *const client.Projection {
        return of(ctx).follower.?.view();
    }

    fn poll(ctx: *anyopaque) Error!presenter_engine.Update {
        return switch (try of(ctx).follower.?.poll(0)) {
            .none => .none,
            .events => .events,
            .resynced => .resynced,
        };
    }

    fn applied(ctx: *anyopaque) []const api.EventRecord {
        return of(ctx).follower.?.applied.items;
    }

    fn waitFd(ctx: *anyopaque) ?sys.Fd {
        return (of(ctx).follower orelse return null).waitFd();
    }

    fn call(ctx: *anyopaque, c: *const api.MutationCall) Error!presenter_engine.Called {
        return switch (try of(ctx).calls.?.callReply(c)) {
            .accepted => |accepted| .{ .accepted = accepted },
            .refused => |code| .{ .refused = code },
        };
    }

    fn read(ctx: *anyopaque, c: *const api.ReadCall) Error!presenter_engine.Answer {
        return switch (try of(ctx).calls.?.reads.readBorrowed(c)) {
            .reply => |reply| .{ .reply = reply },
            .bytes => |text| .{ .text = text },
        };
    }

    fn stop(ctx: *anyopaque, force: bool, app_managed_only: bool) Error!?api.ErrorCode {
        return switch (try of(ctx).calls.?.stopEngine(force, app_managed_only)) {
            .stopping => null,
            .refused => |code| code,
        };
    }
};
