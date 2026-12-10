//! A recipe turned into what Nix builds (`nix-under-recipes`, `claude-code-fetched-by-recipe`,
//! `nix-store-shared`): its flake, its lock, and the script that builds it inside the blank
//! computer made for the build. Nobody writes Nix for a recipe: all three are made from the
//! recipe, and made again the same from the same recipe and the same pins.
//!
//! - **The flake** names nixpkgs at one commit and gives one output for each architecture: every
//!   package of the recipe and every coding agent joined into one profile. An agent is a
//!   fixed-output fetch of the vendor's own file, held to the recipe's SHA-256: no `allowUnfree`,
//!   no package that runs an install script. Nothing in it reads the machine it is evaluated on.
//! - **The lock** says what the recipe resolved to: the commit of nixpkgs, the version of Nix,
//!   each package's attribute, each agent's URL and checksum, and a hash over the recipe's
//!   canonical form and all of that. The recipe and its lock are all another host needs to build
//!   the same disk, and the hash names the disk a host keeps for it.
//! - **The script** runs as root in the build computer. It installs Nix for one user, builds
//!   the flake evaluated pure, sets the profile, puts it on `PATH`, removes what would make two
//!   computers the same computer, writes a marker named for the hash, and powers off.
//!
//! The build reaches only `build_hosts`. Nothing here reaches the system: this file writes text.

const std = @import("std");
const catalog = @import("catalog.zig");
const toml = @import("toml.zig");

const Writer = std.Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Recipe = toml.Recipe;
const Arch = catalog.Arch;
const Agent = catalog.Agent;

/// The commit of nixpkgs a recipe is built from when its lock names no other. Measured on 10
/// December 2026 (`plan/recipes/decisions/nix-under-recipes.md`).
pub const default_nixpkgs_rev = "b6018f87da91d19d0ab4cf979885689b469cdd41";
/// The version of Nix the build computer installs.
pub const default_nix_version = "2.31.3";
/// The version of the lock's own format.
pub const lock_version: u32 = 1;
/// The largest lock, in bytes.
pub const lock_max: usize = 256 * 1024;

pub const rev_len = 40;
pub const nix_version_max = 16;
pub const hash_hex_len = 64;

/// What a build is pinned to beside its recipe: nixpkgs at one commit, and one version of Nix.
pub const Pin = struct {
    nixpkgs_rev: [rev_len]u8,
    nix_version_buf: [nix_version_max]u8,
    nix_version_len: u8,

    /// The pins Ravine gives a recipe registered without a lock.
    pub const pinned: Pin = init(default_nixpkgs_rev, default_nix_version) orelse @compileError("the default pins are not valid");

    /// A commit of 40 lower-case hex digits, and a version of three numbers; null otherwise.
    /// Both are written into a URL and a shell script as they are.
    pub fn init(rev: []const u8, version: []const u8) ?Pin {
        if (rev.len != rev_len) return null;
        for (rev) |b| switch (b) {
            '0'...'9', 'a'...'f' => {},
            else => return null,
        };
        if (version.len == 0 or version.len > nix_version_max) return null;
        var parts: usize = 0;
        var it = std.mem.splitScalar(u8, version, '.');
        while (it.next()) |part| {
            if (part.len == 0) return null;
            for (part) |b| {
                if (!std.ascii.isDigit(b)) return null;
            }
            parts += 1;
        }
        if (parts != 3) return null;
        var pin: Pin = .{ .nixpkgs_rev = undefined, .nix_version_buf = @splat(0), .nix_version_len = @intCast(version.len) };
        @memcpy(&pin.nixpkgs_rev, rev);
        @memcpy(pin.nix_version_buf[0..version.len], version);
        return pin;
    }

    pub fn nixVersion(p: *const Pin) []const u8 {
        return p.nix_version_buf[0..p.nix_version_len];
    }
};

