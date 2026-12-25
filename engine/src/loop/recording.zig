//! What the engine writes to the record: every event goes to the engine's scope, and every event
//! about a computer also to that computer's scope. Each line names its event by number and
//! history, so after a stop the events a scope missed are written again from the ring, once. A
//! line is made from its event alone, which names its computer and all the line says, so the
//! lines written again after a stop are those the engine would have written before it.
//!
//! Each history has a directory of its own, `record/h<history>/`, holding `engine/` and
//! `c<id>/`: a rebuilt engine starts a new history, and never mixes its computers, checkpoints
//! or receipts with those of the history before, whose ids may be the same.
//!
//! Text the engine does not choose (names, hosts, labels, URLs) passes through the secret vault
//! on its way into a line, one string value at a time: a secret's value is replaced by its
//! placeholder, and the line's keys, numbers and hashes are never touched.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const receipts = @import("receipts");
const datadir = @import("datadir.zig");
const secret_vault = @import("secret_vault.zig");

const api = engine.api;
const core = engine.core;
const limits = core.limits;
const sys = io.sys;
const json = io.json;

/// The most segment files of computers' scopes held open at once; the others are opened again
/// when they are next written.
pub const open_scopes_max = 16;

/// The longest line a source writes: one that a page of `record.query` holds with its end of line.
/// A page that began at a longer one could hold nothing, and no reader would pass it.
pub const source_line_max = api.RecordText.capacity - 1;

