//! The real values of secrets (`secret-values-v2`): in the engine's memory while it runs, and in
//! the Keychain across restarts, never anywhere else.
//!
//! A value arrives only on the host's `secrets.add` call. The server takes it out of the call
//! before the core sees the call, the runtime writes its Keychain item before the call's slot is
//! flushed, and the vault keeps it once the core has accepted the secret. It is never in the
//! core's state, an event, the log, a saved state, the record, a receipt or an export.
//!
//! The vault holds three kinds of value, each searched for in every text the engine writes or
//! hands out:
//!
//! - `live`: the value of a secret the state holds, handed to the driver for its computers;
//! - `tombstone`: the value of a secret deleted since, never handed out again, still taken out
//!   of what the engine writes until it is erased, once you say the secret is revoked;
//! - `orphan`: a value the Keychain gave back at start with no secret of the state to own it: of
//!   a lost history, of an add that did not finish, or that is not the value its secret was
//!   added with (`DigestCheck`). Searched for, never handed out.
//!
//! Every entry is wiped when the engine stops, and every buffer a value passed through is wiped
//! after use.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");

const api = engine.api;
const limits = engine.core.limits;
const keychain = io.keychain;

pub const Kind = enum { live, tombstone, orphan };

pub const Entry = struct {
    used: bool,
    kind: Kind,
    /// The secret whose value it is; for an orphan, no secret of the state (`orphan_id`).
    id: api.SecretId,
    len: u16,
    bytes: [api.SecretValue.capacity]u8,
    /// The forms of the value the vault looks for, made once when the value is kept: a text is
    /// read for them without encoding every value again for each text. Written only while the
    /// entry is used, and wiped with the value.
    forms: Forms,
};

/// The secret an orphan's placeholder names: none, as no secret is numbered 0.
const orphan_id: api.SecretId = @fromBackingInt(0);

/// Fixed-size zero-heap-allocation Wu-Manber 2-byte shift prefilter over active deduplicated
/// forms (`len >= 4`), plus a 256-bit first-byte bitmap for short forms (`1 <= len < 4`).
/// Wiped with `std.crypto.secureZero` on every vault mutation and `deinit`.
const Prefilter = struct {
    const hash_size: usize = 4096;
    const hash_mask: u16 = hash_size - 1;
    const max_long: usize = 1024;
    const max_short: usize = 128;
    const none: u16 = std.math.maxInt(u16);

    shift: [hash_size]u8 = @splat(0),
    bucket_head: [hash_size]u16 = @splat(none),
    form_entry: [max_long]u16 = @splat(0),
    form_slot: [max_long]u8 = @splat(0),
    form_next: [max_long]u16 = @splat(none),
    short_first: [4]u64 = @splat(0),
    short_entry: [max_short]u16 = @splat(0),
    short_slot: [max_short]u8 = @splat(0),
    long_len: u16 = 0,
    short_len: u16 = 0,
    min_len: u8 = 0,
    indexed_entries: usize = 0,
    overflow: bool = false,

    inline fn hash2(b0: u8, b1: u8) u16 {
        return (((@as(u16, b0) << 5) ^ @as(u16, b1)) ^ (@as(u16, b0) >> 3)) & hash_mask;
    }

    fn wipe(pf: *Prefilter) void {
        std.crypto.secureZero(u8, std.mem.asBytes(pf));
    }

    fn rebuild(pf: *Prefilter, entries: []const *Entry) void {
        pf.wipe();
        @memset(&pf.bucket_head, none);
        @memset(&pf.form_next, none);

        var min_len: usize = 255;
        var used_count: usize = 0;

        for (entries, 0..) |e, ei| {
            if (!e.used) continue;
            if (e.len == 0) {
                e.forms.indexed = true;
                continue;
            }
            if (ei > std.math.maxInt(u16)) {
                pf.overflow = true;
                continue;
            }
            used_count += 1;
            const entry_idx: u16 = @intCast(ei);
            const non_redundant = e.forms.searchSlots();
            for (non_redundant.slots[0..non_redundant.len]) |slot| {
                const form = e.forms.sliceAt(slot);
                if (form.len == 0) continue;
                if (form.len < 4) {
                    if (pf.hasShort(entries, form)) continue;
                    if (pf.short_len >= max_short) {
                        pf.overflow = true;
                        continue;
                    }
                    const idx = pf.short_len;
                    pf.short_entry[idx] = entry_idx;
                    pf.short_slot[idx] = slot;
                    pf.short_len += 1;
                    const fb = form[0];
                    pf.short_first[fb >> 6] |= @as(u64, 1) << @intCast(fb & 63);
                } else {
                    if (pf.hasLong(entries, form)) continue;
                    if (pf.long_len >= max_long) {
                        pf.overflow = true;
                        continue;
                    }
                    const idx = pf.long_len;
                    pf.form_entry[idx] = entry_idx;
                    pf.form_slot[idx] = slot;
                    pf.long_len += 1;
                    if (form.len < min_len) min_len = form.len;
                }
            }
            e.forms.indexed = true;
        }

        pf.indexed_entries = used_count;
        if (pf.overflow or pf.long_len == 0) return;

        const m: usize = min_len;
        pf.min_len = @intCast(m);
        @memset(&pf.shift, @intCast(m - 1));

        for (0..pf.long_len) |fi| {
            const form = entries[pf.form_entry[fi]].forms.sliceAt(pf.form_slot[fi]);
            const prefix = form[0..m];
            var j: usize = 0;
            while (j + 1 < m) : (j += 1) {
                const h = hash2(prefix[j], prefix[j + 1]);
                const dist: u8 = @intCast((m - 2) - j);
                if (dist < pf.shift[h]) pf.shift[h] = dist;
            }
            const bh = hash2(prefix[m - 2], prefix[m - 1]);
            pf.form_next[fi] = pf.bucket_head[bh];
            pf.bucket_head[bh] = @intCast(fi);
        }
    }

    fn hasLong(pf: *const Prefilter, entries: []const *Entry, form: []const u8) bool {
        for (0..pf.long_len) |i| {
            const existing = entries[pf.form_entry[i]].forms.sliceAt(pf.form_slot[i]);
            if (std.mem.eql(u8, existing, form)) return true;
        }
        return false;
    }

    fn hasShort(pf: *const Prefilter, entries: []const *Entry, form: []const u8) bool {
        for (0..pf.short_len) |i| {
            const existing = entries[pf.short_entry[i]].forms.sliceAt(pf.short_slot[i]);
            if (std.mem.eql(u8, existing, form)) return true;
        }
        return false;
    }

    /// Where the first form of four bytes or more starts in `text`, from `from` on and before
    /// `until`.
    fn firstLong(pf: *const Prefilter, entries: []const *Entry, text: []const u8, from: usize, until: usize) ?usize {
        if (pf.long_len == 0) return null;
        const m: usize = pf.min_len;
        var pos: usize = from + m - 1;
        while (pos < text.len and pos + 1 - m < until) {
            const h = hash2(text[pos - 1], text[pos]);
            const sh = pf.shift[h];
            if (sh > 0) {
                pos += sh;
                continue;
            }
            const start = pos + 1 - m;
            var cur = pf.bucket_head[h];
            while (cur != none) : (cur = pf.form_next[cur]) {
                const form = entries[pf.form_entry[cur]].forms.sliceAt(pf.form_slot[cur]);
                if (std.mem.startsWith(u8, text[start..], form)) return start;
            }
            pos += 1;
        }
        return null;
    }

    /// `firstLong`, of the forms shorter than that.
    fn firstShort(pf: *const Prefilter, entries: []const *Entry, text: []const u8, from: usize, until: usize) ?usize {
        if (pf.short_len == 0) return null;
        for (text[from..until], from..) |b, i| {
            if ((pf.short_first[b >> 6] & (@as(u64, 1) << @intCast(b & 63))) == 0) continue;
            for (0..pf.short_len) |si| {
                const form = entries[pf.short_entry[si]].forms.sliceAt(pf.short_slot[si]);
                if (std.mem.startsWith(u8, text[i..], form)) return i;
            }
        }
        return null;
    }

    fn appearsIn(pf: *const Prefilter, entries: []const *Entry, text: []const u8) bool {
        if (pf.long_len > 0 and text.len >= pf.min_len) {
            const m: usize = pf.min_len;
            var pos: usize = m - 1;
            while (pos < text.len) {
                const h = hash2(text[pos - 1], text[pos]);
                const sh = pf.shift[h];
                if (sh > 0) {
                    pos += sh;
                    continue;
                }
                const start = pos + 1 - m;
                var cur = pf.bucket_head[h];
                while (cur != none) {
                    const form = entries[pf.form_entry[cur]].forms.sliceAt(pf.form_slot[cur]);
                    if (start + form.len <= text.len and std.mem.eql(u8, text[start..][0..form.len], form)) {
                        return true;
                    }
                    cur = pf.form_next[cur];
                }
                pos += 1;
            }
        }
        if (pf.short_len > 0) {
            for (text, 0..) |b, i| {
                if ((pf.short_first[b >> 6] & (@as(u64, 1) << @intCast(b & 63))) == 0) continue;
                for (0..pf.short_len) |si| {
                    const form = entries[pf.short_entry[si]].forms.sliceAt(pf.short_slot[si]);
                    if (i + form.len <= text.len and std.mem.eql(u8, text[i..][0..form.len], form)) {
                        return true;
                    }
                }
            }
        }
        return false;
    }
};

