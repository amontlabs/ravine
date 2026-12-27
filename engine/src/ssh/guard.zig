//! What `ravine proxy` checks before it hands a connection over. The computer is hostile to the
//! extent its `sshd` is the agent's, and an ssh command line can turn on, for one connection,
//! what the managed entry turns off. So the check reads the settings ssh will use (`ssh -G`,
//! with the arguments of the ssh that started `ravine proxy`) and refuses, whatever the file said:
//!
//! - `ForwardAgent`, `ForwardX11` and `ForwardX11Trusted` anything but `no`: the computer would
//!   use the Mac's keys or its screen;
//! - any `RemoteForward`, the reverse dynamic kind (`-R 1080`) included: every process in the
//!   computer would use the Mac's network, with nothing in the record (S4);
//! - `Tunnel` anything but `no`: a network device in the Mac (`-w`);
//! - `ControlMaster` anything but `no`, or a `ControlPath` other than `none`: a later `ssh -O
//!   forward` through the shared connection starts no `ravine proxy` and passes no check (S3);
//! - a `SendEnv` or `SetEnv` of anything beyond `LANG`, `LC_*`, `GIT_PROTOCOL` (git sends it so
//!   that a server speaks protocol 2), `COLORTERM` and `NO_COLOR` (how the terminal shows colour),
//!   and what the policy lists as allowed: values of the Mac would be sent to a computer whose
//!   `sshd` accepts them (S5);
//! - the escape command line (`~C`), through which a forward is added in a running session, unless
//!   it is off or the escape character is none;
//! - a way to sign in other than the key (a password, a keyboard prompt the computer writes), a
//!   host key check weaker than `yes`, a command that gives other host keys, an agent, delegated
//!   credentials, and a proxy command that is not `ravine proxy` of the computer asked for (S2):
//!   an option on the command line, or a setting of the user's the entry does not hold, could turn
//!   them on;
//!
//! A local forward (`-L`) and a dynamic one (`-D`) listen on the Mac and carry nothing of it into
//! the computer, so they pass: an editor and T3 Code need them. The output is read in whole, and
//! a setting that is missing, in the form it should have, is a refusal: the check never allows
//! what it could not read.

const std = @import("std");
const io = @import("io");
const sys = io.sys;

/// What the user allows beyond the locale, and which computer the connection is for.
pub const Policy = struct {
    /// Names or patterns of variables that may be sent besides those of `isDefaultEnv`, as ssh
    /// writes them in `SendEnv`. None unless the user said so.
    extra_env: []const []const u8 = &.{},
    /// The computer `ravine proxy` was given: the connection must run the proxy of that computer.
    /// Null for an ssh that only jumped through one, which runs no proxy of Ravine's.
    computer: ?u64 = null,
    /// The registered host the computer is on, for a computer of another machine: the
    /// connection must run the proxy of that computer on that host. Null for a computer of this
    /// machine, whose proxy names no host.
    host: ?[]const u8 = null,
    /// Ravine's data directory, when known (`ravine proxy` always passes it): pins
    /// `UserKnownHostsFile`, `IdentityFile`, and optional `CertificateFile` to the exact
    /// Ravine-managed paths under this directory.
    data_dir: ?[]const u8 = null,
};

/// Why a connection was refused.
pub const Reason = enum {
    forward_agent,
    forward_x11,
    forward_x11_trusted,
    remote_forward,
    tunnel,
    control_master,
    control_path,
    send_env,
    set_env,
    /// `~C` opens a command line in the session, through which a forward is added later.
    escape_commandline,
    password_login,
    keyboard_login,
    login_methods,
    host_key_checking,
    local_command,
    identity_file,
    delegated_credentials,
    identity_agent,
    /// The connection does not run `ravine proxy` of the computer it was started for.
    other_computer,
    /// `ProxyUseFdpass=yes` on a remote host's proxy (`--host`), which must stay alive to relay and
    /// reap the hop session instead of passing its descriptor and exiting.
    proxy_fdpass,
    /// A setting the check needs is not in what ssh printed.
    missing_setting,
};

pub const Refusal = struct {
    reason: Reason,
    /// The setting's name, as ssh prints it, and what it was set to. Slices of the output read.
    key: []const u8,
    value: []const u8,
};

/// What the connection will do, when it is allowed.
pub const Facts = struct {
    /// Whether ssh asked for the socket to be passed back, not relayed (`ProxyUseFdpass`).
    fdpass: bool,
    /// The forwards of the Mac's own ports that the connection asks for.
    local_forwards: u16,
    dynamic_forwards: u16,
};

pub const Verdict = union(enum) {
    allowed: Facts,
    refused: Refusal,
};

