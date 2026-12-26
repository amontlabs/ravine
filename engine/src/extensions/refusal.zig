//! Why an extension is not imported, in words for the person who imports it: which file, which
//! line, and what is wrong there.
//!
//! An import sends the engine the manifest alone, so a reading map or a panel beside it that
//! Ravine would refuse is found here, by the program that imports, with the compiler and the
//! panels' reader the engine and the helper use: nothing is refused that they would take. The
//! engine's own refusal of a manifest is a reason and a path; `manifestRefused` gives it a line
//! and a sentence.
//!
//! What is quoted from a file is a name of a few visible ASCII bytes: nothing an extension
//! holds reaches a terminal as it is.

const std = @import("std");
const panels = @import("panels");
const rmap = @import("decoders").rmap;
const manifest = @import("manifest.zig");

const Allocator = std.mem.Allocator;
const Oom = error{OutOfMemory};
const Writer = std.Io.Writer;

/// The most bytes of the whole text of a refusal.
pub const text_max = 1024;

/// A file of an extension that is refused.
pub const Refused = struct {
    /// The refused file of the manifest's list, or empty for the manifest itself.
    file_buf: [manifest.limits.file_bytes]u8 = undefined,
    file_len: u8 = 0,
    /// The rule it breaks: a reason as `manifest.reasonName` writes one.
    reason: []const u8,
    field_buf: [96]u8 = undefined,
    field_len: u8 = 0,
    /// Counted from 1. Null when the fault is on no one line.
    line: ?u32 = null,
    words_buf: [words_max]u8 = undefined,
    words_len: u16 = 0,

    const words_max = rmap.why_text_max;

    /// The file beside the manifest that is refused; empty for the manifest itself.
    pub fn file(r: *const Refused) []const u8 {
        return r.file_buf[0..r.file_len];
    }

    /// The path to the part of a manifest that is refused, such as `presets.hosts[1]`; empty for
    /// another file, and for the manifest as a whole.
    pub fn field(r: *const Refused) []const u8 {
        return r.field_buf[0..r.field_len];
    }

    /// The sentence, with no capital and no full stop.
    pub fn words(r: *const Refused) []const u8 {
        return r.words_buf[0..r.words_len];
    }

    /// The whole of it: `messages.rvn, line 12: the "when" named "x" is never used: ...`.
    /// `name` is the manifest's file name, or empty when it came from no file.
    pub fn write(r: *const Refused, w: *Writer, name: []const u8) Writer.Error!void {
        if (r.file_len != 0) {
            try w.writeAll(r.file());
        } else if (name.len != 0) {
            try writeName(w, name);
        } else {
            try w.writeAll("the manifest");
        }
        if (r.line) |n| try w.print(", line {d}", .{n});
        if (r.file_len == 0) {
            try w.print(" ({s}", .{r.reason});
            if (r.field_len != 0) try w.print(" at {s}", .{r.field()});
            try w.writeAll(")");
        }
        try w.print(": {s}.", .{r.words()});
    }

    /// `write` into `buf`, which always holds it.
    pub fn text(r: *const Refused, buf: *[text_max]u8, name: []const u8) []const u8 {
        var w: Writer = .fixed(buf);
        r.write(&w, name) catch |err| switch (err) {
            // Cut at the end of the buffer: what is there is still the start of the text.
            error.WriteFailed => {},
        };
        return w.buffered();
    }

    fn of(reason: []const u8, line: ?u32) Refused {
        return .{ .reason = reason, .line = line };
    }

    fn say(r: *Refused, comptime fmt: []const u8, args: anytype) void {
        var w: Writer = .fixed(&r.words_buf);
        w.print(fmt, args) catch |err| switch (err) {
            // Cut, as above.
            error.WriteFailed => {},
        };
        r.words_len = @intCast(w.end);
    }

    fn nameIt(r: *Refused, given: []const u8) void {
        const n = @min(given.len, r.file_buf.len);
        @memcpy(r.file_buf[0..n], given[0..n]);
        r.file_len = @intCast(n);
    }
};