pub const Recording = struct {
    gpa: std.mem.Allocator,
    dir: *const datadir.DataDir,
    vault: *const secret_vault.Vault,
    history: u128,
    /// `record/h<history>`.
    root: sys.PathBuf,
    root_len: usize,
    engine_scope: recorder.Scope,
    computers: std.AutoArrayHashMapUnmanaged(u64, *recorder.Scope) = .empty,
    /// When each computer's scope was last written, to close the least used.
    used: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    tick: u64 = 0,
    /// The size past which each scope begins a new segment.
    segment_size_max: u64 = recorder.segment_size_max_default,
    /// `Options.unlabelled_catch_up`.
    unlabelled_catch_up: bool = false,
    /// The buffers every scope makes its lines in, made at the start: writing an input's lines
    /// to a scope that is open allocates nothing.
    scratch: *recorder.Scratch,
    /// The counts of the sources that number their lines into a computer's scope, made when the
    /// first of them says hello (`countsFor`).
    counts: std.AutoArrayHashMapUnmanaged(u64, *ScopeCounts) = .empty,
    /// Shared buffer for reading a counted line's fields (`recorder.counts`), allocated once on
    /// first `countsFor` rather than 4 MiB per computer.
    counts_fields: ?[]u8 = null,
    /// While a secret of the state has no value in the vault, the lines of computers' sources
    /// are refused (`VaultGate`). The runtime sets it after every start and every input.
    gated: bool = false,
    /// The key the digests of names are written with (`recorder.search.Guard.digestOf`).
    name_key: ?[32]u8,
    /// The cutoffs of each computer's sources taken when an operation that takes a checkpoint
    /// started, for the checkpoint's line: nearer its moment than when its line is written. They
    /// cut the lines that name no checkpoint, those of a helper from before its lines did: the
    /// others are put by the one they name (`receipts.tap`).
    /// Held in place, so writing a line allocates nothing; kept across a catch-up for want of
    /// memory, lost with the process.
    pending_cuts: [limits.computers]PendingCut = @splat(.{}),

    pub const Options = struct {
        /// A segment is closed and the next one begun past this size: small, for a test that
        /// rotates segments often.
        segment_size_max: u64 = recorder.segment_size_max_default,
        /// A fault planted for the loop's simulator, to show its check of stops catches it: a
        /// catch-up writes each checkpoint's line without its label, as a line made from what
        /// the process held, which a stop took away, rather than from its event alone. Never set
        /// in the engine.
        unlabelled_catch_up: bool = false,
        /// The key of this data directory the digests of names are written with; none is written
        /// without it.
        name_key: ?[32]u8 = null,
    };

    pub const OpenError = recorder.OpenError;
    pub const WriteError = error{ WriteFailed, OutOfMemory };
    pub const CatchUpError = WriteError || OpenError || error{ RecordAheadOfEngine, RecordLinesLost };

    pub fn rootZ(self: *const Recording) [:0]const u8 {
        return self.root[0..self.root_len :0];
    }

    pub fn open(gpa: std.mem.Allocator, dir: *const datadir.DataDir, vault: *const secret_vault.Vault, history: u128) OpenError!Recording {
        return openWithOptions(gpa, dir, vault, history, .{});
    }

    pub fn openWithOptions(gpa: std.mem.Allocator, dir: *const datadir.DataDir, vault: *const secret_vault.Vault, history: u128, opts: Options) OpenError!Recording {
        var self: Recording = .{
            .gpa = gpa,
            .dir = dir,
            .vault = vault,
            .history = history,
            .root = undefined,
            .root_len = 0,
            .engine_scope = undefined,
            .scratch = undefined,
            .segment_size_max = opts.segment_size_max,
            .unlabelled_catch_up = opts.unlabelled_catch_up,
            .name_key = opts.name_key,
        };
        const ops = dir.ops;
        var rel_buf: [48]u8 = undefined;
        const rel = std.fmt.bufPrint(&rel_buf, "record/h{x:0>32}", .{history}) catch |err| switch (err) {
            error.NoSpaceLeft => return error.NameTooLong,
        };
        self.root_len = (try dir.sub(&self.root, rel)).len;
        // The history's directory is made when it is not there, and its entry flushed into
        // `record` whether it was made now or found: an entry that a run before this one made,
        // and stopped before it flushed, reads from the system's cache as if it were durable,
        // and a crash would take it with every line in it.
        const found = if (ops.stat(self.rootZ())) |_| true else |err| switch (err) {
            error.NotFound => false,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        if (!found) try ops.mkdirPrivate(self.rootZ());
        var rbuf: sys.PathBuf = undefined;
        try recorder.flushNewDir(ops, try dir.sub(&rbuf, "record"), self.rootZ(), !found);
        // A history an engine wrote that took a failed flush as done has no such file: each of its
        // scopes is written again once, at the first start after it.
        var settled_buf: sys.PathBuf = undefined;
        const distrust = found and if (ops.stat(try sys.pathZ(&settled_buf, "{s}/{s}", .{ self.rootZ(), settled_name }))) |_| false else |err| switch (err) {
            error.NotFound => true,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        if (!found) self.noteSettled();
        self.scratch = try recorder.Scratch.init(gpa);
        errdefer self.scratch.deinit();
        var buf: sys.PathBuf = undefined;
        self.engine_scope = try recorder.Scope.openWithSysOptions(gpa, ops, try sys.pathZ(&buf, "{s}/engine", .{self.rootZ()}), 0, .{ .distrust = distrust });
        self.engine_scope.segment_size_max = self.segment_size_max;
        self.engine_scope.source_line_max = source_line_max;
        self.engine_scope.scratch = self.scratch;
        errdefer self.closeScopes();
        // Room for every computer the state can hold, so that writing to their scopes
        // allocates nothing.
        try self.computers.ensureTotalCapacity(gpa, limits.computers);
        try self.used.ensureTotalCapacity(gpa, limits.computers);
        const names = ops.listDir(gpa, self.rootZ()) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer sys.freeNames(gpa, names);
        var doubted = self.engine_scope.doubted;
        for (names) |name| {
            const id = computerOfScope(name) orelse continue;
            // `engine_scope` already flushed `record/h<history>` above, covering every existing
            // computer scope directory listed here: skip redundant per-scope parent fsyncs.
            const scope = try self.openComputerScope(id, .{ .flush_parent = false, .distrust = distrust });
            doubted = doubted or scope.doubted;
            // Scopes are opened to learn where they stop; their files are opened again when
            // they are written.
            scope.closeFd();
        }
        if (distrust and !doubted) self.noteSettled();
        return self;
    }

    /// The file that says no scope of the history holds lines a failed flush was forgotten for.
    const settled_name = "settled";

    /// Writes that file. One that cannot be written costs the next start the same work again.
    fn noteSettled(self: *const Recording) void {
        self.dir.ops.writeFileAtomic(self.rootZ(), settled_name, "1\n") catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => {},
        };
    }

    pub fn close(self: *Recording) void {
        if (self.name_key) |*key| std.crypto.secureZero(u8, key);
        self.closeScopes();
        self.scratch.deinit();
    }

    fn closeScopes(self: *Recording) void {
        for (self.counts.values()) |c| self.gpa.destroy(c);
        self.counts.deinit(self.gpa);
        if (self.counts_fields) |buf| {
            self.gpa.free(buf);
            self.counts_fields = null;
        }
        self.engine_scope.close();
        for (self.computers.values()) |s| {
            s.close();
            self.gpa.destroy(s);
        }
        self.computers.deinit(self.gpa);
        self.used.deinit(self.gpa);
    }

    /// Checks the stored text using the same rules as a record read. The scope walker reads
    /// one checked block at a time and the visitor keeps only one parsed line. A line that does
    /// not read as a record line, and a scope whose lines do not read in order (damage, or lines
    /// of a newer version), are searched as they are stored, every form of the value in their
    /// bytes: one bad line never stops a value from being added, and never lets one through. So are
    /// the files of a scope set aside when it was mended.
    pub fn holdsValue(self: *const Recording, value: []const u8) recorder.QueryError!bool {
        var forms: secret_vault.Forms = undefined;
        forms.fill(value);
        defer forms.wipe();
        var scan: ValueScan = .{ .forms = &forms, .arena = .init(self.gpa) };
        defer scan.arena.deinit();
        if (try scopeHolds(self.gpa, &self.engine_scope, &scan)) return true;
        for (self.computers.values()) |scope| {
            if (try scopeHolds(self.gpa, scope, &scan)) return true;
        }
        return false;
    }

    fn scopeHolds(gpa: std.mem.Allocator, scope: *const recorder.Scope, scan: *ValueScan) recorder.QueryError!bool {
        scope.walk(gpa, 1, .{}, scan, ValueScan.visit) catch |err| switch (err) {
            error.Damaged, error.VersionUnsupported => return rawHolds(scope, scan.forms, .every_file),
            error.OutOfMemory, error.ReadFailed, error.NameTooLong => |e| return e,
        };
        return scan.found or try rawHolds(scope, scan.forms, .set_aside);
    }

    /// Whether any form of the value is in the bytes of the files of `scope`, read as they are,
    /// a part at a time, each part overlapping the last by the longest form: as text, in a name
    /// that is escaped, or in the list of a name's bytes (`recorder.named`).
    fn rawHolds(scope: *const recorder.Scope, forms: *const secret_vault.Forms, which: Which) recorder.QueryError!bool {
        const ops = scope.ops;
        const dir = scope.dirZ();
        const names = ops.listDir(scope.gpa, dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.ReadFailed,
        };
        defer sys.freeNames(scope.gpa, names);
        for (names) |name| {
            if (which.takes(name)) break;
        } else return false;
        var longest: usize = 0;
        for (forms.slices()) |f| longest = @max(longest, f.len);
        // A list takes four bytes for one: three digits and a comma.
        longest *= 4;
        const escaped = try recorder.named.escapedJson(scope.gpa, forms.raw);
        defer {
            std.crypto.secureZero(u8, escaped);
            scope.gpa.free(escaped);
        }
        longest = @max(longest, escaped.len);
        const chunk = 1 << 20;
        const buf = try scope.gpa.alloc(u8, chunk + longest);
        defer {
            std.crypto.secureZero(u8, buf);
            scope.gpa.free(buf);
        }
        const list_buf = try scope.gpa.alloc(u8, buf.len);
        defer {
            std.crypto.secureZero(u8, list_buf);
            scope.gpa.free(list_buf);
        }
        for (names) |name| {
            if (!which.takes(name)) continue;
            var pbuf: sys.PathBuf = undefined;
            const path = try sys.pathZ(&pbuf, "{s}/{s}", .{ dir, name });
            const fd = ops.open(path, .read) catch |err| switch (err) {
                // Not a file: a directory or a link has no record bytes.
                error.AccessDenied => continue,
                error.NotFound, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
                error.NameTooLong => return error.NameTooLong,
            };
            defer ops.close(fd);
            var kept: usize = 0;
            var offset: u64 = 0;
            // Of the parts the disk does not give, this many more are asked for one by one: past them each
            // stretch of the file is asked for once, whole, for what the disk does give of it.
            var ask_left: usize = recorder.unread_max_default;
            while (true) {
                // One set aside for a part its disk does not give is searched in all the others.
                const got = switch (which) {
                    .every_file => try ops.preadFull(fd, buf[kept..][0..chunk], offset),
                    .set_aside => around: {
                        const around = try recorder.readAround(ops, fd, buf[kept..][0..chunk], offset, recorder.sector_size_default, ask_left);
                        ask_left -= around.unread_parts;
                        break :around around.len;
                    },
                };
                if (got == 0) break;
                const part = buf[0 .. kept + got];
                if (storedHolds(part, forms, escaped, list_buf)) return true;
                offset += got;
                const end = kept + got;
                kept = @min(longest, end);
                std.mem.copyForwards(u8, buf[0..kept], buf[end - kept .. end]);
            }
        }
        return false;
    }

    /// The files of a scope that are searched.
    const Which = enum {
        every_file,
        /// Those set aside when it was mended (`recorder.Scope`).
        set_aside,

        fn takes(w: Which, name: []const u8) bool {
            return switch (w) {
                .every_file => true,
                .set_aside => std.mem.indexOf(u8, name, recorder.kept_infix) != null,
            };
        }
    };

    /// Whether any form of a value is in `bytes`, lines as they are stored: as text, in a name's
    /// text, which holds the value as `escaped`, or in the list of a name's bytes. `list_buf` is as
    /// long as `bytes`.
    fn storedHolds(bytes: []const u8, forms: *const secret_vault.Forms, escaped: []const u8, list_buf: []u8) bool {
        return forms.foundIn(bytes) or (escaped.len > 0 and std.mem.indexOf(u8, bytes, escaped) != null) or
            recorder.named.rawListHolds(bytes, list_buf, forms, secret_vault.Forms.foundIn);
    }

    const ValueScan = struct {
        forms: *const secret_vault.Forms,
        arena: std.heap.ArenaAllocator,
        found: bool = false,

        fn visit(scan: *ValueScan, line: *const recorder.Line) recorder.QueryError!bool {
            // Fast path: with no backslash escapes in the JSON line, every decoded string value
            // appears verbatim in `line.bytes`, and with no list of numbers no name is there as
            // its bytes. If no secret form is in the raw bytes, none can appear in any parsed
            // string either.
            if (std.mem.indexOfScalar(u8, line.bytes, '\\') == null and !recorder.named.hasNumberList(line.bytes) and !scan.forms.foundIn(line.bytes)) {
                return true;
            }
            _ = scan.arena.reset(.retain_capacity);
            const arena = scan.arena.allocator();
            const parsed = receipts.parseLines(arena, line.bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // A line that does not read: its bytes as they are stored.
                error.Damaged => &.{},
            };
            scan.found = if (parsed.len == 1)
                receipts.anyString(parsed, scan.forms, secret_vault.Forms.foundIn)
            else
                storedHolds(line.bytes, scan.forms, try recorder.named.escapedJson(arena, scan.forms.raw), try arena.alloc(u8, line.bytes.len));
            return !scan.found;
        }
    };

    fn withoutValues(ctx: *const anyopaque, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]u8 {
        const vault: *const secret_vault.Vault = @ptrCast(@alignCast(ctx));
        if (!vault.appearsIn(text)) return null;
        return try vault.redact(gpa, text);
    }

    fn holdsAny(ctx: *const anyopaque, text: []const u8) bool {
        const vault: *const secret_vault.Vault = @ptrCast(@alignCast(ctx));
        return vault.appearsIn(text);
    }

    fn firstIn(ctx: *const anyopaque, text: []const u8, from: usize) ?recorder.search.Found {
        const vault: *const secret_vault.Vault = @ptrCast(@alignCast(ctx));
        return vault.firstIn(text, from);
    }

    fn holdsNone(ctx: *const anyopaque) bool {
        const vault: *const secret_vault.Vault = @ptrCast(@alignCast(ctx));
        return vault.isEmpty();
    }

    fn filterText(ctx: *const anyopaque, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]u8 {
        const self: *const Recording = @ptrCast(@alignCast(ctx));
        return self.guardIn(gpa).clean(text, .{});
    }

    /// What takes the secrets' values out of a text in every form it is written in
    /// (`recorder.search`). What it changes is made in `gpa`.
    pub fn guardIn(self: *const Recording, gpa: std.mem.Allocator) recorder.search.Guard {
        return .{
            .filter = .{ .ctx = self.vault, .filter_fn = withoutValues, .gpa = gpa },
            .holds_fn = holdsAny,
            .first_fn = firstIn,
            .empty_fn = holdsNone,
            .name_key = if (self.name_key) |*key| key else null,
        };
    }

    /// The filter every string value of a line passes through.
    pub fn filter(self: *const Recording) json.Filter {
        return .{ .ctx = self, .filter_fn = filterText, .gpa = self.scratch.allocator() };
    }

    pub fn scopeFor(self: *Recording, computer: u64) OpenError!*recorder.Scope {
        return self.openComputerScope(computer, .{});
    }

    fn openComputerScope(self: *Recording, computer: u64, opts: recorder.OpenOptions) OpenError!*recorder.Scope {
        if (self.computers.get(computer)) |s| return s;
        var buf: sys.PathBuf = undefined;
        const p = try sys.pathZ(&buf, "{s}/c{d}", .{ self.rootZ(), computer });
        const scope = try self.gpa.create(recorder.Scope);
        errdefer self.gpa.destroy(scope);
        scope.* = try recorder.Scope.openWithSysOptions(self.gpa, self.dir.ops, p, computer, opts);
        scope.segment_size_max = self.segment_size_max;
        scope.source_line_max = source_line_max;
        scope.scratch = self.scratch;
        errdefer scope.close();
        try self.computers.put(self.gpa, computer, scope);
        return scope;
    }

    /// The counts of the sources of `computer`'s scope, taken up from its lines the first time
    /// (`recorder.counts`). A source's frames go to it, and so do its notices: its hello, its
    /// death and the awake time that passes.
    pub fn countsFor(self: *Recording, computer: u64) (OpenError || recorder.QueryError)!*ScopeCounts {
        if (self.counts.get(computer)) |c| return c;
        const scope = try self.scopeFor(computer);
        try self.counts.ensureUnusedCapacity(self.gpa, 1);
        const shared = self.counts_fields orelse blk: {
            const buf = try self.gpa.alloc(u8, 8 * recorder.counts.frame_size_max);
            self.counts_fields = buf;
            break :blk buf;
        };
        const c = try ScopeCounts.create(self.gpa, scope, self.guardIn(self.scratch.allocator()), &self.gated, shared);
        errdefer self.gpa.destroy(c);
        try c.log.recover(self.gpa, &c.counts);
        self.counts.putAssumeCapacity(computer, c);
        return c;
    }

    /// The scope of a computer whose record exists in this history, without making one.
    pub fn existingScope(self: *const Recording, computer: u64) ?*recorder.Scope {
        return self.computers.get(computer);
    }

    /// Writes every event of the ring a scope has not written yet, after a start. A record that
    /// holds an event the state does not, of this history, stops the engine: the engine lost
    /// an input its record saw, and does not carry on as if it had not. So does a record that
    /// lost lines the ring no longer holds, its files taken away while the engine was stopped:
    /// a catch-up would begin it again from the ring's oldest event, and read whole.
    pub fn catchUp(self: *Recording, state: *const core.State, wall_ns: i64) CatchUpError!void {
        if (self.engine_scope.last_engine_event > state.ring.last) return error.RecordAheadOfEngine;
        for (self.computers.values()) |s| {
            if (s.last_engine_event > state.ring.last) return error.RecordAheadOfEngine;
        }
        if (state.ring.last == 0) return;
        // The engine's scope holds every event, each written before the next input was taken:
        // only the last input's lines can be missing, and the ring holds two inputs' events.
        // A record that says itself that lines are missing after its last event (`mended_last`) is
        // no record whose files were taken: it goes on from the events the ring holds.
        if (!self.engine_scope.mended_last and self.engine_scope.last_engine_event + 1 < state.ring.oldest()) return error.RecordLinesLost;
        // A computer's scope holds its first event, `computer_added`: once that left the ring, a
        // scope with no line of an event is one whose lines were taken.
        for (state.computers.constSlice()) |*c| {
            const scope = self.computers.get(@backingInt(c.id));
            const holds_lines = if (scope) |s| s.last_engine_event != 0 or s.mended_last else false;
            if (!holds_lines and !ringHoldsAdded(state, c.id)) return error.RecordLinesLost;
        }
        var again: WrittenAgain = try .init(self, state.ring.oldest());
        defer again.deinit(self.gpa);
        var seq = state.ring.oldest();
        // An input's events are written together: start at the first event of an input.
        while (seq <= state.ring.last) {
            var end = seq;
            while (end < state.ring.last) : (end += 1) {
                const r = state.ring.get(end) orelse break;
                if (r.ends_input) break;
            }
            // `wall_ns` is the time of the last input.
            again.last_input = end == state.ring.last;
            try self.recordInput(state, .{ .first = seq, .last = end }, &again, wall_ns);
            seq = end + 1;
        }
        // A line written before the memory ran out is in no input's hands any more. A record the
        // start could not write again waits for its next line instead: a full disk stops no start.
        if (self.engine_scope.dirty and !self.engine_scope.doubted) try written(self.engine_scope.commit());
        for (self.computers.values()) |s| {
            if (s.dirty and !s.doubted) try written(s.commit());
        }
    }

    /// Writes the events one input put out, at the wall time its slot of the log holds, and
    /// makes them durable.
    pub fn record(self: *Recording, state: *const core.State, range: core.EventRange, wall_ns: i64) (WriteError || OpenError)!void {
        try self.recordInput(state, range, null, wall_ns);
    }

    /// What a start writes again of the events the ring holds.
    const WrittenAgain = struct {
        /// The records whose lines were lost, and not only those of the last input before a stop.
        mended: std.ArrayList(*const recorder.Scope) = .empty,
        /// The time of each event from `first` on, from a line some record still holds of it: an event
        /// does not say when it was. Null where every line of it is lost; empty when none was.
        times: []?i64 = &.{},
        first: u64,
        last_input: bool = false,

        fn init(rec: *const Recording, first: u64) error{OutOfMemory}!WrittenAgain {
            var w: WrittenAgain = .{ .first = first };
            errdefer w.deinit(rec.gpa);
            if (rec.engine_scope.mended_last) try w.mended.append(rec.gpa, &rec.engine_scope);
            for (rec.computers.values()) |s| if (s.mended_last) try w.mended.append(rec.gpa, s);
            if (w.mended.items.len == 0) return w;
            w.times = try rec.gpa.alloc(?i64, limits.events);
            @memset(w.times, null);
            var arena: std.heap.ArenaAllocator = .init(rec.gpa);
            defer arena.deinit();
            try w.read(rec.gpa, &arena, &rec.engine_scope);
            // The engine's own record holds every event, but for those it lost itself.
            if (rec.engine_scope.mended_last) for (rec.computers.values()) |s| try w.read(rec.gpa, &arena, s);
            return w;
        }

        fn deinit(w: *WrittenAgain, gpa: std.mem.Allocator) void {
            w.mended.deinit(gpa);
            gpa.free(w.times);
        }

        const Reader = struct { w: *WrittenAgain, arena: *std.heap.ArenaAllocator };

        fn read(w: *WrittenAgain, gpa: std.mem.Allocator, arena: *std.heap.ArenaAllocator, scope: *const recorder.Scope) error{OutOfMemory}!void {
            const reader: Reader = .{ .w = w, .arena = arena };
            scope.walk(gpa, 1, .{}, &reader, note) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // The times read so far are those of their events, and no other is guessed.
                error.Damaged, error.VersionUnsupported, error.ReadFailed, error.NameTooLong => {},
            };
        }

        fn note(r: *const Reader, line: *const recorder.Line) recorder.QueryError!bool {
            _ = r.arena.reset(.retain_capacity);
            const head = try recorder.segment.parseLineHead(r.arena.allocator(), line.bytes);
            const seq = head.source.engine_event orelse return true;
            if (seq >= r.w.first and seq - r.w.first < r.w.times.len) r.w.times[@intCast(seq - r.w.first)] = line.time_ns;
            return true;
        }

        fn isMended(w: *const WrittenAgain, scope: *const recorder.Scope) bool {
            return std.mem.indexOfScalar(*const recorder.Scope, w.mended.items, scope) != null;
        }

        /// When event `seq` was, when that is known.
        fn timeOf(w: *const WrittenAgain, seq: u64) ?i64 {
            return if (w.times.len == 0) null else w.times[@intCast(seq - w.first)];
        }
    };

    /// When a line says its event was, and whether it says that it was written again.
    const Said = struct {
        wall_ns: i64,
        /// The record lost the event's line, and this one is written in its place.
        again: bool = false,
        /// No line says when the event was: `wall_ns` is when the line was written again.
        untimed: bool = false,

        fn of(again: ?*const WrittenAgain, scope: *const recorder.Scope, seq: u64, wall_ns: i64) Said {
            const w = again orelse return .{ .wall_ns = wall_ns };
            const known = if (w.last_input) wall_ns else w.timeOf(seq);
            const mended = w.isMended(scope);
            return .{ .wall_ns = known orelse wall_ns, .again = mended, .untimed = mended and known == null };
        }
    };

    /// The number of the last engine event `scope` holds, 0 when it holds none.
    pub fn lastEngineEvent(scope: *const recorder.Scope) u64 {
        return scope.last_engine_event;
    }

    fn recordInput(self: *Recording, state: *const core.State, range: core.EventRange, again: ?*const WrittenAgain, wall_ns: i64) (WriteError || OpenError)!void {
        const catching_up = again != null;
        const first = range.first;
        const last = range.last;
        self.tick += 1;
        // An input touches the engine's scope and at most one computer's for each of its events.
        var touched_buf: [limits.events_per_input_max + 1]*recorder.Scope = undefined;
        var touched: std.ArrayList(*recorder.Scope) = .initBuffer(&touched_buf);
        var dropped_buf: [limits.events_per_input_max]u64 = undefined;
        var dropped: std.ArrayList(u64) = .initBuffer(&dropped_buf);
        var unlabelled_buf: api.Event = undefined;
        var seq = first;
        while (seq <= last) : (seq += 1) {
            const r = state.ring.get(seq) orelse continue;
            const event = if (catching_up and self.unlabelled_catch_up) unlabelled(&unlabelled_buf, &r.event) else &r.event;
            const computer = computerOf(event);
            if (computer) |c| {
                const scope = try self.scopeFor(c);
                try self.used.put(self.gpa, c, self.tick);
                if (!catching_up or scope.last_engine_event < seq) {
                    // A checkpoint's line names, for each count of its computer's sources, the
                    // last line before its moment: a receipt cuts the lines that name no checkpoint
                    // there. A line written again after a stop names none: the counts then hold
                    // lines written after the moment, and a receipt cuts by the line's place.
                    var cut_buf: [recorder.counts.origins_max]recorder.counts.Cutoff = undefined;
                    const cutoffs: []const recorder.counts.Cutoff = switch (event.*) {
                        .computer_checkpoint => self.takePendingCut(c, &cut_buf) orelse
                            if (!catching_up) (if (self.counts.get(c)) |sc| sc.counts.cutoffs(&cut_buf) else &.{}) else &.{},
                        .operation_started => |e| blk: {
                            // An operation that takes a checkpoint: its moment is now.
                            if (!catching_up) switch (e.kind) {
                                .create_checkpoint, .restore_checkpoint, .drop => self.holdPendingCut(c, e.op),
                                .setup, .start, .stop, .pause, .@"resume", .set_mode, .allow_host, .revoke_host, .read_host, .unread_host => {},
                                .attach_secret, .detach_secret, .delete_secret, .fork, .open_link, .open_port, .close_port => {},
                                .change_rules, .answer_ask, .install_extension, .disable_extension, .enable_extension, .import_files, .grant_service, .revoke_service => {},
                            };
                            break :blk &.{};
                        },
                        // An operation over, its checkpoint's line written or never to be, and a
                        // computer gone: what was held for them is given back.
                        .operation_finished => |e| blk: {
                            self.releasePendingCut(c, e.op);
                            break :blk &.{};
                        },
                        .computer_dropped => blk: {
                            self.releasePendingCut(c, null);
                            break :blk &.{};
                        },
                        .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => &.{},
                    };
                    try self.writeEvent(scope, .of(again, scope, seq, wall_ns), seq, event, cutoffs);
                    try addTouched(&touched, scope);
                }
            }
            if (!catching_up or self.engine_scope.last_engine_event < seq) {
                try self.writeEvent(&self.engine_scope, .of(again, &self.engine_scope, seq, wall_ns), seq, event, &.{});
                try addTouched(&touched, &self.engine_scope);
            }
            switch (event.*) {
                .computer_dropped => |e| try dropped.appendBounded(@backingInt(e.computer)),
                .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
            }
        }
        try written(recorder.commitTogether(touched.items));
        // A dropped computer's record is only read from now on: its file is closed.
        for (dropped.items) |c| {
            if (self.computers.get(c)) |s| s.closeFd();
            _ = self.used.remove(c);
        }
        self.boundOpenFiles();
    }

    /// Closes the files of the scopes written longest ago, past `open_scopes_max`. One that still
    /// has a line to make durable keeps its file: the flush is made on what wrote the line, which
    /// hears of a write that failed since.
    fn boundOpenFiles(self: *Recording) void {
        var open_files: usize = 0;
        for (self.computers.values()) |s| open_files += @intFromBool(s.fd >= 0);
        while (open_files > open_scopes_max) : (open_files -= 1) {
            var oldest: ?*recorder.Scope = null;
            var oldest_tick: u64 = std.math.maxInt(u64);
            for (self.computers.keys(), self.computers.values()) |c, s| {
                if (s.fd < 0 or s.dirty) continue;
                const t = self.used.get(c) orelse 0;
                if (t < oldest_tick) {
                    oldest_tick = t;
                    oldest = s;
                }
            }
            (oldest orelse return).closeFd();
        }
    }

    /// Keeps the cutoffs of `computer`'s sources now, for its next checkpoint's line.
    fn holdPendingCut(self: *Recording, computer: u64, op: api.OperationId) void {
        const sc = self.counts.get(computer) orelse return;
        var slot: ?*PendingCut = null;
        for (&self.pending_cuts) |*p| {
            if (p.computer == computer) {
                slot = p;
                break;
            }
            if (slot == null and p.computer == 0) slot = p;
        }
        const p = slot orelse return;
        p.computer = computer;
        p.op = op;
        p.len = sc.counts.cutoffs(&p.cuts).len;
    }

    /// Gives back what was held for `computer`: for the operation `op` alone, or, with null,
    /// whatever was held, as when the computer is dropped.
    fn releasePendingCut(self: *Recording, computer: u64, op: ?api.OperationId) void {
        for (&self.pending_cuts) |*p| {
            if (p.computer != computer) continue;
            if (op) |o| if (p.op != o) continue;
            p.* = .{};
        }
    }

    /// The cutoffs kept for `computer`'s checkpoint, copied into `buf`, and given up.
    fn takePendingCut(self: *Recording, computer: u64, buf: *[recorder.counts.origins_max]recorder.counts.Cutoff) ?[]const recorder.counts.Cutoff {
        for (&self.pending_cuts) |*p| if (p.computer == computer) {
            @memcpy(buf[0..p.len], p.cuts[0..p.len]);
            const n = p.len;
            p.* = .{};
            return buf[0..n];
        };
        return null;
    }

    fn addTouched(list: *std.ArrayList(*recorder.Scope), s: *recorder.Scope) error{OutOfMemory}!void {
        for (list.items) |t| if (t == s) return;
        try list.appendBounded(s);
    }

    /// Writes, in the engine's record, who the peer of a connection is, as the kernel and its
    /// code say (`who-can-call-the-engine-v2`): a fact the recorder sees outside every computer.
    /// It is written when the connection first registers or calls, and becomes durable with the
    /// lines of the input that follows.
    pub fn recordCaller(self: *Recording, wall_ns: i64, session: u64, id: *const io.peer_auth.Identity) WriteError!void {
        const Fields = struct {
            id: *const io.peer_auth.Identity,
            session: u64,
            text_filter: json.Filter,

            fn opt(jw: *json.Stringify, text: ?[]const u8, through: json.Filter) json.Error!void {
                if (text) |t| try json.writeString(jw, t, through) else try jw.write(null);
            }

            pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
                try jw.objectField("session");
                try jw.write(f.session);
                try jw.objectField("caller_known");
                try jw.write(f.id.known);
                try jw.objectField("pid");
                try jw.write(f.id.pid);
                try jw.objectField("path");
                try opt(jw, f.id.path(), f.text_filter);
                try jw.objectField("signing");
                try jw.write(f.id.signing.name());
                try jw.objectField("identifier");
                try opt(jw, f.id.identifier(), f.text_filter);
                try jw.objectField("team_id");
                try opt(jw, f.id.team(), f.text_filter);
                try jw.objectField("signature_valid");
                try jw.write(f.id.valid);
            }
        };
        const scope = &self.engine_scope;
        try written(scope.append(wall_ns, "caller", .{ .outside_fact = .recorder }, Fields{ .id = id, .session = session, .text_filter = self.filter() }));
    }

    /// Writes, in the engine's record, where the values of secrets are kept when it is not the
    /// Mac's data protection Keychain: the login Keychain, for a development build the data
    /// protection Keychain refused, or an encrypted file on a Linux host. A fact of where they
    /// are, for whoever reads the record.
    pub fn recordKeychainStore(self: *Recording, wall_ns: i64, store: io.keychain.Store) WriteError!void {
        const Fields = struct {
            store: io.keychain.Store,

            pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
                try jw.objectField("store");
                try jw.write(@tagName(f.store));
                try jw.objectField("why");
                try jw.write(switch (f.store) {
                    .login => "the data protection Keychain refused this build, signed ad hoc, for want of an entitlement",
                    .linux_file => "a Linux host has no Keychain: the values are in secrets.vault in the data directory, encrypted with a key kept on this host, which whoever is root on it can read",
                    .data_protection => "the Mac's data protection Keychain",
                    .memory => "the engine's memory alone, lost when it stops",
                });
            }
        };
        const scope = &self.engine_scope;
        try written(scope.append(wall_ns, "keychain_store", .{ .outside_fact = .recorder }, Fields{ .store = store }));
        try written(scope.commit());
    }

    fn writeEvent(self: *Recording, scope: *recorder.Scope, said: Said, seq: u64, event: *const api.Event, cutoffs: []const recorder.counts.Cutoff) WriteError!void {
        const Fields = struct {
            event: *const api.Event,
            filter: json.Filter,
            said: Said,
            cutoffs: []const recorder.counts.Cutoff,

            pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
                try writeEventFields(jw, f.event, f.filter);
                if (f.said.again) {
                    try jw.objectField(receipts.tap.written_again);
                    try jw.write(true);
                }
                if (f.said.untimed) {
                    try jw.objectField("time_known");
                    try jw.write(false);
                }
                if (f.cutoffs.len == 0) return;
                try jw.objectField("source_counts");
                try jw.beginArray();
                for (f.cutoffs) |cut| {
                    try jw.beginObject();
                    try jw.objectField("count");
                    try jw.write(cut.count);
                    try jw.objectField("last");
                    try jw.write(cut.last);
                    try jw.endObject();
                }
                try jw.endArray();
            }
        };
        try written(scope.append(said.wall_ns, @tagName(std.meta.activeTag(event.*)), .{ .engine_event = .{ .seq = seq, .history = self.history } }, Fields{
            .event = event,
            .filter = self.filter(),
            .said = said,
            .cutoffs = cutoffs,
        }));
    }
};