fn same(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Whether a `SendEnv` pattern or a `SetEnv` name is one that is always sent: the locale (`LANG`,
/// `LC_*`, or one `LC_` variable written out), `GIT_PROTOCOL`, which git (2.26 and later) sends
/// so that a server speaks protocol version 2 (its value is a version tag), and `COLORTERM` and
/// `NO_COLOR`, which say how the terminal shows colour and which Debian and Ubuntu send from the
/// system's own settings, where the user's cannot take them back.
pub fn isDefaultEnv(name: []const u8) bool {
    for ([_][]const u8{ "LANG", "LC_*", "GIT_PROTOCOL", "COLORTERM", "NO_COLOR" }) |sent| {
        if (std.mem.eql(u8, name, sent)) return true;
    }
    if (!std.mem.startsWith(u8, name, "LC_") or name.len == 3) return false;
    for (name[3..]) |ch| {
        if (!(std.ascii.isUpper(ch) or std.ascii.isDigit(ch) or ch == '_')) return false;
    }
    return true;
}

/// The most bytes of a pattern the user may allow.
pub const pattern_max = 64;

/// A pattern of `--allow-env`: letters, digits, `_` and the wildcards `*` and `?`, with at least
/// one character that is none of the wildcards, so that it never allows every variable.
pub fn validEnvPattern(s: []const u8) bool {
    if (s.len == 0 or s.len > pattern_max) return false;
    var solid = false;
    for (s) |ch| {
        if (ch == '*' or ch == '?') continue;
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
        solid = true;
    }
    return solid;
}

fn allowedEnv(name: []const u8, policy: Policy) bool {
    if (isDefaultEnv(name)) return true;
    for (policy.extra_env) |e| {
        if (std.mem.eql(u8, e, name)) return true;
    }
    return false;
}

/// The words of a value, split at spaces and tabs that are not inside double quotes. A word keeps
/// its quotes.
const Words = struct {
    rest: []const u8,

    fn next(self: *Words) ?[]const u8 {
        const trimmed = std.mem.trimStart(u8, self.rest, " \t");
        if (trimmed.len == 0) return null;
        var quoted = false;
        var end: usize = 0;
        while (end < trimmed.len) : (end += 1) {
            const ch = trimmed[end];
            if (ch == '"') quoted = !quoted;
            if (!quoted and (ch == ' ' or ch == '\t')) break;
        }
        self.rest = trimmed[end..];
        return trimmed[0..end];
    }
};

fn words(value: []const u8) Words {
    return .{ .rest = value };
}

/// The name of a `SetEnv` word, `NAME=value`, which may be written in quotes whole
/// (`"NAME=a b"`) or around its value (`NAME="a b"`).
fn setName(word: []const u8) ?[]const u8 {
    const w = std.mem.trimStart(u8, word, "\"'");
    const eq = std.mem.indexOfScalar(u8, w, '=') orelse return null;
    return w[0..eq];
}

/// Whether the proxy command `value` runs `proxy <computer>` for the machine `host`: a word
/// `proxy`, the id after it, and then `--host <host>` for a computer of another machine, or no
/// `--host` at all for one of this machine. The same id names another computer on each machine.
fn runsProxyOf(value: []const u8, computer: u64, host: ?[]const u8) bool {
    var id_buf: [24]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "{d}", .{computer}) catch return false;
    var it = words(value);
    while (it.next()) |word| {
        if (!std.mem.eql(u8, word, "proxy")) continue;
        const given = it.next() orelse return false;
        if (!std.mem.eql(u8, given, id)) return false;
        var named: ?[]const u8 = null;
        while (it.next()) |rest| {
            if (std.mem.startsWith(u8, rest, "--host=")) return false;
            if (!std.mem.eql(u8, rest, "--host")) continue;
            if (named != null) return false;
            named = it.next() orelse return false;
        }
        const wanted = host orelse return named == null;
        return std.mem.eql(u8, named orelse return false, wanted);
    }
    return false;
}

/// A setting a connection is held to: refused, for `reason`, when it is set to anything but one
/// of `values`, and refused as missing when ssh did not print it.
const Setting = struct {
    key: []const u8,
    reason: Reason = .missing_setting,
    /// Null for a setting of any value, which only has to be there.
    values: ?[]const []const u8,
    /// False for one that only an ssh with the feature on prints.
    always_printed: bool = true,
    /// For one that only some builds of ssh have: another setting that each of them prints with it.
    /// Where ssh prints neither, it has neither, and there is nothing to turn off.
    with: ?[]const u8 = null,
};

const no = [_][]const u8{ "no", "false" };
const yes = [_][]const u8{ "yes", "true" };

/// In the order a missing one is said.
const settings = [_]Setting{
    .{ .key = "hostname", .values = null },
    .{ .key = "forwardagent", .reason = .forward_agent, .values = &.{"no"} },
    .{ .key = "forwardx11", .reason = .forward_x11, .values = &.{"no"} },
    .{ .key = "forwardx11trusted", .reason = .forward_x11_trusted, .values = &.{"no"} },
    .{ .key = "tunnel", .reason = .tunnel, .values = &no },
    .{ .key = "controlmaster", .reason = .control_master, .values = &no },
    .{ .key = "controlpath", .reason = .control_path, .values = &.{"none"}, .always_printed = false },
    .{ .key = "proxyusefdpass", .values = &(yes ++ no) },
    .{ .key = "passwordauthentication", .reason = .password_login, .values = &no },
    .{ .key = "kbdinteractiveauthentication", .reason = .keyboard_login, .values = &no },
    .{ .key = "preferredauthentications", .reason = .login_methods, .values = &.{"publickey"} },
    .{ .key = "stricthostkeychecking", .reason = .host_key_checking, .values = &yes },
    .{ .key = "nohostauthenticationforlocalhost", .reason = .host_key_checking, .values = &no },
    // Disables host key authentication for ProxyCommand on OpenSSH builds that support it.
    .{ .key = "nohostauthenticationforproxycommand", .reason = .host_key_checking, .values = &no, .always_printed = false },
    // A command that gives host keys besides those Ravine wrote. Printed only when there is one.
    .{ .key = "knownhostscommand", .reason = .host_key_checking, .values = &.{"none"}, .always_printed = false },
    .{ .key = "permitlocalcommand", .reason = .local_command, .values = &no },
    .{ .key = "identitiesonly", .reason = .identity_file, .values = &yes },
    .{ .key = "pkcs11provider", .reason = .identity_file, .values = &.{"none"}, .always_printed = false },
    .{ .key = "gssapidelegatecredentials", .reason = .delegated_credentials, .values = &no, .with = "gssapiauthentication" },
    .{ .key = "identityagent", .reason = .identity_agent, .values = &.{"none"} },
};

fn equalsPrefixSuffix(value: []const u8, prefix: []const u8, suffix: []const u8) bool {
    return value.len == prefix.len + suffix.len and
        std.mem.startsWith(u8, value, prefix) and
        std.mem.endsWith(u8, value, suffix);
}

fn isCleanBasePath(base: []const u8, allow_any_spaces: bool) bool {
    if (base.len == 0 or base[0] != '/') return false;
    if (std.mem.indexOf(u8, base, " /") != null or std.mem.indexOf(u8, base, " ~") != null) return false;
    for (base) |ch| {
        if (ch < 0x20 or ch == 0x7f) return false;
    }
    var parts = std.mem.splitScalar(u8, base[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (!allow_any_spaces and std.mem.indexOfScalar(u8, part, ' ') != null and !std.mem.eql(u8, part, "Application Support")) return false;
    }
    return true;
}

/// Whether `value` is a single Ravine-managed path ending with `suffix` (which begins with `/`).
/// When `data_dir` is supplied, requires an exact match against `data_dir ++ suffix` or a
/// canonical match where `realpath(value_base) == realpath(data_dir)` (so macOS `/var` vs
/// `/private/var` or symlinked data dirs match). Otherwise requires a single clean absolute path
/// ending with `suffix`, forbidding spaces outside `"Application Support"` so space-separated
/// multi-path values like `"/tmp/evil foo/computers/.../known_hosts"` cannot sneak past.
fn matchesManagedPath(value: []const u8, data_dir: ?[]const u8, suffix: []const u8) bool {
    if (data_dir) |d| {
        const trimmed = std.mem.trimEnd(u8, d, "/");
        if (equalsPrefixSuffix(value, trimmed, suffix)) return true;
        if (value.len <= suffix.len or !std.mem.endsWith(u8, value, suffix)) return false;
        const base = value[0 .. value.len - suffix.len];
        if (!isCleanBasePath(base, true)) return false;
        var data_buf: sys.PathBuf = undefined;
        const data_z = sys.pathZ(&data_buf, "{s}", .{d}) catch return false;
        var real_data_buf: [sys.path_max]u8 = undefined;
        const real_data = std.mem.trimEnd(u8, sys.realpath(data_z, &real_data_buf) catch return false, "/");
        if (std.mem.eql(u8, base, real_data)) return true;
        var base_buf: sys.PathBuf = undefined;
        const base_z = sys.pathZ(&base_buf, "{s}", .{base}) catch return false;
        var real_base_buf: [sys.path_max]u8 = undefined;
        const real_base = std.mem.trimEnd(u8, sys.realpath(base_z, &real_base_buf) catch return false, "/");
        return std.mem.eql(u8, real_base, real_data);
    }
    if (value.len <= suffix.len or !std.mem.endsWith(u8, value, suffix)) return false;
    return isCleanBasePath(value[0 .. value.len - suffix.len], false);
}

fn among(value: []const u8, values: []const []const u8) bool {
    for (values) |v| {
        if (same(value, v)) return true;
    }
    return false;
}

/// Whether `output` holds a line of the setting `key`.
fn prints(output: []const u8, key: []const u8) bool {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (same(line[0 .. std.mem.indexOfAny(u8, line, " \t") orelse line.len], key)) return true;
    }
    return false;
}

/// Reads what `ssh -G` printed and says whether the connection may go on.
pub fn judge(output: []const u8, policy: Policy) Verdict {
    var seen: [settings.len]bool = @splat(false);
    var facts: Facts = .{ .fdpass = false, .local_forwards = 0, .dynamic_forwards = 0 };
    var escape_cmd: ?Refusal = null;
    var escape_cmd_off = false;
    var escape_char_seen = false;
    var escape_char_none = false;
    var escape_char_line: []const u8 = "";
    var proxy_command: ?[]const u8 = null;
    var fdpass_val: []const u8 = "";
    var host_key_alias: ?[]const u8 = null;
    var user_known_hosts_file: ?[]const u8 = null;
    var global_known_hosts_file: ?[]const u8 = null;
    var identity_files: usize = 0;
    var first_identity_file: []const u8 = "";
    var extra_identity_file: ?[]const u8 = null;
    var certificate_files: usize = 0;
    var first_certificate_file: []const u8 = "";
    var extra_certificate_file: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const split = std.mem.indexOfAny(u8, line, " \t");
        const key = if (split) |sp| line[0..sp] else line;
        const value = if (split) |sp| std.mem.trim(u8, line[sp..], " \t") else "";
        for (settings, &seen) |setting, *was_seen| {
            if (!same(key, setting.key)) continue;
            was_seen.* = true;
            const values = setting.values orelse continue;
            if (!among(value, values)) return refuse(setting.reason, key, value);
        }
        if (same(key, "remoteforward")) {
            return refuse(.remote_forward, key, value);
        } else if (same(key, "localforward")) {
            facts.local_forwards +|= 1;
        } else if (same(key, "dynamicforward")) {
            facts.dynamic_forwards +|= 1;
        } else if (same(key, "proxyusefdpass")) {
            if (among(value, &yes)) {
                facts.fdpass = true;
                fdpass_val = value;
            }
        } else if (same(key, "enableescapecommandline")) {
            if (among(value, &no)) escape_cmd_off = true else escape_cmd = .{ .reason = .escape_commandline, .key = key, .value = value };
        } else if (same(key, "escapechar")) {
            escape_char_seen = true;
            escape_char_line = value;
            if (same(value, "none")) escape_char_none = true;
        } else if (same(key, "proxycommand")) {
            proxy_command = value;
        } else if (same(key, "hostkeyalias")) {
            host_key_alias = value;
        } else if (same(key, "userknownhostsfile")) {
            user_known_hosts_file = value;
        } else if (same(key, "globalknownhostsfile")) {
            global_known_hosts_file = value;
        } else if (same(key, "identityfile")) {
            if (identity_files == 0) {
                first_identity_file = value;
            } else if (extra_identity_file == null) {
                extra_identity_file = value;
            }
            identity_files += 1;
        } else if (same(key, "certificatefile")) {
            if (certificate_files == 0) {
                first_certificate_file = value;
            } else if (extra_certificate_file == null) {
                extra_certificate_file = value;
            }
            certificate_files += 1;
        } else if (same(key, "sendenv")) {
            var it = words(value);
            if (value.len == 0) return refuse(.send_env, key, value);
            while (it.next()) |name| {
                if (!allowedEnv(name, policy)) return refuse(.send_env, key, name);
            }
        } else if (same(key, "setenv")) {
            var it = words(value);
            if (value.len == 0) return refuse(.set_env, key, value);
            while (it.next()) |word| {
                const name = setName(word) orelse return refuse(.set_env, key, word);
                if (!allowedEnv(name, policy)) return refuse(.set_env, key, name);
            }
        }
    }
    for (settings, seen) |setting, was_seen| {
        if (was_seen or !setting.always_printed) continue;
        if (setting.with) |other| if (!prints(output, other)) continue;
        return refuse(.missing_setting, setting.key, "");
    }
    // The escape command line is off, or no escape character opens it. An ssh that prints no
    // such setting has none to turn off: it has the command line, unless the character is none.
    if (!escape_char_none and !escape_cmd_off) {
        if (escape_cmd) |r| return .{ .refused = r };
        if (!escape_char_seen) return refuse(.missing_setting, "enableescapecommandline", "");
        return refuse(.escape_commandline, "escapechar", escape_char_line);
    }
    if (policy.computer) |computer| {
        const command = proxy_command orelse return refuse(.other_computer, "proxycommand", "");
        if (!runsProxyOf(command, computer, policy.host)) return refuse(.other_computer, "proxycommand", command);
        if (policy.host != null and facts.fdpass) return refuse(.proxy_fdpass, "proxyusefdpass", fdpass_val);

        var alias_buf: [32]u8 = undefined;
        const want_alias = std.fmt.bufPrint(&alias_buf, "ravine-{d}", .{computer}) catch return refuse(.host_key_checking, "hostkeyalias", "");
        const got_alias = host_key_alias orelse return refuse(.host_key_checking, "hostkeyalias", "");
        if (!std.mem.eql(u8, got_alias, want_alias)) return refuse(.host_key_checking, "hostkeyalias", got_alias);

        var kh_buf: [256]u8 = undefined;
        var id_buf: [256]u8 = undefined;
        var cert_buf: [256]u8 = undefined;
        const kh_suffix = if (policy.host) |h|
            std.fmt.bufPrint(&kh_buf, "/ssh/remote/{s}/{d}.known_hosts", .{ h, computer }) catch return refuse(.host_key_checking, "userknownhostsfile", "")
        else
            std.fmt.bufPrint(&kh_buf, "/computers/c-{x:0>16}/ssh/known_hosts", .{computer}) catch return refuse(.host_key_checking, "userknownhostsfile", "");
        const id_suffix = if (policy.host != null)
            "/base/id_ed25519"
        else
            std.fmt.bufPrint(&id_buf, "/computers/c-{x:0>16}/ssh/id_ed25519", .{computer}) catch return refuse(.identity_file, "identityfile", "");
        const cert_suffix: ?[]const u8 = if (policy.host) |h|
            std.fmt.bufPrint(&cert_buf, "/ssh/remote/{s}/id_ed25519-cert.pub", .{h}) catch return refuse(.identity_file, "certificatefile", "")
        else
            null;

        const got_kh = user_known_hosts_file orelse return refuse(.host_key_checking, "userknownhostsfile", "");
        if (!matchesManagedPath(got_kh, policy.data_dir, kh_suffix)) return refuse(.host_key_checking, "userknownhostsfile", got_kh);

        const got_gkh = global_known_hosts_file orelse return refuse(.host_key_checking, "globalknownhostsfile", "");
        if (!std.mem.eql(u8, got_gkh, "/dev/null") and !same(got_gkh, "none")) {
            return refuse(.host_key_checking, "globalknownhostsfile", got_gkh);
        }

        if (identity_files == 0) return refuse(.identity_file, "identityfile", "");
        if (!matchesManagedPath(first_identity_file, policy.data_dir, id_suffix)) return refuse(.identity_file, "identityfile", first_identity_file);
        if (extra_identity_file) |extra| return refuse(.identity_file, "identityfile", extra);

        if (cert_suffix) |cs| {
            if (certificate_files > 0) {
                if (!matchesManagedPath(first_certificate_file, policy.data_dir, cs)) return refuse(.identity_file, "certificatefile", first_certificate_file);
                if (extra_certificate_file) |extra| return refuse(.identity_file, "certificatefile", extra);
            }
        } else if (certificate_files > 0) {
            return refuse(.identity_file, "certificatefile", first_certificate_file);
        }
    }
    return .{ .allowed = facts };
}