/// A file name as a person gave it: cut, and with every character that is not shown escaped.
fn writeName(w: *Writer, name: []const u8) Writer.Error!void {
    const most = 80;
    var at: usize = 0;
    while (at < name.len) {
        if (at >= most) return w.writeAll("...");
        const len = std.unicode.utf8ByteSequenceLength(name[at]) catch 1;
        const end = @min(at + len, name.len);
        if (manifest.validText(name[at..end], 4)) {
            try w.writeAll(name[at..end]);
        } else for (name[at..end]) |b| try w.print("\\x{x:0>2}", .{b});
        at = end;
    }
}

// ---------------------------------------------------------------------------------------------
// The files a manifest names
// ---------------------------------------------------------------------------------------------

/// The files of an extension beside its manifest, read from the disk.
const Folder = struct {
    io: std.Io,
    dir: std.Io.Dir,

    const Found = union(enum) { missing, link, too_large, text: []u8 };

    /// The file `name`, of at most `max` bytes. It is opened once, and what was opened is looked
    /// at and read: a link is not followed, so no word of a file elsewhere is ever quoted, and
    /// opening a pipe waits for nobody. One that is not there, is no plain file or can't be read
    /// is `missing`: the engine is never sent it, and nothing here can say it is wrong.
    fn read(f: Folder, gpa: Allocator, name: []const u8, max: usize) Oom!Found {
        const flags: std.posix.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true };
        const fd = std.posix.openat(f.dir.handle, name, flags, 0) catch |err| switch (err) {
            error.SymLinkLoop => return .link,
            else => return .missing,
        };
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(f.io);
        const info = file.stat(f.io) catch return .missing;
        switch (info.kind) {
            .file => {},
            else => return .missing,
        }
        var reader = file.reader(f.io, &.{});
        const text = reader.interface.allocRemaining(gpa, .limited(max)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return .too_large,
            error.ReadFailed => return .missing,
        };
        return .{ .text = text };
    }
};

/// A file beside the manifest that is a link.
fn linkRefused(name: []const u8) Refused {
    var r: Refused = .of(manifest.reasonName(error.BadPath), null);
    r.nameIt(name);
    r.say("this is a link to another place, which Ravine does not follow: put the file itself beside the manifest", .{});
    return r;
}

