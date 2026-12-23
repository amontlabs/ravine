//! Pure-Zig resumable HTTPS downloader with pinned SHA-256 verification and mirror fallback
//! (`computer-image`). Uses Zig's `std.http.Client` (TLS 1.3 + system root CA bundle, zero
//! external `curl`/`python3` tools).
//!
//! Safety rules (from `BaseImagePrep.tla`):
//! - HTTPS is required everywhere except loopback `127.0.0.1` / `[::1]` when `allow_http_loopback`
//!   is explicitly set by tests; redirects never downgrade HTTPS to HTTP.
//! - Interrupted downloads preserve `{dest}.part` so the next call sends `Range: bytes=<offset>-`
//!   and resumes from where it stopped (`206 Partial Content`, verified `Content-Range`).
//! - On SHA-256 mismatch (`VerifyMismatch`), `{dest}.part` is deleted immediately and never
//!   promoted to `{dest}`.
//! - No more is written than the file's known size, or than `Options.size_max` when it is not
//!   known, whatever the server sends.
//! - Only a complete, flushed (`F_FULLFSYNC`), SHA-256-verified file is atomically renamed to
//!   `{dest}`.
//! - A server that goes silent never holds the call: its connection is shut once the call is
//!   cancelled, or once nothing came for `Options.stall_ms` (`Line`), wherever the call waits on it.

const std = @import("std");
const io = @import("io");

const c = std.c;
const sys = io.sys;
const io_net = io;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_redirects: u8 = 8;
pub const chunk_size: usize = 64 * 1024;
pub const sha256_hex_len: usize = 64;

pub const Error = error{
    /// No mirror was reachable (offline, DNS failure, connection refused, TLS/timeout).
    Offline,
    /// Download finished but SHA-256 did not match the pinned digest (partial file deleted).
    ChecksumMismatch,
    /// An HTTP response was malformed, had an unexpected status or attempted HTTPS->HTTP downgrade.
    HttpError,
    /// Local filesystem write, rename or flush failed.
    IoFailed,
    /// Local disk ran out of space (`ENOSPC`).
    NoSpace,
    /// Cancellation requested while download was in flight (partial file preserved for resume).
    Cancelled,
    /// Bad URL or invalid expected SHA-256 hex string.
    InvalidConfig,
    OutOfMemory,
};

pub const ProgressFn = *const fn (ctx: ?*anyopaque, downloaded: u64, total: ?u64) void;

pub const Options = struct {
    /// Ordered URLs to try (primary first, fallback mirror second).
    urls: []const []const u8,
    /// Expected lowercase 64-hex SHA-256 digest of the complete file.
    expected_sha256_hex: []const u8,
    /// Optional known size in bytes (used for progress and 416 checks).
    expected_size: ?u64 = null,
    /// The most bytes taken of a file whose size is not known: those of the disk a base image is
    /// made into (`base_image.ImageSpec.prepared_disk_bytes`), which none of them is larger than.
    size_max: u64 = 8 << 30,
    /// Parent directory of `dest_name` (must exist; flushed after atomic rename).
    dir_path: [:0]const u8,
    /// Final file name inside `dir_path` (e.g. `"ubuntu.img"`).
    dest_name: []const u8,
    /// Resumable partial file name inside `dir_path` (e.g. `"ubuntu.img.part"`).
    part_name: []const u8,
    /// Optional cancellation flag polled on every chunk.
    stopping: ?*const std.atomic.Value(bool) = null,
    /// How long the server may send nothing before it counts as gone.
    stall_ms: u32 = 60_000,
    /// Optional progress callback.
    progress_ctx: ?*anyopaque = null,
    on_progress: ?ProgressFn = null,
    /// Only for unit tests against a local loopback server (`http://127.0.0.1:...`).
    allow_http_loopback: bool = false,
};

/// Downloads and verifies the pinned file into `{dir_path}/{dest_name}`, resuming from
/// `{dir_path}/{part_name}` if present and falling back across `opts.urls`.
pub fn fetchVerified(gpa: std.mem.Allocator, opts: Options) Error!void {
    if (opts.urls.len == 0) return error.InvalidConfig;
    const expected = parseHexSha256(opts.expected_sha256_hex) orelse return error.InvalidConfig;

    var dest_buf: sys.PathBuf = undefined;
    const dest_path = sys.pathZ(&dest_buf, "{s}/{s}", .{ opts.dir_path, opts.dest_name }) catch return error.InvalidConfig;
    var part_buf: sys.PathBuf = undefined;
    const part_path = sys.pathZ(&part_buf, "{s}/{s}", .{ opts.dir_path, opts.part_name }) catch return error.InvalidConfig;

    // If `dest_path` already exists and matches the pinned SHA-256, nothing to download.
    if (fileMatchesSha256(dest_path, expected)) return;

    var fetch: Fetch = .{
        .gpa = gpa,
        .opts = &opts,
        .dest_path = dest_path,
        .part_path = part_path,
        .expected = expected,
        // One that cannot be read ends nothing yet: only a server that sends the rest needs its
        // bytes.
        .part = Part.read(part_path) catch |err| switch (err) {
            error.IoFailed => .{ .hasher = null, .len = fileLenIfExists(part_path) },
        },
    };
    // If `part_path` already holds the complete verified file (crash right before rename),
    // promote it without hitting the network.
    if (fetch.part.matches(expected)) {
        try flushPath(part_path);
        return fetch.promote();
    }

    var last_err: Error = error.Offline;
    for (opts.urls) |url| {
        if (isStopped(opts.stopping)) return error.Cancelled;
        if (fetch.from(url)) |_| return else |err| switch (err) {
            error.Cancelled, error.NoSpace, error.OutOfMemory, error.InvalidConfig => return err,
            error.ChecksumMismatch, error.Offline, error.HttpError, error.IoFailed => last_err = err,
        }
    }
    return last_err;
}

/// What a file holds so far, the partial one while it grows: its length and its SHA-256.
const Part = struct {
    /// Null when the file's bytes could not be read: only its length is known.
    hasher: ?Sha256 = .init(.{}),
    len: u64 = 0,

    /// Reads the file at `path`; empty when there is none.
    fn read(path: [:0]const u8) error{IoFailed}!Part {
        const fd = sys.open(path, .read) catch |err| switch (err) {
            error.NotFound => return .{},
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.IoFailed,
        };
        defer sys.close(fd);
        return readOpen(fd);
    }

    /// Reads the whole file open on `fd`.
    fn readOpen(fd: sys.Fd) error{IoFailed}!Part {
        var hasher: Sha256 = .init(.{});
        var len: u64 = 0;
        var buf: [chunk_size]u8 = undefined;
        while (true) {
            const n = sys.preadFull(fd, &buf, len) catch return error.IoFailed;
            if (n == 0) return .{ .hasher = hasher, .len = len };
            hasher.update(buf[0..n]);
            len += n;
        }
    }

    /// Writes `bytes` at the end of the file open on `fd`, whose bytes so far were read.
    fn append(part: *Part, fd: sys.Fd, bytes: []const u8) Error!void {
        try pwriteAll(fd, bytes, part.len);
        part.hasher.?.update(bytes);
        part.len += bytes.len;
    }

    /// False when the file's bytes could not be read.
    fn matches(part: *const Part, expected: [32]u8) bool {
        var hasher = part.hasher orelse return false;
        return std.crypto.timing_safe.eql([32]u8, hasher.finalResult(), expected);
    }
};