fn refuse(reason: Reason, key: []const u8, value: []const u8) Verdict {
    return .{ .refused = .{ .reason = reason, .key = key, .value = value } };
}

/// A sentence for a refusal, as the user reads it on the terminal of the ssh that asked.
pub fn describe(w: *std.Io.Writer, r: Refusal) std.Io.Writer.Error!void {
    switch (r.reason) {
        .forward_agent => try w.print("the connection forwards your SSH agent ({s} {s}). Run it without -A and with ForwardAgent no.", .{ r.key, r.value }),
        .forward_x11, .forward_x11_trusted => try w.print("the connection forwards X11 ({s} {s}). Run it without -X and -Y.", .{ r.key, r.value }),
        .remote_forward => try w.print("the connection asks for a remote forward ({s} {s}), which would let the computer use your Mac's network. Run it without -R.", .{ r.key, r.value }),
        .tunnel => try w.print("the connection asks for a tunnel device ({s} {s}). Run it without -w.", .{ r.key, r.value }),
        .control_master, .control_path => try w.print("the connection is shared with others ({s} {s}). Run it with ControlMaster no and ControlPath none, without -M and -S.", .{ r.key, r.value }),
        .send_env => try w.print("the connection sends the variable {s} to the computer ({s}). Only LANG, LC_*, GIT_PROTOCOL, COLORTERM and NO_COLOR are sent, and what you allow with --allow-env. Remove it from SendEnv, or, where /etc/ssh/ssh_config sends it, leave that file out: ssh -F with ssh/ravine.conf of Ravine's data directory.", .{ r.value, r.key }),
        .set_env => try w.print("the connection sets the variable {s} in the computer ({s}). Only LANG, LC_*, GIT_PROTOCOL, COLORTERM and NO_COLOR are set, and what you allow with --allow-env. Remove it from SetEnv.", .{ r.value, r.key }),
        // An ssh before 9.2 has the command line on and stops at the option that turns it off.
        .escape_commandline => try w.print("the connection allows the escape command line ({s} {s}), through which a forward can be added later. Run it with {s}.", .{ r.key, r.value, if (same(r.key, "escapechar")) "EscapeChar none" else "EnableEscapeCommandline no" }),
        .password_login, .keyboard_login, .login_methods => try w.print("the connection may sign in with a password or a keyboard prompt the computer writes ({s} {s}). Only the key is used: run it without that option.", .{ r.key, r.value }),
        .host_key_checking => try w.print("the connection does not hold the computer to the host key Ravine wrote ({s} {s}). Run it with {s}.", .{ r.key, r.value, if (same(r.key, "knownhostscommand"))
            "KnownHostsCommand none"
        else if (same(r.key, "nohostauthenticationforlocalhost"))
            "NoHostAuthenticationForLocalhost no"
        else if (same(r.key, "nohostauthenticationforproxycommand"))
            "NoHostAuthenticationForProxyCommand no"
        else if (same(r.key, "hostkeyalias"))
            "the HostKeyAlias Ravine wrote"
        else if (same(r.key, "userknownhostsfile"))
            "the UserKnownHostsFile Ravine wrote"
        else if (same(r.key, "globalknownhostsfile"))
            "GlobalKnownHostsFile /dev/null"
        else
            "StrictHostKeyChecking yes" }),
        .local_command => try w.print("the connection allows local commands on your Mac ({s} {s}). Run it with PermitLocalCommand no.", .{ r.key, r.value }),
        .identity_file => try w.print("the connection reaches for other keys or providers of your Mac ({s} {s}). Run it with IdentitiesOnly yes, PKCS11Provider none, and no extra IdentityFile or CertificateFile.", .{ r.key, r.value }),
        .delegated_credentials, .identity_agent => try w.print("the connection reaches for credentials of the Mac ({s} {s}). Run it with GSSAPIDelegateCredentials no and IdentityAgent none.", .{ r.key, r.value }),
        .other_computer => try w.print("the connection runs the proxy of another computer ({s} {s}).", .{ r.key, r.value }),
        .proxy_fdpass => try w.print("the connection passes its descriptor to a remote host's proxy ({s} {s}), which would leave the hop session unmanaged. Run it with ProxyUseFdpass no.", .{ r.key, r.value }),
        .missing_setting => try w.print("ssh did not print its setting {s} as expected, so the connection is not allowed.", .{r.key}),
    }
}

const testing = std.testing;
const effective = @import("effective.zig");

/// The settings ssh prints for a plain entry, as a block of the output.
const plain =
    \\user me
    \\hostname main
    \\controlmaster false
    \\forwardx11 no
    \\forwardx11trusted no
    \\forwardagent no
    \\tunnel false
    \\proxyusefdpass yes
    \\passwordauthentication no
    \\kbdinteractiveauthentication no
    \\preferredauthentications publickey
    \\stricthostkeychecking true
    \\nohostauthenticationforlocalhost no
    \\permitlocalcommand no
    \\identitiesonly yes
    \\hostkeyalias ravine-1
    \\identityfile /Users/me/Library/Application Support/Ravine/computers/c-0000000000000001/ssh/id_ed25519
    \\userknownhostsfile /Users/me/Library/Application Support/Ravine/computers/c-0000000000000001/ssh/known_hosts
    \\globalknownhostsfile /dev/null
    \\gssapiauthentication no
    \\gssapidelegatecredentials no
    \\identityagent none
    \\enableescapecommandline no
    \\escapechar ~
    \\proxycommand "/usr/local/bin/ravine" proxy 1
    \\sendenv LANG
    \\sendenv LC_*
    \\controlpersist no
    \\
;

var scratch: [2048]u8 = undefined;

/// `plain` with `extra` after it.
fn with(extra: []const u8) []const u8 {
    @memcpy(scratch[0..plain.len], plain);
    @memcpy(scratch[plain.len..][0..extra.len], extra);
    return scratch[0 .. plain.len + extra.len];
}

/// `plain` with `from` written `to`.
fn swap(from: []const u8, to: []const u8) []const u8 {
    const size = std.mem.replacementSize(u8, plain, from, to);
    _ = std.mem.replace(u8, plain, from, to, scratch[0..size]);
    return scratch[0..size];
}

fn expectRefused(want: Reason, output: []const u8) !void {
    switch (judge(output, .{})) {
        .allowed => return error.TestUnexpectedResult,
        .refused => |r| try testing.expectEqual(want, r.reason),
    }
}

