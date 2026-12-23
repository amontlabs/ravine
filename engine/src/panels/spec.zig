//! A panel's spec (`declarative-extensions-need-no-computer`): what an extension says a panel
//! shows, read from its JSON and checked once, when it is loaded, against fixed limits. What is
//! checked here is all a panel can ask for: it names fields of the record, operations from a
//! fixed list and tables of values written in the spec. Nothing in it runs.
//!
//! ```json
//! {
//!   "id": "anthropic-traffic", "title": "Anthropic Calls", "where": "traffic",
//!   "from": { "host": "api.anthropic.com" },
//!   "lookups": { "price": { "claude-x": { "input": 3, "output": 15 } } },
//!   "widgets": [
//!     { "kind": "summary", "items": [ { "label": "Calls", "value": { "op": "count" } } ] },
//!     { "kind": "table", "group_by": "model_answered", "order_by": { "column": "calls", "dir": "desc" },
//!       "limit": 20, "columns": [ { "id": "model", "label": "Model", "value": { "op": "key" } },
//!                                 { "id": "calls", "label": "Calls", "value": { "op": "count" } } ] },
//!     { "kind": "list", "limit": 10, "fields": [ { "label": "Model", "field": "model_answered" } ] }
//!   ]
//! }
//! ```
//!
//! - `where` is the screen that shows it: `traffic`, `computer` or `overview`.
//! - `rows` says what one row is: `calls` (the default), each model call joined from the lines of
//!   the record that tell of it, or `lines`, each line of the record (`eval.zig`).
//! - `from` keeps the rows whose fields hold the values it gives, every one of them. Its
//!   `format` is the name of the reading map that read a call, as its `reading` line names it
//!   (`anthropic-messages`, `openai-responses`, `openai-chat`, `gemini`): 1 to 64 bytes of
//!   `a-z A-Z 0-9 - _ . :`.
//! - `lookups` are tables of values by a key, such as a price per model: each table maps a key to
//!   an object of the same columns, numbers or strings.
//! - A widget is a `summary` of values, a `table` of rows grouped by a field, or a `list` of the
//!   last rows.
//!
//! A value is one operation over the rows:
//!
//! | `op` | Takes | Gives |
//! |---|---|---|
//! | `count` | | how many rows |
//! | `sum` | `field`, and `mul_lookup` `{table, key, column}` | the sum of a number field, each times the column the row's `key` field finds; a row it finds nothing for is left out and counted |
//! | `last` | `field` | the field of the last row that holds it |
//! | `ratio` | `num`, `den` | the sum of one field over the sum of another; nothing when that is 0 |
//! | `count_where` | `field`, and `eq` or `starts` | how many rows hold that value, or a string that begins with `starts`; a call holds a value of a fact a call gives several times, such as each tool it declares, when any of its lines gave it, and of any other field when its last line did (`eval.zig`) |
//! | `key` | | the group's value of `group_by` (a table's column only) |
//! | `lookup` | `table`, `key`, `column` | the column the last row's `key` field finds |
//!
//! A spec that breaks any rule or limit is refused with an error that names the rule. Every
//! member a spec writes is one this file reads: anything else is refused, so that a spec never
//! says something Ravine does not do.

const std = @import("std");

pub const spec_max = 64 << 10;
/// Bytes of an id, a label, a title or a string value.
pub const str_max = 64;
/// Bytes of a field's path, and its segments.
pub const path_max = 64;
pub const path_segments_max = 4;
pub const fields_max = 32;
pub const from_max = 8;
pub const widgets_max = 8;
pub const items_max = 16;
pub const columns_max = 12;
pub const lookups_max = 4;
pub const lookup_columns_max = 8;
pub const lookup_entries_max = 256;
/// The most groups a table keeps, and the most rows it shows.
pub const groups_max = 256;
pub const list_rows_max = 100;
pub const table_limit_default = 50;
pub const list_limit_default = 20;
/// What parsing a spec's JSON may take, at most, of the scratch it is given.
pub const scratch_min = 1 << 20;