/// One download under way, from one address after another.
const Fetch = struct {
    gpa: std.mem.Allocator,
    opts: *const Options,
    dest_path: [:0]const u8,
    part_path: [:0]const u8,
    expected: [32]u8,
    part: Part,
    /// The connection under way.
    line: *Line = undefined,

    /// Downloads from `url`, starting over once when what was there from before is not the beginning
    /// of what the server has.
    fn from(f: *Fetch, url: []const u8) Error!void {
        return f.fromEither(url) catch |err| switch (err) {
            // A connection shut because the call was cancelled fails wherever it was.
            error.Offline, error.HttpError => if (isStopped(f.opts.stopping)) error.Cancelled else err,
            else => err,
        };
    }

    fn fromEither(f: *Fetch, url: []const u8) Error!void {
        return f.attempt(url) catch |first| switch (first) {
            error.StartOver => f.attempt(url) catch |second| switch (second) {
                error.StartOver => error.HttpError,
                else => |err| err,
            },
            else => |err| err,
        };
    }

    fn attempt(f: *Fetch, url: []const u8) (Error || error{StartOver})!void {
        const gpa = f.gpa;
        const opts = f.opts;
        if (opts.expected_size) |exp| {
            if (f.part.len > exp) f.dropPart();
        }
        var line: Line = .{ .stopping = opts.stopping, .stall_ms = opts.stall_ms };
        line.threaded.allocator = gpa;
        line.start() catch return error.OutOfMemory;
        defer line.end();
        f.line = &line;
        var client: std.http.Client = .{ .allocator = gpa, .io = line.io() };
        defer client.deinit();

        // Resolve redirects manually so we enforce HTTPS-only and forbid HTTPS -> HTTP downgrade.
        var current_url = try gpa.dupe(u8, url);
        defer gpa.free(current_url);
        var was_https = false;
        var hop: u8 = 0;
        while (true) : (hop += 1) {
            if (hop > max_redirects) return error.HttpError;
            if (isStopped(opts.stopping)) return error.Cancelled;

            const uri = std.Uri.parse(current_url) catch return error.InvalidConfig;
            if (try checkUrlPolicy(uri, was_https, opts.allow_http_loopback)) was_https = true;

            var range_buf: [64]u8 = undefined;
            const headers = [_]std.http.Header{
                .{ .name = "User-Agent", .value = "Ravine/1.0" },
                .{ .name = "Range", .value = std.fmt.bufPrint(&range_buf, "bytes={d}-", .{f.part.len}) catch return error.InvalidConfig },
            };
            var req = client.request(.GET, uri, .{
                .redirect_behavior = .unhandled,
                .keep_alive = false,
                .headers = .{
                    // Request uncompressed bytes so Range offsets match the raw file bytes.
                    .accept_encoding = .{ .override = "identity" },
                },
                .extra_headers = headers[0..if (f.part.len > 0) 2 else 1],
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Cancelled,
                error.UnsupportedUriScheme, error.UriMissingHost, error.InvalidHostName => return error.InvalidConfig,
                else => return error.Offline,
            };
            defer req.deinit();

            req.sendBodiless() catch |err| switch (err) {
                error.WriteFailed => return error.Offline,
            };

            var response = req.receiveHead(&.{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ReadFailed, error.WriteFailed, error.HttpConnectionClosing => return error.Offline,
                else => return error.HttpError,
            };

            const status_code: u16 = @backingInt(response.head.status);
            if (isRedirectStatus(status_code)) {
                const loc = response.head.location orelse return error.HttpError;
                const next_url = try resolveRedirect(gpa, uri, loc);
                gpa.free(current_url);
                current_url = next_url;
                continue;
            }
            return f.receive(&response, status_code);
        }
    }

    /// Takes the answer of the server that has the file: the rest of the partial file, or the
    /// whole one again.
    fn receive(f: *Fetch, response: *std.http.Client.Response, status_code: u16) (Error || error{StartOver})!void {
        const opts = f.opts;
        const content_length = response.head.content_length;
        var total_size: ?u64 = opts.expected_size;
        // How much of the partial file the answer goes on from.
        var kept = f.part.len;
        switch (status_code) {
            206 => {
                if (f.part.len == 0) return error.HttpError;
                const range = parseContentRangeHeader(response.head.bytes) orelse return error.HttpError;
                if (range.start != f.part.len) return error.HttpError;
                if (range.total) |t| {
                    total_size = t;
                } else if (content_length) |cl| {
                    total_size = f.part.len + cl;
                }
                if (opts.expected_size) |exp| if (range.total) |t| if (t != exp) return error.HttpError;
            },
            200 => {
                kept = 0;
                if (content_length) |cl| {
                    total_size = cl;
                    // Another file, as a page that says this one moved: what is there stays.
                    if (opts.expected_size) |exp| if (cl != exp) return error.HttpError;
                }
            },
            416 => {
                // The partial file is at or past the end: whole already, or not this file's.
                if (f.part.matches(f.expected)) {
                    try flushPath(f.part_path);
                    return f.promote();
                }
                f.dropPart();
                return error.StartOver;
            },
            else => return error.HttpError,
        }

        const fd = try openPartForWrite(f.part_path, kept);
        defer sys.close(fd);
        // Forgotten only now: a file that cannot be opened keeps its length for the next address.
        if (kept == 0) f.part = .{};
        const begun_at = f.part.len;
        if (opts.on_progress) |cb| cb(opts.progress_ctx, f.part.len, total_size);
        // The rest is on its way: the bytes before it are needed now, for the hash of the whole.
        if (f.part.hasher == null) f.part = try Part.readOpen(fd);

        var transfer_buf: [chunk_size]u8 = undefined;
        const body_reader = response.reader(&transfer_buf);
        var read_buf: [chunk_size]u8 = undefined;
        while (true) {
            // What is there is kept, durable, for the next call to resume from.
            if (isStopped(opts.stopping)) {
                flushQuiet(fd);
                return error.Cancelled;
            }
            const n = body_reader.readSliceShort(&read_buf) catch {
                flushQuiet(fd);
                return error.Offline;
            };
            if (n == 0) break;
            // A server that sends on past the file would fill the disk before its checksum is read.
            if (n > (opts.expected_size orelse opts.size_max) -| f.part.len) {
                f.dropPart();
                return error.HttpError;
            }
            try f.part.append(fd, read_buf[0..n]);
            if (opts.on_progress) |cb| cb(opts.progress_ctx, f.part.len, total_size);
        }

        // An answer that ended before what the server promised, or before the file's known size
        // when the server promised nothing, is a connection cut.
        const cut = (if (content_length) |cl| f.part.len - begun_at != cl else false) or
            (if (opts.expected_size) |exp| f.part.len < exp else false);
        if (cut or f.line.shut.load(.acquire)) {
            flushQuiet(fd);
            return error.Offline;
        }
        sys.flush(fd) catch return error.IoFailed;
        if (!f.part.matches(f.expected)) {
            f.dropPart();
            // What was there from before may be the wrong part: of another image, or with an end
            // that never reached the disk. The server's own bytes are judged by themselves.
            return if (begun_at > 0) error.StartOver else error.ChecksumMismatch;
        }
        return f.promote();
    }

    /// Gives the partial file, verified and flushed, its final name.
    fn promote(f: *const Fetch) Error!void {
        sys.rename(f.part_path, f.dest_path) catch return error.IoFailed;
        sys.flushDir(f.opts.dir_path) catch return error.IoFailed;
    }

    fn dropPart(f: *Fetch) void {
        unlinkQuiet(f.part_path);
        f.part = .{};
    }
};

/// The network of one attempt: Zig's own, but that the connection it made is known here, so that it
/// can be shut from another thread: Zig's client waits for a server without end, in the TLS
/// handshake and in every read. There is one connection at a time: that client asks for one to each
/// address of a name before it uses any, and once one is made the others are refused here. Each that
/// drops what it is sent would be waited for, while the server gives up the one that stands idle.
const Line = struct {
    threaded: std.Io.Threaded = .init_single_threaded,
    vtable: std.Io.VTable = undefined,
    inner: *const std.Io.VTable = undefined,
    stopping: ?*const std.atomic.Value(bool),
    stall_ms: u32,
    mutex: sys.Mutex = .{},
    /// The connection open now, from when it is made until it is being closed. Under the mutex.
    fd: ?sys.Fd = null,
    /// When the server was last heard, or its connection made.
    heard_ns: std.atomic.Value(u64) = .init(0),
    /// The connection was shut here, not by the server.
    shut: std.atomic.Value(bool) = .init(false),
    ended: std.atomic.Value(bool) = .init(false),
    wake: sys.Wake = undefined,
    watcher: std.Thread = undefined,

    /// How often the watcher looks.
    const look_ms = 100;
    /// The longest a connection takes to be made.
    const connect_ms = 30_000;

    fn start(l: *Line) error{SystemResources}!void {
        l.inner = l.threaded.io().vtable;
        l.vtable = l.inner.*;
        l.vtable.netConnectIp = connect;
        l.vtable.netClose = close;
        l.vtable.operate = operate;
        l.wake = sys.Wake.init() catch return error.SystemResources;
        errdefer l.wake.deinit();
        l.watcher = std.Thread.spawn(.{}, watch, .{l}) catch return error.SystemResources;
    }

    fn end(l: *Line) void {
        l.ended.store(true, .release);
        l.wake.signal();
        l.watcher.join();
        l.wake.deinit();
    }

    fn io(l: *Line) std.Io {
        return .{ .userdata = &l.threaded, .vtable = &l.vtable };
    }

    fn of(userdata: ?*anyopaque) *Line {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        return @alignCast(@fieldParentPtr("threaded", threaded));
    }

    fn heard(l: *Line) void {
        l.heard_ns.store(sys.tryAwakeNs() catch return, .release);
    }

    /// Connects without waiting in the system's own `connect`, which gives an address that drops
    /// what it is sent more than a minute: it is given up after `stall_ms`, or once the call is
    /// cancelled.
    fn connect(userdata: ?*anyopaque, address: *const std.Io.net.IpAddress, options: std.Io.net.IpAddress.ConnectOptions) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        const l = of(userdata);
        if (l.isOpen()) return error.NetworkUnreachable;
        // A TCP connection is all this client makes.
        switch (options.mode) {
            .stream => {},
            else => return error.SocketModeUnsupported,
        }
        var v4: c.sockaddr.in = undefined;
        var v6: c.sockaddr.in6 = undefined;
        const family: c_uint, const to: *const c.sockaddr, const to_len: c.socklen_t = switch (address.*) {
            .ip4 => |a| four: {
                v4 = .{ .port = std.mem.nativeToBig(u16, a.port), .addr = @bitCast(a.bytes) };
                break :four .{ c.AF.INET, @ptrCast(&v4), @sizeOf(c.sockaddr.in) };
            },
            .ip6 => |a| six: {
                v6 = .{ .port = std.mem.nativeToBig(u16, a.port), .flowinfo = a.flow, .addr = a.bytes, .scope_id = a.interface.index };
                break :six .{ c.AF.INET6, @ptrCast(&v6), @sizeOf(c.sockaddr.in6) };
            },
        };
        const fd = c.socket(family, c.SOCK.STREAM, 0);
        if (fd < 0) return error.SystemResources;
        errdefer sys.close(fd);
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        io_net.socket.noSigpipe(fd);
        sys.setNonBlocking(fd) catch return error.Unexpected;
        l.heard();
        if (c.connect(fd, to, to_len) != 0) switch (c.errno(@as(c_int, -1))) {
            .INPROGRESS, .INTR => {
                const began = sys.tryAwakeNs() catch return error.Unexpected;
                while (true) {
                    if (isStopped(l.stopping)) return error.Canceled;
                    var pfd = [_]io_net.socket.PollFd{.{ .fd = fd, .events = io_net.socket.poll_out, .revents = 0 }};
                    if ((io_net.socket.pollMany(&pfd, look_ms) catch return error.Unexpected) > 0) break;
                    const now = sys.tryAwakeNs() catch return error.Unexpected;
                    if (now -| began >= @as(u64, @min(l.stall_ms, connect_ms)) * std.time.ns_per_ms) return error.Timeout;
                }
                var failed: c_int = 0;
                var len: c.socklen_t = @sizeOf(c_int);
                if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &failed, &len) != 0) return error.Unexpected;
                if (failed != 0) return error.ConnectionRefused;
            },
            else => return error.NetworkUnreachable,
        };
        // Zig's client reads and writes it as one that waits.
        const flags = c.fcntl(fd, c.F.GETFL);
        const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
        if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags & ~nonblock) < 0) return error.Unexpected;
        l.heard();
        l.mutex.lock();
        defer l.mutex.unlock();
        l.fd = fd;
        return .{ .handle = fd, .address = address.* };
    }

    fn isOpen(l: *Line) bool {
        l.mutex.lock();
        defer l.mutex.unlock();
        return l.fd != null;
    }

    /// Does what Zig's client asks, and notes each read that brought bytes: a server is heard
    /// however few it sends at a time.
    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const l = of(userdata);
        const result = try l.inner.operate(userdata, operation);
        switch (result) {
            .net_read => |read| {
                const got = read catch return result;
                if (got.data_len > 0) l.heard();
            },
            else => {},
        }
        return result;
    }

    fn close(userdata: ?*anyopaque, sockets: []const std.Io.net.Socket) void {
        const l = of(userdata);
        {
            // Its number may be another file's once it is closed: the watcher lets go of it first.
            l.mutex.lock();
            defer l.mutex.unlock();
            for (sockets) |s| if (l.fd) |fd| if (s.handle == fd) {
                l.fd = null;
            };
        }
        l.inner.netClose(userdata, sockets);
    }

    fn watch(l: *Line) void {
        while (!l.ended.load(.acquire)) {
            const now: ?u64 = sys.tryAwakeNs() catch null;
            const silent = if (now) |t| t -| l.heard_ns.load(.acquire) >= @as(u64, l.stall_ms) * std.time.ns_per_ms else false;
            if (silent or isStopped(l.stopping)) {
                l.mutex.lock();
                defer l.mutex.unlock();
                if (l.fd) |fd| {
                    l.shut.store(true, .release);
                    _ = c.shutdown(fd, c.SHUT.RDWR);
                }
            }
            var pfd = [_]io_net.socket.PollFd{.{ .fd = l.wake.read_fd, .events = io_net.socket.poll_in, .revents = 0 }};
            _ = io_net.socket.pollMany(&pfd, look_ms) catch sys.sleepMs(look_ms);
        }
    }
};