/// Checks the inline panels written inside the manifest `bytes`, without touching the filesystem.
/// Returns null when `bytes` is not a valid manifest (the manifest parser reports that) or when
/// every inline panel passes `checkPanel`.
pub fn checkInlinePanels(gpa: Allocator, bytes: []const u8) Oom!?Refused {
    var m = manifest.parseAndValidate(gpa, bytes, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer m.deinit();
    return checkWritten(gpa, &m);
}

/// Checks what the manifest at `path` brings beside itself: the reading maps and the panels it
/// names, and the panels written in it. The first one refused, or null: also when `bytes` is no
/// manifest, which the engine says. `path` is empty when the manifest came from no file, and
/// then only its own panels are checked.
pub fn checkFiles(gpa: Allocator, path: []const u8, bytes: []const u8) Oom!?Refused {
    var m = manifest.parseAndValidate(gpa, bytes, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer m.deinit();
    if (path.len != 0) {
        var threaded: std.Io.Threaded = .init_single_threaded;
        threaded.allocator = gpa;
        const io = threaded.io();
        if (std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{})) |opened| {
            var dir = opened;
            defer dir.close(io);
            if (try checkBeside(gpa, .{ .io = io, .dir = dir }, &m)) |r| return r;
        } else |err| switch (err) {
            // The manifest was read from there: with no way in, none of its files is read.
            else => {},
        }
    }
    return checkWritten(gpa, &m);
}

/// Whether the manifest of `bytes`, which the engine took, names a reading map or a panel in a file
/// of its own. One this build does not read is of a newer engine, and names none it knows of.
pub fn namesFiles(gpa: Allocator, bytes: []const u8) Oom!bool {
    var m = manifest.parseAndValidate(gpa, bytes, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer m.deinit();
    if (m.decoders.len > 0) return true;
    for (m.panels) |p| switch (p) {
        .file => return true,
        .spec => {},
    };
    return false;
}

fn checkBeside(gpa: Allocator, folder: Folder, m: *const manifest.Manifest) Oom!?Refused {
    for (m.decoders) |name| switch (try folder.read(gpa, name, rmap.compiler.bytes_max)) {
        .missing => {},
        .link => return linkRefused(name),
        .too_large => {
            var r: Refused = .of("tooMuchWork", null);
            r.nameIt(name);
            sayMap(&r, error.TooMuchWork, &.{});
            return r;
        },
        .text => |text| {
            defer gpa.free(text);
            if (try checkMap(gpa, name, text)) |r| return r;
        },
    };
    for (m.panels) |p| switch (p) {
        .spec => {},
        .file => |name| switch (try folder.read(gpa, name, panels.spec.spec_max)) {
            .missing => {},
            .link => return linkRefused(name),
            .too_large => {
                var r: Refused = .of("specTooLarge", null);
                r.nameIt(name);
                r.say("{s}", .{panelWords(error.SpecTooLarge)});
                return r;
            },
            .text => |text| {
                defer gpa.free(text);
                var r = try checkPanel(gpa, text) orelse continue;
                r.nameIt(name);
                return r;
            },
        },
    };
    return null;
}

/// The panels written in the manifest itself.
fn checkWritten(gpa: Allocator, m: *const manifest.Manifest) Oom!?Refused {
    const written = for (m.panels) |p| switch (p) {
        .spec => break true,
        .file => {},
    } else false;
    if (!written) return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // The manifest was read whole from these bytes, so they hold its panels as it read them.
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, m.source, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const list = root.object.get("panels").?.array.items;
    for (m.panels, list, 0..) |p, item, i| switch (p) {
        .file => {},
        .spec => {
            const text = std.json.Stringify.valueAlloc(a, item, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
            };
            var r = try checkPanel(gpa, text) orelse continue;
            const at = std.fmt.bufPrint(&r.field_buf, "panels[{d}]", .{i}) catch |err| switch (err) {
                error.NoSpaceLeft => &.{},
            };
            r.field_len = @intCast(at.len);
            r.line = try lineOf(gpa, m.source, r.field());
            return r;
        },
    };
    return null;
}

/// Compiles the reading map `text`, a file called `name`: why it is refused, or null.
pub fn checkMap(gpa: Allocator, name: []const u8, text: []const u8) Oom!?Refused {
    const program = try gpa.create(rmap.Program);
    defer gpa.destroy(program);
    var diag: rmap.compiler.Diag = .{};
    rmap.compile(text, program, &diag) catch |err| {
        var r: Refused = .of(reasonOf(err), if (diag.line == 0) null else diag.line);
        r.nameIt(name);
        sayMap(&r, err, &diag);
        return r;
    };
    return null;
}

fn sayMap(r: *Refused, err: rmap.compiler.Error, diag: *const rmap.compiler.Diag) void {
    var w: Writer = .fixed(&r.words_buf);
    rmap.writeWhy(&w, err, diag) catch |e| switch (e) {
        // Cut, as in `say`.
        error.WriteFailed => {},
    };
    r.words_len = @intCast(w.end);
}

/// Reads the panel `text`: why it is refused, or null.
pub fn checkPanel(gpa: Allocator, text: []const u8) Oom!?Refused {
    const panel = try gpa.create(panels.Panel);
    defer gpa.destroy(panel);
    const scratch = try gpa.alloc(u8, panels.spec.scratch_min);
    defer gpa.free(scratch);
    panels.parse(text, scratch, panel) catch |err| {
        var r: Refused = .of(reasonOf(err), null);
        switch (err) {
            error.NotJson => {
                r.line = try notJsonLine(gpa, text);
                // Text that is JSON to its end is refused for a name written twice.
                if (r.line == null) {
                    r.say("a name is written twice in one object", .{});
                    return r;
                }
            },
            else => {},
        }
        r.say("{s}", .{panelWords(err)});
        return r;
    };
    // The panels' reader takes a character that is not seen, since a panel kept from before may hold
    // one. A new panel with one in a text a person reads could show as something else.
    var seen = manifest.validText(panel.title.slice(), panels.spec.str_max);
    for (panel.widgets[0..panel.n_widgets]) |*w| {
        for (w.items[0..w.n_items]) |*item| {
            if (!manifest.validText(item.label.slice(), panels.spec.str_max)) seen = false;
        }
    }
    for (panel.lookups[0..panel.n_lookups]) |*l| {
        for (l.keys[0..l.n_keys]) |*k| {
            if (!manifest.validText(k.slice(), panels.spec.str_max)) seen = false;
        }
        for (0..l.n_keys) |row| {
            for (l.values[row][0..l.n_columns]) |*val| switch (val.*) {
                .str => |*s| if (s.len > 0 and !manifest.validText(s.slice(), panels.spec.str_max)) {
                    seen = false;
                },
                .null, .num, .bool => {},
            };
        }
    }
    if (!seen) {
        var r: Refused = .of(reasonOf(@as(panels.spec.Error, error.BadString)), null);
        r.say("{s}", .{panelWords(error.BadString)});
        return r;
    }
    return null;
}

/// An error's name as `manifest.reasonName` writes one: its first letter small.
fn reasonOf(err: anytype) []const u8 {
    return switch (err) {
        inline else => |e| comptime blk: {
            const name = @errorName(e);
            var out: [name.len]u8 = name[0..name.len].*;
            out[0] = std.ascii.toLower(out[0]);
            const done = out;
            break :blk &done;
        },
    };
}

// ---------------------------------------------------------------------------------------------
// The manifest
// ---------------------------------------------------------------------------------------------

/// The words and the line of a manifest the engine refused with `reason` at `field`, as its
/// answer names them. Null for a reason this build does not know: an engine newer than it.
pub fn manifestRefused(gpa: Allocator, bytes: []const u8, reason: []const u8, field: []const u8) Oom!?Refused {
    const err = inline for (@typeInfo(manifest.Error).error_set.error_names.?) |name| {
        const known = @field(manifest.Error, name);
        if (std.mem.eql(u8, reason, comptime manifest.reasonName(known))) break @as(manifest.Error, known);
    } else return null;
    var r: Refused = .of(manifest.reasonName(err), null);
    const n = @min(field.len, r.field_buf.len);
    @memcpy(r.field_buf[0..n], field[0..n]);
    r.field_len = @intCast(n);
    switch (err) {
        error.NotJson => r.line = try notJsonLine(gpa, bytes),
        // Of the whole file, on no one line of it.
        error.TooLarge, error.OutOfMemory => {},
        else => if (n != 0) {
            r.line = try lineOf(gpa, bytes, r.field());
        },
    }
    sayManifest(&r, err);
    if (err == error.BadPlace) try namePlace(&r, gpa, bytes);
    return r;
}

/// Names the place of a secret that is well written and that Ravine puts no secret in.
fn namePlace(r: *Refused, gpa: Allocator, bytes: []const u8) Oom!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    // The place at the field, `presets.secrets[<i>].places[<j>]`.
    const rest = std.mem.cutPrefix(u8, r.field(), "presets.secrets[") orelse return;
    const i, const last = std.mem.cut(u8, rest, "].places[") orelse return;
    const secret = itemAt(memberOf(memberOf(root, "presets"), "secrets"), i);
    const place = switch (itemAt(memberOf(secret, "places"), std.mem.trimEnd(u8, last, "]"))) {
        .string => |s| s,
        else => return,
    };
    if (manifest.validPlace(place)) r.say("Ravine puts no secret in {s}: it has to be " ++ places_text, .{place});
}

fn memberOf(v: std.json.Value, name: []const u8) std.json.Value {
    return switch (v) {
        .object => |o| o.get(name) orelse .null,
        else => .null,
    };
}

fn itemAt(v: std.json.Value, index: []const u8) std.json.Value {
    const at = std.fmt.parseInt(usize, index, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => return .null,
    };
    return switch (v) {
        .array => |a| if (at < a.items.len) a.items[at] else .null,
        else => .null,
    };
}

/// The places of `manifest.secret_places`, as a sentence lists them.
const places_text = blk: {
    var list: []const u8 = "";
    for (manifest.secret_places, 0..) |place, i| {
        const last = i + 1 == manifest.secret_places.len;
        list = list ++ (if (i == 0) "" else if (last) " or " else ", ") ++ place;
    }
    break :blk list;
};

fn sayManifest(r: *Refused, err: manifest.Error) void {
    const l = manifest.limits;
    switch (err) {
        error.OutOfMemory => r.say("there was not enough memory to read it", .{}),
        error.TooLarge => r.say("the manifest is larger than the {d} KiB one may hold", .{l.manifest_bytes / 1024}),
        error.NotJson => r.say("this is not JSON: look here for a comma, a quote or a bracket that is missing or is one too many", .{}),
        error.DuplicateKey => r.say("this name is written twice in one object", .{}),
        error.UnknownField => r.say("a manifest has nothing of this name here", .{}),
        error.MissingField => r.say("the manifest has to give this, and a list here has to hold something", .{}),
        error.WrongType => r.say("this has to be {s}", .{jsonType(r.field())}),
        error.BadVersion => r.say("\"v\" has to be {d}, the only version of a manifest this Ravine reads", .{manifest.version}),
        error.UnsupportedKind => r.say("\"kind\" has to be \"declarative\": this Ravine imports no other kind of extension", .{}),
        error.BadId => r.say("this has to be 1 to {d} small letters, digits and dashes, with no dash at either end{s}", .{
            l.id_bytes,
            if (std.mem.startsWith(u8, r.field(), "rules[")) ", and can't begin with " ++ manifest.ask_rule_prefix ++ ", which Ravine keeps for the rules your answers add" else "",
        }),
        error.BadText => r.say("this text is empty, is longer than {d} bytes, or holds a character that can't be seen{s}", .{
            textMost(r.field()),
            if (std.mem.eql(u8, lastName(r.field()).name, "ask")) ", a double quote or a backslash" else "",
        }),
        error.BadHost => r.say("a host is the public name of a server in small letters, such as api.acme.dev: no address, no single word, no * and no port", .{}),
        error.BadPort => r.say("a port is a whole number from {d} to {d}", .{ l.port_min, l.port_max }),
        error.ServiceNotListed => r.say("the rule is on a port that no service of presets.services has", .{}),
        error.HostNotListed => r.say("this host is not in presets.hosts, which has to list it", .{}),
        error.BadEnvVar => r.say("a variable is up to {d} capital letters, digits and underscores, and not one the system itself reads, such as PATH", .{l.env_var_bytes}),
        error.BadPlace => r.say("this is no place Ravine puts a secret in: it has to be " ++ places_text, .{}),
        error.BadPrefix => r.say("the start of a key is 1 to {d} visible ASCII characters with no space", .{l.prefix_bytes}),
        error.BadAction => r.say("an action is \"allow\", \"hold\" or \"deny\"", .{}),
        error.BadAsk => r.say("a rule that holds has to ask a question here, and a rule that allows or denies has none", .{}),
        error.BadRule => r.say("{s}", .{ruleWords(r.field())}),
        error.BadPath => r.say("this has to be the name of a file beside the manifest, in small letters, digits, dashes and underscores, ending in {s}", .{
            if (std.mem.startsWith(u8, r.field(), "decoders")) ".rvn" else ".json",
        }),
        error.BadPanel => r.say("a panel is the name of a .json file beside the manifest, or an object", .{}),
        error.UnknownTool => r.say("this Ravine gives an extension no tools: leave the list empty", .{}),
        error.TooMany => if (r.field_len == 0)
            r.say("the manifest holds too many values, or nests them too deep: at most {d}, {d} deep", .{ l.values, l.depth })
        else if (std.mem.eql(u8, r.field(), "presets"))
            r.say("this extension could never be installed: its hosts to allow, its hosts to read and its rules are more than the {d} a computer takes from one", .{l.installed})
        else if (std.mem.startsWith(u8, r.field(), "panels["))
            r.say("this panel nests its objects and lists too deep: at most {d}", .{l.panel_depth})
        else
            r.say("this list holds more than the {d} it may", .{listMost(r.field())}),
        error.DuplicateEntry => r.say("this is listed twice", .{}),
    }
}

/// The last name of a path into a manifest, without its index: `hosts` of `presets.hosts[2]`.
fn lastName(field: []const u8) struct { name: []const u8, item: bool } {
    const dot = std.mem.findScalarLast(u8, field, '.');
    const last = if (dot) |at| field[at + 1 ..] else field;
    const open = std.mem.findScalar(u8, last, '[') orelse return .{ .name = last, .item = false };
    return .{ .name = last[0..open], .item = true };
}

/// The JSON type a part of a manifest has to be.
fn jsonType(field: []const u8) []const u8 {
    if (field.len == 0) return "an object in { }";
    const last = lastName(field);
    const is = struct {
        fn in(name: []const u8, comptime names: []const []const u8) bool {
            inline for (names) |n| if (std.mem.eql(u8, name, n)) return true;
            return false;
        }
    }.in;
    if (last.item) {
        if (is(last.name, &.{ "secrets", "services", "rules" })) return "an object in { }";
        return "a text in double quotes";
    }
    if (is(last.name, &.{ "hosts", "read", "secrets", "services", "places", "rules", "decoders", "panels", "tools", "suffix", "prefix" })) return "a list in [ ]";
    // A field of a body is compared with a list of texts, and a tool's kind with one text.
    if (is(last.name, &.{"equals"})) return if (std.mem.endsWith(u8, field, ".field.equals")) "a list in [ ]" else "a text in double quotes";
    if (is(last.name, &.{ "presets", "when", "field" }) or std.mem.endsWith(u8, field, ".when.kind")) return "an object in { }";
    if (is(last.name, &.{ "port", "service" })) return "a number";
    return "a text in double quotes";
}

/// The most bytes of a text of a manifest.
fn textMost(field: []const u8) usize {
    const name = lastName(field).name;
    if (std.mem.eql(u8, name, "about")) return manifest.limits.about_bytes;
    if (std.mem.eql(u8, name, "ask")) return manifest.limits.ask_bytes;
    return manifest.limits.name_bytes;
}

/// The most entries of a list of a manifest.
fn listMost(field: []const u8) usize {
    const l = manifest.limits;
    if (std.mem.startsWith(u8, field, "presets.secrets[") and std.mem.endsWith(u8, field, "].hosts")) return l.secret_hosts;
    const table = [_]struct { []const u8, usize }{
        .{ "hosts", l.hosts },       .{ "read", l.hosts },    .{ "secrets", l.secrets },
        .{ "services", l.services }, .{ "places", l.places }, .{ "rules", l.rules },
        .{ "decoders", l.decoders }, .{ "panels", l.panels }, .{ "tools", l.decoders },
    };
    const name = lastName(field).name;
    for (table) |row| if (std.mem.eql(u8, name, row[0])) return row[1];
    return l.field_values;
}

/// What the part of a rule at `field` has to be.
fn ruleWords(field: []const u8) []const u8 {
    const l = manifest.limits;
    const print = std.fmt.comptimePrint;
    if (std.mem.find(u8, field, ".when.field.") != null) {
        return print("a rule compares one name of a body with 1 to {d} values, by one of \"equals\", \"prefix\" and \"suffix\", each up to {d} visible ASCII characters with no space, quote or backslash", .{ l.field_values, l.field_bytes });
    }
    if (std.mem.endsWith(u8, field, ".fact")) return "a rule on a host looks at one fact, tool_declared: Ravine holds no computer to a rule on another";
    if (std.mem.endsWith(u8, field, ".method")) return print("a method is up to {d} capital letters, such as POST, and is only for a rule on a service", .{l.method_bytes});
    if (std.mem.endsWith(u8, field, ".path")) return print("a path starts with /, is up to {d} visible ASCII characters with no \"..\", \";\", \"?\" or \"#\", no escaped slash and no \"%\" but one that begins an escape, and is only for a rule on a service", .{l.path_bytes});
    if (std.mem.endsWith(u8, field, ".host")) return "a rule is on a host or on a service, never on both";
    if (std.mem.find(u8, field, ".when.kind") != null) return print("the kind is one of \"equals\" and \"versioned_prefix\" with a text of up to {d} letters, digits and - _ . : /, and is only for a rule on a host", .{l.match_bytes});
    return "a rule on a host does not look at this";
}

// ---------------------------------------------------------------------------------------------
// Panels
// ---------------------------------------------------------------------------------------------

/// What is wrong with a refused panel.
pub fn panelWords(err: panels.spec.Error) []const u8 {
    const s = panels.spec;
    const print = std.fmt.comptimePrint;
    return switch (err) {
        error.SpecTooLarge => print("the panel is larger than the {d} KiB one may hold", .{s.spec_max / 1024}),
        error.ScratchTooSmall => "the panel holds too many values to be read",
        error.NotJson => "this is not JSON: look here for a comma, a quote or a bracket that is missing or is one too many",
        error.WrongType => "a part of the panel has the wrong type: an object, a list, a text or a number stands where another has to",
        error.UnknownMember => "the panel gives a name that nothing in a panel has",
        error.MissingMember => "the panel leaves out something it has to give, such as \"id\", \"title\", \"where\", \"widgets\", or an \"id\", a \"label\" or an \"op\" inside one",
        error.BadId => print("an \"id\" has to be 1 to {d} small letters, digits, dashes and underscores", .{s.str_max}),
        error.DuplicateId => "two widgets, or two items of one widget, have the same \"id\"",
        error.BadString => print("a title, a label or a value is empty, is longer than {d} bytes, or holds a character that can't be seen", .{s.str_max}),
        error.BadWhere => "\"where\" has to be \"traffic\", \"computer\" or \"overview\"",
        error.BadRows => "\"rows\" has to be \"calls\" or \"lines\"",
        error.BadFormat => "\"format\" in \"from\" has to be the name of a reading map, such as anthropic-messages",
        error.BadMatch => "a \"count_where\" has to give one of \"eq\" and \"starts\", and \"starts\" a text",
        error.BadPath => print("the name of a field has to be 1 to {d} parts of small letters, digits, dashes and underscores, joined by dots, such as tokens.input", .{s.path_segments_max}),
        error.TooManyFields => print("the panel reads more than {d} fields", .{s.fields_max}),
        error.TooManyFilters => print("\"from\" holds more than {d} conditions", .{s.from_max}),
        error.BadWidgetCount => print("a panel has to have 1 to {d} widgets", .{s.widgets_max}),
        error.BadItemCount => print("a summary has to have 1 to {d} items", .{s.items_max}),
        error.BadColumnCount => print("a table or a list has to have 1 to {d} columns", .{s.columns_max}),
        error.BadKind => "the \"kind\" of a widget has to be \"summary\", \"table\" or \"list\"",
        error.BadOp => "an \"op\" has to be count, sum, last, ratio, count_where, key or lookup",
        error.KeyOutsideTable => "the \"op\" \"key\" works only in a column of a table",
        error.BadValue => "a value compared with has to be a text, a number, true or false",
        error.BadLookupSize => print("\"lookups\" holds at most {d} tables, each of 1 to {d} keys and 1 to {d} columns", .{ s.lookups_max, s.lookup_entries_max, s.lookup_columns_max }),
        error.LookupColumnsDiffer => "every key of a table in \"lookups\" has to give the same columns",
        error.UnknownLookup => "a value names a table, or a column of one, that \"lookups\" does not have",
        error.BadOrder => "\"order_by\" has to name the \"id\" of one of the table's columns, with \"asc\" or \"desc\" as its \"dir\"",
        error.BadLimit => print("\"limit\" has to be a whole number, up to {d} for a table and {d} for a list", .{ s.groups_max, s.list_rows_max }),
    };
}

// ---------------------------------------------------------------------------------------------
// Lines of JSON
// ---------------------------------------------------------------------------------------------

/// The line where `text` stops being JSON; null when it is JSON to its end.
fn notJsonLine(gpa: Allocator, text: []const u8) Oom!?u32 {
    var scanner: std.json.Scanner = .initCompleteInput(gpa, text);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun => return lineAt(text, scanner.cursor),
        };
        switch (token) {
            .end_of_document => return null,
            else => {},
        }
    }
}