/// What came of writing a line or making lines durable: the engine makes every line it writes
/// itself, so one longer than a line may be is a write that failed.
fn written(result: recorder.AppendError!void) Recording.WriteError!void {
    return result catch |err| switch (err) {
        error.WriteFailed, error.LineTooLong => error.WriteFailed,
        error.OutOfMemory => error.OutOfMemory,
    };
}

const PendingCut = struct {
    computer: u64 = 0,
    /// The operation that took them: given back when it finishes, and when no other does.
    op: api.OperationId = undefined,
    cuts: [recorder.counts.origins_max]recorder.counts.Cutoff = undefined,
    len: usize = 0,
};

/// The counts of the sources of one computer's scope, with the log they write through.
pub const ScopeCounts = struct {
    log: recorder.counts.ScopeLog,
    counts: recorder.counts.Counts(recorder.counts.ScopeLog),

    /// A source with nothing to say heartbeats more often than this: past it, a silence.
    pub const silence_after_ns: u64 = 60 * std.time.ns_per_s;

    /// `fields` is the one buffer all the counts of a recording read a line's fields into, one
    /// line at a time.
    fn create(gpa: std.mem.Allocator, scope: *recorder.Scope, guard: recorder.search.Guard, gate: *const bool, fields: []u8) error{OutOfMemory}!*ScopeCounts {
        const c = try gpa.create(ScopeCounts);
        c.log = .{ .scope = scope, .guard = guard, .gate = gate };
        c.counts = .init(&c.log, fields, silence_after_ns);
        return c;
    }
};

