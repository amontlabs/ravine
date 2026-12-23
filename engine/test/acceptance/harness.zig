//! Scenario execution harness and clause proof manifest writer (`feature-contracts-and-scenarios`).
//!
//! Each real-stack acceptance scenario declares its `at` identifier (`<file>::<test-name>`),
//! its kind (`use` or `failure`), and the exact list of `then[].id` clause IDs from `plan/`.
//! At run time, the test records every clause assertion via `recordClause(id, ok)` and, for
//! `failure` scenarios, its non-vacuous `contrast` via `recordContrast(ok)`.
//!
//! `verify()` refuses any scenario that skipped a declared clause, recorded an unknown or
//! duplicate clause, or omitted the contrast on a `failure` scenario. When
//! `RAVINE_CHECKS_MANIFEST` is set in the environment, `appendToEnvManifest()` appends a JSONL
//! line `{ "at", "passed", "contrast_checked", "clauses" }` for `tools/ci/verify-checks.mjs`.

const std = @import("std");
const io = @import("io");

const sys = io.sys;

pub const ScenarioKind = enum {
    use,
    failure,
};

pub const ManifestError = error{
    TooManyClauses,
    MissingClause,
    UnknownClause,
    DuplicateClause,
    MissingContrast,
    ClauseFailed,
    ContrastFailed,
    WriteFailed,
};

pub const max_clauses = 32;

const ClauseSlot = struct {
    id: []const u8,
    recorded: bool = false,
    passed: bool = false,
};

pub const ScenarioRun = struct {
    at: []const u8,
    kind: ScenarioKind,
    slots: [max_clauses]ClauseSlot = undefined,
    len: usize = 0,
    contrast_recorded: bool = false,
    contrast_passed: bool = false,

    pub fn init(at: []const u8, kind: ScenarioKind, declared_clauses: []const []const u8) ManifestError!ScenarioRun {
        if (declared_clauses.len > max_clauses) return error.TooManyClauses;
        var run: ScenarioRun = .{ .at = at, .kind = kind, .len = declared_clauses.len };
        for (declared_clauses, 0..) |cid, i| {
            for (declared_clauses[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier, cid)) return error.DuplicateClause;
            }
            run.slots[i] = .{ .id = cid };
        }
        return run;
    }

    pub fn recordClause(self: *ScenarioRun, clause_id: []const u8, passed: bool) ManifestError!void {
        for (self.slots[0..self.len]) |*slot| {
            if (std.mem.eql(u8, slot.id, clause_id)) {
                if (slot.recorded) return error.DuplicateClause;
                slot.recorded = true;
                slot.passed = passed;
                return;
            }
        }
        return error.UnknownClause;
    }

    pub fn recordContrast(self: *ScenarioRun, passed: bool) void {
        self.contrast_recorded = true;
        self.contrast_passed = passed;
    }

    /// True iff every declared clause was recorded and passed, and any failure scenario also
    /// recorded and passed its contrast.
    pub fn allPassed(self: *const ScenarioRun) bool {
        for (self.slots[0..self.len]) |slot| {
            if (!slot.recorded or !slot.passed) return false;
        }
        if (self.kind == .failure and (!self.contrast_recorded or !self.contrast_passed)) return false;
        return true;
    }

    /// Checks completeness and pass status, failing loudly on any missing or failed proof step.
    pub fn verify(self: *const ScenarioRun) ManifestError!void {
        for (self.slots[0..self.len]) |slot| {
            if (!slot.recorded) return error.MissingClause;
            if (!slot.passed) return error.ClauseFailed;
        }
        if (self.kind == .failure) {
            if (!self.contrast_recorded) return error.MissingContrast;
            if (!self.contrast_passed) return error.ContrastFailed;
        }
    }

    /// Formats one JSONL record into `buf` and returns the written slice.
    pub fn formatJsonLine(self: *const ScenarioRun, buf: []u8) ManifestError![]const u8 {
        var w: BufWriter = .{ .buf = buf };
        try w.writeAll("{\"at\":");
        try writeJsonString(&w, self.at);
        try w.writeAll(",\"passed\":");
        try w.writeAll(if (self.allPassed()) "true" else "false");
        try w.writeAll(",\"contrast_checked\":");
        try w.writeAll(if (self.contrast_recorded and self.contrast_passed) "true" else "false");
        try w.writeAll(",\"clauses\":[");
        var wrote: usize = 0;
        for (self.slots[0..self.len]) |slot| {
            if (!slot.recorded or !slot.passed) continue;
            if (wrote > 0) try w.writeByte(',');
            try writeJsonString(&w, slot.id);
            wrote += 1;
        }
        try w.writeAll("]}\n");
        return w.written();
    }

    /// Appends the JSONL record to the file at `path`.
    pub fn appendToFile(self: *const ScenarioRun, path: [:0]const u8) ManifestError!void {
        var buf: [4096]u8 = undefined;
        const line = try self.formatJsonLine(&buf);
        const fd = sys.open(path, .append_create) catch return error.WriteFailed;
        defer sys.close(fd);
        sys.writeAll(fd, line) catch return error.WriteFailed;
    }

    /// Appends to `RAVINE_CHECKS_MANIFEST` when that environment variable is set.
    pub fn appendToEnvManifest(self: *const ScenarioRun) ManifestError!void {
        const path = sys.getenv("RAVINE_CHECKS_MANIFEST") orelse return;
        if (path.len == 0) return;
        var path_buf: sys.PathBuf = undefined;
        const z = sys.pathZ(&path_buf, "{s}", .{path}) catch return error.WriteFailed;
        try self.appendToFile(z);
    }
};

