//! The rules of the shipped model extensions, Anthropic, OpenAI, Google and Local Model, installed
//! together on one computer through a live engine, with rules of your own beside them
//! (`allow-hold-or-deny`, `host-service-channel`):
//!
//! - every install and every rule of yours is taken: together they fit one computer's share;
//! - the lease the helper driver writes for the computer holds every one of them;
//! - the boundary, configured from that lease as the helper configures it, decides calls with
//!   them: a local model allowed on Ollama's channel, a cloud model and a pull denied there, a
//!   call to a model provider on the network allowed, and a provider's web fetch held.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const client = @import("client");
const support = @import("support");
const extensions = @import("extensions");
const daemon = @import("helper_daemon");
const runner = @import("helper_runner");
const boundary = @import("boundary");
const storage = @import("storage");

const api = engine.api;
const sys = io.sys;
const lease = daemon.lease;
const rules = boundary.rules;
const testing = std.testing;
const gpa = testing.allocator;

const limits = engine.core.limits;

/// A shipped extension, and how many rules it brings.
const Installed = struct { id: []const u8, rules: usize };

/// The shipped extensions installed together.
const installed = [_]Installed{
    .{ .id = "anthropic", .rules = 2 },
    .{ .id = "openai", .rules = 3 },
    .{ .id = "google", .rules = 6 },
    .{ .id = "local-model", .rules = 28 },
};

/// Rules of your own beside the extensions': on hosts, and on Ollama's channel.
const yours = [_]struct { id: []const u8, action: api.RuleAction, host: []const u8 = "", service: u16 = 0, method: []const u8 = "", path: []const u8 = "" }{
    .{ .id = "deny-ads", .action = .deny, .host = "ads.example" },
    .{ .id = "deny-tracker", .action = .deny, .host = "tracker.example" },
    .{ .id = "hold-uploads", .action = .hold, .host = "api.anthropic.com", .method = "POST", .path = "/v1/files" },
    .{ .id = "hold-openai-files", .action = .hold, .host = "api.openai.com", .method = "POST", .path = "/v1/files" },
    .{ .id = "hold-google-files", .action = .hold, .host = "generativelanguage.googleapis.com", .method = "POST", .path = "/upload/" },
    .{ .id = "deny-ollama-ps", .action = .deny, .service = 11434, .method = "GET", .path = "/api/ps" },
    .{ .id = "allow-pypi", .action = .allow, .host = "pypi.org" },
    .{ .id = "allow-files", .action = .allow, .host = "files.pythonhosted.org" },
};

fn digestOf(id: []const u8) ![32]u8 {
    for (extensions.registry.shipped) |s| {
        if (!std.mem.eql(u8, s.id, id)) continue;
        var m = try extensions.manifest.parseAndValidate(gpa, s.bytes, null);
        defer m.deinit();
        return m.digest;
    }
    return error.TestUnexpectedResult;
}

fn ruleOf(y: anytype) !api.Rule {
    return .{
        .id = try api.RuleId.init(y.id),
        .action = y.action,
        .host = if (y.host.len == 0) .{} else try api.Host.init(y.host),
        .method = if (y.method.len == 0) .{} else try api.RuleMethod.init(y.method),
        .path = if (y.path.len == 0) .{} else try api.RulePath.init(y.path),
        .reason = .{},
        .service = y.service,
    };
}