/// Whether the ring still holds the event that added `computer`.
fn ringHoldsAdded(state: *const core.State, computer: api.ComputerId) bool {
    var seq = state.ring.oldest();
    while (seq <= state.ring.last) : (seq += 1) {
        const r = state.ring.get(seq) orelse continue;
        switch (r.event) {
            .computer_added => |e| if (e.computer == computer) return true,
            .session_registered, .session_evicted, .call_refused, .computer_state, .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
        }
    }
    return false;
}

/// `event` without the label a checkpoint's event carries, copied into `out`: the fault
/// `Options.unlabelled_catch_up` plants.
fn unlabelled(out: *api.Event, event: *const api.Event) *const api.Event {
    out.* = event.*;
    switch (out.*) {
        .computer_checkpoint => |*e| e.label = null,
        .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
    }
    return out;
}

/// The computer an event is about, if any: from the event alone.
fn computerOf(event: *const api.Event) ?u64 {
    return switch (event.*) {
        .session_registered, .session_evicted, .call_refused => null,
        .secret_added, .secret_host, .secret_deleted => null,
        .computer_added => |e| @backingInt(e.computer),
        .computer_state => |e| @backingInt(e.computer),
        .computer_dropped => |e| @backingInt(e.computer),
        .computer_checkpoint => |e| @backingInt(e.computer),
        .network_mode => |e| @backingInt(e.computer),
        .host_allowed, .host_revoked, .host_read, .host_unread => |e| @backingInt(e.computer),
        .secret_attached => |e| @backingInt(e.computer),
        .secret_detached => |e| @backingInt(e.computer),
        .link_requested => |e| @backingInt(e.computer),
        .link_resolved => |e| @backingInt(e.computer),
        .port_opening => |e| @backingInt(e.computer),
        .port_state => |e| @backingInt(e.computer),
        .port_closed => |e| @backingInt(e.computer),
        .computer_epochs => |e| @backingInt(e.computer),
        .rule_added => |e| @backingInt(e.computer),
        .rule_removed => |e| @backingInt(e.computer),
        .ask_unlisted => |e| @backingInt(e.computer),
        .extension_row => |e| @backingInt(e.computer),
        .extension_row_removed => |e| @backingInt(e.computer),
        .files_imported => |e| @backingInt(e.computer),
        .service_granted => |e| @backingInt(e.computer),
        .service_revoked => |e| @backingInt(e.computer),
        // Pre-granting is yours: a fact of the computer's record.
        .port_granted, .port_revoked => |e| @backingInt(e.computer),
        // What a computer listens on is what it reported, not a fact Ravine saw: no computer's
        // record holds it. The engine's own record holds it as every other event, so its lines
        // stay one per event, which a restart reads to find lines lost.
        .listeners_changed => null,
        .ask_line => |e| @backingInt(e.computer),
        .ask_line_closed => |e| @backingInt(e.computer),
        .operation_started => |e| if (e.computer) |c| @backingInt(c) else null,
        .operation_finished => |e| if (e.computer) |c| @backingInt(c) else null,
    };
}

