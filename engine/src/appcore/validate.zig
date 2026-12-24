//! The checks a window makes before it sends or opens anything: of what is typed, the engine's own
//! (`core/input.zig`, `core/limits.zig`); of what the window itself does, where a link leads, where
//! an export is written and what the preview of a port loads.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const line_places = @import("line_places.zig");

const api = engine.api;
const input = engine.core.input;
const limits = engine.core.limits;
const json = io.json;
const sys = io.sys;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// What a text is checked as (`RavineTextKind`).
pub const TextKind = enum(i32) {
    /// The variable a secret is read under.
    env_var = 1,
    /// The port of your Mac a service is granted on, in decimal digits.
    service_port,
    service_name,
    /// The method, the path and a field's key or value of a rule. A rule may name no path.
    rule_method,
    rule_path,
    rule_field,
    /// The tool of a held line, as Always deny names it in its rule.
    named_tool,
    /// Where an import lands in a computer.
    guest_path,
    /// The ports of a pre-grant: one, or two with `-` or `–` between them.
    port_range,
    /// A link that leads plainly to the host it names: nothing in it reads as another host.
    link,
};

/// Why something is refused, by the name the C interface gives it.
pub const Refusal = enum {
    invalid,
    empty,
    too_long,
    /// Of a path that starts with `/` and may not, or does not and must.
    absolute,
    not_absolute,
    /// Of a path: a name in it is no name; its first is Ravine's own; it holds a character nobody sees; a
    /// host may read it as another path, or no request holds it; it has a `.` or a `..`.
    bad_name,
    reserved,
    unseen,
    ambiguous,
    goes_up,
    /// Of the place of an export.
    no_folder,
    is_link,
    /// Of an attach: what has no room for it.
    computer_full,
    attachments_full,
    operations_full,
};

/// Why `text` is no `kind`, or null when it is one.
pub fn textRefusal(kind: TextKind, text: []const u8) ?Refusal {
    const taken = switch (kind) {
        .env_var => input.validEnvVar(text),
        .service_port => portIn(text, input.service_port_min) != null,
        .service_name => input.validServiceName(text),
        .rule_method => text.len <= api.RuleMethod.capacity and input.validMethod(text, false),
        .rule_field => input.validFieldText(text),
        .named_tool => input.namesOneTool(text),
        .port_range => isPortRange(text),
        .link => isPlainLink(text),
        .rule_path => return rulePathRefusal(text),
        .guest_path => return guestPathRefusal(text),
    };
    return if (taken) null else .invalid;
}

fn rulePathRefusal(path: []const u8) ?Refusal {
    if (path.len > api.RulePath.capacity) return .too_long;
    if (input.validRulePath(path) and input.inARequestPath(path)) return null;
    // No path at all is one the engine takes.
    if (path[0] != '/') return .not_absolute;
    for (path) |c| if (c <= 0x20 or c >= 0x7f) return .unseen;
    return .ambiguous;
}

fn guestPathRefusal(path: []const u8) ?Refusal {
    if (input.validGuestPath(path)) return null;
    if (path.len == 0) return .empty;
    if (path.len > api.GuestPath.capacity) return .too_long;
    if (path[0] == '/') return .absolute;
    const first = path[0 .. std.mem.indexOfScalar(u8, path, '/') orelse path.len];
    return if (std.mem.eql(u8, first, ".ravine")) .reserved else .bad_name;
}

/// The number `text` writes in decimal digits alone.
fn numberIn(text: []const u8) ?u16 {
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u16, text, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => null,
    };
}

/// The port `text` writes, with or without spaces around it, when it is `lowest` or above.
fn portIn(text: []const u8, lowest: u16) ?u16 {
    const port = numberIn(std.mem.trim(u8, text, " \t")) orelse return null;
    return if (port >= lowest) port else null;
}

fn isPortRange(text: []const u8) bool {
    const ports = std.mem.trim(u8, text, " \t\r\n");
    const first, const last = std.mem.cut(u8, ports, "–") orelse std.mem.cut(u8, ports, "-") orelse .{ ports, ports };
    const from = portIn(first, api.grant_port_min) orelse return false;
    const to = portIn(last, api.grant_port_min) orelse return false;
    return from <= to;
}

