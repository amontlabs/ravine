//! What `ravine` prints for a person (`ravine-command`, `never-shown-as-a-fact`): one value as a
//! list of its fields, rows as a table whose columns are the fields `--json` names, a record
//! line marked as a fact, a report, which is unverified, or a gap, and what the engine accepted
//! as a sentence.
//!
//! Text from the record, a URL or anything a program inside a computer wrote is printed escaped
//! (`io/printable.zig`), so it never reaches the terminal as a command to it or turns the rest of
//! a line around. A record line's text values are quoted, and a line longer than the width it is
//! given is cut into rows that each start with what the line is: a report padded to wrap on a
//! terminal never draws a row that reads as a fact.

const std = @import("std");
const engine = @import("engine");
const extensions = @import("extensions");
const io = @import("io");
const table = @import("table.zig");

const api = engine.api;
const json = io.json;
const printable = io.printable;
const Writer = std.Io.Writer;
pub const Error = Writer.Error;

fn isStruct(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => true,
        .type, .void, .bool, .noreturn, .int, .float, .pointer, .array, .comptime_float, .comptime_int, .undefined, .null => false,
        .optional, .error_union, .error_set, .@"enum", .@"union", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => false,
    };
}

/// Whether `T` is a bounded text of the protocol, which `io/json.zig` writes as a string.
pub fn isText(comptime T: type) bool {
    return isStruct(T) and @hasDecl(T, "capacity") and !@hasDecl(T, "Item") and @hasField(T, "bytes");
}

/// Whether `T` is a bounded list of the protocol, which `io/json.zig` writes as an array.
pub fn isList(comptime T: type) bool {
    return isStruct(T) and @hasDecl(T, "capacity") and @hasDecl(T, "Item");
}

/// Writes `bytes` as `io/printable.zig` shows text to a person: a control character or DEL and
/// a byte that is not UTF-8 as `\xNN`, a C1 control and an invisible character as `\u{x}`.
pub fn writeEscaped(w: *Writer, bytes: []const u8) Error!void {
    try printable.writeEscaped(w, bytes);
}

/// Writes text in double quotes, escaped, its own quotes and backslashes too.
pub fn writeQuoted(w: *Writer, text: []const u8) Error!void {
    try w.writeByte('"');
    var start: usize = 0;
    for (text, 0..) |b, i| {
        if (b != '"' and b != '\\') continue;
        try printable.writeEscaped(w, text[start..i]);
        try w.writeByte('\\');
        try w.writeByte(b);
        start = i + 1;
    }
    try printable.writeEscaped(w, text[start..]);
    try w.writeByte('"');
}

/// The fewest columns a row is given: below it, rows are cut at this width all the same.
pub const width_min = 40;

/// How text that another machine, or a computer, wrote is passed on: as lines of text, or as
/// lines of JSON.
pub const Lines = enum { text, json };

/// Writes the lines of `bytes`, which another machine or a computer wrote, with every character
/// that must not reach a terminal escaped: as `writeEscaped` writes it, or in JSON as `\uXXXX`,
/// which means the same character there. Newlines stay, and the tabs of a text.
pub fn writeLines(w: *Writer, bytes: []const u8, form: Lines) Error!void {
    switch (form) {
        .json => return printable.writeSafeJson(w, bytes),
        .text => {},
    }
    var rest = bytes;
    while (std.mem.indexOfAny(u8, rest, "\n\t")) |at| {
        try writeEscaped(w, rest[0..at]);
        try w.writeByte(rest[at]);
        rest = rest[at + 1 ..];
    }
    try writeEscaped(w, rest);
}

/// How many bytes at the end of `bytes` begin a character whose other bytes are still to come.
pub fn unfinished(bytes: []const u8) usize {
    var back: usize = 1;
    while (back <= 3 and back <= bytes.len) : (back += 1) {
        const b = bytes[bytes.len - back];
        if (b & 0xc0 == 0x80) continue;
        const len = std.unicode.utf8ByteSequenceLength(b) catch return 0;
        return if (len > back) back else 0;
    }
    return 0;
}

/// Writes `content` in rows at most `width` columns wide: the first after `first`, the others
/// after `next`, each prefix as wide as the other. `content` is text already escaped, with no
/// newline.
pub fn writeRows(w: *Writer, first: []const u8, next: []const u8, content: []const u8, width: usize) Error!void {
    std.debug.assert(first.len == next.len);
    const room = @max(width, width_min) -| first.len;
    try w.writeAll(first);
    var cols: usize = 0;
    var it: printable.Iterator = .{ .bytes = content };
    while (it.at < content.len) {
        // Printable ASCII, a column each, goes out up to the end of the row at once.
        const rest = content[it.at..];
        const ascii = printable.asciiSafeSpan(rest[0..@min(rest.len, room -| cols)], .{});
        if (ascii > 0) {
            try w.writeAll(rest[0..ascii]);
            it.at += ascii;
            cols += ascii;
            continue;
        }
        const item = it.next() orelse break;
        const cp_cols: usize, const bytes: []const u8 = switch (item) {
            .char => |c| .{ printable.columnsOf(c.cp), c.bytes },
            // Escaped text holds none; one would take a column, shown as the terminal shows it.
            .byte => |b| .{ 1, &[_]u8{b} },
        };
        if (cols + cp_cols > room and cols > 0) {
            try w.writeAll("\n");
            try w.writeAll(next);
            cols = 0;
        }
        try w.writeAll(bytes);
        cols += cp_cols;
    }
    try w.writeAll("\n");
}

/// Whether a field `name` of type `F` holds a time of the wall clock in nanoseconds since 1970:
/// an `i64`, or an optional one, named `X_ns`. Such a time is printed as RFC 3339 in a table,
/// and with `--json` has its RFC 3339 text beside it (`jsonl.timeTextField`): both ask here. A
/// time on the clock that counts only while the Mac is awake names no instant and is printed as
/// it is.
pub fn isWallClock(comptime name: []const u8, comptime F: type) bool {
    if (F != i64 and F != ?i64) return false;
    return std.mem.endsWith(u8, name, "_ns") and std.mem.indexOf(u8, name, "awake") == null;
}

pub fn writeTime(w: *Writer, ns: i64) Error!void {
    var buf: [30]u8 = undefined;
    try w.writeAll(json.rfc3339(&buf, ns));
}

/// Writes a value of the protocol as a person reads it: text as it is, escaped; a text or a
/// list that is empty as `-`; a list joined with commas; `none` for nothing; a time of the wall
/// clock in RFC 3339.
pub fn writeValue(w: *Writer, comptime T: type, v: *const T, comptime name: []const u8) Error!void {
    if (T == api.HistoryId) return w.print("{x:0>32}", .{@backingInt(v.*)});
    if (T == []const u8) {
        if (v.len == 0) return w.writeAll("-");
        return writeEscaped(w, v.*);
    }
    if (comptime isText(T)) {
        if (v.len == 0) return w.writeAll("-");
        return writeEscaped(w, v.slice());
    }
    if (comptime isList(T)) {
        if (v.len == 0) return w.writeAll("-");
        for (v.constSlice(), 0..) |*item, i| {
            if (i > 0) try w.writeAll(", ");
            try writeValue(w, T.Item, item, name);
        }
        return;
    }
    switch (@typeInfo(T)) {
        .void => try w.writeAll("-"),
        .bool => try w.writeAll(if (v.*) "yes" else "no"),
        .int => if (comptime isWallClock(name, T)) try writeTime(w, v.*) else try w.print("{d}", .{v.*}),
        .@"enum" => |e| switch (e.mode) {
            .nonexhaustive => try w.print("{d}", .{@backingInt(v.*)}),
            .exhaustive => try w.writeAll(@tagName(v.*)),
        },
        .optional => |o| if (v.*) |*inner| try writeValue(w, o.child, inner, name) else try w.writeAll("none"),
        .array => |a| if (a.child == u8) {
            try w.printHex(v, .lower);
        } else {
            for (v, 0..) |*item, i| {
                if (i > 0) try w.writeAll(", ");
                try writeValue(w, a.child, item, name);
            }
        },
        .@"struct" => |s| {
            try w.writeAll("{");
            inline for (s.field_names, s.field_types, 0..) |field, F, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(field ++ " ");
                try writeValue(w, F, &@field(v.*, field), field);
            }
            try w.writeAll("}");
        },
        .@"union" => |u| {
            const tag_name = @tagName(api.tagOf(T, v));
            try w.writeAll(tag_name);
            inline for (u.field_names, u.field_types) |field, F| {
                if (std.mem.eql(u8, tag_name, field)) {
                    if (comptime F != void) {
                        try w.writeAll(" ");
                        try writeValue(w, F, api.constCaseOf(T, field, v), field);
                    }
                }
            }
        },
        .type, .noreturn, .comptime_float, .comptime_int, .undefined, .null, .error_union, .error_set, .float, .pointer => @compileError("no text for " ++ @typeName(T)),
        .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => @compileError("no text for " ++ @typeName(T)),
    }
}

/// Whether a field is a list of rows, printed as a table of its own.
fn isRows(comptime F: type) bool {
    return comptime isList(F) and isStruct(F.Item) and !isText(F.Item);
}

/// Writes a struct as one field per line, its name then its value, the values in one column.
/// A field that is a list of rows comes after, as a table under its name.
pub fn writeFields(gpa: std.mem.Allocator, w: *Writer, comptime T: type, v: *const T) (Error || error{OutOfMemory})!void {
    const s = @typeInfo(T).@"struct";
    comptime var width: usize = 0;
    inline for (s.field_names, s.field_types) |name, F| {
        if (!comptime isRows(F)) width = @max(width, name.len);
    }
    inline for (s.field_names, s.field_types) |name, F| {
        if (comptime isRows(F)) continue;
        try w.writeAll(name);
        try w.splatByteAll(' ', width - name.len + 2);
        try writeValue(w, F, &@field(v.*, name), name);
        try w.writeAll("\n");
    }
    inline for (s.field_names, s.field_types) |name, F| {
        if (comptime !isRows(F)) continue;
        const rows = &@field(v.*, name);
        try w.print("\n{s} ({d})\n", .{ name, rows.len });
        var t: Table(F.Item) = .init(gpa);
        defer t.deinit();
        for (rows.constSlice()) |*row| try t.add(row);
        try t.print(w, "none");
    }
}

/// The bytes a cell is made of, and the columns a terminal shows it in.
const Cell = struct { len: usize, shown: usize };