/// The id of the computer whose scope directory is `name` (`c<id>`), or null.
pub fn computerOfScope(name: []const u8) ?u64 {
    if (name.len < 2 or name[0] != 'c') return null;
    const id = parseU64(name[1..]) orelse return null;
    if (id == 0) return null;
    return id;
}

/// The name an event's field takes in a record line: `computer` and `kind` already name the
/// line's scope and the event, so the event's own are `computer_id`, `operation_kind` and
/// `port_kind`.
fn lineFieldName(comptime name: []const u8, comptime T: type) []const u8 {
    if (std.mem.eql(u8, name, "computer")) return "computer_id";
    if (std.mem.eql(u8, name, "kind")) {
        if (T == api.OperationKind) return "operation_kind";
        if (T == api.PortKind) return "port_kind";
        @compileError("an event's field `kind` needs a name of its own in the record");
    }
    for ([_][]const u8{ "v", "seq", "prev", "time", "source", "is" }) |common| {
        if (std.mem.eql(u8, name, common)) @compileError("an event's field collides with a record line's: " ++ name);
    }
    return name;
}

/// An event's own fields, after `kind`, named as `lineFieldName` says, their string values
/// through `filter`.
pub fn writeEventFields(jw: *json.Stringify, event: *const api.Event, filter: ?json.Filter) json.Error!void {
    // Every field of every event is named when building, each name compared byte by byte.
    @setEvalBranchQuota(20_000);
    const u = @typeInfo(api.Event).@"union";
    const tag = std.meta.activeTag(event.*);
    inline for (u.field_names, u.field_types) |name, F| {
        if (tag == @field(api.Event, name)) {
            const payload = &@field(event.*, name);
            const s = @typeInfo(F).@"struct";
            inline for (s.field_names, s.field_types) |fname, FT| {
                try jw.objectField(comptime lineFieldName(fname, FT));
                try json.writeFiltered(jw, FT, &@field(payload.*, fname), filter);
            }
        }
    }
}