fn checkUrlPolicy(uri: std.Uri, was_https: bool, allow_http_loopback: bool) Error!bool {
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        if (was_https or !allow_http_loopback) return error.HttpError;
        const host_comp = uri.host orelse return error.InvalidConfig;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = host_comp.toRaw(&host_buf) catch return error.InvalidConfig;
        if (std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "[::1]")) {
            return false;
        }
        return error.HttpError;
    }
    return error.InvalidConfig;
}

fn isRedirectStatus(code: u16) bool {
    return code == 301 or code == 302 or code == 303 or code == 307 or code == 308;
}

fn resolveRedirect(gpa: std.mem.Allocator, base: std.Uri, location: []const u8) Error![]u8 {
    if (std.mem.startsWith(u8, location, "https://") or std.mem.startsWith(u8, location, "http://")) {
        return gpa.dupe(u8, location);
    }
    if (std.mem.startsWith(u8, location, "//")) return std.fmt.allocPrint(gpa, "{s}:{s}", .{ base.scheme, location });
    if (std.mem.startsWith(u8, location, "/")) {
        const host_comp = base.host orelse return error.HttpError;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = host_comp.toRaw(&host_buf) catch return error.HttpError;
        if (host.len == 0) return error.HttpError;
        const bracket = std.mem.indexOfScalar(u8, host, ':') != null and host[0] != '[';
        const lb: []const u8 = if (bracket) "[" else "";
        const rb: []const u8 = if (bracket) "]" else "";
        if (base.port) |port| {
            return std.fmt.allocPrint(gpa, "{s}://{s}{s}{s}:{d}{s}", .{ base.scheme, lb, host, rb, port, location });
        }
        return std.fmt.allocPrint(gpa, "{s}://{s}{s}{s}{s}", .{ base.scheme, lb, host, rb, location });
    }
    return error.HttpError;
}

