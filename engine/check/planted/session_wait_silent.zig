const io = @import("io");

fn over(pid: io.sys.Pid) bool {
    return switch (io.proc.wait(pid)) {
        .exited => true,
        .signalled, .gone => false,
    };
}
