//! The panels the engine serves (`declarative-extensions-need-no-computer`): every panel of the
//! extensions it knows, and the one a `panels.show` names, with its spec read and checked
//! (`panels.spec`). The server folds a computer's record into the panel found here.
//!
//! A panel is a file beside its manifest, or an object written in the manifest's `panels`
//! (`extensions.manifest.Panel`). The engine holds the files of the extensions Ravine ships
//! (`extensions.registry.shippedFile`); a file an imported manifest names is not held, and its
//! panel is refused. A panel written in the manifest is read from the manifest's own bytes.
//!
//! A panel is named by the `id` its spec gives, or by its name in the manifest: the name of its
//! file, or the `id` written in it. A panel whose spec is refused has no spec `id`: it is named
//! by its name in the manifest alone, and showing it is refused with `panel_refused`.

const std = @import("std");
const engine = @import("engine");
const extensions = @import("extensions");
const panels = @import("panels");

const api = engine.api;
const registry = extensions.registry;
const manifest = extensions.manifest;
const Writer = std.Io.Writer;

comptime {
    // The protocol's screens are the spec's, by name.
    const ours = std.meta.fieldNames(api.PanelWhere);
    const theirs = std.meta.fieldNames(panels.spec.Where);
    if (ours.len != theirs.len) @compileError("api.PanelWhere and panels.spec.Where differ");
    for (ours, theirs) |a, b| {
        if (!std.mem.eql(u8, a, b)) @compileError("api.PanelWhere and panels.spec.Where differ: " ++ a);
    }
}

/// The screen of a checked spec, as the protocol names it.
pub fn whereOf(w: panels.spec.Where) api.PanelWhere {
    return switch (w) {
        .traffic => .traffic,
        .computer => .computer,
        .overview => .overview,
    };
}

/// Why the panels of the extensions Ravine ships could not be read: one of their manifests is
/// refused. The extensions' tests read every one, so this is a build that ships a broken one.
pub const CatalogueError = error{ OutOfMemory, ShippedRefused };

/// The extensions Ravine ships, read from the manifests the build embeds, into `arena`, in the
/// order `registry.shipped` gives.
pub fn shippedEntries(arena: std.mem.Allocator) CatalogueError![]const registry.Entry {
    const out = try arena.alloc(registry.Entry, registry.shipped.len);
    for (registry.shipped, out) |s, *e| {
        const m = manifest.parseAndValidate(arena, s.bytes, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ShippedRefused,
        };
        e.* = .{ .manifest = m, .origin = .shipped };
    }
    return out;
}

