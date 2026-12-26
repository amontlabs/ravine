//! Why an import is refused, in words: every error of a manifest and of a panel has its sentence
//! and its line, a map or a panel beside a manifest is found and named with the line that is
//! wrong, and nothing that would be taken is refused.

const std = @import("std");
const panels = @import("panels");
const manifest = @import("manifest.zig");
const refusal = @import("refusal.zig");
const registry = @import("registry.zig");
const mutate = @import("mutate_test.zig").mutate;
const testing = std.testing;
const gpa = testing.allocator;

/// The whole text of the refusal of the manifest `bytes`, as an importer that asked the engine
/// writes it.
fn refusedText(buf: *[refusal.text_max]u8, bytes: []const u8) ![]const u8 {
    var diag: manifest.Diagnostic = .{};
    var reg = registry.Registry.init(gpa);
    defer reg.deinit();
    if (reg.importManifest(bytes, &diag)) |_| {
        return error.TestNotRefused;
    } else |failed| {
        const err: manifest.Error = @errorCast(failed);
        const r = (try refusal.manifestRefused(gpa, bytes, manifest.reasonName(err), diag.field())).?;
        return r.text(buf, "acme.json");
    }
}

/// A manifest of ten lines or so, with `rest` after its name.
fn with(comptime rest: []const u8) []const u8 {
    return "{\n  \"v\": 1,\n  \"kind\": \"declarative\",\n  \"id\": \"acme\",\n  \"name\": \"Acme\"" ++ rest ++ "\n}\n";
}

const hosts = ",\n  \"presets\": {\n    \"hosts\": [\"api.acme.dev\"]\n  }";

/// 17 hosts, as many to read as to allow: more in all than a computer takes from one extension.
const many_hosts = blk: {
    var list: []const u8 = "\"h.acme.dev\"";
    for (0..16) |i| list = list ++ std.fmt.comptimePrint(", \"h{d}.acme.dev\"", .{i});
    break :blk list;
};