/// The parts of an `http` or `https` address that say where it leads, as they are written.
const Web = struct {
    host: []const u8,
    /// The scheme's own when the address names none.
    port: u16,

    /// Null for another scheme, and for an address a browser may take elsewhere than its host reads: one
    /// with a user name or a password, even an empty one, or with a `\`, which it reads as a `/`.
    fn of(url: []const u8) ?Web {
        const tls = std.ascii.startsWithIgnoreCase(url, "https://");
        if (!tls and !std.ascii.startsWithIgnoreCase(url, "http://")) return null;
        const rest = url[if (tls) "https://".len else "http://".len..];
        const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
        if (std.mem.indexOfAny(u8, authority, "\\@") != null) return null;
        const host, const port = std.mem.cutScalar(u8, authority, ':') orelse .{ authority, "" };
        return .{ .host = host, .port = if (port.len == 0) (if (tls) 443 else 80) else numberIn(port) orelse return null };
    }
};

/// `host` without the one dot at its end that names the root, which a browser drops.
fn withoutRoot(host: []const u8) []const u8 {
    return std.mem.cutSuffix(u8, host, ".") orelse host;
}

/// Whether `url` is visible ASCII that names plainly the host it leads to: in letters, digits, dots and
/// dashes, none of its labels empty or in punycode. A browser reads a host whose last label starts with a
/// digit as an address, in decimal, octal or hex and in one to four parts: of those, only the one form that
/// reads one way is plain.
fn isPlainLink(url: []const u8) bool {
    for (url) |c| if (c <= 0x20 or c >= 0x7f or c == '\\' or c == '@') return false;
    const host = (Web.of(url) orelse return false).host;
    var labels = std.mem.splitScalar(u8, withoutRoot(host), '.');
    var last: []const u8 = "";
    while (labels.next()) |label| : (last = label) {
        if (label.len == 0 or std.ascii.startsWithIgnoreCase(label, "xn--")) return false;
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return !std.ascii.isDigit(last[0]) or isDottedQuad(host);
}

/// Four numbers of 0 to 255, none with a leading zero.
fn isDottedQuad(host: []const u8) bool {
    var count: usize = 0;
    var numbers = std.mem.splitScalar(u8, host, '.');
    while (numbers.next()) |number| : (count += 1) {
        if (number.len > 1 and number[0] == '0') return false;
        if ((numberIn(number) orelse return false) > 255) return false;
    }
    return count == 4;
}

/// Why the engine would not take one more secret on a computer that holds `held`, for want of room
/// (`core.attachPastShare`, `core.attachSecret`): `attachments` it holds in all, attaches under way
/// counted, and `operations` are under way.
pub fn attachRefusal(held: usize, attachments: usize, operations: usize) ?Refusal {
    if (held >= limits.secrets_per_computer) return .computer_full;
    if (attachments >= limits.secret_attachments) return .attachments_full;
    return if (operations >= limits.operations) .operations_full else null;
}

/// Where an export is written, or why nowhere.
pub const ExportPath = union(enum) { path: [:0]const u8, refused: Refusal };

/// The path an export asked for at `path` is written at, in `buf`: its folder with every link
/// resolved, since the engine writes through none (`/tmp` is one on a Mac), and its name as given.
pub fn exportPath(buf: *sys.PathBuf, path: []const u8) ExportPath {
    // The system reads a path up to its first 0.
    if (std.mem.indexOfScalar(u8, path, 0) != null) return .{ .refused = .not_absolute };
    const given = std.mem.trimEnd(u8, path, "/");
    if (!std.mem.startsWith(u8, given, "/")) return .{ .refused = .not_absolute };
    var names = std.mem.splitScalar(u8, given, '/');
    while (names.next()) |name| {
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return .{ .refused = .goes_up };
    }
    var folder_buf: [sys.path_max]u8 = undefined;
    const folder = folderOf(&folder_buf, given) orelse return .{ .refused = .no_folder };
    const at = sys.pathZ(buf, "{s}/{s}", .{ std.mem.trimEnd(u8, folder, "/"), std.fs.path.basename(given) }) catch return .{ .refused = .no_folder };
    return if (isKind(at, .symlink)) .{ .refused = .is_link } else .{ .path = at };
}

/// The folder `path` is in, with every link resolved, when there is one.
fn folderOf(buf: *[sys.path_max]u8, path: []const u8) ?[]const u8 {
    var path_buf: sys.PathBuf = undefined;
    const given = sys.pathZ(&path_buf, "{s}", .{std.fs.path.dirname(path) orelse "/"}) catch return null;
    const real = sys.realpath(given, buf) catch return null;
    const folder = sys.pathZ(&path_buf, "{s}", .{real}) catch return null;
    return if (isKind(folder, .directory)) real else null;
}

fn isKind(path: [:0]const u8, kind: sys.Info.Kind) bool {
    const info = sys.stat(path) catch return false;
    return info.kind == kind;
}

/// An open forward of a computer: `<guest_port>.c<computer>.localhost:<host_port>` leads to it.
const Address = struct {
    guest_port: u16,
    host_port: u16,

    /// The one of `computer` that `url` names, if it names one, open or not.
    fn of(url: []const u8, computer: u64) ?Address {
        const web = Web.of(url) orelse return null;
        const guest, const rest = std.mem.cutScalar(u8, withoutRoot(web.host), '.') orelse return null;
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "c{d}.localhost", .{computer}) catch return null;
        if (!std.ascii.eqlIgnoreCase(rest, name) or std.mem.startsWith(u8, guest, "0")) return null;
        return .{ .guest_port = numberIn(guest) orelse return null, .host_port = web.port };
    }
};