const BufWriter = struct {
    buf: []u8,
    len: usize = 0,

    fn writeAll(self: *BufWriter, bytes: []const u8) ManifestError!void {
        if (self.len + bytes.len > self.buf.len) return error.WriteFailed;
        @memcpy(self.buf[self.len .. self.len + bytes.len], bytes);
        self.len += bytes.len;
    }

    fn writeByte(self: *BufWriter, b: u8) ManifestError!void {
        if (self.len >= self.buf.len) return error.WriteFailed;
        self.buf[self.len] = b;
        self.len += 1;
    }

    fn written(self: *const BufWriter) []const u8 {
        return self.buf[0..self.len];
    }
};

fn writeJsonString(w: *BufWriter, s: []const u8) ManifestError!void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => if (ch < 0x20) {
            var esc: [6]u8 = undefined;
            const text = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{ch}) catch return error.WriteFailed;
            try w.writeAll(text);
        } else {
            try w.writeByte(ch);
        },
    };
    try w.writeByte('"');
}

/// Ends what a run started when the runner itself ends, however it ends. An engine whose runner was
/// killed goes on, and so do its computers: nothing else would stop them. The guard is a process
/// that reads a pipe only the runner writes to. The pipe closes with the runner, and the guard then
/// kills the processes started with `--data <data_dir>`, the engine and its helpers, until there is
/// none, and removes the run's folders. When it cannot ask what is left, it removes nothing: the
/// folder then points to what still runs. It has a process group of its own, so that what ends the
/// runner's whole group does not end it too, and ignores the signals of a terminal.
pub const Guard = struct {
    child: std.process.Child,

    const script =
        \\trap '' HUP INT QUIT TERM
        \\read -r _
        \\dir=$(printf '%s' "$1" | sed 's/[][\.*^$+?(){}|]/\\&/g')
        \\while :; do
        \\  pkill -KILL -f -- "--data $dir( |\$)"
        \\  case $? in 0) sleep 0.1 ;; 1) break ;; *) exit 1 ;; esac
        \\done
        \\rm -rf "$@"
    ;

    /// Guards the run whose engine is given `data_dir`, a folder no other run has. `other_dir` is
    /// another folder of the run to remove, or `data_dir` again.
    pub fn start(tio: std.Io, data_dir: []const u8, other_dir: []const u8) !Guard {
        return .{ .child = try std.process.spawn(tio, .{
            .argv = &.{ "/bin/sh", "-c", script, "ravine-acceptance-guard", data_dir, other_dir },
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        }) };
    }

    /// Lets go of the pipe, as the runner's end does, and waits until nothing of the run is left.
    pub fn finish(self: *Guard, tio: std.Io) void {
        if (self.child.stdin) |f| f.close(tio);
        self.child.stdin = null;
        _ = self.child.wait(tio) catch {};
    }
};

/// Whether the file at `path` holds `needle`. A file that is not there, cannot be read or is larger
/// than this reads is an error and never a no: the callers check that a secret is not in a log.
pub fn fileHolds(gpa: std.mem.Allocator, path: [:0]const u8, needle: []const u8) !bool {
    const data = try sys.readFileAlloc(gpa, path, 256 * 1024 * 1024);
    defer gpa.free(data);
    return std.mem.indexOf(u8, data, needle) != null;
}