const ContentRange = struct {
    start: u64,
    total: ?u64,
};

fn parseContentRangeHeader(head_bytes: []const u8) ?ContentRange {
    var it = std.mem.splitSequence(u8, head_bytes, "\r\n");
    _ = it.next(); // status line
    while (it.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        if (!std.ascii.eqlIgnoreCase(name, "content-range")) continue;
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (!std.mem.startsWith(u8, val, "bytes ")) return null;
        const rest = val["bytes ".len..];
        const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        if (dash >= slash) return null;
        const start = std.fmt.parseInt(u64, rest[0..dash], 10) catch return null;
        const total_str = rest[slash + 1 ..];
        const total: ?u64 = if (std.mem.eql(u8, total_str, "*"))
            null
        else
            (std.fmt.parseInt(u64, total_str, 10) catch return null);
        return .{ .start = start, .total = total };
    }
    return null;
}

fn isStopped(stopping: ?*const std.atomic.Value(bool)) bool {
    const flag = stopping orelse return false;
    return flag.load(.acquire);
}

fn fileLenIfExists(path: [:0]const u8) u64 {
    const info = sys.stat(path) catch return 0;
    return switch (info.kind) {
        .file => info.size,
        .directory, .socket, .symlink, .other => 0,
    };
}

/// Opens the partial file cut to `len` bytes, the ones its hash covers: a write that failed may
/// have left more.
fn openPartForWrite(path: [:0]const u8, len: u64) Error!sys.Fd {
    const fd = sys.open(path, .read_write_create) catch return error.IoFailed;
    errdefer sys.close(fd);
    const end = std.math.cast(c.off_t, len) orelse return error.IoFailed;
    while (true) {
        const rc = c.ftruncate(fd, end);
        if (rc == 0) return fd;
        switch (c.errno(rc)) {
            .INTR => continue,
            .NOSPC => return error.NoSpace,
            else => return error.IoFailed,
        }
    }
}

fn pwriteAll(fd: sys.Fd, bytes: []const u8, offset: u64) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const at = std.math.cast(c.off_t, offset + done) orelse return error.IoFailed;
        const rc = c.pwrite(fd, bytes[done..].ptr, bytes.len - done, at);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            .NOSPC => return error.NoSpace,
            else => return error.IoFailed,
        };
        if (rc == 0) return error.IoFailed;
        done += @intCast(rc);
    }
}