/// What the preview of a computer's ports is held to, as the C interface answers it.
pub const Preview = struct {
    v: u16 = json.form_version,
    /// The identifier of its web data (cookies, storage, service workers), made of the history and the
    /// computer: one that gets the same number in a rebuilt engine never finds another's.
    data_store_id: []const u8,
    /// Whether the address asked about loads in its main frame: only an open forward of that computer
    /// does, at the forward's own port of your Mac.
    main_frame: bool,
    /// Whether it loads in a frame inside the page: what a web page may load does. Any other scheme would
    /// hand it to another app.
    subframe: bool,

    /// Answers `request`, a JSON object: `history` and `computer`, whose preview it is; `url`, the address
    /// asked about; and `addresses`, its open forwards, each a `guest_port` and a `host_port`.
    pub fn of(arena: std.mem.Allocator, request: []const u8) error{ Damaged, OutOfMemory }!Preview {
        const asked = try json.objectOf(arena, request);
        const computer = try json.reqInt(u64, asked, "computer");
        const url = try json.reqStr(asked, "url");
        const named = Address.of(url, computer);
        var main_frame = false;
        for (try line_places.arrayOf(asked, "addresses")) |row| {
            const open = try line_places.objectOf(row);
            const guest_port = try json.reqInt(u16, open, "guest_port");
            const host_port = try json.reqInt(u16, open, "host_port");
            if (named) |n| main_frame = main_frame or (n.guest_port == guest_port and n.host_port == host_port);
        }
        return .{
            .data_store_id = try dataStoreId(arena, try json.reqStr(asked, "history"), computer),
            .main_frame = main_frame,
            .subframe = for ([_][]const u8{ "http:", "https:", "about:", "data:", "blob:" }) |scheme| {
                if (std.ascii.startsWithIgnoreCase(url, scheme)) break true;
            } else false,
        };
    }
};

/// A UUID of RFC 9562's version 8, its own form, made of the SHA-256 of what it names.
fn dataStoreId(arena: std.mem.Allocator, history: []const u8, computer: u64) error{OutOfMemory}![]const u8 {
    const named = try std.fmt.allocPrint(arena, "ravine.preview\x00{s}\x00{d}", .{ history, computer });
    var id: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(named, &id, .{});
    id[6] = (id[6] & 0x0f) | 0x80;
    id[8] = (id[8] & 0x3f) | 0x80;
    return std.fmt.allocPrint(arena, "{x}-{x}-{x}-{x}-{x}", .{ id[0..4], id[4..6], id[6..8], id[8..10], id[10..16] });
}

const testing = std.testing;