/// A computer's engine, driven by the helper driver with no helper running: each change is
/// written to the computer's lease, which a helper reads whole when it starts.
const Bench = struct {
    tmp: support.TmpDir,
    base_buf: sys.PathBuf = undefined,
    driver: *drivers.HelperDriver,
    running: *support.Running,
    calls: *client.Client,
    /// The rules of every computer together.
    total: usize,

    fn make(self: *Bench) !void {
        self.total = 0;
        self.tmp = try support.TmpDir.make("ext-rules");
        errdefer self.tmp.remove();
        const img = try gpa.alloc(u8, 40 * storage.image.block_size);
        defer gpa.free(img);
        try storage.image.format(img, true);
        try sys.writeFileAtomic(self.tmp.path(), "base.raw", img);
        const base = try self.tmp.sub(&self.base_buf, "base.raw");
        self.driver = try drivers.HelperDriver.init(gpa, .{
            .data_dir = self.tmp.path(),
            .helper_bin = "/usr/bin/false",
            .base_disk_path = base,
            .start_timeout_ms = 2_000,
            .cmd_timeout_ms = 2_000,
            .poll_ms = 5,
            .workers = 2,
        });
        errdefer self.driver.deinit();
        self.running = try support.Running.start(gpa, .{ .data = self.tmp.path(), .driver = self.driver.driver(), .clock_interval_ms = 3_600_000 });
        errdefer self.running.stop(gpa) catch {};
        self.calls = try client.Client.open(gpa, self.tmp.path(), .{});
    }

    fn deinit(self: *Bench) void {
        self.calls.close();
        self.running.stop(gpa) catch |err| std.debug.print("stop: {t}\n", .{err});
        self.driver.deinit();
        self.tmp.remove();
    }

    /// The engine's reply to `c`, once every operation it started is done.
    fn call(self: *Bench, c: api.MutationCall) !api.Reply {
        const got = try self.calls.call(&c);
        try support.waitIdle(self.tmp.path());
        return got;
    }

    fn accept(self: *Bench, c: api.MutationCall) !api.Accepted {
        return switch (try self.call(c)) {
            .accepted => |a| a,
            .refused => |code| {
                std.debug.print("refused: {t}\n", .{code});
                return error.TestUnexpectedResult;
            },
        };
    }

    fn setup(self: *Bench, name: []const u8) !api.ComputerId {
        const a = try self.accept(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(name), .network_mode = .limited } } });
        return a.computer.computer;
    }

    fn install(self: *Bench, computer: api.ComputerId, id: []const u8) !api.Reply {
        return self.call(.{ .extensions = .{ .install = .{ .computer = computer, .id = try api.ExtensionId.init(id), .shown_digest = try digestOf(id) } } });
    }

    /// Installs each of `list` on `computer`, which holds `here` rules, in order. Each is taken
    /// while its rules fit the computer's share, the engine's table and one install. Only the
    /// tiny profile, whose tables are made to fill, has one that does not: it is refused and
    /// leaves the lease as it was, and this returns false.
    fn installEach(self: *Bench, computer: api.ComputerId, here: *usize, list: []const Installed) !bool {
        for (list) |x| {
            const got = try self.install(computer, x.id);
            const fits = here.* + x.rules <= limits.rules_per_computer and self.total + x.rules <= limits.rules and x.rules <= limits.extension_items;
            if (!fits) {
                try testing.expect(api.limits_profile == .tiny);
                try testing.expect(got == .refused);
                try testing.expectEqual(here.*, (try self.leaseOf(computer)).policy.rules.len);
                return false;
            }
            switch (got) {
                .accepted => {},
                .refused => |code| {
                    std.debug.print("install {s}: {t}\n", .{ x.id, code });
                    return error.TestUnexpectedResult;
                },
            }
            here.* += x.rules;
            self.total += x.rules;
        }
        return true;
    }

    fn leaseOf(self: *Bench, computer: api.ComputerId) !lease.Lease {
        var name: [18]u8 = undefined;
        var buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&buf, "{s}/computers/{s}", .{ self.tmp.path(), lease.folderName(&name, @backingInt(computer)) });
        return lease.read(dir);
    }
};

/// Checks the service rules' verdict on a call to `port`, and the rule that gave it, read as the
/// boundary reads a call: the keys its rules name, read from the body's JSON, then the rules in
/// force.
fn expectService(reg: *boundary.policy.Registry, port: u16, method: []const u8, path: []const u8, body: []const u8, action: rules.Action, rule: []const u8) !void {
    var key_store: [rules.rules_max][rules.field_max]u8 = undefined;
    var key_lens: [rules.rules_max]usize = undefined;
    const nkeys = reg.serviceKeys(port, &key_store, &key_lens);
    var keys: [rules.rules_max][]const u8 = undefined;
    for (keys[0..nkeys], key_store[0..nkeys], key_lens[0..nkeys]) |*k, *s, len| k.* = s[0..len];
    var facts: [rules.rules_max]rules.FieldFact = undefined;
    var value_bufs: boundary.fields.Bufs = undefined;
    boundary.fields.read(body, keys[0..nkeys], facts[0..nkeys], &value_bufs);
    var text: boundary.policy.RuleText = undefined;
    const got = reg.serviceVerdict(port, .{ .method = method, .path = path, .fields = facts[0..nkeys] }, &text);
    testing.expectEqual(action, got.v.action) catch |err| {
        std.debug.print("{s} {s} on {d}: {t} by {s}\n", .{ method, path, port, got.v.action, got.rule });
        return err;
    };
    try testing.expectEqualStrings(rule, got.rule);
}