/// The characters a terminal shows in two columns (`East_Asian_Width` wide and full width, the
/// emoji among them), by their ranges.
const wide = [_][2]u21{
    .{ 0x1100, 0x115f },   .{ 0x231a, 0x231b },   .{ 0x2329, 0x232a },   .{ 0x23e9, 0x23ec },   .{ 0x23f0, 0x23f0 },
    .{ 0x23f3, 0x23f3 },   .{ 0x25fd, 0x25fe },   .{ 0x2614, 0x2615 },   .{ 0x2648, 0x2653 },   .{ 0x267f, 0x267f },
    .{ 0x2693, 0x2693 },   .{ 0x26a1, 0x26a1 },   .{ 0x26aa, 0x26ab },   .{ 0x26bd, 0x26be },   .{ 0x26c4, 0x26c5 },
    .{ 0x26ce, 0x26ce },   .{ 0x26d4, 0x26d4 },   .{ 0x26ea, 0x26ea },   .{ 0x26f2, 0x26f3 },   .{ 0x26f5, 0x26f5 },
    .{ 0x26fa, 0x26fa },   .{ 0x26fd, 0x26fd },   .{ 0x2705, 0x2705 },   .{ 0x270a, 0x270b },   .{ 0x2728, 0x2728 },
    .{ 0x274c, 0x274c },   .{ 0x274e, 0x274e },   .{ 0x2753, 0x2755 },   .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },
    .{ 0x27b0, 0x27b0 },   .{ 0x27bf, 0x27bf },   .{ 0x2b1b, 0x2b1c },   .{ 0x2b50, 0x2b50 },   .{ 0x2b55, 0x2b55 },
    .{ 0x2e80, 0x303e },   .{ 0x3041, 0xa4cf },   .{ 0xa960, 0xa97f },   .{ 0xac00, 0xd7a3 },   .{ 0xf900, 0xfaff },
    .{ 0xfe30, 0xfe6f },   .{ 0xff00, 0xff60 },   .{ 0xffe0, 0xffe6 },   .{ 0x1f004, 0x1f004 }, .{ 0x1f0cf, 0x1f0cf },
    .{ 0x1f18e, 0x1f18e }, .{ 0x1f191, 0x1f19a }, .{ 0x1f200, 0x1f320 }, .{ 0x1f32d, 0x1f335 }, .{ 0x1f337, 0x1f37c },
    .{ 0x1f37e, 0x1f393 }, .{ 0x1f3a0, 0x1f3ca }, .{ 0x1f3cf, 0x1f3d3 }, .{ 0x1f3e0, 0x1f3f0 }, .{ 0x1f3f4, 0x1f3f4 },
    .{ 0x1f3f8, 0x1f43e }, .{ 0x1f440, 0x1f440 }, .{ 0x1f442, 0x1f4fc }, .{ 0x1f4ff, 0x1f53d }, .{ 0x1f54b, 0x1f54e },
    .{ 0x1f550, 0x1f567 }, .{ 0x1f57a, 0x1f57a }, .{ 0x1f595, 0x1f596 }, .{ 0x1f5a4, 0x1f5a4 }, .{ 0x1f5fb, 0x1f64f },
    .{ 0x1f680, 0x1f6c5 }, .{ 0x1f6cc, 0x1f6cc }, .{ 0x1f6d0, 0x1f6d2 }, .{ 0x1f6d5, 0x1f6d7 }, .{ 0x1f6dc, 0x1f6df },
    .{ 0x1f6eb, 0x1f6ec }, .{ 0x1f6f4, 0x1f6fc }, .{ 0x1f7e0, 0x1f7eb }, .{ 0x1f7f0, 0x1f7f0 }, .{ 0x1f90c, 0x1f93a },
    .{ 0x1f93c, 0x1f945 }, .{ 0x1f947, 0x1f9ff }, .{ 0x1fa70, 0x1faff }, .{ 0x20000, 0x3fffd },
};

/// The marks a terminal shows on the character before them, in no column of their own: those of
/// the scripts most used, by their ranges.
const marks = [_][2]u21{
    .{ 0x0300, 0x036f }, .{ 0x0483, 0x0489 }, .{ 0x0591, 0x05bd }, .{ 0x05bf, 0x05bf }, .{ 0x05c1, 0x05c2 }, .{ 0x05c4, 0x05c5 },
    .{ 0x0610, 0x061a }, .{ 0x064b, 0x065f }, .{ 0x0670, 0x0670 }, .{ 0x06d6, 0x06dc }, .{ 0x06df, 0x06e4 }, .{ 0x0900, 0x0902 },
    .{ 0x093c, 0x093c }, .{ 0x0941, 0x0948 }, .{ 0x094d, 0x094d }, .{ 0x0e31, 0x0e31 }, .{ 0x0e34, 0x0e3a }, .{ 0x0e47, 0x0e4e },
    .{ 0x1ab0, 0x1aff }, .{ 0x1dc0, 0x1dff }, .{ 0x20d0, 0x20ff }, .{ 0x302a, 0x302d }, .{ 0x3099, 0x309a }, .{ 0xfe20, 0xfe2f },
};

fn among(cp: u21, ranges: []const [2]u21) bool {
    for (ranges) |r| {
        if (cp >= r[0] and cp <= r[1]) return true;
    }
    return false;
}

/// The columns a terminal shows `bytes` in, once escaped. Unlike `printable.columnsOf`, which is
/// the most a character may take, so that no row is too long, this is what it takes: the cells
/// of a table line up by it.
fn shownColumns(bytes: []const u8) usize {
    var cols: usize = 0;
    var it: printable.Iterator = .{ .bytes = bytes };
    while (true) {
        cols += it.plain(.{}).len;
        cols += switch (it.next() orelse return cols) {
            .byte => 1,
            .char => |c| if (among(c.cp, &marks)) 0 else if (among(c.cp, &wide)) 2 else 1,
        };
    }
}

/// Flat byte-buffer column layout shared by `Table` and panel `Grid`: every cell is rendered
/// into one contiguous byte buffer, with its byte length kept in `lens`, avoiding per-cell heap
/// allocations.
const CellGrid = struct {
    gpa: std.mem.Allocator,
    bytes: Writer.Allocating,
    cells: std.ArrayList(Cell) = .empty,
    cols: usize,

    fn init(gpa: std.mem.Allocator, cols: usize) CellGrid {
        return .{ .gpa = gpa, .bytes = .init(gpa), .cols = cols };
    }

    fn deinit(self: *CellGrid) void {
        self.bytes.deinit();
        self.cells.deinit(self.gpa);
    }

    fn rows(self: *const CellGrid) usize {
        return self.cells.items.len / self.cols;
    }

    fn beginCell(self: *CellGrid) usize {
        return self.bytes.written().len;
    }

    fn endCell(self: *CellGrid, start: usize) error{OutOfMemory}!void {
        const cell = self.bytes.written()[start..];
        try self.cells.append(self.gpa, .{ .len = cell.len, .shown = shownColumns(cell) });
    }

    fn printWithWidths(self: *const CellGrid, w: *Writer, widths: []usize, headers: ?[]const []const u8, indent: []const u8) Error!void {
        @memset(widths, 0);
        if (headers) |hs| for (hs, 0..) |h, j| {
            widths[j] = h.len;
        };
        for (self.cells.items, 0..) |cell, k| widths[k % self.cols] = @max(widths[k % self.cols], cell.shown);
        if (headers) |hs| for (hs, 0..) |h, j| try cellOut(w, h, widths[j] - h.len, j == 0, j + 1 == self.cols, indent);
        const raw = self.bytes.writer.buffer[0..self.bytes.writer.end];
        var off: usize = 0;
        for (self.cells.items, 0..) |cell, k| {
            const j = k % self.cols;
            try cellOut(w, raw[off .. off + cell.len], widths[j] - cell.shown, j == 0, j + 1 == self.cols, indent);
            off += cell.len;
        }
    }

    fn printDynamic(self: *const CellGrid, w: *Writer, indent: []const u8) (Error || error{OutOfMemory})!void {
        var stack_widths: [32]usize = undefined;
        const widths = if (self.cols <= stack_widths.len)
            stack_widths[0..self.cols]
        else
            try self.gpa.alloc(usize, self.cols);
        defer if (self.cols > stack_widths.len) self.gpa.free(widths);
        try self.printWithWidths(w, widths, null, indent);
    }

    fn addPanelValue(self: *CellGrid, v: std.json.Value, unpriced: ?i64) error{OutOfMemory}!void {
        const start = self.beginCell();
        writePanelValue(&self.bytes.writer, v) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        if (unpriced) |n| if (n > 0) {
            self.bytes.writer.print(" ({d} not priced)", .{n}) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
            };
        };
        try self.endCell(start);
    }

    fn addEscapedText(self: *CellGrid, t: []const u8) error{OutOfMemory}!void {
        const start = self.beginCell();
        writeEscaped(&self.bytes.writer, t) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        try self.endCell(start);
    }

    fn cellOut(w: *Writer, cell: []const u8, pad: usize, first: bool, last: bool, indent: []const u8) Error!void {
        if (first and indent.len > 0) try w.writeAll(indent);
        try w.writeAll(cell);
        if (last) return w.writeAll("\n");
        try w.splatByteAll(' ', pad + 2);
    }
};

/// Rows of a table, rendered as they come and printed at the end with each column as wide as
/// its widest cell. Its columns are the row's fields, named as `--json` names them.
pub fn Table(comptime Row: type) type {
    return struct {
        const Self = @This();
        const names = std.meta.fieldNames(Row);

        grid: CellGrid,

        pub fn init(gpa: std.mem.Allocator) Self {
            return .{ .grid = .init(gpa, names.len) };
        }

        pub fn deinit(self: *Self) void {
            self.grid.deinit();
        }

        pub fn rows(self: *const Self) usize {
            return self.grid.rows();
        }

        pub fn add(self: *Self, row: *const Row) error{OutOfMemory}!void {
            inline for (names) |name| {
                const start = self.grid.beginCell();
                writeValue(&self.grid.bytes.writer, @FieldType(Row, name), &@field(row.*, name), name) catch |err| switch (err) {
                    // The writer writes into memory: it fails only when there is none.
                    error.WriteFailed => return error.OutOfMemory,
                };
                try self.grid.endCell(start);
            }
        }

        /// Prints the table, or `empty` alone when it has no row.
        pub fn print(self: *const Self, w: *Writer, empty: []const u8) Error!void {
            if (self.rows() == 0) {
                try w.print("{s}\n", .{empty});
                return;
            }
            var widths: [names.len]usize = undefined;
            try self.grid.printWithWidths(w, &widths, names, "");
        }
    };
}

/// The machine whose engine answered, which is where a port is opened and a link shown: this
/// one, or a registered server, by its name.
pub const Machine = struct {
    server: ?[]const u8 = null,

    pub fn format(self: Machine, w: *Writer) Error!void {
        const name = self.server orelse return w.writeAll("your Mac");
        try w.print("the server {s}", .{name});
    }

    /// What a command given to be run is written with, after its words, to reach this machine's
    /// engine.
    pub fn flag(self: Machine) Flag {
        return .{ .server = self.server };
    }

    pub const Flag = struct {
        server: ?[]const u8,

        pub fn format(self: Flag, w: *Writer) Error!void {
            if (self.server) |name| try w.print(" --server {s}", .{name});
        }
    };
};