fn expectTexts(kind: TextKind, taken: []const []const u8, refused: []const struct { []const u8, Refusal }) !void {
    for (taken) |text| {
        errdefer std.debug.print("{t}: {s}\n", .{ kind, text });
        try testing.expectEqual(null, textRefusal(kind, text));
    }
    for (refused) |case| {
        errdefer std.debug.print("{t}: {s}\n", .{ kind, case[0] });
        try testing.expectEqual(case[1], textRefusal(kind, case[0]));
    }
}

test "a rule's path is refused as the engine refuses it, by what is wrong with it" {
    const longest: [api.RulePath.capacity]u8 = @splat('/');
    try expectTexts(.rule_path, &.{ "", "/", "/api/tags", "/a..b", "/.well-known/x", "/a%20b", &longest }, &.{
        .{ longest ++ "/", .too_long }, .{ "api/tags", .not_absolute }, .{ "/a b", .unseen },
        .{ "/é", .unseen },
        .{ "/a/../b", .ambiguous },     .{ "/a/%2e%2E", .ambiguous },   .{ "/a%2Fb", .ambiguous },
        .{ "/a;b", .ambiguous },        .{ "/a?b", .ambiguous },        .{ "/a#b", .ambiguous },
        .{ "/a%zz", .ambiguous },       .{ "/a\\b", .ambiguous },
    });
}

test "a place in a computer is refused as the engine refuses it, by what is wrong with it" {
    const longest: [api.GuestPath.capacity]u8 = @splat('a');
    try expectTexts(.guest_path, &.{ "app", "work/.ravine", &longest }, &.{
        .{ "", .empty },          .{ longest ++ "a", .too_long }, .{ "/etc", .absolute },   .{ "a//b", .bad_name },
        .{ "a/../b", .bad_name }, .{ "-rf", .bad_name },          .{ "a\x07b", .bad_name }, .{ ".ravine/x", .reserved },
    });
}

test "a port and a range of them are typed in digits, from 1024" {
    try expectTexts(.service_port, &.{ "11434", " 1024 ", "65535" }, &.{
        .{ "", .invalid }, .{ "1023", .invalid }, .{ "65536", .invalid }, .{ "+2000", .invalid }, .{ "2_000", .invalid }, .{ "0x2c", .invalid },
    });
    try expectTexts(.port_range, &.{ "3000", " 5170–5180 ", "5170 - 5180", "1024-65535", "\r\n3000\n", "\t5170-5180\r\n" }, &.{
        .{ "", .invalid },      .{ "1023", .invalid },  .{ "1023-2000", .invalid },      .{ "5180-5170", .invalid },
        .{ "3000-", .invalid }, .{ "-3000", .invalid }, .{ "3000-4000-5000", .invalid },
        .{ "3000–4000-5000", .invalid },
    });
}

test "the other texts are held to the engine's own rules" {
    try expectTexts(.env_var, &.{ "STRIPE_KEY", "_X" }, &.{ .{ "", .invalid }, .{ "1KEY", .invalid }, .{ "stripe", .invalid } });
    try expectTexts(.service_name, &.{"lm-studio"}, &.{ .{ "", .invalid }, .{ "1a", .invalid }, .{ "A", .invalid } });
    try expectTexts(.rule_method, &.{"POST"}, &.{ .{ "", .invalid }, .{ "get", .invalid }, .{ "ABCDEFGHIJKLMNOPQ", .invalid } });
    try expectTexts(.rule_field, &.{ "model", "llama3:" }, &.{ .{ "", .invalid }, .{ "a b", .invalid }, .{ "a\"b", .invalid } });
    // Replaced or masked of a secret, a tool's name is not one a rule can hold it to.
    try expectTexts(.named_tool, &.{"web_fetch_20250910"}, &.{ .{ "", .invalid }, .{ "web_fetch_****", .invalid }, .{ "web_?etch", .invalid }, .{ "café", .invalid } });
}

