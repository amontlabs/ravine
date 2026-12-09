pub const Command = union(enum) {
    ping: void,
    stop: void,
};

pub const Client = struct {
    pub fn send(cl: *Client, cmd: Command) void {
        _ = cl;
        _ = cmd;
    }
};
