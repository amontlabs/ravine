//! The Mac's journal of imports, in `{computer}/imports/`: what a retry of an import needs to go
//! on where the try before stopped, and nothing about what was sent but its counts.
//!
//! - `<effect>.sending`, written and flushed before the first byte of each stream into the
//!   computer: the import's digest, the stage's nonce and how many streams were started.
//! - `<effect>.staged`, written and flushed once the computer said the stage is whole, before the
//!   commit is asked: the digest, the nonce and the summary of what was sent.
//! - `<operation>.why`, written when the walk stopped over one file, which one and why, and when it
//!   went on without a folder above the source that it could not open: in words for the person.
//!   The record holds only how the import ended; `ravine`, on this Mac too, reads the words here.
//!   No retry reads it, one that goes on from the stage keeps it, and the next import of the
//!   computer removes it.
//!
//! A file whose digest is not the import's (another key, another spec) is not this import's: it
//! is read as absent. Each file is written whole by `sys.writeFileAtomic`, which flushes the file
//! and the folder. Files of other effects are removed only when a later import starts.

const std = @import("std");
const io = @import("io");
const walk = @import("walk.zig");

const sys = io.sys;
const Summary = walk.Summary;

/// What names one import: the effect that asked for it, its operation and the engine's history.
pub const Key = struct { effect: u64, op: u64, history: u128 };

/// What an import copies, where to and how. The digest covers all of it.
pub const Spec = struct { source: []const u8, dest: []const u8, include_ignored: bool, include_env: bool, https_remotes: bool };

pub const Digest = [32]u8;

/// The digest of an import: its key and its spec, each part with its length.
pub fn digest(key: Key, spec: Spec) Digest {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("ravine import 1\x00");
    var num: [16]u8 = undefined;
    std.mem.writeInt(u64, num[0..8], key.effect, .little);
    h.update(num[0..8]);
    std.mem.writeInt(u64, num[0..8], key.op, .little);
    h.update(num[0..8]);
    std.mem.writeInt(u128, &num, key.history, .little);
    h.update(&num);
    for ([_][]const u8{ spec.source, spec.dest }) |text| {
        std.mem.writeInt(u64, num[0..8], text.len, .little);
        h.update(num[0..8]);
        h.update(text);
    }
    h.update(&.{ @intFromBool(spec.include_ignored), @intFromBool(spec.include_env), @intFromBool(spec.https_remotes) });
    var out: Digest = undefined;
    h.final(&out);
    return out;
}

pub const Error = error{ WriteFailed, ReadFailed, NameTooLong, OutOfMemory };

/// The most bytes a journal file holds.
const file_max = 1024;

const sending_head = "ravine import sending 1\n";
const staged_head = "ravine import staged 1\n";

fn name(buf: []u8, effect: u64, suffix: []const u8) error{NameTooLong}![]const u8 {
    return std.fmt.bufPrint(buf, "{x:0>16}.{s}", .{ effect, suffix }) catch error.NameTooLong;
}

/// Makes the journal's folder, private to the user, when it is not there.
pub fn ensureDir(dir: [:0]const u8) Error!void {
    try sys.mkdirPrivate(dir);
}

/// Reads the journal file `suffix` of `effect`; null when there is none.
fn readFile(gpa: std.mem.Allocator, dir: [:0]const u8, effect: u64, suffix: []const u8) Error!?[]u8 {
    var nb: [64]u8 = undefined;
    var pb: sys.PathBuf = undefined;
    const path = try sys.pathZ(&pb, "{s}/{s}", .{ dir, try name(&nb, effect, suffix) });
    return sys.readFileAlloc(gpa, path, file_max) catch |err| switch (err) {
        error.NotFound => null,
        error.OutOfMemory => error.OutOfMemory,
        error.NameTooLong => error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.ReadFailed, error.TooLarge => error.ReadFailed,
    };
}

/// The value of the line `key value` in `text`.
fn field(text: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > key.len and std.mem.startsWith(u8, line, key) and line[key.len] == ' ') return line[key.len + 1 ..];
    }
    return null;
}

fn sameDigest(text: []const u8, d: Digest) bool {
    const got = field(text, "digest") orelse return false;
    const want = std.fmt.bytesToHex(d, .lower);
    return std.mem.eql(u8, got, &want);
}