pub const Vault = struct {
    gpa: std.mem.Allocator,
    /// Fixed backing slab for the vault's first `limits.secrets` entries, allocated once so
    /// `value` slices into them never move.
    base: []Entry,
    /// True when the vault allocated `base` itself and frees it on `deinit`.
    owns_base: bool = true,
    /// Every entry, each allocated once and never moved: `value` hands out slices into them.
    /// `entries.items[0..base.len]` point into `base`; any beyond were added by `reserve`.
    entries: std.ArrayList(*Entry),
    /// Fixed-size zero-alloc Wu-Manber prefilter over active forms; wiped with `secureZero`.
    pf: Prefilter = .{},
    /// How many values were ever kept. Text searched when it was the same as now was searched
    /// for every value kept now.
    values_kept: u64 = 0,

    /// Allocates and zeroes a reusable base slab of `limits.secrets` entries.
    pub fn allocBase(gpa: std.mem.Allocator) error{OutOfMemory}![]Entry {
        const base = try gpa.alloc(Entry, limits.secrets);
        @memset(std.mem.sliceAsBytes(base), 0xAA);
        for (base) |*e| {
            e.used = false;
            e.len = 0;
            std.crypto.secureZero(u8, &e.bytes);
        }
        return base;
    }

    /// A vault with room for a value of each secret the state can hold.
    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Vault {
        return initWithBase(gpa, null);
    }

    /// Like `init`, optionally reusing a caller-owned `base` slab of length `limits.secrets`.
    /// `allocBase` and `wipe` poison `kind`, `id`, and `forms` with `0xAA` and zero `bytes`, so
    /// reused entries start with the same uninitialized metadata pattern as fresh safe-mode memory.
    pub fn initWithBase(gpa: std.mem.Allocator, base_opt: ?[]Entry) error{OutOfMemory}!Vault {
        const owns_base = base_opt == null;
        const base = if (base_opt) |b| b else try allocBase(gpa);
        errdefer if (owns_base) gpa.free(base);
        std.debug.assert(base.len == limits.secrets);
        var entries: std.ArrayList(*Entry) = .empty;
        errdefer entries.deinit(gpa);
        try entries.ensureTotalCapacity(gpa, base.len);
        for (base) |*e| {
            std.debug.assert(!e.used);
            entries.appendAssumeCapacity(e);
        }
        return .{ .gpa = gpa, .base = base, .owns_base = owns_base, .entries = entries };
    }

    fn addEntry(self: *Vault) error{OutOfMemory}!void {
        try self.entries.ensureUnusedCapacity(self.gpa, 1);
        const e = try self.gpa.create(Entry);
        e.used = false;
        e.len = 0;
        std.crypto.secureZero(u8, &e.bytes);
        self.entries.appendAssumeCapacity(e);
    }

    pub fn deinit(self: *Vault) void {
        self.pf.wipe();
        for (self.entries.items, 0..) |e, i| {
            if (e.used) wipe(e);
            if (i >= self.base.len) self.gpa.destroy(e);
        }
        self.entries.deinit(self.gpa);
        if (self.owns_base) self.gpa.free(self.base);
    }

    fn wipe(e: *Entry) void {
        if (e.used) e.forms.wipe();
        std.crypto.secureZero(u8, &e.bytes);
        @memset(std.mem.asBytes(&e.kind), 0xAA);
        @memset(std.mem.asBytes(&e.id), 0xAA);
        @memset(std.mem.asBytes(&e.forms), 0xAA);
        e.len = 0;
        e.used = false;
    }

    fn rebuildIndex(self: *Vault) void {
        self.pf.rebuild(self.entries.items);
    }

    fn indexFresh(self: *const Vault) bool {
        if (self.pf.overflow) return false;
        var used: usize = 0;
        for (self.entries.items) |e| {
            if (!e.used or e.len == 0) continue;
            if (!e.forms.indexed) return false;
            used += 1;
        }
        return used == self.pf.indexed_entries;
    }

    /// Makes sure one more value can be kept without allocating: called before an input that
    /// may add a secret is applied, so that once it is durable its value always has a place.
    pub fn reserve(self: *Vault) error{OutOfMemory}!void {
        for (self.entries.items) |e| if (!e.used) return;
        try self.addEntry();
    }

    /// Frees the entries past the vault's first `limits.secrets` that hold no value: a room
    /// `reserve` made for an add that did not happen. It allocates nothing.
    pub fn trim(self: *Vault) void {
        var trimmed = false;
        var i = self.entries.items.len;
        while (i > self.base.len) {
            i -= 1;
            const e = self.entries.items[i];
            if (e.used) continue;
            _ = self.entries.swapRemove(i);
            self.gpa.destroy(e);
            trimmed = true;
        }
        if (trimmed) self.rebuildIndex();
    }

    fn free(self: *Vault) ?*Entry {
        for (self.entries.items) |e| if (!e.used) return e;
        return null;
    }

    fn find(self: *const Vault, id: api.SecretId) ?*Entry {
        for (self.entries.items) |e| {
            if (!e.used or e.id != id) continue;
            switch (e.kind) {
                .live => return e,
                .tombstone, .orphan => {},
            }
        }
        return null;
    }

    pub fn has(self: *const Vault, id: api.SecretId) bool {
        return self.find(id) != null;
    }

    fn keep(self: *Vault, kind: Kind, id: api.SecretId, bytes: []const u8) error{ Full, TooLong }!void {
        if (bytes.len > api.SecretValue.capacity) return error.TooLong;
        const e = self.free() orelse return error.Full;
        e.used = true;
        e.kind = kind;
        e.id = id;
        @memcpy(e.bytes[0..bytes.len], bytes);
        e.len = @intCast(bytes.len);
        e.forms.fill(e.bytes[0..bytes.len]);
        self.values_kept += 1;
        self.rebuildIndex();
    }

    /// Keeps `value` as the live value of `id`. A value already kept for `id` stays: a repeated
    /// `secrets.add` does nothing twice. The vault holds at most `limits.secrets` live values.
    pub fn put(self: *Vault, id: api.SecretId, bytes: []const u8) error{ Full, TooLong }!void {
        if (self.find(id) != null) return;
        if (self.count() >= limits.secrets) return error.Full;
        return self.keep(.live, id, bytes);
    }

    /// Keeps `value` to search for only: a tombstone of `id`, or an orphan when `id` is null.
    /// A value already searched for is kept once.
    pub fn putSearched(self: *Vault, id: ?api.SecretId, bytes: []const u8) error{ OutOfMemory, TooLong }!void {
        if (bytes.len > api.SecretValue.capacity) return error.TooLong;
        if (bytes.len == 0) return;
        for (self.entries.items) |e| {
            if (e.used and std.mem.eql(u8, e.bytes[0..e.len], bytes)) return;
        }
        try self.reserve();
        self.keep(if (id == null) .orphan else .tombstone, id orelse orphan_id, bytes) catch |err| switch (err) {
            error.Full => return error.OutOfMemory,
            error.TooLong => return error.TooLong,
        };
    }

    /// The secret `id` was deleted: its value is never handed out again, and stays searched for
    /// as a tombstone until it is erased (`secret-values-v2`).
    /// A value another entry already holds is searched for once: the tombstone is not kept twice,
    /// so a value added and deleted again and again holds one entry.
    /// Returns the value of the tombstone made, valid until it is erased: null when `id` had no
    /// live value, or when another entry already searches for it.
    pub fn bury(self: *Vault, id: api.SecretId) ?[]const u8 {
        const e = self.find(id) orelse return null;
        for (self.entries.items) |other| {
            if (other == e or !other.used) continue;
            if (std.mem.eql(u8, other.bytes[0..other.len], e.bytes[0..e.len])) {
                wipe(e);
                self.rebuildIndex();
                return null;
            }
        }
        e.kind = .tombstone;
        self.rebuildIndex();
        return e.bytes[0..e.len];
    }

    /// Wipes every value kept for `id`, live or a tombstone.
    pub fn remove(self: *Vault, id: api.SecretId) void {
        self.forget(id, true);
    }

    /// Wipes the tombstone of `id`: you said its secret is revoked, so the value is no longer
    /// searched for. A live value is never erased this way.
    pub fn erase(self: *Vault, id: api.SecretId) void {
        self.forget(id, false);
    }

    fn forget(self: *Vault, id: api.SecretId, live_too: bool) void {
        var changed = false;
        for (self.entries.items) |e| {
            if (!e.used or e.id != id) continue;
            const goes = switch (e.kind) {
                .tombstone => true,
                .live => live_too,
                .orphan => false,
            };
            if (!goes) continue;
            wipe(e);
            changed = true;
        }
        if (changed) self.rebuildIndex();
    }

    /// The live value kept for `id`, for the driver that hands it to a computer's boundary.
    /// Valid until the secret is deleted.
    pub fn value(self: *const Vault, id: api.SecretId) ?[]const u8 {
        const e = self.find(id) orelse return null;
        return e.bytes[0..e.len];
    }

    /// The live values held.
    pub fn count(self: *const Vault) usize {
        var n: usize = 0;
        for (self.entries.items) |e| {
            if (!e.used) continue;
            switch (e.kind) {
                .live => n += 1,
                .tombstone, .orphan => {},
            }
        }
        return n;
    }

    /// Every value searched for: live, tombstones and orphans.
    pub fn searched(self: *const Vault) usize {
        var n: usize = 0;
        for (self.entries.items) |e| n += @intFromBool(e.used);
        return n;
    }

    /// Whether no live, tombstone, or orphan values are currently searched for.
    pub fn isEmpty(self: *const Vault) bool {
        return self.searched() == 0;
    }

    /// Whether every secret of `secrets` has its live value here (`VaultGate`). While one has
    /// none, the engine cannot tell what to take out of text from a computer.
    pub fn completeFor(self: *const Vault, secrets: []const api.SecretRow) bool {
        for (secrets) |*s| if (!self.has(s.id)) return false;
        return true;
    }

    /// Whether any value searched for appears in `text`: as it is, as JSON writes it inside a
    /// string, or in base64, standard or URL-safe, padded or not.
    pub fn appearsIn(self: *const Vault, text: []const u8) bool {
        if (text.len == 0) return false;
        if (self.indexFresh()) {
            if (self.pf.indexed_entries == 0) return false;
            return self.pf.appearsIn(self.entries.items, text);
        }
        for (self.entries.items) |e| {
            if (!e.used or e.len == 0) continue;
            if (e.forms.foundIn(text)) return true;
        }
        return false;
    }

    /// The value searched for that starts first in `text`, from `from` on, and the longest of those
    /// that start there. It reads no further than it must: going on from one to the next reads a
    /// text once.
    pub fn firstIn(self: *const Vault, text: []const u8, from: usize) ?recorder.search.Found {
        if (self.indexFresh()) {
            var at = from;
            var width: usize = 256;
            while (at < text.len) : (width *|= 2) {
                const until = @min(text.len, at +| width);
                const long = self.pf.firstLong(self.entries.items, text, at, until);
                const short = self.pf.firstShort(self.entries.items, text, at, until);
                if (long) |l| return self.foundAt(text, if (short) |s| @min(l, s) else l);
                if (short) |s| return self.foundAt(text, s);
                at = until;
            }
            return null;
        }
        var at = from;
        var width: usize = 256;
        while (at < text.len) : (width *|= 2) {
            // Where the next one has to start to be the first.
            var until = @min(text.len, at +| width);
            const last = until;
            for (self.entries.items) |e| {
                if (!e.used or e.len == 0) continue;
                for (e.forms.slices()) |form| {
                    if (form.len == 0) continue;
                    const end = @min(text.len, until + form.len - 1);
                    until = std.mem.indexOfPos(u8, text[0..end], at, form) orelse continue;
                }
            }
            if (until < last) return self.foundAt(text, until);
            at = until;
        }
        return null;
    }

    fn foundAt(self: *const Vault, text: []const u8, start: usize) recorder.search.Found {
        var end = start;
        var id = orphan_id;
        for (self.entries.items) |e| {
            if (!e.used or e.len == 0) continue;
            for (e.forms.slices()) |form| {
                if (start + form.len <= end or !std.mem.startsWith(u8, text[start..], form)) continue;
                end = start + form.len;
                id = e.id;
            }
        }
        return .{ .start = start, .end = end, .place = api.placeholder(id) };
    }

    /// A copy of `text` with every byte that a form of a value covers replaced. Matches that
    /// overlap, one starting inside another, make one run, replaced by one placeholder: that of
    /// the secret whose match in the run is longest, the first of them on a tie. Matches that
    /// only touch stay two. So no byte of a value is ever left, even of one that starts inside
    /// another's match, and a placeholder already written is never searched again.
    pub fn redact(self: *const Vault, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
        if (text.len == 0 or !self.appearsIn(text)) return gpa.dupe(u8, text);

        // Borrow matching deduplicated forms directly from `self.entries` (zero secret dupes).
        var present: std.ArrayList(BorrowedForm) = .empty;
        defer present.deinit(gpa);
        var intervals: std.ArrayList(Interval) = .empty;
        defer intervals.deinit(gpa);
        var pi_heap: std.ArrayList(u16) = .empty;
        defer {
            if (pi_heap.items.len > 0) std.crypto.secureZero(u8, std.mem.sliceAsBytes(pi_heap.items));
            pi_heap.deinit(gpa);
        }
        var pi_stack: [512]u16 = undefined;
        defer std.crypto.secureZero(u8, std.mem.sliceAsBytes(&pi_stack));

        var ord: usize = 0;
        for (self.entries.items) |e| {
            if (!e.used or e.len == 0) continue;
            for (e.forms.slices()) |form| {
                const my_ord = ord;
                ord += 1;
                if (form.len == 0 or form.len > text.len) continue;
                const first_pos = std.mem.indexOf(u8, text, form) orelse continue;
                const dup = for (present.items) |p| {
                    if (std.mem.eql(u8, p.form, form)) break true;
                } else false;
                if (dup) continue;
                try present.append(gpa, .{ .form = form, .id = e.id, .ord = my_ord });
                try collectMatchesKmp(gpa, text, first_pos, form, e.id, my_ord, &pi_stack, &pi_heap, &intervals);
            }
        }

        if (intervals.items.len == 0) return gpa.dupe(u8, text);

        std.mem.sort(Interval, intervals.items, {}, Interval.lessThan);

        // Coalesce strictly overlapping intervals (`next.start < cur.end`); touching ones stay two.
        var merged_len: usize = 0;
        for (intervals.items) |iv| {
            if (merged_len > 0 and iv.start < intervals.items[merged_len - 1].end) {
                const cur = &intervals.items[merged_len - 1];
                if (iv.end > cur.end) cur.end = iv.end;
                if (iv.beats(cur)) {
                    cur.best_len = iv.best_len;
                    cur.best_start = iv.best_start;
                    cur.best_ord = iv.best_ord;
                    cur.best_id = iv.best_id;
                }
            } else {
                intervals.items[merged_len] = iv;
                merged_len += 1;
            }
        }
        const merged = intervals.items[0..merged_len];

        // Compute final length once, then allocate and copy in one pass (no reallocation).
        var size: usize = text.len;
        for (merged) |iv| {
            size = size - (iv.end - iv.start) + api.placeholder(iv.best_id).slice().len;
        }
        const out = try gpa.alloc(u8, size);
        var o: usize = 0;
        var pos: usize = 0;
        for (merged) |iv| {
            const plain_len = iv.start - pos;
            if (plain_len > 0) {
                @memcpy(out[o..][0..plain_len], text[pos..iv.start]);
                o += plain_len;
            }
            const ph = api.placeholder(iv.best_id);
            const bytes = ph.slice();
            @memcpy(out[o..][0..bytes.len], bytes);
            o += bytes.len;
            pos = iv.end;
        }
        const tail_len = text.len - pos;
        if (tail_len > 0) {
            @memcpy(out[o..][0..tail_len], text[pos..]);
            o += tail_len;
        }
        std.debug.assert(o == size);
        return out;
    }
};

