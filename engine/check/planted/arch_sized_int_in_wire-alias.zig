const Len = usize;
const Lens = [4]Len;

pub const Header = extern struct {
    version: u32,
    len: Len,
    lens: Lens,
};