test "a refused manifest says its line and what is wrong there, for every reason" {
    const cases = [_]struct { []const u8, manifest.Error, []const u8 }{
        .{ "{\n  \"v\": 1,\n  \"kind\" \"declarative\"\n}\n", error.NotJson, "acme.json, line 3 (notJson): this is not JSON: look here for a comma, a quote or a bracket that is missing or is one too many." },
        .{ (comptime with("")) ++ "x", error.NotJson, "acme.json, line 7 (notJson): this is not JSON: look here for a comma, a quote or a bracket that is missing or is one too many." },
        // The engine stops at the second name: what follows it is no JSON, and nobody read it.
        .{ "{\"v\":1,\"v\":1,\"rules\":[1}}", error.DuplicateKey, "acme.json, line 1 (duplicateKey at v): this name is written twice in one object." },
        .{ with(",\n  \"tools\": [],\n  \"tools\": []"), error.DuplicateKey, "acme.json, line 7 (duplicateKey at tools): this name is written twice in one object." },
        .{ with(",\n  \"icon\": \"a\""), error.UnknownField, "acme.json, line 6 (unknownField at icon): a manifest has nothing of this name here." },
        .{ with(hosts ++ ",\n  \"rules\": [\n    {\n      \"id\": \"a\"\n    }\n  ]"), error.MissingField, "acme.json, line 10 (missingField at rules[0].action): the manifest has to give this, and a list here has to hold something." },
        .{ with(",\n  \"rules\": {}"), error.WrongType, "acme.json, line 6 (wrongType at rules): this has to be a list in [ ]." },
        .{ with(",\n  \"rules\": [\n    3\n  ]"), error.WrongType, "acme.json, line 7 (wrongType at rules[0]): this has to be an object in { }." },
        .{ "[]", error.WrongType, "acme.json (wrongType): this has to be an object in { }." },
        .{ "{\n  \"v\": 2\n}", error.BadVersion, "acme.json, line 2 (badVersion at v): \"v\" has to be 1, the only version of a manifest this Ravine reads." },
        .{ "{\n  \"v\": 1,\n  \"kind\": \"computer\"\n}", error.UnsupportedKind, "acme.json, line 3 (unsupportedKind at kind): \"kind\" has to be \"declarative\": this Ravine imports no other kind of extension." },
        .{ "{\n  \"v\": 1,\n  \"kind\": \"declarative\",\n  \"id\": \"Acme\"\n}", error.BadId, "acme.json, line 4 (badId at id): this has to be 1 to 64 small letters, digits and dashes, with no dash at either end." },
        .{ with(hosts ++ ",\n  \"rules\": [\n    { \"id\": \"ask-a\", \"action\": \"deny\", \"when\": { \"host\": \"api.acme.dev\", \"fact\": \"tool_declared\" } } ]"), error.BadId, "acme.json, line 10 (badId at rules[0].id): this has to be 1 to 64 small letters, digits and dashes, with no dash at either end, and can't begin with ask-, which Ravine keeps for the rules your answers add." },
        .{ with(",\n  \"about\": \"\""), error.BadText, "acme.json, line 6 (badText at about): this text is empty, is longer than 200 bytes, or holds a character that can't be seen." },
        .{ with(",\n  \"presets\": {\n    \"hosts\": [\n      \"api.acme.dev\",\n      \"localhost\"\n    ]\n  }"), error.BadHost, "acme.json, line 9 (badHost at presets.hosts[1]): a host is the public name of a server in small letters, such as api.acme.dev: no address, no single word, no * and no port." },
        .{ with(",\n  \"presets\": { \"services\": [\n    { \"id\": \"a\", \"name\": \"A\", \"port\": 80 } ] }"), error.BadPort, "acme.json, line 7 (badPort at presets.services[0].port): a port is a whole number from 1024 to 65535." },
        .{ with(",\n  \"rules\": [ { \"id\": \"a\", \"action\": \"deny\",\n    \"when\": { \"service\": 8545 } } ]"), error.ServiceNotListed, "acme.json, line 7 (serviceNotListed at rules[0].when.service): the rule is on a port that no service of presets.services has." },
        .{ with(",\n  \"presets\": {\n    \"hosts\": [],\n    \"read\": [\"api.acme.dev\"] }"), error.HostNotListed, "acme.json, line 8 (hostNotListed at presets.read[0]): this host is not in presets.hosts, which has to list it." },
        .{ with(",\n  \"presets\": { \"hosts\": [\"a.dev\"], \"secrets\": [ {\n    \"template\": \"k\",\n    \"env_var\": \"PATH\" } ] }"), error.BadEnvVar, "acme.json, line 8 (badEnvVar at presets.secrets[0].env_var): a variable is up to 63 capital letters, digits and underscores, and not one the system itself reads, such as PATH." },
        .{ with(",\n  \"presets\": { \"hosts\": [\"a.dev\"], \"secrets\": [ {\n    \"template\": \"k\", \"env_var\": \"K\", \"hosts\": [\"a.dev\"],\n    \"places\": [\"body\"] } ] }"), error.BadPlace, "acme.json, line 8 (badPlace at presets.secrets[0].places[0]): this is no place Ravine puts a secret in: it has to be authorization:Bearer, authorization:token, header:x-api-key, header:x-goog-api-key, header:api-key, basic-password or query:key." },
        .{ with(",\n  \"presets\": { \"hosts\": [\"a.dev\"], \"secrets\": [ {\n    \"template\": \"k\", \"env_var\": \"K\", \"hosts\": [\"a.dev\"],\n    \"places\": [\"header:x-acme-key\"] } ] }"), error.BadPlace, "acme.json, line 8 (badPlace at presets.secrets[0].places[0]): Ravine puts no secret in header:x-acme-key: it has to be authorization:Bearer, authorization:token, header:x-api-key, header:x-goog-api-key, header:api-key, basic-password or query:key." },
        .{ with(",\n  \"presets\": { \"hosts\": [\"a.dev\"], \"secrets\": [ {\n    \"template\": \"k\", \"env_var\": \"K\", \"hosts\": [\"a.dev\"],\n    \"places\": [\"query:key\"],\n    \"known_prefix\": \"\" } ] }"), error.BadPrefix, "acme.json, line 9 (badPrefix at presets.secrets[0].known_prefix): the start of a key is 1 to 32 visible ASCII characters with no space." },
        .{ with(",\n  \"rules\": [ { \"id\": \"a\",\n    \"action\": \"block\" } ]"), error.BadAction, "acme.json, line 7 (badAction at rules[0].action): an action is \"allow\", \"hold\" or \"deny\"." },
        .{ with(",\n  \"rules\": [ { \"id\": \"a\",\n    \"action\": \"hold\" } ]"), error.BadAsk, "acme.json, line 6 (badAsk at rules[0].ask): a rule that holds has to ask a question here, and a rule that allows or denies has none." },
        .{ with(hosts ++ ",\n  \"rules\": [ { \"id\": \"a\", \"action\": \"deny\", \"when\": {\n    \"host\": \"api.acme.dev\",\n    \"fact\": \"Tool\" } } ]"), error.BadRule, "acme.json, line 11 (badRule at rules[0].when.fact): a rule on a host looks at one fact, tool_declared: Ravine holds no computer to a rule on another." },
        .{ with(hosts ++ ",\n  \"rules\": [ { \"id\": \"a\", \"action\": \"deny\", \"when\": {\n    \"host\": \"api.acme.dev\",\n    \"fact\": \"model_asked\" } } ]"), error.BadRule, "acme.json, line 11 (badRule at rules[0].when.fact): a rule on a host looks at one fact, tool_declared: Ravine holds no computer to a rule on another." },
        .{ with(",\n  \"presets\": { \"hosts\": [" ++ many_hosts ++ "],\n    \"read\": [" ++ many_hosts ++ "] }"), error.TooMany, "acme.json, line 6 (tooMany at presets): this extension could never be installed: its hosts to allow, its hosts to read and its rules are more than the 32 a computer takes from one." },
        .{ with(",\n  \"decoders\": [\n    \"../x.rvn\" ]"), error.BadPath, "acme.json, line 7 (badPath at decoders[0]): this has to be the name of a file beside the manifest, in small letters, digits, dashes and underscores, ending in .rvn." },
        .{ with(",\n  \"panels\": [\n    1 ]"), error.BadPanel, "acme.json, line 7 (badPanel at panels[0]): a panel is the name of a .json file beside the manifest, or an object." },
        .{ with(",\n  \"tools\": [\n    \"bash\" ]"), error.UnknownTool, "acme.json, line 7 (unknownTool at tools[0]): this Ravine gives an extension no tools: leave the list empty." },
        .{ with(",\n  \"tools\": [\n    \"\", \"\", \"\", \"\", \"\", \"\", \"\", \"\", \"\", \"\", \"\", \"\", \"\", \"\", \"\", \"\", \"\" ]"), error.TooMany, "acme.json, line 6 (tooMany at tools): this list holds more than the 16 it may." },
        .{ "[[[[[[[[[[[[[1]]]]]]]]]]]]]", error.TooMany, "acme.json (tooMany): the manifest holds too many values, or nests them too deep: at most 4096, 12 deep." },
        .{ with(",\n  \"decoders\": [\n    \"a.rvn\",\n    \"a.rvn\" ]"), error.DuplicateEntry, "acme.json, line 8 (duplicateEntry at decoders[1]): this is listed twice." },
        .{ comptime blanks(manifest.limits.manifest_bytes + 1), error.TooLarge, "acme.json (tooLarge): the manifest is larger than the 64 KiB one may hold." },
    };
    var wrong: usize = 0;
    for (cases) |case| {
        var buf: [refusal.text_max]u8 = undefined;
        const got = try refusedText(&buf, case[0]);
        if (std.mem.eql(u8, got, case[2])) continue;
        wrong += 1;
        std.debug.print("{s}\n  want {s}\n", .{ got, case[2] });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    inline for (@typeInfo(manifest.Error).error_set.error_names.?) |name| {
        const err = @field(manifest.Error, name);
        errdefer std.log.err("{s} has no case", .{name});
        const has = for (cases) |case| {
            if (case[1] == err) break true;
        } else err == error.OutOfMemory;
        try testing.expect(has);
    }
}

fn blanks(comptime n: usize) *const [n]u8 {
    const all: [n]u8 = @splat(' ');
    return &all;
}

test "a reason this build does not know has no words, and every one it knows has some" {
    try testing.expect(try refusal.manifestRefused(gpa, "{}", "badMoon", "moon") == null);
    inline for (@typeInfo(manifest.Error).error_set.error_names.?) |name| {
        const err = @field(manifest.Error, name);
        for ([_][]const u8{ "", "rules[0].when.kind", "presets.hosts[3]", "panels[1]", "x" }) |field| {
            const r = (try refusal.manifestRefused(gpa, "{}", manifest.reasonName(err), field)).?;
            try testing.expect(r.words().len > 0);
        }
    }
    inline for (@typeInfo(panels.spec.Error).error_set.error_names.?) |name| {
        try testing.expect(refusal.panelWords(@field(panels.spec.Error, name)).len > 0);
    }
}

const good_map = "reading t\nroute ends \"/t\"\nframing json\nrequest {\n  on string a { }\n}\n";
const good_panel = "{\"id\":\"p\",\"title\":\"P\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"Calls\",\"value\":{\"op\":\"count\"}}]}]}";

/// A folder with an extension in it, and the path of its manifest.
const Extension = struct {
    tmp: testing.TmpDir,
    path: []u8,

    fn init() !Extension {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(testing.io, &buf);
        return .{ .tmp = tmp, .path = try std.fmt.allocPrint(gpa, "{s}/acme.json", .{buf[0..n]}) };
    }

    fn deinit(e: *Extension) void {
        gpa.free(e.path);
        e.tmp.cleanup();
    }

    fn put(e: *Extension, name: []const u8, bytes: []const u8) !void {
        try e.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
    }

    fn expect(e: *Extension, bytes: []const u8, want: ?[]const u8) !void {
        const r = try refusal.checkFiles(gpa, e.path, bytes);
        if (want) |text| {
            var buf: [refusal.text_max]u8 = undefined;
            try testing.expectEqualStrings(text, r.?.text(&buf, "acme.json"));
        } else {
            errdefer std.log.err("refused: {s} {s}", .{ r.?.file(), r.?.words() });
            try testing.expect(r == null);
        }
    }
};

test "a map or a panel beside a manifest that is refused is named, with its line and why" {
    var e: Extension = try .init();
    defer e.deinit();
    const bytes = with(",\n  \"decoders\": [\"a.rvn\", \"b.rvn\"],\n  \"panels\": [\"p.json\"]");
    // Files that are not there are not sent and not refused: the engine keeps the manifest alone.
    try e.expect(bytes, null);
    try e.put("a.rvn", good_map);
    try e.put("b.rvn", good_map);
    try e.put("p.json", good_panel);
    try e.expect(bytes, null);

    try e.put("b.rvn", "reading t\nroute ends \"/t\"\nframing json\nrequest {\n  when big = last\n  on string a { }\n}\n");
    try e.expect(bytes, "b.rvn, line 5: the \"when\" named \"big\" is never used: use it in a rule, or remove it.");
    // A file as long as one may be is read, and one byte more is not.
    try e.put("b.rvn", good_map ++ comptime blanks(512 * 1024 - good_map.len));
    try e.expect(bytes, null);
    try e.put("b.rvn", comptime blanks(512 * 1024 + 1));
    try e.expect(bytes, "b.rvn: the map is too long: at most 65536 words and signs and 512 KiB are read, counting a \"proc\" or a \"when\" again each time it is used.");
    try e.put("b.rvn", good_map);

    try e.put("p.json", "{\n  \"id\": \"p\",\n  \"title\" \"P\"\n}\n");
    try e.expect(bytes, "p.json, line 3: this is not JSON: look here for a comma, a quote or a bracket that is missing or is one too many.");
    try e.put("p.json", "{\"id\":\"p\",\"id\":\"p\"}");
    try e.expect(bytes, "p.json: a name is written twice in one object.");
    try e.put("p.json", "{\"id\":\"p\",\"title\":\"P\",\"where\":\"moon\",\"widgets\":[]}");
    try e.expect(bytes, "p.json: \"where\" has to be \"traffic\", \"computer\" or \"overview\".");
    // A text that reads as another one than it is, in the title and in a label.
    for ([_][]const u8{ "\"P\"", "\"Calls\"" }) |shown| {
        const turned = try std.mem.replaceOwned(u8, gpa, good_panel, shown, "\"a\\u202eb\"");
        defer gpa.free(turned);
        try e.put("p.json", turned);
        try e.expect(bytes, "p.json: a title, a label or a value is empty, is longer than 64 bytes, or holds a character that can't be seen.");
    }
    try e.put("p.json", comptime blanks(panels.spec.spec_max + 1));
    try e.expect(bytes, "p.json: the panel is larger than the 64 KiB one may hold.");
    try e.put("p.json", good_panel);

    // What the manifest itself is refused for is the engine's to say.
    try e.expect("{", null);
    // With no path, nothing beside the manifest is read.
    try e.put("a.rvn", "x");
    try testing.expect(try refusal.checkFiles(gpa, "", bytes) == null);
}

test "a panel written in a manifest is refused at its line, with or without a path" {
    const bytes = with(",\n  \"panels\": [\n    " ++ good_panel ++ ",\n    {\"id\":\"q\",\"title\":\"Q\"}\n  ]");
    const r = (try refusal.checkFiles(gpa, "", bytes)).?;
    var buf: [refusal.text_max]u8 = undefined;
    try testing.expectEqualStrings("acme.json, line 8 (missingMember at panels[1]): the panel leaves out something it has to give, such as \"id\", \"title\", \"where\", \"widgets\", or an \"id\", a \"label\" or an \"op\" inside one.", r.text(&buf, "acme.json"));
    try testing.expect(std.mem.startsWith(u8, r.text(&buf, ""), "the manifest, line 8 ("));
}

test "MEDIUM-4: refusal.checkFiles refuses BiDi/invisible characters in panel lookup keys and values while allowing empty strings" {
    const bad_val = with(",\n  \"panels\": [\n    {\"id\":\"p\",\"title\":\"P\",\"where\":\"traffic\",\"lookups\":{\"t\":{\"k\":{\"label\":\"\\u202eDENIED\\u202c\"}}},\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"Calls\",\"value\":{\"op\":\"count\"}}]}]}\n  ]");
    try testing.expect((try refusal.checkFiles(gpa, "", bad_val)) != null);

    const bad_key = with(",\n  \"panels\": [\n    {\"id\":\"p\",\"title\":\"P\",\"where\":\"traffic\",\"lookups\":{\"t\":{\"k\\u202ex\":{\"label\":\"ok\"}}},\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"Calls\",\"value\":{\"op\":\"count\"}}]}]}\n  ]");
    try testing.expect((try refusal.checkFiles(gpa, "", bad_key)) != null);

    const empty_val = with(",\n  \"panels\": [\n    {\"id\":\"p\",\"title\":\"P\",\"where\":\"traffic\",\"lookups\":{\"t\":{\"k\":{\"label\":\"\"}}},\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"Calls\",\"value\":{\"op\":\"count\"}}]}]}\n  ]");
    try testing.expect((try refusal.checkFiles(gpa, "", empty_val)) == null);
}

test "a pipe beside a manifest does not hold the import" {
    var e: Extension = try .init();
    defer e.deinit();
    const path = try std.fmt.allocPrintSentinel(gpa, "{s}/a.rvn", .{std.fs.path.dirname(e.path).?}, 0);
    defer gpa.free(path);
    try testing.expectEqual(@as(c_int, 0), mkfifo(path, 0o600));
    try e.expect(with(",\n  \"decoders\": [\"a.rvn\"]"), null);
}

test "a link beside a manifest is refused as a link, and nothing of what it leads to is read" {
    var e: Extension = try .init();
    defer e.deinit();
    const token = "not-a-real-token-0123456789abcdef";
    try e.put("elsewhere", token);
    try e.tmp.dir.symLink(testing.io, "elsewhere", "a.rvn", .{});
    const bytes = with(",\n  \"decoders\": [\"a.rvn\"],\n  \"panels\": [\"p.json\"]");
    try e.expect(bytes, "a.rvn: this is a link to another place, which Ravine does not follow: put the file itself beside the manifest.");
    // One that leads to a good file, to a folder or to nothing is a link too.
    for ([_][]const u8{ "good", ".", "nowhere" }) |to| {
        try e.put("good", good_map);
        try e.tmp.dir.deleteFile(testing.io, "a.rvn");
        try e.tmp.dir.symLink(testing.io, to, "a.rvn", .{});
        try e.expect(bytes, "a.rvn: this is a link to another place, which Ravine does not follow: put the file itself beside the manifest.");
    }
    try e.tmp.dir.deleteFile(testing.io, "a.rvn");
    try e.tmp.dir.symLink(testing.io, "elsewhere", "p.json", .{});
    try e.expect(bytes, "p.json: this is a link to another place, which Ravine does not follow: put the file itself beside the manifest.");
    // A folder of that name is no file.
    try e.tmp.dir.deleteFile(testing.io, "p.json");
    try e.tmp.dir.createDir(testing.io, "a.rvn", .default_dir);
    try e.expect(bytes, null);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "every file Ravine ships beside a manifest is taken" {
    for (registry.shipped) |s| {
        var e: Extension = try .init();
        defer e.deinit();
        for (s.files) |f| try e.put(f.name, f.bytes);
        try e.expect(s.bytes, null);
    }
}

test "a file name that would act on a terminal is written escaped" {
    const r = (try refusal.manifestRefused(gpa, "{}", "badId", "id")).?;
    var buf: [refusal.text_max]u8 = undefined;
    const text = r.text(&buf, "a\x1b[2J\xe2\x80\xaeé.json");
    try testing.expect(std.mem.startsWith(u8, text, "a\\x1b[2J\\xe2\\x80\\xaeé.json, line 1 (badId at id): "));
}

test "a check that runs out of memory says so and leaks nothing" {
    var e: Extension = try .init();
    defer e.deinit();
    try e.put("a.rvn", "x");
    const bytes = with(",\n  \"decoders\": [\"a.rvn\"],\n  \"panels\": [{\"id\":\"q\",\"title\":\"Q\"}]");
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator, path: []const u8, text: []const u8) !void {
            const beside = try refusal.checkFiles(a, path, text);
            try testing.expectEqualStrings("a.rvn", beside.?.file());
            const written = try refusal.checkFiles(a, "", text);
            try testing.expectEqualStrings("panels[0]", written.?.field());
        }
    }.run, .{ e.path, bytes });
}

