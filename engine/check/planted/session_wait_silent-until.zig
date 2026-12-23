const proc = @import("io").proc;

fn over(pid: i32, deadline: anytype) bool {
    return proc.waitUntil(pid, deadline) != null;
}