fn flushQuiet(fd: sys.Fd) void {
    sys.flush(fd) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

fn flushPath(path: [:0]const u8) Error!void {
    const fd = sys.open(path, .read_write_create) catch return error.IoFailed;
    defer sys.close(fd);
    sys.flush(fd) catch return error.IoFailed;
}

fn unlinkQuiet(path: [:0]const u8) void {
    sys.unlink(path) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

/// Parses a 64-character hex SHA-256 string into 32 raw bytes.
pub fn parseHexSha256(hex: []const u8) ?[32]u8 {
    if (hex.len != sha256_hex_len) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

fn fileMatchesSha256(path: [:0]const u8, expected: [32]u8) bool {
    const whole = Part.read(path) catch return false;
    return whole.matches(expected);
}

// ---------------------------------------------------------------------------------------------
// Tests (local loopback HTTP server, zero external network)
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

const TestServerMode = enum {
    full,
    /// The whole image, whatever part is asked for.
    no_ranges,
    /// A 416 to any range, the whole image otherwise.
    past_end,
    drop_after_first_half_then_resume,
    /// The part asked for, or the whole image.
    ranges,
    drop_without_content_length,
    corrupt_bytes,
    /// Bytes for as long as they are taken, their count never given; 64 MiB at most, so that a
    /// download that takes them all ends too.
    past_any_size,
    redirect_to_good,
    downgrade_to_http,
    /// Takes the request and says nothing, for `quiet_ms`.
    silent,
    /// Half of the image, then nothing for `quiet_ms`.
    silent_after_half,
    /// The whole image, 1 KiB every 20 ms.
    slow,
    /// A page of its own in place of the image, as a server that lost it.
    page,
    /// More than the image, without saying how much.
    endless,
};

/// How long a silent server keeps the connection: far longer than a client should wait, and short
/// enough for one that waits it out to end.
const quiet_ms = 4_000;
const not_the_image = "<html>This file has moved.</html>";

const TestServer = struct {
    listen_fd: sys.Fd,
    port: u16,
    payload: []const u8,
    mode: TestServerMode,
    redirect_target: []const u8 = "",
    requests: std.atomic.Value(u32) = .init(0),
    saw_range: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    wake: sys.Wake = undefined,
    thread: ?std.Thread = null,

    /// Holds the connection until the client leaves it, or `quiet_ms` passed.
    fn keepQuiet(self: *TestServer, fd: sys.Fd) void {
        var pfd = [_]io.socket.PollFd{
            .{ .fd = fd, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = self.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        _ = io.socket.pollMany(&pfd, quiet_ms) catch return;
    }

    fn sendWhole(self: *const TestServer, fd: sys.Fd) void {
        var buf: [128]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.payload.len}) catch return;
        writeQuiet(fd, head);
        writeQuiet(fd, self.payload);
    }

    /// The payload from byte `from` on, as the answer to a range.
    fn sendRest(self: *const TestServer, fd: sys.Fd, from: u64) void {
        const rest = self.payload[@intCast(@min(from, self.payload.len))..];
        var buf: [192]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {d}-{d}/{d}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ self.payload.len - rest.len, self.payload.len - 1, self.payload.len, rest.len }) catch return;
        writeQuiet(fd, head);
        writeQuiet(fd, rest);
    }

    fn start(payload: []const u8, mode: TestServerMode, redirect_target: []const u8) !*TestServer {
        const self = try testing.allocator.create(TestServer);
        errdefer testing.allocator.destroy(self);

        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (fd < 0) return error.TestUnexpectedResult;
        errdefer _ = c.close(fd);

        var one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, @ptrCast(&one), @sizeOf(c_int));

        var addr: c.sockaddr.in = .{
            .family = c.AF.INET,
            .port = 0,
            .addr = std.mem.nativeToBig(u32, 0x7F000001),
            .zero = @splat(0),
        };
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return error.TestUnexpectedResult;
        if (c.listen(fd, 8) != 0) return error.TestUnexpectedResult;

        var bound: c.sockaddr.in = undefined;
        var blen: c.socklen_t = @sizeOf(c.sockaddr.in);
        if (c.getsockname(fd, @ptrCast(&bound), &blen) != 0) return error.TestUnexpectedResult;

        var wake = try sys.Wake.init();
        errdefer wake.deinit();

        self.* = .{
            .listen_fd = fd,
            .port = std.mem.bigToNative(u16, bound.port),
            .payload = payload,
            .mode = mode,
            .redirect_target = redirect_target,
            .wake = wake,
        };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    fn deinit(self: *TestServer) void {
        self.stop.store(true, .release);
        self.wake.signal();
        if (self.thread) |th| th.join();
        _ = c.shutdown(self.listen_fd, c.SHUT.RDWR);
        _ = c.close(self.listen_fd);
        self.wake.deinit();
        testing.allocator.destroy(self);
    }

    fn run(self: *TestServer) void {
        while (!self.stop.load(.acquire)) {
            var pfd = [_]io.socket.PollFd{
                .{ .fd = self.listen_fd, .events = io.socket.poll_in, .revents = 0 },
                .{ .fd = self.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
            };
            const ready = io.socket.pollMany(&pfd, 1000) catch break;
            if (ready == 0) continue;
            if ((pfd[1].revents & io.socket.poll_in) != 0) self.wake.drain();
            if (self.stop.load(.acquire)) break;
            if ((pfd[0].revents & io.socket.poll_in) == 0) continue;
            const cfd = c.accept(self.listen_fd, null, null);
            if (cfd < 0) continue;
            defer _ = c.close(cfd);

            var req_buf: [4096]u8 = undefined;
            var got: usize = 0;
            while (got < req_buf.len) {
                const n = c.read(cfd, req_buf[got..].ptr, req_buf.len - got);
                if (n <= 0) break;
                got += @intCast(n);
                if (std.mem.indexOf(u8, req_buf[0..got], "\r\n\r\n") != null) break;
            }
            const req_text = req_buf[0..got];
            const req_num = self.requests.fetchAdd(1, .acq_rel);

            // Parse optional Range: bytes=<start>-
            var range_start: ?u64 = null;
            var lines = std.mem.splitSequence(u8, req_text, "\r\n");
            while (lines.next()) |line| {
                if (line.len > 13 and std.ascii.eqlIgnoreCase(line[0..6], "range:")) {
                    const val = std.mem.trim(u8, line[6..], " \t");
                    if (std.mem.startsWith(u8, val, "bytes=")) {
                        const rest = val["bytes=".len..];
                        if (std.mem.indexOfScalar(u8, rest, '-')) |dash| {
                            range_start = std.fmt.parseInt(u64, rest[0..dash], 10) catch null;
                            if (range_start != null) self.saw_range.store(true, .release);
                        }
                    }
                }
            }

            var hdr_buf: [512]u8 = undefined;
            switch (self.mode) {
                .redirect_to_good => {
                    const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{self.redirect_target}) catch continue;
                    writeQuiet(cfd, h);
                },
                .downgrade_to_http => {
                    const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 302 Found\r\nLocation: http://example.com/bad\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{}) catch continue;
                    writeQuiet(cfd, h);
                },
                .corrupt_bytes => {
                    const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.payload.len}) catch continue;
                    writeQuiet(cfd, h);
                    var bad: [128]u8 = @splat('X');
                    var rem = self.payload.len;
                    while (rem > 0) {
                        const take = @min(rem, bad.len);
                        sys.writeAll(cfd, bad[0..take]) catch break;
                        rem -= take;
                    }
                },
                .drop_after_first_half_then_resume => {
                    if (req_num == 0) {
                        // Promise full Content-Length, send half, then close connection abruptly.
                        const half = self.payload.len / 2;
                        const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.payload.len}) catch continue;
                        writeQuiet(cfd, h);
                        writeQuiet(cfd, self.payload[0..half]);
                    } else if (range_start) |from| self.sendRest(cfd, from) else self.sendWhole(cfd);
                },
                .ranges => if (range_start) |from| self.sendRest(cfd, from) else self.sendWhole(cfd),
                .drop_without_content_length => {
                    const half = self.payload.len / 2;
                    writeQuiet(cfd, "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n");
                    writeQuiet(cfd, self.payload[0..half]);
                },
                .silent => self.keepQuiet(cfd),
                .silent_after_half => {
                    const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.payload.len}) catch continue;
                    writeQuiet(cfd, h);
                    writeQuiet(cfd, self.payload[0 .. self.payload.len / 2]);
                    self.keepQuiet(cfd);
                },
                .slow => {
                    io.socket.noSigpipe(cfd);
                    const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.payload.len}) catch continue;
                    writeQuiet(cfd, h);
                    var pieces = std.mem.window(u8, self.payload, 1024, 1024);
                    while (pieces.next()) |piece| {
                        sys.writeAll(cfd, piece) catch break;
                        sys.sleepMs(20);
                    }
                },
                .page => {
                    const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{not_the_image.len}) catch continue;
                    writeQuiet(cfd, h);
                    writeQuiet(cfd, not_the_image);
                },
                .endless => {
                    writeQuiet(cfd, "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n");
                    for (0..200) |_| sys.writeAll(cfd, self.payload) catch break;
                },
                .no_ranges => self.sendWhole(cfd),
                .past_any_size => {
                    // The client leaves in the middle: the signal of a write after that would
                    // interrupt its next connection.
                    io.socket.noSigpipe(cfd);
                    writeQuiet(cfd, "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n");
                    const more: [chunk_size]u8 = @splat('X');
                    for (0..1024) |_| sys.writeAll(cfd, &more) catch break;
                },
                .past_end => if (range_start != null) {
                    writeQuiet(cfd, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                } else self.sendWhole(cfd),
                .full => {
                    if (range_start) |rstart| {
                        const s: usize = @intCast(@min(rstart, self.payload.len));
                        const rem = self.payload[s..];
                        const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {d}-{d}/{d}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ s, self.payload.len - 1, self.payload.len, rem.len }) catch continue;
                        writeQuiet(cfd, h);
                        writeQuiet(cfd, rem);
                    } else {
                        self.sendWhole(cfd);
                    }
                },
            }
        }
    }
};