/// What every refusal keeps, whatever the file holds: words, whole, of visible ASCII, and a line
/// that is in the file.
fn expectSane(r: *const refusal.Refused, bytes: []const u8) !void {
    try testing.expect(r.words().len > 0);
    if (r.line) |n| try testing.expect(n >= 1 and n <= 1 + std.mem.countScalar(u8, bytes, '\n'));
    var buf: [refusal.text_max]u8 = undefined;
    const text = r.text(&buf, "acme.json");
    for (text) |b| try testing.expect(b >= ' ' and b < 0x7f);
    try testing.expect(text.len < buf.len and text[text.len - 1] == '.');
}

test "no manifest, panel or map a stranger wrote stops the program that says why it is refused" {
    var prng = std.Random.DefaultPrng.init(0x4ef5);
    const random = prng.random();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const own = with(hosts ++ ",\n  \"rules\": [\n    { \"id\": \"a\", \"action\": \"deny\", \"when\": { \"host\": \"api.acme.dev\" } }\n  ],\n  \"panels\": [\n    " ++ good_panel ++ "\n  ]");
    // How many of each were refused: a run that refuses none proves nothing.
    var refused: [3]usize = @splat(0);
    for (0..3000) |i| {
        errdefer std.log.err("case {d}: {s}", .{ i, out.items });
        const s = registry.shipped[random.uintLessThan(usize, registry.shipped.len)];
        try mutate(random, gpa, if (i % 20 != 0) own else s.bytes, &out);
        var diag: manifest.Diagnostic = .{};
        if (manifest.parseAndValidate(gpa, out.items, &diag)) |read| {
            var m = read;
            m.deinit();
        } else |err| {
            refused[0] += 1;
            const r = (try refusal.manifestRefused(gpa, out.items, manifest.reasonName(err), diag.field())).?;
            try expectSane(&r, out.items);
        }
        if (try refusal.checkFiles(gpa, "", out.items)) |r| try expectSane(&r, out.items);

        try mutate(random, gpa, good_panel, &out);
        if (try refusal.checkPanel(gpa, out.items)) |r| {
            refused[1] += 1;
            try expectSane(&r, out.items);
        }
        const map = for (s.files) |f| {
            if (std.mem.endsWith(u8, f.name, ".rvn")) break f.bytes;
        } else good_map;
        try mutate(random, gpa, if (i % 40 == 0) map else good_map, &out);
        if (try refusal.checkMap(gpa, "a.rvn", out.items)) |r| {
            refused[2] += 1;
            try expectSane(&r, out.items);
        }
    }
    for (refused) |n| try testing.expect(n > 1000);
}
