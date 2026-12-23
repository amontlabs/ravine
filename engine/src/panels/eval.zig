//! Shows a panel (`spec.zig`) over the lines of a record, as they are read: each line is read
//! once, folded into the panel's widgets, and never kept. The same lines in the same order give
//! the same output, byte for byte, so the app and the `ravine` command show the same panel.
//!
//! The record writes one line for each fact the boundary read of a model call
//! (`helper/runner/managed_record.zig`): `{"kind":"model_call","id":1,"request":2,"side":"reply",
//! "fact":"tokens.output=12", …}`, with the connection's `id`, the call's `request` on it, and the
//! fact as `facts.zig` writes it. A line's fields are its own, by their path (`side`,
//! `source.outside`), and those of its fact, read from that text:
//!
//! - `tokens.output=12` is the field `tokens.output`, the number 12;
//! - `model_answered=claude-x` is the field `model_answered`, the string `claude-x`;
//! - `tool_call index=0 runs=provider kind=…` is `tool_call.index`, `tool_call.runs`, …; a word
//!   with no `=` belongs to the value before it, as a name with a space does.
//!
//! A value that reads as a number is a number, `true` and `false` are booleans, and any other is
//! a string. A field the line holds as its own is read before one of its fact.
//!
//! What a row is, the panel says (`rows`):
//!
//! - `lines`: each line of the record;
//! - `calls`: each model call, joined from its lines of kind `model_call` and `tool_call` (one
//!   connection's `id` and `request`, on one computer). A field of a call is the last value its
//!   lines gave it, as `facts.zig` says the record keeps a fact given twice. A fact a call gives
//!   several times (`tool_declared`, `tool_call`) is the one exception for
//!   `count_where`: the call holds a value of it when any of its lines gave it, and counts once,
//!   so a call that declares two tools the provider runs is one call that does. Its `kind` is
//!   `model_call`, its `host` is the one the
//!   connection's `host_reached` line names, and its `format` is the one a line of the call names,
//!   else the reading map's name the boundary's `request` line gave the call (`anthropic-messages`,
//!   `openai-responses`, `openai-chat`, `gemini`); these three are the call's own, and
//!   `count_where` counts a call once for them. Only a line with a `fact` opens a call: a `request`
//!   line, or a line of what the boundary did not read (`not_read`) or of a reply's header, joins
//!   the call when it is open and makes none, so a request whose map read nothing of it is no
//!   model call. A WebSocket carries several calls, numbered on from the request that opened it: a
//!   call with no `request` line takes the format of the last one before it on its connection.
//!   The `requests_max` routed requests used last are kept, so a call folded early
//!   and opened again by its later lines still has its format. A connection's `ended` line
//!   begins it: calls still open under its id are an earlier connection's, as when the helper
//!   starts again and numbers its connections from 1, and are folded first. At most
//!   `calls_open_max` calls are open at once: past that, the one written to longest ago is
//!   folded and its later lines, if any, make a call of their own, which the output counts
//!   (`calls_split`). The rest are folded at `finish`, in the order they began. A WebSocket is
//!   one request that carries many calls, one after another: what its program asks once the
//!   reply before told its counts, its end or its failure begins the next call, and is no split.
//!   That is how a record written before each of them had a number of its own is read.
//!
//! The host of a connection is kept from its `host_reached` line until the connection is
//! `closed`, for the calls whose lines come after. Of `conns_max` connections kept, the ones
//! that carry no call are forgotten first when another comes: closed, passed unread, refused,
//! or with no host; then the one whose line, or whose call's line, came longest ago. A connection
//! not kept whose first line already ends it (a refused datagram, a `closed` line whose opening
//! line was not read) takes no place: it gives its host to its calls under way, and pushes out no
//! open connection. A line that says a kept connection is open opens it again, as when the
//! helper starts again and numbers its connections from 1.
//!
//! A line that is not a JSON object with no member twice, or that is longer than `line_max`, is
//! counted as skipped and read no further. Nothing grows with what is read: every table has a
//! fixed size, and a table full past its groups, or with more groups than its limit shows, says so
//! (`truncated`) instead of growing. A sum or a ratio past f64's range is unknown: null.

const std = @import("std");
const spec = @import("spec.zig");
const writeObjectFields = @import("panels.zig").writeObjectFields;

const Panel = spec.Panel;
const Scalar = spec.Scalar;
const Str = spec.Str;
const Field = spec.Field;
const J = std.json.Value;
const Obj = std.json.ObjectMap;

/// The longest line read; a longer one is skipped.
pub const line_max = 64 << 10;
/// What parsing one line may take.
pub const scratch_size = 512 << 10;
pub const calls_open_max = 64;
pub const conns_max = 256;
/// Requests the boundary routed to a reading map, kept for the format and host of their calls.
pub const requests_max = 256;
/// Calls folded lately, kept to tell a call whose lines came after it was folded.
pub const folded_max = 256;
/// The fields of a fact's text, past its name.
const fact_pairs_max = 8;
/// What follows a text that was cut to what is kept of one, where it is shown.
const cut_sign = "\u{2026}";

/// What one value holds while rows are folded into it.
const Acc = struct {
    n: u64 = 0,
    sum: f64 = 0,
    den: f64 = 0,
    /// `sum` added at least one row.
    any: bool = false,
    /// Rows a lookup found nothing for.
    misses: u64 = 0,
    /// A product or the running sum went past f64's range: the value is unknown.
    lost: bool = false,
    last: Scalar = .null,
};

const Row = [spec.fields_max]Scalar;