fn sha256HexOf(bytes: []const u8) [sha256_hex_len]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn makeTestDir(buf: *sys.PathBuf) ![:0]const u8 {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const p = try sys.pathZ(buf, "/tmp/ravine-dl-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(p);
    return p;
}

/// A partial file of `len` bytes that its own user may not open.
fn writeUnreadablePart(dir: [:0]const u8, len: usize) !void {
    var b: sys.PathBuf = undefined;
    const p = try sys.pathZ(&b, "{s}/ubuntu.img.part", .{dir});
    const fd = try sys.open(p, .create_exclusive);
    defer sys.close(fd);
    try testing.expectEqual(@as(c_int, 0), c.ftruncate(fd, @intCast(len)));
    try sys.chmod(p, 0);
}

fn writeQuiet(fd: sys.Fd, bytes: []const u8) void {
    sys.writeAll(fd, bytes) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

fn cleanTestDir(dir: [:0]const u8) void {
    for ([_][]const u8{ "ubuntu.img", "ubuntu.img.part" }) |name| {
        var b: sys.PathBuf = undefined;
        if (sys.pathZ(&b, "{s}/{s}", .{ dir, name })) |p| {
            sys.unlink(p) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        } else |err| switch (err) {
            error.NameTooLong => {},
        }
    }
    sys.rmdir(dir) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

test "fetchVerified resumes interrupted partial download, falls back on corruption, and reports offline cleanly" {
    const gpa = testing.allocator;
    const payload = try gpa.alloc(u8, 96 * 1024);
    defer gpa.free(payload);
    for (payload, 0..) |*b, i| b.* = @intCast((i * 31 + 7) & 0xFF);
    const hex = sha256HexOf(payload);

    // 1. Interrupted download resumes from .part via Range header (206 Partial Content).
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try makeTestDir(&dir_buf);
        defer cleanTestDir(dir);

        const srv = try TestServer.start(payload, .drop_after_first_half_then_resume, "");
        defer srv.deinit();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{srv.port});

        // First call drops mid-stream -> error.Offline, .part preserved with first half.
        try testing.expectError(error.Offline, fetchVerified(gpa, .{
            .urls = &.{url},
            .expected_sha256_hex = &hex,
            .expected_size = payload.len,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .allow_http_loopback = true,
        }));
        var part_buf: sys.PathBuf = undefined;
        const part_p = try sys.pathZ(&part_buf, "{s}/ubuntu.img.part", .{dir});
        try testing.expectEqual(@as(u64, payload.len / 2), fileLenIfExists(part_p));

        // Second call resumes with Range: bytes=<half>- and succeeds!
        try fetchVerified(gpa, .{
            .urls = &.{url},
            .expected_sha256_hex = &hex,
            .expected_size = payload.len,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .allow_http_loopback = true,
        });
        try testing.expect(srv.saw_range.load(.acquire));
        var dest_buf: sys.PathBuf = undefined;
        const dest_p = try sys.pathZ(&dest_buf, "{s}/ubuntu.img", .{dir});
        try testing.expectEqual(@as(u64, payload.len), fileLenIfExists(dest_p));
        try testing.expect(fileMatchesSha256(dest_p, parseHexSha256(&hex).?));
    }

    // 2. Corrupted primary deletes .part and falls back to mirror #2 via redirect.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try makeTestDir(&dir_buf);
        defer cleanTestDir(dir);

        const bad_srv = try TestServer.start(payload, .corrupt_bytes, "");
        defer bad_srv.deinit();
        const good_srv = try TestServer.start(payload, .full, "");
        defer good_srv.deinit();
        var good_url_buf: [64]u8 = undefined;
        const good_url = try std.fmt.bufPrint(&good_url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{good_srv.port});
        const redir_srv = try TestServer.start(payload, .redirect_to_good, good_url);
        defer redir_srv.deinit();

        var bad_url_buf: [64]u8 = undefined;
        const bad_url = try std.fmt.bufPrint(&bad_url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{bad_srv.port});
        var redir_url_buf: [64]u8 = undefined;
        const redir_url = try std.fmt.bufPrint(&redir_url_buf, "http://127.0.0.1:{d}/mirror", .{redir_srv.port});

        try fetchVerified(gpa, .{
            .urls = &.{ bad_url, redir_url },
            .expected_sha256_hex = &hex,
            .expected_size = payload.len,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .allow_http_loopback = true,
        });
        var dest_buf: sys.PathBuf = undefined;
        const dest_p = try sys.pathZ(&dest_buf, "{s}/ubuntu.img", .{dir});
        try testing.expect(fileMatchesSha256(dest_p, parseHexSha256(&hex).?));
    }

    // A partial file of another image, as before an update, or with an end that a power cut left
    // empty: the one address there is gives the whole image again.
    for ([_]u8{ 0, 'x' }) |other| {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try makeTestDir(&dir_buf);
        defer cleanTestDir(dir);
        const left = try gpa.dupe(u8, payload[0 .. payload.len / 2]);
        defer gpa.free(left);
        @memset(left[left.len / 2 ..], other);
        try sys.writeFileAtomic(dir, "ubuntu.img.part", left);
        const srv = try TestServer.start(payload, .ranges, "");
        defer srv.deinit();
        try testing.expectEqual(@as(?Error, null), (try fetchFrom(srv, payload, dir, 60_000, null)).err);
        try testing.expect(srv.saw_range.load(.acquire));
    }

    // 3. Corrupt sole mirror deletes .part and returns error.ChecksumMismatch.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try makeTestDir(&dir_buf);
        defer cleanTestDir(dir);

        const bad_srv = try TestServer.start(payload, .corrupt_bytes, "");
        defer bad_srv.deinit();
        var bad_url_buf: [64]u8 = undefined;
        const bad_url = try std.fmt.bufPrint(&bad_url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{bad_srv.port});

        try testing.expectError(error.ChecksumMismatch, fetchVerified(gpa, .{
            .urls = &.{bad_url},
            .expected_sha256_hex = &hex,
            .expected_size = payload.len,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .allow_http_loopback = true,
        }));
        var part_buf: sys.PathBuf = undefined;
        const part_p = try sys.pathZ(&part_buf, "{s}/ubuntu.img.part", .{dir});
        try testing.expectEqual(@as(u64, 0), fileLenIfExists(part_p));
    }

    // 4. Non-loopback HTTP is refused (HTTPS-only enforcement).
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try makeTestDir(&dir_buf);
        defer cleanTestDir(dir);

        try testing.expectError(error.HttpError, fetchVerified(gpa, .{
            .urls = &.{"http://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-arm64.img"},
            .expected_sha256_hex = &hex,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .allow_http_loopback = false,
        }));
    }

    // 5. IPv6 relative redirects preserve (or add) bracketed literal host syntax.
    {
        const v6_base = try std.Uri.parse("https://[::1]:8443/old/path");
        const resolved = try resolveRedirect(gpa, v6_base, "/new/file.img");
        defer gpa.free(resolved);
        try testing.expectEqualStrings("https://[::1]:8443/new/file.img", resolved);

        const v6_noport = try std.Uri.parse("https://[2001:db8::1]/a");
        const resolved2 = try resolveRedirect(gpa, v6_noport, "/b");
        defer gpa.free(resolved2);
        try testing.expectEqualStrings("https://[2001:db8::1]/b", resolved2);

        const v6_raw: std.Uri = .{ .scheme = "https", .host = .{ .raw = "2001:db8::1" }, .port = 8443 };
        const resolved3 = try resolveRedirect(gpa, v6_raw, "/c");
        defer gpa.free(resolved3);
        try testing.expectEqualStrings("https://[2001:db8::1]:8443/c", resolved3);
    }

    // 6. Truncated EOF without Content-Length when expected_size is known preserves .part as Offline.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try makeTestDir(&dir_buf);
        defer cleanTestDir(dir);

        const srv = try TestServer.start(payload, .drop_without_content_length, "");
        defer srv.deinit();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{srv.port});

        try testing.expectError(error.Offline, fetchVerified(gpa, .{
            .urls = &.{url},
            .expected_sha256_hex = &hex,
            .expected_size = payload.len,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .allow_http_loopback = true,
        }));
        var part_buf: sys.PathBuf = undefined;
        const part_p = try sys.pathZ(&part_buf, "{s}/ubuntu.img.part", .{dir});
        try testing.expectEqual(@as(u64, payload.len / 2), fileLenIfExists(part_p));
    }

    // 7. A .part that cannot be read, longer than the image, is dropped and the image downloaded.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try makeTestDir(&dir_buf);
        defer cleanTestDir(dir);
        try writeUnreadablePart(dir, payload.len + 1);

        const srv = try TestServer.start(payload, .full, "");
        defer srv.deinit();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{srv.port});

        try fetchVerified(gpa, .{
            .urls = &.{url},
            .expected_sha256_hex = &hex,
            .expected_size = payload.len,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .allow_http_loopback = true,
        });
        try testing.expect(!srv.saw_range.load(.acquire));
        var dest_buf: sys.PathBuf = undefined;
        const dest_p = try sys.pathZ(&dest_buf, "{s}/ubuntu.img", .{dir});
        try testing.expect(fileMatchesSha256(dest_p, parseHexSha256(&hex).?));
    }

    // 7b. One as long as the image keeps its length past an address that sends the whole image: the
    // next is asked for what follows it, says there is nothing, and the image is downloaded anew.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try makeTestDir(&dir_buf);
        defer cleanTestDir(dir);
        try writeUnreadablePart(dir, payload.len);

        const whole = try TestServer.start(payload, .no_ranges, "");
        defer whole.deinit();
        const ranged = try TestServer.start(payload, .past_end, "");
        defer ranged.deinit();
        var bufs: [2][64]u8 = undefined;
        const urls = [_][]const u8{
            try std.fmt.bufPrint(&bufs[0], "http://127.0.0.1:{d}/ubuntu.img", .{whole.port}),
            try std.fmt.bufPrint(&bufs[1], "http://127.0.0.1:{d}/ubuntu.img", .{ranged.port}),
        };
        try fetchVerified(gpa, .{
            .urls = &urls,
            .expected_sha256_hex = &hex,
            .expected_size = payload.len,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .allow_http_loopback = true,
        });
        var dest_buf: sys.PathBuf = undefined;
        const dest_p = try sys.pathZ(&dest_buf, "{s}/ubuntu.img", .{dir});
        try testing.expect(fileMatchesSha256(dest_p, parseHexSha256(&hex).?));
    }

    // 8. With no address to reach, a .part that cannot be read is kept and the answer is Offline.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try makeTestDir(&dir_buf);
        defer cleanTestDir(dir);
        try writeUnreadablePart(dir, payload.len / 2);

        // Bound and never listening: a connection to it is refused.
        const closed = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (closed < 0) return error.TestUnexpectedResult;
        defer sys.close(closed);
        var addr: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7F000001) };
        try testing.expectEqual(@as(c_int, 0), c.bind(closed, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        try testing.expectEqual(@as(c_int, 0), c.getsockname(closed, @ptrCast(&addr), &len));
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{std.mem.bigToNative(u16, addr.port)});

        try testing.expectError(error.Offline, fetchVerified(gpa, .{
            .urls = &.{url},
            .expected_sha256_hex = &hex,
            .expected_size = payload.len,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .allow_http_loopback = true,
        }));
        var part_buf: sys.PathBuf = undefined;
        const part_p = try sys.pathZ(&part_buf, "{s}/ubuntu.img.part", .{dir});
        try testing.expectEqual(@as(u64, payload.len / 2), fileLenIfExists(part_p));
    }
}