pub const Error = error{
    /// The spec is longer than `spec_max`.
    SpecTooLarge,
    /// The scratch given is smaller than `scratch_min`, or the spec's JSON needs more.
    ScratchTooSmall,
    /// Not JSON, or a member written twice.
    NotJson,
    /// A part that must be an object, an array, a string or a number is not.
    WrongType,
    /// A member this spec does not read.
    UnknownMember,
    /// A member the spec must write is missing.
    MissingMember,
    /// An id that is not 1 to 64 of `a-z 0-9 - _`.
    BadId,
    /// Two widgets' or two columns' ids are the same.
    DuplicateId,
    /// A label, a title or a string value longer than `str_max`, or empty where it may not be.
    BadString,
    /// `where` is not `traffic`, `computer` or `overview`.
    BadWhere,
    /// `rows` is not `calls` or `lines`.
    BadRows,
    /// `from.format` that is not a reading map's name: 1 to 64 bytes of `a-z A-Z 0-9 - _ . :`.
    BadFormat,
    /// A `count_where` that gives both `eq` and `starts`, or neither, or a `starts` that is no
    /// string or is empty.
    BadMatch,
    /// A field's path that is not 1 to 4 segments of `a-z 0-9 _ -`, joined by `.`, in 64 bytes.
    BadPath,
    /// More fields named than `fields_max`.
    TooManyFields,
    /// More than `from_max` filters.
    TooManyFilters,
    /// No widget, or more than `widgets_max`.
    BadWidgetCount,
    /// A summary with no item, or more than `items_max`.
    BadItemCount,
    /// A table or a list with no column, or more than `columns_max`.
    BadColumnCount,
    /// A widget's `kind` that is not `summary`, `table` or `list`.
    BadKind,
    /// An `op` not in the list, or one that takes what it was not given.
    BadOp,
    /// `key` outside a table's column.
    KeyOutsideTable,
    /// A value to compare with that is not a string, a number or a boolean.
    BadValue,
    /// More than `lookups_max` tables, `lookup_columns_max` columns or `lookup_entries_max` keys,
    /// or a table with none.
    BadLookupSize,
    /// A table's keys that do not each hold the same columns.
    LookupColumnsDiffer,
    /// A value names a table, or a column of one, that is not there.
    UnknownLookup,
    /// `order_by` that names no column of its table, or a `dir` other than `asc` or `desc`.
    BadOrder,
    /// A `limit` that is not a whole number from 1 to the widget's most.
    BadLimit,
};

