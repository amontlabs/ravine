pub const List = struct {
    const Self = @This();
    next: ?*const Self,

    pub fn size(self: *const Self) u32 {
        const next = self.next orelse return 1;
        return 1 + next.size();
    }
};