/// A download of `payload` from `server` into `dir`, called off after `cancel_ms` when it is given.
/// Gives how it ended and how long it took.
fn fetchFrom(server: *const TestServer, payload: []const u8, dir: [:0]const u8, stall_ms: u32, cancel_ms: ?u32) !struct { err: ?Error, ms: u64 } {
    const hex = sha256HexOf(payload);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{server.port});
    var stopping: std.atomic.Value(bool) = .init(false);
    const Cancel = struct {
        fn run(flag: *std.atomic.Value(bool), ms: u32) void {
            sys.sleepMs(ms);
            flag.store(true, .release);
        }
    };
    const canceller = if (cancel_ms) |ms| try std.Thread.spawn(.{}, Cancel.run, .{ &stopping, ms }) else null;
    defer if (canceller) |t| t.join();
    const begun = try sys.tryAwakeNs();
    const got = fetchVerified(testing.allocator, .{
        .urls = &.{url},
        .expected_sha256_hex = &hex,
        .expected_size = payload.len,
        .dir_path = dir,
        .dest_name = "ubuntu.img",
        .part_name = "ubuntu.img.part",
        .stopping = &stopping,
        .stall_ms = stall_ms,
        .allow_http_loopback = true,
    });
    const ms = (try sys.tryAwakeNs() - begun) / std.time.ns_per_ms;
    return .{ .err = if (got) |_| null else |err| err, .ms = ms };
}

test "a server that goes silent neither holds a cancelled download nor one that waited its time, and what came is kept" {
    const payload = try testing.allocator.alloc(u8, 96 * 1024);
    defer testing.allocator.free(payload);
    for (payload, 0..) |*b, i| b.* = @intCast((i * 31 + 7) & 0xFF);
    for ([_]struct { mode: TestServerMode, kept: u64 }{ .{ .mode = .silent, .kept = 0 }, .{ .mode = .silent_after_half, .kept = 48 * 1024 } }) |case| {
        for ([_]?u32{ 100, null }) |cancel_ms| {
            var dir_buf: sys.PathBuf = undefined;
            const dir = try makeTestDir(&dir_buf);
            defer cleanTestDir(dir);
            const srv = try TestServer.start(payload, case.mode, "");
            defer srv.deinit();
            const got = try fetchFrom(srv, payload, dir, if (cancel_ms == null) 200 else 60_000, cancel_ms);
            try testing.expectEqual(@as(?Error, if (cancel_ms == null) error.Offline else error.Cancelled), got.err);
            try testing.expect(got.ms < quiet_ms / 2);
            var part_buf: sys.PathBuf = undefined;
            try testing.expectEqual(case.kept, fileLenIfExists(try sys.pathZ(&part_buf, "{s}/ubuntu.img.part", .{dir})));
        }
    }
}

test "an answer that is not the image's size is not taken for its beginning, nor written past its size" {
    const payload = try testing.allocator.alloc(u8, 96 * 1024);
    defer testing.allocator.free(payload);
    for (payload, 0..) |*b, i| b.* = @intCast((i * 31 + 7) & 0xFF);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try makeTestDir(&dir_buf);
    defer cleanTestDir(dir);
    var part_buf: sys.PathBuf = undefined;
    const part_path = try sys.pathZ(&part_buf, "{s}/ubuntu.img.part", .{dir});
    // Half of the image is there: a page sent in its place leaves it.
    {
        const srv = try TestServer.start(payload, .drop_after_first_half_then_resume, "");
        defer srv.deinit();
        try testing.expectEqual(@as(?Error, error.Offline), (try fetchFrom(srv, payload, dir, 60_000, null)).err);
        try testing.expectEqual(@as(u64, payload.len / 2), fileLenIfExists(part_path));
    }
    {
        const srv = try TestServer.start(payload, .page, "");
        defer srv.deinit();
        try testing.expectEqual(@as(?Error, error.HttpError), (try fetchFrom(srv, payload, dir, 60_000, null)).err);
        try testing.expectEqual(@as(u64, payload.len / 2), fileLenIfExists(part_path));
    }
    {
        const srv = try TestServer.start(payload, .endless, "");
        defer srv.deinit();
        var most: u64 = 0;
        const Watch = struct {
            fn see(ctx: ?*anyopaque, done: u64, _: ?u64) void {
                const at: *u64 = @ptrCast(@alignCast(ctx.?));
                at.* = @max(at.*, done);
            }
        };
        const hex = sha256HexOf(payload);
        var url_buf: [64]u8 = undefined;
        try testing.expectError(error.HttpError, fetchVerified(testing.allocator, .{
            .urls = &.{try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{srv.port})},
            .expected_sha256_hex = &hex,
            .expected_size = payload.len,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .progress_ctx = &most,
            .on_progress = Watch.see,
            .allow_http_loopback = true,
        }));
        try testing.expect(most <= payload.len);
    }
}

test "a redirect to another host with no scheme goes to that host" {
    const got = try resolveRedirect(testing.allocator, try std.Uri.parse("https://a.example/x"), "//b.example/y.img");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("https://b.example/y.img", got);
}