/// What the engine accepted of a call, as a sentence.
pub fn writeAccepted(w: *Writer, a: *const api.Accepted, on: Machine) Error!void {
    switch (a.*) {
        .unchanged => try w.writeAll("Nothing was started: it already is so.\n"),
        .extension_removed => |*x| {
            try w.writeAll("Removed extension ");
            try writeEscaped(w, x.id.slice());
            try w.writeAll(": Ravine no longer keeps it.\n");
        },
        .op => |op| try w.print("Started operation {d}. ravine engine follow{f} shows when it ends.\n", .{ @backingInt(op), on.flag() }),
        .computer => |x| try w.print("Started operation {d}: computer {d} is being made.\n", .{ @backingInt(x.op), @backingInt(x.computer) }),
        .secret => |*x| {
            try w.print("Added secret {d}, ", .{@backingInt(x.secret)});
            try writeEscaped(w, x.name.slice());
            try w.writeAll(", which Ravine sends only to ");
            try writeValue(w, api.SecretHosts, &x.allowed_hosts, "allowed_hosts");
            try w.writeAll(".\n");
        },
        .attachment => |*x| {
            try w.print("Started operation {d}: computer {d} sees secret {d} as the placeholder ", .{ @backingInt(x.op), @backingInt(x.computer), @backingInt(x.secret) });
            try writeEscaped(w, x.placeholder.slice());
            try w.writeAll(".\n");
        },
        .checkpoint => |x| try w.print("Started operation {d}: checkpoint {d} is being taken.\n", .{ @backingInt(x.op), @backingInt(x.checkpoint) }),
        .link => |x| try w.print("Started operation {d}: link {d} opens in the browser of {f}.\n", .{ @backingInt(x.op), @backingInt(x.link), on }),
        .link_callback => |x| try w.print("Started operation {d}: link {d} opens in the browser of {f}, and port {d}, at {d} there, takes its one response.\n", .{ @backingInt(x.op), @backingInt(x.link), on, @backingInt(x.port), x.host_port }),
        .link_denied => |link| try w.print("Denied link {d}.\n", .{@backingInt(link)}),
        .port => |x| try w.print("Started operation {d}: port {d} opens at {d} on {f}.\n", .{ @backingInt(x.op), @backingInt(x.port), x.host_port, on }),
        .ask_dismissed => |x| try w.print("Set aside line {d} of computer {d}'s ask.\n", .{ x.line, @backingInt(x.computer) }),
        .ports_granted => |x| {
            try w.print("Pre-granted ", .{});
            try writeRange(w, x);
            try w.print(" of computer {d}: each it listens on opens on {f}.\n", .{ @backingInt(x.computer), on });
        },
        .ports_revoked => |x| {
            try w.print("Revoked ", .{});
            try writeRange(w, x);
            try w.print(" of computer {d}: the ports it opened close.\n", .{@backingInt(x.computer)});
        },
    }
}

fn writeRange(w: *Writer, r: api.PortRange) Error!void {
    if (r.first == r.last) return w.print("port {d}", .{r.first});
    try w.print("ports {d}-{d}", .{ r.first, r.last });
}

/// A port opened on the machine `on`, as `ports list` shows it: what it reaches, its state, where
/// it is reached and who granted it. A server's port is on the server's own loopback, so it has
/// no address here, where the same number is another program's. On this machine only a forward has an address of its own: the preview proxy is
/// the port previews pass through, and a sign-in's callback takes its one response on the
/// port its link named.
pub fn writePort(w: *Writer, p: *const api.PortRow, on: Machine) Error!void {
    const computer = @backingInt(p.computer);
    try w.print("Port {d}, computer {d}: ", .{ @backingInt(p.id), computer });
    const state = @tagName(p.state);
    switch (p.kind) {
        .forward => if (on.server == null)
            try w.print("port {d}, {s}, at http://{d}.c{d}.localhost:{d}", .{ p.guest_port, state, p.guest_port, computer, p.host_port })
        else
            try w.print("port {d}, {s}, on port {d} of {f}", .{ p.guest_port, state, p.host_port, on }),
        .preview => try w.print("preview proxy, {s}, on port {d} of {f}", .{ state, p.host_port, on }),
        .oneshot_callback => try w.print("sign-in callback, {s}, on port {d} of {f}", .{ state, p.host_port, on }),
    }
    try w.writeAll(switch (p.granted_by) {
        .link => ", for a link you approved.\n",
        .you => ", opened by you.\n",
        .pre_grant => ", opened by your pre-grant.\n",
    });
}

/// A port a computer reports it listens on: unverified, as every report. One passed over is
/// never opened again by a pre-grant until you grant it again: the engine keeps that you closed
/// its port or that its open failed, not which.
pub fn writeListener(w: *Writer, l: *const api.ListenerRow) Error!void {
    try w.print("Computer {d} reports it listens on port {d}", .{ @backingInt(l.computer), l.port });
    if (l.loopback_only) try w.writeAll(", on loopback only");
    if (l.passed) try w.writeAll(", not opened again by a pre-grant: you closed it, or its open failed");
    try w.writeAll(" (unverified).\n");
}

/// A range of ports you pre-granted.
pub fn writeGrant(w: *Writer, r: api.PortRange) Error!void {
    try w.print("Computer {d}: ", .{@backingInt(r.computer)});
    try writeRange(w, r);
    try w.writeAll(" pre-granted.\n");
}

// ---------------------------------------------------------------------------------------------
// The record and receipts: facts, reports and gaps never look alike
// ---------------------------------------------------------------------------------------------

/// How a line is marked: what Ravine saw, what a program inside told it, what the record is
/// missing, or what the matcher makes of a line, which is never in the record itself.
pub const Mark = enum {
    fact,
    report,
    gap,
    opinion,

    /// The words that start each row of the line, all as wide.
    pub fn words(m: Mark) []const u8 {
        return switch (m) {
            .fact => "fact                ",
            .report => "report, unverified  ",
            .gap => "gap                 ",
            .opinion => "opinion             ",
        };
    }
};

/// The mark of a line by what it says it is, as `api.StoredKind.shown` sorts it. A report is a
/// report whatever its kind; a line that says neither `fact` nor `report`, names no kind, names
/// a kind no reader knows, or names an engine event while its source is not the engine, is never
/// shown as a fact.
pub fn markOf(is: ?[]const u8, kind: ?[]const u8, from_engine: bool) Mark {
    return markOfReason(is, kind, null, from_engine);
}

/// As `markOf`, for a line whose field `reason` is `reason`: a gap of the disk is one only when its
/// reason is a loss (`api.StoredKind.diskGapIsLoss`).
fn markOfReason(is: ?[]const u8, kind: ?[]const u8, reason: ?[]const u8, from_engine: bool) Mark {
    const said = is orelse return .report;
    if (!std.mem.eql(u8, said, "fact")) return .report;
    const k = kind orelse return .report;
    return switch (api.StoredKind.of(k).ofReason(reason).shown(false, from_engine)) {
        .fact => .fact,
        .report => .report,
        .gap => .gap,
    };
}

/// The fields every record line has, which the start of its printed line already says.
const common_fields = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind" };

/// Writes one line of the record, as the engine stores it, for a person:
/// `fact                #12  2026-11-30T09:00:00.000000000Z  host_reached  host "pypi.org"`, in
/// rows of at most `width` columns, each starting with what the line is. A line that does not
/// read as a record line is printed escaped, marked as a report: never as a fact.
pub fn writeRecordLine(gpa: std.mem.Allocator, w: *Writer, raw: []const u8, width: usize) (Error || error{OutOfMemory})!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try writeRecordLineWith(&arena, w, raw, width);
}

/// `writeRecordLine` with memory the caller keeps from one line to the next.
pub fn writeRecordLineWith(arena: *std.heap.ArenaAllocator, w: *Writer, raw: []const u8, width: usize) (Error || error{OutOfMemory})!void {
    try writeMarkedLine(arena, w, raw, width, writeLineContent);
}

/// Writes one line of matcher opinions (`opinions.jsonl`), always marked as an opinion (never as
/// a fact), distinguishing fact attributions from report match/mismatch verdicts.
pub fn writeOpinionLineWith(arena: *std.heap.ArenaAllocator, w: *Writer, raw: []const u8, width: usize) (Error || error{OutOfMemory})!void {
    try writeMarkedLine(arena, w, raw, width, writeOpinionContent);
}

/// Writes what `writeContent` makes of `raw` in rows that each start with the mark it returns.
/// A line of the usual length is read in memory of the stack; `arena` holds what is over, and
/// is let go after each line.
fn writeMarkedLine(arena: *std.heap.ArenaAllocator, w: *Writer, raw: []const u8, width: usize, comptime writeContent: fn (std.mem.Allocator, *Writer, []const u8) (Error || error{OutOfMemory})!Mark) (Error || error{OutOfMemory})!void {
    defer _ = arena.reset(.free_all);
    var stack_buf: [4096]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&stack_buf, arena.allocator());
    const a = bfa.allocator();
    var content: Writer.Allocating = .init(a);
    const mark = writeContent(a, &content.writer, raw) catch |err| switch (err) {
        // The writer writes into memory: it fails only when there is none.
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    try writeRows(w, mark.words(), mark.words(), content.written(), width);
}

/// The deepest nesting of lists and objects an answer of the engine's or a line of the record is
/// read with, as the app reads them. An engine's own nest a few levels.
const nesting_max = 64;

/// Whether the JSON `raw` nests deeper than `nesting_max`. A value read is written by a function
/// that calls itself for each level, and a server that is no longer honest could answer with one
/// deep enough to run out of stack.
pub fn nestsTooDeep(raw: []const u8) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (raw) |b| {
        if (in_string) {
            if (escaped) escaped = false else if (b == '\\') escaped = true else if (b == '"') in_string = false;
            continue;
        }
        if (b == '"') {
            in_string = true;
        } else if (b == '[' or b == '{') {
            depth += 1;
            if (depth > nesting_max) return true;
        } else if (b == ']' or b == '}') depth -|= 1;
    }
    return false;
}

/// The object a line of JSON holds, or null when it does not read as one.
fn objectOfLine(arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!?std.json.ObjectMap {
    if (nestsTooDeep(raw)) return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow, error.InvalidCharacter, error.UnexpectedToken, error.InvalidNumber, error.InvalidEnumTag => return null,
        error.DuplicateField, error.UnknownField, error.MissingField, error.LengthMismatch, error.SyntaxError => return null,
        error.UnexpectedEndOfInput, error.BufferUnderrun, error.ValueTooLong => return null,
    };
    return objectOf(value);
}