/// A decimal number as the engine writes one: digits only, with no sign and no leading zero; null
/// for anything else, so no two names read as one number.
pub fn parseU64(text: []const u8) ?u64 {
    if (text.len == 0 or (text.len > 1 and text[0] == '0')) return null;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(u64, text, 10) catch |err| switch (err) {
        error.Overflow => null,
        // Every byte is a digit.
        error.InvalidCharacter => null,
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const SimSys = io.sim_sys.SimSys;

/// A line's own field, for lines a test writes.
const Note = struct {
    n: u64,

    pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
        try jw.objectField("n");
        try jw.write(f.n);
    }
};

const test_history: u128 = 0x5eed;

test {
    // The file that takes the lines of a computer's sources, which holds tests of its own.
    _ = @import("record_server.zig");
}

test "a history's directory found after a stop is made durable before a line is written in it" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var vault = try secret_vault.Vault.init(testing.allocator);
    defer vault.deinit();
    {
        // A run makes the history's directory, and stops before its entry is flushed.
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        sim.op_calls = .initFill(0);
        sim.fault = .{ .at = 1, .op = .flush_dir, .effect = .fail };
        try testing.expectError(error.WriteFailed, Recording.open(testing.allocator, &dir, &vault, test_history));
        sim.fault = null;
    }
    {
        // The next run, on the same machine, finds the directory, writes a line and commits it.
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        var rec = try Recording.open(testing.allocator, &dir, &vault, test_history);
        defer rec.close();
        try rec.engine_scope.append(1_764_288_000_000_000_000, "note", .{ .outside_fact = .recorder }, Note{ .n = 1 });
        try rec.engine_scope.commit();
    }
    // The machine stops: what was committed is there after it.
    sim.crash();
    sim.restart();
    {
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        var rec = try Recording.open(testing.allocator, &dir, &vault, test_history);
        defer rec.close();
        try testing.expectEqual(@as(?u64, 1), if (rec.engine_scope.head()) |h| h.seq else null);
        try testing.expectEqual(recorder.Outcome.intact, (try rec.engine_scope.verify()).outcome);
    }
    try sim.expectNoLeaks();
}

