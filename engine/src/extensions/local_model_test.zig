//! The Local Model extension's rules on the calls to Ollama and LM Studio, read as the rules of a
//! service of the Mac read a call (`operation-of-a-request`): the service, the method, the path
//! prefix and a field of the body, a deny over a hold over an allow, and a call no rule allows
//! denied. The tests read real request bodies with the shipped rules and check each verdict.

const std = @import("std");
const manifest = @import("manifest.zig");
const registry = @import("registry.zig");

const testing = std.testing;
const gpa = testing.allocator;

const Verdict = enum { allow, hold, deny };

/// One request to a service of the Mac, as a rule reads it: the port it is granted on, its method
/// and path, and its body.
const Call = struct { port: u16, method: []const u8, path: []const u8, body: []const u8 };

/// The one string a body's top-level `key` holds: null when the body is not JSON or names any key
/// twice, or the key is absent, not a string or longer than a field value may be: a field is read
/// as one string that fits, or not clearly at all.
fn fieldOne(arena: std.mem.Allocator, body: []const u8, key: []const u8) ?[]const u8 {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .duplicate_field_behavior = .@"error" }) catch return null;
    const object = switch (root) {
        .object => |o| o,
        else => return null,
    };
    return switch (object.get(key) orelse return null) {
        .string => |s| if (s.len <= manifest.limits.field_bytes) s else null,
        else => null,
    };
}

fn opHolds(f: manifest.Field, value: []const u8) bool {
    for (f.values) |want| {
        const hit = switch (f.op) {
            .equals => std.mem.eql(u8, value, want),
            .prefix => std.mem.startsWith(u8, value, want),
            .suffix => std.mem.endsWith(u8, value, want),
        };
        if (hit) return true;
    }
    return false;
}

/// Whether a rule matches a call: its service, its method and its path prefix, and its field. An
/// allow matches only a field read as one string that compares true; a hold or a deny matches
/// unless the field is read as one string that compares true with none of its values.
fn ruleMatches(arena: std.mem.Allocator, rule: manifest.Rule, call: Call) bool {
    if (rule.service != call.port) return false;
    if (rule.method.len > 0 and !std.mem.eql(u8, rule.method, call.method)) return false;
    if (rule.path.len > 0 and !std.mem.startsWith(u8, call.path, rule.path)) return false;
    const f = rule.field orelse return true;
    const read = fieldOne(arena, call.body, f.key);
    return switch (rule.action) {
        .allow => read != null and opHolds(f, read.?),
        .hold, .deny => !(read != null and !opHolds(f, read.?)),
    };
}

fn decide(arena: std.mem.Allocator, rules: []const manifest.Rule, call: Call) Verdict {
    var hold = false;
    var allow = false;
    for (rules) |r| {
        if (!ruleMatches(arena, r, call)) continue;
        switch (r.action) {
            .deny => return .deny,
            .hold => hold = true,
            .allow => allow = true,
        }
    }
    if (hold) return .hold;
    return if (allow) .allow else .deny;
}

fn localModel() !manifest.Manifest {
    const s = for (registry.shipped) |s| {
        if (std.mem.eql(u8, s.id, "local-model")) break s;
    } else return error.TestUnexpectedResult;
    return manifest.parseAndValidate(gpa, s.bytes, null);
}

const ollama = 11434;
const lm_studio = 1234;

