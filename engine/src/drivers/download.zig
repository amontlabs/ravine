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
//! - Only a complete, flushed (`F_FULLFSYNC`), SHA-256-verified file is atomically renamed to
//!   `{dest}`.

const std = @import("std");
const io = @import("io");

const c = std.c;
const sys = io.sys;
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
    /// Parent directory of `dest_name` (must exist; flushed after atomic rename).
    dir_path: [:0]const u8,
    /// Final file name inside `dir_path` (e.g. `"ubuntu.img"`).
    dest_name: []const u8,
    /// Resumable partial file name inside `dir_path` (e.g. `"ubuntu.img.part"`).
    part_name: []const u8,
    /// Optional cancellation flag polled on every chunk.
    stopping: ?*const std.atomic.Value(bool) = null,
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
    const expected_digest = parseHexSha256(opts.expected_sha256_hex) orelse return error.InvalidConfig;

    var dest_buf: sys.PathBuf = undefined;
    const dest_path = sys.pathZ(&dest_buf, "{s}/{s}", .{ opts.dir_path, opts.dest_name }) catch return error.InvalidConfig;
    var part_buf: sys.PathBuf = undefined;
    const part_path = sys.pathZ(&part_buf, "{s}/{s}", .{ opts.dir_path, opts.part_name }) catch return error.InvalidConfig;

    // If `dest_path` already exists and matches the pinned SHA-256, nothing to download.
    if (fileMatchesSha256(dest_path, expected_digest)) return;

    // If `part_path` already holds the complete verified file (crash right before rename),
    // promote it without hitting the network.
    if (fileMatchesSha256(part_path, expected_digest)) {
        try flushPath(part_path);
        sys.rename(part_path, dest_path) catch return error.IoFailed;
        sys.flushDir(opts.dir_path) catch return error.IoFailed;
        return;
    }

    var last_err: Error = error.Offline;
    for (opts.urls) |url| {
        if (isStopped(opts.stopping)) return error.Cancelled;
        const attempt = fetchOneUrl(gpa, url, part_path, dest_path, expected_digest, opts);
        if (attempt) |_| {
            return;
        } else |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            error.NoSpace => return error.NoSpace,
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidConfig => return error.InvalidConfig,
            error.ChecksumMismatch, error.Offline, error.HttpError, error.IoFailed => {
                last_err = err;
                continue;
            },
        }
    }
    return last_err;
}