/// The text of the spec of panel `index` of `entry`: the file the engine holds beside a shipped
/// manifest, or the panel's object of the manifest written on its own. Null for a file the
/// engine does not hold.
pub fn specText(arena: std.mem.Allocator, entry: *const registry.Entry, index: usize) error{OutOfMemory}!?[]const u8 {
    const m = &entry.manifest;
    switch (m.panels[index]) {
        .file => |name| return switch (entry.origin) {
            .shipped => registry.shippedFile(m.id, name),
            .imported => null,
        },
        .spec => {},
    }
    // The manifest was read whole from these bytes, so they hold its panels as it read them.
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, m.source, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const top = switch (root) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return null,
    };
    const list = switch (top.get("panels") orelse return null) {
        .array => |a| a.items,
        .null, .bool, .integer, .float, .number_string, .string, .object => return null,
    };
    if (index >= list.len) return null;
    return std.json.Stringify.valueAlloc(arena, list[index], .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// A spec read: checked into the panel given, or refused, with the name of why.
pub const Checked = union(enum) {
    ok,
    /// The name of the rule the spec breaks (`panels.spec.Error`), or `MissingFile` for a file
    /// the engine does not hold.
    refused: []const u8,
};

/// Reads and checks the spec of panel `index` of `entry` into `panel`, with `scratch` of
/// `panels.spec.scratch_min` bytes for its JSON.
pub fn check(arena: std.mem.Allocator, entry: *const registry.Entry, index: usize, panel: *panels.Panel, scratch: []u8) error{OutOfMemory}!Checked {
    const text = try specText(arena, entry, index) orelse return .{ .refused = "MissingFile" };
    panels.parse(text, scratch, panel) catch |err| return .{ .refused = @errorName(err) };
    return .ok;
}

/// The panel `panels.show` names: found and checked into the panel given, or why not.
pub const Found = enum { ok, unknown_panel, panel_refused };

/// Finds panel `panel_id` of extension `extension_id` among `entries`, the first in the order of
/// its manifest whose spec `id`, or whose name in the manifest, is `panel_id`.
pub fn find(arena: std.mem.Allocator, entries: []const registry.Entry, extension_id: []const u8, panel_id: []const u8, panel: *panels.Panel, scratch: []u8) error{OutOfMemory}!Found {
    const entry = for (entries) |*e| {
        if (std.mem.eql(u8, e.manifest.id, extension_id)) break e;
    } else return .unknown_panel;
    for (entry.manifest.panels, 0..) |p, i| {
        const named = std.mem.eql(u8, p.name(), panel_id);
        switch (try check(arena, entry, i, panel, scratch)) {
            .ok => if (named or std.mem.eql(u8, panel.id.slice(), panel_id)) return .ok,
            .refused => if (named) return .panel_refused,
        }
    }
    return .unknown_panel;
}

/// Writes every panel of `entries`, or those shown on `where`, as one JSON object:
/// `{"panels":[{"extension":"anthropic","panel":"anthropic-traffic","title":"Anthropic calls",
/// "where":"traffic","refused":null},...]}`, in the order of the entries and of their manifests.
/// A panel whose spec is refused is named by its name in the manifest, with the title the
/// manifest gives it, if any, no screen, and why it is refused; a list of one screen leaves it
/// out.
pub fn writeList(gpa: std.mem.Allocator, entries: []const registry.Entry, where: ?api.PanelWhere, w: *Writer) (Writer.Error || error{OutOfMemory})!void {
    const panel = try gpa.create(panels.Panel);
    defer gpa.destroy(panel);
    const scratch = try gpa.alloc(u8, panels.spec.scratch_min);
    defer gpa.free(scratch);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("panels");
    try jw.beginArray();
    for (entries) |*e| {
        for (e.manifest.panels, 0..) |p, i| {
            _ = arena.reset(.retain_capacity);
            const checked = try check(arena.allocator(), e, i, panel, scratch);
            switch (checked) {
                .ok => if (where) |want| if (whereOf(panel.where) != want) continue,
                .refused => if (where != null) continue,
            }
            try jw.beginObject();
            try jw.objectField("extension");
            try jw.write(e.manifest.id);
            switch (checked) {
                .ok => {
                    try jw.objectField("panel");
                    try jw.write(panel.id.slice());
                    try jw.objectField("title");
                    try jw.write(panel.title.slice());
                    try jw.objectField("where");
                    try jw.write(@tagName(panel.where));
                    try jw.objectField("refused");
                    try jw.write(null);
                },
                .refused => |why| {
                    try jw.objectField("panel");
                    try jw.write(p.name());
                    try jw.objectField("title");
                    switch (p) {
                        .spec => |s| try jw.write(s.title),
                        .file => try jw.write(null),
                    }
                    try jw.objectField("where");
                    try jw.write(null);
                    try jw.objectField("refused");
                    try jw.write(why);
                },
            }
            try jw.endObject();
        }
    }
    try jw.endArray();
    try jw.endObject();
}

/// The values of a panel's output that came from the record: a summary's values, and the cells
/// of a table's and a list's rows. Its own words, its title, labels and ids, are the
/// extension's.
pub fn eachRecordValue(out: std.json.Value, ctx: anytype, comptime visit: fn (@TypeOf(ctx), []const u8) bool) bool {
    const top = switch (out) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return false,
    };
    const widgets = switch (top.get("widgets") orelse return false) {
        .array => |a| a.items,
        .null, .bool, .integer, .float, .number_string, .string, .object => return false,
    };
    for (widgets) |wv| {
        const wo = switch (wv) {
            .object => |o| o,
            .null, .bool, .integer, .float, .number_string, .string, .array => continue,
        };
        if (wo.get("items")) |items| switch (items) {
            .array => |a| for (a.items) |iv| switch (iv) {
                .object => |io| if (io.get("value")) |v| switch (v) {
                    .string => |s| if (visit(ctx, s)) return true,
                    .null, .bool, .integer, .float, .number_string, .array, .object => {},
                },
                .null, .bool, .integer, .float, .number_string, .string, .array => {},
            },
            .null, .bool, .integer, .float, .number_string, .string, .object => {},
        };
        if (wo.get("rows")) |rows| switch (rows) {
            .array => |a| for (a.items) |row| switch (row) {
                .array => |cells| for (cells.items) |cell| switch (cell) {
                    .string => |s| if (visit(ctx, s)) return true,
                    .null, .bool, .integer, .float, .number_string, .array, .object => {},
                },
                .null, .bool, .integer, .float, .number_string, .string, .object => {},
            },
            .null, .bool, .integer, .float, .number_string, .string, .object => {},
        };
    }
    return false;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// The panels of `entries` as `writeList` writes them, freed by the caller.
fn listed(entries: []const registry.Entry, where: ?api.PanelWhere) ![]u8 {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeList(testing.allocator, entries, where, &out.writer);
    return out.toOwnedSlice();
}

const shipped_list =
    \\{"panels":[{"extension":"anthropic","panel":"anthropic-traffic","title":"Anthropic calls","where":"traffic","refused":null},{"extension":"openai","panel":"openai-responses-traffic","title":"OpenAI Responses calls","where":"traffic","refused":null},{"extension":"openai","panel":"openai-chat-traffic","title":"OpenAI Chat Completions calls","where":"traffic","refused":null},{"extension":"google","panel":"google-traffic","title":"Gemini calls","where":"traffic","refused":null}]}
;

test "every panel Ravine ships is listed, checked, on the screen its spec names" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const entries = try shippedEntries(arena.allocator());
    const all = try listed(entries, null);
    defer testing.allocator.free(all);
    try testing.expectEqualStrings(shipped_list, all);
    const traffic = try listed(entries, .traffic);
    defer testing.allocator.free(traffic);
    try testing.expectEqualStrings(shipped_list, traffic);
    for ([_]api.PanelWhere{ .computer, .overview }) |where| {
        const none = try listed(entries, where);
        defer testing.allocator.free(none);
        try testing.expectEqualStrings("{\"panels\":[]}", none);
    }
}