test "Anthropic, OpenAI, Google and Local Model installed on one computer with rules of yours: the lease holds every rule, and the boundary decides local, cloud and provider calls with them" {
    var b: Bench = undefined;
    try b.make();
    defer b.deinit();
    const main = try b.setup("main");
    var here: usize = 0;
    if (!try b.installEach(main, &here, &installed)) return;
    for (yours) |y| _ = try b.accept(.{ .network = .{ .add_rule = .{ .computer = main, .rule = try ruleOf(y) } } });
    _ = try b.accept(.{ .network = .{ .grant_service = .{ .computer = main, .port = 11434, .name = try api.ServiceName.init("ollama") } } });

    // The lease holds every rule the engine gave the computer, each extension's and yours.
    const l = try b.leaseOf(main);
    var want: usize = yours.len;
    for (installed) |x| want += x.rules;
    try testing.expectEqual(want, l.policy.rules.len);
    try testing.expect(l.policy.services.byPort(11434) != null);
    for ([_][]const u8{ "allow-anthropic-web-search", "allow-chatgpt-web-search", "hold-google-url-context-snake-case", "allow-ollama-chat-model-tag", "deny-ollama-cloud-chat", "allow-lm-studio-chat", "deny-ollama-ps", "allow-files" }) |id| {
        const held = for (l.policy.rules.slice()) |*r| {
            if (std.mem.eql(u8, r.id(), id)) break true;
        } else false;
        if (!held) {
            std.debug.print("the lease lacks {s}\n", .{id});
            return error.TestUnexpectedResult;
        }
    }

    // The boundary, configured from that lease as the helper configures it.
    var cfg = try runner.managed_net.configOf(gpa, "00000000000000aa", "r", 1, &l.policy, &.{}, &.{});
    defer cfg.deinit();
    try testing.expectEqual(want, cfg.rules.len);
    var reg = boundary.policy.Registry.init(&cfg);

    // Local Model on Ollama's channel: a listed model allowed, a cloud one denied, a pull denied,
    // and your own rule there.
    const chat = "{\"model\":\"llama3.2:3b\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":false}";
    try expectService(&reg, 11434, "POST", "/api/chat", chat, .allow, "allow-ollama-chat-model-tag");
    try expectService(&reg, 11434, "POST", "/api/chat", "{\"model\":\"gpt-oss:120b-cloud\",\"messages\":[]}", .deny, "deny-ollama-cloud-chat");
    try expectService(&reg, 11434, "POST", "/api/pull", "{\"model\":\"llama3.2\"}", .deny, "deny-ollama-pull");
    try expectService(&reg, 11434, "GET", "/api/ps", "", .deny, "deny-ollama-ps");
    try expectService(&reg, 1234, "POST", "/v1/chat/completions", "{\"model\":\"anything\"}", .allow, "allow-lm-studio-chat");

    // A model provider's call on the network: allowed on its host, your hold on its files, and
    // its web fetch held by Anthropic's rule; a host nothing allows is denied.
    var text: boundary.policy.RuleText = undefined;
    try testing.expect(reg.verdict(.{ .host = "api.anthropic.com", .method = "POST", .path = "/v1/messages" }, false, &text).v.allows());
    try testing.expect(reg.verdict(.{ .host = "generativelanguage.googleapis.com", .method = "POST", .path = "/v1beta/models/gemini-2.5-flash:generateContent" }, false, &text).v.allows());
    const upload = reg.verdict(.{ .host = "api.openai.com", .method = "POST", .path = "/v1/files" }, false, &text);
    try testing.expectEqual(@as(?rules.Action, .hold), upload.v.action);
    try testing.expectEqualStrings("hold-openai-files", upload.rule);
    try testing.expect(reg.verdict(.{ .host = "ads.example", .method = "GET", .path = "/" }, false, &text).v.denies());
    try testing.expect(reg.verdict(.{ .host = "unlisted.example", .method = "GET", .path = "/" }, false, &text).v.denies());
    const fetch = rules.decideTools(cfg.rules, "api.anthropic.com", &.{.{ .kind = "web_fetch_20250910", .unclear = false }}, false);
    try testing.expectEqual(rules.Action.hold, fetch.action);
    try testing.expectEqualStrings("hold-anthropic-web-fetch", cfg.rules[fetch.rule.?].id);
    const search = rules.decideTools(cfg.rules, "api.anthropic.com", &.{.{ .kind = "web_search_20250305", .unclear = false }}, false);
    try testing.expectEqual(rules.Action.allow, search.action);
}

test "a computer's share holds Local Model with Google, and a second computer holds the four model extensions beside it" {
    var b: Bench = undefined;
    try b.make();
    defer b.deinit();
    // Local Model and Google alone bring 34 rules.
    const first = try b.setup("first");
    var on_first: usize = 0;
    if (!try b.installEach(first, &on_first, &.{ installed[3], installed[2] })) return;
    try testing.expectEqual(@as(usize, 34), (try b.leaseOf(first)).policy.rules.len);
    // A second computer holds all four, the first's rules counted beside them.
    const second = try b.setup("second");
    var on_second: usize = 0;
    if (!try b.installEach(second, &on_second, &installed)) return;
    try testing.expectEqual(@as(usize, 39), (try b.leaseOf(second)).policy.rules.len);
}

test "a manifest's rules may not have the names the engine keeps for the rules answers add" {
    try std.testing.expectEqualStrings(engine.core.input.ask_rule_prefix, extensions.manifest.ask_rule_prefix);
}