/// The most values a widget holds: a summary's items or a table's columns.
const items_all = @max(spec.items_max, spec.columns_max);
/// For each widget's `count_where` value of a fact a call gives several times, whether a line of
/// one call gave its field the value.
const Hits = [spec.widgets_max][items_all]bool;

/// The facts a call gives several times, one line each: the fields of these are counted by
/// `count_where` when any line of the call holds the value, not only its last.
const repeated_facts = [_][]const u8{ "tool_declared.", "tool_call." };

const CallKey = struct {
    computer: Str = .{},
    id: i64 = 0,
    request: i64 = 0,

    fn eql(a: *const CallKey, b: *const CallKey) bool {
        return a.id == b.id and a.request == b.request and a.computer.eql(&b.computer);
    }
};

/// A request the boundary routed to a reading map: the call it begins, its format and its host.
const Routed = struct {
    key: CallKey,
    format: Scalar,
    host: Scalar,
    /// When its request line, or a line of its call, came last, to forget the oldest first.
    seen: u64,
};

/// The `request` of a folded call whose connection began again, or was followed by the next call
/// of its request: no line names it.
const request_gone = std.math.minInt(i64);

/// A call folded lately, and whether its reply had told how it ended.
const Folded = struct {
    key: CallKey,
    replied: bool,
};

/// Whether a fact of a reply is one its end tells: its counts, why it stopped, or its failure.
fn tellsEnd(fact_name: []const u8) bool {
    return std.mem.startsWith(u8, fact_name, "tokens.") or std.mem.eql(u8, fact_name, "stop") or std.mem.eql(u8, fact_name, "failure");
}

const Call = struct {
    key: CallKey,
    /// Its reply told how it ended: what the program asks next under the same key is another call.
    replied: bool,
    row: Row,
    hits: Hits,
    touched: u64,
    opened: u64,
};

const Conn = struct {
    computer: Str,
    id: i64,
    host: Scalar,
    /// The connection carries no call now: closed, passed unread, refused, or with no host.
    done: bool,
    /// When its line came last, to forget the oldest first.
    seen: u64,
};

/// Whether a connection's line says it carries no more calls: its `way` is one that ends it, or
/// it names no host.
fn connDone(way: ?[]const u8, host: Scalar) bool {
    if (way) |w| {
        for ([_][]const u8{ "closed", "passed", "refused" }) |end| {
            if (std.mem.eql(u8, w, end)) return true;
        }
    }
    return switch (host) {
        .str => |*s| s.len == 0,
        .null, .num, .bool => true,
    };
}

const Groups = struct {
    keys: [spec.groups_max]Scalar,
    accs: [spec.groups_max][spec.columns_max]Acc,
    n: u16,
    /// A row came for a group past `groups_max`, and was counted in none.
    overflow: bool,
};

const Ring = struct {
    rows: [spec.list_rows_max][spec.columns_max]Scalar,
    next: u16,
    n: u16,
    seen: u64,
};

const State = union(enum) {
    summary: [spec.items_max]Acc,
    table: Groups,
    list: Ring,
};

/// A fact's text, read into its name and its fields: indexes into the text.
///
/// A fact is `name=value`, whose value is the whole rest, or one of the shapes `facts.zig` writes
/// with several fields (`Shape`). Those write their free texts as they are, so a text can hold
/// what looks like a later field (`name=web_search name=evil`): a free text ends at the next
/// field's marker only when that marker comes once in the rest, and otherwise it and every field
/// after it are not read. Any other fact with a space gives no field.
const Fact = struct {
    text: []const u8 = "",
    name: []const u8 = "",
    pairs: [fact_pairs_max]Pair = undefined,
    n: u8 = 0,

    const Pair = struct { key: []const u8, from: usize, to: usize };

    /// What a field holds: digits, a word of `a-z` and `_`, or any text.
    const Kind = enum { digits, word, free };
    const Key = struct { key: []const u8, kind: Kind };
    /// A fact with several fields, in the order `facts.zig` writes them. Each may end in
    /// ` cut=true`.
    const Shape = struct { name: []const u8, keys: []const Key };
    const shapes = [_]Shape{
        .{ .name = "tool_declared", .keys = &.{
            .{ .key = "index", .kind = .digits }, .{ .key = "runs", .kind = .word },
            .{ .key = "kind", .kind = .free },    .{ .key = "name", .kind = .free },
        } },
        .{ .name = "tool_call", .keys = &.{
            .{ .key = "index", .kind = .digits }, .{ .key = "runs", .kind = .word },
            .{ .key = "kind", .kind = .free },    .{ .key = "id", .kind = .free },
            .{ .key = "name", .kind = .free },
        } },
        .{ .name = "program.tool_result", .keys = &.{
            .{ .key = "id", .kind = .free }, .{ .key = "bytes", .kind = .digits },
        } },
    };
    const cut_mark = " cut=true";

    fn holds(kind: Kind, v: []const u8) bool {
        switch (kind) {
            .free => return true,
            .digits => {
                if (v.len == 0) return false;
                for (v) |c| if (c < '0' or c > '9') return false;
                return true;
            },
            .word => {
                if (v.len == 0) return false;
                for (v) |c| if (!((c >= 'a' and c <= 'z') or c == '_')) return false;
                return true;
            },
        }
    }

    fn of(text: []const u8) Fact {
        var f: Fact = .{ .text = text };
        const name_end = std.mem.indexOfAny(u8, text, " =") orelse {
            f.name = text;
            return f;
        };
        f.name = text[0..name_end];
        switch (text[name_end]) {
            '=' => {
                f.pairs[0] = .{ .key = "", .from = name_end + 1, .to = text.len };
                f.n = 1;
                return f;
            },
            else => {},
        }
        for (&shapes) |*shape| {
            if (std.mem.eql(u8, f.name, shape.name)) {
                f.fields(shape, name_end + 1);
                return f;
            }
        }
        return f;
    }

    /// Reads the fields of `shape` from `start`, up to the first it cannot tell for sure.
    fn fields(f: *Fact, shape: *const Shape, start: usize) void {
        const text = f.text;
        var pos = start;
        var marker_buf: [24]u8 = undefined;
        for (shape.keys, 0..) |k, i| {
            if (!std.mem.startsWith(u8, text[pos..], k.key)) return;
            pos += k.key.len;
            if (pos >= text.len or text[pos] != '=') return;
            pos += 1;
            var to: usize = undefined;
            var next: usize = undefined;
            if (i + 1 == shape.keys.len) {
                to = text.len;
                if (std.mem.endsWith(u8, text[pos..], cut_mark)) to -= cut_mark.len;
                next = text.len;
            } else {
                const later = shape.keys[i + 1].key;
                const marker = std.fmt.bufPrint(&marker_buf, " {s}=", .{later}) catch return;
                switch (k.kind) {
                    // Neither holds a space: it ends at the first, where the next field begins,
                    // whatever the texts after it hold.
                    .digits, .word => {
                        to = std.mem.indexOfScalarPos(u8, text, pos, ' ') orelse return;
                        if (!std.mem.startsWith(u8, text[to..], marker)) return;
                    },
                    .free => {
                        to = std.mem.indexOfPos(u8, text, pos, marker) orelse return;
                        if (std.mem.indexOfPos(u8, text, to + 1, marker) != null) return;
                    },
                }
                next = to + 1;
            }
            if (!holds(k.kind, text[pos..to])) return;
            f.pairs[f.n] = .{ .key = k.key, .from = pos, .to = to };
            f.n += 1;
            pos = next;
        }
        if (f.n == shape.keys.len and f.pairs[f.n - 1].to + cut_mark.len == text.len) {
            f.pairs[f.n] = .{ .key = "cut", .from = text.len - 4, .to = text.len };
            f.n += 1;
        }
    }

    /// The text of the field at `path`, when the fact gives one.
    fn at(f: *const Fact, path: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, path, f.name) or f.name.len == 0) return null;
        for (f.pairs[0..f.n]) |p| {
            const matches = if (p.key.len == 0)
                path.len == f.name.len
            else
                path.len == f.name.len + 1 + p.key.len and path[f.name.len] == '.' and std.mem.endsWith(u8, path, p.key);
            if (matches) return f.text[p.from..p.to];
        }
        return null;
    }
};