test "a link is plain when the host it names is the one a browser opens" {
    try expectTexts(.link, &.{
        "https://accounts.google.com/o/oauth2?x=1", "http://127.0.0.1:8085/cb", "HTTPS://login.example.co.uk", "http://127.0.0.1.nip.io/",
        "http://localhost./",                       "http://LOCALHOST:8080/",   "http://evil.example/a:b",
    }, &.{
        // A user part, a `\`, and another scheme.
        .{ "https://good.example@evil.example/", .invalid },     .{ "https://evil.example#@good.example", .invalid },
        .{ "https://good.example\\.evil.example", .invalid },    .{ "ftp://good.example/", .invalid },
        .{ "http:/github.com/", .invalid },                      .{ "https:///evil.example/", .invalid },
        // A host written another way.
        .{ "https://xn--pple-43d.com/", .invalid },              .{ "http://a.XN--b.example/", .invalid },
        .{ "https://\u{430}pple.com/", .invalid },               .{ "https://good.example%2eevil.example/", .invalid },
        .{ "https://good.example:443.evil.example/", .invalid }, .{ "https://[::1]/", .invalid },
        // An address in another form than its one.
        .{ "http://2130706433/", .invalid },                     .{ "http://0x7f.1/", .invalid },
        .{ "http://127.1/", .invalid },                          .{ "http://1.1.1.1.1/", .invalid },
        .{ "http://1.2.3.04/", .invalid },                       .{ "http://256.1.1.1/", .invalid },
        .{ "http://127.0.0.1./", .invalid },                     .{ "http://-0.1.2.3/", .invalid },
        .{ "http://example.0x10/", .invalid },                   .{ "http://./", .invalid },
        // A name with nothing between two of its dots.
        .{ "https://.example.com/", .invalid },                  .{ "https://example..com/", .invalid },
        .{ "https://example.com../", .invalid },                 .{ "https://.../", .invalid },
        // What no address holds: a browser drops some of it, and what is after may read as a line of its own.
        .{ "https://good.example/a b", .invalid },               .{ "https://good.example/\r\nHost: evil.example", .invalid },
        .{ "https://good.example/\x00", .invalid },              .{ "https://good.example/\x7f", .invalid },
        .{ " https://good.example/", .invalid },                 .{ "https://good.example/\u{202e}", .invalid },
    });
}

test "a secret more has room under each of the engine's limits, and none at one" {
    const held = limits.secrets_per_computer - 1;
    const attachments = limits.secret_attachments - 1;
    const operations = limits.operations - 1;
    try testing.expectEqual(null, attachRefusal(held, attachments, operations));
    try testing.expectEqual(.computer_full, attachRefusal(held + 1, attachments, operations));
    try testing.expectEqual(.attachments_full, attachRefusal(held, attachments + 1, operations));
    try testing.expectEqual(.operations_full, attachRefusal(held, attachments, operations + 1));
}

test "an export is written in the folder its own leads to, under the name given" {
    var dir = try io.testdir.make();
    defer dir.remove();
    var path_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&path_buf, "{s}/real", .{dir.path()}));
    try testing.expectEqual(0, std.c.symlink("real", try sys.pathZ(&path_buf, "{s}/link", .{dir.path()})));
    try testing.expectEqual(0, std.c.symlink("none", try sys.pathZ(&path_buf, "{s}/real/leaf.md", .{dir.path()})));
    try io.testdir.writeFile(dir.path(), "file", "");
    var real_buf: [sys.path_max]u8 = undefined;
    const real = try sys.realpath(dir.path(), &real_buf);

    var given_buf: [256]u8 = undefined;
    var want_buf: [256]u8 = undefined;
    var buf: sys.PathBuf = undefined;
    for ([_][]const u8{ "link/r.md", "link//r.md/" }) |rel| {
        const given = try std.fmt.bufPrint(&given_buf, "{s}/{s}", .{ dir.path(), rel });
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/real/r.md", .{real}), exportPath(&buf, given).path);
    }
    for ([_]struct { []const u8, Refusal }{
        .{ "real/leaf.md", .is_link }, .{ "none/r.md", .no_folder }, .{ "file/r.md", .no_folder }, .{ "real/../r.md", .goes_up }, .{ "./r.md", .goes_up },
    }) |case| {
        const given = try std.fmt.bufPrint(&given_buf, "{s}/{s}", .{ dir.path(), case[0] });
        try testing.expectEqual(case[1], exportPath(&buf, given).refused);
    }
    // What comes after a 0 is not read by the system: the file would have another name than the one given.
    for ([_][]const u8{ "", "/", "r.md", "/r.md\x00.txt", "/\x00" }) |given| try testing.expectEqual(.not_absolute, exportPath(&buf, given).refused);
}