fn parseHex(text: ?[]const u8) ?u64 {
    const t = text orelse return null;
    return std.fmt.parseInt(u64, t, 16) catch null;
}

/// A stream started for this import: its nonce, and how many were started in all.
pub const Sending = struct { nonce: u64, attempts: u8 };

/// The last stream started for the import of `d`, when there was one.
pub fn readSending(gpa: std.mem.Allocator, dir: [:0]const u8, effect: u64, d: Digest) Error!?Sending {
    const text = try readFile(gpa, dir, effect, "sending") orelse return null;
    defer gpa.free(text);
    if (!std.mem.startsWith(u8, text, sending_head) or !sameDigest(text, d)) return null;
    const nonce = parseHex(field(text, "nonce")) orelse return null;
    const attempts_text = field(text, "attempts") orelse return null;
    const attempts = std.fmt.parseInt(u8, attempts_text, 10) catch return null;
    return .{ .nonce = nonce, .attempts = attempts };
}

/// Records, durably, that a stream under `nonce` is about to start: the `attempts`th.
pub fn writeSending(dir: [:0]const u8, effect: u64, d: Digest, s: Sending) Error!void {
    var buf: [file_max]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, sending_head ++ "digest {s}\nnonce {x:0>16}\nattempts {d}\n", .{ &std.fmt.bytesToHex(d, .lower), s.nonce, s.attempts }) catch return error.NameTooLong;
    var nb: [64]u8 = undefined;
    try sys.writeFileAtomic(dir, try name(&nb, effect, "sending"), text);
}

/// A stage the computer said is whole: its nonce and what was sent into it.
pub const Staged = struct { nonce: u64, summary: Summary };

const summary_fields = [_][]const u8{ "files", "dirs", "links", "bytes", "skipped_ignored", "skipped_env", "skipped_links_outside", "skipped_special", "skipped_unreadable", "repositories", "ssh_remotes", "remotes_rewritten", "credentials_removed", "attempts" };

comptime {
    // Every field of the summary is written and read back.
    if (summary_fields.len != @typeInfo(Summary).@"struct".field_names.len) @compileError("a field of the summary is not in the journal");
}

/// The stage of the import of `d`, when the computer said it is whole.
pub fn readStaged(gpa: std.mem.Allocator, dir: [:0]const u8, effect: u64, d: Digest) Error!?Staged {
    const text = try readFile(gpa, dir, effect, "staged") orelse return null;
    defer gpa.free(text);
    if (!std.mem.startsWith(u8, text, staged_head) or !sameDigest(text, d)) return null;
    const nonce = parseHex(field(text, "nonce")) orelse return null;
    var summary: Summary = .{};
    inline for (summary_fields) |f| {
        const T = @FieldType(Summary, f);
        const value = field(text, f) orelse return null;
        @field(summary, f) = std.fmt.parseInt(T, value, 10) catch return null;
    }
    return .{ .nonce = nonce, .summary = summary };
}

