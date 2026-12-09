pub const Tree = struct {
    const Self = @This();
    kids: []const Self,

    pub fn size(self: *const Self) u32 {
        var all: u32 = 1;
        for (self.kids) |*kid| all += kid.size();
        return all + self.size();
    }
};