/// A short text kept in place. What does not fit is cut at a character's start, and says so; two
/// cut texts are the same only when the whole of both was.
pub const Str = struct {
    buf: [str_max]u8 = undefined,
    len: u8 = 0,
    cut: bool = false,
    /// The hash of the whole text, of a cut one only.
    whole: [16]u8 = @splat(0),

    pub fn of(text: []const u8) Str {
        var s: Str = .{};
        var n = @min(text.len, str_max);
        if (n < text.len) {
            s.cut = true;
            std.crypto.hash.Blake3.hash(text, &s.whole, .{});
            // Back to the start of a character, so that what is kept is still UTF-8.
            while (n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
        }
        @memcpy(s.buf[0..n], text[0..n]);
        s.len = @intCast(n);
        return s;
    }

    pub fn slice(s: *const Str) []const u8 {
        return s.buf[0..s.len];
    }

    pub fn eql(a: *const Str, b: *const Str) bool {
        if (a.cut != b.cut or !std.mem.eql(u8, a.slice(), b.slice())) return false;
        return !a.cut or std.mem.eql(u8, &a.whole, &b.whole);
    }
};

/// A total order of numbers: NaN after every other, and equal to itself. No value a panel holds
/// is NaN, since every sum and ratio past f64's range gives nothing; this holds the sort if one
/// ever came.
fn orderNum(x: f64, y: f64) std.math.Order {
    const xn = std.math.isNan(x);
    const yn = std.math.isNan(y);
    if (xn or yn) return std.math.order(@intFromBool(xn), @intFromBool(yn));
    return std.math.order(x, y);
}

/// One value of a field, of a table of values, or written in a spec.
pub const Scalar = union(enum) {
    null,
    num: f64,
    str: Str,
    bool: bool,

    pub fn eql(a: *const Scalar, b: *const Scalar) bool {
        return switch (a.*) {
            .null => switch (b.*) {
                .null => true,
                .num, .str, .bool => false,
            },
            .num => |x| switch (b.*) {
                .num => |y| x == y,
                .null, .str, .bool => false,
            },
            .str => |*x| switch (b.*) {
                .str => |*y| x.eql(y),
                .null, .num, .bool => false,
            },
            .bool => |x| switch (b.*) {
                .bool => |y| x == y,
                .null, .num, .str => false,
            },
        };
    }

    /// The order a table sorts values in: numbers, then strings by their bytes, then booleans,
    /// false first, then nothing. Texts cut to the same bytes come after a whole one of them, in an
    /// order of their own that is the same each time.
    pub fn order(a: *const Scalar, b: *const Scalar) std.math.Order {
        const rank = struct {
            fn of(s: *const Scalar) u2 {
                return switch (s.*) {
                    .num => 0,
                    .str => 1,
                    .bool => 2,
                    .null => 3,
                };
            }
        };
        const ra = rank.of(a);
        const rb = rank.of(b);
        if (ra != rb) return std.math.order(ra, rb);
        return switch (a.*) {
            .num => |x| orderNum(x, b.num),
            .str => |*x| switch (std.mem.order(u8, x.slice(), b.str.slice())) {
                .eq => if (x.cut and b.str.cut)
                    std.mem.order(u8, &x.whole, &b.str.whole)
                else
                    std.math.order(@intFromBool(x.cut), @intFromBool(b.str.cut)),
                .lt => .lt,
                .gt => .gt,
            },
            .bool => |x| std.math.order(@intFromBool(x), @intFromBool(b.bool)),
            .null => .eq,
        };
    }
};

pub const Field = u8;
pub const Where = enum { traffic, computer, overview };
pub const Rows = enum { calls, lines };
pub const Op = enum { count, sum, last, ratio, count_where, key, lookup };

/// A table of values and one of its columns, found by the value of a row's field.
pub const Find = struct {
    table: u8,
    key: Field,
    column: u8,
};

pub const Value = struct {
    op: Op,
    /// The field `sum`, `last` and `count_where` read, and the numerator of `ratio`.
    field: Field = 0,
    /// The denominator of `ratio`.
    den: Field = 0,
    /// What `count_where` compares with.
    eq: Scalar = .null,
    /// `count_where` holds for a string that begins with `eq`, rather than one equal to it.
    starts: bool = false,
    /// What `lookup` finds, and what `sum` multiplies by.
    find: ?Find = null,
};

/// Whether `count_where`'s value `v` holds for `s`.
pub fn matches(v: *const Value, s: *const Scalar) bool {
    if (!v.starts) return s.eql(&v.eq);
    const prefix = switch (v.eq) {
        .str => |*p| p,
        .null, .num, .bool => return false,
    };
    return switch (s.*) {
        .str => |*t| std.mem.startsWith(u8, t.slice(), prefix.slice()),
        .null, .num, .bool => false,
    };
}

pub const Item = struct {
    id: Str = .{},
    label: Str = .{},
    value: Value = .{ .op = .count },
};

pub const Order = struct {
    column: u8,
    desc: bool,
};

pub const Kind = enum { summary, table, list };

pub const Widget = struct {
    kind: Kind = .summary,
    id: Str = .{},
    /// A summary's items, a table's columns; a list's fields are items whose value is `last`.
    items: [columns_max_all]Item = @splat(.{}),
    n_items: u8 = 0,
    group_by: Field = 0,
    order: ?Order = null,
    limit: u16 = 0,
};

const columns_max_all = @max(items_max, columns_max);

pub const Lookup = struct {
    name: Str = .{},
    columns: [lookup_columns_max]Str = @splat(.{}),
    n_columns: u8 = 0,
    keys: [lookup_entries_max]Str = @splat(.{}),
    values: [lookup_entries_max][lookup_columns_max]Scalar = @splat(@splat(.null)),
    n_keys: u16 = 0,

    /// The value of `column` for the row whose key is `key`; null when no key is `key`.
    pub fn find(l: *const Lookup, key: *const Scalar, column: u8) ?*const Scalar {
        const k = switch (key.*) {
            .str => |*s| s,
            .null, .num, .bool => return null,
        };
        for (l.keys[0..l.n_keys], 0..) |*have, i| {
            if (have.eql(k)) return &l.values[i][column];
        }
        return null;
    }
};

/// A filter of `from`: the rows whose field holds this value.
pub const Filter = struct {
    field: Field,
    eq: Scalar,
};

pub const Path = struct {
    buf: [path_max]u8 = undefined,
    len: u8 = 0,

    pub fn slice(p: *const Path) []const u8 {
        return p.buf[0..p.len];
    }
};

/// A panel's spec, checked. Of fixed size: keep it where it is made, such as on the heap.
pub const Panel = struct {
    id: Str = .{},
    title: Str = .{},
    where: Where = .traffic,
    rows: Rows = .calls,
    /// Every field the panel names, each once.
    fields: [fields_max]Path = @splat(.{}),
    n_fields: u8 = 0,
    from: [from_max]Filter = undefined,
    n_from: u8 = 0,
    lookups: [lookups_max]Lookup = @splat(.{}),
    n_lookups: u8 = 0,
    widgets: [widgets_max]Widget = @splat(.{}),
    n_widgets: u8 = 0,

    pub fn field(p: *const Panel, f: Field) []const u8 {
        return p.fields[f].slice();
    }
};

const J = std.json.Value;
const Obj = std.json.ObjectMap;

fn isIdByte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
}