fn fetchOneUrl(
    gpa: std.mem.Allocator,
    initial_url: []const u8,
    part_path: [:0]const u8,
    dest_path: [:0]const u8,
    expected_digest: [32]u8,
    opts: Options,
) Error!void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.allocator = gpa;
    var client: std.http.Client = .{
        .allocator = gpa,
        .io = threaded.io(),
    };
    defer client.deinit();

    // At most one restart from byte 0 if the server replies 416 Range Not Satisfiable.
    var restart_attempt: u8 = 0;
    while (restart_attempt < 2) : (restart_attempt += 1) {
        if (isStopped(opts.stopping)) return error.Cancelled;

        var existing_len: u64 = fileLenIfExists(part_path);
        if (opts.expected_size) |exp| {
            if (existing_len > exp) {
                unlinkQuiet(part_path);
                existing_len = 0;
            }
        }

        // Resolve redirects manually so we enforce HTTPS-only and forbid HTTPS -> HTTP downgrade.
        var current_url = try gpa.dupe(u8, initial_url);
        defer gpa.free(current_url);
        var was_https = false;

        var hop: u8 = 0;
        var need_restart = false;
        while (true) : (hop += 1) {
            if (hop > max_redirects) return error.HttpError;
            if (isStopped(opts.stopping)) return error.Cancelled;

            const uri = std.Uri.parse(current_url) catch return error.InvalidConfig;
            const is_https = try checkUrlPolicy(uri, was_https, opts.allow_http_loopback);
            if (is_https) was_https = true;

            var range_buf: [64]u8 = undefined;
            var extra_headers_buf: [2]std.http.Header = undefined;
            var extra_len: usize = 0;
            extra_headers_buf[extra_len] = .{ .name = "User-Agent", .value = "Ravine/1.0" };
            extra_len += 1;
            if (existing_len > 0) {
                const range_val = std.fmt.bufPrint(&range_buf, "bytes={d}-", .{existing_len}) catch return error.InvalidConfig;
                extra_headers_buf[extra_len] = .{ .name = "Range", .value = range_val };
                extra_len += 1;
            }

            var req = client.request(.GET, uri, .{
                .redirect_behavior = .unhandled,
                .keep_alive = false,
                .headers = .{
                    // Request uncompressed bytes so Range offsets match the raw file bytes.
                    .accept_encoding = .{ .override = "identity" },
                },
                .extra_headers = extra_headers_buf[0..extra_len],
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

            if (status_code == 416) {
                // Local .part is at or past EOF: verify checksum first; if corrupt, truncate and retry once.
                if (fileMatchesSha256(part_path, expected_digest)) {
                    try flushPath(part_path);
                    sys.rename(part_path, dest_path) catch return error.IoFailed;
                    sys.flushDir(opts.dir_path) catch return error.IoFailed;
                    return;
                }
                unlinkQuiet(part_path);
                need_restart = true;
                break;
            }

            var write_offset: u64 = 0;
            var total_size: ?u64 = opts.expected_size;

            if (status_code == 206) {
                if (existing_len == 0) return error.HttpError;
                const cr_info = parseContentRangeHeader(response.head.bytes) orelse return error.HttpError;
                if (cr_info.start != existing_len) return error.HttpError;
                write_offset = existing_len;
                if (cr_info.total) |t| {
                    total_size = t;
                } else if (response.head.content_length) |cl| {
                    total_size = existing_len + cl;
                }
            } else if (status_code == 200) {
                write_offset = 0;
                if (response.head.content_length) |cl| total_size = cl;
            } else {
                return error.HttpError;
            }

            const fd = openPartForWrite(part_path, write_offset) catch |err| return err;
            defer sys.close(fd);

            if (opts.on_progress) |cb| cb(opts.progress_ctx, write_offset, total_size);

            var transfer_buf: [chunk_size]u8 = undefined;
            const body_reader = response.reader(&transfer_buf);

            // Single-pass streaming SHA-256: on resume (`write_offset > 0`), seed the hasher with
            // the existing prefix once, then feed every downloaded chunk as it is written.
            var hasher = Sha256.init(.{});
            var read_buf: [chunk_size]u8 = undefined;
            if (write_offset > 0) {
                var off: u64 = 0;
                while (off < write_offset) {
                    const take: usize = @intCast(@min(@as(u64, read_buf.len), write_offset - off));
                    const n = sys.preadFull(fd, read_buf[0..take], off) catch return error.IoFailed;
                    if (n != take) return error.IoFailed;
                    hasher.update(read_buf[0..n]);
                    off += n;
                }
            }

            var cur_offset = write_offset;
            while (true) {
                if (isStopped(opts.stopping)) {
                    // Preserve downloaded prefix durably for resume.
                    flushQuiet(fd);
                    return error.Cancelled;
                }
                const n = body_reader.readSliceShort(&read_buf) catch {
                    // Connection dropped mid-stream: preserve partial file for resume!
                    flushQuiet(fd);
                    return error.Offline;
                };
                if (n == 0) break;
                try pwriteAll(fd, read_buf[0..n], cur_offset);
                hasher.update(read_buf[0..n]);
                cur_offset += n;
                if (opts.on_progress) |cb| cb(opts.progress_ctx, cur_offset, total_size);
            }

            // If server declared a Content-Length, verify we received every promised byte.
            if (response.head.content_length) |cl| {
                if (cur_offset - write_offset != cl) {
                    flushQuiet(fd);
                    return error.Offline;
                }
            }
            // Also guard against truncated chunked responses (no Content-Length) when the
            // pinned expected size is known: preserve `.part` for resume instead of deleting it.
            if (opts.expected_size) |exp| {
                if (cur_offset < exp) {
                    flushQuiet(fd);
                    return error.Offline;
                }
            }

            try flushFd(fd);

            // Verify SHA-256 of the complete `.part` file. On mismatch, delete `.part` immediately!
            var actual: [32]u8 = undefined;
            hasher.final(&actual);
            if (!std.crypto.timing_safe.eql([32]u8, actual, expected_digest)) {
                unlinkQuiet(part_path);
                return error.ChecksumMismatch;
            }

            sys.rename(part_path, dest_path) catch return error.IoFailed;
            sys.flushDir(opts.dir_path) catch return error.IoFailed;
            return;
        }

        if (!need_restart) break;
    }
    return error.HttpError;
}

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

fn openPartForWrite(path: [:0]const u8, write_offset: u64) Error!sys.Fd {
    const fd = sys.open(path, .read_write_create) catch return error.IoFailed;
    errdefer sys.close(fd);
    if (write_offset == 0) {
        while (true) {
            const rc = c.ftruncate(fd, 0);
            if (rc == 0) break;
            switch (c.errno(rc)) {
                .INTR => continue,
                .NOSPC => return error.NoSpace,
                else => return error.IoFailed,
            }
        }
    }
    return fd;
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

fn flushFd(fd: sys.Fd) Error!void {
    sys.flush(fd) catch return error.IoFailed;
}

fn flushQuiet(fd: sys.Fd) void {
    sys.flush(fd) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

fn flushPath(path: [:0]const u8) Error!void {
    const fd = sys.open(path, .read_write_create) catch return error.IoFailed;
    defer sys.close(fd);
    try flushFd(fd);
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
    for (0..32) |i| {
        const hi = hexNibble(hex[i * 2]) orelse return null;
        const lo = hexNibble(hex[i * 2 + 1]) orelse return null;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

pub fn computeFileSha256(fd: sys.Fd) Error![32]u8 {
    var hasher = Sha256.init(.{});
    var buf: [chunk_size]u8 = undefined;
    var off: u64 = 0;
    while (true) {
        const n = sys.preadFull(fd, &buf, off) catch return error.IoFailed;
        if (n == 0) break;
        hasher.update(buf[0..n]);
        off += n;
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn fileMatchesSha256(path: [:0]const u8, expected: [32]u8) bool {
    const fd = sys.open(path, .read) catch return false;
    defer sys.close(fd);
    const actual = computeFileSha256(fd) catch return false;
    return std.crypto.timing_safe.eql([32]u8, actual, expected);
}

// ---------------------------------------------------------------------------------------------
// Tests (local loopback HTTP server, zero external network)
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

const TestServerMode = enum {
    full,
    drop_after_first_half_then_resume,
    drop_without_content_length,
    corrupt_bytes,
    redirect_to_good,
    downgrade_to_http,
};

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
                    } else if (range_start) |rstart| {
                        const s: usize = @intCast(@min(rstart, self.payload.len));
                        const rem = self.payload[s..];
                        const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {d}-{d}/{d}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ s, self.payload.len - 1, self.payload.len, rem.len }) catch continue;
                        writeQuiet(cfd, h);
                        writeQuiet(cfd, rem);
                    } else {
                        const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.payload.len}) catch continue;
                        writeQuiet(cfd, h);
                        writeQuiet(cfd, self.payload);
                    }
                },
                .drop_without_content_length => {
                    const half = self.payload.len / 2;
                    writeQuiet(cfd, "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n");
                    writeQuiet(cfd, self.payload[0..half]);
                },
                .full => {
                    if (range_start) |rstart| {
                        const s: usize = @intCast(@min(rstart, self.payload.len));
                        const rem = self.payload[s..];
                        const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {d}-{d}/{d}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ s, self.payload.len - 1, self.payload.len, rem.len }) catch continue;
                        writeQuiet(cfd, h);
                        writeQuiet(cfd, rem);
                    } else {
                        const h = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.payload.len}) catch continue;
                        writeQuiet(cfd, h);
                        writeQuiet(cfd, self.payload);
                    }
                },
            }
        }
    }
};

fn sha256HexOf(bytes: []const u8) [sha256_hex_len]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    const alphabet = "0123456789abcdef";
    var out: [sha256_hex_len]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = alphabet[b >> 4];
        out[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return out;
}

fn makeTestDir(buf: *sys.PathBuf) ![:0]const u8 {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const p = try sys.pathZ(buf, "/tmp/ravine-dl-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(p);
    return p;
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
}