/// What an opinion gives of the line it is about.
const OpinionTarget = struct { source: ?std.json.Value, count: ?std.json.Value, number: ?std.json.Value };

/// Writes which line of the record an opinion is about: its source, its count and its number, all
/// three, or it is about none. An older helper names no source; its number is then written alone,
/// as `old_name`, for nothing says whose it is.
fn writeOpinionTarget(arena: std.mem.Allocator, w: *Writer, at: OpinionTarget, old_name: []const u8) (Error || error{OutOfMemory})!void {
    const number = at.number orelse return w.writeAll("  ");
    const none = if (countOf(number)) |n| n == 0 else false;
    if (none or (at.source != null and at.count == null)) {
        try w.writeAll(" (no line in the record)  ");
        return;
    }
    if (stringOf(at.source)) |source| {
        try w.writeAll(" (");
        try writeEscaped(w, source);
        if (at.count) |count| {
            try w.writeAll(", count ");
            try writeJsonValue(arena, w, count);
        }
        try w.writeAll(", n ");
    } else {
        try w.print(" ({s}=", .{old_name});
    }
    try writeJsonValue(arena, w, number);
    try w.writeAll(")  ");
}

fn writeOpinionContent(arena: std.mem.Allocator, w: *Writer, raw: []const u8) (Error || error{OutOfMemory})!Mark {
    const obj = try objectOfLine(arena, raw) orelse {
        try writeUnread(w, raw);
        return .opinion;
    };
    if (obj.get("report_index")) |ri| {
        try w.writeAll("report #");
        try writeJsonValue(arena, w, ri);
        try writeOpinionTarget(arena, w, .{ .source = obj.get("report_source"), .count = obj.get("report_count"), .number = obj.get("report_n") }, "n");
    } else if (obj.get("fact_index")) |fi| {
        try w.writeAll("fact #");
        try writeJsonValue(arena, w, fi);
        try writeOpinionTarget(arena, w, .{ .source = obj.get("fact_source"), .count = obj.get("fact_count"), .number = obj.get("fact_line") }, "line");
    }
    if (obj.get("opinion")) |op| {
        switch (op) {
            .string => |s| {
                if (std.mem.eql(u8, s, "matched")) {
                    try w.writeAll("matched (still unverified)");
                } else if (std.mem.eql(u8, s, "mismatch")) {
                    try w.writeAll("MISMATCH (disagrees with facts)");
                } else {
                    try writeEscaped(w, s);
                }
            },
            .null, .bool, .integer, .float, .number_string, .array, .object => try writeJsonValue(arena, w, op),
        }
    } else try w.writeAll("?");
    return .opinion;
}

/// Writes what follows a record line's mark: `#12  <time>  <kind>  <fields>`, its text values
/// quoted, everything escaped. Returns the line's mark.
fn writeLineContent(arena: std.mem.Allocator, w: *Writer, raw: []const u8) (Error || error{OutOfMemory})!Mark {
    const obj = try objectOfLine(arena, raw) orelse {
        try writeUnread(w, raw);
        return .report;
    };
    const is = stringOf(obj.get("is"));
    const kind = stringOf(obj.get("kind"));
    try w.writeAll("#");
    if (obj.get("seq")) |seq| try writeJsonValue(arena, w, seq) else try w.writeAll("?");
    try w.writeAll("  ");
    try writeEscaped(w, stringOf(obj.get("time")) orelse "?");
    try w.writeAll("  ");
    try writeEscaped(w, kind orelse "?");
    var first = true;
    var it = obj.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const common = for (common_fields) |c| {
            if (std.mem.eql(u8, c, name)) break true;
        } else false;
        if (common) continue;
        try w.writeAll(if (first) "  " else ", ");
        first = false;
        try writeEscaped(w, name);
        try w.writeAll(" ");
        try writeJsonValue(arena, w, entry.value_ptr.*);
    }
    return markOfReason(is, kind, stringOf(obj.get("reason")), json.isEngineSource(obj));
}

fn writeUnread(w: *Writer, raw: []const u8) Error!void {
    try w.writeAll("a line that does not read: ");
    try writeEscaped(w, raw);
}

/// A JSON value of a record line: a string quoted and escaped; anything else as compact JSON,
/// with its strings escaped as JSON escapes them.
fn writeJsonValue(arena: std.mem.Allocator, w: *Writer, v: std.json.Value) (Error || error{OutOfMemory})!void {
    switch (v) {
        .string => |s| try writeQuoted(w, s),
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try std.json.Stringify.value(f, .{}, w),
        .number_string, .array, .object => {
            var aw: Writer.Allocating = .init(arena);
            std.json.Stringify.value(v, .{}, &aw.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
            };
            try printable.writeSafeJson(w, aw.written());
        },
    }
}

/// Writes one fact of a receipt, in rows of at most `width` columns: the first starts with its
/// kind, the others are indented as far.
fn writeFactRows(w: *Writer, kind: api.FactKind, text: []const u8, width: usize) Error!void {
    // `  host_reached  `: the longest kind, and the room around it.
    const label_width = 16;
    var head: [label_width]u8 = @splat(' ');
    const name = @tagName(kind);
    @memcpy(head[2..][0..name.len], name);
    const indent: [label_width]u8 = @splat(' ');
    var content_buf: [2048]u8 = undefined;
    var content: Writer = .fixed(&content_buf);
    writeEscaped(&content, text) catch |err| switch (err) {
        // A fact is cut to what the protocol carries; escaped, the most it takes fits.
        error.WriteFailed => {},
    };
    try writeRows(w, &head, &indent, content.buffered(), width);
}

/// Writes the facts of one kind of a receipt, facts or gaps, under their heading. When the
/// receipt does not list all its facts, a heading with none under it says so of those listed.
fn writeFactSection(w: *Writer, r: *const api.Receipt, gaps: bool, width: usize) Error!void {
    var shown: usize = 0;
    for (r.facts.constSlice()) |*f| {
        const is_gap = switch (f.kind) {
            .gap => true,
            .model_call, .tool_call, .file_change, .host_reached => false,
        };
        if (is_gap != gaps) continue;
        shown += 1;
        try writeFactRows(w, f.kind, f.text.slice(), width);
    }
    if (shown == 0) try w.writeAll(if (r.omitted_facts > 0) "  none among those listed\n" else "  none\n");
}

/// Writes a receipt: what it spans, then its facts, which Ravine saw from outside the computer,
/// and apart from them its gaps, what the record is missing, every row at most `width` columns.
/// When the receipt lists only part of its facts, a note after both says how many it does not
/// list, and the command that exports them all, the receipt named as `target` names it and the
/// machine as `on`.
pub fn writeReceipt(w: *Writer, r: *const api.Receipt, target: *const api.ReceiptGet, width: usize, on: Machine) Error!void {
    const s = &r.summary;
    try w.print("Receipt {d} of computer {d}, ", .{ @backingInt(s.id), @backingInt(s.computer) });
    if (s.from) |from| try w.print("from checkpoint {d}", .{@backingInt(from)}) else try w.writeAll("from the start");
    if (s.to) |to| try w.print(" to checkpoint {d}\n", .{@backingInt(to)}) else try w.writeAll(" to now\n");
    try w.writeAll("title    ");
    try writeEscaped(w, s.title.slice());
    try w.writeAll("\nstarted  ");
    try writeTime(w, s.started_ns);
    try w.writeAll("\nended    ");
    try writeTime(w, s.ended_ns);
    try w.writeAll("\n\nFacts, which Ravine saw from outside the computer:\n");
    try writeFactSection(w, r, false, width);
    try w.writeAll("\nGaps, what the record is missing:\n");
    try writeFactSection(w, r, true, width);
    if (r.omitted_facts == 0) return;
    const listed: u64 = r.facts.len;
    const omitted: u64 = r.omitted_facts;
    try w.print("\nNot shown: {d} more {s}. This receipt lists {d} of {d}; the export holds them all:\n", .{
        omitted, if (omitted == 1) "fact" else "facts", listed, listed + omitted,
    });
    switch (target.*) {
        .by_id => |id| try w.print("  ravine receipts export {d}{f}\n", .{ @backingInt(id), on.flag() }),
        .between => |b| try w.print("  ravine receipts export --computer {d} --from {d} --to {d}{f}\n", .{ @backingInt(b.computer), @backingInt(b.from), @backingInt(b.to), on.flag() }),
    }
}

/// Writes what the record is missing of the files a diff lists, under them, as a receipt's gaps:
/// a file that differs may be in none of its rows.
pub fn writeDiffGaps(w: *Writer, r: *const api.Receipt, width: usize) Error!void {
    if (r.facts.len == 0) return;
    try w.writeAll("\nGaps, what the record is missing: files that differ may not be listed.\n");
    try writeFactSection(w, r, true, width);
    if (r.omitted_facts > 0) try w.print("  and {d} more\n", .{r.omitted_facts});
}

// ---------------------------------------------------------------------------------------------
// Following
// ---------------------------------------------------------------------------------------------

pub fn writeFollowStart(w: *Writer, history: api.HistoryId, seq: api.EventSeq) Error!void {
    try w.print("Following the engine from event {d} of history {x:0>32}. Ctrl-C stops.\n", .{ @backingInt(seq), @backingInt(history) });
}

pub fn writeEvent(w: *Writer, r: *const api.EventRecord) Error!void {
    try w.print("#{d}  ", .{@backingInt(r.seq)});
    try writeValue(w, api.Event, &r.event, "event");
    try w.writeAll("\n");
}

pub fn writeResync(w: *Writer, history: api.HistoryId, seq: api.EventSeq) Error!void {
    try w.print("resync: some events were not received. Following again from the whole state, at event {d} of history {x:0>32}.\n", .{ @backingInt(seq), @backingInt(history) });
}

// ---------------------------------------------------------------------------------------------
// Files imported from your Mac
// ---------------------------------------------------------------------------------------------

/// A count with its thousands separated by commas: `1,204`.
pub fn writeCount(w: *Writer, n: u64) Error!void {
    var digits: [20]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}", .{n}) catch |err| switch (err) {
        // Twenty digits hold every u64.
        error.NoSpaceLeft => return w.print("{d}", .{n}),
    };
    for (text, 0..) |c, i| {
        if (i > 0 and (text.len - i) % 3 == 0) try w.writeByte(',');
        try w.writeByte(c);
    }
}