fn object(v: J) Error!Obj {
    return switch (v) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => error.WrongType,
    };
}

fn array(v: J) Error![]const J {
    return switch (v) {
        .array => |a| a.items,
        .null, .bool, .integer, .float, .number_string, .string, .object => error.WrongType,
    };
}

fn string(v: J) Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => error.WrongType,
    };
}

/// Refuses any member of `o` not in `known`.
fn only(o: Obj, known: []const []const u8) Error!void {
    var it = o.iterator();
    while (it.next()) |kv| {
        for (known) |k| {
            if (std.mem.eql(u8, k, kv.key_ptr.*)) break;
        } else return error.UnknownMember;
    }
}

fn need(o: Obj, name: []const u8) Error!J {
    return o.get(name) orelse error.MissingMember;
}

fn idOf(v: J) Error!Str {
    const s = try string(v);
    if (s.len == 0 or s.len > str_max) return error.BadId;
    for (s) |c| {
        if (!isIdByte(c)) return error.BadId;
    }
    return Str.of(s);
}

fn textOf(v: J) Error!Str {
    const s = try string(v);
    if (s.len == 0) return error.BadString;
    return shownStr(s);
}

/// A string of a spec: valid UTF-8 of at most `str_max` bytes, with no control byte.
fn shownStr(s: []const u8) Error!Str {
    if (s.len > str_max) return error.BadString;
    if (!std.unicode.utf8ValidateSlice(s)) return error.BadString;
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return error.BadString;
    }
    return Str.of(s);
}