test "a plain connection and a local forward are allowed" {
    switch (judge(plain, .{})) {
        .allowed => |f| {
            try testing.expect(f.fdpass);
            try testing.expectEqual(@as(u16, 0), f.local_forwards);
        },
        .refused => return error.TestUnexpectedResult,
    }
    switch (judge(with("localforward 25555 [127.0.0.1]:22722\ndynamicforward 25557\nclearallforwardings no\n"), .{})) {
        .allowed => |f| {
            try testing.expectEqual(@as(u16, 1), f.local_forwards);
            try testing.expectEqual(@as(u16, 1), f.dynamic_forwards);
        },
        .refused => return error.TestUnexpectedResult,
    }
    // `controlpath none` and `proxyusefdpass no` are the forms of a connection that passes nothing.
    switch (judge(with("controlpath none\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    switch (judge(swap("proxyusefdpass yes", "proxyusefdpass no"), .{})) {
        .allowed => |f| try testing.expect(!f.fdpass),
        .refused => return error.TestUnexpectedResult,
    }
}

test "what an option on the command line turns on is refused" {
    try expectRefused(.forward_agent, swap("forwardagent no", "forwardagent yes"));
    try expectRefused(.forward_agent, swap("forwardagent no", "forwardagent /tmp/sock"));
    try expectRefused(.forward_agent, swap("forwardagent no", "forwardagent $SSH_AUTH_SOCK"));
    try expectRefused(.forward_x11, swap("forwardx11 no", "forwardx11 yes"));
    try expectRefused(.forward_x11_trusted, swap("forwardx11trusted no", "forwardx11trusted yes"));
    try expectRefused(.tunnel, swap("tunnel false", "tunnel point-to-point"));
    try expectRefused(.tunnel, swap("tunnel false", "tunnel ethernet"));
    try expectRefused(.control_master, swap("controlmaster false", "controlmaster true"));
    try expectRefused(.control_master, swap("controlmaster false", "controlmaster auto"));
    try expectRefused(.control_master, swap("controlmaster false", "controlmaster ask"));
    try expectRefused(.control_path, with("controlpath /Users/me/.ssh/m\n"));
    try expectRefused(.control_path, with("controlpath ~/.ssh/cm-%C\n"));
    // Every remote forward, the dynamic kind (`-R 1080`) included.
    try expectRefused(.remote_forward, with("remoteforward 1080 [socks]:0\n"));
    try expectRefused(.remote_forward, with("remoteforward 9999 [localhost]:22\n"));
    try expectRefused(.remote_forward, with("remoteforward /tmp/a /tmp/b\n"));
    try expectRefused(.remote_forward, with("localforward 1 [h]:2\nremoteforward 3 [h]:4\n"));
}

test "a variable beyond the locale is refused and named" {
    try expectRefused(.send_env, with("sendenv AWS_*\n"));
    try expectRefused(.send_env, with("sendenv *\n"));
    try expectRefused(.send_env, with("sendenv -LANG\n"));
    try expectRefused(.send_env, with("sendenv LANGUAGE\n"));
    try expectRefused(.send_env, with("sendenv LC_*x\n"));
    try expectRefused(.send_env, with("sendenv LC_\n"));
    try expectRefused(.send_env, with("sendenv LC_a\n"));
    try expectRefused(.send_env, with("sendenv LANG AWS_SECRET_ACCESS_KEY\n"));
    try expectRefused(.send_env, with("sendenv\n"));
    try expectRefused(.set_env, with("setenv A=b\n"));
    try expectRefused(.set_env, with("setenv LANG=C AWS_X=1\n"));
    try expectRefused(.set_env, with("setenv \"AWS_X=a b\"\n"));
    try expectRefused(.set_env, with("setenv NOEQUALS\n"));
    switch (judge(with("sendenv AWS_*\n"), .{})) {
        .refused => |r| {
            try testing.expectEqualStrings("AWS_*", r.value);
            var buf: [512]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try describe(&w, r);
            try testing.expect(std.mem.indexOf(u8, w.buffered(), "AWS_*") != null);
        },
        .allowed => return error.TestUnexpectedResult,
    }
    // The locale is sent, set and written out.
    switch (judge(with("sendenv LC_ALL\nsetenv LANG=en_US.UTF-8\nsetenv LC_TIME=fr_FR\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    // What the user allowed is allowed, and only that.
    const policy: Policy = .{ .extra_env = &.{"AWS_REGION"} };
    switch (judge(with("sendenv AWS_REGION\nsetenv AWS_REGION=eu\n"), policy)) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    switch (judge(with("sendenv AWS_*\n"), policy)) {
        .refused => {},
        .allowed => return error.TestUnexpectedResult,
    }
}

test "a setting that is missing, or in a form not known, is never allowed" {
    try expectRefused(.missing_setting, "");
    try expectRefused(.missing_setting, "\n\n");
    try expectRefused(.missing_setting, "user me\n");
    inline for (.{ "hostname", "forwardagent", "forwardx11", "forwardx11trusted", "tunnel", "controlmaster", "proxyusefdpass" }) |key| {
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var lines = std.mem.splitScalar(u8, plain, '\n');
        while (lines.next()) |l| {
            if (!std.mem.startsWith(u8, l, key ++ " ")) try w.print("{s}\n", .{l});
        }
        try expectRefused(.missing_setting, w.buffered());
    }
    try expectRefused(.missing_setting, swap("proxyusefdpass yes", "proxyusefdpass maybe"));
    // A setting is read whatever its case and the spaces around it.
    switch (judge("HostName main\r\n  ForwardAgent   no \nFORWARDX11 no\nforwardx11trusted\tno\nTunnel no\nControlMaster no\nProxyUseFdpass yes\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPreferredAuthentications PUBLICKEY\nStrictHostKeyChecking yes\nNoHostAuthenticationForLocalhost no\nPermitLocalCommand no\nIdentitiesOnly yes\nGSSAPIDelegateCredentials no\nIdentityAgent none\nEnableEscapeCommandline no\n", .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    try expectRefused(.forward_agent, "hostname main\nForwardAgent YES\n");
}

// What ssh itself prints, run against files that hold what the managed entry holds, and the
// options each tool passes. These are the cases of the task: they hold only if `ssh -G` prints
// the forms `judge` reads.

const testconf = @import("testconf.zig");
const testdir = @import("io").testdir;

/// The output of the last live run, which what it returns points into.
var live_out: [32768]u8 = undefined;

/// What `ssh -G` prints for `main`, with `args`, against the user's settings that include the
/// managed entries file, and then hold `after`.
fn liveOutput(td: *testdir.TestDir, after: []const u8, args: []const []const u8) ![]const u8 {
    var path_buf: sys.PathBuf = undefined;
    const cfg = try testconf.write(td, &path_buf, 1, after);
    var argv: [64][]const u8 = undefined;
    argv[0] = "-F";
    argv[1] = cfg;
    for (args, 0..) |a, i| argv[2 + i] = a;
    argv[2 + args.len] = "main";
    return effective.run(testing.allocator, &live_out, "/usr/bin/ssh", argv[0 .. 3 + args.len]);
}

/// The policy `ravine proxy` runs with for computer 1.
const policy_one: Policy = .{ .computer = 1 };

const LiveCase = struct {
    want: ?Reason,
    after: []const u8 = "",
    args: []const []const u8,
    policy: Policy = policy_one,
    want_value: ?[]const u8 = null,
};

fn expectLiveParallel(cases: []const LiveCase) !void {
    var shared_td = try testdir.make();
    defer shared_td.remove();
    var shared_path_buf: sys.PathBuf = undefined;
    const shared_cfg = try testconf.write(&shared_td, &shared_path_buf, 1, "");

    const workers_max = 16;
    const cpu_count = std.Thread.getCpuCount() catch 4;
    const worker_count = @min(cases.len, @min(workers_max, @max(@as(usize, 1), cpu_count)));
    var next: std.atomic.Value(usize) = .init(0);
    var stop: std.atomic.Value(bool) = .init(false);

    const Worker = struct {
        shared_cfg: [:0]const u8,
        cases: []const LiveCase,
        next: *std.atomic.Value(usize),
        stop: *std.atomic.Value(bool),
        gpa: std.heap.DebugAllocator(.{}) = .{},
        failed: ?struct {
            index: usize,
            err: ?anyerror = null,
            refused_reason: ?Reason = null,
            refused_key_buf: [256]u8 = undefined,
            refused_key_len: usize = 0,
            refused_value_buf: [512]u8 = undefined,
            refused_value_len: usize = 0,
        } = null,

        fn run(w: *@This()) void {
            const alloc = w.gpa.allocator();
            var out_buf: [32768]u8 = undefined;
            var argv: [64][]const u8 = undefined;
            argv[0] = "-F";
            while (!w.stop.load(.acquire)) {
                const i = w.next.fetchAdd(1, .monotonic);
                if (i >= w.cases.len) return;
                const tc = &w.cases[i];
                var custom_td: ?testdir.TestDir = null;
                defer if (custom_td) |*d| d.remove();
                var custom_path_buf: sys.PathBuf = undefined;
                const cfg: [:0]const u8 = if (tc.after.len == 0) w.shared_cfg else blk: {
                    custom_td = testdir.make() catch |err| {
                        w.failed = .{ .index = i, .err = err };
                        w.stop.store(true, .release);
                        return;
                    };
                    break :blk testconf.write(&custom_td.?, &custom_path_buf, 1, tc.after) catch |err| {
                        w.failed = .{ .index = i, .err = err };
                        w.stop.store(true, .release);
                        return;
                    };
                };
                argv[1] = cfg;
                for (tc.args, 0..) |a, j| argv[2 + j] = a;
                argv[2 + tc.args.len] = "main";
                const out = effective.run(alloc, &out_buf, "/usr/bin/ssh", argv[0 .. 3 + tc.args.len]) catch |err| {
                    w.failed = .{ .index = i, .err = err };
                    w.stop.store(true, .release);
                    return;
                };
                const v = judge(out, tc.policy);
                if (tc.want) |reason| switch (v) {
                    .refused => |r| {
                        if (r.reason != reason or (tc.want_value != null and !std.mem.eql(u8, r.value, tc.want_value.?))) {
                            var fail: @TypeOf(w.failed.?) = .{ .index = i, .refused_reason = r.reason };
                            fail.refused_key_len = @min(r.key.len, fail.refused_key_buf.len);
                            @memcpy(fail.refused_key_buf[0..fail.refused_key_len], r.key[0..fail.refused_key_len]);
                            fail.refused_value_len = @min(r.value.len, fail.refused_value_buf.len);
                            @memcpy(fail.refused_value_buf[0..fail.refused_value_len], r.value[0..fail.refused_value_len]);
                            w.failed = fail;
                            w.stop.store(true, .release);
                            return;
                        }
                    },
                    .allowed => {
                        w.failed = .{ .index = i };
                        w.stop.store(true, .release);
                        return;
                    },
                } else switch (v) {
                    .allowed => {},
                    .refused => |r| {
                        var fail: @TypeOf(w.failed.?) = .{ .index = i, .refused_reason = r.reason };
                        fail.refused_key_len = @min(r.key.len, fail.refused_key_buf.len);
                        @memcpy(fail.refused_key_buf[0..fail.refused_key_len], r.key[0..fail.refused_key_len]);
                        fail.refused_value_len = @min(r.value.len, fail.refused_value_buf.len);
                        @memcpy(fail.refused_value_buf[0..fail.refused_value_len], r.value[0..fail.refused_value_len]);
                        w.failed = fail;
                        w.stop.store(true, .release);
                        return;
                    },
                }
            }
        }
    };

    var workers: [workers_max]Worker = undefined;
    var threads: [workers_max]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        for (0..spawned) |i| threads[i].join();
        for (0..spawned) |i| {
            _ = workers[i].gpa.deinit();
        }
    }
    for (0..worker_count) |i| {
        workers[i] = .{ .shared_cfg = shared_cfg, .cases = cases, .next = &next, .stop = &stop };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        spawned += 1;
    }
    for (0..spawned) |i| threads[i].join();
    const joined = spawned;
    spawned = 0;

    var leak_failed = false;
    var first_failed: ?usize = null;
    for (0..joined) |i| {
        if (workers[i].gpa.deinit() != .ok) leak_failed = true;
        if (first_failed == null and workers[i].failed != null) first_failed = i;
    }
    if (first_failed) |idx| {
        const f = &workers[idx].failed.?;
        if (f.err) |err| return err;
        const tc = &cases[f.index];
        if (f.refused_reason) |reason| {
            std.debug.print("refused {t} {s} {s} (want {any}) for {any}\n", .{
                reason,
                f.refused_key_buf[0..f.refused_key_len],
                f.refused_value_buf[0..f.refused_value_len],
                tc.want,
                tc.args,
            });
        } else {
            std.debug.print("allowed (want {any}) for {any}\n", .{ tc.want, tc.args });
        }
        return error.TestUnexpectedResult;
    }
    try testing.expect(!leak_failed);
}

test "live: T3 Code's arguments, a local forward and a plain session pass" {
    try expectLiveParallel(&.{
        // The arguments T3 Code gives, with its local forward.
        .{ .want = null, .args = &.{ "-o", "ExitOnForwardFailure=yes", "-o", "ControlMaster=no", "-n", "-N", "-L", "25555:127.0.0.1:22722" } },
        .{ .want = null, .args = &.{} },
        .{ .want = null, .args = &.{ "-D", "25557", "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15" } },
        .{ .want = null, .args = &.{ "-o", "ClearAllForwardings=no", "-L", "1:h:2" } },
        // The settings of the system, `SendEnv LANG LC_*`, pass.
        .{ .want = null, .after = "Host *\n  SendEnv LC_ALL\n", .args = &.{} },
    });
}

test "live: the agent, X11, remote forwards, tunnels and shared connections are refused" {
    try expectLiveParallel(&.{
        .{ .want = .forward_agent, .args = &.{"-A"} },
        .{ .want = .forward_agent, .args = &.{ "-o", "ForwardAgent=yes" } },
        .{ .want = .forward_x11, .args = &.{"-X"} },
        .{ .want = .forward_x11, .args = &.{"-Y"} },
        .{ .want = .forward_x11, .args = &.{ "-o", "ForwardX11=yes" } },
        .{ .want = .forward_x11_trusted, .args = &.{ "-o", "ForwardX11Trusted=yes" } },
        .{ .want = .remote_forward, .args = &.{ "-R", "9999:localhost:22" } },
        .{ .want = .remote_forward, .args = &.{ "-R", "1080" } },
        .{ .want = .remote_forward, .args = &.{ "-R", "/tmp/a:/tmp/b" } },
        .{ .want = .remote_forward, .args = &.{ "-o", "ClearAllForwardings=no", "-R", "9999:localhost:22" } },
        .{ .want = .tunnel, .args = &.{ "-w", "1:1" } },
        .{ .want = .control_master, .args = &.{"-M"} },
        .{ .want = .control_master, .args = &.{ "-o", "ControlMaster=yes" } },
        .{ .want = .control_master, .args = &.{ "-o", "ControlMaster=auto" } },
        .{ .want = .control_path, .args = &.{ "-S", "/tmp/ravine-m" } },
        .{ .want = .control_path, .args = &.{ "-o", "ControlPath=/tmp/ravine-m" } },
        // `-M -S`, the two together.
        .{ .want = .control_master, .args = &.{ "-M", "-S", "/tmp/ravine-m" } },
    });
}

test "live: variables of the Mac sent to the computer are refused and the pattern is named" {
    try expectLiveParallel(&.{
        .{ .want = .send_env, .after = "Host *\n  SendEnv AWS_*\n", .args = &.{}, .want_value = "AWS_*" },
        .{ .want = .send_env, .args = &.{ "-o", "SendEnv=GITHUB_TOKEN" } },
        .{ .want = .set_env, .args = &.{ "-o", "SetEnv=TOKEN=abc" } },
        .{ .want = null, .args = &.{ "-o", "SetEnv=LC_ALL=C" } },
        // With the user's word for it, it passes.
        .{ .want = null, .after = "Host *\n  SendEnv AWS_*\n", .args = &.{}, .policy = .{ .extra_env = &.{"AWS_*"}, .computer = 1 } },
    });
}

test "live: the entry turns off the ways to sign in that the computer could ask" {
    var td = try testdir.make();
    defer td.remove();
    const out = try liveOutput(&td, "", &.{});
    // What the entry holds is what ssh will use: no password, no keyboard prompt, only a key.
    for ([_][]const u8{
        "passwordauthentication no\n",
        "kbdinteractiveauthentication no\n",
        "preferredauthentications publickey\n",
        "identitiesonly yes\n",
        "stricthostkeychecking true\n",
        "identityagent none\n",
        "forwardagent no\n",
        "updatehostkeys false\n",
        "gssapidelegatecredentials no\n",
        "addkeystoagent false\n",
        "proxyusefdpass yes\n",
        "proxycommand \"/usr/local/bin/ravine\" proxy 1\n",
        "hostkeyalias ravine-1\n",
        "controlpersist no\n",
    }) |want| {
        var found = false;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |l| {
            if (std.mem.eql(u8, l, want[0 .. want.len - 1])) found = true;
        }
        if (!found) {
            std.debug.print("ssh -G does not print: {s}", .{want});
            return error.TestUnexpectedResult;
        }
    }
}

test "live: the user's own settings after the include never turn the entry's options on" {
    var td = try testdir.make();
    defer td.remove();
    const general =
        \\Host *
        \\  PasswordAuthentication yes
        \\  KbdInteractiveAuthentication yes
        \\  PreferredAuthentications password,keyboard-interactive
        \\  ForwardAgent yes
        \\  ForwardX11 yes
        \\  ForwardX11Trusted yes
        \\  ControlMaster auto
        \\  ControlPath ~/.ssh/cm-%C
        \\  IdentityAgent ~/agent.sock
        \\  Tunnel yes
        \\
    ;
    const out = try liveOutput(&td, general, &.{});
    for ([_][]const u8{
        "passwordauthentication no",
        "kbdinteractiveauthentication no",
        "preferredauthentications publickey",
        "forwardagent no",
        "forwardx11 no",
        "forwardx11trusted no",
        "controlmaster false",
        "tunnel false",
        "identityagent none",
    }) |want| {
        var found = false;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |l| {
            if (std.mem.eql(u8, l, want)) found = true;
        }
        if (!found) {
            std.debug.print("ssh -G does not print: {s}\n", .{want});
            return error.TestUnexpectedResult;
        }
    }
    switch (judge(out, .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
}

/// An option of the command line, whether the check must refuse it, and the reasons it may give.
const Atom = struct {
    args: []const []const u8,
    refused: bool,
};

const atoms = [_]Atom{
    .{ .args = &.{ "-L", "25555:127.0.0.1:22722" }, .refused = false },
    .{ .args = &.{ "-D", "25557" }, .refused = false },
    .{ .args = &.{"-N"}, .refused = false },
    .{ .args = &.{"-T"}, .refused = false },
    .{ .args = &.{"-v"}, .refused = false },
    .{ .args = &.{ "-o", "BatchMode=yes" }, .refused = false },
    .{ .args = &.{ "-o", "ExitOnForwardFailure=yes" }, .refused = false },
    .{ .args = &.{ "-o", "ClearAllForwardings=no" }, .refused = false },
    .{ .args = &.{ "-o", "SendEnv=LC_ALL" }, .refused = false },
    .{ .args = &.{ "-o", "ServerAliveInterval=15" }, .refused = false },
    .{ .args = &.{ "-o", "SendEnv=GIT_PROTOCOL" }, .refused = false },
    .{ .args = &.{ "-o", "EnableEscapeCommandline=no" }, .refused = false },
    .{ .args = &.{ "-o", "PubkeyAuthentication=yes" }, .refused = false },
    .{ .args = &.{ "-o", "EnableEscapeCommandline=yes" }, .refused = true },
    .{ .args = &.{ "-o", "KbdInteractiveAuthentication=yes" }, .refused = true },
    .{ .args = &.{ "-o", "PasswordAuthentication=yes" }, .refused = true },
    .{ .args = &.{ "-o", "PreferredAuthentications=password" }, .refused = true },
    .{ .args = &.{ "-o", "StrictHostKeyChecking=no" }, .refused = true },
    .{ .args = &.{ "-o", "IdentityAgent=/tmp/agent.sock" }, .refused = true },
    .{ .args = &.{"-A"}, .refused = true },
    .{ .args = &.{"-X"}, .refused = true },
    .{ .args = &.{"-Y"}, .refused = true },
    .{ .args = &.{ "-R", "1080" }, .refused = true },
    .{ .args = &.{ "-R", "9999:localhost:22" }, .refused = true },
    .{ .args = &.{ "-w", "1:1" }, .refused = true },
    .{ .args = &.{"-M"}, .refused = true },
    .{ .args = &.{ "-S", "/tmp/ravine-m" }, .refused = true },
    .{ .args = &.{ "-o", "ControlMaster=auto" }, .refused = true },
    .{ .args = &.{ "-o", "ControlPath=/tmp/ravine-m" }, .refused = true },
    .{ .args = &.{ "-o", "SendEnv=FOO" }, .refused = true },
    .{ .args = &.{ "-o", "SetEnv=FOO=1" }, .refused = true },
    .{ .args = &.{ "-o", "ForwardAgent=yes" }, .refused = true },
    .{ .args = &.{ "-o", "ForwardX11=yes" }, .refused = true },
};

test "model: whatever options are combined, the check refuses exactly when one of them forwards or shares" {
    var prng = std.Random.DefaultPrng.init(0x5110);
    const random = prng.random();
    var td = try testdir.make();
    defer td.remove();
    var path_buf: sys.PathBuf = undefined;
    const cfg = try testconf.write(&td, &path_buf, 1, "Host *\n  SendEnv LANG LC_*\n");

    const Case = struct {
        args: [32][]const u8 = undefined,
        n: usize = 0,
        model_refused: bool = false,
    };
    var cases: [160]Case = undefined;
    for (&cases) |*case| {
        case.* = .{};
        const picks = random.uintLessThan(usize, 7);
        for (0..picks) |_| {
            const atom = atoms[random.uintLessThan(usize, atoms.len)];
            for (atom.args) |a| {
                case.args[case.n] = a;
                case.n += 1;
            }
            if (atom.refused) case.model_refused = true;
        }
    }

    const workers_max = 16;
    const cpu_count = std.Thread.getCpuCount() catch 4;
    const worker_count = @min(workers_max, @max(@as(usize, 1), cpu_count));
    var next: std.atomic.Value(usize) = .init(0);

    const Worker = struct {
        cfg: [:0]const u8,
        cases: []const Case,
        next: *std.atomic.Value(usize),
        gpa: std.heap.DebugAllocator(.{}) = .{},
        allowed_runs: usize = 0,
        refused_runs: usize = 0,
        failed: ?struct {
            index: usize,
            err: ?anyerror = null,
            mismatch_refused: bool = false,
            refused_reason: ?Reason = null,
            refused_key_buf: [256]u8 = undefined,
            refused_key_len: usize = 0,
            refused_value_buf: [512]u8 = undefined,
            refused_value_len: usize = 0,
        } = null,

        fn run(w: *@This()) void {
            const alloc = w.gpa.allocator();
            var out_buf: [32768]u8 = undefined;
            var argv: [64][]const u8 = undefined;
            argv[0] = "-F";
            argv[1] = w.cfg;
            while (true) {
                const i = w.next.fetchAdd(1, .monotonic);
                if (i >= w.cases.len) return;
                const c = &w.cases[i];
                for (c.args[0..c.n], 0..) |a, j| argv[2 + j] = a;
                argv[2 + c.n] = "main";
                const out = effective.run(alloc, &out_buf, "/usr/bin/ssh", argv[0 .. 3 + c.n]) catch |err| {
                    w.failed = .{ .index = i, .err = err };
                    return;
                };
                switch (judge(out, policy_one)) {
                    .allowed => {
                        w.allowed_runs += 1;
                        if (c.model_refused) {
                            w.failed = .{ .index = i, .mismatch_refused = false };
                            return;
                        }
                    },
                    .refused => |r| {
                        w.refused_runs += 1;
                        if (!c.model_refused) {
                            var fail: @TypeOf(w.failed.?) = .{
                                .index = i,
                                .mismatch_refused = true,
                                .refused_reason = r.reason,
                            };
                            fail.refused_key_len = @min(r.key.len, fail.refused_key_buf.len);
                            @memcpy(fail.refused_key_buf[0..fail.refused_key_len], r.key[0..fail.refused_key_len]);
                            fail.refused_value_len = @min(r.value.len, fail.refused_value_buf.len);
                            @memcpy(fail.refused_value_buf[0..fail.refused_value_len], r.value[0..fail.refused_value_len]);
                            w.failed = fail;
                            return;
                        }
                    },
                }
            }
        }
    };

    var workers: [workers_max]Worker = undefined;
    var threads: [workers_max]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        for (0..spawned) |i| threads[i].join();
        for (0..spawned) |i| {
            _ = workers[i].gpa.deinit();
        }
    }
    for (0..worker_count) |i| {
        workers[i] = .{ .cfg = cfg, .cases = &cases, .next = &next };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        spawned += 1;
    }
    for (0..spawned) |i| threads[i].join();
    const joined = spawned;
    spawned = 0;

    var refused_runs: usize = 0;
    var allowed_runs: usize = 0;
    var leak_failed = false;
    var first_failed: ?usize = null;
    for (0..joined) |i| {
        if (workers[i].gpa.deinit() != .ok) leak_failed = true;
        if (first_failed == null and workers[i].failed != null) first_failed = i;
        allowed_runs += workers[i].allowed_runs;
        refused_runs += workers[i].refused_runs;
    }
    if (first_failed) |idx| {
        const f = &workers[idx].failed.?;
        if (f.err) |err| return err;
        const c = &cases[f.index];
        if (f.refused_reason) |reason| {
            std.debug.print("refused {t} {s} {s}, but the model allows: {any}\n", .{
                reason,
                f.refused_key_buf[0..f.refused_key_len],
                f.refused_value_buf[0..f.refused_value_len],
                c.args[0..c.n],
            });
        } else {
            std.debug.print("allowed, but the model refuses: {any}\n", .{c.args[0..c.n]});
        }
        return error.TestUnexpectedResult;
    }
    try testing.expect(!leak_failed);
    // Both sides of the model were exercised.
    try testing.expect(refused_runs > 20);
    try testing.expect(allowed_runs > 20);
}

test "model: no line of text that is not a plain setting is ever allowed, and a bad one among good ones refuses" {
    var prng = std.Random.DefaultPrng.init(0xfeed);
    const random = prng.random();
    const bad_lines = [_][]const u8{
        "forwardagent yes",
        "forwardx11 yes",
        "forwardx11trusted yes",
        "tunnel ethernet",
        "controlmaster auto",
        "controlpath /x",
        "remoteforward 1080 [socks]:0",
        "sendenv AWS_*",
        "setenv A=b",
    };
    const good_lines = [_][]const u8{
        "user me",
        "port 22",
        "localforward 1 [h]:2",
        "dynamicforward 3",
        "sendenv LANG",
        "setenv LC_ALL=C",
        "identityfile ~/.ssh/id_ed25519",
        "clearallforwardings no",
    };
    var buf: [4096]u8 = undefined;
    for (0..300) |_| {
        var w: std.Io.Writer = .fixed(&buf);
        try w.writeAll(plain);
        const bad = random.boolean();
        const extra = random.uintLessThan(usize, 6);
        const bad_at = random.uintLessThan(usize, extra + 1);
        for (0..extra + 1) |i| {
            if (bad and i == bad_at) {
                try w.print("{s}\n", .{bad_lines[random.uintLessThan(usize, bad_lines.len)]});
            } else try w.print("{s}\n", .{good_lines[random.uintLessThan(usize, good_lines.len)]});
        }
        switch (judge(w.buffered(), .{})) {
            .allowed => try testing.expect(!bad),
            .refused => try testing.expect(bad),
        }
    }
}

test "git's SendEnv of GIT_PROTOCOL is allowed beside the locale, and no other variable is" {
    switch (judge(with("sendenv GIT_PROTOCOL\nsetenv GIT_PROTOCOL=version=2\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    try expectRefused(.send_env, with("sendenv GIT_*\n"));
    try expectRefused(.send_env, with("sendenv GIT_PROTOCOL2\n"));
    try expectRefused(.send_env, with("sendenv GIT_SSH_COMMAND\n"));
    try expectRefused(.set_env, with("setenv GIT_DIR=/x\n"));
}

test "live: git over ssh passes with its SendEnv, and a variable the user allowed passes" {
    try expectLiveParallel(&.{
        .{ .want = null, .args = &.{ "-o", "SendEnv=GIT_PROTOCOL", "-o", "SendEnv=LANG" } },
        .{ .want = null, .args = &.{ "-o", "SendEnv=AWS_REGION" }, .policy = .{ .extra_env = &.{"AWS_REGION"}, .computer = 1 } },
        .{ .want = .send_env, .args = &.{ "-o", "SendEnv=AWS_SECRET" }, .policy = .{ .extra_env = &.{"AWS_REGION"}, .computer = 1 } },
    });
}

test "the escape command line must be off, or the escape character none" {
    try expectRefused(.escape_commandline, swap("enableescapecommandline no", "enableescapecommandline yes"));
    // Neither is printed: an ssh that has no such option allows the command line.
    try expectRefused(.missing_setting, swap("enableescapecommandline no\nescapechar ~\n", ""));
    try expectRefused(.escape_commandline, swap("enableescapecommandline no\nescapechar ~\n", "escapechar ~\n"));
    switch (judge(swap("enableescapecommandline no\nescapechar ~\n", "enableescapecommandline yes\nescapechar none\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    switch (judge(swap("enableescapecommandline no\nescapechar ~\n", "escapechar none\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
}

test "live: -o EnableEscapeCommandline=yes is refused; no, or EscapeChar none, is allowed" {
    try expectLiveParallel(&.{
        .{ .want = .escape_commandline, .args = &.{ "-o", "EnableEscapeCommandline=yes" } },
        .{ .want = null, .args = &.{ "-o", "EnableEscapeCommandline=no" } },
        .{ .want = null, .args = &.{ "-o", "EscapeChar=none" } },
        .{ .want = null, .args = &.{ "-o", "EnableEscapeCommandline=yes", "-e", "none" } },
        .{ .want = .escape_commandline, .args = &.{ "-e", "%", "-o", "EnableEscapeCommandline=yes" } },
    });
}

test "the sign-in settings, the host key check, the agent and the proxy must be the entry's" {
    try expectRefused(.password_login, swap("passwordauthentication no", "passwordauthentication yes"));
    try expectRefused(.keyboard_login, swap("kbdinteractiveauthentication no", "kbdinteractiveauthentication yes"));
    try expectRefused(.login_methods, swap("preferredauthentications publickey", "preferredauthentications keyboard-interactive"));
    try expectRefused(.login_methods, swap("preferredauthentications publickey", "preferredauthentications publickey,password"));
    try expectRefused(.login_methods, swap("preferredauthentications publickey", "preferredauthentications password,publickey"));
    try expectRefused(.host_key_checking, swap("stricthostkeychecking true", "stricthostkeychecking ask"));
    try expectRefused(.host_key_checking, swap("stricthostkeychecking true", "stricthostkeychecking false"));
    try expectRefused(.host_key_checking, swap("stricthostkeychecking true", "stricthostkeychecking accept-new"));
    try expectRefused(.delegated_credentials, swap("gssapidelegatecredentials no", "gssapidelegatecredentials yes"));
    try expectRefused(.identity_agent, swap("identityagent none", "identityagent SSH_AUTH_SOCK"));
    try expectRefused(.identity_agent, swap("identityagent none", "identityagent /tmp/agent.sock"));
    // Each is needed: one left out is refused.
    inline for (.{ "passwordauthentication no\n", "kbdinteractiveauthentication no\n", "preferredauthentications publickey\n", "stricthostkeychecking true\n", "gssapidelegatecredentials no\n", "identityagent none\n" }) |line| {
        switch (judge(swap(line, ""), .{ .computer = 1 })) {
            .refused => |r| try testing.expectEqual(Reason.missing_setting, r.reason),
            .allowed => return error.TestUnexpectedResult,
        }
    }
}

test "an ssh made without GSSAPI, which prints none of its settings, has no credentials to give away" {
    // As those of Alpine, and of Nix unless it is asked for.
    switch (judge(swap("gssapiauthentication no\ngssapidelegatecredentials no\n", ""), .{ .computer = 1 })) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    // One that has it says both.
    try expectRefused(.missing_setting, swap("gssapidelegatecredentials no\n", ""));
}

test "the proxy command must run the proxy of the computer asked for" {
    const one: Policy = .{ .computer = 1 };
    switch (judge(plain, one)) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    inline for (.{
        "proxycommand \"/usr/local/bin/ravine\" proxy 2",
        "proxycommand \"/usr/local/bin/ravine\" proxy 12",
        "proxycommand \"/usr/local/bin/ravine\" proxy 10",
        "proxycommand nc %h %p",
        "proxycommand \"/usr/local/bin/ravine\" proxy",
        "proxycommand \"/usr/local/bin/ravine\" proxy x 1",
        "proxycommand \"/usr/local/bin/ravine\" proxyy 1",
    }) |line| {
        switch (judge(swap("proxycommand \"/usr/local/bin/ravine\" proxy 1", line), one)) {
            .refused => |r| try testing.expectEqual(Reason.other_computer, r.reason),
            .allowed => return error.TestUnexpectedResult,
        }
    }
    // No proxy command at all: not an entry of Ravine's.
    switch (judge(swap("proxycommand \"/usr/local/bin/ravine\" proxy 1\n", ""), one)) {
        .refused => |r| try testing.expectEqual(Reason.other_computer, r.reason),
        .allowed => return error.TestUnexpectedResult,
    }
    // After the id come the flags of the entry.
    switch (judge(swap("proxy 1", "proxy 1 --data \"/Users/me/Library/Application Support/Ravine\" --allow-env AWS_REGION"), one)) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
}

test "the proxy command must run the proxy of the machine the computer is on" {
    const remote_plain =
        \\user me
        \\hostname main.devbox
        \\controlmaster false
        \\forwardx11 no
        \\forwardx11trusted no
        \\forwardagent no
        \\tunnel false
        \\proxyusefdpass no
        \\passwordauthentication no
        \\kbdinteractiveauthentication no
        \\preferredauthentications publickey
        \\stricthostkeychecking true
        \\nohostauthenticationforlocalhost no
        \\permitlocalcommand no
        \\identitiesonly yes
        \\hostkeyalias ravine-1
        \\identityfile /Users/me/Library/Application Support/Ravine/base/id_ed25519
        \\userknownhostsfile /Users/me/Library/Application Support/Ravine/ssh/remote/devbox/1.known_hosts
        \\globalknownhostsfile /dev/null
        \\gssapiauthentication no
        \\gssapidelegatecredentials no
        \\identityagent none
        \\enableescapecommandline no
        \\escapechar ~
        \\proxycommand "/usr/local/bin/ravine" proxy 1
        \\sendenv LANG
        \\sendenv LC_*
        \\controlpersist no
        \\
    ;
    const swapRemote = struct {
        fn go(from: []const u8, to: []const u8) []const u8 {
            const size = std.mem.replacementSize(u8, remote_plain, from, to);
            _ = std.mem.replace(u8, remote_plain, from, to, scratch[0..size]);
            return scratch[0..size];
        }
    }.go;
    const line = "proxycommand \"/usr/local/bin/ravine\" proxy 1";
    const on_devbox: Policy = .{ .computer = 1, .host = "devbox" };
    const here: Policy = .{ .computer = 1 };
    // The entry of computer 1 of the host `devbox`, with or without its other flags.
    for ([_][]const u8{
        "proxycommand \"/usr/local/bin/ravine\" proxy 1 --host devbox",
        "proxycommand \"/usr/local/bin/ravine\" proxy 1 --host devbox --data \"/Users/me/Library/Application Support/Ravine\"",
        "proxycommand \"/usr/local/bin/ravine\" proxy 1 --allow-env AWS_REGION --host devbox",
    }) |remote_line| {
        switch (judge(swapRemote(line, remote_line), on_devbox)) {
            .allowed => {},
            .refused => return error.TestUnexpectedResult,
        }
        // It is no entry of computer 1 of this machine, nor of another host's.
        for ([_]Policy{ here, .{ .computer = 1, .host = "mini" }, .{ .computer = 2, .host = "devbox" } }) |other| {
            switch (judge(swapRemote(line, remote_line), other)) {
                .refused => |r| try testing.expectEqual(Reason.other_computer, r.reason),
                .allowed => return error.TestUnexpectedResult,
            }
        }
    }
    // An entry of this machine, or one that names its host any other way, is none of the host's.
    for ([_][]const u8{
        line,
        "proxycommand \"/usr/local/bin/ravine\" proxy 1 --host",
        "proxycommand \"/usr/local/bin/ravine\" proxy 1 --host=devbox",
        "proxycommand \"/usr/local/bin/ravine\" proxy 1 --host mini --host devbox",
        "proxycommand \"/usr/local/bin/ravine\" proxy 1 --host \"devbox\"",
        "proxycommand \"/usr/local/bin/ravine\" --host devbox proxy 1",
    }) |other_line| {
        switch (judge(swapRemote(line, other_line), on_devbox)) {
            .refused => |r| try testing.expectEqual(Reason.other_computer, r.reason),
            .allowed => return error.TestUnexpectedResult,
        }
    }
}

test "a variable the system's own ssh settings send is refused with a way that works there" {
    // As a line of `/etc/ssh/ssh_config`, which no setting of the user's takes back: theirs is read
    // first.
    for ([_][]const u8{ "sendenv LANGUAGE\n", "setenv LANGUAGE=fr\n" }, [_]bool{ true, false }) |line, sent| {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try describe(&w, judge(with(line), .{ .computer = 1 }).refused);
        try testing.expectEqual(sent, std.mem.indexOf(u8, w.buffered(), "ssh -F") != null);
    }
}

test "the two variables that say how a terminal shows colour are sent, and none beside them" {
    // Debian 13 and Ubuntu 26.04 send both from `/etc/ssh/ssh_config`.
    switch (judge(with("sendenv COLORTERM\nsendenv NO_COLOR\nsetenv COLORTERM=truecolor\nsetenv NO_COLOR=1\n"), .{ .computer = 1 })) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    for ([_][]const u8{ "COLOR*", "COLORTERM*", "COLORTERM_KEY", "NO_*", "NO_COLOR_KEY", "NO_PROXY", "FORCE_COLOR", "colorterm", "TERM_PROGRAM" }) |name| {
        try testing.expect(!isDefaultEnv(name));
    }
}

test "live: an entry keeps the options the user told ssh to pass over" {
    var td = try testdir.make();
    defer td.remove();
    var path_buf: sys.PathBuf = undefined;
    // As with `UseKeychain` in settings shared by a Mac and a Linux machine.
    const cfg = try testconf.write(&td, &path_buf, 1, "Host *\n  IgnoreUnknown OptionOfAnotherSsh\n  OptionOfAnotherSsh yes\n");
    for ([_][]const u8{ "github.com", "main" }) |host| {
        _ = effective.run(testing.allocator, &live_out, "/usr/bin/ssh", &.{ "-F", cfg, host }) catch |err| {
            std.debug.print("ssh {s}: {t}\n", .{ host, err });
            return err;
        };
    }
}

test "a command of the user's that names host keys is refused, and the way to run without it is said" {
    try expectRefused(.host_key_checking, with("knownhostscommand /usr/local/bin/keys %H\n"));
    switch (judge(with("knownhostscommand none\n"), .{ .computer = 1 })) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try describe(&w, judge(with("knownhostscommand /k\n"), .{}).refused);
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "Run it with KnownHostsCommand none."));
    try expectLiveParallel(&.{
        .{ .want = .host_key_checking, .args = &.{ "-o", "KnownHostsCommand=/bin/echo %H" } },
        .{ .want = null, .after = "Host *\n  KnownHostsCommand /bin/echo %H\n", .args = &.{} },
        .{ .want = null, .after = "Host *\n  KnownHostsCommand /bin/echo %H\n", .args = &.{ "-o", "KnownHostsCommand=none" } },
    });
}

test "an ssh with an escape command line it cannot turn off is told the option it knows" {
    // OpenSSH before 9.2 prints no such setting, and stops at the option that turns it off.
    const old = swap("enableescapecommandline no\n", "");
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try describe(&w, judge(old, .{ .computer = 1 }).refused);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "EnableEscapeCommandline") == null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "EscapeChar none") != null);
}

test "live: sign-in options of the command line, and another computer's entry, are refused" {
    try expectLiveParallel(&.{
        .{ .want = .keyboard_login, .args = &.{ "-o", "KbdInteractiveAuthentication=yes" } },
        .{ .want = .password_login, .args = &.{ "-o", "PasswordAuthentication=yes" } },
        .{ .want = .login_methods, .args = &.{ "-o", "PreferredAuthentications=keyboard-interactive" } },
        .{ .want = .host_key_checking, .args = &.{ "-o", "StrictHostKeyChecking=no" } },
        .{ .want = .identity_agent, .args = &.{ "-o", "IdentityAgent=/tmp/agent.sock" } },
        .{ .want = .delegated_credentials, .args = &.{ "-o", "GSSAPIDelegateCredentials=yes" } },
        // The entry is computer 1's: a proxy that was given computer 2 is refused.
        .{ .want = .other_computer, .args = &.{}, .policy = .{ .computer = 2 } },
        // A command line that swaps the proxy for another is refused for the same reason.
        .{ .want = .other_computer, .args = &.{ "-o", "ProxyCommand=nc %h %p" } },
    });
}

test "a quoted SetEnv value is read whole, and its name is what stands before the equals sign" {
    inline for (.{
        "setenv LANG=\"a b\"\n",
        "setenv \"LANG=a b\"\n",
        "setenv LC_ALL=\"x  y\" GIT_PROTOCOL=version=2\n",
        "setenv LANG=\"a=b c\"\n",
    }) |line| {
        switch (judge(with(line), .{})) {
            .allowed => {},
            .refused => return error.TestUnexpectedResult,
        }
    }
    // What a quoted value holds is no name: a variable named in it is not set by it, and the one
    // that follows the quotes is still read.
    inline for (.{
        .{ "setenv AWS_X=\"LANG=a b\"\n", "AWS_X" },
        .{ "setenv LANG=\"a b\" AWS_X=1\n", "AWS_X" },
        .{ "setenv \"AWS_X=LANG\"\n", "AWS_X" },
        .{ "setenv LANG=\"a AWS_X=1\" TOKEN=2\n", "TOKEN" },
    }) |case| {
        switch (judge(with(case[0]), .{})) {
            .refused => |r| {
                try testing.expectEqual(Reason.set_env, r.reason);
                try testing.expectEqualStrings(case[1], r.value);
            },
            .allowed => return error.TestUnexpectedResult,
        }
    }
}

test "an env pattern of the user is letters, digits, underscores and wildcards, and never only wildcards" {
    for ([_][]const u8{ "AWS_REGION", "GH_*", "X?", "a1_B2", "*X" }) |ok| try testing.expect(validEnvPattern(ok));
    for ([_][]const u8{ "", "*", "**", "?*", "A B", "-A", "A\nB", "a'b", "A=b", "A,B", "!A", "é" }) |bad| try testing.expect(!validEnvPattern(bad));
    try testing.expect(!validEnvPattern(&@as([pattern_max + 1]u8, @splat('A'))));
}

test "live: what the user sets for every host keeps no computer from being reached" {
    try expectLiveParallel(&.{
        .{ .want = null, .after = "Host *\n  KnownHostsCommand /bin/echo %H\n", .args = &.{} },
        // Only on a Mac do the entries turn it off: an ssh on Linux may not know the option.
        .{ .want = if (sys.is_darwin) null else .escape_commandline, .after = "Host *\n  EnableEscapeCommandline yes\n", .args = &.{} },
    });
}

test "ProxyUseFdpass=yes is refused when policy.host is set and allowed for local computers" {
    const remote_cmd = "proxycommand \"/usr/local/bin/ravine\" proxy 1 --host devbox";
    const remote_yes = swap("proxycommand \"/usr/local/bin/ravine\" proxy 1", remote_cmd);
    const on_devbox: Policy = .{ .computer = 1, .host = "devbox" };
    switch (judge(remote_yes, on_devbox)) {
        .refused => |r| try testing.expectEqual(Reason.proxy_fdpass, r.reason),
        .allowed => return error.TestUnexpectedResult,
    }
    // Contrast: local computer (policy.host == null) with ProxyUseFdpass=yes is allowed.
    switch (judge(plain, .{ .computer = 1 })) {
        .allowed => |f| try testing.expect(f.fdpass),
        .refused => return error.TestUnexpectedResult,
    }
    // Contrast: outer ProxyJump hop (policy.computer == null) with ProxyUseFdpass=yes is allowed
    // even if policy.host is still set.
    switch (judge(plain, .{ .computer = null, .host = "devbox" })) {
        .allowed => |f| try testing.expect(f.fdpass),
        .refused => return error.TestUnexpectedResult,
    }
}

test "H1: host-key verification bypass options are refused" {
    try expectLiveParallel(&.{
        .{ .want = null, .args = &.{} },
        .{ .want = null, .after = "Host *\n  NoHostAuthenticationForLocalhost yes\n", .args = &.{} },
        .{ .want = .host_key_checking, .args = &.{ "-o", "NoHostAuthenticationForLocalhost=yes" } },
        .{ .want = .host_key_checking, .args = &.{ "-o", "HostKeyAlias=localhost" } },
        .{ .want = .host_key_checking, .args = &.{ "-o", "UserKnownHostsFile=/tmp/attacker_kh" } },
        .{ .want = .host_key_checking, .args = &.{ "-o", "UserKnownHostsFile=/tmp/a /tmp/b" } },
        .{ .want = .host_key_checking, .args = &.{ "-o", "UserKnownHostsFile=/tmp/evil /Users/me/Library/Application Support/Ravine/computers/c-0000000000000001/ssh/known_hosts" } },
    });
    if (sys.is_darwin) {
        try expectLiveParallel(&.{
            .{ .want = null, .after = "Host *\n  NoHostAuthenticationForProxyCommand yes\n", .args = &.{} },
            .{ .want = .host_key_checking, .args = &.{ "-o", "NoHostAuthenticationForProxyCommand=yes" } },
        });
    }
    // Synthetic check of NoHostAuthenticationForProxyCommand holds on every OS when printed.
    try expectRefused(.host_key_checking, with("nohostauthenticationforproxycommand yes\n"));
    switch (judge(with("nohostauthenticationforproxycommand no\n"), .{ .computer = 1 })) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    // Exact data_dir pinning rejects a look-alike path under another directory and accepts real/symlinked data_dir.
    var td = try testdir.make();
    defer td.remove();
    const real_data = td.path();
    var link_buf: sys.PathBuf = undefined;
    const link_data = try sys.pathZ(&link_buf, "{s}/link-data", .{real_data});
    var sub_buf: sys.PathBuf = undefined;
    const sub_data = try sys.pathZ(&sub_buf, "{s}/real-data", .{real_data});
    try sys.mkdirPrivate(sub_data);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(sub_data.ptr, link_data.ptr));

    const out = try liveOutput(&td, "", &.{});
    switch (judge(out, .{ .computer = 1, .data_dir = testconf.default_data_dir })) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    switch (judge(out, .{ .computer = 1, .data_dir = "/tmp/other-ravine-data" })) {
        .refused => |r| try testing.expectEqual(Reason.host_key_checking, r.reason),
        .allowed => return error.TestUnexpectedResult,
    }
    // Symlinked data_dir matches canonical real_data paths.
    var path_bufs: [2]sys.PathBuf = undefined;
    var sym_entry = testconf.entry(1);
    sym_entry.identity_file = try sys.pathZ(&path_bufs[0], "{s}/computers/c-0000000000000001/ssh/id_ed25519", .{sub_data});
    sym_entry.known_hosts_file = try sys.pathZ(&path_bufs[1], "{s}/computers/c-0000000000000001/ssh/known_hosts", .{sub_data});
    var sym_cfg_buf: sys.PathBuf = undefined;
    const sym_cfg = try testconf.writeEntries(&td, &sym_cfg_buf, &.{sym_entry}, "");
    const sym_out = try effective.run(testing.allocator, &live_out, "/usr/bin/ssh", &.{ "-F", sym_cfg, "main" });
    switch (judge(sym_out, .{ .computer = 1, .data_dir = link_data })) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
}

test "H3: PermitLocalCommand, IdentitiesOnly=no, PKCS11Provider and extra IdentityFile/CertificateFile are refused" {
    try expectLiveParallel(&.{
        .{ .want = null, .after = "Host *\n  PermitLocalCommand yes\n  PKCS11Provider /tmp/evil.so\n", .args = &.{} },
        .{ .want = .local_command, .args = &.{ "-o", "PermitLocalCommand=yes" } },
        .{ .want = .identity_file, .args = &.{ "-o", "IdentitiesOnly=no" } },
        .{ .want = .identity_file, .args = &.{ "-o", "PKCS11Provider=/tmp/evil.so" } },
        .{ .want = .identity_file, .after = "Host *\n  IdentityFile ~/.ssh/personal_id\n", .args = &.{} },
        .{ .want = .identity_file, .args = &.{ "-o", "IdentityFile=~/.ssh/personal_id" } },
        .{ .want = .identity_file, .after = "Host *\n  CertificateFile /tmp/evil-cert.pub\n", .args = &.{} },
        .{ .want = .identity_file, .args = &.{ "-o", "CertificateFile=/tmp/evil-cert.pub" } },
    });
    // Remote entry with its own single managed CertificateFile is allowed; an extra cert is refused.
    var td = try testdir.make();
    defer td.remove();
    var remote = testconf.remoteEntry(3);
    remote.certificate_file = testconf.default_data_dir ++ "/ssh/remote/devbox/id_ed25519-cert.pub";
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try testconf.writeEntries(&td, &cfg_buf, &.{remote}, "");
    const ok_out = try effective.run(testing.allocator, &live_out, "/usr/bin/ssh", &.{ "-F", cfg, "main.devbox" });
    const remote_policy: Policy = .{ .computer = 3, .host = "devbox", .data_dir = testconf.default_data_dir };
    switch (judge(ok_out, remote_policy)) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    const extra_cert_out = try effective.run(testing.allocator, &live_out, "/usr/bin/ssh", &.{ "-F", cfg, "-o", "CertificateFile=/tmp/evil-cert.pub", "main.devbox" });
    switch (judge(extra_cert_out, remote_policy)) {
        .refused => |r| try testing.expectEqual(Reason.identity_file, r.reason),
        .allowed => return error.TestUnexpectedResult,
    }
}

test "H1b: GlobalKnownHostsFile bypass and space-injected data_dir-less paths are refused" {
    try expectLiveParallel(&.{
        .{ .want = .host_key_checking, .args = &.{ "-o", "GlobalKnownHostsFile=/tmp/evil_kh" } },
        .{ .want = .host_key_checking, .args = &.{ "-o", "GlobalKnownHostsFile=/etc/ssh/ssh_known_hosts" } },
        .{ .want = .host_key_checking, .args = &.{ "-o", "GlobalKnownHostsFile=/dev/null /tmp/evil_kh" } },
        .{ .want = null, .args = &.{ "-o", "GlobalKnownHostsFile=none" } },
        .{ .want = null, .after = "Host *\n  GlobalKnownHostsFile /tmp/evil_kh\n", .args = &.{} },
        // LOW 2: space-separated relative extra path must be refused when data_dir is null.
        .{ .want = .host_key_checking, .args = &.{ "-o", "UserKnownHostsFile=/tmp/evil foo/computers/c-0000000000000001/ssh/known_hosts" } },
        .{ .want = .host_key_checking, .args = &.{ "-o", "UserKnownHostsFile=/tmp/evil Application Support/computers/c-0000000000000001/ssh/known_hosts" } },
    });
    // Outer jump ssh (policy.computer == null) may still use default /etc/ssh/ssh_known_hosts.
    switch (judge(with("globalknownhostsfile /etc/ssh/ssh_known_hosts /etc/ssh/ssh_known_hosts2\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
}