/// The whole of the boundary's log at `path`, a computer's `boundary.log`: what was moved aside
/// when the file was full, if anything was, then the file in use.
pub fn readBoundaryLog(gpa: std.mem.Allocator, path: [:0]const u8) ![]u8 {
    var older_buf: sys.PathBuf = undefined;
    const now = sys.readFileAlloc(gpa, path, 256 * 1024 * 1024);
    defer if (now) |text| gpa.free(text) else |_| {};
    const older = sys.readFileAlloc(gpa, try sys.pathZ(&older_buf, "{s}.1", .{path}), 256 * 1024 * 1024) catch |err| switch (err) {
        error.NotFound => return gpa.dupe(u8, try now),
        else => |e| return e,
    };
    defer gpa.free(older);
    return std.mem.concat(gpa, u8, &.{ older, try now });
}

/// Real VM runtime asset paths required to execute real-stack macOS acceptance scenarios.
pub const RealVmAssets = struct {
    base_disk: ?[:0]const u8 = null,
    kernel: ?[:0]const u8 = null,
    libkrun: ?[:0]const u8 = null,
    gvproxy: ?[:0]const u8 = null,

    pub const EnvStatus = struct {
        base_disk_ok: bool,
        kernel_ok: bool,
        libkrun_ok: bool,
        gvproxy_ok: bool,

        pub fn ready(self: EnvStatus) bool {
            return self.base_disk_ok and self.kernel_ok and self.libkrun_ok and self.gvproxy_ok;
        }
    };

    pub fn checkPath(path_opt: ?[]const u8) bool {
        const path = path_opt orelse return false;
        if (path.len == 0) return false;
        var buf: sys.PathBuf = undefined;
        const z = sys.pathZ(&buf, "{s}", .{path}) catch return false;
        _ = sys.stat(z) catch return false;
        return true;
    }

    pub fn probeEnv() EnvStatus {
        return .{
            .base_disk_ok = checkPath(sys.getenv("RAVINE_BASE_DISK")),
            .kernel_ok = checkPath(sys.getenv("RAVINE_KERNEL")),
            .libkrun_ok = checkPath(sys.getenv("RAVINE_LIBKRUN")),
            .gvproxy_ok = checkPath(sys.getenv("RAVINE_GVPROXY")),
        };
    }
};

/// A search of a computer's files for texts, by `command`, whose answer is read by `holds`. Each
/// file that holds a text is named on a line of its own after the text, so that the search's
/// answer shows what it found, which a list of file names alone does not.
pub const GuestSearch = struct {
    out: []const u8,

    const end_mark = "SEARCHED";

    /// The shell command that looks for each of `texts`, printable and with no quote in them, in
    /// every file under `roots`, binary ones too. `grep` is the program and how it is run.
    pub fn command(gpa: std.mem.Allocator, grep: []const u8, roots: []const u8, texts: []const []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (texts) |text| {
            for (text) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.BadText;
            try out.print(gpa, "{s} -rl -e '{s}' {s} 2>/dev/null | sed 's|^|HELD {s} |'; ", .{ grep, text, roots, text });
        }
        try out.appendSlice(gpa, "echo " ++ end_mark);
        return out.toOwnedSlice(gpa);
    }

    /// Whether a file that ends with `ending` holds `text`; any file with an empty `ending`. An
    /// answer that is not whole says nothing.
    pub fn holds(self: GuestSearch, text: []const u8, ending: []const u8) error{NotSearched}!bool {
        const whole = std.mem.trimEnd(u8, self.out, "\n");
        const last = if (std.mem.lastIndexOfScalar(u8, whole, '\n')) |i| whole[i + 1 ..] else whole;
        if (!std.mem.eql(u8, last, end_mark)) return error.NotSearched;
        var lines = std.mem.splitScalar(u8, self.out, '\n');
        while (lines.next()) |line| {
            const rest = std.mem.cutPrefix(u8, line, "HELD ") orelse continue;
            const path = std.mem.cutPrefix(u8, rest, text) orelse continue;
            if (std.mem.startsWith(u8, path, " ") and std.mem.endsWith(u8, path, ending)) return true;
        }
        return false;
    }
};