/// A value written in a spec to compare with or to look up: a string, a number or a boolean.
pub fn scalarOf(v: J) Error!Scalar {
    return switch (v) {
        .string => |s| .{ .str = try shownStr(s) },
        .integer => |n| .{ .num = @floatFromInt(n) },
        .float => |f| if (std.math.isFinite(f)) .{ .num = f } else error.BadValue,
        .number_string => |s| blk: {
            const f = std.fmt.parseFloat(f64, s) catch return error.BadValue;
            break :blk if (std.math.isFinite(f)) .{ .num = f } else error.BadValue;
        },
        .bool => |b| .{ .bool = b },
        .null, .array, .object => error.BadValue,
    };
}

/// Checks a `from.format`: the name of a reading map, as its `reading` line writes it.
fn formatOf(v: J) Error!void {
    const s = switch (v) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => return error.BadFormat,
    };
    if (s.len == 0 or s.len > str_max) return error.BadFormat;
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.' and c != ':') return error.BadFormat;
    }
}

fn limitOf(v: ?J, default: u16, max: u16) Error!u16 {
    const j = v orelse return default;
    const n = switch (j) {
        .integer => |n| n,
        .null, .bool, .float, .number_string, .string, .array, .object => return error.BadLimit,
    };
    if (n < 1 or n > max) return error.BadLimit;
    return @intCast(n);
}