/// A size in decimal units, one decimal past bytes: `512 bytes`, `38.2 MB`.
pub fn writeSize(w: *Writer, bytes: u64) Error!void {
    const units = [_][]const u8{ "kB", "MB", "GB", "TB", "PB", "EB" };
    if (bytes < 1000) return w.print("{d} {s}", .{ bytes, if (bytes == 1) "byte" else "bytes" });
    var tenths: u64 = bytes / 100;
    var unit: usize = 0;
    while (tenths >= 10_000 and unit + 1 < units.len) : (unit += 1) tenths /= 1000;
    try w.print("{d}.{d} {s}", .{ tenths / 10, tenths % 10, units[unit] });
}

/// `n` and the word for one, or for several.
fn writeCounted(w: *Writer, n: u64, one: []const u8, several: []const u8) Error!void {
    try writeCount(w, n);
    try w.print(" {s}", .{if (n == 1) one else several});
}

/// Where an import lands in the computer, as a path in its home: `~/app`.
fn writeDest(w: *Writer, spec: *const api.ImportSpec) Error!void {
    try w.writeAll("~/");
    try writeEscaped(w, spec.dest.slice());
}

/// Writes `items`, each with its count, between commas and `last` before the last, those counted
/// none left out.
const Counted = struct { n: u64, one: []const u8, several: []const u8 };

fn writeList(w: *Writer, items: []const Counted, comptime last: []const u8) Error!usize {
    var given: usize = 0;
    for (items) |item| given += @intFromBool(item.n > 0);
    var said: usize = 0;
    for (items) |item| {
        if (item.n == 0) continue;
        if (said > 0) try w.writeAll(if (said + 1 == given) last else ", ");
        try writeCounted(w, item.n, item.one, item.several);
        said += 1;
    }
    return said;
}

/// What an import that ended done sent and left behind, as your Mac counted it, and where the
/// computer reports the copy in place.
pub fn writeImported(w: *Writer, line: *const api.FilesImported) Error!void {
    const sum = line.summary orelse {
        try w.writeAll("The computer reports the copy in place at ");
        try writeDest(w, &line.spec);
        return w.writeAll(".\n");
    };
    try w.writeAll("Your Mac sent ");
    var said = try writeList(w, &[_]Counted{
        .{ .n = sum.files, .one = "file", .several = "files" },
        .{ .n = sum.dirs, .one = "folder", .several = "folders" },
        .{ .n = sum.links, .one = "link", .several = "links" },
    }, " and ");
    if (said == 0) try w.writeAll("nothing");
    try w.writeAll(" (");
    try writeSize(w, sum.bytes);
    try w.writeAll("). The computer reports them in place at ");
    try writeDest(w, &line.spec);
    try w.writeAll(".\n");
    // What the filters kept on your Mac, each kind once.
    const kept = [_]Counted{
        .{ .n = sum.skipped_env, .one = "env file", .several = "env files" },
        .{ .n = sum.skipped_ignored, .one = "Git-ignored", .several = "Git-ignored" },
        .{ .n = sum.skipped_links_outside, .one = "link to outside the folder", .several = "links to outside the folder" },
        .{ .n = sum.skipped_special, .one = "special file", .several = "special files" },
        .{ .n = sum.skipped_unreadable, .one = "unreadable", .several = "unreadable" },
    };
    var any = false;
    for (kept) |k| any = any or k.n > 0;
    if (any) {
        try w.writeAll("Left on your Mac: ");
        said = try writeList(w, &kept, ", ");
        try w.writeAll(".\n");
    }
    // A repository sent comes with its whole history.
    if (sum.repositories > 0) {
        try writeCounted(w, sum.repositories, "Git repository", "Git repositories");
        try w.print(": {s} history (.git) is copied whole.\n", .{if (sum.repositories == 1) "its" else "their"});
    }
    if (sum.credentials_removed > 0) {
        try writeCounted(w, sum.credentials_removed, "credential was", "credentials were");
        try w.writeAll(" taken out of the copied Git config.\n");
    }
    if (sum.remotes_rewritten > 0) {
        try writeCounted(w, sum.remotes_rewritten, "SSH Git remote was", "SSH Git remotes were");
        try w.writeAll(" rewritten to HTTPS in the copy.\n");
    }
    if (sum.ssh_remotes > sum.remotes_rewritten) {
        const n = sum.ssh_remotes - sum.remotes_rewritten;
        try writeCounted(w, n, "Git remote uses", "Git remotes use");
        // One with no https address stays as it is, whatever was asked.
        const how = if (line.spec.https_remotes) "Run" else "Import again with --https-remotes, or run";
        try w.print(" SSH; the computer has no key for {s}. {s} git remote set-url inside.\n", .{ if (n == 1) "it" else "them", how });
    }
    if (sum.attempts > 1) try w.print("Your Mac sent the copy {d} times: an earlier try was cut.\n", .{sum.attempts});
}

/// Why an import, or a copy-in, placed nothing, naming the place: one sentence.
pub fn writeImportFailed(w: *Writer, line: *const api.FilesImported) Error!void {
    const code = switch (line.outcome) {
        .failed => |code| code,
        .done => return writeImported(w, line),
    };
    switch (code) {
        .destination_exists => {
            try writeDest(w, &line.spec);
            try w.writeAll(" already exists in the computer: nothing was replaced.");
        },
        .source_changed => {
            try w.writeAll("A file changed on your Mac while it was copied: nothing was placed at ");
            try writeDest(w, &line.spec);
            try w.writeAll(". Import again.");
        },
        .source_unreadable => {
            try writeEscaped(w, line.spec.source.slice());
            try w.writeAll(" cannot be read on your Mac: nothing was copied.");
        },
        .import_too_large => {
            try writeEscaped(w, line.spec.source.slice());
            try w.writeAll(" holds too much to copy: an import takes at most 200,000 items and 16 GiB, paths of 1,024 bytes and folders 64 deep.");
        },
        .guest_disk_full => {
            try w.writeAll("The computer's disk has too little room for ");
            try writeEscaped(w, line.spec.source.slice());
            try w.writeAll(": nothing was placed.");
        },
        .nothing_to_import => {
            try writeEscaped(w, line.spec.source.slice());
            try w.writeAll(" is itself an env file or Git-ignored: give --include-env or --include-ignored to send it.");
        },
        .outcome_unknown => {
            try w.writeAll("Whether the copy is in place at ");
            try writeDest(w, &line.spec);
            try w.writeAll(" is not known: look in the computer before you import again.");
        },
        .invalid_state => try w.writeAll("The computer's setup or start did not leave it running, so nothing was copied."),
        .driver_failed => {
            try w.writeAll("The copy into ");
            try writeDest(w, &line.spec);
            try w.writeAll(" failed: nothing was placed.");
        },
        .engine_unreachable,
        .version_unsupported,
        .unauthenticated,
        .invalid_input,
        .session_evicted,
        .number_too_low,
        .content_differs,
        .source_full,
        .table_full,
        .record_behind,
        .not_allowed,
        .disk_too_small,
        .unknown_computer,
        .operation_under_way,
        .computer_running,
        .invalid_host,
        .duplicate_secret_name,
        .empty_hosts,
        .unknown_secret,
        .unknown_checkpoint,
        .unknown_link,
        .port_busy,
        .expired,
        .unknown_port,
        .not_supported_in_mvp,
        .unknown_receipt,
        .write_failed,
        .state_damaged,
        .log_damaged,
        .changed_since_shown,
        .unknown_extension,
        .shipped_with_ravine,
        .extension_enabled,
        .manifest_refused,
        .already_imported,
        .extension_installed,
        .extension_not_installed,
        .rule_id_taken,
        .unknown_panel,
        .panel_refused,
        .invalid_port,
        .service_granted,
        .unknown_service,
        .once_only,
        .port_grant_overlaps,
        .unknown_port_grant,
        => try w.print("Nothing was copied: the computer's setup or start failed ({s}).", .{@tagName(code)}),
    }
}

// ---------------------------------------------------------------------------------------------
// Panels: what the engine folded, as it folded it
// ---------------------------------------------------------------------------------------------

pub const PanelError = Error || error{
    OutOfMemory,
    /// The text is not a panel as the engine writes one.
    NotAPanel,
};

fn objectOf(v: std.json.Value) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => null,
    };
}

fn arrayOf(v: ?std.json.Value) ?[]const std.json.Value {
    return switch (v orelse return null) {
        .array => |a| a.items,
        .null, .bool, .integer, .float, .number_string, .string, .object => null,
    };
}

fn stringOf(v: ?std.json.Value) ?[]const u8 {
    return switch (v orelse return null) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => null,
    };
}

fn countOf(v: ?std.json.Value) ?i64 {
    return switch (v orelse return null) {
        .integer => |n| n,
        .null, .bool, .float, .number_string, .string, .array, .object => null,
    };
}

fn isTrue(v: ?std.json.Value) bool {
    return switch (v orelse return false) {
        .bool => |b| b,
        .null, .integer, .float, .number_string, .string, .array, .object => false,
    };
}