/// An imported extension's manifest: a panel in a file the engine does not hold, one written in
/// the manifest, and one written in it whose spec is refused.
const acme =
    \\{"v":1,"kind":"declarative","id":"acme","name":"Acme","panels":["acme-calls.json",
    \\ {"id":"acme-lines","title":"Acme lines","where":"computer","rows":"lines","widgets":[{"kind":"summary","items":[{"label":"Lines","value":{"op":"count"}}]}]},
    \\ {"id":"acme-broken","title":"Acme broken","where":"traffic","widgets":[{"kind":"summary"}]}]}
;

test "a panel written in a manifest is read from its bytes, and a file not held or a spec refused is listed as refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shipped = try shippedEntries(a);
    const entries = try a.alloc(registry.Entry, shipped.len + 1);
    @memcpy(entries[0..shipped.len], shipped);
    entries[shipped.len] = .{ .manifest = try manifest.parseAndValidate(a, acme, null), .origin = .imported };

    const all = try listed(entries, null);
    defer testing.allocator.free(all);
    try testing.expect(std.mem.endsWith(u8, all,
        \\{"extension":"acme","panel":"acme-calls.json","title":null,"where":null,"refused":"MissingFile"},{"extension":"acme","panel":"acme-lines","title":"Acme lines","where":"computer","refused":null},{"extension":"acme","panel":"acme-broken","title":"Acme broken","where":null,"refused":"MissingMember"}]}
    ));
    // A list of one screen leaves out the panels it cannot place.
    const on_computer = try listed(entries, .computer);
    defer testing.allocator.free(on_computer);
    try testing.expectEqualStrings(
        \\{"panels":[{"extension":"acme","panel":"acme-lines","title":"Acme lines","where":"computer","refused":null}]}
    , on_computer);

    const panel = try testing.allocator.create(panels.Panel);
    defer testing.allocator.destroy(panel);
    const scratch = try testing.allocator.alloc(u8, panels.spec.scratch_min);
    defer testing.allocator.free(scratch);
    const cases = [_]struct { ext: []const u8, panel: []const u8, want: Found, id: []const u8 = "" }{
        // By the id its spec gives, or by the name of its file.
        .{ .ext = "anthropic", .panel = "anthropic-traffic", .want = .ok, .id = "anthropic-traffic" },
        .{ .ext = "anthropic", .panel = "traffic.json", .want = .ok, .id = "anthropic-traffic" },
        .{ .ext = "openai", .panel = "openai-chat-traffic", .want = .ok, .id = "openai-chat-traffic" },
        .{ .ext = "acme", .panel = "acme-lines", .want = .ok, .id = "acme-lines" },
        // A panel of another extension, or of none.
        .{ .ext = "openai", .panel = "anthropic-traffic", .want = .unknown_panel },
        .{ .ext = "nobody", .panel = "anthropic-traffic", .want = .unknown_panel },
        .{ .ext = "anthropic", .panel = "nothing", .want = .unknown_panel },
        // Refused: a file the engine does not hold, a spec that breaks a rule.
        .{ .ext = "acme", .panel = "acme-calls.json", .want = .panel_refused },
        .{ .ext = "acme", .panel = "acme-broken", .want = .panel_refused },
    };
    for (cases) |c| {
        const got = try find(a, entries, c.ext, c.panel, panel, scratch);
        testing.expectEqual(c.want, got) catch |err| {
            std.debug.print("{s} {s}\n", .{ c.ext, c.panel });
            return err;
        };
        switch (got) {
            .ok => try testing.expectEqualStrings(c.id, panel.id.slice()),
            .unknown_panel, .panel_refused => {},
        }
    }
    // The panel written in the manifest is its own spec: its screen and its rows are the ones it
    // names.
    try testing.expectEqual(Found.ok, try find(a, entries, "acme", "acme-lines", panel, scratch));
    try testing.expectEqual(panels.spec.Where.computer, panel.where);
    try testing.expectEqual(panels.spec.Rows.lines, panel.rows);
}

test "only the values a panel took from the record are looked at for a secret" {
    const out =
        \\{"id":"p","title":"secret title","where":"traffic","widgets":[{"kind":"summary","id":"secret","items":[{"label":"secret","value":"v1"}]},{"kind":"table","columns":[{"label":"secret"}],"rows":[["v2",1]]},{"kind":"list","columns":[{"label":"secret"}],"rows":[[null,"v3"]]}]}
    ;
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer v.deinit();
    const Seen = struct {
        text: [16]u8 = undefined,
        len: usize = 0,

        fn visit(s: *@This(), t: []const u8) bool {
            @memcpy(s.text[s.len..][0..t.len], t);
            s.len += t.len;
            return std.mem.eql(u8, t, "v2");
        }
    };
    var seen: Seen = .{};
    // It stops at the first value its visitor says no more to.
    try testing.expect(eachRecordValue(v.value, &seen, Seen.visit));
    try testing.expectEqualStrings("v1v2", seen.text[0..seen.len]);
}
