//! Thin error-mapping adapter over `io.fdpass` for `ravine proxy` (`ProxyUseFdpass yes`).

const std = @import("std");
const io = @import("io");

pub const Fd = io.sys.Fd;
pub const peer_close_wait_ms: i32 = io.fdpass.peer_close_wait_ms;
pub const noSigpipe = io.fdpass.noSigpipe;
pub const waitPeerClose = io.fdpass.waitPeerClose;

pub const Error = error{
    Failed,
    NoDescriptor,
};

pub fn send(sock: Fd, fd: Fd) Error!void {
    io.fdpass.send(sock, fd) catch return error.Failed;
}

pub fn recv(sock: Fd) Error!Fd {
    return io.fdpass.recv(sock) catch |err| switch (err) {
        error.RecvFailed => error.Failed,
        error.Closed, error.Refused => error.NoDescriptor,
    };
}

test "fdpass maps io.fdpass errors to ssh.fdpass.Error" {
    const testing = std.testing;
    var sock: [2]Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &sock));
    defer io.sys.close(sock[0]);
    defer io.sys.close(sock[1]);
    try io.sys.writeAll(sock[0], "x");
    try testing.expectError(error.NoDescriptor, recv(sock[1]));
    try testing.expectError(error.Failed, send(-1, 0));
}