test "local model: the shipped rules allow and deny real Ollama and LM Studio requests as the design says" {
    var m = try localModel();
    defer m.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const chat = "{\"model\":\"@\",\"messages\":[{\"role\":\"user\",\"content\":\"Why is the sky blue?\"}],\"stream\":false}";
    const generate = "{\"model\":\"@\",\"prompt\":\"Why is the sky blue?\",\"stream\":false}";
    const compat = "{\"model\":\"@\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}";
    const show = "{\"model\":\"@\"}";
    const names = [_]struct { model: []const u8, want: Verdict }{
        .{ .model = "llama3.2", .want = .allow },
        .{ .model = "llama3.2:3b", .want = .allow },
        .{ .model = "llama3.1:8b-instruct-q4_K_M", .want = .allow },
        .{ .model = "qwen3:30b", .want = .allow },
        .{ .model = "qwen2.5-coder:7b", .want = .allow },
        .{ .model = "gemma3:27b", .want = .allow },
        .{ .model = "mistral:latest", .want = .allow },
        .{ .model = "deepseek-r1:8b", .want = .allow },
        .{ .model = "gpt-oss:20b", .want = .allow },
        // Cloud models, of a listed family or not.
        .{ .model = "gpt-oss:120b-cloud", .want = .deny },
        .{ .model = "gpt-oss:cloud", .want = .deny },
        .{ .model = "llama3.2:3b-Cloud", .want = .deny },
        .{ .model = "llama3.2:3b-CLOUD", .want = .deny },
        .{ .model = "llama3.2:CLOUD", .want = .deny },
        .{ .model = "qwen3-coder:480b-cloud", .want = .deny },
        .{ .model = "deepseek-v3.1:671b-cloud", .want = .deny },
        // Names outside the list, however close.
        .{ .model = "llama3", .want = .deny },
        .{ .model = "llama3.2-vision:11b", .want = .deny },
        .{ .model = "llama3.20", .want = .deny },
        .{ .model = "qwen3-coder:30b", .want = .deny },
        .{ .model = "LLAMA3.2", .want = .deny },
        .{ .model = " llama3.2", .want = .deny },
        .{ .model = "hf.co/someone/model:Q4_K_M", .want = .deny },
        .{ .model = "unknown:7b", .want = .deny },
        .{ .model = "", .want = .deny },
    };
    const routes = [_]struct { path: []const u8, template: []const u8 }{
        .{ .path = "/api/chat", .template = chat },
        .{ .path = "/api/generate", .template = generate },
        .{ .path = "/api/show", .template = show },
        .{ .path = "/v1/chat/completions", .template = compat },
    };
    for (routes) |route| for (names) |n| {
        const body = try std.mem.replaceOwned(u8, a, route.template, "@", n.model);
        const got = decide(a, m.rules, .{ .port = ollama, .method = "POST", .path = route.path, .body = body });
        testing.expectEqual(n.want, got) catch |err| {
            std.debug.print("POST {s} model {s}: {t}, not {t}\n", .{ route.path, n.model, got, n.want });
            return err;
        };
    };

    const cases = [_]struct { call: Call, want: Verdict, what: []const u8 }{
        // What it reads of Ollama.
        .{ .call = .{ .port = ollama, .method = "GET", .path = "/api/tags", .body = "" }, .want = .allow, .what = "list models" },
        .{ .call = .{ .port = ollama, .method = "GET", .path = "/api/version", .body = "" }, .want = .allow, .what = "version" },
        .{ .call = .{ .port = ollama, .method = "GET", .path = "/v1/models", .body = "" }, .want = .allow, .what = "OpenAI-compatible list" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/tags", .body = "{}" }, .want = .deny, .what = "list models by POST" },
        .{ .call = .{ .port = ollama, .method = "GET", .path = "/api/ps", .body = "" }, .want = .deny, .what = "not listed" },
        .{ .call = .{ .port = ollama, .method = "GET", .path = "/api/chat", .body = "" }, .want = .deny, .what = "chat by GET" },
        // A body that does not name its model once, as a string, is not read as one.
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "" }, .want = .deny, .what = "no body" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "not json" }, .want = .deny, .what = "not JSON" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"model\":\"llama3.2\"" }, .want = .deny, .what = "cut body" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"messages\":[]}" }, .want = .deny, .what = "no model" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"model\":null}" }, .want = .deny, .what = "null model" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"model\":[\"llama3.2\"]}" }, .want = .deny, .what = "a list of models" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"model\":{\"name\":\"llama3.2\"}}" }, .want = .deny, .what = "an object as model" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "[{\"model\":\"llama3.2\"}]" }, .want = .deny, .what = "a list as body" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/show", .body = "{\"name\":\"llama3.2\"}" }, .want = .deny, .what = "the older key of show" },
        // Ollama keeps the last of a key named twice, so no body that names its model twice is read.
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"model\":\"llama3.2\",\"model\":\"gpt-oss:120b-cloud\"}" }, .want = .deny, .what = "model twice, the cloud one last" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"model\":\"gpt-oss:120b-cloud\",\"model\":\"llama3.2\"}" }, .want = .deny, .what = "model twice, the cloud one first" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"mod\\u0065l\":\"llama3.2\",\"model\":\"llama3.2\"}" }, .want = .deny, .what = "model twice, one written with an escape" },
        // An escape is read as the character it is.
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"model\":\"llama3.2\\u003a3b\"}" }, .want = .allow, .what = "an escaped colon in a local model" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"model\":\"llama3.2\\u003acloud\"}" }, .want = .deny, .what = "an escaped colon before cloud" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = "{\"model\":\"llama3.2:3b-cl\\u006fud\"}" }, .want = .deny, .what = "cloud with an escaped letter" },
        // The management of models never passes, whatever it names.
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/pull", .body = "{\"model\":\"llama3.2\"}" }, .want = .deny, .what = "pull" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/pull", .body = "{\"name\":\"llama3.2\",\"stream\":false}" }, .want = .deny, .what = "pull by the older key" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/push", .body = "{\"model\":\"me/llama3.2\"}" }, .want = .deny, .what = "push" },
        .{ .call = .{ .port = ollama, .method = "DELETE", .path = "/api/delete", .body = "{\"model\":\"llama3.2\"}" }, .want = .deny, .what = "delete" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/create", .body = "{\"model\":\"mine\",\"from\":\"llama3.2\"}" }, .want = .deny, .what = "create" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/copy", .body = "{\"source\":\"llama3.2\",\"destination\":\"mine\"}" }, .want = .deny, .what = "copy" },
        .{ .call = .{ .port = ollama, .method = "HEAD", .path = "/api/blobs/sha256:0123456789abcdef", .body = "" }, .want = .deny, .what = "blob check" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/blobs/sha256:0123456789abcdef", .body = "bytes" }, .want = .deny, .what = "blob upload" },
        // Calls that are not allowed by default, even to a local model.
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/api/embed", .body = "{\"model\":\"llama3.2\",\"input\":\"x\"}" }, .want = .deny, .what = "embeddings" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/v1/embeddings", .body = "{\"model\":\"llama3.2\",\"input\":\"x\"}" }, .want = .deny, .what = "compatible embeddings" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/v1/completions", .body = "{\"model\":\"llama3.2\",\"prompt\":\"x\"}" }, .want = .deny, .what = "compatible completions" },
        // LM Studio: its own port, its own two rules, nothing else.
        .{ .call = .{ .port = lm_studio, .method = "GET", .path = "/v1/models", .body = "" }, .want = .allow, .what = "LM Studio list" },
        .{ .call = .{ .port = lm_studio, .method = "POST", .path = "/v1/chat/completions", .body = "{\"model\":\"qwen2.5-7b-instruct\",\"messages\":[]}" }, .want = .allow, .what = "LM Studio chat" },
        .{ .call = .{ .port = lm_studio, .method = "POST", .path = "/v1/embeddings", .body = "{\"model\":\"nomic\",\"input\":\"x\"}" }, .want = .deny, .what = "LM Studio embeddings" },
        .{ .call = .{ .port = lm_studio, .method = "GET", .path = "/api/v0/models", .body = "" }, .want = .deny, .what = "LM Studio's own list" },
        .{ .call = .{ .port = lm_studio, .method = "POST", .path = "/api/chat", .body = "{\"model\":\"llama3.2\"}" }, .want = .deny, .what = "Ollama's route on LM Studio's port" },
        .{ .call = .{ .port = ollama, .method = "POST", .path = "/v1/chat/completions", .body = "{\"model\":\"qwen2.5-7b-instruct\"}" }, .want = .deny, .what = "an unlisted model on Ollama's port" },
        // A port no rule names.
        .{ .call = .{ .port = 9999, .method = "GET", .path = "/api/tags", .body = "" }, .want = .deny, .what = "another port" },
    };
    for (cases) |c| {
        const got = decide(a, m.rules, c.call);
        testing.expectEqual(c.want, got) catch |err| {
            std.debug.print("{s}: {s} {s} on {d}: {t}, not {t}\n", .{ c.what, c.call.method, c.call.path, c.call.port, got, c.want });
            return err;
        };
    }

    // A model name of exactly the longest a field holds is read; one byte more is not read at all.
    var long: [manifest.limits.field_bytes + 1]u8 = undefined;
    @memcpy(long[0.."llama3.2:".len], "llama3.2:");
    @memset(long["llama3.2:".len..], 'a');
    for ([_]struct { name: []const u8, want: Verdict }{
        .{ .name = long[0..manifest.limits.field_bytes], .want = .allow },
        .{ .name = &long, .want = .deny },
    }) |c| {
        const body = try std.fmt.allocPrint(a, "{{\"model\":\"{s}\"}}", .{c.name});
        try testing.expectEqual(c.want, decide(a, m.rules, .{ .port = ollama, .method = "POST", .path = "/api/chat", .body = body }));
    }
}