const BorrowedForm = struct { form: []const u8, id: api.SecretId, ord: usize };

const Interval = struct {
    start: usize,
    end: usize,
    best_len: usize,
    best_start: usize,
    best_ord: usize,
    best_id: api.SecretId,

    fn lessThan(_: void, a: Interval, b: Interval) bool {
        if (a.start != b.start) return a.start < b.start;
        if (a.end != b.end) return a.end < b.end;
        return a.best_ord < b.best_ord;
    }

    fn beats(a: Interval, b: *const Interval) bool {
        if (a.best_len != b.best_len) return a.best_len > b.best_len;
        if (a.best_start != b.best_start) return a.best_start < b.best_start;
        return a.best_ord < b.best_ord;
    }
};

/// Finds every occurrence of `pattern` in `text[first_pos..]` in linear O(|text| + |pattern|)
/// time via KMP, merging strictly overlapping occurrences of this pattern on the fly so even
/// degenerate inputs (64 KiB of one repeated byte) emit a single interval.
fn collectMatchesKmp(
    gpa: std.mem.Allocator,
    text: []const u8,
    first_pos: usize,
    pattern: []const u8,
    id: api.SecretId,
    ord: usize,
    pi_stack: *[512]u16,
    pi_heap: *std.ArrayList(u16),
    out: *std.ArrayList(Interval),
) error{OutOfMemory}!void {
    const m = pattern.len;
    if (m == 1) {
        const needle = pattern[0];
        var i = first_pos;
        while (std.mem.indexOfScalarPos(u8, text, i, needle)) |at| {
            try out.append(gpa, .{
                .start = at,
                .end = at + 1,
                .best_len = 1,
                .best_start = at,
                .best_ord = ord,
                .best_id = id,
            });
            i = at + 1;
        }
        return;
    }

    const pi: []u16 = if (m <= pi_stack.len) pi_stack[0..m] else blk: {
        try pi_heap.resize(gpa, m);
        break :blk pi_heap.items[0..m];
    };
    pi[0] = 0;
    var k: usize = 0;
    for (1..m) |i| {
        while (k > 0 and pattern[k] != pattern[i]) k = pi[k - 1];
        if (pattern[k] == pattern[i]) k += 1;
        pi[i] = @intCast(k);
    }

    var cur: ?Interval = null;
    var q: usize = 0;
    var i: usize = first_pos;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        while (q > 0 and pattern[q] != c) q = pi[q - 1];
        if (pattern[q] == c) q += 1;
        if (q == m) {
            const start = i + 1 - m;
            const end = i + 1;
            if (cur) |*c_iv| {
                if (start < c_iv.end) {
                    c_iv.end = end;
                } else {
                    try out.append(gpa, c_iv.*);
                    c_iv.* = .{
                        .start = start,
                        .end = end,
                        .best_len = m,
                        .best_start = start,
                        .best_ord = ord,
                        .best_id = id,
                    };
                }
            } else {
                cur = .{
                    .start = start,
                    .end = end,
                    .best_len = m,
                    .best_start = start,
                    .best_ord = ord,
                    .best_id = id,
                };
            }
            q = pi[q - 1];
        }
    }
    if (cur) |c_iv| try out.append(gpa, c_iv);
}

