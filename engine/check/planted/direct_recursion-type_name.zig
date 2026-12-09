pub const Tree = struct {
    kids: []const Tree,

    pub fn count(tree: Tree, n: u32) u32 {
        if (n == 0) return 0;
        return Tree.count(tree, n - 1);
    }
};