/// A value of a fact's text: a number, a boolean, or a string.
fn scalarOfText(t: []const u8) Scalar {
    if (std.mem.eql(u8, t, "true")) return .{ .bool = true };
    if (std.mem.eql(u8, t, "false")) return .{ .bool = false };
    const digits = if (t.len > 0 and t[0] == '-') t[1..] else t;
    if (digits.len > 0 and digits[0] >= '0' and digits[0] <= '9') {
        for (digits) |c| {
            switch (c) {
                '0'...'9', '.', 'e', 'E', '+', '-' => {},
                else => return .{ .str = Str.of(t) },
            }
        }
        const n = std.fmt.parseFloat(f64, t) catch return .{ .str = Str.of(t) };
        if (std.math.isFinite(n)) return .{ .num = n };
    }
    return .{ .str = Str.of(t) };
}

/// A value of the line's JSON: a scalar, or nothing for a container or null.
fn scalarOfJson(v: J) Scalar {
    return switch (v) {
        .string => |s| .{ .str = Str.of(s) },
        .integer => |n| .{ .num = @floatFromInt(n) },
        .float => |f| if (std.math.isFinite(f)) .{ .num = f } else .null,
        .number_string => |s| scalarOfText(s),
        .bool => |b| .{ .bool = b },
        .null, .array, .object => .null,
    };
}

fn finite(n: f64) Scalar {
    return if (std.math.isFinite(n)) .{ .num = n } else .null;
}

fn numOf(s: *const Scalar) ?f64 {
    return switch (s.*) {
        .num => |n| n,
        .null, .str, .bool => null,
    };
}

fn strField(o: Obj, name: []const u8) ?[]const u8 {
    return switch (o.get(name) orelse return null) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => null,
    };
}

fn intField(o: Obj, name: []const u8) ?i64 {
    return switch (o.get(name) orelse return null) {
        .integer => |n| n,
        .null, .bool, .float, .number_string, .string, .array, .object => null,
    };
}

/// The value at `path` of a line: its own field, else its fact's.
fn valueAt(o: Obj, fact: *const Fact, path: []const u8) Scalar {
    var cur: J = .{ .object = o };
    var it = std.mem.splitScalar(u8, path, '.');
    const own = while (it.next()) |seg| {
        switch (cur) {
            .object => |m| cur = m.get(seg) orelse break false,
            .null, .bool, .integer, .float, .number_string, .string, .array => break false,
        }
    } else true;
    if (own) return scalarOfJson(cur);
    if (fact.at(path)) |text| return scalarOfText(text);
    return .null;
}