// ---------------------------------------------------------------------------------------------
// Keychain items
// ---------------------------------------------------------------------------------------------

/// What a Keychain item of Ravine's holds: a version byte, the kind, `itemDigest` of its account
/// and value, then the value.
pub const ItemKind = enum { live, tombstone };
const item_version: u8 = 2;
const item_head = 2 + 32;
pub const item_max = item_head + api.SecretValue.capacity;

pub fn encodeItem(buf: *[item_max]u8, kind: ItemKind, digest: *const [32]u8, v: []const u8) []const u8 {
    buf[0] = item_version;
    buf[1] = switch (kind) {
        .live => 1,
        .tombstone => 2,
    };
    buf[2..item_head].* = digest.*;
    @memcpy(buf[item_head..][0..v.len], v);
    return buf[0 .. item_head + v.len];
}

pub const Item = struct { kind: ItemKind, digest: [32]u8, value: []const u8 };

/// The digest an item holds: `api.secretValueDigest`, with the data directory's seal key, of
/// the item's account and its value. A value moved to another account, of another secret or
/// another history, no longer matches (`DigestCheck`).
pub fn itemDigest(seal_key: *const [32]u8, account: []const u8, v: []const u8) [32]u8 {
    var buf: [keychain.account_max + 1 + api.SecretValue.capacity]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    @memcpy(buf[0..account.len], account);
    buf[account.len] = 0;
    @memcpy(buf[account.len + 1 ..][0..v.len], v);
    return api.secretValueDigest(seal_key, buf[0 .. account.len + 1 + v.len]);
}