test "local model: a name is allowed only when it is listed and is not a cloud model, whatever it is made of" {
    var m = try localModel();
    defer m.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // The reference: the families written by hand here, and the suffixes of a cloud model.
    const families = [_][]const u8{ "llama3.2", "llama3.1", "qwen3", "qwen2.5-coder", "gemma3", "mistral", "deepseek-r1", "gpt-oss" };
    const cloud = [_][]const u8{ "-cloud", ":cloud", "-Cloud", ":Cloud", "-CLOUD", ":CLOUD" };
    const parts = [_][]const u8{ "", ":", "-", ".", "3b", "8b-instruct", "latest", "q4_K_M", "-cl", "oud", "cloud", "Cloud", "x", "7", "-coder", "-vision", "/" };
    const routes = [_][]const u8{ "/api/chat", "/api/generate", "/api/show", "/v1/chat/completions" };
    var prng = std.Random.DefaultPrng.init(0x10ca1_0de1);
    const random = prng.random();
    var allowed: usize = 0;
    var cloud_seen: usize = 0;
    for (0..20_000) |_| {
        var name: std.ArrayList(u8) = .empty;
        defer name.deinit(gpa);
        // A listed family, or the start of one, or a name of nothing the list has.
        switch (random.uintLessThan(u8, 4)) {
            0, 1 => try name.appendSlice(gpa, families[random.uintLessThan(usize, families.len)]),
            2 => try name.appendSlice(gpa, families[random.uintLessThan(usize, families.len)][0..random.uintLessThan(usize, 5)]),
            else => try name.appendSlice(gpa, "other"),
        }
        for (0..random.uintLessThan(u8, 4)) |_| try name.appendSlice(gpa, parts[random.uintLessThan(usize, parts.len)]);
        if (random.boolean()) try name.appendSlice(gpa, cloud[random.uintLessThan(usize, cloud.len)]);
        const is_cloud = for (cloud) |suffix| {
            if (std.mem.endsWith(u8, name.items, suffix)) break true;
        } else false;
        const listed = for (families) |f| {
            if (std.mem.eql(u8, name.items, f)) break true;
            if (name.items.len > f.len and std.mem.startsWith(u8, name.items, f) and name.items[f.len] == ':') break true;
        } else false;
        const fits = name.items.len > 0 and name.items.len <= manifest.limits.field_bytes;
        const want: Verdict = if (listed and !is_cloud and fits) .allow else .deny;
        if (want == .allow) allowed += 1;
        if (is_cloud) cloud_seen += 1;
        const body = try std.fmt.allocPrint(a, "{{\"model\":\"{s}\"}}", .{name.items});
        for (routes) |route| {
            const got = decide(a, m.rules, .{ .port = ollama, .method = "POST", .path = route, .body = body });
            testing.expectEqual(want, got) catch |err| {
                std.debug.print("POST {s} model {s}: {t}, not {t}\n", .{ route, name.items, got, want });
                return err;
            };
            // Never a cloud model, and never a name off the list.
            if (is_cloud or !listed) try testing.expectEqual(Verdict.deny, got);
        }
        _ = arena.reset(.retain_capacity);
    }
    // The run covered both sides.
    try testing.expect(allowed > 500 and cloud_seen > 2000);
}