// ---------------------------------------------------------------------------------------------
// The hosts a build reaches
// ---------------------------------------------------------------------------------------------

/// Every host the build of any recipe may reach, and no other: Nix's installer and its binary
/// cache, nixpkgs at its commit, and the vendors of the coding agents.
pub const build_hosts = [_][]const u8{
    "cache.nixos.org",
    "releases.nixos.org",
    "github.com",
    "objects.githubusercontent.com",
    "codeload.github.com",
    "downloads.claude.ai",
    "api.github.com",
};

pub const BuildHosts = struct {
    buf: [build_hosts.len][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(h: *const BuildHosts) []const []const u8 {
        return h.buf[0..h.len];
    }

    fn add(h: *BuildHosts, host: []const u8) void {
        for (h.slice()) |had| {
            if (std.mem.eql(u8, had, host)) return;
        }
        h.buf[h.len] = host;
        h.len += 1;
    }
};

/// The hosts the build of `recipe` reaches, each one of `build_hosts`: what every build needs,
/// and the vendor of each agent the recipe includes. A recipe with no agent reaches no vendor.
pub fn buildHosts(recipe: *const Recipe) BuildHosts {
    var hosts: BuildHosts = .{};
    // Nix's installer, its binary cache, and nixpkgs at its commit.
    for ([_][]const u8{ "releases.nixos.org", "cache.nixos.org", "github.com", "codeload.github.com", "api.github.com" }) |h| hosts.add(h);
    for (recipe.agents()) |*a| switch (a.agent) {
        .claude_code => hosts.add("downloads.claude.ai"),
        // github.com answers a release's download with a redirect to another of GitHub's hosts,
        // taken to be this one (unverified). A redirect to a host the build may not reach fails
        // the build.
        .codex => hosts.add("objects.githubusercontent.com"),
    };
    return hosts;
}

/// Whether `host` is one a build may reach.
pub fn isBuildHost(host: []const u8) bool {
    for (build_hosts) |h| {
        if (std.mem.eql(u8, h, host)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------------------------
// The flake
// ---------------------------------------------------------------------------------------------

/// A SHA-256 of 64 hex digits as Nix reads a hash: `sha256-` and the 32 bytes in base64.
pub const sri_len = 7 + 44;

pub fn sriOf(buf: *[sri_len]u8, hex: []const u8) []const u8 {
    std.debug.assert(catalog.validSha256(hex));
    var raw: [32]u8 = undefined;
    for (&raw, 0..) |*out, i| out.* = (nibble(hex[i * 2]) << 4) | nibble(hex[i * 2 + 1]);
    @memcpy(buf[0..7], "sha256-");
    const written = std.base64.standard.Encoder.encode(buf[7..], &raw);
    std.debug.assert(written.len == sri_len - 7);
    return buf;
}

/// The value of a hex digit `validSha256` took.
fn nibble(b: u8) u8 {
    return if (b <= '9') b - '0' else b - 'a' + 10;
}

/// `pkgs."a"."b"`: an attribute of nixpkgs with each of its names in quotes, so that none is
/// read as a word of the Nix language. No name holds anything a Nix string would escape.
fn writeAttr(w: *Writer, attr: []const u8) Writer.Error!void {
    std.debug.assert(catalog.validAttr(attr));
    try w.writeAll("pkgs");
    var names = std.mem.splitScalar(u8, attr, '.');
    while (names.next()) |name| try w.print(".\"{s}\"", .{name});
}

fn writeAgent(w: *Writer, pin: *const toml.AgentPin, arch: Arch) Writer.Error!void {
    const hex = pin.digest(arch) orelse {
        // The other architecture's build is not stopped by this one's missing checksum.
        try w.print("        (throw \"the recipe gives no SHA-256 of {s} for {s}\")\n", .{ pin.agent.name(), arch.name() });
        return;
    };
    var url_buf: [catalog.url_max]u8 = undefined;
    var sri_buf: [sri_len]u8 = undefined;
    try w.print(
        \\        (pkgs.runCommand "{s}-{s}" {{
        \\          src = pkgs.fetchurl {{
        \\            url = "{s}";
        \\            hash = "{s}";
        \\          }};
        \\        }} ''
        \\
    , .{ pin.agent.name(), pin.version, catalog.agentUrl(&url_buf, pin.agent, pin.version, arch), sriOf(&sri_buf, hex) });
    switch (pin.agent) {
        // The vendor publishes the program itself.
        .claude_code => try w.writeAll(
            \\          install -D -m 0755 "$src" "$out/bin/claude"
            \\
        ),
        // The vendor publishes an archive that holds the program under its target's name.
        .codex => try w.print(
            \\          tar -xzf "$src" -C "$TMPDIR"
            \\          install -D -m 0755 "$TMPDIR/{s}" "$out/bin/codex"
            \\
        , .{catalog.codexMember(arch)}),
    }
    try w.writeAll("        '')\n");
}

/// Writes the flake of `recipe` at `pin`.
pub fn writeFlake(w: *Writer, recipe: *const Recipe, pin: *const Pin) Writer.Error!void {
    try w.print(
        \\# Made by Ravine from a recipe: change the recipe, never this file.
        \\{{
        \\  description = "A Ravine recipe";
        \\
        \\  inputs.nixpkgs.url = "github:NixOS/nixpkgs/{s}";
        \\
        \\  outputs = {{ self, nixpkgs }}:
        \\    let
        \\      # Everything the recipe adds to a computer of `system`, as one profile.
        \\      profile = system: agents:
        \\        let
        \\          pkgs = nixpkgs.legacyPackages.${{system}};
        \\        in
        \\        pkgs.symlinkJoin {{
        \\          name = "ravine-recipe";
        \\          paths = [
        \\
    , .{&pin.nixpkgs_rev});
    for (recipe.packages()) |*p| {
        try w.writeAll("            ");
        try writeAttr(w, p.attr());
        try w.writeAll("\n");
    }
    try w.writeAll(
        \\          ] ++ (agents pkgs);
        \\        };
        \\    in
        \\    {
        \\
    );
    for (std.enums.values(Arch)) |arch| {
        try w.print("      packages.\"{s}\".default = profile \"{s}\" (pkgs: [\n", .{ arch.nixSystem(), arch.nixSystem() });
        for (recipe.agents()) |*a| try writeAgent(w, a, arch);
        try w.writeAll("      ]);\n");
    }
    try w.writeAll(
        \\    };
        \\}
        \\
    );
}

pub fn flakeAlloc(gpa: std.mem.Allocator, recipe: *const Recipe, pin: *const Pin) error{OutOfMemory}![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    writeFlake(&aw.writer, recipe, pin) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------------------------------------
// The lock
// ---------------------------------------------------------------------------------------------

/// What the content hash is taken over, before the recipe and the lock: a hash of anything else
/// is never one of a recipe.
const hash_domain = "ravine recipe lock v1\n";

fn hexOf(digest: [Sha256.digest_length]u8) [hash_hex_len]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

/// The lock's members but its hash, as canonical JSON: every recipe and pin has one such text.
fn writeLockBody(jw: *std.json.Stringify, recipe: *const Recipe, pin: *const Pin, recipe_sha256: []const u8) Writer.Error!void {
    try jw.objectField("lock_version");
    try jw.write(lock_version);
    try jw.objectField("system");
    try jw.write(recipe.system.name());
    try jw.objectField("nix_version");
    try jw.write(pin.nixVersion());
    try jw.objectField("nixpkgs_rev");
    try jw.write(@as([]const u8, &pin.nixpkgs_rev));
    try jw.objectField("packages");
    try jw.beginArray();
    for (recipe.packages()) |*p| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(p.name);
        try jw.objectField("version");
        try jw.write(p.version);
        try jw.objectField("attr");
        try jw.write(p.attr());
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("agents");
    try jw.beginArray();
    for (recipe.agents()) |*a| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(a.agent.name());
        try jw.objectField("version");
        try jw.write(a.version);
        // Each architecture the recipe gives a checksum for, with the URL it is fetched from.
        for (std.enums.values(Arch)) |arch| {
            const hex = a.digest(arch) orelse continue;
            var url_buf: [catalog.url_max]u8 = undefined;
            try jw.objectField(arch.name());
            try jw.beginObject();
            try jw.objectField("url");
            try jw.write(catalog.agentUrl(&url_buf, a.agent, a.version, arch));
            try jw.objectField("sha256");
            try jw.write(hex);
            try jw.endObject();
        }
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("recipe_sha256");
    try jw.write(recipe_sha256);
}

fn writeLock(w: *Writer, recipe: *const Recipe, pin: *const Pin, recipe_sha256: []const u8, content_hash: ?[]const u8) Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    try writeLockBody(&jw, recipe, pin, recipe_sha256);
    if (content_hash) |hash| {
        try jw.objectField("content_hash");
        try jw.write(hash);
    }
    try jw.endObject();
    try w.writeAll("\n");
}

/// A recipe's lock: its text, and the hash that names what the recipe builds.
pub const Lock = struct {
    /// The lock as it is stored and sent: canonical JSON, from the allocator that made it.
    text: []u8,
    /// SHA-256 of the recipe's canonical form.
    recipe_sha256: [hash_hex_len]u8,
    /// SHA-256 over the recipe's canonical form and every other member of the lock.
    content_hash: [hash_hex_len]u8,

    pub fn deinit(l: *Lock, gpa: std.mem.Allocator) void {
        gpa.free(l.text);
        l.* = undefined;
    }
};

/// Makes the lock of `recipe` at `pin`. The same recipe, in whatever spacing, order and
/// comments it was written, and the same pin give the same lock, byte for byte.
pub fn lockAlloc(gpa: std.mem.Allocator, recipe: *const Recipe, pin: *const Pin) error{OutOfMemory}!Lock {
    const canonical = try toml.canonicalAlloc(gpa, recipe);
    defer gpa.free(canonical);
    var recipe_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(canonical, &recipe_digest, .{});
    const recipe_sha256 = hexOf(recipe_digest);

    var body: Writer.Allocating = .init(gpa);
    defer body.deinit();
    writeLock(&body.writer, recipe, pin, &recipe_sha256, null) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };

    var hasher = Sha256.init(.{});
    hasher.update(hash_domain);
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, canonical.len, .little);
    hasher.update(&len_buf);
    hasher.update(canonical);
    hasher.update(body.written());
    const content_hash = hexOf(hasher.finalResult());

    var full: Writer.Allocating = .init(gpa);
    defer full.deinit();
    writeLock(&full.writer, recipe, pin, &recipe_sha256, &content_hash) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return .{ .text = try full.toOwnedSlice(), .recipe_sha256 = recipe_sha256, .content_hash = content_hash };
}

pub const VerifyError = error{
    /// The lock is larger than `lock_max`.
    TooLarge,
    /// The lock is not JSON, or names no commit of nixpkgs and no version of Nix that are ones.
    BadLock,
    /// The lock is not the one this recipe has at its pins: it was made for another recipe,
    /// changed since, or made by a Ravine that resolves a recipe differently.
    LockMismatch,
    OutOfMemory,
};

/// What a lock that holds says.
pub const Verified = struct {
    pin: Pin,
    content_hash: [hash_hex_len]u8,
};

/// Holds `lock_text` to `recipe`: reads only its pins, makes the recipe's lock at those pins
/// again, and takes the lock only when it is that text, byte for byte. Nothing else of a lock
/// is ever trusted, so a lock that came from another host can make a build fetch nothing the
/// recipe and the pins do not name.
pub fn verifyLock(gpa: std.mem.Allocator, recipe: *const Recipe, lock_text: []const u8) VerifyError!Verified {
    if (lock_text.len > lock_max) return error.TooLarge;
    const Pins = struct { nixpkgs_rev: []const u8, nix_version: []const u8 };
    const parsed = std.json.parseFromSlice(Pins, gpa, lock_text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadLock,
    };
    defer parsed.deinit();
    const pin = Pin.init(parsed.value.nixpkgs_rev, parsed.value.nix_version) orelse return error.BadLock;
    var lock = try lockAlloc(gpa, recipe, &pin);
    defer lock.deinit(gpa);
    if (!std.mem.eql(u8, lock.text, lock_text)) return error.LockMismatch;
    return .{ .pin = pin, .content_hash = lock.content_hash };
}

// ---------------------------------------------------------------------------------------------
// The build script
// ---------------------------------------------------------------------------------------------

/// Where the build keeps its files in the build computer, and what it leaves there.
pub const guest_dir = "/var/lib/ravine/recipe";
/// The profile that holds what the recipe added.
pub const guest_profile = "/nix/var/nix/profiles/ravine";
/// What puts the profile on the `PATH` of every login shell.
pub const guest_profile_script = "/etc/profile.d/ravine-recipe.sh";
/// What a build removes, so that no two computers made from its disk are the same computer.
/// `/etc/machine-id` is not here: it is left empty, which systemd fills on the next boot.
pub const identity_files = [_][]const u8{
    "/var/lib/dbus/machine-id",
    "/etc/ssh/ssh_host_ed25519_key",
    "/etc/ssh/ssh_host_ed25519_key.pub",
    "/etc/ssh/ssh_host_ecdsa_key",
    "/etc/ssh/ssh_host_ecdsa_key.pub",
    "/etc/ssh/ssh_host_rsa_key",
    "/etc/ssh/ssh_host_rsa_key.pub",
    "/var/lib/systemd/random-seed",
};

pub const marker_max = guest_dir.len + "/built-".len + hash_hex_len;

/// The file a build leaves once every step of it is done, named for the recipe's content hash:
/// a disk that holds it was built from that recipe at those pins, to the end.
pub fn markerPath(buf: *[marker_max]u8, content_hash: *const [hash_hex_len]u8) []const u8 {
    const prefix = guest_dir ++ "/built-";
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..], content_hash);
    return buf;
}

/// The line a heredoc of the script ends at. No flake holds it: a flake is made of the recipe's
/// names, versions, checksums and URLs, none of which holds an upper-case word of this length.
const flake_end = "RAVINE_FLAKE_END";

pub const ScriptError = Writer.Error || error{
    /// The flake holds the line the script would end it at.
    FlakeEndsScript,
};

/// Writes the script that builds `flake` in the build computer, for the lock whose hash is
/// `content_hash`. It runs as root, once, and holds no secret and reads none.
pub fn writeBuildScript(w: *Writer, flake: []const u8, pin: *const Pin, content_hash: *const [hash_hex_len]u8) ScriptError!void {
    if (std.mem.indexOf(u8, flake, flake_end) != null) return error.FlakeEndsScript;
    const v = pin.nixVersion();
    try w.print(
        \\#!/bin/sh
        \\# Made by Ravine from a recipe. It runs once, as root, in the blank computer made to build
        \\# that recipe, and reaches only the hosts the build is allowed. It installs Nix for one
        \\# user, builds the recipe's flake evaluated pure, sets the profile and puts it on PATH,
        \\# removes what would make two computers the same computer, and powers off. A step that
        \\# fails ends it: no marker is left, and the disk is not kept.
        \\set -eu
        \\umask 022
        \\export HOME=/root USER=root LC_ALL=C
        \\
        \\dir={[dir]s}
        \\stage='start'
        \\say() {{ printf 'ravine-recipe: %s\n' "$*"; }}
        \\finish() {{
        \\  status=$?
        \\  trap - EXIT
        \\  if [ "$status" -ne 0 ]; then
        \\    say "failed at stage $stage (exit $status)"
        \\    rm -f "$dir"/built-*
        \\  fi
        \\  sync
        \\  systemctl poweroff || poweroff || true
        \\  exit "$status"
        \\}}
        \\trap finish EXIT
        \\
        \\[ "$(id -u)" -eq 0 ] || {{ say "this runs as root"; exit 1; }}
        \\mkdir -p "$dir/flake"
        \\cd "$dir"
        \\rm -f "$dir"/built-*
        \\
        \\stage='flake'
        \\cat > "$dir/flake/flake.nix" <<'{[end]s}'
        \\
    , .{ .dir = guest_dir, .end = flake_end });
    try w.writeAll(flake);
    if (flake.len == 0 or flake[flake.len - 1] != '\n') try w.writeAll("\n");
    try w.print(
        \\{[end]s}
        \\
        \\stage='nix-install'
        \\find_nix() {{
        \\  for candidate in /nix/store/*-nix-{[v]s}/bin/nix; do
        \\    if [ -x "$candidate" ]; then
        \\      printf '%s\n' "$candidate"
        \\      return 0
        \\    fi
        \\  done
        \\  return 1
        \\}}
        \\if ! find_nix >/dev/null; then
        \\  say "installing Nix {[v]s} for one user"
        \\  mkdir -p /etc/nix
        \\  # Nix run by root alone builds as root: there is no group of build users to hand a build to.
        \\  printf '%s\n' 'build-users-group =' > /etc/nix/nix.conf
        \\  curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
        \\    --output "$dir/nix-install" "https://releases.nixos.org/nix/nix-{[v]s}/install"
        \\  sh "$dir/nix-install" --no-daemon
        \\  rm -f "$dir/nix-install"
        \\fi
        \\nix=$(find_nix) || {{ say "Nix {[v]s} is not installed"; exit 1; }}
        \\
        \\stage='nix-build'
        \\say "building the recipe"
        \\out=$("$nix" build --extra-experimental-features 'nix-command flakes' --pure-eval \
        \\  --no-write-lock-file --no-link --print-out-paths "path:$dir/flake#default")
        \\[ -n "$out" ] && [ -e "$out" ] || {{ say "Nix built nothing"; exit 1; }}
        \\
        \\stage='profile'
        \\"${{nix%/nix}}/nix-env" --profile {[profile]s} --set "$out"
        \\cat > {[profile_script]s} <<'RAVINE_PROFILE_END'
        \\# Made by Ravine: what the computer's recipe added.
        \\export PATH="{[profile]s}/bin:$PATH"
        \\RAVINE_PROFILE_END
        \\chmod 0644 {[profile_script]s}
        \\
        \\stage='identity'
        \\# The seed is saved now, by its own unit, so that powering off does not write it again.
        \\systemctl stop systemd-random-seed.service 2>/dev/null || true
        \\: > /etc/machine-id
        \\rm -f /var/lib/dbus/machine-id
        \\rm -f /etc/ssh/ssh_host_*
        \\rm -f /var/lib/systemd/random-seed
        \\
        \\stage='marker'
        \\printf '%s\n' '{[hash]s}' > "$dir/built-{[hash]s}"
        \\say "built {[hash]s}"
        \\
    , .{ .end = flake_end, .v = v, .profile = guest_profile, .profile_script = guest_profile_script, .hash = content_hash });
}

pub fn buildScriptAlloc(gpa: std.mem.Allocator, flake: []const u8, pin: *const Pin, content_hash: *const [hash_hex_len]u8) (error{ OutOfMemory, FlakeEndsScript })![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    writeBuildScript(&aw.writer, flake, pin, content_hash) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.FlakeEndsScript => return error.FlakeEndsScript,
    };
    return aw.toOwnedSlice();
}