/// Records, durably, that the stage under `nonce` is whole and holds what `summary` says.
pub fn writeStaged(dir: [:0]const u8, effect: u64, d: Digest, s: Staged) Error!void {
    var buf: [file_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    writeStagedText(&w, d, s) catch return error.NameTooLong;
    var nb: [64]u8 = undefined;
    try sys.writeFileAtomic(dir, try name(&nb, effect, "staged"), w.buffered());
}

fn writeStagedText(w: *std.Io.Writer, d: Digest, s: Staged) std.Io.Writer.Error!void {
    try w.print(staged_head ++ "digest {s}\nnonce {x:0>16}\n", .{ &std.fmt.bytesToHex(d, .lower), s.nonce });
    inline for (summary_fields) |f| try w.print("{s} {d}\n", .{ f, @field(s.summary, f) });
}

/// Leaves what the walk of operation `op` has to say for whoever waits for the import, which reads
/// it with `import_notes.read`.
pub fn writeNotes(dir: [:0]const u8, op: u64, notes: io.import_notes.Notes) Error!void {
    var nb: [64]u8 = undefined;
    var buf: [io.import_notes.max]u8 = undefined;
    try sys.writeFileAtomic(dir, try name(&nb, op, "why"), notes.write(&buf));
}

/// Removes the journal files of every effect but `effect`, and what every walk had to say but that
/// of operation `said`, when there is one to keep.
pub fn removeOthers(gpa: std.mem.Allocator, dir: [:0]const u8, effect: u64, said: ?u64) Error!void {
    const names = sys.listDir(gpa, dir) catch |err| switch (err) {
        error.NotFound => return,
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTooLong => return error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    };
    defer sys.freeNames(gpa, names);
    var own: [16]u8 = undefined;
    const own_hex = std.fmt.bufPrint(&own, "{x:0>16}", .{effect}) catch return error.NameTooLong;
    var said_buf: [64]u8 = undefined;
    const said_name: []const u8 = if (said) |op| try name(&said_buf, op, "why") else "";
    var removed = false;
    for (names) |n| {
        const journal_file = std.mem.endsWith(u8, n, ".sending") or std.mem.endsWith(u8, n, ".staged");
        const own_file = journal_file and std.mem.startsWith(u8, n, own_hex);
        if (own_file or std.mem.eql(u8, n, said_name) or !(journal_file or std.mem.endsWith(u8, n, ".why"))) continue;
        var pb: sys.PathBuf = undefined;
        try sys.unlink(try sys.pathZ(&pb, "{s}/{s}", .{ dir, n }));
        removed = true;
    }
    if (removed) try sys.flushDir(dir);
}

const testing = std.testing;
const fixture = @import("fixture_test.zig");

test "a journal reads back what was written, and only for its own key and spec" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const dir = try tmp.path("imports");
    try ensureDir(dir);
    const key: Key = .{ .effect = 0xab, .op = 3, .history = 0x1234_5678_9abc_def0_1111 };
    const spec: Spec = .{ .source = "/Users/me/app", .dest = "app", .include_ignored = false, .include_env = false, .https_remotes = true };
    const d = digest(key, spec);
    try testing.expectEqual(@as(?Staged, null), try readStaged(testing.allocator, dir, key.effect, d));
    try writeSending(dir, key.effect, d, .{ .nonce = 0xfeed, .attempts = 1 });
    try testing.expectEqual(Sending{ .nonce = 0xfeed, .attempts = 1 }, (try readSending(testing.allocator, dir, key.effect, d)).?);
    const summary: Summary = .{ .files = 12, .dirs = 3, .links = 1, .bytes = 1 << 33, .skipped_env = 2, .repositories = 2, .ssh_remotes = 1, .credentials_removed = 4, .attempts = 1 };
    try writeStaged(dir, key.effect, d, .{ .nonce = 0xfeed, .summary = summary });
    const back = (try readStaged(testing.allocator, dir, key.effect, d)).?;
    try testing.expectEqual(@as(u64, 0xfeed), back.nonce);
    try testing.expectEqual(summary, back.summary);
    // Another operation, another history or another spec under the same effect: not this one's.
    try testing.expect(try readStaged(testing.allocator, dir, key.effect, digest(.{ .effect = 0xab, .op = 4, .history = key.history }, spec)) == null);
    try testing.expect(try readStaged(testing.allocator, dir, key.effect, digest(.{ .effect = 0xab, .op = 3, .history = key.history + 1 }, spec)) == null);
    var other = spec;
    other.include_env = true;
    try testing.expect(try readStaged(testing.allocator, dir, key.effect, digest(key, other)) == null);
    try testing.expect(try readSending(testing.allocator, dir, key.effect, digest(key, other)) == null);
    // A file cut short reads as absent.
    _ = try tmp.writeFile("imports/00000000000000ab.staged", staged_head ++ "digest ");
    try testing.expect(try readStaged(testing.allocator, dir, key.effect, d) == null);
    // Other effects' files go; this one's stay.
    try writeSending(dir, 0xcd, d, .{ .nonce = 1, .attempts = 1 });
    try writeNotes(dir, key.op, .{ .words = "said" });
    try writeNotes(dir, key.op + 1, .{ .words = "said" });
    try removeOthers(testing.allocator, dir, key.effect, key.op);
    try testing.expect(fixture.lexists(try tmp.path("imports/0000000000000003.why")) and !fixture.lexists(try tmp.path("imports/0000000000000004.why")));
    try removeOthers(testing.allocator, dir, key.effect, null);
    try testing.expect(!fixture.lexists(try tmp.path("imports/0000000000000003.why")));
    try testing.expect(try readSending(testing.allocator, dir, 0xcd, d) == null);
    try testing.expect(try readSending(testing.allocator, dir, key.effect, d) != null);
}