fn lineAt(text: []const u8, at: usize) u32 {
    return @intCast(1 + std.mem.countScalar(u8, text[0..@min(at, text.len)], '\n'));
}

/// The line of the part of `text` that `field` is the path of, as a `manifest.Diagnostic` writes
/// paths: of its name, or of the item of a list. A part that is not there has the line of the
/// object it is missing from, and one named twice that of the second.
fn lineOf(gpa: Allocator, text: []const u8, field: []const u8) Oom!?u32 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var f: Finder = .{ .a = arena.allocator(), .scanner = .initCompleteInput(arena.allocator(), text) };
    f.value(field, 0, 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Past a name written twice the text was never read, and may be no JSON: what was found
        // before is the place.
        error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun, error.ValueTooLong => {},
    };
    return if (f.found) |at| lineAt(text, at) else null;
}

const Finder = struct {
    a: Allocator,
    scanner: std.json.Scanner,
    /// Where the longest part of the path found so far begins, and how many names of it that is.
    found: ?usize = null,
    depth: usize = 0,

    const Error = std.json.Scanner.AllocError || error{BufferUnderrun};

    fn at(f: *Finder, depth: usize, where: usize) void {
        if (f.found != null and depth < f.depth) return;
        f.found = where;
        f.depth = depth;
    }

    /// Reads one value. `rest` is what of the path is left under it, null off the path.
    fn value(f: *Finder, rest: ?[]const u8, depth: usize, nested: usize) Finder.Error!void {
        const kind = try f.scanner.peekNextTokenType();
        switch (kind) {
            // No value begins so: a list closed by `}`, or a text that is not JSON to its end.
            // `skipValue` takes for granted that one does.
            .object_end, .array_end, .end_of_document => return error.SyntaxError,
            .object_begin, .array_begin, .string, .number, .true, .false, .null => {},
        }
        // What a manifest nests is bounded before its path is ever known (`limits.depth`).
        if (nested > manifest.limits.depth + 1) return f.scanner.skipValue();
        if (depth == 0 and rest != null) f.at(0, f.scanner.cursor);
        switch (kind) {
            .object_begin => {
                _ = try f.scanner.next();
                while (true) {
                    switch (try f.scanner.peekNextTokenType()) {
                        .object_end => {
                            _ = try f.scanner.next();
                            return;
                        },
                        else => {},
                    }
                    const where = f.scanner.cursor;
                    const key = switch (try f.scanner.nextAlloc(f.a, .alloc_if_needed)) {
                        .string, .allocated_string => |s| s,
                        else => return,
                    };
                    var buf: manifest.KeyText = undefined;
                    const under = if (rest) |r| after(r, manifest.keyText(&buf, key)) else null;
                    if (under != null) f.at(depth + 1, where);
                    try f.value(under, depth + 1, nested + 1);
                }
            },
            .array_begin => {
                _ = try f.scanner.next();
                var i: usize = 0;
                while (true) : (i += 1) {
                    switch (try f.scanner.peekNextTokenType()) {
                        .array_end => {
                            _ = try f.scanner.next();
                            return;
                        },
                        else => {},
                    }
                    var buf: [24]u8 = undefined;
                    const index = std.fmt.bufPrint(&buf, "[{d}]", .{i}) catch |err| switch (err) {
                        error.NoSpaceLeft => return,
                    };
                    const under = if (rest) |r| after(r, index) else null;
                    if (under != null) f.at(depth + 1, f.scanner.cursor);
                    try f.value(under, depth + 1, nested + 1);
                }
            },
            else => try f.scanner.skipValue(),
        }
    }

    /// What is left of the path `rest` after its first part, when that is `part`.
    fn after(rest: []const u8, part: []const u8) ?[]const u8 {
        const from = if (rest.len > 0 and rest[0] == '.') rest[1..] else rest;
        if (!std.mem.startsWith(u8, from, part)) return null;
        const left = from[part.len..];
        if (left.len != 0 and left[0] != '.' and left[0] != '[') return null;
        return left;
    }
};