test "local model: without its cloud denies a cloud model of a listed family passes (planted fault)" {
    var m = try localModel();
    defer m.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var kept: std.ArrayList(manifest.Rule) = .empty;
    defer kept.deinit(gpa);
    var dropped: usize = 0;
    for (m.rules) |r| {
        if (std.mem.startsWith(u8, r.id, "deny-ollama-cloud-")) {
            dropped += 1;
            continue;
        }
        try kept.append(gpa, r);
    }
    try testing.expectEqual(@as(usize, 9), dropped);
    // The denies are what stops a cloud model: the list alone lets it by, and with them it does not.
    for ([_][]const u8{ "/api/chat", "/api/generate", "/api/show", "/v1/chat/completions" }) |path| {
        const call: Call = .{ .port = ollama, .method = "POST", .path = path, .body = "{\"model\":\"gpt-oss:120b-cloud\"}" };
        try testing.expectEqual(Verdict.allow, decide(a, kept.items, call));
        try testing.expectEqual(Verdict.deny, decide(a, m.rules, call));
    }
    // Likewise the denies of model management: without them nothing but the list's absence of a
    // route would stop a pull, so a rule that allowed it would pass; with them it cannot.
    var with_allow: std.ArrayList(manifest.Rule) = .empty;
    defer with_allow.deinit(gpa);
    try with_allow.appendSlice(gpa, m.rules);
    var everything = m.rules[0];
    everything.id = "allow-everything";
    everything.method = "";
    everything.path = "";
    everything.field = null;
    try with_allow.append(gpa, everything);
    const pull: Call = .{ .port = ollama, .method = "POST", .path = "/api/pull", .body = "{\"model\":\"llama3.2\"}" };
    try testing.expectEqual(Verdict.deny, decide(a, with_allow.items, pull));
    var no_pull: std.ArrayList(manifest.Rule) = .empty;
    defer no_pull.deinit(gpa);
    for (with_allow.items) |r| {
        if (!std.mem.eql(u8, r.id, "deny-ollama-pull")) try no_pull.append(gpa, r);
    }
    try testing.expectEqual(Verdict.allow, decide(a, no_pull.items, pull));
}
