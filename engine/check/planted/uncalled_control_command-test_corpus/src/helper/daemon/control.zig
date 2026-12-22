pub const Command = union(enum) {
    ping: void,
    stop: void,
    forgotten: struct { id: u64 },
};

pub const Client = struct {
    pub fn send(cl: *Client, cmd: Command) void {
        _ = cl;
        _ = cmd;
    }
};

pub const take = stop_frame ++ "\n";
const stop_frame = "{\"stop\":{}}";

const seeds = [_][]const u8{"{\"forgotten\":{\"id\":1}}"};

fn read(line: []const u8) bool {
    return line.len > 0;
}

fn readSeeds() bool {
    for (seeds) |line| if (!read(line)) return false;
    return true;
}

test "a forgotten command, a frame of a corpus only a test reads" {
    if (!readSeeds()) return error.Unread;
}