pub const Evaluator = struct {
    panel: *const Panel,
    /// Lines read, lines skipped, rows the panel counted, and calls split by `calls_open_max`.
    read: u64,
    skipped: u64,
    rows: u64,
    calls_split: u64,
    calls: [calls_open_max]Call,
    n_calls: u8,
    tick: u64,
    conns: [conns_max]Conn,
    n_conns: u16,
    conn_tick: u64,
    folded: [folded_max]Folded,
    n_folded: u16,
    folded_next: u16,
    routed: [requests_max]Routed,
    n_routed: u16,
    /// The panel's fields named `kind`, `host` and `format`, which a call sets itself.
    kind_field: ?Field,
    host_field: ?Field,
    format_field: ?Field,
    /// When `panel.rows == .lines` and `from` requires a specific `kind` string, its text.
    only_kind: ?[]const u8,
    /// The panel's fields of a fact a call gives several times (`repeated_facts`).
    repeated: [spec.fields_max]bool,
    state: [spec.widgets_max]State,
    scratch: [scratch_size]u8,

    /// Sets the evaluator up in place, for `panel`, which must outlive it. Large: keep it where it
    /// is made, such as on the heap.
    pub fn init(ev: *Evaluator, panel: *const Panel) void {
        ev.panel = panel;
        ev.read = 0;
        ev.skipped = 0;
        ev.rows = 0;
        ev.calls_split = 0;
        ev.n_calls = 0;
        ev.tick = 0;
        ev.n_conns = 0;
        ev.conn_tick = 0;
        ev.n_folded = 0;
        ev.folded_next = 0;
        ev.n_routed = 0;
        ev.kind_field = null;
        ev.host_field = null;
        ev.format_field = null;
        ev.only_kind = null;
        for (panel.fields[0..panel.n_fields], 0..) |*f, i| {
            if (std.mem.eql(u8, f.slice(), "kind")) ev.kind_field = @intCast(i);
            if (std.mem.eql(u8, f.slice(), "host")) ev.host_field = @intCast(i);
            if (std.mem.eql(u8, f.slice(), "format")) ev.format_field = @intCast(i);
            ev.repeated[i] = for (repeated_facts) |prefix| {
                if (std.mem.startsWith(u8, f.slice(), prefix)) break true;
            } else false;
        }
        if (panel.rows == .lines) {
            if (ev.kind_field) |kf| {
                for (panel.from[0..panel.n_from]) |*flt| {
                    if (flt.field == kf) switch (flt.eq) {
                        .str => |*s| ev.only_kind = s.slice(),
                        .null, .num, .bool => {},
                    };
                }
            }
        }
        for (panel.widgets[0..panel.n_widgets], 0..) |*w, i| {
            switch (w.kind) {
                .summary => ev.state[i] = .{ .summary = @splat(.{}) },
                .table => {
                    ev.state[i] = .{ .table = undefined };
                    ev.state[i].table.n = 0;
                    ev.state[i].table.overflow = false;
                },
                .list => {
                    ev.state[i] = .{ .list = undefined };
                    ev.state[i].list.next = 0;
                    ev.state[i].list.n = 0;
                    ev.state[i].list.seen = 0;
                },
            }
        }
    }

    /// Whether a line of `kind` can affect this panel's output.
    pub fn wantsKind(ev: *const Evaluator, kind: []const u8) bool {
        return switch (ev.panel.rows) {
            .calls => std.mem.eql(u8, kind, "model_call") or
                std.mem.eql(u8, kind, "tool_call") or
                std.mem.eql(u8, kind, "host_reached") or
                std.mem.eql(u8, kind, "request"),
            .lines => if (ev.only_kind) |want| std.mem.eql(u8, kind, want) else true,
        };
    }

    /// Reads one line of the record, with or without its line feed.
    pub fn line(ev: *Evaluator, text_in: []const u8) void {
        ev.lineWithKind(text_in, null);
    }

    /// `line`, skipping JSON DOM parsing when the caller already validated the line and extracted
    /// `known_kind` and this panel ignores that kind.
    pub fn lineWithKind(ev: *Evaluator, text_in: []const u8, known_kind: ?[]const u8) void {
        const text = std.mem.trimEnd(u8, text_in, "\r\n");
        if (text.len == 0) return;
        ev.read += 1;
        if (text.len > line_max) {
            ev.skipped += 1;
            return;
        }
        if (known_kind) |kind| {
            if (!ev.wantsKind(kind)) return;
        }
        var fba: std.heap.FixedBufferAllocator = .init(&ev.scratch);
        const v = std.json.parseFromSliceLeaky(J, fba.allocator(), text, .{ .duplicate_field_behavior = .@"error" }) catch {
            ev.skipped += 1;
            return;
        };
        const o = switch (v) {
            .object => |o| o,
            .null, .bool, .integer, .float, .number_string, .string, .array => {
                ev.skipped += 1;
                return;
            },
        };
        const fact: Fact = if (strField(o, "fact")) |t| Fact.of(t) else .{};
        switch (ev.panel.rows) {
            .lines => {
                var row: Row = undefined;
                for (0..ev.panel.n_fields) |f| row[f] = valueAt(o, &fact, ev.panel.field(@intCast(f)));
                ev.offer(&row, null);
            },
            .calls => {
                const kind = strField(o, "kind") orelse return;
                const id = intField(o, "id") orelse return;
                const computer = Str.of(strField(o, "computer") orelse "");
                if (std.mem.eql(u8, kind, "host_reached")) {
                    if (o.get("host")) |h| ev.connection(computer, id, scalarOfJson(h), strField(o, "way"));
                    return;
                }
                const request = intField(o, "request") orelse return;
                ev.touchConn(computer, id);
                // The boundary's line of a request it routed to a reading map names the call's
                // format; a request no map reads names none. It makes no call of its own.
                if (std.mem.eql(u8, kind, "request")) {
                    const f = strField(o, "format") orelse return;
                    if (f.len == 0) return;
                    const host: Scalar = if (o.get("host")) |h| scalarOfJson(h) else .null;
                    ev.route(.{ .computer = computer, .id = id, .request = request }, .{ .str = Str.of(f) }, host);
                    return;
                }
                if (!std.mem.eql(u8, kind, "model_call") and !std.mem.eql(u8, kind, "tool_call")) return;
                const key: CallKey = .{ .computer = computer, .id = id, .request = request };
                const side = strField(o, "side") orelse "";
                const asks = std.mem.eql(u8, side, "request");
                const call = if (o.get("fact") != null) ev.callOf(key, asks) else ev.openCall(&key) orelse return;
                if (std.mem.eql(u8, side, "reply") and tellsEnd(fact.name)) call.replied = true;
                var got: Row = undefined;
                for (0..ev.panel.n_fields) |f| {
                    got[f] = valueAt(o, &fact, ev.panel.field(@intCast(f)));
                    switch (got[f]) {
                        .null => {},
                        .num, .str, .bool => call.row[f] = got[f],
                    }
                }
                if (ev.kind_field) |k| call.row[k] = .{ .str = Str.of("model_call") };
                // Any line of the call that gives a fact given several times the value counts.
                for (ev.panel.widgets[0..ev.panel.n_widgets], 0..) |*w, wi| {
                    for (w.items[0..w.n_items], 0..) |*item, i| {
                        const val = &item.value;
                        if (val.op != .count_where or !ev.repeated[val.field]) continue;
                        if (spec.matches(val, &got[val.field])) call.hits[wi][i] = true;
                    }
                }
            },
        }
    }

    /// Nothing more comes: the calls still open are folded, in the order they began.
    pub fn finish(ev: *Evaluator) void {
        while (ev.n_calls > 0) {
            var first: usize = 0;
            for (ev.calls[0..ev.n_calls], 0..) |*c, i| {
                if (c.opened < ev.calls[first].opened) first = i;
            }
            ev.foldCall(first);
        }
    }

    fn connection(ev: *Evaluator, computer: Str, id: i64, host: Scalar, way: ?[]const u8) void {
        ev.conn_tick += 1;
        if (way) |w| if (std.mem.eql(u8, w, "ended")) ev.connectionBegins(&computer, id);
        const known: ?usize = for (ev.conns[0..ev.n_conns], 0..) |*c, i| {
            if (c.id == id and c.computer.eql(&computer)) break i;
        } else null;
        var named = host;
        if (known) |i| {
            const c = &ev.conns[i];
            // A later line with no host, such as a refusal, keeps the host named before.
            if (!connDone(null, host)) c.host = host;
            named = c.host;
            // The line says what the connection is now: an id used again, as after the helper
            // starts again, is open again.
            c.done = connDone(way, c.host);
            c.seen = ev.conn_tick;
        } else if (!connDone(way, host)) {
            const i = ev.connSlot();
            if (ev.n_conns < conns_max) ev.n_conns += 1;
            ev.conns[i] = .{ .computer = computer, .id = id, .host = host, .done = false, .seen = ev.conn_tick };
        }
        // A connection that ends unknown takes no place, which an open one may need; its calls
        // take its host all the same. A call whose lines came before its connection's takes its
        // host now.
        if (connDone(null, named)) return;
        if (ev.host_field) |h| for (ev.calls[0..ev.n_calls]) |*call| {
            if (call.key.id == id and call.key.computer.eql(&computer)) switch (call.row[h]) {
                .null => call.row[h] = named,
                .num, .str, .bool => {},
            };
        };
    }

    /// A call's line came on connection `id`: it is in use, and forgotten after idle ones.
    fn touchConn(ev: *Evaluator, computer: Str, id: i64) void {
        for (ev.conns[0..ev.n_conns]) |*c| {
            if (c.id == id and c.computer.eql(&computer)) {
                ev.conn_tick += 1;
                c.seen = ev.conn_tick;
                return;
            }
        }
    }

    /// Where a connection not kept yet goes: a free place, else the place of the one seen
    /// longest ago among those that carry no call, else of the one seen longest ago.
    fn connSlot(ev: *Evaluator) usize {
        if (ev.n_conns < conns_max) return ev.n_conns;
        var victim: usize = 0;
        for (ev.conns[0..ev.n_conns], 0..) |*c, i| {
            const v = &ev.conns[victim];
            const better = if (c.done != v.done) c.done else c.seen < v.seen;
            if (better) victim = i;
        }
        return victim;
    }

    /// Keeps a routed request's format and host, the one used longest ago forgotten first, and
    /// gives them to its call if it is open.
    fn route(ev: *Evaluator, key: CallKey, format: Scalar, host: Scalar) void {
        ev.tick += 1;
        const r = for (ev.routed[0..ev.n_routed]) |*r| {
            if (r.key.eql(&key)) break r;
        } else blk: {
            if (ev.n_routed < requests_max) {
                ev.n_routed += 1;
                break :blk &ev.routed[ev.n_routed - 1];
            }
            var oldest = &ev.routed[0];
            for (ev.routed[1..]) |*r| {
                if (r.seen < oldest.seen) oldest = r;
            }
            break :blk oldest;
        };
        r.* = .{ .key = key, .format = format, .host = host, .seen = ev.tick };
        for (ev.calls[0..ev.n_calls]) |*c| {
            if (c.key.eql(&key)) ev.fillCall(c);
        }
    }

    /// The routed request a call is of: its own, else the last before it on its connection, which
    /// opened the WebSocket whose turns are calls with no request line of their own.
    fn routedOf(ev: *Evaluator, key: *const CallKey) ?*Routed {
        var last: ?*Routed = null;
        for (ev.routed[0..ev.n_routed]) |*r| {
            if (r.key.request == request_gone or r.key.request > key.request) continue;
            if (r.key.id != key.id or !r.key.computer.eql(&key.computer)) continue;
            if (last == null or r.key.request > last.?.key.request) last = r;
        }
        return last;
    }

    /// The host of a call's connection, else the one its routed request named.
    fn hostOf(ev: *Evaluator, key: *const CallKey) Scalar {
        for (ev.conns[0..ev.n_conns]) |*c| {
            if (c.id == key.id and c.computer.eql(&key.computer)) return c.host;
        }
        if (ev.routedOf(key)) |r| return r.host;
        return .null;
    }

    /// Gives a call the host and format it has none of yet.
    fn fillCall(ev: *Evaluator, c: *Call) void {
        if (ev.host_field) |h| switch (c.row[h]) {
            .null => c.row[h] = ev.hostOf(&c.key),
            .num, .str, .bool => {},
        };
        if (ev.format_field) |f| switch (c.row[f]) {
            .null => if (ev.routedOf(&c.key)) |r| {
                c.row[f] = r.format;
            },
            .num, .str, .bool => {},
        };
    }

    /// The call of `key` when it is open, written to now.
    fn openCall(ev: *Evaluator, key: *const CallKey) ?*Call {
        ev.tick += 1;
        for (ev.calls[0..ev.n_calls]) |*c| {
            if (c.key.eql(key)) {
                c.touched = ev.tick;
                return c;
            }
        }
        return null;
    }

    /// Connection `id` begins: the calls still open under its id were an earlier connection's,
    /// and are folded in the order they began; what is kept of its requests is forgotten, so the
    /// new connection's calls are neither split from the old ones nor given their format.
    fn connectionBegins(ev: *Evaluator, computer: *const Str, id: i64) void {
        while (true) {
            var first: ?usize = null;
            for (ev.calls[0..ev.n_calls], 0..) |*c, i| {
                if (c.key.id != id or !c.key.computer.eql(computer)) continue;
                if (first == null or c.opened < ev.calls[first.?].opened) first = i;
            }
            ev.foldCall(first orelse break);
        }
        for (ev.folded[0..ev.n_folded]) |*f| {
            if (f.key.id == id and f.key.computer.eql(computer)) f.key.request = request_gone;
        }
        for (ev.routed[0..ev.n_routed]) |*r| {
            if (r.key.id == id and r.key.computer.eql(computer)) r.key.request = request_gone;
        }
    }

    /// The call a line with a fact belongs to, opened when it is not. `asks`: the line is of what
    /// the program asked.
    fn callOf(ev: *Evaluator, key: CallKey, asks: bool) *Call {
        if (ev.openCall(&key)) |c| {
            if (!asks or !c.replied) return c;
            ev.foldCall(c - &ev.calls[0]);
        }
        // A call opened, or opened again, uses its routed request.
        if (ev.routedOf(&key)) |r| r.seen = ev.tick;
        // The last of its key that was folded, when one was: a call that goes on after it is split
        // from it, and one asked after its reply ended is the next of its request.
        var before: ?bool = null;
        var k: usize = 0;
        while (k < ev.n_folded) : (k += 1) {
            const f = &ev.folded[(ev.folded_next + folded_max - 1 - k) % folded_max];
            if (!f.key.eql(&key)) continue;
            before = f.replied;
            break;
        }
        const next = asks and (before orelse false);
        if (next) {
            for (ev.folded[0..ev.n_folded]) |*f| {
                if (f.key.eql(&key)) f.key.request = request_gone;
            }
        } else if (before != null) ev.calls_split += 1;
        if (ev.n_calls == calls_open_max) {
            var oldest: usize = 0;
            for (ev.calls[0..ev.n_calls], 0..) |*c, i| {
                if (c.touched < ev.calls[oldest].touched) oldest = i;
            }
            ev.foldCall(oldest);
        }
        const c = &ev.calls[ev.n_calls];
        ev.n_calls += 1;
        c.key = key;
        // The rest of a reply that told its end already is followed by the next call as well.
        c.replied = !next and (before orelse false);
        c.row = @splat(.null);
        c.hits = @splat(@splat(false));
        // The host is taken now: the connection may be forgotten among many before the call ends.
        ev.fillCall(c);
        c.touched = ev.tick;
        c.opened = ev.tick;
        return c;
    }

    fn foldCall(ev: *Evaluator, i: usize) void {
        const c = &ev.calls[i];
        ev.fillCall(c);
        ev.offer(&c.row, &c.hits);
        ev.folded[ev.folded_next] = .{ .key = c.key, .replied = c.replied };
        ev.folded_next = (ev.folded_next + 1) % folded_max;
        if (ev.n_folded < folded_max) ev.n_folded += 1;
        ev.n_calls -= 1;
        ev.calls[i] = ev.calls[ev.n_calls];
    }

    /// A row, kept when it holds every value of `from`. A call's row comes with its `hits`; a
    /// line's, which is one line, with none.
    fn offer(ev: *Evaluator, row: *const Row, hits: ?*const Hits) void {
        const p = ev.panel;
        for (p.from[0..p.n_from]) |*f| {
            if (!row[f.field].eql(&f.eq)) return;
        }
        ev.rows += 1;
        for (p.widgets[0..p.n_widgets], 0..) |*w, wi| {
            switch (ev.state[wi]) {
                .summary => |*accs| {
                    for (w.items[0..w.n_items], 0..) |*item, i| ev.fold(&accs[i], &item.value, row, ev.hitsOf(hits, wi, i));
                },
                .table => |*g| {
                    const key = &row[w.group_by];
                    const at: ?usize = for (g.keys[0..g.n], 0..) |*k, i| {
                        if (k.eql(key)) break i;
                    } else blk: {
                        if (g.n == spec.groups_max) {
                            g.overflow = true;
                            break :blk null;
                        }
                        g.keys[g.n] = key.*;
                        g.accs[g.n] = @splat(.{});
                        g.n += 1;
                        break :blk @as(usize, g.n - 1);
                    };
                    if (at) |gi| {
                        for (w.items[0..w.n_items], 0..) |*item, i| ev.fold(&g.accs[gi][i], &item.value, row, ev.hitsOf(hits, wi, i));
                    }
                },
                .list => |*r| {
                    for (w.items[0..w.n_items], 0..) |*item, i| r.rows[r.next][i] = row[item.value.field];
                    r.next = (r.next + 1) % w.limit;
                    if (r.n < w.limit) r.n += 1;
                    r.seen += 1;
                },
            }
        }
    }

    fn found(ev: *const Evaluator, find: spec.Find, row: *const Row) ?*const Scalar {
        return ev.panel.lookups[find.table].find(&row[find.key], find.column);
    }

    /// Whether a line of a call gave the field of widget `wi`'s value `i` the value it counts;
    /// null for a line's row, and for a field the call gives once, whose row is counted.
    fn hitsOf(ev: *const Evaluator, hits: ?*const Hits, wi: usize, i: usize) ?bool {
        const h = hits orelse return null;
        const v = &ev.panel.widgets[wi].items[i].value;
        if (v.op != .count_where or !ev.repeated[v.field]) return null;
        return h[wi][i];
    }

    fn fold(ev: *const Evaluator, acc: *Acc, v: *const spec.Value, row: *const Row, hits: ?bool) void {
        switch (v.op) {
            .count => acc.n += 1,
            .count_where => {
                const holds = hits orelse spec.matches(v, &row[v.field]);
                if (holds) acc.n += 1;
            },
            .last => switch (row[v.field]) {
                .null => {},
                .num, .str, .bool => acc.last = row[v.field],
            },
            .sum => {
                var n = numOf(&row[v.field]) orelse return;
                if (v.find) |f| {
                    const price = if (ev.found(f, row)) |s| numOf(s) else null;
                    n *= price orelse {
                        acc.misses += 1;
                        return;
                    };
                }
                acc.sum += n;
                acc.any = true;
                if (!std.math.isFinite(acc.sum)) acc.lost = true;
            },
            .ratio => {
                if (numOf(&row[v.field])) |n| acc.sum += n;
                if (numOf(&row[v.den])) |d| acc.den += d;
                if (!std.math.isFinite(acc.sum) or !std.math.isFinite(acc.den)) acc.lost = true;
            },
            .key => {},
            .lookup => if (v.find) |f| {
                if (ev.found(f, row)) |s| acc.last = s.*;
            },
        }
    }

    fn result(acc: *const Acc, v: *const spec.Value, key: ?*const Scalar) Scalar {
        return switch (v.op) {
            .count, .count_where => .{ .num = @floatFromInt(acc.n) },
            .sum => if (acc.lost) .null else if (acc.any) .{ .num = acc.sum } else if (acc.misses > 0) .null else .{ .num = 0 },
            .last, .lookup => acc.last,
            .ratio => if (acc.lost or acc.den == 0) .null else finite(acc.sum / acc.den),
            .key => if (key) |k| k.* else .null,
        };
    }

    // The output.

    fn writeScalar(jw: *std.json.Stringify, s: Scalar) std.Io.Writer.Error!void {
        switch (s) {
            .null => try jw.write(null),
            .bool => |b| try jw.write(b),
            .str => |*t| if (t.cut) {
                var buf: [spec.str_max + cut_sign.len]u8 = undefined;
                @memcpy(buf[0..t.len], t.slice());
                @memcpy(buf[t.len..][0..cut_sign.len], cut_sign);
                try jw.write(buf[0 .. t.len + cut_sign.len]);
            } else try jw.write(t.slice()),
            .num => |n| {
                if (!std.math.isFinite(n)) return jw.write(null);
                // A whole number is written as one, the same on every machine.
                if (@floor(n) == n and @abs(n) < 9007199254740992.0) return jw.write(@as(i64, @intFromFloat(n)));
                try jw.write(n);
            },
        }
    }

    const Sorter = struct {
        g: *const Groups,
        w: *const spec.Widget,

        fn lessThan(s: Sorter, a: u16, b: u16) bool {
            if (s.w.order) |o| {
                const item = &s.w.items[o.column];
                const va = result(&s.g.accs[a][o.column], &item.value, &s.g.keys[a]);
                const vb = result(&s.g.accs[b][o.column], &item.value, &s.g.keys[b]);
                // Nothing comes last, whichever way the table is sorted.
                const na = switch (va) {
                    .null => true,
                    .num, .str, .bool => false,
                };
                const nb = switch (vb) {
                    .null => true,
                    .num, .str, .bool => false,
                };
                if (na != nb) return nb;
                const ord = va.order(&vb);
                switch (ord) {
                    .lt => return !o.desc,
                    .gt => return o.desc,
                    .eq => {},
                }
            }
            return s.g.keys[a].order(&s.g.keys[b]) == .lt;
        }
    };

    fn writeWidget(jw: *std.json.Stringify, w: *const spec.Widget, st: *const State) std.Io.Writer.Error!void {
        try jw.beginObject();
        try writeObjectFields(jw, .{ .kind = @tagName(w.kind) });
        if (w.id.len > 0) try writeObjectFields(jw, .{ .id = w.id.slice() });
        switch (st.*) {
            .summary => |*accs| {
                try jw.objectField("items");
                try jw.beginArray();
                for (w.items[0..w.n_items], 0..) |*item, i| {
                    try jw.beginObject();
                    if (item.id.len > 0) try writeObjectFields(jw, .{ .id = item.id.slice() });
                    try writeObjectFields(jw, .{ .label = item.label.slice() });
                    try jw.objectField("value");
                    try writeScalar(jw, result(&accs[i], &item.value, null));
                    const priced = switch (item.value.op) {
                        .sum => item.value.find != null,
                        .count, .last, .ratio, .count_where, .key, .lookup => false,
                    };
                    if (priced) try writeObjectFields(jw, .{ .unpriced = accs[i].misses });
                    try jw.endObject();
                }
                try jw.endArray();
            },
            .table => |*g| {
                try writeColumns(jw, w);
                var order: [spec.groups_max]u16 = undefined;
                for (0..g.n) |i| order[i] = @intCast(i);
                std.mem.sort(u16, order[0..g.n], Sorter{ .g = g, .w = w }, Sorter.lessThan);
                try jw.objectField("rows");
                try jw.beginArray();
                for (order[0..@min(g.n, w.limit)]) |gi| {
                    try jw.beginArray();
                    for (w.items[0..w.n_items], 0..) |*item, i| try writeScalar(jw, result(&g.accs[gi][i], &item.value, &g.keys[gi]));
                    try jw.endArray();
                }
                try jw.endArray();
                try writeObjectFields(jw, .{ .groups = g.n, .truncated = g.overflow or g.n > w.limit });
            },
            .list => |*r| {
                try writeColumns(jw, w);
                try jw.objectField("rows");
                try jw.beginArray();
                // The rows kept, oldest first.
                const start = (r.next + w.limit - r.n) % w.limit;
                for (0..r.n) |k| {
                    const at = (start + k) % w.limit;
                    try jw.beginArray();
                    for (0..w.n_items) |i| try writeScalar(jw, r.rows[at][i]);
                    try jw.endArray();
                }
                try jw.endArray();
                try writeObjectFields(jw, .{ .seen = r.seen, .truncated = r.seen > r.n });
            },
        }
        try jw.endObject();
    }

    fn writeColumns(jw: *std.json.Stringify, w: *const spec.Widget) std.Io.Writer.Error!void {
        try jw.objectField("columns");
        try jw.beginArray();
        for (w.items[0..w.n_items]) |*item| {
            try jw.beginObject();
            if (item.id.len > 0) try writeObjectFields(jw, .{ .id = item.id.slice() });
            try writeObjectFields(jw, .{ .label = item.label.slice() });
            try jw.endObject();
        }
        try jw.endArray();
    }

    /// Writes what the panel shows, as one line of JSON.
    pub fn write(ev: *const Evaluator, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const p = ev.panel;
        var jw: std.json.Stringify = .{ .writer = w };
        try jw.beginObject();
        try writeObjectFields(&jw, .{
            .id = p.id.slice(),
            .title = p.title.slice(),
            .where = @tagName(p.where),
            .rows = @tagName(p.rows),
            .read = ev.read,
            .skipped = ev.skipped,
            .counted = ev.rows,
            .calls_split = ev.calls_split,
        });
        try jw.objectField("widgets");
        try jw.beginArray();
        for (p.widgets[0..p.n_widgets], 0..) |*wd, i| try writeWidget(&jw, wd, &ev.state[i]);
        try jw.endArray();
        try jw.endObject();
    }
};