test "an address that never answers a connection holds no cancelled download" {
    // A listener that takes none, its queue filled: Linux leaves the next connection waiting. A Mac
    // ends it at once, and there is nothing to hold.
    const listening = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    try testing.expect(listening >= 0);
    var open = true;
    defer if (open) sys.close(listening);
    var addr: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7F000001) };
    try testing.expectEqual(@as(c_int, 0), c.bind(listening, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
    try testing.expectEqual(@as(c_int, 0), c.listen(listening, 1));
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(listening, @ptrCast(&addr), &len));
    var filling: [64]sys.Fd = undefined;
    var n: usize = 0;
    defer for (filling[0..n]) |fd| sys.close(fd);
    const full = while (n < filling.len) {
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        try testing.expect(fd >= 0);
        filling[n] = fd;
        n += 1;
        try sys.setNonBlocking(fd);
        _ = c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in));
        var pfd = [_]io.socket.PollFd{.{ .fd = fd, .events = io.socket.poll_out, .revents = 0 }};
        if (try io.socket.pollMany(&pfd, 100) == 0) break true;
    } else false;
    if (!full) return;

    var dir_buf: sys.PathBuf = undefined;
    const dir = try makeTestDir(&dir_buf);
    defer cleanTestDir(dir);
    const Closing = struct {
        fn run(fd: sys.Fd, done: *std.atomic.Value(bool)) void {
            for (0..quiet_ms / 20) |_| {
                if (done.load(.acquire)) break;
                sys.sleepMs(20);
            }
            sys.close(fd);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const closing = try std.Thread.spawn(.{}, Closing.run, .{ listening, &done });
    open = false;
    defer closing.join();
    defer done.store(true, .release);
    const srv: TestServer = .{ .listen_fd = listening, .port = std.mem.bigToNative(u16, addr.port), .payload = "", .mode = .full };
    const got = try fetchFrom(&srv, "an image", dir, 60_000, 100);
    try testing.expectEqual(@as(?Error, error.Cancelled), got.err);
    try testing.expect(got.ms < quiet_ms / 2);
}

/// The largest length a download said it had.
fn noteMost(ctx: ?*anyopaque, downloaded: u64, _: ?u64) void {
    const most: *u64 = @ptrCast(@alignCast(ctx.?));
    most.* = @max(most.*, downloaded);
}

test "a server that sends without end is left once it sent more than the file may hold" {
    const gpa = testing.allocator;
    const payload: [1000]u8 = @splat('p');
    const hex = sha256HexOf(&payload);
    const bound = 3 * chunk_size;
    for ([_]?u64{ payload.len, null }) |known| {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try makeTestDir(&dir_buf);
        defer cleanTestDir(dir);
        const srv = try TestServer.start(&payload, .past_any_size, "");
        defer srv.deinit();
        const good = try TestServer.start(&payload, .full, "");
        defer good.deinit();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{srv.port});
        var good_buf: [64]u8 = undefined;
        const good_url = try std.fmt.bufPrint(&good_buf, "http://127.0.0.1:{d}/ubuntu.img", .{good.port});
        var most: u64 = 0;
        var opts: Options = .{
            .urls = &.{url},
            .expected_sha256_hex = &hex,
            .expected_size = known,
            .size_max = bound,
            .dir_path = dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .progress_ctx = &most,
            .on_progress = noteMost,
            .allow_http_loopback = true,
        };
        try testing.expectError(error.HttpError, fetchVerified(gpa, opts));
        try testing.expect(most <= known orelse bound);
        // Nothing of it stays on the disk, and the next address is asked.
        var part_buf: sys.PathBuf = undefined;
        try testing.expectEqual(@as(u64, 0), fileLenIfExists(try sys.pathZ(&part_buf, "{s}/ubuntu.img.part", .{dir})));
        opts.urls = &.{ url, good_url };
        try fetchVerified(gpa, opts);
    }
}

/// Takes every connection of two listeners and says nothing on any, until `done` or for `quiet_ms`.
const QuietPair = struct {
    listening: [2]sys.Fd,
    done: std.atomic.Value(bool) = .init(false),
    taken: std.atomic.Value(u32) = .init(0),

    fn run(q: *QuietPair) void {
        var held: [16]sys.Fd = undefined;
        var n: usize = 0;
        defer for (held[0..n]) |fd| sys.close(fd);
        for (0..quiet_ms / 20) |_| {
            if (q.done.load(.acquire)) return;
            var pfd: [2]io.socket.PollFd = undefined;
            for (&pfd, q.listening) |*p, fd| p.* = .{ .fd = fd, .events = io.socket.poll_in, .revents = 0 };
            _ = io.socket.pollMany(&pfd, 20) catch return;
            for (pfd) |p| if (p.revents & io.socket.poll_in != 0 and n < held.len) {
                const fd = c.accept(p.fd, null, null);
                if (fd < 0) continue;
                held[n] = fd;
                n += 1;
                _ = q.taken.fetchAdd(1, .acq_rel);
            };
        }
    }
};

/// How long one request to `host` at `port` lasts when nothing answers it, made as `Fetch.attempt`
/// makes it, and called off after `cancel_ms` when it is given.
fn quietRequest(host: []const u8, port: u16, stall_ms: u32, cancel_ms: ?u32) !u64 {
    var stopping: std.atomic.Value(bool) = .init(false);
    const Cancel = struct {
        fn run(flag: *std.atomic.Value(bool), ms: u32) void {
            sys.sleepMs(ms);
            flag.store(true, .release);
        }
    };
    const canceller = if (cancel_ms) |ms| try std.Thread.spawn(.{}, Cancel.run, .{ &stopping, ms }) else null;
    defer if (canceller) |t| t.join();
    var line: Line = .{ .stopping = &stopping, .stall_ms = stall_ms };
    line.threaded.allocator = testing.allocator;
    try line.start();
    defer line.end();
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = line.io() };
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    const uri = try std.Uri.parse(try std.fmt.bufPrint(&url_buf, "http://{s}:{d}/ubuntu.img", .{ host, port }));
    const begun = try sys.tryAwakeNs();
    var req = try client.request(.GET, uri, .{ .redirect_behavior = .unhandled, .keep_alive = false });
    defer req.deinit();
    try req.sendBodiless();
    try testing.expect(std.meta.isError(req.receiveHead(&.{})));
    return (try sys.tryAwakeNs() - begun) / std.time.ns_per_ms;
}

test "a silent server whose name has two addresses holds neither a download that waited its time nor a cancelled one" {
    // One port on both loopback addresses, which `localhost` names.
    const four = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    try testing.expect(four >= 0);
    defer sys.close(four);
    const six = c.socket(c.AF.INET6, c.SOCK.STREAM, 0);
    if (six < 0) return error.SkipZigTest;
    defer sys.close(six);
    var a4: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7F000001) };
    try testing.expectEqual(@as(c_int, 0), c.bind(four, @ptrCast(&a4), @sizeOf(c.sockaddr.in)));
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(four, @ptrCast(&a4), &len));
    const loopback: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    var a6: c.sockaddr.in6 = .{ .port = a4.port, .flowinfo = 0, .addr = loopback, .scope_id = 0 };
    if (c.bind(six, @ptrCast(&a6), @sizeOf(c.sockaddr.in6)) != 0) return error.SkipZigTest;
    for ([_]sys.Fd{ four, six }) |fd| try testing.expectEqual(@as(c_int, 0), c.listen(fd, 8));
    const port = std.mem.bigToNative(u16, a4.port);

    for ([_][]const u8{ "127.0.0.1", "localhost" }) |host| for ([_]?u32{ null, 100 }) |cancel_ms| {
        var quiet: QuietPair = .{ .listening = .{ four, six } };
        const server = try std.Thread.spawn(.{}, QuietPair.run, .{&quiet});
        defer server.join();
        defer quiet.done.store(true, .release);
        const took = try quietRequest(host, port, if (cancel_ms == null) 200 else 60_000, cancel_ms);
        try testing.expect(took < quiet_ms / 2);
        // The other address is left alone once one answered: one that drops what it is sent would
        // be waited for while the connection made stands idle, and its server gives that one up.
        try testing.expectEqual(@as(u32, 1), quiet.taken.load(.acquire));
    };
}

test "a server that sends little at a time is not taken for a silent one" {
    const payload = try testing.allocator.alloc(u8, 96 * 1024);
    defer testing.allocator.free(payload);
    for (payload, 0..) |*b, i| b.* = @intCast((i * 31 + 7) & 0xFF);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try makeTestDir(&dir_buf);
    defer cleanTestDir(dir);
    const srv = try TestServer.start(payload, .slow, "");
    defer srv.deinit();
    // The first 64 KiB take well over the wait for a silent server, and no gap comes near it.
    try testing.expectEqual(@as(?Error, null), (try fetchFrom(srv, payload, dir, 600, null)).err);
}