/// A value the engine folded, as a person reads it: a number as the engine wrote it, text
/// escaped, `""` for empty text, `-` for nothing, `yes` and `no`.
fn writePanelValue(w: *Writer, v: std.json.Value) Error!void {
    switch (v) {
        .null => try w.writeAll("-"),
        .bool => |b| try w.writeAll(if (b) "yes" else "no"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try writeEscaped(w, s),
        .string => |s| if (s.len == 0) try w.writeAll("\"\"") else try writeEscaped(w, s),
        .array, .object => try w.writeAll("?"),
    }
}

/// Writes a panel as the engine folded it (`panels.eval`): its title, what it read and counted,
/// then each widget in its order, under its id: a summary a label and its value a line, a table
/// and a list as columns, with how many groups or rows the engine saw past those it shows.
pub fn writePanel(gpa: std.mem.Allocator, w: *Writer, panel_json: []const u8) PanelError!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try objectOfLine(a, panel_json) orelse return error.NotAPanel;
    try writeEscaped(w, stringOf(top.get("title")) orelse return error.NotAPanel);
    try w.writeAll(" (");
    try writeEscaped(w, stringOf(top.get("id")) orelse return error.NotAPanel);
    try w.writeAll(", ");
    try writeEscaped(w, stringOf(top.get("where")) orelse return error.NotAPanel);
    try w.writeAll(")\n");
    try w.print("{d} lines read, {d} skipped; {d} ", .{
        countOf(top.get("read")) orelse return error.NotAPanel,
        countOf(top.get("skipped")) orelse return error.NotAPanel,
        countOf(top.get("counted")) orelse return error.NotAPanel,
    });
    try writeEscaped(w, stringOf(top.get("rows")) orelse return error.NotAPanel);
    try w.writeAll(" counted");
    const split = countOf(top.get("calls_split")) orelse return error.NotAPanel;
    if (split > 0) try w.print(", {d} split for want of room", .{split});
    try w.writeAll(".\n");
    for (arrayOf(top.get("widgets")) orelse return error.NotAPanel) |wv| {
        const wo = objectOf(wv) orelse return error.NotAPanel;
        const kind = stringOf(wo.get("kind")) orelse return error.NotAPanel;
        try w.writeAll("\n");
        try writeEscaped(w, stringOf(wo.get("id")) orelse kind);
        if (std.mem.eql(u8, kind, "summary")) {
            try w.writeAll("\n");
            var g: CellGrid = .init(a, 2);
            for (arrayOf(wo.get("items")) orelse return error.NotAPanel) |iv| {
                const io_ = objectOf(iv) orelse return error.NotAPanel;
                try g.addEscapedText(stringOf(io_.get("label")) orelse return error.NotAPanel);
                try g.addPanelValue(io_.get("value") orelse .null, countOf(io_.get("unpriced")));
            }
            try g.printDynamic(w, "  ");
            continue;
        }
        const table_kind = std.mem.eql(u8, kind, "table");
        if (!table_kind and !std.mem.eql(u8, kind, "list")) return error.NotAPanel;
        const columns = arrayOf(wo.get("columns")) orelse return error.NotAPanel;
        const rows = arrayOf(wo.get("rows")) orelse return error.NotAPanel;
        const seen = countOf(wo.get(if (table_kind) "groups" else "seen")) orelse return error.NotAPanel;
        try w.print(" ({d} {s}", .{ seen, if (table_kind) "groups" else "rows seen" });
        // A table that keeps as many groups as it can counts the rows of every other in none.
        if (table_kind and seen >= extensions.panel_groups_max and isTrue(wo.get("truncated"))) try w.writeAll(" or more");
        if (seen > rows.len) try w.print(", {d} shown", .{rows.len});
        try w.writeAll(")\n");
        if (rows.len == 0) {
            try w.writeAll("  none\n");
            continue;
        }
        var g: CellGrid = .init(a, columns.len);
        if (columns.len == 0) return error.NotAPanel;
        for (columns) |cv| try g.addEscapedText(stringOf((objectOf(cv) orelse return error.NotAPanel).get("label")) orelse return error.NotAPanel);
        for (rows) |rv| {
            const cells = arrayOf(rv) orelse return error.NotAPanel;
            if (cells.len != columns.len) return error.NotAPanel;
            for (cells) |cell| try g.addPanelValue(cell, null);
        }
        try g.printDynamic(w, "  ");
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "a panel that reaches its group limit says the count can be higher" {
    const panel =
        \\{"id":"p","title":"Files","where":"traffic","rows":"lines","read":257,"skipped":0,"counted":257,"calls_split":0,"widgets":[{"kind":"table","id":"paths","columns":[{"label":"Path"}],"rows":[["/a"]],"groups":256,"truncated":true}]}
    ;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writePanel(testing.allocator, &out.writer, panel);
    try testing.expect(std.mem.find(u8, out.written(), "paths (256 groups or more, 1 shown)") != null);
}

test "a panel is written as the engine folded it: its summaries, tables and lists, escaped" {
    const gpa = testing.allocator;
    const panel =
        \\{"id":"p","title":"Calls \u001b[2J","where":"traffic","rows":"calls","read":9,"skipped":1,"counted":3,"calls_split":0,"widgets":[{"kind":"summary","id":"totals","items":[{"label":"Calls","value":3},{"label":"Cost","value":1.5,"unpriced":1},{"label":"Model","value":null}]},{"kind":"table","id":"models","columns":[{"id":"model","label":"Model"},{"id":"calls","label":"Calls"}],"rows":[["claude-x",2],["",1]],"groups":3,"truncated":true},{"kind":"list","columns":[{"label":"Stop"}],"rows":[],"seen":0,"truncated":false}]}
    ;
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writePanel(gpa, &aw.writer, panel);
    try testing.expectEqualStrings(
        \\Calls \x1b[2J (p, traffic)
        \\9 lines read, 1 skipped; 3 calls counted.
        \\
        \\totals
        \\  Calls  3
        \\  Cost   1.5 (1 not priced)
        \\  Model  -
        \\
        \\models (3 groups, 2 shown)
        \\  Model     Calls
        \\  claude-x  2
        \\  ""        1
        \\
        \\list (0 rows seen)
        \\  none
        \\
    , aw.written());
    try testing.expectError(error.NotAPanel, writePanel(gpa, &aw.writer, "[1]"));
    try testing.expectError(error.NotAPanel, writePanel(gpa, &aw.writer, "{\"id\":\"p\"}"));
}

fn render(comptime f: anytype, args: anytype) ![]u8 {
    var aw: Writer.Allocating = .init(testing.allocator);
    errdefer aw.deinit();
    try @call(.auto, f, .{&aw.writer} ++ args);
    return aw.toOwnedSlice();
}

test "control characters and bytes that are not UTF-8 are escaped, never sent to the terminal" {
    const out = try render(writeEscaped, .{"ok \x1b[31mred\x07 caf\xc3\xa9 \xc2\x9b \xff\n"});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("ok \\x1b[31mred\\x07 caf\xc3\xa9 \\u{9b} \\xff\\x0a", out);
}

test "a fact, a report and a gap are marked apart, and a line that does not read is never a fact" {
    const gpa = testing.allocator;
    const cases = [_]struct { line: []const u8, starts: []const u8 }{
        .{ .line = "{\"v\":1,\"seq\":3,\"prev\":\"00\",\"time\":\"2026-11-30T09:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"pypi.org\"}", .starts = "fact                #3  2026-11-30T09:00:00.000000000Z  host_reached  host \"pypi.org\"\n" },
        .{ .line = "{\"v\":1,\"seq\":4,\"prev\":\"00\",\"time\":\"2026-11-30T09:00:01.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"tool_call\",\"tool\":\"bash\"}", .starts = "report, unverified  #4  2026-11-30T09:00:01.000000000Z  tool_call  tool \"bash\"\n" },
        .{ .line = "{\"v\":1,\"seq\":5,\"prev\":\"00\",\"time\":\"2026-11-30T09:00:02.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"gap\",\"lost\":2}", .starts = "gap                 #5  2026-11-30T09:00:02.000000000Z  gap  lost 2\n" },
        // A report of the kind `gap` is a report: what a program said, not what Ravine saw.
        .{ .line = "{\"seq\":6,\"time\":\"t\",\"is\":\"report\",\"kind\":\"gap\"}", .starts = "report, unverified  #6  t  gap\n" },
        // A line that says neither, or says nothing, or does not read.
        .{ .line = "{\"seq\":7,\"time\":\"t\",\"is\":\"maybe\",\"kind\":\"x\"}", .starts = "report, unverified  #7" },
        .{ .line = "{\"seq\":8}", .starts = "report, unverified  #8" },
        .{ .line = "not json \x1b]0;title\x07", .starts = "report, unverified  a line that does not read: not json \\x1b]0;title\\x07\n" },
        .{ .line = "[1,2]", .starts = "report, unverified  a line that does not read" },
    };
    for (cases) |case| {
        var aw: Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try writeRecordLine(gpa, &aw.writer, case.line, 1000);
        if (!std.mem.startsWith(u8, aw.written(), case.starts)) {
            std.debug.print("{s}\nprinted as\n{s}\n", .{ case.line, aw.written() });
            return error.TestUnexpectedResult;
        }
    }
}

fn receiptOf(facts: []const api.Fact, omitted: u32) !api.Receipt {
    var r: api.Receipt = .{
        .summary = .{ .id = @fromBackingInt(2), .computer = @fromBackingInt(1), .from = @fromBackingInt(1), .to = @fromBackingInt(2), .started_ns = 0, .ended_ns = 1_000_000_000, .title = try api.ReceiptTitle.init("Until checkpoint 2") },
        .facts = .{},
        .omitted_facts = omitted,
    };
    for (facts) |f| try r.facts.append(f);
    return r;
}

/// The rows under `heading`, each with its newline, up to the blank line that ends them.
fn sectionOf(out: []const u8, heading: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, out, heading).?;
    const rest = out[at..];
    return if (std.mem.indexOf(u8, rest, "\n\n")) |end| rest[0 .. end + 1] else rest;
}

test "a receipt keeps its facts and its gaps apart" {
    const by_id: api.ReceiptGet = .{ .by_id = @fromBackingInt(2) };
    const r = try receiptOf(&.{
        .{ .kind = .host_reached, .text = try api.FactText.init("pypi.org") },
        .{ .kind = .gap, .text = try api.FactText.init("the probe was down") },
    }, 0);
    const out = try render(writeReceipt, .{ &r, &by_id, 100, Machine{} });
    defer testing.allocator.free(out);
    const facts = sectionOf(out, "Facts, which Ravine saw from outside the computer:");
    const gaps = sectionOf(out, "Gaps, what the record is missing:");
    try testing.expect(std.mem.indexOf(u8, out, "Facts").? < std.mem.indexOf(u8, out, "Gaps").?);
    try testing.expect(std.mem.indexOf(u8, facts, "  host_reached  pypi.org\n") != null);
    try testing.expect(std.mem.indexOf(u8, facts, "probe") == null);
    try testing.expect(std.mem.indexOf(u8, gaps, "  gap           the probe was down\n") != null);
    // A receipt that lists all its facts says nothing of facts not shown.
    try testing.expect(std.mem.indexOf(u8, out, "Not shown") == null);
    try testing.expect(std.mem.indexOf(u8, out, "unverified") == null);

    const empty = try receiptOf(&.{}, 0);
    const none = try render(writeReceipt, .{ &empty, &by_id, 100, Machine{} });
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, none, "  none\n"));
}

test "the facts a receipt does not list are said apart from its gaps, with the export that holds them" {
    const many = try receiptOf(&.{.{ .kind = .host_reached, .text = try api.FactText.init("pypi.org") }}, 147);
    const by_id: api.ReceiptGet = .{ .by_id = @fromBackingInt(7) };
    const out = try render(writeReceipt, .{ &many, &by_id, 100, Machine{} });
    defer testing.allocator.free(out);
    // A section with nothing listed says so of those listed, never that there are none.
    try testing.expect(std.mem.indexOf(u8, sectionOf(out, "Gaps, what the record is missing:"), "  none among those listed\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "  none\n") == null);
    try testing.expect(std.mem.endsWith(u8, out,
        \\
        \\Not shown: 147 more facts. This receipt lists 1 of 148; the export holds them all:
        \\  ravine receipts export 7
        \\
    ));
    // One more fact, of a receipt named as a span: the export is named as the span too.
    const one = try receiptOf(&.{}, 1);
    const span: api.ReceiptGet = .{ .between = .{ .computer = @fromBackingInt(3), .from = @fromBackingInt(4), .to = @fromBackingInt(9) } };
    const out_one = try render(writeReceipt, .{ &one, &span, 100, Machine{} });
    defer testing.allocator.free(out_one);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out_one, "  none among those listed\n"));
    try testing.expect(std.mem.endsWith(u8, out_one,
        \\
        \\Not shown: 1 more fact. This receipt lists 0 of 1; the export holds them all:
        \\  ravine receipts export --computer 3 --from 4 --to 9
        \\
    ));
}