/// Whether `value` is the one the core recorded for its secret: the core keeps, beside each
/// secret, the digest `api.seal` made of the value `secrets.add` carried. An item whose value is
/// not that one, though its own digest holds, is never handed out as the secret's value.
pub fn coreRecorded(seal_key: *const [32]u8, core_digest: *const [32]u8, v: []const u8) bool {
    return std.crypto.timing_safe.eql([32]u8, core_digest.*, api.secretValueDigest(seal_key, v));
}

/// The account an item of `history` is set aside under, once it is known to belong to no
/// secret: named by a digest of its value, which no secret's account parses as, so it is
/// searched for at every start and never taken for a secret's.
pub fn asideAccount(buf: *[keychain.account_max]u8, history: u128, v: []const u8) []const u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(v, &h, .{});
    defer std.crypto.secureZero(u8, &h);
    return std.fmt.bufPrint(buf, "h{x:0>32}:q{x}", .{ history, h[0..16] }) catch |err| switch (err) {
        // Never: 1 + 32 + 2 + 32 bytes.
        error.NoSpaceLeft => @panic("an account name is longer than keychain.account_max"),
    };
}

/// The item `data` holds, or null when it is not one Ravine wrote.
pub fn decodeItem(data: []const u8) ?Item {
    if (data.len < item_head or data.len > item_max or data[0] != item_version) return null;
    const kind: ItemKind = switch (data[1]) {
        1 => .live,
        2 => .tombstone,
        else => return null,
    };
    return .{ .kind = kind, .digest = data[2..item_head].*, .value = data[item_head..] };
}

/// The account that names a secret's item: the history's 128-bit id and the secret's number, so
/// that no two histories ever share an item, even when both number a secret 1 (`KcUnique`).
pub fn accountOf(buf: *[keychain.account_max]u8, history: u128, id: api.SecretId) []const u8 {
    return std.fmt.bufPrint(buf, "h{x:0>32}:s{d}", .{ history, @backingInt(id) }) catch |err| switch (err) {
        // Never: 1 + 32 + 2 + 20 bytes at most.
        error.NoSpaceLeft => @panic("an account name is longer than keychain.account_max"),
    };
}

pub const Account = struct { history: u128, id: api.SecretId };

/// The history and secret an account names, or null when it is not one Ravine makes.
pub fn parseAccount(text: []const u8) ?Account {
    if (text.len < 1 + 32 + 3 or text[0] != 'h' or text[33] != ':' or text[34] != 's') return null;
    const history = std.fmt.parseInt(u128, text[1..33], 16) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => return null,
    };
    const id = std.fmt.parseInt(u64, text[35..], 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => return null,
    };
    if (id == 0) return null;
    return .{ .history = history, .id = @fromBackingInt(id) };
}

