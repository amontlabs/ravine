//! How a Mac reaches a computer over SSH (`agent-programs-reach-every-computer`,
//! `computer-reached-over-ssh`): the managed entries file the user's ssh includes, the one
//! `Include` line Ravine adds to the user's settings with their yes, and `ravine proxy`, the
//! `ProxyCommand` of every entry, which checks each connection before it hands it over. The root
//! of the `ssh` module.

pub const names = @import("names.zig");
pub const config = @import("config.zig");
pub const include = @import("include.zig");
pub const procargs = @import("procargs.zig");
pub const effective = @import("effective.zig");
pub const guard = @import("guard.zig");
pub const fdpass = @import("fdpass.zig");
pub const reach = @import("reach.zig");
pub const proxy = @import("proxy.zig");
pub const ancestry = @import("ancestry.zig");
pub const hostkey = @import("hostkey.zig");
pub const keygen = @import("keygen.zig");
pub const wire = @import("wire.zig");
pub const cert = @import("cert.zig");
pub const clients = @import("clients.zig");
pub const fleet = @import("fleet.zig");
pub const sync = @import("sync.zig");
pub const shadowing = @import("shadowing.zig");

const std = @import("std");
const sys = @import("io").sys;
const testdir = @import("io").testdir;

test "ssh reads the entries through the include line, in a path with a space, and ahead of the user's own settings" {
    var td = try testdir.make();
    defer td.remove();
    var support_buf: sys.PathBuf = undefined;
    const support = try sys.pathZ(&support_buf, "{s}/Application Support", .{td.path()});
    try sys.mkdirPrivate(support);
    var dir_buf: sys.PathBuf = undefined;
    const managed_dir = try sys.pathZ(&dir_buf, "{s}/Ravine", .{support});
    var text: [8192]u8 = undefined;
    try config.writeManaged(std.testing.allocator, managed_dir, "ssh.conf", &text, .{ .ravine = "/usr/local/bin/ravine" }, &.{.{
        .alias = "main",
        .user = "ravine",
        .identity_file = "/Users/me/Application Support/Ravine/computers/1/ssh/id_ed25519",
        .known_hosts_file = "/Users/me/Application Support/Ravine/computers/1/ssh/known_hosts",
        .computer = 1,
    }}, null);
    var include_buf: sys.PathBuf = undefined;
    const include_path = try sys.pathZ(&include_buf, "{s}/ssh.conf", .{managed_dir});

    // The user's own settings, which come after the include and would turn everything on.
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(ssh_dir);
    var config_buf: sys.PathBuf = undefined;
    const config_path = try sys.pathZ(&config_buf, "{s}/config", .{ssh_dir});
    {
        const fd = try sys.open(config_path, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, "Host *\n  ForwardAgent yes\n  PasswordAuthentication yes\n");
    }
    try std.testing.expect(try include.install(std.testing.allocator, ssh_dir, "config", include_path, &.{}));

    var out: [32768]u8 = undefined;
    const got = try effective.run(std.testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", config_path, "main" });
    for ([_][]const u8{ "\nuser ravine\n", "\nforwardagent no\n", "\npasswordauthentication no\n", "\nproxycommand \"/usr/local/bin/ravine\" proxy 1\n", "\nproxyusefdpass yes\n" }) |want| {
        try std.testing.expect(std.mem.indexOf(u8, got, want) != null);
    }
    switch (guard.judge(got, .{})) {
        .allowed => |f| try std.testing.expect(f.fdpass),
        .refused => return error.TestUnexpectedResult,
    }
    // After an uninstall the entry is gone: ssh treats `main` as a plain host.
    try std.testing.expect(try include.uninstall(std.testing.allocator, ssh_dir, "config", include_path));
    const after = try effective.run(std.testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", config_path, "main" });
    try std.testing.expect(std.mem.indexOf(u8, after, "ravine proxy") == null);
}

test "ssh reads a host's computer through the second include line, and the proxy's check takes it as that computer of that host" {
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/Application Support", .{td.path()});
    try sys.mkdirPrivate(data);
    // What the host said of its computers, with the host key pinned for `api` there.
    var pair = try keygen.generateFromSeed(std.testing.allocator, @splat(5), 1, "");
    defer pair.deinit(std.testing.allocator);
    var said_buf: [256]u8 = undefined;
    const said = try std.fmt.bufPrint(&said_buf, fleet.form_line ++ "\n3 api ravine {s}\n", .{clients.keyOf(pair.public_line).?});
    _ = try fleet.keep(std.testing.allocator, data, "devbox", said);
    _ = try fleet.writeConf(std.testing.allocator, data, &.{"devbox"}, "/usr/local/bin/ravine", null);

    var local_buf: sys.PathBuf = undefined;
    const local_path = try sys.pathZ(&local_buf, "{s}/ssh/config", .{data});
    var remote_buf: sys.PathBuf = undefined;
    const remote_path = try sys.pathZ(&remote_buf, "{s}/ssh/{s}", .{ data, fleet.conf_name });
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(ssh_dir);
    var config_buf: sys.PathBuf = undefined;
    const config_path = try sys.pathZ(&config_buf, "{s}/config", .{ssh_dir});
    {
        const fd = try sys.open(config_path, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, "Host *\n  ForwardAgent yes\n  User me\n");
    }
    // The file of this machine's own computers is not there: ssh reads past an include of none.
    try std.testing.expect(try include.installAll(std.testing.allocator, ssh_dir, "config", &.{ local_path, remote_path }, &.{}));

    var out: [32768]u8 = undefined;
    const got = try effective.run(std.testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", config_path, "api.devbox" });
    var want_buf: [1024]u8 = undefined;
    for ([_][]const u8{
        "\nuser ravine\n",
        "\nforwardagent no\n",
        "\nstricthostkeychecking true\n",
        "\nhostkeyalias ravine-3\n",
        "\nproxyusefdpass no\n",
        try std.fmt.bufPrint(want_buf[0..512], "\nproxycommand \"/usr/local/bin/ravine\" proxy 3 --host devbox --data \"{s}\"\n", .{data}),
        try std.fmt.bufPrint(want_buf[512..], "\nuserknownhostsfile {s}/ssh/remote/devbox/3.known_hosts\n", .{data}),
    }) |want| {
        try std.testing.expect(std.mem.indexOf(u8, got, want) != null);
    }
    switch (guard.judge(got, .{ .computer = 3, .host = "devbox" })) {
        .allowed => |f| try std.testing.expect(!f.fdpass),
        .refused => return error.TestUnexpectedResult,
    }
    // The same settings are no computer of this machine, and none of another host.
    for ([_]guard.Policy{ .{ .computer = 3 }, .{ .computer = 3, .host = "mini" }, .{ .computer = 4, .host = "devbox" } }) |other| {
        switch (guard.judge(got, other)) {
            .allowed => return error.TestUnexpectedResult,
            .refused => {},
        }
    }
}

test "ssh reads single ravine.conf include and CertificateFile in remote.conf, and guard allows it" {
    const gpa = std.testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/Application Support", .{td.path()});
    try sys.mkdirPrivate(data);

    var host_pair = try keygen.generateFromSeed(gpa, @splat(6), 1, "");
    defer host_pair.deinit(gpa);
    var client_pair = try keygen.generateFromSeed(gpa, @splat(7), 1, "mac-b");
    defer client_pair.deinit(gpa);
    var ca_data_buf: sys.PathBuf = undefined;
    const ca_data = try sys.pathZ(&ca_data_buf, "{s}/server-data", .{td.path()});
    const signed_cert = try cert.signUserKey(gpa, ca_data, client_pair.public_line);
    defer gpa.free(signed_cert);

    var said_buf: [256]u8 = undefined;
    const said = try std.fmt.bufPrint(&said_buf, fleet.form_line ++ "\n3 api ravine {s}\n", .{clients.keyOf(host_pair.public_line).?});
    _ = try fleet.keep(gpa, data, "devbox", said);
    try fleet.saveCert(gpa, data, "devbox", signed_cert);
    _ = try fleet.writeConf(gpa, data, &.{"devbox"}, "/usr/local/bin/ravine", null);

    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(ssh_dir);
    var config_buf: sys.PathBuf = undefined;
    const config_path = try sys.pathZ(&config_buf, "{s}/config", .{ssh_dir});
    {
        const fd = try sys.open(config_path, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, "Host *\n  ForwardAgent yes\n  User wrong\n");
    }
    try std.testing.expect(try include.installRavine(gpa, config_path, data));

    var out: [32768]u8 = undefined;
    const got = try effective.run(gpa, &out, "/usr/bin/ssh", &.{ "-F", config_path, "api.devbox" });
    var want_buf: [1024]u8 = undefined;
    const want_cert = try std.fmt.bufPrint(&want_buf, "\ncertificatefile {s}/ssh/remote/devbox/id_ed25519-cert.pub\n", .{data});
    try std.testing.expect(std.mem.indexOf(u8, got, "\nuser ravine\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\nforwardagent no\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, want_cert) != null);
    switch (guard.judge(got, .{ .computer = 3, .host = "devbox" })) {
        .allowed => |f| try std.testing.expect(!f.fdpass),
        .refused => return error.TestUnexpectedResult,
    }
}

test {
    _ = names;
    _ = config;
    _ = include;
    _ = procargs;
    _ = effective;
    _ = guard;
    _ = fdpass;
    _ = reach;
    _ = proxy;
    _ = ancestry;
    _ = hostkey;
    _ = keygen;
    _ = wire;
    _ = cert;
    _ = clients;
    _ = fleet;
    _ = sync;
}