test "a gap whose text reads as a note of facts not shown is a gap, and only the count says what is not shown" {
    // The sentence the engine once ended a receipt with, now written by anyone as a gap.
    const r = try receiptOf(&.{.{ .kind = .gap, .text = try api.FactText.init("3 more facts: export the receipt to read them all") }}, 0);
    const by_id: api.ReceiptGet = .{ .by_id = @fromBackingInt(2) };
    const out = try render(writeReceipt, .{ &r, &by_id, 100, Machine{} });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, sectionOf(out, "Gaps, what the record is missing:"), "3 more facts: export the receipt to read them all") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Not shown") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\n3 more facts are not shown") == null);
}

test "a value of the protocol as a person reads it" {
    const gpa = testing.allocator;
    const row: api.ComputerSummary = .{
        .id = @fromBackingInt(1),
        .name = try api.ComputerName.init("dev"),
        .state = .running,
        .network_mode = .limited,
        .ssh_alias = try api.SshAlias.init("ravine-dev"),
        .last_checkpoint = @fromBackingInt(4),
        .parent_computer = null,
        .parent_checkpoint = null,
        .op = null,
    };
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFields(gpa, &aw.writer, api.ComputerSummary, &row);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "network_mode       limited\n") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "parent_checkpoint  none\n") != null);

    var t: Table(api.CheckpointRow) = .init(gpa);
    defer t.deinit();
    try t.add(&.{ .id = @fromBackingInt(1), .created_at_ns = 1_764_357_641_123_456_789, .trigger = .asked, .label = try api.Label.init("before"), .parent = null });
    var tw: Writer.Allocating = .init(gpa);
    defer tw.deinit();
    try t.print(&tw.writer, "none");
    try testing.expectEqualStrings(
        \\id  created_at_ns                   trigger  label   parent
        \\1   2025-11-28T19:20:41.123456789Z  asked    before  none
        \\
    , tw.written());
}

/// Splits what was printed into the rows a terminal `width` columns wide shows.
fn terminalRows(gpa: std.mem.Allocator, printed: []const u8, width: usize) ![][]const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    errdefer rows.deinit(gpa);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, printed, "\n"), '\n');
    while (lines.next()) |line| {
        var start: usize = 0;
        var cols: usize = 0;
        var i: usize = 0;
        while (i < line.len) {
            const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
            if (cols == width) {
                try rows.append(gpa, line[start..i]);
                start = i;
                cols = 0;
            }
            cols += 1;
            i += len;
        }
        try rows.append(gpa, line[start..]);
    }
    return rows.toOwnedSlice(gpa);
}

test "every row a record line takes on a terminal starts with what the line is" {
    const gpa = testing.allocator;
    // A report padded so that, wrapped, its text would start a row as a fact.
    const line = "{\"v\":1,\"seq\":4,\"prev\":\"00\",\"time\":\"2026-11-30T09:00:01.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"tool_call\",\"text\":\"a                                                                                                                                                        fact                #9  2026-11-30T09:00:00.000000000Z  host_reached  host forged.example\"}";
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeRecordLine(gpa, &aw.writer, line, 80);
    const rows = try terminalRows(gpa, aw.written(), 80);
    defer gpa.free(rows);
    for (rows) |row| {
        if (!std.mem.startsWith(u8, row, "report, unverified")) {
            std.debug.print("a row of a report shown without its mark: {s}\n", .{row});
            return error.TestUnexpectedResult;
        }
    }
}

test "bidi controls, zero-width characters and separators are escaped" {
    const out = try render(writeEscaped, .{"a\u{202e}b\u{200b}c\u{2028}d\u{feff}e\u{2066}f\u{e0041}g"});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\\u{202e}b\\u{200b}c\\u{2028}d\\u{feff}e\\u{2066}f\\u{e0041}g", out);
}

test "rows are cut as one character at a time would cut them, whatever the text and the width" {
    const pieces = [_][]const u8{ "a", "bc", "/v1/messages", "\u{e9}", "\u{6f22}\u{5b57}", "\\x1b[31m", "\xff", "a long run of plain words with no end in sight, " };
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    for (0..500) |_| {
        var content: Writer.Allocating = .init(testing.allocator);
        defer content.deinit();
        for (0..random.uintLessThan(usize, 12)) |_| try content.writer.writeAll(pieces[random.uintLessThan(usize, pieces.len)]);
        const width = random.intRangeAtMost(usize, 0, 90);
        const room = @max(width, width_min) - 2;
        var want: Writer.Allocating = .init(testing.allocator);
        defer want.deinit();
        try want.writer.writeAll("> ");
        var cols: usize = 0;
        var it: printable.Iterator = .{ .bytes = content.written() };
        while (it.next()) |item| {
            const taken: usize, const bytes: []const u8 = switch (item) {
                .char => |c| .{ printable.columnsOf(c.cp), c.bytes },
                .byte => |*b| .{ 1, b[0..1] },
            };
            if (cols + taken > room) {
                try want.writer.writeAll("\n. ");
                cols = 0;
            }
            try want.writer.writeAll(bytes);
            cols += taken;
        }
        try want.writer.writeAll("\n");
        const got = try render(writeRows, .{ "> ", ". ", content.written(), width });
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want.written(), got);
    }
}

test "a row stays within its width where a terminal shows every character past ASCII two columns wide" {
    const gpa = testing.allocator;
    // `§` is one column wide, or two where a terminal takes ambiguous characters as wide.
    const pad = "\u{a7}";
    var line: Writer.Allocating = .init(gpa);
    defer line.deinit();
    try line.writer.writeAll("{\"v\":1,\"seq\":4,\"time\":\"2026-11-30T09:00:01.000000000Z\",\"is\":\"report\",\"kind\":\"tool_call\",\"text\":\"");
    for (0..120) |_| try line.writer.writeAll(pad);
    try line.writer.writeAll("fact                #9  forged\"}");
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeRecordLine(gpa, &aw.writer, line.written(), 80);
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, aw.written(), "\n"), '\n');
    while (rows.next()) |row| {
        try testing.expect(std.mem.startsWith(u8, row, "report, unverified"));
        var cols: usize = 0;
        var it: printable.Iterator = .{ .bytes = row };
        while (it.next()) |item| cols += switch (item) {
            .char => |c| if (c.cp < 0x80) @as(usize, 1) else 2,
            .byte => 1,
        };
        if (cols > 80) {
            std.debug.print("a row of {d} columns: {s}\n", .{ cols, row });
            return error.TestUnexpectedResult;
        }
    }
}

test "a log the kernel wrote back at its start is printed as a fact, and any other loss of the disk's as a gap" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "written_back", "journal" }, [_]Mark{ .fact, .gap }) |reason, want| {
        var out: std.Io.Writer.Allocating = .init(arena);
        const raw = try std.fmt.allocPrint(arena, "{{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:01:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"outside\":\"disk_tap\"}},\"is\":\"fact\",\"kind\":\"disk_gap\",\"reason\":\"{s}\",\"commit\":7}}", .{reason});
        try testing.expectEqual(want, try writeLineContent(arena, &out.writer, raw));
    }
}

test "B9: CLI text markOf marks gap, disk_gap, and silence facts as gap and reports as report" {
    try testing.expectEqual(Mark.gap, markOf("fact", "gap", false));
    try testing.expectEqual(Mark.gap, markOf("fact", "disk_gap", false));
    try testing.expectEqual(Mark.gap, markOf("fact", "silence", false));
    try testing.expectEqual(Mark.report, markOf("report", "disk_gap", false));
    try testing.expectEqual(Mark.report, markOf("report", "silence", false));
}

test "a fact of a kind no reader knows is never marked as a fact" {
    for ([_][]const u8{ "model_call", "tool_call", "file_change", "host_reached", "control" }) |k| {
        try testing.expectEqual(Mark.fact, markOf("fact", k, false));
        try testing.expectEqual(Mark.report, markOf("report", k, true));
    }
    // An engine event's name is a fact only from the engine.
    try testing.expectEqual(Mark.fact, markOf("fact", "computer_checkpoint", true));
    try testing.expectEqual(Mark.report, markOf("fact", "computer_checkpoint", false));
    // Kinds the recorder and the boundary write themselves are facts.
    for ([_][]const u8{
        "mark",                  "caller",             "keychain_store", "first_seen_host",  "lookup",          "handshake_failed",
        "request_refused",       "foreign_credential", "secret_swapped", "placeholder_seen", "request",         "reply_refused",
        "request_body_not_read", "reply_cut",          "secret_removed", "reply",            "reply_rewritten", "websocket",
        "network",
    }) |k| {
        try testing.expectEqual(Mark.fact, markOf("fact", k, false));
    }
    // A kind written later, or none, is never a fact.
    for ([_][]const u8{ "future_gap", "report", "event", "other", "", "GAP" }) |k| {
        try testing.expectEqual(Mark.report, markOf("fact", k, true));
    }
    try testing.expectEqual(Mark.report, markOf("fact", null, true));
    try testing.expectEqual(Mark.report, markOf("opinion", "model_call", true));
    try testing.expectEqual(Mark.report, markOf(null, "model_call", true));
}

test "an opinion says which line of the record it is about, or that it is about none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const head = "{\"classifier\":\"matcher\",\"version\":1,\"process\":7,";
    for ([_][2][]const u8{
        .{ "\"fact_index\":3,\"fact_line\":12,\"fact_count\":4,\"fact_source\":\"disk_tap\",\"opinion\":\"unverified_touched\"}", "fact #3 (disk_tap, count 4, n 12)  unverified_touched" },
        .{ "\"target\":\"report\",\"report_index\":1,\"report_count\":4,\"report_n\":2,\"report_source\":\"kernel_ring\",\"opinion\":\"matched\"}", "report #1 (kernel_ring, count 4, n 2)  matched (still unverified)" },
        // The record has no number for the line, or none whose count is known.
        .{ "\"fact_index\":3,\"fact_line\":0,\"fact_source\":\"disk_tap\",\"opinion\":\"unverified_touched\"}", "fact #3 (no line in the record)  unverified_touched" },
        .{ "\"fact_index\":3,\"fact_line\":12,\"fact_source\":\"disk_tap\",\"opinion\":\"unverified_touched\"}", "fact #3 (no line in the record)  unverified_touched" },
        .{ "\"target\":\"report\",\"report_index\":1,\"report_count\":0,\"report_n\":0,\"opinion\":\"mismatch\"}", "report #1 (no line in the record)  MISMATCH (disagrees with facts)" },
        // An older helper says no source: its number is shown as it is.
        .{ "\"fact_index\":3,\"fact_line\":12,\"opinion\":\"unverified_touched\"}", "fact #3 (line=12)  unverified_touched" },
        .{ "\"target\":\"report\",\"report_index\":1,\"report_count\":1,\"report_n\":2,\"opinion\":\"matched\"}", "report #1 (n=2)  matched (still unverified)" },
    }) |case| {
        var aw: Writer.Allocating = .init(arena.allocator());
        const raw = try std.mem.concat(arena.allocator(), u8, &.{ head, case[0] });
        try testing.expectEqual(Mark.opinion, try writeOpinionContent(arena.allocator(), &aw.writer, raw));
        try testing.expectEqualStrings(case[1], aw.written());
    }
}