/// Every form of one value the vault looks for: as it is, as JSON writes it inside a string, and in
/// base64 (standard and URL-safe; unpadded variants are slices of the padded buffers). Wiped after use.
pub const Forms = struct {
    raw: []const u8,
    json_buf: [api.SecretValue.capacity * 6]u8,
    json_len: usize,
    /// Standard (index 0) and URL-safe (index 1) padded base64; unpadded forms are slices
    /// `b64_bufs[i][0..b64_unpadded_len]`, halving buffer storage.
    b64_bufs: [2][std.base64.standard.Encoder.calcSize(api.SecretValue.capacity)]u8,
    b64_lens: [2]usize,
    b64_unpadded_len: usize,
    /// True once `Vault.rebuildIndex` has indexed this entry into `Vault.pf`.
    indexed: bool,

    pub fn fill(f: *Forms, v: []const u8) void {
        f.raw = v;
        var w: std.Io.Writer = .fixed(&f.json_buf);
        std.json.Stringify.encodeJsonStringChars(v, .{}, &w) catch |err| switch (err) {
            // Never: a byte is at most six in JSON, `\u00XX`, and the buffer holds six for each.
            error.WriteFailed => @panic("a value's JSON form is longer than six bytes for each of its own"),
        };
        f.json_len = w.end;
        f.b64_lens[0] = std.base64.standard.Encoder.encode(&f.b64_bufs[0], v).len;
        f.b64_lens[1] = std.base64.url_safe.Encoder.encode(&f.b64_bufs[1], v).len;
        f.b64_unpadded_len = std.base64.standard_no_pad.Encoder.calcSize(v.len);
        f.indexed = false;
    }

    pub fn sliceAt(f: *const Forms, slot: u8) []const u8 {
        return switch (slot) {
            0 => f.raw,
            1 => f.json_buf[0..f.json_len],
            2 => f.b64_bufs[0][0..f.b64_lens[0]],
            3 => f.b64_bufs[0][0..f.b64_unpadded_len],
            4 => f.b64_bufs[1][0..f.b64_lens[1]],
            5 => f.b64_bufs[1][0..f.b64_unpadded_len],
            else => "",
        };
    }

    pub fn slices(f: *const Forms) [6][]const u8 {
        return .{
            f.raw,
            f.json_buf[0..f.json_len],
            f.b64_bufs[0][0..f.b64_lens[0]],
            f.b64_bufs[0][0..f.b64_unpadded_len],
            f.b64_bufs[1][0..f.b64_lens[1]],
            f.b64_bufs[1][0..f.b64_unpadded_len],
        };
    }

    /// Minimal non-redundant form slots for boolean presence search (`appearsIn`/`foundIn`):
    /// padded base64 always begins with its unpadded prefix, so checking unpadded is exact.
    fn searchSlots(f: *const Forms) struct { slots: [4]u8, len: usize } {
        var slots: [4]u8 = undefined;
        var n: usize = 0;
        if (f.raw.len > 0) {
            slots[n] = 0;
            n += 1;
        }
        const j = f.json_buf[0..f.json_len];
        if (j.len > 0 and !std.mem.eql(u8, j, f.raw)) {
            slots[n] = 1;
            n += 1;
        }
        const b0 = f.b64_bufs[0][0..f.b64_unpadded_len];
        if (b0.len > 0 and !std.mem.eql(u8, b0, f.raw) and !std.mem.eql(u8, b0, j)) {
            slots[n] = 3;
            n += 1;
        }
        const b1 = f.b64_bufs[1][0..f.b64_unpadded_len];
        if (b1.len > 0 and !std.mem.eql(u8, b1, b0) and !std.mem.eql(u8, b1, f.raw) and !std.mem.eql(u8, b1, j)) {
            slots[n] = 5;
            n += 1;
        }
        return .{ .slots = slots, .len = n };
    }

    /// Whether any form is in `text`. An empty value is in none.
    pub fn foundIn(f: *const Forms, text: []const u8) bool {
        const s = f.searchSlots();
        for (s.slots[0..s.len]) |slot| {
            const form = f.sliceAt(slot);
            if (form.len > 0 and std.mem.indexOf(u8, text, form) != null) return true;
        }
        return false;
    }

    /// Wipes what `fill` wrote, and only that: the rest of each buffer never held a byte of a
    /// value, and wiping all buffers whole would cost far more than the search it served.
    pub fn wipe(f: *Forms) void {
        std.crypto.secureZero(u8, f.json_buf[0..f.json_len]);
        for (&f.b64_bufs, f.b64_lens) |*buf, len| std.crypto.secureZero(u8, buf[0..len]);
        f.indexed = false;
    }
};

test "a value in base64 of every alphabet, padded or not, is found and redacted" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    const id: api.SecretId = @fromBackingInt(2);
    // 13 bytes: base64 pads them, and their base64 holds `+` and `/`, which the URL-safe alphabet
    // writes `-` and `_`. So the four forms differ, and a text that holds one unpadded holds no
    // other form: each is found by its own.
    const value = "\xfb\xefTOPSECRET?>";
    try v.put(id, value);
    const codecs = .{ std.base64.standard, std.base64.standard_no_pad, std.base64.url_safe, std.base64.url_safe_no_pad };
    var all: [4][32]u8 = undefined;
    var lens: [4]usize = undefined;
    inline for (codecs, 0..) |codec, i| lens[i] = codec.Encoder.encode(&all[i], value).len;
    for (0..4) |i| for (0..i) |j| try std.testing.expect(!std.mem.eql(u8, all[i][0..lens[i]], all[j][0..lens[j]]));
    try std.testing.expect(std.mem.indexOf(u8, all[2][0..lens[2]], all[1][0..lens[1]]) == null);
    try std.testing.expect(std.mem.indexOf(u8, all[0][0..lens[0]], all[3][0..lens[3]]) == null);
    inline for (codecs) |codec| {
        var buf: [64]u8 = undefined;
        const encoded = codec.Encoder.encode(&buf, value);
        var text_buf: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "https://x.test/cb?t={s}&n=1", .{encoded});
        try std.testing.expect(v.appearsIn(text));
        const r = try v.redact(std.testing.allocator, text);
        defer std.testing.allocator.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, encoded) == null);
        try std.testing.expect(std.mem.indexOf(u8, r, "ravine-secret-0000000000000002") != null);
    }
}

test "a value is kept once, found in its forms, redacted and wiped" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    const id: api.SecretId = @fromBackingInt(4);
    try v.put(id, "tok\"en-1");
    try v.put(id, "other");
    try std.testing.expectEqualStrings("tok\"en-1", v.value(id).?);
    try std.testing.expect(v.appearsIn("x tok\\\"en-1 y"));
    try std.testing.expect(v.appearsIn("dG9rImVuLTE="));
    try std.testing.expect(!v.appearsIn("nothing here"));
    const r = try v.redact(std.testing.allocator, "a tok\"en-1 b");
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("a ravine-secret-0000000000000004 b", r);
    v.remove(id);
    try std.testing.expect(v.value(id) == null);
    try std.testing.expectEqual(@as(usize, 0), v.count());
}