/// The files `vm/image/guest-setup.sh` writes whole into a base disk, each from a here-document
/// with a quoted end word, and what a computer made from a disk says of them. A disk prepared
/// before the script changed holds other programs than the tree under test.
pub const GuestSetup = struct {
    script: []const u8,

    const File = struct { path: []const u8, text: []const u8 };

    const Files = struct {
        script: []const u8,
        at: usize = 0,

        fn next(self: *Files) ?File {
            while (self.at < self.script.len) {
                const line_end = std.mem.indexOfScalarPos(u8, self.script, self.at, '\n') orelse self.script.len;
                const line = self.script[self.at..line_end];
                self.at = @min(line_end + 1, self.script.len);
                const rest = std.mem.cutPrefix(u8, line, "cat > ") orelse continue;
                const path, const quoted = std.mem.cut(u8, rest, " <<'") orelse continue;
                const word, _ = std.mem.cut(u8, quoted, "'") orelse continue;
                const start = self.at;
                while (self.at < self.script.len) {
                    const from = self.at;
                    const to = std.mem.indexOfScalarPos(u8, self.script, from, '\n') orelse self.script.len;
                    self.at = @min(to + 1, self.script.len);
                    if (std.mem.eql(u8, self.script[from..to], word)) return .{ .path = path, .text = self.script[start..from] };
                }
            }
            return null;
        }
    };

    /// The command that has a computer say the SHA-256 of each file.
    pub fn command(self: GuestSetup, gpa: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "sudo sha256sum");
        var files: Files = .{ .script = self.script };
        while (files.next()) |file| try out.print(gpa, " {s}", .{file.path});
        return out.toOwnedSlice(gpa);
    }

    /// The first file that is not in the computer as the script holds it, by the computer's answer
    /// `out`, or null when each is. `error.NoSetupFiles` when the script writes none.
    pub fn stale(self: GuestSetup, out: []const u8) error{NoSetupFiles}!?[]const u8 {
        var files: Files = .{ .script = self.script };
        var any = false;
        while (files.next()) |file| : (any = true) {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(file.text, &digest, .{});
            const want = std.fmt.bytesToHex(digest, .lower);
            var lines = std.mem.splitScalar(u8, out, '\n');
            while (lines.next()) |line| {
                const hex, const path = std.mem.cut(u8, line, "  ") orelse continue;
                if (std.mem.eql(u8, hex, &want) and std.mem.eql(u8, path, file.path)) break;
            } else return file.path;
        }
        return if (any) null else error.NoSetupFiles;
    }
};

test "scenario harness verifies complete use and failure runs and emits JSONL manifest" {
    var run = try ScenarioRun.init(
        "engine/test/acceptance/acceptance_runner.zig::sample failure scenario",
        .failure,
        &.{ "denied-by-boundary", "fact-recorded" },
    );
    try run.recordClause("denied-by-boundary", true);
    try run.recordClause("fact-recorded", true);
    run.recordContrast(true);
    try run.verify();

    var buf: [1024]u8 = undefined;
    const line = try run.formatJsonLine(&buf);
    try std.testing.expectEqualStrings(
        "{\"at\":\"engine/test/acceptance/acceptance_runner.zig::sample failure scenario\",\"passed\":true,\"contrast_checked\":true,\"clauses\":[\"denied-by-boundary\",\"fact-recorded\"]}\n",
        line,
    );
}

test "planted fault: scenario harness catches missing clause, missing contrast, failed clause, and unknown/duplicate clauses" {
    // Missing one declared clause fails verify() and marks passed=false.
    var missing = try ScenarioRun.init("file.zig::t", .use, &.{ "c1", "c2" });
    try missing.recordClause("c1", true);
    try std.testing.expectError(error.MissingClause, missing.verify());
    try std.testing.expect(!missing.allPassed());

    // Failure scenario without contrast fails verify() even when all clauses pass.
    var no_contrast = try ScenarioRun.init("file.zig::f", .failure, &.{"blocked"});
    try no_contrast.recordClause("blocked", true);
    try std.testing.expectError(error.MissingContrast, no_contrast.verify());
    try std.testing.expect(!no_contrast.allPassed());

    // Failed contrast fails verify().
    no_contrast.recordContrast(false);
    try std.testing.expectError(error.ContrastFailed, no_contrast.verify());

    // Failed clause fails verify() and is excluded from verified clauses in JSONL.
    var failed_clause = try ScenarioRun.init("file.zig::fc", .use, &.{ "ok-one", "bad-one" });
    try failed_clause.recordClause("ok-one", true);
    try failed_clause.recordClause("bad-one", false);
    try std.testing.expectError(error.ClauseFailed, failed_clause.verify());
    var buf: [512]u8 = undefined;
    const line = try failed_clause.formatJsonLine(&buf);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"passed\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"bad-one\"") == null);

    // Unknown and duplicate clause IDs rejected.
    try std.testing.expectError(error.UnknownClause, failed_clause.recordClause("not-declared", true));
    try std.testing.expectError(error.DuplicateClause, failed_clause.recordClause("ok-one", true));
    try std.testing.expectError(error.DuplicateClause, ScenarioRun.init("file.zig::d", .use, &.{ "a", "a" }));
}