const Parser = struct {
    p: *Panel,

    /// The id of the field at `path`, named once however often the spec names it.
    fn fieldOf(ps: *Parser, v: J) Error!Field {
        const path = try string(v);
        if (path.len == 0 or path.len > path_max) return error.BadPath;
        var segments: usize = 1;
        var prev_dot = true;
        for (path) |c| {
            if (c == '.') {
                if (prev_dot) return error.BadPath;
                segments += 1;
                prev_dot = true;
            } else {
                if (!isIdByte(c)) return error.BadPath;
                prev_dot = false;
            }
        }
        if (prev_dot or segments > path_segments_max) return error.BadPath;
        const p = ps.p;
        for (p.fields[0..p.n_fields], 0..) |*f, i| {
            if (std.mem.eql(u8, f.slice(), path)) return @intCast(i);
        }
        if (p.n_fields == fields_max) return error.TooManyFields;
        const f = &p.fields[p.n_fields];
        @memcpy(f.buf[0..path.len], path);
        f.len = @intCast(path.len);
        p.n_fields += 1;
        return @intCast(p.n_fields - 1);
    }

    fn findOf(ps: *Parser, o: Obj) Error!Find {
        const p = ps.p;
        const name = try string(try need(o, "table"));
        const column = try string(try need(o, "column"));
        const key = try ps.fieldOf(try need(o, "key"));
        for (p.lookups[0..p.n_lookups], 0..) |*l, t| {
            if (!std.mem.eql(u8, l.name.slice(), name)) continue;
            for (l.columns[0..l.n_columns], 0..) |*c, ci| {
                if (std.mem.eql(u8, c.slice(), column)) return .{ .table = @intCast(t), .key = key, .column = @intCast(ci) };
            }
            return error.UnknownLookup;
        }
        return error.UnknownLookup;
    }

    fn valueOf(ps: *Parser, v: J, in_table: bool) Error!Value {
        const o = try object(v);
        const op = std.meta.stringToEnum(Op, try string(try need(o, "op"))) orelse return error.BadOp;
        var out: Value = .{ .op = op };
        switch (op) {
            .count => try only(o, &.{"op"}),
            .key => {
                try only(o, &.{"op"});
                if (!in_table) return error.KeyOutsideTable;
            },
            .last => {
                try only(o, &.{ "op", "field" });
                out.field = try ps.fieldOf(try need(o, "field"));
            },
            .sum => {
                try only(o, &.{ "op", "field", "mul_lookup" });
                out.field = try ps.fieldOf(try need(o, "field"));
                if (o.get("mul_lookup")) |m| {
                    const mo = try object(m);
                    try only(mo, &.{ "table", "key", "column" });
                    out.find = try ps.findOf(mo);
                }
            },
            .ratio => {
                try only(o, &.{ "op", "num", "den" });
                out.field = try ps.fieldOf(try need(o, "num"));
                out.den = try ps.fieldOf(try need(o, "den"));
            },
            .count_where => {
                try only(o, &.{ "op", "field", "eq", "starts" });
                out.field = try ps.fieldOf(try need(o, "field"));
                const eq = o.get("eq");
                const starts = o.get("starts");
                if ((eq == null) == (starts == null)) return error.BadMatch;
                if (starts) |st| {
                    const text = switch (st) {
                        .string => |t| t,
                        .null, .bool, .integer, .float, .number_string, .array, .object => return error.BadMatch,
                    };
                    if (text.len == 0) return error.BadMatch;
                    out.eq = .{ .str = try shownStr(text) };
                    out.starts = true;
                } else out.eq = try scalarOf(eq.?);
            },
            .lookup => {
                try only(o, &.{ "op", "table", "key", "column" });
                out.find = try ps.findOf(o);
            },
        }
        return out;
    }

    fn lookups(ps: *Parser, v: J) Error!void {
        const o = try object(v);
        const p = ps.p;
        if (o.count() > lookups_max) return error.BadLookupSize;
        var it = o.iterator();
        while (it.next()) |kv| {
            const l = &p.lookups[p.n_lookups];
            l.* = .{};
            l.name = try idOf(.{ .string = kv.key_ptr.* });
            const rows = try object(kv.value_ptr.*);
            if (rows.count() == 0 or rows.count() > lookup_entries_max) return error.BadLookupSize;
            var rit = rows.iterator();
            while (rit.next()) |row| {
                const key = row.key_ptr.*;
                if (key.len == 0) return error.BadString;
                const cols = try object(row.value_ptr.*);
                if (l.n_keys == 0) {
                    if (cols.count() == 0 or cols.count() > lookup_columns_max) return error.BadLookupSize;
                    var cit = cols.iterator();
                    while (cit.next()) |c| {
                        l.columns[l.n_columns] = try idOf(.{ .string = c.key_ptr.* });
                        l.n_columns += 1;
                    }
                } else if (cols.count() != l.n_columns) return error.LookupColumnsDiffer;
                const at = l.n_keys;
                l.keys[at] = try shownStr(key);
                for (l.columns[0..l.n_columns], 0..) |*c, ci| {
                    const cell = cols.get(c.slice()) orelse return error.LookupColumnsDiffer;
                    l.values[at][ci] = try scalarOf(cell);
                }
                l.n_keys += 1;
            }
            p.n_lookups += 1;
        }
    }

    fn items(ps: *Parser, w: *Widget, v: J, max: usize, in_table: bool, list: bool) Error!void {
        const a = try array(v);
        if (a.len == 0 or a.len > max) return switch (w.kind) {
            .summary => error.BadItemCount,
            .table, .list => error.BadColumnCount,
        };
        for (a, 0..) |iv, i| {
            const o = try object(iv);
            const item = &w.items[i];
            item.* = .{};
            if (list) {
                try only(o, &.{ "id", "label", "field" });
                item.value = .{ .op = .last, .field = try ps.fieldOf(try need(o, "field")) };
            } else {
                try only(o, &.{ "id", "label", "value" });
                item.value = try ps.valueOf(try need(o, "value"), in_table);
            }
            item.label = try textOf(try need(o, "label"));
            if (o.get("id")) |id| {
                item.id = try idOf(id);
            } else if (in_table) return error.MissingMember;
            if (item.id.len > 0) {
                for (w.items[0..i]) |*other| {
                    if (other.id.eql(&item.id)) return error.DuplicateId;
                }
            }
            w.n_items += 1;
        }
    }

    fn widget(ps: *Parser, w: *Widget, v: J) Error!void {
        const o = try object(v);
        w.* = .{};
        w.kind = std.meta.stringToEnum(Kind, try string(try need(o, "kind"))) orelse return error.BadKind;
        if (o.get("id")) |id| w.id = try idOf(id);
        switch (w.kind) {
            .summary => {
                try only(o, &.{ "kind", "id", "items" });
                try ps.items(w, try need(o, "items"), items_max, false, false);
            },
            .table => {
                try only(o, &.{ "kind", "id", "group_by", "order_by", "limit", "columns" });
                w.group_by = try ps.fieldOf(try need(o, "group_by"));
                try ps.items(w, try need(o, "columns"), columns_max, true, false);
                w.limit = try limitOf(o.get("limit"), table_limit_default, groups_max);
                if (o.get("order_by")) |ov| {
                    const oo = try object(ov);
                    try only(oo, &.{ "column", "dir" });
                    const col = string(try need(oo, "column")) catch return error.BadOrder;
                    const dir = if (oo.get("dir")) |d| string(d) catch return error.BadOrder else "asc";
                    const desc = if (std.mem.eql(u8, dir, "desc")) true else if (std.mem.eql(u8, dir, "asc")) false else return error.BadOrder;
                    for (w.items[0..w.n_items], 0..) |*it, i| {
                        if (std.mem.eql(u8, it.id.slice(), col)) {
                            w.order = .{ .column = @intCast(i), .desc = desc };
                            break;
                        }
                    } else return error.BadOrder;
                }
            },
            .list => {
                try only(o, &.{ "kind", "id", "limit", "fields" });
                try ps.items(w, try need(o, "fields"), columns_max, false, true);
                w.limit = try limitOf(o.get("limit"), list_limit_default, list_rows_max);
            },
        }
    }

    fn panel(ps: *Parser, v: J) Error!void {
        const o = try object(v);
        const p = ps.p;
        try only(o, &.{ "id", "title", "where", "rows", "from", "lookups", "widgets" });
        p.id = try idOf(try need(o, "id"));
        p.title = try textOf(try need(o, "title"));
        p.where = std.meta.stringToEnum(Where, string(try need(o, "where")) catch return error.BadWhere) orelse return error.BadWhere;
        if (o.get("rows")) |r| p.rows = std.meta.stringToEnum(Rows, string(r) catch return error.BadRows) orelse return error.BadRows;
        if (o.get("from")) |f| {
            const fo = try object(f);
            if (fo.count() > from_max) return error.TooManyFilters;
            var it = fo.iterator();
            while (it.next()) |kv| {
                if (std.mem.eql(u8, kv.key_ptr.*, "format")) try formatOf(kv.value_ptr.*);
                p.from[p.n_from] = .{ .field = try ps.fieldOf(.{ .string = kv.key_ptr.* }), .eq = try scalarOf(kv.value_ptr.*) };
                p.n_from += 1;
            }
        }
        // The tables come before the widgets that name them.
        if (o.get("lookups")) |l| try ps.lookups(l);
        const ws = try array(try need(o, "widgets"));
        if (ws.len == 0 or ws.len > widgets_max) return error.BadWidgetCount;
        for (ws, 0..) |wv, i| {
            try ps.widget(&p.widgets[i], wv);
            p.n_widgets += 1;
            const id = &p.widgets[i].id;
            if (id.len > 0) {
                for (p.widgets[0..i]) |*other| {
                    if (other.id.eql(id)) return error.DuplicateId;
                }
            }
        }
    }
};

/// Reads `text` into `out`, in place, with `scratch` for its JSON, and checks it. On an error
/// `out` holds no panel to show.
pub fn parse(text: []const u8, scratch: []u8, out: *Panel) Error!void {
    out.* = .{};
    if (text.len > spec_max) return error.SpecTooLarge;
    if (scratch.len < scratch_min) return error.ScratchTooSmall;
    var fba: std.heap.FixedBufferAllocator = .init(scratch);
    const v = std.json.parseFromSliceLeaky(J, fba.allocator(), text, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.ScratchTooSmall,
        else => return error.NotJson,
    };
    var ps: Parser = .{ .p = out };
    ps.panel(v) catch |err| {
        out.* = .{};
        return err;
    };
}