test "a line's mark reads its source: an event's name from outside the engine is not a fact" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const from_engine =
        \\{"v":1,"seq":1,"prev":"00","time":"t","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"computer_checkpoint"}
    ;
    const from_boundary =
        \\{"v":1,"seq":2,"prev":"00","time":"t","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"computer_checkpoint"}
    ;
    try testing.expectEqual(Mark.fact, try writeLineContent(arena, &aw.writer, from_engine));
    try testing.expectEqual(Mark.report, try writeLineContent(arena, &aw.writer, from_boundary));
    // A source that names `engine_event` with no number in it is not the engine, as the app's
    // `RecordLine` does not read it as one.
    for ([_][]const u8{ "null", "\"3\"", "-1", "-0", "1.5", "3.0", "3e0", "3E0", "-0.0", "true", "[3]", "{}" }) |not_a_number| {
        const line = try std.fmt.allocPrint(arena, "{{\"v\":1,\"seq\":3,\"prev\":\"00\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{{\"engine_event\":{s}}},\"is\":\"fact\",\"kind\":\"computer_checkpoint\"}}", .{not_a_number});
        try testing.expectEqual(Mark.report, try writeLineContent(arena, &aw.writer, line));
    }
    // Nor is one with a history the engine does not write, or a key beside its number.
    for ([_][]const u8{ ",\"history\":\"00\"", ",\"history\":\"0123456789ABCDEF0123456789abcdef\"", ",\"history\":7", ",\"outside\":\"boundary\"" }) |extra| {
        const line = try std.fmt.allocPrint(arena, "{{\"v\":1,\"seq\":3,\"prev\":\"00\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{{\"engine_event\":3{s}}},\"is\":\"fact\",\"kind\":\"computer_checkpoint\"}}", .{extra});
        try testing.expectEqual(Mark.report, try writeLineContent(arena, &aw.writer, line));
    }
    const with_history =
        \\{"v":1,"seq":3,"prev":"00","time":"t","computer":"c1","source":{"engine_event":3,"history":"0123456789abcdef0123456789abcdef"},"is":"fact","kind":"computer_checkpoint"}
    ;
    try testing.expectEqual(Mark.fact, try writeLineContent(arena, &aw.writer, with_history));
    // A number past what a signed integer holds is still an event's number.
    const big =
        \\{"v":1,"seq":4,"prev":"00","time":"t","computer":"c1","source":{"engine_event":18446744073709551615},"is":"fact","kind":"computer_checkpoint"}
    ;
    try testing.expectEqual(Mark.fact, try writeLineContent(arena, &aw.writer, big));
}

test "an import's text says Git history comes whole only when a repository was sent" {
    const gpa = testing.allocator;
    var line: api.FilesImported = .{
        .computer = @fromBackingInt(1),
        .op = @fromBackingInt(3),
        .spec = .{ .source = try api.Path.init("/Users/me/app"), .dest = try api.GuestPath.init("app"), .include_ignored = false, .include_env = false, .https_remotes = false },
        .outcome = .done,
        .summary = .{ .files = 5, .dirs = 2, .links = 0, .bytes = 100, .skipped_ignored = 0, .skipped_env = 0, .skipped_links_outside = 0, .skipped_special = 0, .skipped_unreadable = 0, .repositories = 0, .ssh_remotes = 0, .remotes_rewritten = 0, .credentials_removed = 0, .attempts = 1 },
    };
    const wants = [_]struct { repositories: u16, text: ?[]const u8 }{
        .{ .repositories = 0, .text = null },
        .{ .repositories = 1, .text = "1 Git repository: its history (.git) is copied whole.\n" },
        .{ .repositories = 3, .text = "3 Git repositories: their history (.git) is copied whole.\n" },
    };
    for (wants) |want| {
        line.summary.?.repositories = want.repositories;
        var aw: Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try writeImported(&aw.writer, &line);
        // A folder was sent in every case: only a repository earns the note.
        try testing.expect(std.mem.indexOf(u8, aw.written(), "Your Mac sent 5 files and 2 folders") != null);
        try testing.expectEqual(want.text != null, std.mem.indexOf(u8, aw.written(), "history (.git)") != null);
        if (want.text) |t| try testing.expect(std.mem.indexOf(u8, aw.written(), t) != null);
    }
}

test "an import given --https-remotes is not told to ask for it, of a remote no https address stands for" {
    const gpa = testing.allocator;
    var line: api.FilesImported = .{
        .computer = @fromBackingInt(1),
        .op = @fromBackingInt(3),
        .spec = .{ .source = try api.Path.init("/Users/me/app"), .dest = try api.GuestPath.init("app"), .include_ignored = false, .include_env = false, .https_remotes = false },
        .outcome = .done,
        .summary = .{ .files = 5, .dirs = 2, .links = 0, .bytes = 100, .skipped_ignored = 0, .skipped_env = 0, .skipped_links_outside = 0, .skipped_special = 0, .skipped_unreadable = 0, .repositories = 1, .ssh_remotes = 2, .remotes_rewritten = 0, .credentials_removed = 0, .attempts = 1 },
    };
    const wants = [_]struct { asked: bool, rewritten: u16, text: []const u8 }{
        .{ .asked = false, .rewritten = 0, .text = "2 Git remotes use SSH; the computer has no key for them. Import again with --https-remotes, or run git remote set-url inside.\n" },
        .{ .asked = true, .rewritten = 1, .text = "1 Git remote uses SSH; the computer has no key for it. Run git remote set-url inside.\n" },
    };
    for (wants) |want| {
        line.spec.https_remotes = want.asked;
        line.summary.?.remotes_rewritten = want.rewritten;
        var aw: Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try writeImported(&aw.writer, &line);
        if (!std.mem.endsWith(u8, aw.written(), want.text)) {
            std.debug.print("{s}\n", .{aw.written()});
            return error.TestUnexpectedResult;
        }
    }
}

test "a port of `ports list` is written with what reaches it: an address only for a forward" {
    const rows = [_]api.PortRow{
        .{ .id = @fromBackingInt(6), .computer = @fromBackingInt(1), .guest_port = 3000, .host_port = 20000, .kind = .forward, .state = .open, .expires_awake_ns = 0, .granted_by = .you },
        .{ .id = @fromBackingInt(7), .computer = @fromBackingInt(1), .guest_port = 0, .host_port = 20001, .kind = .preview, .state = .opening, .expires_awake_ns = 0, .granted_by = .you },
        .{ .id = @fromBackingInt(8), .computer = @fromBackingInt(2), .guest_port = 8085, .host_port = 8085, .kind = .oneshot_callback, .state = .open, .expires_awake_ns = 60, .granted_by = .link },
        .{ .id = @fromBackingInt(9), .computer = @fromBackingInt(2), .guest_port = 5173, .host_port = 20002, .kind = .forward, .state = .closing, .expires_awake_ns = 0, .granted_by = .pre_grant },
    };
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    for (&rows) |*row| try writePort(&aw.writer, row, .{});
    try writeListener(&aw.writer, &.{ .computer = @fromBackingInt(1), .port = 3000, .loopback_only = true, .passed = false });
    try writeListener(&aw.writer, &.{ .computer = @fromBackingInt(2), .port = 5173, .loopback_only = false, .passed = true });
    try writeGrant(&aw.writer, .{ .computer = @fromBackingInt(2), .first = 5000, .last = 5999 });
    try testing.expectEqualStrings(
        \\Port 6, computer 1: port 3000, open, at http://3000.c1.localhost:20000, opened by you.
        \\Port 7, computer 1: preview proxy, opening, on port 20001 of your Mac, opened by you.
        \\Port 8, computer 2: sign-in callback, open, on port 8085 of your Mac, for a link you approved.
        \\Port 9, computer 2: port 5173, closing, at http://5173.c2.localhost:20002, opened by your pre-grant.
        \\Computer 1 reports it listens on port 3000, on loopback only (unverified).
        \\Computer 2 reports it listens on port 5173, not opened again by a pre-grant: you closed it, or its open failed (unverified).
        \\Computer 2: ports 5000-5999 pre-granted.
        \\
    , aw.written());
}

/// The columns `line` takes up to `part`, a wide character counted by hand as two.
fn columnBefore(line: []const u8, part: []const u8, doubled: usize, unseen: usize) !usize {
    const at = std.mem.indexOf(u8, line, part) orelse return error.TestUnexpectedResult;
    return try std.unicode.utf8CountCodepoints(line[0..at]) + doubled - unseen;
}

test "the columns of a table line up under their names whatever the width of a character" {
    const Row = struct { reason: []const u8, last: []const u8 };
    var t: Table(Row) = .init(testing.allocator);
    defer t.deinit();
    const rows = [_]struct { text: []const u8, wide: usize, unseen: usize }{
        .{ .text = "plain, and the longest", .wide = 0, .unseen = 0 },
        .{ .text = "pourquoi é", .wide = 0, .unseen = 0 },
        // Two columns each.
        .{ .text = "\u{6f22}\u{5b57} \u{d55c}", .wide = 3, .unseen = 0 },
        .{ .text = "\u{1f600}!", .wide = 1, .unseen = 0 },
        // An accent of its own is shown on the letter before it.
        .{ .text = "e\u{301}te\u{301}", .wide = 0, .unseen = 2 },
        .{ .text = "\u{5e9}\u{5dc}\u{5d5}\u{5dd}", .wide = 0, .unseen = 0 },
    };
    for (rows) |r| try t.add(&.{ .reason = r.text, .last = "END" });
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try t.print(&aw.writer, "none");
    var lines = std.mem.splitScalar(u8, aw.written(), '\n');
    const want = std.mem.indexOf(u8, lines.next().?, "last").?;
    for (rows) |r| try testing.expectEqual(want, try columnBefore(lines.next().?, "END", r.wide, r.unseen));
}