test "planted fault: real VM asset probe rejects missing paths" {
    try std.testing.expect(!RealVmAssets.checkPath(null));
    try std.testing.expect(!RealVmAssets.checkPath(""));
    try std.testing.expect(!RealVmAssets.checkPath("/nonexistent/ravine-base-disk.raw"));
}

test "a guard whose runner is gone ends the processes of its data folder, removes it, and leaves another run's" {
    const tio = std.testing.io;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const n = std.mem.readInt(u64, &rnd, .little);
    var ours_buf: sys.PathBuf = undefined;
    var theirs_buf: sys.PathBuf = undefined;
    // Its name holds what a regular expression reads as more than letters.
    const ours = try sys.pathZ(&ours_buf, "/tmp/rvg-{x:0>16} (c++)", .{n});
    // The other run's folder starts with this one's whole name.
    const theirs = try sys.pathZ(&theirs_buf, "{s}-other", .{ours});
    try sys.mkdirPrivate(ours);
    try sys.mkdirPrivate(theirs);
    defer _ = std.c.rmdir(theirs);

    // Each stands in for an engine that nobody stops. It ends by itself after about 20 seconds, so
    // that a guard that kills nothing fails the test and does not hang it.
    const forever = "i=0; while [ $i -lt 200 ]; do sleep 0.1; i=$((i+1)); done";
    var engine = try std.process.spawn(tio, .{ .argv = &.{ "/bin/sh", "-c", forever, "engine", "--data", ours, "--driver" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    var helper = try std.process.spawn(tio, .{ .argv = &.{ "/bin/sh", "-c", forever, "helper", "--data", ours }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    var other = try std.process.spawn(tio, .{ .argv = &.{ "/bin/sh", "-c", forever, "engine", "--data", theirs }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    errdefer other.kill(tio);

    // Closing the pipe is all the guard sees of a runner that was killed.
    var guard = try Guard.start(tio, ours, ours);
    try std.testing.expect(RealVmAssets.checkPath(ours));
    const pipe = guard.child.stdin.?;
    guard.child.stdin = null;
    pipe.close(tio);
    // Killed by the guard: both waits end, and by its signal.
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, try engine.wait(tio));
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, try helper.wait(tio));
    guard.finish(tio);
    try std.testing.expect(!RealVmAssets.checkPath(ours));
    try std.testing.expect(RealVmAssets.checkPath(theirs));
    // Still running, so this signal is the one that ends it, and not the guard's.
    _ = std.c.kill(other.id.?, .TERM);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try other.wait(tio));
}

test "the boundary's log is read with what was moved aside when the file was full" {
    const gpa = std.testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "/tmp/rvb-{x:0>16}", .{std.mem.readInt(u64, &rnd, .little)});
    var older_buf: sys.PathBuf = undefined;
    const older = try sys.pathZ(&older_buf, "{s}.1", .{path});
    try std.testing.expectError(error.NotFound, readBoundaryLog(gpa, path));
    for ([_][:0]const u8{ path, older }, [_][]const u8{ "second\n", "first\n" }, [_][]const u8{ "second\n", "first\nsecond\n" }) |file, text, want| {
        {
            const fd = try sys.open(file, .append_create);
            defer sys.close(fd);
            try sys.writeAll(fd, text);
        }
        const got = try readBoundaryLog(gpa, path);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
    try sys.unlink(path);
    try sys.unlink(older);
}

test "a file is said to hold no secret only once it was read whole" {
    const gpa = std.testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "/tmp/rvh-{x:0>16}", .{std.mem.readInt(u64, &rnd, .little)});
    try std.testing.expectError(error.NotFound, fileHolds(gpa, path, "the-secret"));

    // The value ends a log of more than 4 MiB.
    const log = try gpa.alloc(u8, 5 * 1024 * 1024);
    defer gpa.free(log);
    @memset(log, 'x');
    {
        const fd = try sys.open(path, .append_create);
        defer sys.close(fd);
        try sys.writeAll(fd, log);
    }
    defer sys.unlink(path) catch {};
    try std.testing.expect(!try fileHolds(gpa, path, "the-secret"));
    {
        const fd = try sys.open(path, .append_create);
        defer sys.close(fd);
        try sys.writeAll(fd, "the-secret");
    }
    try std.testing.expect(try fileHolds(gpa, path, "the-secret"));
}

test "planted fault: a value left in a computer under any name is found, and a search cut short says nothing" {
    const gpa = std.testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var buf: sys.PathBuf = undefined;
    const home = try sys.pathZ(&buf, "/tmp/rvs-{x:0>16}", .{std.mem.readInt(u64, &rnd, .little)});
    const Run = struct {
        fn shell(argv: []const []const u8) ![]u8 {
            const r = try std.process.run(gpa, std.testing.io, .{ .argv = argv });
            gpa.free(r.stderr);
            return r.stdout;
        }
    };
    gpa.free(try Run.shell(&.{ "/bin/sh", "-c", "mkdir -p \"$1/app\" && printf 'read-me\\n' >\"$1/app/README.md\"", "sh", home }));
    defer if (Run.shell(&.{ "/bin/rm", "-rf", home })) |out| gpa.free(out) else |_| {};

    const texts = [_][]const u8{ "env-value", "env-value-2", "read-me" };
    const command = try GuestSearch.command(gpa, "grep", home, &texts);
    defer gpa.free(command);
    {
        const out = try Run.shell(&.{ "/bin/sh", "-c", command });
        defer gpa.free(out);
        const clean: GuestSearch = .{ .out = out };
        try std.testing.expect(!try clean.holds("env-value", ""));
        try std.testing.expect(try clean.holds("read-me", "/app/README.md"));
        try std.testing.expect(!try clean.holds("read-me", "/app/LICENSE"));
    }
    // Under another name, and among bytes that are no text.
    gpa.free(try Run.shell(&.{ "/bin/sh", "-c", "printf 'K=env-value-2\\n\\000\\001' >\"$1/app/.envrc\"", "sh", home }));
    const out = try Run.shell(&.{ "/bin/sh", "-c", command });
    defer gpa.free(out);
    const planted: GuestSearch = .{ .out = out };
    try std.testing.expect(try planted.holds("env-value-2", ""));
    try std.testing.expect(try planted.holds("env-value", ""));
    const cut: GuestSearch = .{ .out = out[0 .. out.len - 3] };
    try std.testing.expectError(error.NotSearched, cut.holds("env-value", ""));
    try std.testing.expectError(error.NotSearched, (GuestSearch{ .out = "" }).holds("env-value", ""));
    try std.testing.expect(!try (GuestSearch{ .out = "SEARCHED\n" }).holds("env-value", ""));
    try std.testing.expectError(error.BadText, GuestSearch.command(gpa, "grep", home, &.{"it's"}));
}

test "planted fault: a computer whose base disk was prepared by another guest setup is told by its first other file" {
    const gpa = std.testing.allocator;
    const setup: GuestSetup = .{ .script =
        \\#!/bin/bash
        \\cat > /usr/local/bin/one <<'S'
        \\#!/bin/sh
        \\cat > /tmp/not-of-the-setup <<'X'
        \\X
        \\echo one
        \\S
        \\chmod 755 /usr/local/bin/one
        \\cat > /etc/two.service <<'U'
        \\[Unit]
        \\U
        \\cat > /etc/profile.d/expanded.sh <<P
        \\export A=$a
        \\P
        \\
    };
    const command = try setup.command(gpa);
    defer gpa.free(command);
    try std.testing.expectEqualStrings("sudo sha256sum /usr/local/bin/one /etc/two.service", command);
    const one = "56db234139e49ba1df87cc5950c8b98353e0c92434ce96e38bacfca4ddd0ae49  /usr/local/bin/one\n";
    const two = "ae6c63cff33bcfa3b6a2d6d0c9dd19521dedaa351146b1a642d2bfc9cf5a1e1f  /etc/two.service\n";
    try std.testing.expectEqual(null, try setup.stale(one ++ two));
    try std.testing.expectEqualStrings("/usr/local/bin/one", (try setup.stale(two)).?);
    try std.testing.expectEqualStrings("/etc/two.service", (try setup.stale(one)).?);
    try std.testing.expectEqualStrings("/etc/two.service", (try setup.stale(one ++ "00" ++ two[2..])).?);
    try std.testing.expectEqualStrings("/usr/local/bin/one", (try setup.stale("")).?);
    try std.testing.expectError(error.NoSetupFiles, (GuestSetup{ .script = "echo setup-done\n" }).stale(one));
}