/// What the preview of computer 7 answers of `url`, with two forwards open.
fn previewOf(arena: std.mem.Allocator, url: []const u8) !Preview {
    return Preview.of(arena, try std.fmt.allocPrint(arena, "{{\"history\":\"0000000000000000000000000000abcd\",\"computer\":7,\"url\":\"{s}\"," ++
        "\"addresses\":[{{\"guest_port\":3000,\"host_port\":49152}},{{\"guest_port\":5173,\"host_port\":80}}]}}", .{url}));
}

test "a preview's main frame loads only an open forward of its computer, at its own port, with no user part" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{
        "http://3000.c7.localhost:49152/", "https://3000.c7.localhost:49152/app?x=1", "http://5173.c7.localhost/#h", "HTTP://3000.C7.LOCALHOST.:49152", "http://3000.c7.localhost:49152/a@b",
    }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        try testing.expect((try previewOf(arena, url)).main_frame);
    }
    for ([_][]const u8{
        // A name of the computer at another port of the Mac: were it to skip the proxy, the Mac's own.
        "http://3000.c7.localhost:631/",          "http://1.c7.localhost:631/",          "http://5173.c7.localhost:49152/",  "https://3000.c7.localhost/",
        // A user part, empty or not, and what a browser reads as the end of the host.
        "http://1.c7.localhost:x@127.0.0.1:631/", "http://u:p@3000.c7.localhost:49152/", "http://@3000.c7.localhost:49152/", "http://evil.example\\\\.3000.c7.localhost:49152/",
        // Another computer, another host, a port written another way.
        "http://3000.c2.localhost:49152/",        "http://3000.c77.localhost:49152/",    "http://3000.c7.localhostx:49152/", "http://3000.c7.localhost.evil.example:49152/",
        "http://a.3000.c7.localhost:49152/",      "http://03000.c7.localhost:49152/",    "http://68536.c7.localhost:49152/", "http://3000.c7.localhost:114688/",
        "http://localhost:3000/",                 "http://[::1]:49152/",                 "ws://3000.c7.localhost:49152/",    "about:blank",
        "",
    }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        try testing.expect(!(try previewOf(arena, url)).main_frame);
    }
}

test "a frame of a preview loads what a web page may load, and nothing of another app" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{ "https://cdn.example/x.js", "HTTP://a/", "about:blank", "data:text/html,x", "blob:http://a/1" }) |url| {
        try testing.expect((try previewOf(arena, url)).subframe);
    }
    for ([_][]const u8{ "file:///etc/hosts", "mailto:a@b.c", "vscode://open", "httpx://a", "" }) |url| {
        try testing.expect(!(try previewOf(arena, url)).subframe);
    }
}

test "a preview's web data keeps its identifier, and a request that is none is damaged" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // The one the data already on a Mac is kept under.
    try testing.expectEqualStrings("08566743-0445-81ef-bc95-87b75daf5680", (try previewOf(arena, "")).data_store_id);
    const none = "{\"history\":\"h\",\"computer\":18446744073709551615,\"url\":\"\",\"addresses\":[]}";
    try testing.expect(!(try Preview.of(arena, none)).main_frame);
    for ([_][]const u8{
        "",
        "[]",
        "{}",
        "{\"history\":\"h\",\"computer\":-1,\"url\":\"\",\"addresses\":[]}",
        "{\"history\":\"h\",\"computer\":1,\"url\":1,\"addresses\":[]}",
        "{\"history\":\"h\",\"computer\":1,\"url\":\"\"}",
        "{\"history\":\"h\",\"computer\":1,\"url\":\"\",\"addresses\":[1]}",
        "{\"history\":\"h\",\"computer\":1,\"url\":\"\",\"addresses\":[{\"guest_port\":65536,\"host_port\":1}]}",
    }) |bad| try testing.expectError(error.Damaged, Preview.of(arena, bad));
}