test "a value inside a longer one is never left in part" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    // The shorter value is kept first, so it is found first.
    try v.put(@fromBackingInt(1), "abc");
    try v.put(@fromBackingInt(2), "abcdef");
    const r = try v.redact(std.testing.allocator, "x abcdef y abc z");
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("x ravine-secret-0000000000000002 y ravine-secret-0000000000000001 z", r);
}

test "every form looked for is found and redacted whole, and a value is wiped when removed" {
    const gpa = std.testing.allocator;
    var v = try Vault.init(gpa);
    defer v.deinit();
    const id: api.SecretId = @fromBackingInt(7);
    try v.put(id, "pa\nss\"wd");
    // As it is; as JSON writes it, inside a request body; and in base64, alone or inside the
    // base64 of a longer text that it starts a multiple of three bytes into, as in a `Basic`
    // credential (the base64 of `user:password`) whose `user:` is three bytes. With a `user:` of
    // another length, the value's base64 is not in the credential's, and it is not found there.
    for ([_][]const u8{
        "raw pa\nss\"wd end",
        "{\"body\":\"pa\\nss\\\"wd\"}",
        "token cGEKc3Mid2Q= end",
        "Authorization: Basic YWI6cGEKc3Mid2Q=",
    }) |text| {
        try std.testing.expect(v.appearsIn(text));
        const r = try v.redact(gpa, text);
        defer gpa.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, "ravine-secret-0000000000000007") != null);
        try std.testing.expect(!v.appearsIn(r));
    }
    // The base64 of a value cased otherwise is another text.
    try std.testing.expect(!v.appearsIn("cGEKc3MiD2Q="));

    // Removed: every byte it was kept in is zero, and it is found nowhere.
    const e = v.find(id).?;
    v.remove(id);
    try std.testing.expect(std.mem.allEqual(u8, &e.bytes, 0));
    try std.testing.expectEqual(@as(u16, 0), e.len);
    try std.testing.expect(!v.appearsIn("raw pa\nss\"wd end"));
    // Kept again after its removal: the new value.
    try v.put(id, "second");
    try std.testing.expectEqualStrings("second", v.value(id).?);
}

test "an empty value is never looked for, and the longest value is found in every form" {
    const gpa = std.testing.allocator;
    var v = try Vault.init(gpa);
    defer v.deinit();
    try v.put(@fromBackingInt(1), "");
    try std.testing.expectEqualStrings("", v.value(@fromBackingInt(1)).?);
    try std.testing.expect(!v.appearsIn("anything at all"));
    const same = try v.redact(gpa, "anything at all");
    defer gpa.free(same);
    try std.testing.expectEqualStrings("anything at all", same);

    // The longest value, of bytes JSON writes six for each: its JSON form fills its buffer.
    const long: [api.SecretValue.capacity]u8 = @splat(0x01);
    try v.put(@fromBackingInt(2), &long);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.json.Stringify.encodeJsonStringChars(&long, .{}, &aw.writer);
    try std.testing.expectEqual(long.len * 6, aw.written().len);
    try std.testing.expect(v.appearsIn(aw.written()));
    const r = try v.redact(gpa, aw.written());
    defer gpa.free(r);
    try std.testing.expectEqualStrings("ravine-secret-0000000000000002", r);

    const too_long: [api.SecretValue.capacity + 1]u8 = @splat('a');
    try std.testing.expectError(error.TooLong, v.put(@fromBackingInt(3), &too_long));
    try std.testing.expect(!v.has(@fromBackingInt(3)));
}

test "a full vault refuses one more value, and a removed one makes room" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    for (0..limits.secrets) |i| try v.put(@fromBackingInt(i + 1), "v");
    try std.testing.expectError(error.Full, v.put(@fromBackingInt(limits.secrets + 1), "v"));
    // One kept already is no new value.
    try v.put(@fromBackingInt(1), "other");
    try std.testing.expectEqualStrings("v", v.value(@fromBackingInt(1)).?);
    // The last value kept, which every profile of the limits has.
    v.remove(@fromBackingInt(limits.secrets));
    try v.put(@fromBackingInt(limits.secrets + 1), "v");
    try std.testing.expectEqual(@as(usize, limits.secrets), v.count());
}

test "two values in one text, one in the other's forms, are both redacted" {
    const gpa = std.testing.allocator;
    var v = try Vault.init(gpa);
    defer v.deinit();
    try v.put(@fromBackingInt(1), "token");
    try v.put(@fromBackingInt(2), "dG9rZW4");
    // The second is the base64 of the first, unpadded: where it stands alone, both match it
    // whole, and the first secret's placeholder takes it, as on every tie.
    const r = try v.redact(gpa, "a token b dG9rZW4= c dG9rZW4 d");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("a ravine-secret-0000000000000001 b ravine-secret-0000000000000001 c ravine-secret-0000000000000001 d", r);
}

test "a value that starts inside another's match is redacted whole, with no byte of either left" {
    const gpa = std.testing.allocator;
    var v = try Vault.init(gpa);
    defer v.deinit();
    const Case = struct { values: []const []const u8, text: []const u8, want: []const u8 };
    for ([_]Case{
        // The second starts inside the first and runs past its end.
        .{ .values = &.{ "ab", "bcdefgh" }, .text = "x abcdefgh y", .want = "x ravine-secret-0000000000000002 y" },
        // A chain, each starting inside the one before: one run, named by its longest value.
        .{ .values = &.{ "ab", "bcd", "def" }, .text = "abcdef", .want = "ravine-secret-0000000000000002" },
        .{ .values = &.{ "abcd", "cdef", "efgh" }, .text = "abcdefgh!", .want = "ravine-secret-0000000000000001!" },
        // A value that overlaps itself.
        .{ .values = &.{"aa"}, .text = "aaa", .want = "ravine-secret-0000000000000001" },
    }) |case| {
        for (case.values, 1..) |value, i| try v.put(@fromBackingInt(i), value);
        defer for (1..case.values.len + 1) |i| v.remove(@fromBackingInt(i));
        const r = try v.redact(gpa, case.text);
        defer gpa.free(r);
        try std.testing.expectEqualStrings(case.want, r);
    }
}