test "a tool's name that holds the marks of the fields before it takes none of them from the panel" {
    const cases = [_]struct { text: []const u8, index: ?[]const u8 = "0", runs: ?[]const u8 = "provider", kind: ?[]const u8 = "mcp", name: ?[]const u8 }{
        .{ .text = "tool_declared index=0 runs=provider kind=mcp name=files", .name = "files" },
        .{ .text = "tool_declared index=0 runs=provider kind=mcp name=files kind=x", .name = "files kind=x" },
        .{ .text = "tool_declared index=0 runs=provider kind=mcp name=files runs=x", .name = "files runs=x" },
        .{ .text = "tool_declared index=0 runs=provider kind=mcp name=files index=3 runs=x kind=y", .name = "files index=3 runs=x kind=y" },
        // Where a kind ends, and its name begins, is not known when the mark comes twice.
        .{ .text = "tool_declared index=0 runs=provider kind=mcp name=files name=x", .kind = null, .name = null },
        // Digits and a word hold nothing else, and end at the next field.
        .{ .text = "tool_declared index=0x runs=provider kind=mcp name=files", .index = null, .runs = null, .kind = null, .name = null },
        .{ .text = "tool_declared index=0 runs=pro vider kind=mcp name=files", .runs = null, .kind = null, .name = null },
        .{ .text = "tool_declared index=0 more runs=provider kind=mcp name=files", .index = null, .runs = null, .kind = null, .name = null },
        .{ .text = "tool_declared index=0", .index = null, .runs = null, .kind = null, .name = null },
    };
    for (cases) |c| {
        const f = Fact.of(c.text);
        for ([_]struct { []const u8, ?[]const u8 }{
            .{ "tool_declared.index", c.index }, .{ "tool_declared.runs", c.runs },
            .{ "tool_declared.kind", c.kind },   .{ "tool_declared.name", c.name },
        }) |want| {
            std.testing.expectEqualDeep(want[1], f.at(want[0])) catch |err| {
                std.debug.print("{s} of: {s}\n", .{ want[0], c.text });
                return err;
            };
        }
    }
    const result = Fact.of("program.tool_result id=a bytes=7 bytes=12");
    try std.testing.expect(result.at("program.tool_result.id") == null);
}
