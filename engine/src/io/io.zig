//! The engine's and the client's reach outside the process: calls to the operating system, the
//! Unix socket and its frames, the one JSON encoder, which characters of a text reach a terminal
//! as they are, where the engine's data is when no directory is given, what that directory is
//! stored on, the hosts a client reaches beside this machine and the ssh session that reaches one;
//! and a simulated machine in place of the operating system, for tests. The root of the `io` module.

pub const sys = @import("sys.zig");
pub const socket = @import("socket.zig");
pub const fdpass = @import("fdpass.zig");
pub const json = @import("json.zig");
pub const sim_sys = @import("sim_sys.zig");
pub const default_data = @import("default_data.zig");
pub const printable = @import("printable.zig");
pub const keychain = @import("keychain.zig");
pub const macos = @import("macos.zig");
pub const peer_auth = @import("peer_auth.zig");
pub const hosts = @import("hosts.zig");
pub const proc = @import("proc.zig");
pub const tar = @import("tar.zig");
pub const testdir = @import("testdir.zig");
pub const remote = @import("remote.zig");
pub const said = @import("said.zig");
pub const image_status = @import("image_status.zig");
pub const import_notes = @import("import_notes.zig");
pub const xfs_store = @import("xfs_store.zig");
pub const server_setup = @import("server_setup.zig");
pub const cli_link = @import("cli_link.zig");
pub const crc32c = @import("crc32c.zig");

test {
    _ = sys;
    _ = socket;
    _ = fdpass;
    _ = json;
    _ = sim_sys;
    _ = default_data;
    _ = printable;
    _ = keychain;
    _ = macos;
    _ = peer_auth;
    _ = hosts;
    _ = proc;
    _ = tar;
    _ = remote;
    _ = said;
    _ = image_status;
    _ = import_notes;
    _ = xfs_store;
    _ = server_setup;
    _ = cli_link;
    _ = crc32c;
}