test "every byte of every match is replaced, and no other byte" {
    const gpa = std.testing.allocator;
    var v = try Vault.init(gpa);
    defer v.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..3000) |_| {
        // Values and a text of `b` and `d` alone: a placeholder holds neither, and the other
        // forms of such a value start with `Y` or `Z`, which the text never holds.
        var values: [3][4]u8 = undefined;
        var lens: [3]usize = undefined;
        for (&values, &lens, 1..) |*value, *len, i| {
            len.* = r.intRangeAtMost(usize, 1, 4);
            for (value[0..len.*]) |*c| c.* = if (r.boolean()) 'b' else 'd';
            try v.put(@fromBackingInt(i), value[0..len.*]);
        }
        defer for (1..values.len + 1) |i| v.remove(@fromBackingInt(i));
        var text_buf: [24]u8 = undefined;
        const text = text_buf[0..r.uintAtMost(usize, text_buf.len)];
        for (text) |*c| c.* = if (r.boolean()) 'b' else 'd';
        var covered: [24]bool = @splat(false);
        for (values, lens) |value, len| {
            for (0..text.len) |at| {
                if (std.mem.startsWith(u8, text[at..], value[0..len])) @memset(covered[at..][0..len], true);
            }
        }
        const out = try v.redact(gpa, text);
        defer gpa.free(out);
        var kept: usize = 0;
        for (out) |c| kept += @intFromBool(c == 'b' or c == 'd');
        try std.testing.expectEqual(std.mem.count(bool, covered[0..text.len], &.{false}), kept);
    }
}

test "a deleted secret's value is never handed out again and is still searched for, until it is erased" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    const id: api.SecretId = @fromBackingInt(3);
    try v.put(id, "ghp_tombstoned_value");
    const rows = [_]api.SecretRow{.{ .id = id, .name = try api.SecretName.init("t"), .hosts = .{} }};
    try std.testing.expect(v.completeFor(&rows));
    try std.testing.expectEqualStrings("ghp_tombstoned_value", v.bury(id).?);
    try std.testing.expect(v.value(id) == null);
    try std.testing.expect(!v.has(id));
    try std.testing.expectEqual(@as(usize, 0), v.count());
    try std.testing.expect(v.appearsIn("sent ghp_tombstoned_value away"));
    // A state that still held the secret would find its value missing.
    try std.testing.expect(!v.completeFor(&rows));
    v.erase(id);
    try std.testing.expect(!v.appearsIn("sent ghp_tombstoned_value away"));
    try std.testing.expectEqual(@as(usize, 0), v.searched());
}

test "an orphan is searched for, named by no secret, kept once, and never erased by a secret's number" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    try v.putSearched(null, "of-a-lost-history");
    try v.putSearched(null, "of-a-lost-history");
    try std.testing.expectEqual(@as(usize, 1), v.searched());
    try std.testing.expectEqual(@as(usize, 0), v.count());
    const r = try v.redact(std.testing.allocator, "a of-a-lost-history b");
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("a ravine-secret-0000000000000000 b", r);
    v.erase(@fromBackingInt(0));
    v.remove(@fromBackingInt(0));
    try std.testing.expectEqual(@as(usize, 1), v.searched());
    // More values searched for than the state holds secrets: the vault grows.
    for (0..limits.secrets + 2) |i| {
        var buf: [16]u8 = undefined;
        try v.putSearched(@fromBackingInt(i + 1), try std.fmt.bufPrint(&buf, "tomb-{d}", .{i}));
    }
    try std.testing.expectEqual(@as(usize, limits.secrets + 3), v.searched());
    try v.reserve();
    try v.put(@fromBackingInt(99), "live");
    try std.testing.expectEqualStrings("live", v.value(@fromBackingInt(99)).?);
}

test "a Keychain item and its account read back as written, and anything else is not Ravine's" {
    var buf: [item_max]u8 = undefined;
    const digest: [32]u8 = @splat(7);
    const data = encodeItem(&buf, .tombstone, &digest, "the-value");
    const item = decodeItem(data).?;
    try std.testing.expectEqual(ItemKind.tombstone, item.kind);
    try std.testing.expectEqualStrings("the-value", item.value);
    try std.testing.expectEqualSlices(u8, &digest, &item.digest);
    try std.testing.expect(decodeItem(data[0..10]) == null);
    var bad = buf;
    bad[1] = 9;
    try std.testing.expect(decodeItem(bad[0..data.len]) == null);
    var acc_buf: [keychain.account_max]u8 = undefined;
    const acc = accountOf(&acc_buf, 0xabc, @fromBackingInt(12));
    try std.testing.expectEqualStrings("h00000000000000000000000000000abc:s12", acc);
    const parsed = parseAccount(acc).?;
    try std.testing.expectEqual(@as(u128, 0xabc), parsed.history);
    try std.testing.expectEqual(@as(u64, 12), @backingInt(parsed.id));
    for ([_][]const u8{ "", "h1:s1", "x00000000000000000000000000000abc:s12", "h00000000000000000000000000000abc:s0", "h00000000000000000000000000000abc:sx" }) |t| {
        try std.testing.expect(parseAccount(t) == null);
    }
}

test "a value added and deleted again and again is searched for in one entry" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    for (1..limits.secrets + 3) |i| {
        try v.reserve();
        try v.put(@fromBackingInt(i), "same-value-every-time");
        _ = v.bury(@fromBackingInt(i));
        v.trim();
    }
    try std.testing.expectEqual(@as(usize, 1), v.searched());
    try std.testing.expectEqual(@as(usize, limits.secrets), v.entries.items.len);
    try std.testing.expect(v.appearsIn("x same-value-every-time y"));
}

test "the first value in a text from any place is the one a plain reading finds, whatever the lengths of the values" {
    var prng: std.Random.DefaultPrng = .init(0xf1457);
    const r = prng.random();
    for (0..300) |_| {
        var v = try Vault.init(std.testing.allocator);
        defer v.deinit();
        var forms: [3]Forms = undefined;
        var values: [3][12]u8 = undefined;
        var lens: [3]usize = undefined;
        for (&values, &lens, &forms, 1..) |*value, *len, *f, id| {
            len.* = r.intRangeAtMost(usize, 1, value.len);
            for (value[0..len.*]) |*b| b.* = "ab\"\\"[r.uintLessThan(usize, 4)];
            try v.putSearched(@fromBackingInt(id), value[0..len.*]);
            f.fill(value[0..len.*]);
        }
        // Past the number of values the index holds, the text is read for each form.
        if (r.boolean()) v.pf.overflow = true;
        var text: [700]u8 = undefined;
        for (&text) |*b| b.* = if (r.uintLessThan(u8, 8) == 0) 'z' else "ab\"\\"[r.uintLessThan(usize, 4)];
        var from: usize = 0;
        while (from <= text.len) : (from += r.intRangeAtMost(usize, 1, 90)) {
            var start: ?usize = null;
            var end: usize = 0;
            for (from..text.len) |at| {
                for (&forms) |*f| for (f.slices()) |form| {
                    if (form.len > 0 and std.mem.startsWith(u8, text[at..], form)) end = @max(end, at + form.len);
                };
                if (end == 0) continue;
                start = at;
                break;
            }
            const got = v.firstIn(&text, from);
            try std.testing.expectEqual(start, if (got) |g| g.start else null);
            if (got) |g| try std.testing.expectEqual(end, g.end);
        }
    }
}