test "the line of an event names its computer, so the engine's own record holds it too" {
    const cases = [_]struct { event: api.Event, line: []const u8 }{
        .{ .event = .{ .link_resolved = .{ .link = @fromBackingInt(3), .outcome = .approved, .computer = @fromBackingInt(1) } }, .line = "{\"link\":3,\"outcome\":\"approved\",\"computer_id\":1}" },
        .{ .event = .{ .port_state = .{ .port = @fromBackingInt(2), .state = .open, .computer = @fromBackingInt(1) } }, .line = "{\"port\":2,\"state\":\"open\",\"computer_id\":1}" },
        .{ .event = .{ .port_closed = .{ .port = @fromBackingInt(2), .computer = @fromBackingInt(1) } }, .line = "{\"port\":2,\"computer_id\":1}" },
        .{ .event = .{ .operation_finished = .{ .op = @fromBackingInt(4), .outcome = .done, .computer = @fromBackingInt(1) } }, .line = "{\"op\":4,\"outcome\":{\"kind\":\"done\"},\"computer_id\":1}" },
        .{ .event = .{ .operation_finished = .{ .op = @fromBackingInt(5), .outcome = .done, .computer = null } }, .line = "{\"op\":5,\"outcome\":{\"kind\":\"done\"},\"computer_id\":null}" },
        .{ .event = .{ .computer_checkpoint = .{ .computer = @fromBackingInt(1), .checkpoint = @fromBackingInt(2), .parent = null, .taken = true, .label = try api.Label.init("before"), .trigger = .asked } }, .line = "{\"computer_id\":1,\"checkpoint\":2,\"parent\":null,\"taken\":true,\"label\":\"before\",\"trigger\":\"asked\"}" },
        // An import's line names where it went and how it ended; its computer files it.
        .{ .event = .{ .files_imported = .{ .computer = @fromBackingInt(1), .op = @fromBackingInt(6), .spec = .{ .source = try api.Path.init("/Users/me/app"), .dest = try api.GuestPath.init("app"), .include_ignored = false, .include_env = false, .https_remotes = true }, .outcome = .{ .failed = .destination_exists }, .summary = null } }, .line = "{\"computer_id\":1,\"op\":6,\"spec\":{\"source\":\"/Users/me/app\",\"dest\":\"app\",\"include_ignored\":false,\"include_env\":false,\"https_remotes\":true},\"outcome\":{\"kind\":\"failed\",\"data\":\"destination_exists\"},\"summary\":null}" },
    };
    for (&cases) |*c| {
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        var jw: json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try writeEventFields(&jw, &c.event, null);
        try jw.endObject();
        try testing.expectEqualStrings(c.line, aw.written());
    }
}
