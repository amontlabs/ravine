//! The managed helper and the prep boot against a stand-in libkrun (`krun.Lib.fromTable`): every
//! object it hands out is counted and freed, its machine runs until the helper asks it to stop,
//! and its disk's write hook is driven as the guest's writes would drive libkrun's. The helper's
//! control socket is reached as the engine, a monitor and `ravine proxy` reach it.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const daemon = @import("helper_daemon");
const storage = @import("storage");
const matcher = @import("matcher");
const signin = @import("signin");
const managed = @import("managed.zig");
const managed_record = @import("managed_record.zig");
const managed_net = @import("managed_net.zig");
const prep = @import("prep.zig");
const serve = @import("serve.zig");
const signin_mod = @import("managed_signin.zig");
const ring_map = @import("ring_map.zig");
const artifacts = @import("artifacts.zig");
const contract_probe = @import("contract_probe.zig");

const c = std.c;
const sys = io.sys;
const krun = daemon.krun;
const lease = daemon.lease;
const control = daemon.control;
const testing = std.testing;
const gpa = testing.allocator;

const is_darwin = builtin.os.tag.isDarwin();

fn sleepUs(us: u64) void {
    const ts: c.timespec = .{ .sec = 0, .nsec = @intCast(us * std.time.ns_per_us) };
    _ = c.nanosleep(&ts, null);
}

fn backoffUs(step_us: *u64, max_us: u64) u64 {
    const used = step_us.*;
    sleepUs(used);
    step_us.* = @min(used * 2, max_us);
    return used;
}

// --- A stand-in libkrun.

const FakeState = struct {
    const max = 128;
    tokens: [max]u8 = @splat(0),
    alive: [max]bool = @splat(false),
    parent: [max]?usize = @splat(null),
    next: usize = 0,
    bad_frees: u32 = 0,
    mutex: sys.Mutex = .{},

    shutdown_asked: std.atomic.Value(bool) = .init(false),
    shutdown_fails: bool = false,
    pauses: std.atomic.Value(u32) = .init(0),
    resumes: std.atomic.Value(u32) = .init(0),
    /// A block the guest writes as soon as its vCPUs run again, before the resume returns, and
    /// how that write went.
    write_on_resume: ?u64 = null,
    /// Called once the machine is paused, before the waited pause is answered.
    on_pause: ?*const fn (slot: usize) void = null,
    /// Called as the machine is about to go on, before any of its vCPUs runs.
    on_resume: ?*const fn (slot: usize) void = null,
    /// What a waited resume answers, once it wrote what `write_on_resume` asks; null: it is done.
    resume_says: ?[:0]const u8 = null,
    resume_write: ?anyerror!void = null,
    runs: u32 = 0,
    vcpus: u8 = 0,
    ram_mib: u32 = 0,
    ring_bytes: usize = 0,
    /// The report rings the machine gives, laid out as the guest's kernel lays them out, or none.
    /// `reset` leaves it: a test that sets it clears it.
    ring: ?[]align(8) u8 = null,
    /// How many bytes past `ring` the machine says it is. `reset` leaves it.
    ring_off: u64 = 0,
    /// Rings whose pages the machine's loop unmaps as it ends, as libkrun's does, after it writes
    /// `last_reports` records in them: the guest's last. `reset` leaves them.
    unmap_on_run: ?*Rings = null,
    last_reports: u32 = 0,
    cmdline_buf: [512]u8 = undefined,
    cmdline_len: usize = 0,
    disk_buf: [1024]u8 = undefined,
    disk_len: usize = 0,
    disks: u32 = 0,
    read_only: [2]bool = @splat(false),
    console_out: c_int = -2,
    /// The file libkrun was given for its log.
    log_fd: c_int = -1,
    net_fd: c_int = -1,
    /// The device that owns `net_fd`: freed, it closes it.
    net_device: ?usize = null,
    net_mac: [6]u8 = @splat(0),
    port_numbers: [8]u32 = @splat(0),
    port_listen: [8]bool = @splat(false),
    port_paths: [8][256]u8 = undefined,
    port_lens: [8]usize = @splat(0),
    n_ports: usize = 0,
    write_hook: ?*const anyopaque = null,
    written_hook: ?*const anyopaque = null,
    done_hook: ?*const anyopaque = null,
    hook_user: ?*const anyopaque = null,

    fn reset(s: *FakeState) void {
        s.alive = @splat(false);
        s.parent = @splat(null);
        s.next = 0;
        s.bad_frees = 0;
        s.shutdown_asked.store(false, .release);
        s.shutdown_fails = false;
        s.pauses.store(0, .release);
        s.resumes.store(0, .release);
        s.on_pause = null;
        s.on_resume = null;
        s.write_on_resume = null;
        s.resume_says = null;
        s.resume_write = null;
        s.runs = 0;
        s.vcpus = 0;
        s.ram_mib = 0;
        s.ring_bytes = 0;
        s.cmdline_len = 0;
        s.disk_len = 0;
        s.disks = 0;
        s.read_only = @splat(false);
        s.console_out = -2;
        s.net_fd = -1;
        s.net_device = null;
        s.net_mac = @splat(0);
        s.n_ports = 0;
        s.write_hook = null;
        s.written_hook = null;
        s.done_hook = null;
        s.hook_user = null;
    }

    fn live(s: *FakeState) usize {
        s.mutex.lock();
        defer s.mutex.unlock();
        var n: usize = 0;
        for (s.alive) |a| n += @intFromBool(a);
        return n;
    }

    fn new(s: *FakeState) *anyopaque {
        s.mutex.lock();
        defer s.mutex.unlock();
        const i = s.next;
        s.next += 1;
        s.alive[i] = true;
        s.parent[i] = null;
        return &s.tokens[i];
    }

    fn index(s: *const FakeState, h: krun.KrunHandle) usize {
        const p: *u8 = @ptrCast(h orelse return max);
        return @intFromPtr(p) - @intFromPtr(&s.tokens[0]);
    }

    fn freeLocked(s: *FakeState, i: usize) void {
        if (i >= max or !s.alive[i]) {
            s.bad_frees += 1;
            return;
        }
        s.alive[i] = false;
        if (s.net_device == i) {
            if (c.close(s.net_fd) != 0) s.bad_frees += 1;
            s.net_fd = -1;
            s.net_device = null;
        }
        for (0..s.next) |k| if (s.alive[k] and s.parent[k] == i) s.freeLocked(k);
    }

    fn free(s: *FakeState, h: krun.KrunHandle) void {
        s.mutex.lock();
        defer s.mutex.unlock();
        s.freeLocked(s.index(h));
    }

    fn adopt(s: *FakeState, child: krun.KrunHandle, owner: krun.KrunHandle) void {
        s.mutex.lock();
        defer s.mutex.unlock();
        const i = s.index(child);
        if (i >= max or !s.alive[i]) {
            s.bad_frees += 1;
            return;
        }
        s.parent[i] = s.index(owner);
    }

    /// The bytes of a `KrunStr` or a `KrunPath`.
    fn text(str: anytype) []const u8 {
        const p = str.data orelse return "";
        return p[0..str.len];
    }

    fn portPath(s: *const FakeState, port: u32) ?[]const u8 {
        for (0..s.n_ports) |i| {
            if (s.port_numbers[i] == port) return s.port_paths[i][0..s.port_lens[i]];
        }
        return null;
    }

    fn portListens(s: *const FakeState, port: u32) ?bool {
        for (0..s.n_ports) |i| {
            if (s.port_numbers[i] == port) return s.port_listen[i];
        }
        return null;
    }

    fn diskPath(s: *const FakeState, buf: *sys.PathBuf) ![:0]const u8 {
        return sys.pathZ(buf, "{s}", .{s.disk_buf[0..s.disk_len]});
    }

    /// A write of the guest to the root disk, as libkrun makes one: the write hook first, then
    /// the bytes land, then the written hook when the bytes were asked for, then done.
    fn guestWrite(s: *const FakeState, offset: u64, bytes: []const u8) !void {
        const before: *const krun.CWriteHook = @ptrCast(@alignCast(s.write_hook orelse return error.NoHook));
        const verdict = before(s.hook_user, 0, offset, bytes.len);
        if (verdict < 0) return error.Refused;
        var buf: sys.PathBuf = undefined;
        const fd = try sys.open(try s.diskPath(&buf), .write_existing);
        defer sys.close(fd);
        try sys.pwriteAll(fd, bytes, offset);
        if (verdict == 1) {
            const written: *const krun.CWrittenHook = @ptrCast(@alignCast(s.written_hook orelse return error.NoHook));
            written(s.hook_user, offset, bytes.ptr, bytes.len);
        }
        const done: *const krun.CDoneHook = @ptrCast(@alignCast(s.done_hook orelse return error.NoHook));
        done(s.hook_user, 0, offset, bytes.len, true);
    }
};

const max_fake_slots = 8;
var fake_states: [max_fake_slots]FakeState = @splat(.{});

fn fakeTableFor(comptime slot: usize) krun.Syms {
    const T = struct {
        inline fn st() *FakeState {
            return &fake_states[slot];
        }
        fn init_log(target: c_int, _: u32, _: u32, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            st().log_fd = target;
            return krun.result_success;
        }
        fn result_name(_: krun.KrunResult) callconv(.c) ?[*:0]const u8 {
            return "fake";
        }
        /// What the machine fails with: a request withdrawn before it began has a result of its own.
        fn failure() krun.KrunResult {
            const says = st().resume_says orelse return krun.error_vm_control_internal;
            return if (std.mem.indexOf(u8, says, "withdrawn") != null) krun.error_vm_control_timed_out else krun.error_vm_control_internal;
        }
        fn error_code(_: krun.KrunError) callconv(.c) u32 {
            return @truncate(failure());
        }
        fn error_result(_: krun.KrunError) callconv(.c) u64 {
            return failure();
        }
        fn error_message(_: krun.KrunError, writer: krun.KrunPushStr) callconv(.c) void {
            const text = st().resume_says orelse return;
            const w: *const krun.KrunVtableHandle = @ptrCast(@alignCast(writer orelse return));
            const vt: *const krun.KrunPushStrVtable = @ptrCast(@alignCast(w.vtable_ptr orelse return));
            _ = (vt.push orelse return)(@constCast(w.user_data), .{ .data = text.ptr, .len = text.len });
        }
        fn destroy(h: krun.KrunHandle) callconv(.c) void {
            st().free(h);
        }
        fn manager_new() callconv(.c) krun.KrunMmioDeviceManager {
            return st().new();
        }
        fn manager_add(m: krun.KrunMmioDeviceManager, d: krun.KrunAttachDevice) callconv(.c) void {
            st().adopt(d, m);
        }
        fn console_builder() callconv(.c) krun.KrunConsoleBuilder {
            return st().new();
        }
        fn console_add_default(_: krun.KrunConsoleBuilder, _: c_int, out: c_int, _: c_int, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            st().console_out = out;
            return krun.result_success;
        }
        fn console_build(b: krun.KrunConsoleBuilder, _: *krun.KrunError) callconv(.c) krun.KrunConsoleDevice {
            st().free(b);
            return st().new();
        }
        fn block_new(_: krun.KrunStr, path: krun.KrunPath, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunBlockDevice {
            const s = st();
            if (s.disks == 0) {
                const p = FakeState.text(path);
                @memcpy(s.disk_buf[0..p.len], p);
                s.disk_len = p.len;
            }
            s.disks += 1;
            return s.new();
        }
        fn block_read_only(_: krun.KrunBlockDevice, ro: bool) callconv(.c) void {
            const s = st();
            s.read_only[@min(s.disks, 2) - 1] = ro;
        }
        fn block_sync(_: krun.KrunBlockDevice, _: u32) callconv(.c) void {}
        fn block_write_hook(_: krun.KrunBlockDevice, hook: ?*const anyopaque, user: ?*const anyopaque, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            const s = st();
            s.write_hook = hook;
            s.hook_user = user;
            return krun.result_success;
        }
        fn block_written_hook(_: krun.KrunBlockDevice, hook: ?*const anyopaque, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            st().written_hook = hook;
            return krun.result_success;
        }
        fn block_done_hook(_: krun.KrunBlockDevice, hook: ?*const anyopaque, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            st().done_hook = hook;
            return krun.result_success;
        }
        fn net_new(_: krun.KrunStr, fd: c_int, mac: *const [6]u8, _: u32, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunNetDevice {
            const s = st();
            const dev = s.new();
            s.net_mac = mac.*;
            s.net_fd = fd;
            s.net_device = s.index(dev);
            return dev;
        }
        fn vsock_new(_: u64, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunVsockDevice {
            return st().new();
        }
        fn vsock_port(_: krun.KrunVsockDevice, port: u32, path: krun.KrunPath, listen: bool) callconv(.c) void {
            const s = st();
            const p = FakeState.text(path);
            s.port_numbers[s.n_ports] = port;
            s.port_listen[s.n_ports] = listen;
            @memcpy(s.port_paths[s.n_ports][0..p.len], p);
            s.port_lens[s.n_ports] = p.len;
            s.n_ports += 1;
        }
        fn balloon_new(_: *krun.KrunError) callconv(.c) krun.KrunBalloonDevice {
            return st().new();
        }
        fn balloon_mode(_: krun.KrunBalloonDevice, _: u32) callconv(.c) void {}
        fn rng_new(_: *krun.KrunError) callconv(.c) krun.KrunRngDevice {
            return st().new();
        }
        fn payload_external(_: krun.KrunPath, _: u32, _: krun.KrunPath, cmd: krun.KrunStr, _: *krun.KrunError) callconv(.c) krun.KrunPayload {
            const s = st();
            const t = FakeState.text(cmd);
            s.cmdline_len = @min(t.len, s.cmdline_buf.len);
            @memcpy(s.cmdline_buf[0..s.cmdline_len], t[0..s.cmdline_len]);
            return s.new();
        }
        fn builder_new() callconv(.c) krun.KrunVmmBuilder {
            return st().new();
        }
        fn builder_vcpus(_: krun.KrunVmmBuilder, n: u8, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            st().vcpus = n;
            return krun.result_success;
        }
        fn builder_ram(_: krun.KrunVmmBuilder, mib: u32, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            st().ram_mib = mib;
            return krun.result_success;
        }
        fn builder_payload(b: krun.KrunVmmBuilder, p: krun.KrunPayload) callconv(.c) void {
            st().adopt(p, b);
        }
        fn builder_devices(b: krun.KrunVmmBuilder, m: krun.KrunDeviceManager) callconv(.c) void {
            st().adopt(m, b);
        }
        fn builder_acpi(_: krun.KrunVmmBuilder, _: bool, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            return krun.result_success;
        }
        fn builder_shutdown(_: krun.KrunVmmBuilder, _: bool) callconv(.c) void {}
        fn builder_ring(_: krun.KrunVmmBuilder, bytes: usize) callconv(.c) void {
            st().ring_bytes = bytes;
        }
        fn builder_build(b: krun.KrunVmmBuilder, _: *krun.KrunError) callconv(.c) krun.KrunVmm {
            const s = st();
            const vmm = s.new();
            s.adopt(b, vmm);
            return vmm;
        }
        fn vmm_handle(_: krun.KrunVmm, _: *krun.KrunError) callconv(.c) krun.KrunVmmHandle {
            return st().new();
        }
        fn ring_addr(_: krun.KrunVmm) callconv(.c) u64 {
            return if (st().ring) |b| @intFromPtr(b.ptr) + st().ring_off else 0;
        }
        fn ring_len(_: krun.KrunVmm) callconv(.c) u64 {
            return if (st().ring) |b| b.len else 0;
        }
        /// The machine runs until the helper asks the guest to power off, then its loop returns,
        /// as a stand-in for libkrun's ending of the process.
        fn vmm_run_and_exit(v: krun.KrunVmm, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            const s = st();
            s.runs += 1;
            while (!s.shutdown_asked.load(.acquire)) sleepUs(500);
            if (s.unmap_on_run) |rings| {
                for (0..s.last_reports) |i| rings.write(200 + i, managed.root_devs[0], 1);
                rings.unmap();
            }
            s.free(v);
            return krun.error_start_internal;
        }
        fn pause_wait(_: krun.KrunVmmHandle, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            _ = st().pauses.fetchAdd(1, .acq_rel);
            if (st().on_pause) |call| call(slot);
            return krun.result_success;
        }
        fn resume_wait(_: krun.KrunVmmHandle, _: u32, err: *krun.KrunError) callconv(.c) krun.KrunResult {
            const s = st();
            _ = s.resumes.fetchAdd(1, .acq_rel);
            if (s.on_resume) |call| call(slot);
            if (s.write_on_resume) |block| {
                const bytes: [storage.ext4.block_size]u8 = @splat('R');
                s.resume_write = s.guestWrite(block * storage.ext4.block_size, &bytes);
            }
            if (s.resume_says == null) return krun.result_success;
            err.* = s.new();
            return failure();
        }
        fn shutdown(_: krun.KrunVmmHandle, _: *krun.KrunError) callconv(.c) krun.KrunResult {
            const s = st();
            if (s.shutdown_fails) return krun.error_vm_control_unsupported;
            s.shutdown_asked.store(true, .release);
            return krun.result_success;
        }
    };
    return .{
        .krun_init_log = T.init_log,
        .krun_result_name_cstr = T.result_name,
        .krun_error_code = T.error_code,
        .krun_error_result = T.error_result,
        .krun_error_message = T.error_message,
        .krun_error_destroy = T.destroy,
        .krun_mmio_device_manager_new = T.manager_new,
        .krun_mmio_device_manager_add = T.manager_add,
        .krun_mmio_device_manager_destroy = T.destroy,
        .krun_console_device_builder = T.console_builder,
        .krun_console_builder_add_default_console = T.console_add_default,
        .krun_console_builder_build = T.console_build,
        .krun_console_builder_destroy = T.destroy,
        .krun_console_device_destroy = T.destroy,
        .krun_block_device_new = T.block_new,
        .krun_block_device_set_read_only = T.block_read_only,
        .krun_block_device_set_sync_mode = T.block_sync,
        .krun_block_device_set_write_hook = T.block_write_hook,
        .krun_block_device_set_written_hook = T.block_written_hook,
        .krun_block_device_set_done_hook = T.block_done_hook,
        .krun_block_device_destroy = T.destroy,
        .krun_net_device_new_unixgram_fd = T.net_new,
        .krun_net_device_destroy = T.destroy,
        .krun_vsock_device_new = T.vsock_new,
        .krun_vsock_device_add_unix_port = T.vsock_port,
        .krun_vsock_device_destroy = T.destroy,
        .krun_balloon_device_new = T.balloon_new,
        .krun_balloon_device_set_free_page_reporting_mode = T.balloon_mode,
        .krun_balloon_device_destroy = T.destroy,
        .krun_rng_device_new = T.rng_new,
        .krun_rng_device_destroy = T.destroy,
        .krun_payload_load_external = T.payload_external,
        .krun_payload_destroy = T.destroy,
        .krun_vmm_builder_new = T.builder_new,
        .krun_vmm_builder_vcpus = T.builder_vcpus,
        .krun_vmm_builder_ram_mib = T.builder_ram,
        .krun_vmm_builder_payload = T.builder_payload,
        .krun_vmm_builder_devices = T.builder_devices,
        .krun_vmm_builder_acpi = T.builder_acpi,
        .krun_vmm_builder_shutdown_support = T.builder_shutdown,
        .krun_vmm_builder_ravine_ring = T.builder_ring,
        .krun_vmm_builder_build = T.builder_build,
        .krun_vmm_builder_destroy = T.destroy,
        .krun_vmm_handle = T.vmm_handle,
        .krun_vmm_ravine_ring_address = T.ring_addr,
        .krun_vmm_ravine_ring_size = T.ring_len,
        .krun_vmm_run_and_exit = T.vmm_run_and_exit,
        .krun_vmm_destroy = T.destroy,
        .krun_vmm_handle_pause_wait = T.pause_wait,
        .krun_vmm_handle_resume_wait = T.resume_wait,
        .krun_vmm_handle_shutdown = T.shutdown,
        .krun_vmm_handle_destroy = T.destroy,
    };
}

const fake_tables: [max_fake_slots]krun.Syms = blk: {
    var tables: [max_fake_slots]krun.Syms = undefined;
    for (0..max_fake_slots) |i| tables[i] = fakeTableFor(i);
    break :blk tables;
};

fn fakeOf(slot: usize) *FakeState {
    return &fake_states[slot];
}

const Fake = &fake_states[0];
const fake_table0 = fake_tables[0];

// --- The world of one test: a data directory, a computer's folder, its lease and its disk.

/// Removes `path` and everything under it.
fn removeTree(path: [:0]const u8) void {
    const info = sys.stat(path) catch return;
    switch (info.kind) {
        .directory => {},
        .file, .socket, .symlink, .other => {
            sys.unlink(path) catch |err| switch (err) {
                // Left behind: the next test's directory has a name of its own.
                error.WriteFailed => {},
            };
            return;
        },
    }
    const names = sys.listDir(gpa, path) catch return;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        var buf: sys.PathBuf = undefined;
        const p = sys.pathZ(&buf, "{s}/{s}", .{ path, name }) catch continue;
        removeTree(p);
    }
    sys.rmdir(path) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

const disk_blocks = 512;
const computer_id: u64 = 0x00000000c0ffee01;

const World = struct {
    root: daemon.lock.TestDir,
    id: u64 = computer_id,
    dir_buf: sys.PathBuf = undefined,
    dir_len: usize = 0,

    var disk_template_mutex: sys.Mutex = .{};
    var disk_template_ready = false;
    var disk_template: [disk_blocks * storage.ext4.block_size]u8 = undefined;

    fn ensureDiskTemplate() !void {
        disk_template_mutex.lock();
        defer disk_template_mutex.unlock();
        if (disk_template_ready) return;
        try storage.image.format(&disk_template, true);
        disk_template_ready = true;
    }

    fn make(generation: u64, policy: lease.Policy) !World {
        var w: World = .{ .root = try daemon.lock.TestDir.make() };
        errdefer removeTree(w.root.path());
        try w.furnish(generation, policy);
        return w;
    }

    /// The computer's folder in the data directory, with its disk and its lease.
    fn furnish(w: *World, generation: u64, policy: lease.Policy) !void {
        try ensureDiskTemplate();
        var b: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&b, "{s}/computers", .{w.root.path()}));
        var folder: [18]u8 = undefined;
        const d = try sys.pathZ(&w.dir_buf, "{s}/computers/{s}", .{ w.root.path(), lease.folderName(&folder, w.id) });
        w.dir_len = d.len;
        try sys.mkdirPrivate(d);
        try w.setLease(generation, policy);
        var db: sys.PathBuf = undefined;
        const fd = try sys.open(try sys.pathZ(&db, "{s}/disk.raw", .{d}), .write_create);
        defer sys.close(fd);
        try sys.pwriteAll(fd, &disk_template, 0);
    }

    fn setLease(w: *World, generation: u64, policy: lease.Policy) !void {
        try w.setLeaseSecrets(generation, policy, &.{});
    }

    fn setLeaseSecrets(w: *World, generation: u64, policy: lease.Policy, secret_ids: []const u64) !void {
        var l: lease.Lease = .{ .computer = w.id, .generation = generation, .run = true, .effect = generation, .policy = policy };
        for (secret_ids, 0..) |sid, i| l.secrets[i] = sid;
        l.secret_count = @intCast(secret_ids.len);
        try lease.write(w.dir(), &l);
    }

    fn dir(w: *const World) [:0]const u8 {
        return w.dir_buf[0..w.dir_len :0];
    }

    fn sockets(w: *const World) control.Sockets {
        return .{ .data_dir = w.data(), .computer = w.id };
    }

    fn socketAt(w: *const World, buf: *sys.PathBuf, which: control.Socket) ![:0]const u8 {
        return w.sockets().path(buf[0 .. io.socket.path_len_max + 1], which);
    }

    fn data(w: *const World) [:0]const u8 {
        return w.root.path();
    }

    fn remove(w: *World) void {
        removeTree(w.root.path());
    }
};

/// The `gvguard` program the build makes, gvproxy's guard on its own.
fn guardProgram() [:0]const u8 {
    return @import("runner_guard").gvguard_path ++ "";
}

/// A stand-in for gvproxy under its guard: it runs until it is ended.
const stand_in_argv = [_:null]?[*:0]const u8{ "sleep", "600" };

fn gvproxyOption() ?managed.Gvproxy {
    return if (is_darwin) .{ .program = "/bin/sleep", .guard = guardProgram(), .guard_flag = null, .argv = &stand_in_argv } else null;
}

fn options(w: *const World, generation: u64) managed.Options {
    return .{
        .computer = w.id,
        .data = w.data(),
        .generation = generation,
        .kernel = "/nowhere/Image",
        .gvproxy = null,
        .roots = if (is_darwin) "/etc/ssl/cert.pem" else "/etc/ssl/certs/ca-certificates.crt",
        .vcpus = 2,
        .ram_mib = 1024,
        .pty = false,
        .lock_poll_ms = 5,
        .tick_ms = 10,
        .record = .{ .bytes_max = 16 * 1024, .entries_max = 64, .disk_scale = 1, .boundary_scale = 1 },
    };
}

/// A runner started on the stand-in, its machine running on a thread of its own.
const Running = struct {
    slot: usize = 0,
    lib: krun.Lib,
    r: *managed.Runner,
    thread: std.Thread = undefined,
    ended: managed.Ended = .failed,
    /// A socket where libkrun would listen for the guest's SSH.
    ssh: control.Listener,
    /// Torn down, by `finish` or `end`.
    done: bool = false,
    /// The machine's thread has returned and was joined, by `stopMachine`.
    joined: bool = false,

    fn start(self: *Running, w: *const World, generation: u64) !void {
        try self.startSlot(0, w, options(w, generation));
    }

    fn startIn(self: *Running, slot: usize, w: *const World, generation: u64) !void {
        try self.startSlot(slot, w, options(w, generation));
    }

    fn startGvproxy(self: *Running, w: *const World, generation: u64) !void {
        try self.startGvproxyIn(0, w, generation);
    }

    fn startGvproxyIn(self: *Running, slot: usize, w: *const World, generation: u64) !void {
        var opts = options(w, generation);
        opts.gvproxy = gvproxyOption();
        try self.startSlot(slot, w, opts);
    }

    fn startWith(self: *Running, w: *const World, opts: managed.Options) !void {
        try self.startSlot(0, w, opts);
    }

    fn startSlot(self: *Running, slot: usize, w: *const World, opts: managed.Options) !void {
        self.slot = slot;
        self.done = true;
        self.joined = false;
        const fake = fakeOf(slot);
        fake.reset();
        self.lib = krun.Lib.fromTable(fake_tables[slot]);
        self.r = try managed.Runner.create(gpa, &self.lib, opts);
        errdefer self.r.deinit();
        try testing.expectEqual(managed.Claimed.boot, try self.r.claim());
        try self.r.start();
        var b: sys.PathBuf = undefined;
        self.ssh = try control.Listener.open(try w.socketAt(&b, .ssh));
        errdefer self.ssh.close();
        // Started, with its sockets open: each is one the registry names.
        try expectRegistered(w.data(), w.id);
        self.thread = try std.Thread.spawn(.{}, runIt, .{self});
        self.done = false;
    }

    fn runIt(self: *Running) void {
        self.ended = self.r.run();
    }

    /// Stops the computer through its control socket and tears the runner down.
    fn stop(self: *Running) !void {
        const cl = try client(self.r);
        defer closeClient(cl);
        try cl.send(.stop);
        try expectOk(try cl.next());
        try self.finish();
    }

    /// Stops the computer through its control socket and waits for the machine's thread to
    /// return from `run`, with the runner not yet torn down.
    fn stopMachine(self: *Running) !void {
        const cl = try client(self.r);
        defer closeClient(cl);
        try cl.send(.stop);
        try expectOk(try cl.next());
        self.thread.join();
        self.joined = true;
    }

    fn finish(self: *Running) !void {
        self.done = true;
        if (!self.joined) self.thread.join();
        self.ssh.close();
        var data_buf: sys.PathBuf = undefined;
        const data = try sys.pathZ(&data_buf, "{s}", .{self.r.opts.data});
        const computer = self.r.opts.computer;
        self.r.deinit();
        const closed = self.lib.close();
        try testing.expectEqual(managed.Ended.stopped, self.ended);
        try closed;
        const fake = fakeOf(self.slot);
        try testing.expectEqual(@as(usize, 0), fake.live());
        try testing.expectEqual(@as(u32, 0), fake.bad_frees);
        // Stopped: what it left in the data directory is what the registry names.
        try expectRegistered(data, computer);
    }

    /// Deferred by every test that starts a runner: when the test failed before it stopped the
    /// computer, the computer is stopped and the runner torn down, so no thread of it outlives
    /// the test and reaches the next one.
    fn end(self: *Running) void {
        if (self.done) return;
        self.done = true;
        fakeOf(self.slot).shutdown_fails = false;
        _ = self.r.requestStop();
        if (!self.joined) self.thread.join();
        self.ssh.close();
        self.r.deinit();
        self.lib.close() catch |err| switch (err) {
            // A machine object the failed test left open: the next `Fake.reset` forgets it.
            error.StillInUse => {},
        };
    }
};

/// Every file, directory and socket under `data` is one `artifacts.registry` names; the first
/// that is not fails the test with its path.
fn expectRegistered(data: [:0]const u8, computer: u64) !void {
    var o: artifacts.Offender = .{};
    artifacts.scanDataDir(gpa, &artifacts.registry, data, computer, &o) catch |err| switch (err) {
        error.UnregisteredArtifact => {
            try testing.expectEqualStrings("", o.path());
            return err;
        },
        error.MissingComputerFolder, error.ReadFailed, error.NameTooLong, error.OutOfMemory => return err,
    };
}

fn client(r: *managed.Runner) !*control.Client {
    const cl = try gpa.create(control.Client);
    errdefer gpa.destroy(cl);
    try cl.open(r.socketPath(), sys.geteuid(), contract_probe.answer_ms);
    return cl;
}

fn closeClient(cl: *control.Client) void {
    cl.close();
    gpa.destroy(cl);
}

fn expectOk(reply: control.Reply) !void {
    switch (reply) {
        .ok => {},
        else => return error.TestUnexpectedResult,
    }
}

fn expectErr(code: control.ErrCode, reply: control.Reply) !void {
    switch (reply) {
        .err => |e| try testing.expectEqual(code, e.code),
        else => return error.TestUnexpectedResult,
    }
}

fn ask(r: *managed.Runner, cmd: control.Command) !control.Reply {
    const cl = try client(r);
    defer closeClient(cl);
    try cl.send(cmd);
    return cl.next();
}

fn status(r: *managed.Runner) !@FieldType(control.Reply, "status") {
    return switch (try ask(r, .status)) {
        .status => |s| s,
        else => error.TestUnexpectedResult,
    };
}

fn limited(epoch: u64, hosts: []const []const u8) !lease.Policy {
    var p: lease.Policy = .{ .epoch = epoch, .mode = .limited };
    for (hosts) |h| try p.hosts.add(h);
    return p;
}

fn boundaryMode(m: lease.Mode) @import("boundary").config.NetworkMode {
    return switch (m) {
        .closed => .closed,
        .limited => .limited,
        .open => .open,
    };
}

fn readBlock(path: [:0]const u8, block: u64, out: *[storage.ext4.block_size]u8) !void {
    const fd = try sys.open(path, .read);
    defer sys.close(fd);
    try testing.expectEqual(out.len, try sys.preadFull(fd, out, block * storage.ext4.block_size));
}

/// A monitor: a connection that sent `ping` and waits for what the helper sends unasked.
fn monitor(r: *managed.Runner) !*control.Client {
    return monitorWith(r, false);
}

/// `monitor`, of an engine that answers what the helper says once with `taken` when `numbered`.
fn monitorWith(r: *managed.Runner, numbered: bool) !*control.Client {
    const cl = try client(r);
    errdefer closeClient(cl);
    if (numbered) {
        try cl.send(.numbered);
        try expectOk(try cl.next());
    }
    try cl.send(.ping);
    try expectOk(try cl.next());
    // A connection is a monitor once its ping's answer is sent, a moment after the peer may
    // read it: the answer to a second ping, from the same thread, comes after that moment.
    try cl.send(.ping);
    try expectOk(try cl.next());
    return cl;
}

// --- Tests.

fn caseManagedHelperBootsAndStops(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    var opts = options(&w, 1);
    opts.gvproxy = gvproxyOption();
    opts.pty = true;
    try run.startSlot(slot, &w, opts);
    defer run.end();

    // The machine libkrun was given.
    try testing.expectEqual(@as(u8, 2), fake.vcpus);
    try testing.expectEqual(@as(u32, 1024), fake.ram_mib);
    try testing.expectEqual(managed.ring_bytes, fake.ring_bytes);
    try testing.expectEqualStrings(krun.default_cmdline, fake.cmdline_buf[0..fake.cmdline_len]);
    try testing.expect(std.mem.endsWith(u8, fake.disk_buf[0..fake.disk_len], "/disk.raw"));
    try testing.expectEqual(@as(u32, 1), fake.disks);
    try testing.expect(fake.write_hook != null and fake.written_hook != null and fake.done_hook != null);
    try testing.expect(std.mem.endsWith(u8, fake.portPath(22) orelse return error.TestUnexpectedResult, "-ssh"));
    try testing.expect(fake.portListens(22) orelse return error.TestUnexpectedResult);
    // The guest's BROWSER connects out to the Mac: libkrun connects to the helper's socket.
    try testing.expect(std.mem.endsWith(u8, fake.portPath(2201) orelse return error.TestUnexpectedResult, "-sign"));
    try testing.expect(!(fake.portListens(2201) orelse return error.TestUnexpectedResult));
    try testing.expect(fake.portListens(2202) orelse return error.TestUnexpectedResult);
    if (is_darwin) {
        try testing.expect(fake.net_fd >= 0);
        try testing.expectEqual(managed.macOf(computer_id), fake.net_mac);
        // hvc0 is a terminal the helper reads.
        try testing.expectEqual(@as(c_int, 1), c.isatty(fake.console_out));
        // gvproxy runs under its guard, and the engine may take the lifeline once.
        try testing.expect(run.r.net.gvproxyRunning());
        const line = run.r.takeLifelineFd() orelse return error.TestUnexpectedResult;
        defer sys.close(line);
        try testing.expect(run.r.takeLifelineFd() == null);
    } else {
        try testing.expectEqual(@as(c_int, -1), fake.net_fd);
    }

    const s = try status(run.r);
    try testing.expectEqual(@as(u64, 1), s.generation);
    try testing.expectEqual(control.Phase.booted, s.phase);
    try testing.expectEqual(@as(u64, 1), s.policy_epoch);
    try expectOk(try ask(run.r, .ping));
    // The engine restores a checkpoint's disk itself: a restore frame is no command.
    try contract_probe.expectBadFrame(run.r.socketPath(), "{\"restore\":{\"checkpoint_id\":1}}\n");
    try run.stop();

    // Started again with the same generation under an unchanged lease, it never boots twice.
    fake.reset();
    var lib = krun.Lib.fromTable(fake_tables[slot]);
    const again = try managed.Runner.create(gpa, &lib, options(&w, 1));
    try testing.expectEqual(managed.Claimed.not_named, try again.claim());
    again.deinit();
    // A lease that names another generation ends it the same way.
    try w.setLease(3, try limited(1, &.{}));
    const other = try managed.Runner.create(gpa, &lib, options(&w, 2));
    try testing.expectEqual(managed.Claimed.not_named, try other.claim());
    other.deinit();
    try lib.close();
}

fn caseConnectSshAndRefusesOthers(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    // Seed known_hosts so connectSsh exercises the SSH connect path without waiting on host-key peek timeout.
    var ssh_dir_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_dir_buf, "{s}/ssh", .{w.dir()});
    try sys.mkdirPrivate(ssh_dir);
    var kh_buf: sys.PathBuf = undefined;
    const kh_fd = try sys.open(try sys.pathZ(&kh_buf, "{s}/known_hosts", .{ssh_dir}), .write_create);
    defer sys.close(kh_fd);
    try sys.writeAll(kh_fd, "ravine-1 ssh-ed25519 AAAA\n");
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const fd = try control.connectSsh(run.r.socketPath(), sys.geteuid(), 5000);
    defer sys.close(fd);
    // The connection reached the socket libkrun listens on for the guest's port 22.
    var waited_us: u64 = 0;
    var step_us: u64 = 250;
    const accepted = while (waited_us < 1_000_000) {
        if (try run.ssh.accept()) |a| break a;
        waited_us += backoffUs(&step_us, 2_000);
    } else return error.TestUnexpectedResult;
    sys.close(accepted);
    // Any other port is refused with one bare byte.
    const sock = try io.socket.connect(run.r.socketPath());
    defer sys.close(sock);
    io.socket.setTimeouts(sock, 5000);
    try io.socket.sendAll(sock, "{\"connect\":{\"port\":2222}}\n");
    try testing.expectError(error.Refused, control.recvFd(sock));
    try run.stop();
}

test "a policy is applied only when newer, cuts what it no longer allows, and starts gvproxy again across closed" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startGvproxy(&w, 1);
    defer run.end();
    const first_gv = if (run.r.net.supervisor) |sup| sup.pid else null;
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .open } }));
    try testing.expectEqual(@as(u64, 2), (try status(run.r)).policy_epoch);
    try testing.expectEqual(lease.Mode.open, run.r.helper.applied.mode);
    // The boundary decides by it.
    try testing.expectEqual(boundaryMode(.open), run.r.net.shared.?.policies.current.cfg.mode);
    // Limited to open stays sealed: gvproxy runs on.
    if (is_darwin) try testing.expectEqual(first_gv, run.r.net.supervisor.?.pid);
    // An older epoch changes nothing.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 1, .mode = .closed } }));
    try testing.expectEqual(lease.Mode.open, run.r.helper.applied.mode);
    // Open to closed crosses gvproxy's own line: it starts again, `-closed`.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 3, .mode = .closed } }));
    try testing.expectEqual(@as(u64, 3), (try status(run.r)).policy_epoch);
    try testing.expectEqual(boundaryMode(.closed), run.r.net.shared.?.policies.current.cfg.mode);
    if (is_darwin) {
        try testing.expect(run.r.net.gvproxyRunning());
        try testing.expect(first_gv.? != run.r.net.supervisor.?.pid.?);
    }
    // Hosts that are not host names are refused before anything changes.
    try expectErr(.bad_command, try ask(run.r, .{ .apply_policy = .{ .epoch = 4, .mode = .limited, .hosts = &.{"Not A Host"} } }));
    try testing.expectEqual(@as(u64, 3), (try status(run.r)).policy_epoch);
    try run.stop();
}

fn caseGvproxyEndsByItself(slot: usize) !void {
    if (!is_darwin) return;
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startGvproxyIn(slot, &w, 1);
    defer run.end();
    const sup0 = run.r.net.supervisor orelse return error.TestUnexpectedResult;
    const first = sup0.pid orelse return error.TestUnexpectedResult;
    // The engine narrows the lease, then gvproxy dies before the helper heard of it.
    try w.setLease(1, .{ .epoch = 5, .mode = .closed });
    const gv = sup0.gv_pid orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(c_int, 0), c.kill(gv, .KILL));
    var waited_us: u64 = 0;
    var step_us: u64 = 250;
    while (waited_us < 5_000_000) {
        run.r.mutex.lock();
        const again = if (run.r.net.supervisor) |s| (if (s.pid) |p| p != first else false) else false;
        const epoch = run.r.helper.applied.epoch;
        run.r.mutex.unlock();
        if (again and epoch == 5) break;
        waited_us += backoffUs(&step_us, 5_000);
    } else return error.TestUnexpectedResult;
    // The helper adopted the narrower policy, and so did the boundary.
    try testing.expectEqual(@as(u64, 5), (try status(run.r)).policy_epoch);
    const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
    try testing.expectEqual(boundaryMode(.closed), shared.policies.current.cfg.mode);
    try run.stop();
}

fn caseSecretAttachDetachWipe(slot: usize) !void {
    var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const value = "sk-ant-api03-not-a-real-key";
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = value, .name = "anthropic" } }));
    try testing.expect(run.r.vault.holds(5));
    const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
    {
        const cfg = &shared.policies.current.cfg;
        try testing.expectEqual(@as(usize, 1), cfg.secrets.len);
        try testing.expectEqualStrings("ravine-secret-0000000000000005", cfg.secrets[0].placeholder);
        try testing.expectEqualStrings(value, cfg.secrets[0].value);
        try testing.expectEqualStrings("anthropic", cfg.secrets[0].name);
        try testing.expectEqual(managed_net.secret_places.len, cfg.secrets[0].places.len);
        try testing.expect(cfg.hostGetsSecret("api.anthropic.com"));
        // Attaching a secret never turns reading on for its host.
        try testing.expect(!cfg.isRead("api.anthropic.com"));
    }
    // A placeholder the engine names is kept as given.
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 6, .hosts = &.{"api.openai.com"}, .value = "sk-proj-also-not-real", .placeholder = "sk-proj-PLACEHOLDER" } }));
    try testing.expectEqual(@as(usize, 2), shared.policies.current.cfg.secrets.len);
    // A placeholder that holds another is refused, and its value is not kept.
    try expectErr(.refused, try ask(run.r, .{ .attach_secret = .{ .id = 7, .hosts = &.{"example.com"}, .value = "v7-value", .placeholder = "ravine-secret-0000000000000005-x" } }));
    try testing.expect(!run.r.vault.holds(7));
    try testing.expectEqual(@as(usize, 2), shared.policies.current.cfg.secrets.len);

    try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 5 } }));
    try testing.expect(!run.r.vault.holds(5));
    try testing.expectEqual(@as(usize, 1), shared.policies.current.cfg.secrets.len);
    try expectOk(try ask(run.r, .{ .wipe_secret = .{ .id = 6 } }));
    try testing.expect(!run.r.vault.holds(6));
    try testing.expectEqual(@as(usize, 0), shared.policies.current.cfg.secrets.len);
    // Detaching a secret not attached changes nothing and is no error.
    try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 9 } }));
    // No slot of the vault holds a byte of a value once every secret is detached.
    for (&run.r.vault.slots) |*s| {
        try testing.expectEqual(@as(u64, 0), s.ref);
        try testing.expect(std.mem.indexOf(u8, &s.value, value) == null);
    }
    try run.stop();
}

fn casePauseAndResume(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    try expectOk(try ask(run.r, .pause));
    try testing.expectEqual(control.Phase.paused, (try status(run.r)).phase);
    try expectOk(try ask(run.r, .pause));
    try testing.expectEqual(@as(u32, 1), fake.pauses.load(.acquire));
    try expectOk(try ask(run.r, .@"resume"));
    try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
    try expectOk(try ask(run.r, .@"resume"));
    try testing.expectEqual(@as(u32, 1), fake.resumes.load(.acquire));
    try run.stop();
}

fn caseUnreadDiskIsSaid(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    {
        // The filesystem's superblock, overwritten: no journal to read changes from.
        var db: sys.PathBuf = undefined;
        const fd = try sys.open(try sys.pathZ(&db, "{s}/disk.raw", .{w.dir()}), .write_existing);
        defer sys.close(fd);
        try sys.pwriteAll(fd, &@as([4096]u8, @splat(0)), 0);
    }
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    try testing.expect(run.r.obs == null);
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
    const link = run.r.link orelse return error.TestUnexpectedResult;
    link.mutex.lock();
    defer link.mutex.unlock();
    const kept = link.streams[1].bytes[0..@intCast(link.streams[1].byte_hi)];
    // In the span of the checkpoint, and in the one after it.
    for ([_][]const u8{ "\"reason\":\"journal\",\"block\":0,\"commit\":0,\"ino\":0,\"since\":0}", "\"reason\":\"journal\",\"block\":0,\"commit\":0,\"ino\":0,\"since\":1}" }) |want| {
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, kept, want));
    }
}

/// A machine whose rings cannot be read: the record says in the span of each checkpoint that the
/// kernel's reports are missing, and a change nobody reported is not told as a hidden one.
fn caseUnreadRingsAreSaid(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    fake.ring = rings.buf;
    fake.ring_off = 4;
    defer {
        fake.ring = null;
        fake.ring_off = 0;
    }
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    try testing.expect(run.r.region == null);
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
    const link = run.r.link orelse return error.TestUnexpectedResult;
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        // Lines 2 and 4 are said missing.
        try testing.expectEqualStrings("1 control {\"control\":\"checkpoint_moment\",\"since\":0}\n3 control {\"control\":\"checkpoint_moment\",\"since\":1}\n", try linesOf(link, .kernel_ring, &out));
        try testing.expectEqual(@as(u64, 5), link.snapshot(.kernel_ring).next_n);
    }
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    for ([_]u32{ 7, 8 }) |tid| {
        obs.sink.emit(obs.sink.ctx, changed(60 + tid, tid));
        obs.sink.emit(obs.sink.ctx, .{ .commit = tid });
    }
    try run.stop();
    var text: [4096]u8 = undefined;
    const said = try opinionsText(&w, &text);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, said, "{\"unattributed\":\"gap\"}"));
    try testing.expect(std.mem.indexOf(u8, said, "no_report") == null);
}

fn caseCheckpointAndFork(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const block: u64 = 300;
    var disk_buf: sys.PathBuf = undefined;
    const disk = try fake.diskPath(&disk_buf);
    var before: [storage.ext4.block_size]u8 = undefined;
    try readBlock(disk, block, &before);

    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
    // The guest writes after the checkpoint: the store copies the old bytes first.
    const after: [storage.ext4.block_size]u8 = @splat('X');
    try fake.guestWrite(block * storage.ext4.block_size, &after);
    var now: [storage.ext4.block_size]u8 = undefined;
    try readBlock(disk, block, &now);
    try testing.expectEqualSlices(u8, &after, &now);
    // Asked again, as by an engine that did not hear the answer, it is the same checkpoint: what it holds
    // and its moment stay.
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
    // The disk tap's lines, which no recorder took yet: where the disk was at the start, then the
    // moment, once. A change after it names it.
    {
        const link = run.r.link orelse return error.TestUnexpectedResult;
        _ = link.diskEvent(.{ .gap = .{ .reason = .journal } }, null);
        link.mutex.lock();
        defer link.mutex.unlock();
        const kept = link.streams[1].bytes[0..@intCast(link.streams[1].byte_hi)];
        const start = std.mem.indexOf(u8, kept, "{\"control\":\"checkpoint_moment\",\"since\":0}") orelse return error.TestUnexpectedResult;
        const moment = std.mem.indexOf(u8, kept, "{\"control\":\"checkpoint_moment\",\"since\":1}") orelse return error.TestUnexpectedResult;
        try testing.expect(start < moment);
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, kept, "checkpoint_moment"));
        try testing.expect(std.mem.endsWith(u8, kept, "\"reason\":\"journal\",\"block\":0,\"commit\":0,\"ino\":0,\"since\":1}"));
    }

    var dest_buf: sys.PathBuf = undefined;
    const dest = try sys.pathZ(&dest_buf, "{s}/computers/c-00000000000f0e01", .{w.data()});
    try expectOk(try ask(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = dest } }));
    var fork_disk_buf: sys.PathBuf = undefined;
    const fork_disk = try sys.pathZ(&fork_disk_buf, "{s}/disk.raw", .{dest});
    var forked: [storage.ext4.block_size]u8 = undefined;
    try readBlock(fork_disk, block, &forked);
    try testing.expect(!std.mem.eql(u8, &forked, &after));
    try testing.expectEqualSlices(u8, &before, &forked);
    // The fork's token, which its kernel line will carry.
    var token_buf: sys.PathBuf = undefined;
    const token_fd = try sys.open(try sys.pathZ(&token_buf, "{s}/fork.token", .{dest}), .read);
    defer sys.close(token_fd);
    var token: [32]u8 = undefined;
    const n = try sys.readFull(token_fd, &token);
    try testing.expectEqual(@as(usize, 17), n);
    for (token[0..16]) |ch| try testing.expect(std.ascii.isHex(ch) and !std.ascii.isUpper(ch));
    // A fork never lands over a disk that is there.
    try expectErr(.refused, try ask(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = dest } }));
    // Nobody followed the log of this disk: the fork's first start has to know, and one of a disk whose log
    // was followed has nothing to.
    var place_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&place_buf, "{s}/journal.place", .{dest})));
    try sys.writeFileAtomic(w.dir(), "journal.place", "nobody\n");
    var doubted_buf: sys.PathBuf = undefined;
    const doubted = try sys.pathZ(&doubted_buf, "{s}/computers/c-00000000000f0e03", .{w.data()});
    try expectOk(try ask(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = doubted, .fork_id = 6 } }));
    const unfollowed = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&place_buf, "{s}/journal.place", .{doubted}), 4096);
    defer testing.allocator.free(unfollowed);
    try testing.expectEqualStrings(storage.journal_place.forked_unfollowed, unfollowed);
    // A checkpoint that was never taken forks nothing.
    var dest2_buf: sys.PathBuf = undefined;
    const dest2 = try sys.pathZ(&dest2_buf, "{s}/computers/c-00000000000f0e02", .{w.data()});
    try expectErr(.refused, try ask(run.r, .{ .fork = .{ .target_id = 7, .dest_dir = dest2 } }));
    // The folder it made for the fork is gone with it.
    try testing.expectError(error.NotFound, sys.stat(dest2));
    // A disk the scrub refuses makes no fork, and the computer's log says why.
    try fake.guestWrite(0, &after);
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 2 } }));
    try expectErr(.failed, try ask(run.r, .{ .fork = .{ .target_id = 2, .dest_dir = dest2, .fork_id = 5 } }));
    var log_buf: sys.PathBuf = undefined;
    const said = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&log_buf, "{s}/helper.log", .{w.dir()}), 1 << 20);
    defer testing.allocator.free(said);
    try testing.expectEqualStrings("fork 5 was not made: removing the logins: reading the filesystem's layout: NotExt4\n", said);
    try run.stop();
}

/// The lines a source of `link` holds, the kind of each before its fields.
fn linesOf(link: *managed_record.Link, s: managed_record.Stream, out: *std.ArrayList(u8)) ![]const u8 {
    link.mutex.lock();
    defer link.mutex.unlock();
    out.clearRetainingCapacity();
    const kept = &link.streams[@backingInt(s)];
    for (0..kept.len) |i| {
        const e = &kept.entries[(kept.head + i) % kept.entries.len];
        const body = kept.bytes[@intCast(e.off % kept.bytes.len)..][0..e.len];
        try out.print(testing.allocator, "{d} {s} {s}\n", .{ e.n, body[1..][0..body[0]], body[1 + @as(usize, body[0]) ..] });
    }
    return out.items;
}

/// A checkpoint of a computer whose kernel reports what its programs do: each source's lines name the
/// checkpoint they came after, its mark goes in between, and an opinion on a report still names the
/// report's own line.
fn caseMomentOfEverySource(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    fake.ring = rings.buf;
    defer fake.ring = null;
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const link = run.r.link orelse return error.TestUnexpectedResult;
    const hook = run.r.net.lines orelse return error.TestUnexpectedResult;
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    for ([_]u32{ 40, 41 }) |ino| {
        var buf: [256]u8 = undefined;
        hook.line_fn(hook.ctx, try std.fmt.bufPrint(&buf, "{{\"t\":1,\"computer\":\"0000000000000001\",\"kind\":\"connection\",\"id\":{d},\"host\":\"h.example\",\"way\":\"ended\"}}\n", .{ino}));
        hook.line_fn(hook.ctx, "{\"t\":1,\"computer\":\"0000000000000001\",\"kind\":\"model\",\"id\":3,\"side\":\"request\",\"fact\":\"program.messages=3\"}\n");
        // Nothing reads the rings from before the program's report until the moment is said.
        run.r.bridge_mutex.lock();
        const asked = blk: {
            defer run.r.bridge_mutex.unlock();
            rings.write(ino, managed.root_devs[0], ino);
            if (ino == 41) break :blk null;
            const cl = try send(run.r, .{ .checkpoint = .{ .id = 1 } });
            errdefer closeClient(cl);
            for (0..2000) |_| {
                link.mutex.lock();
                const at = link.disk_at;
                link.mutex.unlock();
                if (at == 1) break;
                sys.sleepMs(5);
            } else return error.TestUnexpectedResult;
            break :blk cl;
        };
        if (asked) |cl| {
            defer closeClient(cl);
            try expectOk(try cl.next());
        }
    }
    for ([_]u32{ 40, 41 }) |ino| {
        obs.sink.emit(obs.sink.ctx, .{ .fact = .{ .commit = ino, .fact = .{ .op = .write, .file = .{ .dev = managed.root_devs[0], .ino = ino, .gen = 1 } }, .checksum_unchecked = false } });
        obs.sink.emit(obs.sink.ctx, .{ .commit = ino });
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for ([_]managed_record.Stream{ .boundary, .disk_tap, .kernel_ring, .program_account }) |s| {
        var it = std.mem.tokenizeScalar(u8, try linesOf(link, s, &out), '\n');
        // The two files were changed after the checkpoint.
        const all = [_][]const u8{ "checkpoint_moment\",\"since\":0}", ",\"since\":0}", "checkpoint_moment\",\"since\":1}", ",\"since\":1}", ",\"since\":1}" };
        const wanted: []const []const u8 = switch (s) {
            .disk_tap => &.{ all[0], all[2], all[3], all[4] },
            .boundary, .kernel_ring, .program_account => all[0..4],
        };
        for (wanted, 1..) |ends, n| {
            const line = it.next() orelse return error.TestUnexpectedResult;
            try testing.expect(std.mem.endsWith(u8, line, ends));
            const number = std.mem.sliceTo(line, ' ');
            try testing.expectEqual(n, try std.fmt.parseInt(usize, number, 10));
        }
        try testing.expectEqual(null, it.next());
    }
    try run.stop();
    var text: [4096]u8 = undefined;
    const said = try opinionsText(&w, &text);
    for ([_][]const u8{ "\"report_n\":2,", "\"report_n\":4," }) |line| try testing.expect(std.mem.indexOf(u8, said, line) != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, said, "\"report_n\":"));
}

fn caseForkTokenCmdline(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var tb: sys.PathBuf = undefined;
    const tfd = try sys.open(try sys.pathZ(&tb, "{s}/fork.token", .{w.dir()}), .write_create);
    defer sys.close(tfd);
    try sys.writeAll(tfd, "00ff00ff00ff00ff\n");
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    try testing.expectEqualStrings(krun.default_cmdline ++ " ravine.fork=00ff00ff00ff00ff", fake.cmdline_buf[0..fake.cmdline_len]);
    try run.stop();
}

fn caseLinkReachesMonitors(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const mon = try monitor(run.r);
    defer closeClient(mon);
    var b: sys.PathBuf = undefined;
    const links = try w.socketAt(&b, .signin);
    // Refused: plain http.
    {
        const fd = try io.socket.connect(links);
        defer sys.close(fd);
        try io.socket.sendAll(fd, "SILK\x00\x12http://example.com/");
    }
    const link = "https://example.com/login?x=1";
    {
        var frame: [signin.browser.frame_max]u8 = undefined;
        const fd = try io.socket.connect(links);
        defer sys.close(fd);
        try io.socket.sendAll(fd, try signin.browser.encode(&frame, link));
    }
    switch (try mon.next()) {
        .link_requested => |l| try testing.expectEqualStrings(link, l.url),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u64, 1), run.r.links.refused);
    try run.stop();
}

/// What `mon` is told as it asks again, up to the answer: each event of the kinds a helper says
/// once, in order, as `<kind> <what>;`.
fn askedAgain(mon: *control.Client, out: []u8) ![]const u8 {
    var numbers: [4]u64 = @splat(0);
    return askedAgainWith(mon, out, &numbers);
}

/// `askedAgain`, with the number of each line that has one, in order.
fn askedAgainWith(mon: *control.Client, out: []u8, numbers: *[4]u64) ![]const u8 {
    var wr: std.Io.Writer = .fixed(out);
    var n: usize = 0;
    try mon.send(.ask_again);
    while (true) switch (try mon.next()) {
        .ok => return wr.buffered(),
        .link_requested => |l| {
            try wr.print("link {s};", .{l.url});
            numbers[n] = l.n;
            n += 1;
        },
        .port_finished => |p| try wr.print("port {d};", .{p.port_id}),
        .hold_ended => |e| {
            try wr.print("ended {s};", .{e.how});
            numbers[n] = e.n;
            n += 1;
        },
        .held => |h| try wr.print("held {s};", .{h.host}),
        .listeners => {},
        .yes_spent, .paused_by_fault, .status, .err, .preview_opened => return error.TestUnexpectedResult,
    };
}

test "a link asked for and a request given up are told to each engine that asks until one has them, and once to one that knows no numbers" {
    const hold = @import("boundary").hold;
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    {
        var b: sys.PathBuf = undefined;
        var frame: [signin.browser.frame_max]u8 = undefined;
        const fd = try io.socket.connect(try w.socketAt(&b, .signin));
        defer sys.close(fd);
        try io.socket.sendAll(fd, try signin.browser.encode(&frame, "https://example.com/login"));
        // The links' thread closes its end once it is done with the frame.
        _ = try hungUp(fd, 5000);
    }
    const holds = &(run.r.net.shared orelse return error.TestUnexpectedResult).holds;
    // Three requests are held; two are given up, and the program of one sends it again.
    var held: [4]hold.Waiter = .{
        .{ .fp = .ofConnection("api.example.com", 443) },
        .{ .fp = .ofConnection("cdn.example.com", 443) },
        .{ .fp = .ofConnection("www.example.com", 443) },
        .{ .fp = .ofConnection("api.example.com", 443) },
    };
    for (held[0..3]) |*h| switch (try holds.admit(h, .hold)) {
        .parked => {},
        .go, .refuse => return error.TestUnexpectedResult,
    };
    // Whatever the test finds, no thread of the runner is left with a waiter of this frame.
    errdefer holds.endAll();
    for (held[0..2]) |*h| {
        const gone: hold.Outcome = holds.wait(h, std.math.maxInt(i64), {}, struct {
            fn gone(_: void) bool {
                return true;
            }
        }.gone, 1);
        try testing.expectEqual(hold.Ended.closed, gone.refuse);
    }
    switch (try holds.admit(&held[3], .hold)) {
        .parked => {},
        .go, .refuse => return error.TestUnexpectedResult,
    }
    var buf: [512]u8 = undefined;
    // The end of the request sent again is not told: it would close the line of the one held now.
    const now = "held api.example.com;held www.example.com;";
    const other = "held www.example.com;held api.example.com;";
    const said = "link https://example.com/login;ended closed;";
    var numbers: [2][4]u64 = @splat(@splat(0));
    // An engine that read them and died before it saved them says nothing: the next is told.
    for (&numbers) |*of| {
        const mon = try monitorWith(run.r, true);
        defer closeClient(mon);
        const told = try askedAgainWith(mon, &buf, of);
        try testing.expect(std.mem.startsWith(u8, told, said));
        try testing.expect(std.mem.eql(u8, told[said.len..], now) or std.mem.eql(u8, told[said.len..], other));
        try testing.expect(of[0] != 0 and of[1] != 0 and of[0] != of[1]);
    }
    try testing.expectEqual(numbers[0], numbers[1]);
    {
        const mon = try monitorWith(run.r, true);
        defer closeClient(mon);
        try mon.send(.{ .taken = .{ .n = numbers[0][0] } });
        // Each answer is read: what an `ask_again` left unanswered here says would reach the next monitor.
        try expectOk(try mon.next());
        const rest = try askedAgainWith(mon, &buf, &numbers[1]);
        try testing.expect(std.mem.startsWith(u8, rest, "ended closed;held "));
        try testing.expectEqual(numbers[0][1], numbers[1][0]);
    }
    // An engine from before numbers is told what is left, once, without one.
    const mon = try monitor(run.r);
    defer closeClient(mon);
    numbers[1] = @splat(9);
    const told = try askedAgainWith(mon, &buf, &numbers[1]);
    try testing.expect(std.mem.startsWith(u8, told, "ended closed;held "));
    try testing.expectEqual(@as(u64, 0), numbers[1][0]);
    const rest = try askedAgain(mon, &buf);
    try testing.expect(std.mem.eql(u8, rest, now) or std.mem.eql(u8, rest, other));
    holds.endAll();
    try run.stop();
}

test "a held request is told again to an engine that is there, until it has it, and no more once it ended" {
    const hold = @import("boundary").hold;
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    var opts = options(&w, 1);
    opts.owed_beat_ns = 10 * std.time.ns_per_ms;
    opts.tick_ms = 5;
    try run.startWith(&w, opts);
    defer run.end();
    const holds = &(run.r.net.shared orelse return error.TestUnexpectedResult).holds;
    const mon = try monitorWith(run.r, true);
    defer closeClient(mon);
    var held: [2]hold.Waiter = .{ .{ .fp = .ofConnection("api.example.com", 443) }, .{ .fp = .ofConnection("cdn.example.com", 443) } };
    errdefer holds.endAll();
    try testing.expect(try holds.admit(&held[0], .hold) == .parked);
    var n: u64 = 0;
    for (0..3) |i| {
        const h = (try mon.next()).held;
        try testing.expectEqualStrings("api.example.com", h.host);
        try testing.expect(h.n != 0 and (i == 0 or h.n == n));
        n = h.n;
    }
    try mon.send(.{ .taken = .{ .n = n } });
    // What was said before the helper read it comes before the answer.
    while (true) switch (try mon.next()) {
        .ok => break,
        .held => {},
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(try holds.admit(&held[1], .hold) == .parked);
    for (0..3) |_| try testing.expectEqualStrings("cdn.example.com", (try mon.next()).held.host);
    // Decided again, no rule holds them any more: they end, the word of it is said, and no other.
    holds.applyVersion(std.math.maxInt(u64));
    var ends: usize = 0;
    try mon.send(.ping);
    while (true) switch (try mon.next()) {
        .ok => break,
        .held => try testing.expectEqual(@as(usize, 0), ends),
        .hold_ended => ends += 1,
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(ends >= 2);
    try run.stop();
}

fn portFinished(r: *managed.Runner) bool {
    r.ports.mutex.lock();
    defer r.ports.mutex.unlock();
    const p = r.ports.slots[0] orelse return false;
    return p.finished.load(.acquire);
}

test "a callback port done while no engine is there is told to each that asks again until it is closed" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const port = try freeLoopbackPort();
    var link_buf: [256]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2Fcallback&state=abc", .{port});
    try expectOk(try ask(run.r, .{ .open_port = .{ .port_id = 9, .link_url = link } }));
    var buf: [512]u8 = undefined;
    {
        // One still open and waiting for its callback says nothing.
        const mon = try monitor(run.r);
        defer closeClient(mon);
        try testing.expectEqualStrings("", try askedAgain(mon, &buf));
    }
    const browser = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    defer sys.close(browser);
    io.socket.setTimeouts(browser, 5000);
    var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    try testing.expectEqual(@as(c_int, 0), c.connect(browser, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
    var request: [256]u8 = undefined;
    try io.socket.sendAll(browser, try std.fmt.bufPrint(&request, "GET /callback?code=1&state=abc HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port}));
    var waited_us: u64 = 0;
    var step_us: u64 = 250;
    while (!portFinished(run.r)) {
        if (waited_us >= 5_000_000) return error.TestUnexpectedResult;
        waited_us += backoffUs(&step_us, 5_000);
    }
    const mon = try monitor(run.r);
    defer closeClient(mon);
    // The event itself may still be on its way as the first engine asks: it says the same.
    for (0..2) |_| {
        const told = try askedAgain(mon, &buf);
        try testing.expect(told.len > 0);
        try testing.expectEqual(told.len, "port 9;".len * std.mem.count(u8, told, "port 9;"));
    }
    try expectOk(try ask(run.r, .{ .close_port = .{ .port_id = 9 } }));
    // Closed for good: nothing is left to say of it.
    try testing.expectEqualStrings("", try askedAgain(mon, &buf));
    try run.stop();
}

fn freeLoopbackPort() !u16 {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.TestUnexpectedResult;
    defer sys.close(fd);
    var addr: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return error.TestUnexpectedResult;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    if (c.getsockname(fd, @ptrCast(&addr), &len) != 0) return error.TestUnexpectedResult;
    return std.mem.bigToNative(u16, addr.port);
}

fn caseCallbackPortAndContract(slot: usize) !void {
    // Runs callback port and contract probe back-to-back on one worker so their loopback ports never contend.
    {
        var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
        defer w.remove();
        var run: Running = undefined;
        try run.startIn(slot, &w, 1);
        defer run.end();
        const mon = try monitor(run.r);
        defer closeClient(mon);
        const port = try freeLoopbackPort();
        var link_buf: [256]u8 = undefined;
        const link = try std.fmt.bufPrint(&link_buf, "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2Fcallback&state=abc", .{port});
        try expectOk(try ask(run.r, .{ .open_port = .{ .port_id = 9, .link_url = link } }));
        try testing.expect(run.r.ports.isOpen(9));
        // The port is the helper's now: asked twice, it is bound once, and another link's is refused.
        try expectOk(try ask(run.r, .{ .open_port = .{ .port_id = 9, .link_url = link } }));
        var other_buf: [256]u8 = undefined;
        const other = try std.fmt.bufPrint(&other_buf, "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2Fcallback&state=xyz", .{port});
        try expectErr(.refused, try ask(run.r, .{ .open_port = .{ .port_id = 9, .link_url = other } }));
        try expectErr(.refused, try ask(run.r, .{ .open_port = .{ .port_id = 11, .link_url = other } }));
        // A link with no redirect opens no port.
        try expectErr(.refused, try ask(run.r, .{ .open_port = .{ .port_id = 10, .link_url = "https://example.com/authorize" } }));
        try expectOk(try ask(run.r, .{ .close_port = .{ .port_id = 9 } }));
        try testing.expect(!run.r.ports.isOpen(9));
        switch (try mon.next()) {
            .port_finished => |f| try testing.expectEqual(@as(u64, 9), f.port_id),
            else => return error.TestUnexpectedResult,
        }
        // Closing it again is no error, and says nothing more.
        try expectOk(try ask(run.r, .{ .close_port = .{ .port_id = 9 } }));
        try run.stop();
    }
    {
        var w = try World.make(1, try limited(1, &.{"example.com"}));
        defer w.remove();
        var run: Running = undefined;
        try run.startIn(slot, &w, 1);
        defer run.end();
        try contract_probe.probe(run.r.socketPath());
        try run.stopMachine();
        try contract_probe.probeStopped(run.r.socketPath());
        try run.finish();
    }
}

fn caseForwardGenFence(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const port = try freeLoopbackPort();
    // An open asked of another generation reached this helper on the computer's socket: nothing
    // is bound, and the id is never bound after.
    try expectErr(.refused, try ask(run.r, .{ .open_forward = .{ .port_id = 5, .guest_port = 3000, .host_port = port, .helper_gen = 2 } }));
    try testing.expect(!run.r.reached.isOpen(5));
    try expectErr(.refused, try ask(run.r, .{ .open_forward = .{ .port_id = 5, .guest_port = 3000, .host_port = port, .helper_gen = 1 } }));
    // Its own generation's opens, asked twice, bind once.
    try expectOk(try ask(run.r, .{ .open_forward = .{ .port_id = 6, .guest_port = 3000, .host_port = port, .helper_gen = 1 } }));
    try expectOk(try ask(run.r, .{ .open_forward = .{ .port_id = 6, .guest_port = 3000, .host_port = port, .helper_gen = 1 } }));
    try testing.expectEqual(@as(?u16, port), run.r.reached.hostPortOf(6));
    try expectOk(try ask(run.r, .{ .close_port = .{ .port_id = 6 } }));
    try testing.expect(!run.r.reached.isOpen(6));
    // An open read after its close binds nothing.
    try expectErr(.refused, try ask(run.r, .{ .open_forward = .{ .port_id = 6, .guest_port = 3000, .host_port = port, .helper_gen = 1 } }));
    // A close of an id never opened is ok, and the id is never bound after.
    try expectOk(try ask(run.r, .{ .close_port = .{ .port_id = 7 } }));
    try expectErr(.refused, try ask(run.r, .{ .open_forward = .{ .port_id = 7, .guest_port = 3000, .host_port = port, .helper_gen = 1 } }));
    try run.stop();
}

fn caseStopShutdownFailsPlainFallback(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    fake.shutdown_fails = true;
    try expectErr(.failed, try ask(run.r, .stop));
    try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
    fake.shutdown_fails = false;
    {
        const fd = try io.socket.connect(run.r.socketPath());
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        try io.socket.sendAll(fd, "shutdown\n");
        var buf: [3]u8 = undefined;
        const n = try recvToEnd(fd, &buf);
        try testing.expectEqualStrings("ok\n", buf[0..n]);
    }
    try run.finish();
}

test "the prep boot answers shutdown as prep-base.sh sends it, and ends with nothing left" {
    const dir = try daemon.lock.TestDir.make();
    defer removeTree(dir.path());
    Fake.reset();
    var lib = krun.Lib.fromTable(fake_table0);
    var b1: sys.PathBuf = undefined;
    var b2: sys.PathBuf = undefined;
    var b3: sys.PathBuf = undefined;
    const ctl = try sys.pathZ(&b3, "{s}/ctl.sock", .{dir.path()});
    const cfg: prep.Config = .{
        .kernel = "/k/Image",
        .cmdline = "root=/dev/vda rw console=hvc0",
        .disk = try sys.pathZ(&b1, "{s}/disk.raw", .{dir.path()}),
        .seed = "/w/seed.iso",
        .ssh_sock = try sys.pathZ(&b2, "{s}/ssh.sock", .{dir.path()}),
        .ctl_sock = ctl,
        .cpus = 4,
        .mem = 4096,
    };
    const Prep = struct {
        ended: prep.Ended = .failed,
        lib: *krun.Lib,
        cfg: prep.Config,
        fn run(p: *@This()) void {
            p.ended = prep.run(gpa, p.lib, p.cfg, -1, null) catch .failed;
        }
    };
    var p: Prep = .{ .lib = &lib, .cfg = cfg };
    const t = try std.Thread.spawn(.{}, Prep.run, .{&p});
    // The control socket comes up once the machine is built.
    var waited_us: u64 = 0;
    var step_us: u64 = 250;
    const fd = while (waited_us < 2_500_000) {
        if (io.socket.connect(cfg.ctl_sock)) |fd| break fd else |_| waited_us += backoffUs(&step_us, 2_000);
    } else return error.TestUnexpectedResult;
    // The disks, the seed read-only, SSH on vsock port 22, and no network.
    try testing.expectEqual(@as(u32, 2), Fake.disks);
    try testing.expectEqual([2]bool{ false, true }, Fake.read_only);
    try testing.expectEqualStrings(cfg.cmdline, Fake.cmdline_buf[0..Fake.cmdline_len]);
    try testing.expect(Fake.portListens(22).?);
    try testing.expectEqual(@as(c_int, -1), Fake.net_fd);
    {
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        try io.socket.sendAll(fd, "shutdown\n");
        var buf: [3]u8 = undefined;
        const n = try recvToEnd(fd, &buf);
        try testing.expectEqualStrings("ok\n", buf[0..n]);
    }
    t.join();
    try testing.expectEqual(prep.Ended.stopped, p.ended);
    try lib.close();
    try testing.expectEqual(@as(usize, 0), Fake.live());
    try testing.expectEqual(@as(u32, 0), Fake.bad_frees);
    // The control socket is gone with it.
    try testing.expectError(error.NotFound, sys.stat(ctl));
}

/// A socket that is always readable and never gives a connection, in a listener's place: what a
/// listener is on Linux once no descriptor is left.
const StuckListener = struct {
    peer: sys.Fd,

    fn put(l: *control.Listener) !StuckListener {
        var pair: [2]sys.Fd = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return error.TestUnexpectedResult;
        try sys.writeAll(pair[1], "x");
        try io.socket.setNonBlocking(pair[0]);
        sys.close(l.fd);
        l.fd = pair[0];
        return .{ .peer = pair[1] };
    }

    /// Waits for four tries: three whole pauses lie between them.
    fn expectPauses(failures: *const std.atomic.Value(u32), began: u64) !void {
        while (failures.load(.acquire) < 4) {
            if (try sys.tryAwakeNs() - began > 10 * std.time.ns_per_s) return error.TestUnexpectedResult;
            sys.sleepMs(1);
        }
        try testing.expect(try sys.tryAwakeNs() - began >= 3 * serve.accept_pause_ms * std.time.ns_per_ms);
    }
};

test "a loop that cannot take the connection waiting for it pauses before it tries again, and stops at once" {
    const dir = try daemon.lock.TestDir.make();
    defer removeTree(dir.path());
    const T = struct {
        fn command(_: *anyopaque, _: *serve.Conn, _: *const control.Command) control.Reply {
            return .ok;
        }
        fn connect(_: *anyopaque, _: u16) ?sys.Fd {
            return null;
        }
        fn serveNone(_: *anyopaque, _: sys.Fd, _: *sys.Wake, _: *const std.atomic.Value(bool)) void {}
    };
    var ctx: u8 = 0;
    var b: sys.PathBuf = undefined;
    {
        var s: serve.Server = .{
            .gpa = gpa,
            .listener = try control.Listener.open(try sys.pathZ(&b, "{s}/h.sock", .{dir.path()})),
            .target = .{ .ctx = &ctx, .command_fn = T.command, .connect_fn = T.connect },
            .uid = sys.geteuid(),
        };
        const stuck = try StuckListener.put(&s.listener);
        defer sys.close(stuck.peer);
        const began = try sys.tryAwakeNs();
        try s.start();
        defer s.stop();
        try StuckListener.expectPauses(&s.accept_failures, began);
    }
    var w: serve.UnixSocketWorker = .{ .listener = try control.Listener.open(try sys.pathZ(&b, "{s}/w.sock", .{dir.path()})) };
    const stuck = try StuckListener.put(&w.listener);
    defer sys.close(stuck.peer);
    const began = try sys.tryAwakeNs();
    try w.start(&ctx, T.serveNone);
    defer w.stop();
    try StuckListener.expectPauses(&w.accept_failures, began);
}

test "a server serves every connection at once, sends events to monitors alone, and ends every one on stop" {
    const dir = try daemon.lock.TestDir.make();
    defer removeTree(dir.path());
    const T = struct {
        fn command(_: *anyopaque, _: *serve.Conn, _: *const control.Command) control.Reply {
            return .ok;
        }
        fn connect(_: *anyopaque, _: u16) ?sys.Fd {
            return null;
        }
    };
    var ctx: u8 = 0;
    var b: sys.PathBuf = undefined;
    const path = try sys.pathZ(&b, "{s}/h.sock", .{dir.path()});
    var s: serve.Server = .{
        .gpa = gpa,
        .listener = try control.Listener.open(path),
        .target = .{ .ctx = &ctx, .command_fn = T.command, .connect_fn = T.connect },
        .uid = sys.geteuid(),
    };
    try s.start();
    var stopped = false;
    defer if (!stopped) s.stop();
    var clients: [3]*control.Client = undefined;
    var opened: usize = 0;
    defer for (clients[0..opened]) |cl| {
        cl.close();
        gpa.destroy(cl);
    };
    for (&clients) |*cl| {
        cl.* = try gpa.create(control.Client);
        errdefer gpa.destroy(cl.*);
        try cl.*.open(path, sys.geteuid(), 5000);
        opened += 1;
    }
    // Two monitors, one engine line: all three are served together.
    try clients[0].send(.ping);
    try clients[1].send(.ping);
    try clients[2].send(.status);
    for (clients) |cl| try expectOk(try cl.next());
    try testing.expectEqual(@as(usize, 3), s.served());
    s.push(.{ .port_finished = .{ .port_id = 4 } });
    for (clients[0..2]) |cl| switch (try cl.next()) {
        .port_finished => |f| try testing.expectEqual(@as(u64, 4), f.port_id),
        else => return error.TestUnexpectedResult,
    };
    // The engine's line got nothing unasked: its next reply is its own.
    try clients[2].send(.status);
    try expectOk(try clients[2].next());
    stopped = true;
    s.stop();
    // Every connection was ended.
    for (clients) |cl| try testing.expectError(error.Closed, cl.next());
}

/// Plants `faults` boundary applies failing with `fault`, under the runner's mutex: its tick
/// thread runs applies of its own.
fn plantFault(r: *managed.Runner, fault: managed.Net.ApplyError, faults: u32) void {
    r.mutex.lock();
    defer r.mutex.unlock();
    r.net.test_fault = fault;
    r.net.test_faults = faults;
}

/// The cut connections a planted `TimedOut` left are gone: gvproxy may start again.
fn drainLingering(r: *managed.Runner) void {
    r.mutex.lock();
    defer r.mutex.unlock();
    r.net.test_lingering = 0;
}

fn heldValue(r: *managed.Runner, id: u64) ?[]const u8 {
    return r.vault.get(&r.attached, id);
}

fn boundaryValue(r: *managed.Runner, placeholder: []const u8) ?[]const u8 {
    r.mutex.lock();
    defer r.mutex.unlock();
    const shared = r.net.shared orelse return null;
    for (shared.policies.current.cfg.secrets) |s| {
        if (std.mem.eql(u8, s.placeholder, placeholder)) return s.value;
    }
    return null;
}

fn caseDetachBoundaryFailed(slot: usize) !void {
    var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = "value-five-0123456789" } }));
    for ([_]managed.Net.ApplyError{ error.Failed, error.TimedOut }) |fault| {
        plantFault(run.r, fault, 2);
        try expectErr(.failed, try ask(run.r, .{ .detach_secret = .{ .id = 5 } }));
        // The retry is a detach again, and fails again: never an ok while it is not done.
        try expectErr(.failed, try ask(run.r, .{ .wipe_secret = .{ .id = 5 } }));
        switch (fault) {
            error.Failed => {
                // The boundary still holds the value: so does the helper, for the retry.
                try testing.expectEqualStrings("value-five-0123456789", heldValue(run.r, 5) orelse return error.TestUnexpectedResult);
                try testing.expectEqualStrings("value-five-0123456789", boundaryValue(run.r, "ravine-secret-0000000000000005") orelse return error.TestUnexpectedResult);
            },
            else => {
                // In force at the boundary: the helper wipes it immediately so nothing can
                // resurrect it, while still tracking it as detaching until a retry succeeds.
                try testing.expect(heldValue(run.r, 5) == null);
                try testing.expect(!run.r.vault.holds(5));
                try testing.expect(boundaryValue(run.r, "ravine-secret-0000000000000005") == null);
            },
        }
    }
    try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 5 } }));
    try testing.expect(heldValue(run.r, 5) == null);
    try testing.expect(boundaryValue(run.r, "ravine-secret-0000000000000005") == null);
    try run.stop();
}

fn casePolicyTimedOutRetry(slot: usize) !void {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    plantFault(run.r, error.TimedOut, 2);
    try expectErr(.failed, try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .closed } }));
    try testing.expectEqual(@as(u64, 1), (try status(run.r)).policy_epoch);
    try expectErr(.failed, try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .closed } }));
    try testing.expectEqual(@as(u64, 1), (try status(run.r)).policy_epoch);
    // The connections the timed out applies cut have left.
    drainLingering(run.r);
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .closed } }));
    try testing.expectEqual(@as(u64, 2), (try status(run.r)).policy_epoch);
    {
        run.r.mutex.lock();
        defer run.r.mutex.unlock();
        const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
        try testing.expectEqual(boundaryMode(.closed), shared.policies.current.cfg.mode);
    }
    try run.stop();
}

fn caseGvproxyStaysDownLingering(slot: usize) !void {
    if (!is_darwin) return;
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startGvproxyIn(slot, &w, 1);
    defer run.end();
    plantFault(run.r, error.TimedOut, 1);
    try expectErr(.failed, try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .closed } }));
    // Many ticks pass: none applies the policy in force at the boundary, nor starts gvproxy.
    sys.sleepMs(40);
    try testing.expectEqual(@as(u64, 1), (try status(run.r)).policy_epoch);
    try testing.expect(!gvproxyRunningNow(run.r));
    drainLingering(run.r);
    _ = gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult;
    try run.stop();
}

fn caseReadHostWideningRollback(slot: usize) !void {
    if (!is_darwin) return;
    var w = try World.make(1, try limited(1, &.{"api.example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startGvproxyIn(slot, &w, 1);
    defer run.end();
    const first = gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult;
    const widening: control.Command = .{ .apply_policy = .{ .epoch = 2, .mode = .limited, .hosts = &.{"api.example.com"}, .read_hosts = &.{"api.example.com"}, .narrowing = false } };
    // The widening times out; the boundary takes the policy in force back.
    plantFault(run.r, error.TimedOut, 1);
    try expectErr(.failed, try ask(run.r, widening));
    try testing.expectEqual(@as(u64, 1), (try status(run.r)).policy_epoch);
    {
        run.r.mutex.lock();
        defer run.r.mutex.unlock();
        const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(usize, 0), shared.policies.current.cfg.read.len);
        try testing.expectEqual(@as(u8, 0), run.r.helper.applied.read_hosts.len);
        try testing.expectEqual(@as(u8, 0), run.r.net.in_force.read_hosts.len);
    }
    // gvproxy was not cut: what the computer reached before, it still reaches.
    try testing.expectEqual(first, gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult);
    // Its retry applies it.
    try expectOk(try ask(run.r, widening));
    try testing.expectEqual(@as(u64, 2), (try status(run.r)).policy_epoch);
    {
        run.r.mutex.lock();
        defer run.r.mutex.unlock();
        const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(usize, 1), shared.policies.current.cfg.read.len);
    }
    try testing.expectEqual(first, gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult);
    // A widening whose rollback fails too ends the network: reading could not be taken back.
    const wider: control.Command = .{ .apply_policy = .{ .epoch = 3, .mode = .limited, .hosts = &.{ "api.example.com", "api.other.com" }, .read_hosts = &.{ "api.example.com", "api.other.com" }, .narrowing = false } };
    plantFault(run.r, error.TimedOut, 2);
    try expectErr(.failed, try ask(run.r, wider));
    try testing.expectEqual(@as(u64, 2), (try status(run.r)).policy_epoch);
    try testing.expect(processGone(first));
    try run.stop();
}

/// Whether the boundary's configuration in force reads `host`, and whether it lets it through.
fn boundaryReads(r: *managed.Runner, host: []const u8) !struct { read: bool, allowed: bool } {
    r.mutex.lock();
    defer r.mutex.unlock();
    const shared = r.net.shared orelse return error.TestUnexpectedResult;
    const cfg = &shared.policies.current.cfg;
    return .{ .read = cfg.isRead(host), .allowed = @import("boundary").config.Config.inList(cfg.allow, host) };
}

fn gvproxyRunningNow(r: *managed.Runner) bool {
    r.mutex.lock();
    defer r.mutex.unlock();
    return r.net.gvproxyRunning();
}

fn caseWideningRollbackFails(slot: usize) !void {
    if (!is_darwin) return;
    var w = try World.make(1, try limited(1, &.{"api.example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startGvproxyIn(slot, &w, 1);
    defer run.end();
    const wider: control.Command = .{ .apply_policy = .{ .epoch = 2, .mode = .limited, .hosts = &.{ "api.example.com", "api.other.com" }, .read_hosts = &.{"api.other.com"}, .narrowing = false } };
    for ([_]bool{ true, false }) |lease_readable| {
        const first = gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult;
        var lb: sys.PathBuf = undefined;
        const lease_path = try sys.pathZ(&lb, "{s}/{s}", .{ w.dir(), lease.file_name });
        if (!lease_readable) try sys.unlink(lease_path);
        // The widening is put in force and times out; its rollback fails before the policy
        // applied is in force again; then the boundary refuses every apply for a while.
        run.r.mutex.lock();
        run.r.net.test_fault_list = &.{ error.TimedOut, error.Failed };
        run.r.net.test_fault = error.Failed;
        run.r.net.test_faults = 1_000_000;
        run.r.mutex.unlock();
        try expectErr(.failed, try ask(run.r, wider));
        try testing.expect(processGone(first));
        // Its cut connections are gone: only the refused applies keep gvproxy down.
        drainLingering(run.r);
        // The boundary still holds the failed widening: gvproxy does not start on it.
        var tick_wait_us: u64 = 0;
        var tick_step_us: u64 = 500;
        while (tick_wait_us < 1_000_000) {
            run.r.mutex.lock();
            const fault_left = run.r.net.test_faults;
            run.r.mutex.unlock();
            if (fault_left < 1_000_000) break;
            tick_wait_us += backoffUs(&tick_step_us, 5_000);
        }
        sys.sleepMs(30);
        try testing.expect(!gvproxyRunningNow(run.r));
        {
            // The ticks tried to apply again, and the boundary refused each time.
            run.r.mutex.lock();
            defer run.r.mutex.unlock();
            try testing.expect(run.r.net.test_faults < 1_000_000);
        }
        try testing.expectEqual(@as(u64, 1), (try status(run.r)).policy_epoch);
        // Once the boundary takes the policy applied back, gvproxy starts again on it.
        run.r.mutex.lock();
        run.r.net.test_faults = 0;
        run.r.mutex.unlock();
        _ = gvproxyOtherThan(run.r, first) orelse return error.TestUnexpectedResult;
        const other = try boundaryReads(run.r, "api.other.com");
        try testing.expect(!other.read);
        try testing.expect(!other.allowed);
        try testing.expect((try boundaryReads(run.r, "api.example.com")).allowed);
        try testing.expectEqual(@as(u64, 1), (try status(run.r)).policy_epoch);
        run.r.mutex.lock();
        const in_force = run.r.net.in_force;
        run.r.mutex.unlock();
        try testing.expectEqual(@as(u64, 1), in_force.epoch);
        if (!lease_readable) try w.setLease(1, try limited(1, &.{"api.example.com"}));
    }
    try run.stop();
}

fn caseApplyAtSameEpoch(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .limited });
    defer w.remove();
    try w.setLease(1, blk: {
        var p = try limited(4, &.{ "api.example.com", "api.keep.com" });
        try p.read_hosts.add("api.keep.com");
        break :blk p;
    });
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    try testing.expectEqual(@as(u64, 4), (try status(run.r)).policy_epoch);
    // The same payload at the same epoch: a repeat, answered ok.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 4, .mode = .limited, .hosts = &.{ "api.keep.com", "api.example.com" }, .read_hosts = &.{"api.keep.com"}, .narrowing = false } }));
    // A widening at the epoch applied that reads a host more: never an ok with the host unread.
    const read_a: control.Command = .{ .apply_policy = .{ .epoch = 4, .mode = .limited, .hosts = &.{ "api.example.com", "api.keep.com" }, .read_hosts = &.{ "api.keep.com", "api.example.com" }, .narrowing = false } };
    const reply = try ask(run.r, read_a);
    const now = try boundaryReads(run.r, "api.example.com");
    switch (reply) {
        .ok => try testing.expect(now.read),
        else => {
            try expectErr(.failed, reply);
            try testing.expect(!now.read);
            try testing.expect(!run.r.helper.applied.read_hosts.contains("api.example.com"));
        },
    }
    // A widening older than the epoch applied is never answered ok.
    try expectErr(.failed, try ask(run.r, .{ .apply_policy = .{ .epoch = 3, .mode = .open, .read_hosts = &.{"api.example.com"}, .narrowing = false } }));
    try testing.expect(!(try boundaryReads(run.r, "api.example.com")).read);
    // A narrowing at the epoch applied that also adds a host: the boundary ends with neither
    // what it took away nor what it added, and the answer is no ok.
    try expectErr(.failed, try ask(run.r, .{ .apply_policy = .{ .epoch = 4, .mode = .limited, .hosts = &.{ "api.example.com", "api.new.com" } } }));
    try testing.expect(!(try boundaryReads(run.r, "api.keep.com")).allowed);
    try testing.expect(!(try boundaryReads(run.r, "api.keep.com")).read);
    try testing.expect(!(try boundaryReads(run.r, "api.new.com")).allowed);
    try testing.expect((try boundaryReads(run.r, "api.example.com")).allowed);
    try testing.expect(!run.r.helper.applied.hosts.contains("api.new.com"));
    try testing.expect(!run.r.helper.applied.hosts.contains("api.keep.com"));
    // A narrowing at the epoch applied that only takes away: applied, and answered ok.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 4, .mode = .closed } }));
    const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
    try testing.expectEqual(boundaryMode(.closed), shared.policies.current.cfg.mode);
    try testing.expectEqual(lease.Mode.closed, run.r.helper.applied.mode);
    try testing.expectEqual(@as(u64, 4), (try status(run.r)).policy_epoch);
    try run.stop();
}

fn caseNewSecretValueRefused(slot: usize) !void {
    var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = "first-value-0123456789" } }));
    plantFault(run.r, error.Failed, 1);
    try expectErr(.failed, try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = "second-value-0123456789" } }));
    try testing.expectEqualStrings("first-value-0123456789", heldValue(run.r, 5) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("first-value-0123456789", boundaryValue(run.r, "ravine-secret-0000000000000005") orelse return error.TestUnexpectedResult);
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = "second-value-0123456789" } }));
    try testing.expectEqualStrings("second-value-0123456789", heldValue(run.r, 5) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("second-value-0123456789", boundaryValue(run.r, "ravine-secret-0000000000000005") orelse return error.TestUnexpectedResult);
    try run.stop();
}

/// The pid of the gvproxy that runs now, once it is not `not`; null when none came in time.
fn gvproxyOtherThan(r: *managed.Runner, not: ?c.pid_t) ?c.pid_t {
    var waited_us: u64 = 0;
    var step_us: u64 = 250;
    while (waited_us < 5_000_000) {
        r.mutex.lock();
        const now = if (r.net.supervisor) |sup| sup.gv_pid else null;
        const running = if (r.net.supervisor) |sup| sup.pid != null else false;
        r.mutex.unlock();
        if (running) {
            if (now) |p| {
                const other = if (not) |n| p != n else true;
                if (other) return p;
            }
        }
        waited_us += backoffUs(&step_us, 5_000);
    }
    return null;
}

fn processGone(pid: c.pid_t) bool {
    var waited_us: u64 = 0;
    var step_us: u64 = 250;
    while (waited_us < 3_000_000) {
        if (c.kill(pid, @fromBackingInt(@intCast(0))) != 0) return true;
        waited_us += backoffUs(&step_us, 5_000);
    }
    return false;
}

fn caseLifelinesFreshEachRestart(slot: usize) !void {
    if (!is_darwin) return;
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startGvproxyIn(slot, &w, 1);
    defer run.end();
    const first = gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult;
    // The engine takes lifeline 1 over the control socket; the helper keeps no copy.
    const line1 = try control.takeLifeline(run.r.socketPath(), sys.geteuid(), 5000);
    try testing.expectError(error.Refused, control.takeLifeline(run.r.socketPath(), sys.geteuid(), 5000));
    // A failed narrowing: the engine cuts it. gvproxy ends, and starts again on lifeline 2.
    sys.close(line1);
    try testing.expect(processGone(first));
    const second = gvproxyOtherThan(run.r, first) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 2), run.r.net.lifelines_made);
    // Its line holds: it is not started again and again.
    sys.sleepMs(40);
    try testing.expectEqual(second, gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(u32, 2), run.r.net.lifelines_made);
    const line2 = try control.takeLifeline(run.r.socketPath(), sys.geteuid(), 5000);
    try testing.expect(run.r.takeLifelineFd() == null);
    // The cut of lifeline 2 ends the gvproxy started on it.
    sys.close(line2);
    try testing.expect(processGone(second));
    const third = gvproxyOtherThan(run.r, second) orelse return error.TestUnexpectedResult;
    try testing.expect(third != first);
    try testing.expectEqual(@as(u32, 3), run.r.net.lifelines_made);
    try run.stop();
}

fn caseLifelineEngineAtLaunch(slot: usize) !void {
    if (!is_darwin) return;
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var pipe: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&pipe));
    fakeOf(slot).reset();
    var lib = krun.Lib.fromTable(fake_tables[slot]);
    var opts = options(&w, 1);
    opts.gvproxy = gvproxyOption();
    opts.lifeline = pipe[0];
    const r = try managed.Runner.create(gpa, &lib, opts);
    try testing.expectEqual(managed.Claimed.boot, try r.claim());
    try r.start();
    // The engine holds the only write end: the helper has none to give.
    try testing.expect(r.takeLifelineFd() == null);
    const first = gvproxyOtherThan(r, null) orelse return error.TestUnexpectedResult;
    sys.close(pipe[1]);
    try testing.expect(processGone(first));
    _ = gvproxyOtherThan(r, first) orelse return error.TestUnexpectedResult;
    const line = r.takeLifelineFd() orelse return error.TestUnexpectedResult;
    sys.close(line);
    try testing.expect(r.requestStop());
    r.deinit();
    try lib.close();
}

fn caseAttachTimedOutDetach(slot: usize) !void {
    var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    plantFault(run.r, error.TimedOut, 1);
    try expectErr(.failed, try ask(run.r, .{ .attach_secret = .{ .id = 8, .hosts = &.{"api.anthropic.com"}, .value = "value-eight-0123456789" } }));
    // In force at the boundary, not acknowledged: the helper never took it.
    try testing.expect(heldValue(run.r, 8) == null);
    try testing.expectEqualStrings("value-eight-0123456789", boundaryValue(run.r, "ravine-secret-0000000000000008") orelse return error.TestUnexpectedResult);
    // The engine detaches it: the boundary lets go of the value before the answer.
    try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 8 } }));
    try testing.expect(boundaryValue(run.r, "ravine-secret-0000000000000008") == null);
    // Once it is out, a detach again has nothing to do.
    try expectOk(try ask(run.r, .{ .wipe_secret = .{ .id = 8 } }));
    try run.stop();
}

fn elapsedMs(since: u64) u64 {
    const now = sys.tryAwakeNs() catch return std.math.maxInt(u64);
    return (now - since) / std.time.ns_per_ms;
}

fn caseMonitorStalledOrBusy(_: usize) !void {
    const dir = try daemon.lock.TestDir.make();
    defer removeTree(dir.path());
    const Gate = struct {
        block_status: std.atomic.Value(bool) = .init(false),
        in_status: std.atomic.Value(bool) = .init(false),
        release_status: std.atomic.Value(bool) = .init(false),

        fn command(ctx: *anyopaque, _: *serve.Conn, cmd: *const control.Command) control.Reply {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            switch (cmd.*) {
                .status => if (g.block_status.load(.acquire)) {
                    g.in_status.store(true, .release);
                    var waited: u32 = 0;
                    while (!g.release_status.load(.acquire) and waited < 5000) : (waited += 1) sys.sleepMs(1);
                },
                else => {},
            }
            return .ok;
        }
        fn connect(_: *anyopaque, _: u16) ?sys.Fd {
            return null;
        }
    };
    var gate: Gate = .{};
    var b: sys.PathBuf = undefined;
    const path = try sys.pathZ(&b, "{s}/m.sock", .{dir.path()});
    var s: serve.Server = .{
        .gpa = gpa,
        .listener = try control.Listener.open(path),
        .target = .{ .ctx = &gate, .command_fn = Gate.command, .connect_fn = Gate.connect },
        .uid = sys.geteuid(),
        .monitor_send_ms = 30,
        .monitor_lock_grace_ms = 30,
    };
    try s.start();
    var stopped = false;
    defer if (!stopped) s.stop();
    defer gate.release_status.store(true, .release);

    const stalled = try gpa.create(control.Client);
    defer gpa.destroy(stalled);
    try stalled.open(path, sys.geteuid(), 5000);
    defer stalled.close();
    try stalled.send(.ping);
    try expectOk(try stalled.next());
    // It reads nothing more: events fill its socket until the helper can write no more.
    var url: [4000]u8 = undefined;
    @memcpy(url[0..20], "https://example.com/");
    @memset(url[20..], 'a');
    const t0 = try sys.tryAwakeNs();
    for (0..2000) |_| s.push(.{ .link_requested = .{ .url = &url } });
    try testing.expect(elapsedMs(t0) < 2000);
    // Wait for the stalled monitor to be reaped so the next connection is the only live slot.
    var reaped_ms: u32 = 0;
    while (s.served() != 0 and reaped_ms < 2000) : (reaped_ms += 1) sys.sleepMs(1);
    try testing.expectEqual(@as(usize, 0), s.served());

    // A second monitor whose own reply holds its connection: the event does not wait for it.
    const busy = try gpa.create(control.Client);
    defer gpa.destroy(busy);
    try busy.open(path, sys.geteuid(), 5000);
    defer busy.close();
    try busy.send(.ping);
    try expectOk(try busy.next());
    // Park the connection's session thread inside `command` so `Server.reap` cannot free `held`
    // while this test holds `held.write_mutex` across `s.push`.
    gate.block_status.store(true, .release);
    try busy.send(.status);
    var entered_ms: u32 = 0;
    while (!gate.in_status.load(.acquire) and entered_ms < 2000) : (entered_ms += 1) sys.sleepMs(1);
    try testing.expect(gate.in_status.load(.acquire));

    const held = blk: {
        s.mutex.lock();
        defer s.mutex.unlock();
        for (s.slots) |slot| {
            const conn = slot orelse continue;
            if (conn.monitor.load(.acquire) and !conn.done.load(.acquire)) {
                conn.write_mutex.lock();
                break :blk conn;
            }
        }
        return error.TestUnexpectedResult;
    };
    var held_locked = true;
    defer if (held_locked) held.write_mutex.unlock();

    const t1 = try sys.tryAwakeNs();
    s.push(.{ .port_finished = .{ .port_id = 1 } });
    try testing.expect(elapsedMs(t1) < 1000);
    held.write_mutex.unlock();
    held_locked = false;
    gate.release_status.store(true, .release);
    // Both were ended rather than waited on, and the server stops at once.
    try testing.expectError(error.Closed, busy.next());
    const t2 = try sys.tryAwakeNs();
    stopped = true;
    s.stop();
    try testing.expect(elapsedMs(t2) < 2000);
}

test "a callback port whose open is read after its close is not bound" {
    var u: Unclosed = undefined;
    try u.start();
    defer u.end();
    const port = try freeLoopbackPort();
    // The engine gave the open up and closed the port; its first word was still on the way.
    u.ports.close(7);
    try testing.expectError(error.Closed, u.open(7, port));
    try testing.expect(!u.ports.isOpen(7));
    // Nor is one that was bound and closed, however many came since.
    try u.open(8, port);
    u.ports.close(8);
    for (100..400) |id| u.ports.close(id);
    try testing.expectError(error.Closed, u.open(8, port));
    // The next sign-in has a number of its own.
    try u.open(9, port);
    try u.signIn(9, port);
}

test "a callback port opened after the ports closed is refused, and holds nothing" {
    const dir = try daemon.lock.TestDir.make();
    defer removeTree(dir.path());
    var server: serve.Server = undefined;
    var ports: signin_mod.Ports = undefined;
    var callback_buf: sys.PathBuf = undefined;
    try ports.init(gpa, &server, try sys.pathZ(&callback_buf, "{s}/callback.sock", .{dir.path()}));
    ports.closeAll();
    const port = try freeLoopbackPort();
    var link_buf: [256]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2Fcallback&state=abc", .{port});
    try testing.expectError(error.Closed, ports.open(3, link));
    try testing.expect(!ports.isOpen(3));
    // The port was never bound: another program may take it.
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    defer sys.close(fd);
    var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    try testing.expectEqual(@as(c_int, 0), c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
}

/// Reads `fd` until `buf` is full or its peer ended, and returns how much. Each part is waited for
/// with `poll`: on macOS a `read` that goes to sleep as its peer ends the writing side of a Unix
/// socket may not be woken, and sleeps to the socket's own time limit, or for ever.
pub fn recvToEnd(fd: sys.Fd, buf: []u8) !usize {
    var n: usize = 0;
    while (n < buf.len) {
        if (!try io.socket.pollReadable(fd, 10_000)) return error.Timeout;
        const got = (try io.socket.recvSome(fd, buf[n..])) orelse continue;
        if (got == 0) break;
        n += got;
    }
    return n;
}

/// A callback in the middle of its exchange: the browser asked, and the guest was sent the request
/// and says nothing yet.
const Exchange = struct {
    dir: daemon.lock.TestDir,
    server: serve.Server,
    ports: signin_mod.Ports,
    listen: sys.Fd,
    browser: sys.Fd,
    guest: sys.Fd,

    fn start(e: *Exchange) !void {
        e.dir = try daemon.lock.TestDir.make();
        errdefer removeTree(e.dir.path());
        e.server = .{ .gpa = gpa, .listener = undefined, .target = undefined, .uid = sys.geteuid() };
        var b: sys.PathBuf = undefined;
        const callback = try sys.pathZ(&b, "{s}/callback.sock", .{e.dir.path()});
        e.listen = try io.socket.listen(callback);
        errdefer sys.close(e.listen);
        try e.ports.init(gpa, &e.server, callback);
        errdefer e.ports.closeAll();
        const port = try freeLoopbackPort();
        var link: [256]u8 = undefined;
        try e.ports.open(3, try std.fmt.bufPrint(&link, "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2Fcallback&state=abc", .{port}));
        e.browser = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        errdefer sys.close(e.browser);
        io.socket.setTimeouts(e.browser, 5000);
        var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        try testing.expectEqual(@as(c_int, 0), c.connect(e.browser, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
        var request: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&request, "GET /callback?code=1&state=abc HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
        try io.socket.sendAll(e.browser, text);
        try testing.expect(try io.socket.pollReadable(e.listen, 5000));
        e.guest = (try io.socket.acceptNext(e.listen)) orelse return error.TestUnexpectedResult;
        errdefer sys.close(e.guest);
        io.socket.setTimeouts(e.guest, 5000);
        var got: [512]u8 = undefined;
        const n = try recvToEnd(e.guest, &got);
        try testing.expectEqualStrings("SILC", got[0..4]);
        try testing.expectEqual(port, std.mem.readInt(u16, got[4..6], .big));
        try testing.expectEqualStrings(text, got[6..n]);
    }

    fn end(e: *Exchange) void {
        e.ports.closeAll();
        sys.close(e.guest);
        sys.close(e.browser);
        sys.close(e.listen);
        removeTree(e.dir.path());
    }
};

/// The sign-ins of one computer whose engine closes no port, as one from before that does.
const Unclosed = struct {
    dir: daemon.lock.TestDir,
    server: serve.Server,
    ports: signin_mod.Ports,
    listen: sys.Fd,

    fn start(u: *Unclosed) !void {
        u.dir = try daemon.lock.TestDir.make();
        errdefer removeTree(u.dir.path());
        u.server = .{ .gpa = gpa, .listener = undefined, .target = undefined, .uid = sys.geteuid() };
        var b: sys.PathBuf = undefined;
        const callback = try sys.pathZ(&b, "{s}/callback.sock", .{u.dir.path()});
        u.listen = try io.socket.listen(callback);
        errdefer sys.close(u.listen);
        try u.ports.init(gpa, &u.server, callback);
    }

    fn end(u: *Unclosed) void {
        u.ports.closeAll();
        sys.close(u.listen);
        removeTree(u.dir.path());
    }

    fn open(u: *Unclosed, id: u64, port: u16) !void {
        var link: [256]u8 = undefined;
        try u.ports.open(id, try std.fmt.bufPrint(&link, "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2Fcallback&state=s{d}", .{ port, id }));
    }

    /// The browser comes back for sign-in `id` on `port`, the program answers, and the page is read.
    fn signIn(u: *Unclosed, id: u64, port: u16) !void {
        const browser = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        defer sys.close(browser);
        io.socket.setTimeouts(browser, 5000);
        var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        try testing.expectEqual(@as(c_int, 0), c.connect(browser, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
        var request: [256]u8 = undefined;
        try io.socket.sendAll(browser, try std.fmt.bufPrint(&request, "GET /callback?code=1&state=s{d} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ id, port }));
        try testing.expect(try io.socket.pollReadable(u.listen, 5000));
        const guest = (try io.socket.acceptNext(u.listen)) orelse return error.TestUnexpectedResult;
        {
            defer sys.close(guest);
            var got: [512]u8 = undefined;
            _ = try recvToEnd(guest, &got);
            try io.socket.sendAll(guest, "HTTP/1.1 200 OK\r\n\r\n");
        }
        var page: [2048]u8 = undefined;
        const n = try recvToEnd(browser, &page);
        try testing.expectEqualStrings(signin.answer.received_page, page[0..n]);
    }

    fn done(u: *Unclosed, id: u64) !void {
        const start_ns = try sys.tryAwakeNs();
        while (elapsedMs(start_ns) < 5000) {
            u.ports.mutex.lock();
            const is_done = for (u.ports.slots) |slot| {
                if (slot) |s| if (s.id == id) break s.finished.load(.acquire);
            } else false;
            u.ports.mutex.unlock();
            if (is_done) return;
            sleepUs(500);
        }
        return error.Timeout;
    }
};

test "a sign-in takes the place of one that is done and not closed, and never of one that waits for its browser" {
    var u: Unclosed = undefined;
    try u.start();
    defer u.end();
    // On one port of the Mac, again and again.
    const port = try freeLoopbackPort();
    for (1..signin_mod.ports_max + 3) |id| {
        try u.open(id, port);
        // Another sign-in on it while this one waits is refused, and takes nothing from it.
        try testing.expectError(error.OpenFailed, u.open(100, port));
        try u.signIn(id, port);
        try u.done(id);
    }
    // On a port each, one done among those that wait: the next one takes that one's place, and the
    // one after it finds none.
    const last = signin_mod.ports_max + 2;
    var waiting: [signin_mod.ports_max]u16 = undefined;
    for (&waiting, 0..) |*w, i| {
        w.* = try freeLoopbackPort();
        try u.open(200 + i, w.*);
        try testing.expectEqual(i + 1 < signin_mod.ports_max, u.ports.isOpen(last));
    }
    try testing.expectError(error.Full, u.open(300, try freeLoopbackPort()));
    for (waiting, 0..) |w, i| try u.signIn(200 + i, w);
}

test "a callback port closes at once while the computer has not answered" {
    var e: Exchange = undefined;
    try e.start();
    defer e.end();
    const start = try sys.tryAwakeNs();
    e.ports.close(3);
    try testing.expect(elapsedMs(start) < 2000);
    var page: [2048]u8 = undefined;
    const n = try recvToEnd(e.browser, &page);
    try testing.expectEqualStrings(signin.answer.unclear_page, page[0..n]);
}

test "a program that answers and keeps its connection is a sign-in that arrived" {
    var e: Exchange = undefined;
    try e.start();
    defer e.end();
    try io.socket.sendAll(e.guest, "HTTP/1.1 200 OK\r\nConnection: keep-alive\r\n\r\n<script>");
    var page: [2048]u8 = undefined;
    const n = try recvToEnd(e.browser, &page);
    try testing.expectEqualStrings(signin.answer.received_page, page[0..n]);
    const start = try sys.tryAwakeNs();
    e.ports.close(3);
    try testing.expect(elapsedMs(start) < 2000);
}

fn caseAuthorityServedOnCaSock(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    // The guest connects out to read it: libkrun connects to the helper's socket.
    try testing.expect(std.mem.endsWith(u8, fake.portPath(2203) orelse return error.TestUnexpectedResult, "-ca"));
    try testing.expect(!(fake.portListens(2203) orelse return error.TestUnexpectedResult));

    var pb: sys.PathBuf = undefined;
    const pem_path = try sys.pathZ(&pb, "{s}/authority.pem", .{w.dir()});
    try testing.expectError(error.NotFound, sys.stat(pem_path));

    var sb: sys.PathBuf = undefined;
    const sock = try w.socketAt(&sb, .ca);
    var first_buf: [8192]u8 = undefined;
    const first_conn = try io.socket.connect(sock);
    const n = try recvToEnd(first_conn, &first_buf);
    sys.close(first_conn);
    const pem = first_buf[0..n];
    try testing.expect(std.mem.startsWith(u8, pem, "-----BEGIN CERTIFICATE-----\n"));
    try testing.expect(std.mem.endsWith(u8, pem, "-----END CERTIFICATE-----\n"));
    try testing.expect(std.mem.indexOf(u8, pem, "PRIVATE") == null);
    // Its base64 is the authority's certificate, and only it.
    const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
    const body = pem["-----BEGIN CERTIFICATE-----\n".len .. pem.len - "-----END CERTIFICATE-----\n".len];
    var joined: [8192]u8 = undefined;
    var jn: usize = 0;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        try testing.expect(line.len <= 64);
        @memcpy(joined[jn..][0..line.len], line);
        jn += line.len;
    }
    var der: [8192]u8 = undefined;
    const der_len = try std.base64.standard.Decoder.calcSizeForSlice(joined[0..jn]);
    try std.base64.standard.Decoder.decode(der[0..der_len], joined[0..jn]);
    try testing.expectEqualSlices(u8, shared.authority.cert, der[0..der_len]);
    const seed_fd = try sys.open(try sys.pathZ(&pb, "{s}/authority.seed", .{w.dir()}), .read);
    var seed: [32]u8 = undefined;
    try testing.expectEqual(@as(usize, 32), try sys.readFull(seed_fd, &seed));
    sys.close(seed_fd);
    try testing.expect(std.mem.indexOf(u8, pem, &seed) == null);

    // Each connection gets the whole text, then its end, with nothing sent first.
    for (0..2) |_| {
        const conn = try io.socket.connect(sock);
        defer sys.close(conn);
        var got: [8192]u8 = undefined;
        const m = try recvToEnd(conn, &got);
        try testing.expectEqualStrings(pem, got[0..m]);
    }
    try run.stop();
    // The socket is gone with the helper.
    try testing.expectError(error.NotFound, sys.stat(sock));
}

test "the matcher's opinions are kept in the computer's folder, outside the record, and a helper with no engine runs" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    var pb: sys.PathBuf = undefined;
    const opinions = try sys.pathZ(&pb, "{s}/opinions.jsonl", .{w.dir()});
    const info = try sys.stat(opinions);
    try testing.expect(!info.sharedWithOthers());
    try testing.expect(std.mem.startsWith(u8, opinions, w.data()));
    try testing.expect(std.mem.indexOf(u8, opinions[w.data().len..], "/record/") == null);
    // No engine listens on record.sock: the link waits, and keeps what it is given.
    const link = run.r.link orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 0), link.connects);
    var rb: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&rb, "{s}/record", .{w.data()})));
    try run.stop();
}

fn caseLinkDelayedSender(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const mon = try monitor(run.r);
    defer closeClient(mon);
    var b: sys.PathBuf = undefined;
    const links = try w.socketAt(&b, .signin);
    const link = "https://example.com/late";
    {
        var frame: [signin.browser.frame_max]u8 = undefined;
        const fd = try io.socket.connect(links);
        defer sys.close(fd);
        // The guest's BROWSER connects, then takes a moment to write its frame.
        sys.sleepMs(20);
        try io.socket.sendAll(fd, try signin.browser.encode(&frame, link));
    }
    switch (try mon.next()) {
        .link_requested => |l| try testing.expectEqualStrings(link, l.url),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u64, 0), run.r.links.refused);
    try run.stop();
}

fn caseCaDelayedReader(slot: usize) !void {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    var sb: sys.PathBuf = undefined;
    const fd = try io.socket.connect(try w.socketAt(&sb, .ca));
    defer sys.close(fd);
    sys.sleepMs(20);
    var got: [8192]u8 = undefined;
    const n = try recvToEnd(fd, &got);
    const pem = run.r.net.authority_pem orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(pem, got[0..n]);
    try run.stop();
}

fn caseSigninFrameTimeout(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    var opts = options(&w, 1);
    opts.links_frame_timeout_ms = 500;
    try run.startSlot(slot, &w, opts);
    defer run.end();
    var b: sys.PathBuf = undefined;
    const links = try w.socketAt(&b, .signin);
    // A byte, then another before each read's time would run out: cut once the frame's time
    // in all has passed (a reset-on-byte bug would push completion past 300 + 500 = 800 ms).
    {
        const fd = try io.socket.connect(links);
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        const start = try sys.tryAwakeNs();
        try io.socket.sendAll(fd, "S");
        sys.sleepMs(300);
        try io.socket.sendAll(fd, "I");
        var one: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try recvToEnd(fd, &one));
        const took = (try sys.tryAwakeNs()) - start;
        try testing.expect(took < 750 * std.time.ns_per_ms);
        try testing.expectEqual(@as(u64, 1), run.r.links.timed_out);
    }
    // A byte and nothing more: the links stop at once all the same (far below the 500 ms timeout).
    const fd = try io.socket.connect(links);
    defer sys.close(fd);
    try io.socket.sendAll(fd, "S");
    sys.sleepMs(15);
    const start = try sys.tryAwakeNs();
    run.r.links.stop();
    run.r.links_running = false;
    try testing.expect((try sys.tryAwakeNs()) - start < 250 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u64, 0), run.r.links.sent);
    try run.stop();
}

/// Whether `fd`'s peer has closed its end, within `ms`: a hang-up on its writing side, what
/// libkrun's write filter sees, which a peer's shutdown of its own writing side alone does not
/// give. Room to write ends a poll at once, so the poll is asked again until `ms` passed.
fn hungUp(fd: sys.Fd, ms: u32) !bool {
    var waited_us: u64 = 0;
    var step_us: u64 = 250;
    const limit_us: u64 = @as(u64, ms) * 1000;
    while (true) {
        var fds = [_]io.socket.PollFd{.{ .fd = fd, .events = io.socket.poll_out, .revents = 0 }};
        _ = try io.socket.pollMany(&fds, 0);
        if (fds[0].revents & io.socket.poll_hup != 0) return true;
        if (waited_us >= limit_us) return false;
        waited_us += backoffUs(&step_us, 5_000);
    }
}

fn caServed(r: *managed.Runner) u64 {
    return r.net.ca.served.load(.acquire);
}

fn caseCaSockHalfClose(slot: usize) !void {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const pem = run.r.net.authority_pem orelse return error.TestUnexpectedResult;
    var sb: sys.PathBuf = undefined;
    const sock = try w.socketAt(&sb, .ca);
    {
        const fd = try io.socket.connect(sock);
        defer sys.close(fd);
        var got: [8192]u8 = undefined;
        const n = try recvToEnd(fd, &got);
        try testing.expectEqualStrings(pem, got[0..n]);
        // libkrun reads a full close as a hang-up on its write filter and drops the proxy; a
        // reader that has the text and its end still sees no hang-up while it holds the socket.
        try testing.expect(!try hungUp(fd, 30));
        try testing.expectEqual(@as(u64, 0), caServed(run.r));
    }
    // Once the reader closes, the connection counts as served and the next one is served at once.
    var waited_us: u64 = 0;
    var step_us: u64 = 250;
    while (caServed(run.r) == 0 and waited_us < 1_000_000) waited_us += backoffUs(&step_us, 5_000);
    try testing.expectEqual(@as(u64, 1), caServed(run.r));
    const start = try sys.tryAwakeNs();
    const fd = try io.socket.connect(sock);
    defer sys.close(fd);
    var got: [8192]u8 = undefined;
    const n = try recvToEnd(fd, &got);
    try testing.expectEqualStrings(pem, got[0..n]);
    try testing.expect((try sys.tryAwakeNs()) - start < 250 * std.time.ns_per_ms);
    try run.stop();
}

fn caseCaSockTimeout(slot: usize) !void {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    var opts = options(&w, 1);
    opts.ca_send_timeout_ms = 500;
    try run.startSlot(slot, &w, opts);
    defer run.end();
    var sb: sys.PathBuf = undefined;
    const sock = try w.socketAt(&sb, .ca);
    {
        const start = try sys.tryAwakeNs();
        const fd = try io.socket.connect(sock);
        defer sys.close(fd);
        var got: [8192]u8 = undefined;
        _ = try recvToEnd(fd, &got);
        try testing.expect(!try hungUp(fd, 50));
        // Bounded from the connection, then the helper closes it.
        try testing.expect(try hungUp(fd, 2000));
        const took = (try sys.tryAwakeNs()) - start;
        try testing.expect(took >= 400 * std.time.ns_per_ms and took < 1500 * std.time.ns_per_ms);
        try testing.expectEqual(@as(u64, 1), caServed(run.r));
    }
    // A reader that holds the socket open: the stop does not wait for the 500 ms send timeout.
    const fd = try io.socket.connect(sock);
    defer sys.close(fd);
    var got: [8192]u8 = undefined;
    _ = try recvToEnd(fd, &got);
    const start = try sys.tryAwakeNs();
    run.r.net.ca.stop();
    run.r.net.ca_running = false;
    try testing.expect((try sys.tryAwakeNs()) - start < 250 * std.time.ns_per_ms);
    try run.stop();
}

test "a fork of a running computer is scrubbed of every login token a fork of a stopped one is" {
    // The engine's driver scrubs a stopped computer's fork with the same list.
    for ([_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "sk-ant-", "xoxb-", "xoxp-", "ya29." }) |prefix| {
        var found = false;
        for (managed.login_token_prefixes) |p| found = found or std.mem.eql(u8, p, prefix);
        try testing.expect(found);
    }
}

/// Report rings as the guest's kernel lays them out at boot, `n` slots each, and the records the
/// test writes in them as the kernel commits them (`vm/kernel/patches`).
const Rings = struct {
    buf: []align(8) u8,
    n: u32,
    seq: [2]u32 = .{ 0, 0 },
    /// The records the next one says the kernel dropped before it.
    drops: u32 = 0,
    /// The pages mapped for it, as libkrun maps the guest's memory: private, and whole pages of their
    /// own.
    mapped: []align(std.heap.page_size_min) u8,
    unmapped: bool = false,

    fn make(n: u32) !Rings {
        const ring_drain = daemon.ring_drain;
        const len = ring_drain.data_off_min + 2 * @as(usize, n) * ring_drain.rec_size;
        const mapped_len = std.mem.alignForward(usize, len, std.heap.pageSize());
        const raw = c.mmap(null, mapped_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (raw == c.MAP_FAILED) return error.OutOfMemory;
        const mapped: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(raw));
        const buf: []align(8) u8 = mapped[0..len];
        @memset(buf, 0);
        std.mem.writeInt(u64, buf[0..8], ring_drain.magic, .little);
        std.mem.writeInt(u32, buf[8..12], ring_drain.version, .little);
        std.mem.writeInt(u32, buf[12..16], ring_drain.rec_size, .little);
        std.mem.writeInt(u32, buf[16..20], ring_drain.rings, .little);
        std.mem.writeInt(u64, buf[56..64], ring_drain.data_off_min, .little);
        std.mem.writeInt(u64, buf[64..72], ring_drain.data_off_min + @as(u64, n) * ring_drain.rec_size, .little);
        std.mem.writeInt(u64, buf[72..80], n, .little);
        std.mem.writeInt(u64, buf[80..88], n, .little);
        return .{ .buf = buf, .n = n, .mapped = mapped[0..mapped_len] };
    }

    /// Unmaps the rings' pages, as libkrun does when its loop ends.
    fn unmap(self: *Rings) void {
        if (self.unmapped) return;
        _ = c.munmap(self.mapped.ptr, self.mapped.len);
        self.unmapped = true;
    }

    fn free(self: *Rings) void {
        self.unmap();
    }

    /// A write of file `ino` on device `dev` in transaction `tid`, on the file ring, committed.
    fn write(self: *Rings, ino: u64, dev: u32, tid: u32) void {
        self.put(.write, ino, 1, tid, dev);
    }

    /// The SYN of a connection to `ip`:`port`, with its initial sequence number.
    fn syn(self: *Rings, ip: [4]u8, port: u16, isn: u32) void {
        self.put(.tcp_syn, @as(u64, std.mem.readInt(u32, &ip, .little)) << 32, 40000 | @as(u32, port) << 16, isn, 0);
    }

    fn put(self: *Rings, kind: daemon.ring_drain.Kind, ino: u64, gen: u32, tid: u32, dev: u32) void {
        const ring_drain = daemon.ring_drain;
        const ring = 1;
        const seq = self.seq[ring];
        var rec: [ring_drain.rec_size]u8 = @splat(0);
        std.mem.writeInt(u64, rec[0..8], @as(u64, seq) + 1, .little);
        std.mem.writeInt(u16, rec[8..10], @backingInt(kind), .little);
        std.mem.writeInt(u32, rec[12..16], self.drops, .little);
        std.mem.writeInt(u32, rec[28..32], 1, .little);
        std.mem.writeInt(u64, rec[32..40], ino, .little);
        std.mem.writeInt(u32, rec[40..44], gen, .little);
        std.mem.writeInt(u32, rec[44..48], tid, .little);
        std.mem.writeInt(u32, rec[48..52], dev, .little);
        const data = std.mem.readInt(u64, self.buf[56 + 8 * ring ..][0..8], .little);
        const off: usize = @intCast(data + (seq % self.n) * ring_drain.rec_size);
        @memcpy(self.buf[off..][0..ring_drain.rec_size], &rec);
        self.seq[ring] = seq + 1;
        const head = ring_drain.ring_ctl_off + ring * ring_drain.ring_ctl_size + ring_drain.head_off;
        std.mem.writeInt(u64, self.buf[head..][0..8], self.seq[ring], .little);
    }
};

fn caseDiskCommitOpinionsRunning(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    fake.ring = rings.buf;
    defer fake.ring = null;
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    // The observer reads a file changed in transaction 1, which no kernel report accounts for.
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    var f: matcher.types.FileFact = .{ .op = .change, .file = .{ .dev = managed.root_devs[0], .ino = 20, .gen = 1 } };
    f.ranges[0] = .{ .start = 40, .len = 1 };
    f.range_count = 1;
    obs.sink.emit(obs.sink.ctx, .{ .fact = .{ .commit = 1, .fact = f, .checksum_unchecked = false } });
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    // The rings are drained every 20 ms: the opinion is written while the computer runs.
    var pb: sys.PathBuf = undefined;
    const path = try sys.pathZ(&pb, "{s}/opinions.jsonl", .{w.dir()});
    var waited_us: u64 = 0;
    var step_us: u64 = 250;
    while ((try sys.stat(path)).size == 0 and waited_us < 2_000_000) waited_us += backoffUs(&step_us, 5_000);
    const fd = try sys.open(path, .read);
    defer sys.close(fd);
    var text: [4096]u8 = undefined;
    const n = try sys.readFull(fd, &text);
    try testing.expect(std.mem.indexOf(u8, text[0..n], "\"classifier\":\"matcher\"") != null);
    try testing.expect(std.mem.indexOf(u8, text[0..n], "\"fact_index\":0") != null);
    try run.stop();
}

fn caseDiskCommitBeforeStop(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    var f: matcher.types.FileFact = .{ .op = .change, .file = .{ .dev = managed.root_devs[0], .ino = 21, .gen = 1 } };
    f.ranges[0] = .{ .start = 41, .len = 1 };
    f.range_count = 1;
    // A machine with no rings: nothing drains while it runs, so the fact waits in the bridge
    // until the stop.
    obs.sink.emit(obs.sink.ctx, .{ .fact = .{ .commit = 1, .fact = f, .checksum_unchecked = false } });
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    try run.stop();
    var pb: sys.PathBuf = undefined;
    const fd = try sys.open(try sys.pathZ(&pb, "{s}/opinions.jsonl", .{w.dir()}), .read);
    defer sys.close(fd);
    var text: [4096]u8 = undefined;
    const n = try sys.readFull(fd, &text);
    try testing.expect(std.mem.indexOf(u8, text[0..n], "\"fact_index\":0") != null);
}

/// A fact of the disk source: file `ino` changed in transaction `commit`.
fn changed(ino: u64, commit: u32) storage.observer.Event {
    var f: matcher.types.FileFact = .{ .op = .change, .file = .{ .dev = managed.root_devs[0], .ino = ino, .gen = 1 } };
    f.ranges[0] = .{ .start = 40, .len = 1 };
    f.range_count = 1;
    return .{ .fact = .{ .commit = commit, .fact = f, .checksum_unchecked = false } };
}

/// The lines the opinions of facts name, one after the other.
const FactLines = struct {
    rest: []const u8,

    fn next(it: *FactLines) ?u64 {
        const key = "\"fact_line\":";
        const at = std.mem.indexOf(u8, it.rest, key) orelse return null;
        it.rest = it.rest[at + key.len ..];
        const end = std.mem.indexOfScalar(u8, it.rest, ',') orelse return null;
        return std.fmt.parseInt(u64, it.rest[0..end], 10) catch null;
    }
};

fn opinionsText(w: *const World, out: []u8) ![]const u8 {
    var pb: sys.PathBuf = undefined;
    const fd = try sys.open(try sys.pathZ(&pb, "{s}/opinions.jsonl", .{w.dir()}), .read);
    defer sys.close(fd);
    return out[0..try sys.readFull(fd, out)];
}

fn caseDiskCommitDrainsRings(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    // Freed after the runner is torn down.
    var rings = try Rings.make(64);
    defer rings.free();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    // Rings no loop of the helper drains: what reaches the matcher is what the commit drains.
    // libkrun ends the process when the guest powers off, so nothing after the last commit
    // runs.
    rings.write(22, managed.root_devs[0], 1);
    run.r.region = rings.buf;
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    obs.sink.emit(obs.sink.ctx, changed(22, 1));
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 1), m.nextReport());
    var text: [4096]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try opinionsText(&w, &text), "\"fact_index\":0") != null);
    try run.stop();
}

/// An opinion says which line of the record it is about: a report's by its line among Ravine's
/// kernel's, a fact's by its line and whose line that is, since the disk tap and the boundary each
/// number their own.
fn caseOpinionsNameTheirLines(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    // Two reports: lines 2 and 3 of the kernel's, after the mark of where the disk is. The second's
    // file is on the disk.
    rings.write(40, 0x99, 1);
    rings.write(41, managed.root_devs[0], 1);
    run.r.region = rings.buf;
    const hook = run.r.net.lines orelse return error.TestUnexpectedResult;
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    // The disk tap's line 2 and the boundary's, each after its own mark.
    hook.line_fn(hook.ctx, "{\"t\":10,\"computer\":\"0000000000000001\",\"kind\":\"connection\",\"id\":1,\"host\":\"example.com\",\"address\":\"93.184.216.34:443\",\"way\":\"passed\",\"ech\":false,\"sent\":10,\"received\":20}\n");
    obs.sink.emit(obs.sink.ctx, .{ .fact = .{ .commit = 1, .fact = .{ .op = .write, .file = .{ .dev = managed.root_devs[0], .ino = 41, .gen = 1 } }, .checksum_unchecked = false } });
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    const link = run.r.link orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 4), link.snapshot(.kernel_ring).next_n);
    var text: [4096]u8 = undefined;
    const said = try opinionsText(&w, &text);
    var matched: usize = 0;
    var it = std.mem.splitScalar(u8, said, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"report_n\"") == null) continue;
        const of_second = std.mem.indexOf(u8, line, "\"report_n\":3,") != null;
        try testing.expect(of_second or std.mem.indexOf(u8, line, "\"report_n\":2,") != null);
        const is_matched = std.mem.indexOf(u8, line, "\"opinion\":\"matched\"") != null;
        try testing.expectEqual(of_second, is_matched);
        if (is_matched) matched += 1;
    }
    try testing.expectEqual(@as(usize, 1), matched);
    try testing.expect(std.mem.indexOf(u8, said, "\"fact_line\":2,\"fact_source\":\"boundary\"") != null);
    try testing.expect(std.mem.indexOf(u8, said, "\"fact_line\":2,\"fact_source\":\"disk_tap\"") != null);
    try run.stop();
}

/// A connection's line is held against the reports made before it, those still in the ring too;
/// one that names no key is held against none.
fn caseConnectionReadsItsReport(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    rings.syn(.{ 93, 184, 216, 34 }, 443, 77);
    // A limited computer asks for a placeholder, and Ravine reaches the host elsewhere.
    rings.syn(.{ 198, 18, 0, 5 }, 443, 78);
    run.r.region = rings.buf;
    const hook = run.r.net.lines orelse return error.TestUnexpectedResult;
    const start = "{\"t\":10,\"computer\":\"0000000000000001\",\"kind\":\"connection\",\"id\":";
    const rest = ",\"host\":\"example.com\",\"address\":\"93.184.216.34:443\",\"way\":\"passed\",\"ech\":false,\"sent\":10,\"received\":20";
    hook.line_fn(hook.ctx, start ++ "1" ++ rest ++ ",\"isn\":77}\n");
    hook.line_fn(hook.ctx, start ++ "2" ++ rest ++ "}\n");
    hook.line_fn(hook.ctx, start ++ "3" ++ rest ++ ",\"asked\":\"198.18.0.5:443\",\"sport\":50000,\"isn\":78}\n");
    hook.line_fn(hook.ctx, start ++ "4" ++ rest ++ ",\"sport\":50000,\"isn\":78}\n");
    // As the record does once it let its lock go.
    const after = hook.after_fn orelse return error.TestUnexpectedResult;
    after(hook.ctx);
    var text: [4096]u8 = undefined;
    const said = try opinionsText(&w, &text);
    // The process that made it is of no run, which only its report says.
    try testing.expect(std.mem.indexOf(u8, said, "\"fact_index\":0,\"fact_line\":2,\"fact_source\":\"boundary\",\"opinion\":{\"unattributed\":\"no_run\"}") != null);
    try testing.expect(std.mem.indexOf(u8, said, "\"fact_index\":1,\"fact_line\":3,\"fact_source\":\"boundary\",\"opinion\":{\"unattributed\":\"no_key\"}") != null);
    // Held against the address asked for: the one reached is no report's.
    for ([_][]const u8{ "no_run", "no_report" }, 2..) |why, i| {
        var buf: [160]u8 = undefined;
        const want = try std.fmt.bufPrint(&buf, "\"fact_index\":{d},\"fact_line\":{d},\"fact_source\":\"boundary\",\"opinion\":{{\"unattributed\":\"{s}\"}}", .{ i, i + 2, why });
        try testing.expect(std.mem.indexOf(u8, said, want) != null);
    }
    try run.stop();
}

/// A report lost before a checkpoint puts in doubt the connection that began before it, and not one
/// that began after it.
fn caseConnectionAfterCheckpoint(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
    const before = shared.next_id.fetchAdd(1, .monotonic);
    rings.drops = 1;
    rings.write(61, 0x99, 1);
    run.r.bridge_mutex.lock();
    run.r.region = rings.buf;
    run.r.bridge_mutex.unlock();
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
    const hook = run.r.net.lines orelse return error.TestUnexpectedResult;
    for ([_]u64{ before, shared.next_id.fetchAdd(1, .monotonic) }) |id| {
        var buf: [256]u8 = undefined;
        hook.line_fn(hook.ctx, try std.fmt.bufPrint(&buf, "{{\"t\":10,\"computer\":\"0000000000000001\",\"kind\":\"connection\",\"id\":{d},\"host\":\"example.com\",\"address\":\"93.184.216.34:443\",\"way\":\"passed\",\"ech\":false,\"sent\":10,\"received\":20,\"isn\":{d}}}\n", .{ id, 70 + id }));
    }
    // As the record does once it let its lock go.
    const after = hook.after_fn orelse return error.TestUnexpectedResult;
    after(hook.ctx);
    var text: [4096]u8 = undefined;
    const said = try opinionsText(&w, &text);
    // The marks of where the disk is, at the start and at the checkpoint, took the first two lines.
    for ([_][]const u8{ "gap", "no_report" }, 0..) |why, i| {
        var buf: [160]u8 = undefined;
        const want = try std.fmt.bufPrint(&buf, "\"fact_index\":{d},\"fact_line\":{d},\"fact_source\":\"boundary\",\"opinion\":{{\"unattributed\":\"{s}\"}}", .{ i, i + 3, why });
        try testing.expect(std.mem.indexOf(u8, said, want) != null);
    }
    try run.stop();
}

/// Data written in place after the last commit, which none follows, still has its opinion once the
/// computer stopped.
fn caseLastWriteInPlace(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    obs.sink.emit(obs.sink.ctx, .{ .fact = .{ .commit = 0, .fact = .{ .op = .write, .file = .{ .dev = managed.root_devs[0], .ino = 50, .gen = 1 } }, .checksum_unchecked = false } });
    try run.stop();
    var text: [4096]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try opinionsText(&w, &text), "\"fact_line\":2,") != null);
}

/// A transaction under way as a checkpoint is taken holds acts made before it: a report lost
/// before the checkpoint could be of one of them.
fn caseLossBeforeCheckpoint(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    // A flood: three reports are lost, one of them of file 60's change.
    rings.drops = 3;
    rings.write(61, 0x99, 1);
    run.r.bridge_mutex.lock();
    run.r.region = rings.buf;
    run.r.bridge_mutex.unlock();
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
    var f: matcher.types.FileFact = .{ .op = .change, .file = .{ .dev = managed.root_devs[0], .ino = 60, .gen = 1 } };
    f.what.mtime = true;
    // The transaction it is in was committing, or the one after it was running.
    obs.sink.emit(obs.sink.ctx, .{ .fact = .{ .commit = 2, .fact = f, .checksum_unchecked = false } });
    obs.sink.emit(obs.sink.ctx, .{ .commit = 2 });
    obs.sink.emit(obs.sink.ctx, .{ .fact = .{ .commit = 3, .fact = f, .checksum_unchecked = false } });
    obs.sink.emit(obs.sink.ctx, .{ .commit = 3 });
    // One begun after the checkpoint is held against the reports after it.
    obs.sink.emit(obs.sink.ctx, .{ .fact = .{ .commit = 4, .fact = f, .checksum_unchecked = false } });
    obs.sink.emit(obs.sink.ctx, .{ .commit = 4 });
    var text: [4096]u8 = undefined;
    const said = try opinionsText(&w, &text);
    // The marks of where the disk is, at the start and at the checkpoint, took the first two lines.
    for ([_][]const u8{ "gap", "gap", "no_report" }, 0..) |why, i| {
        var buf: [160]u8 = undefined;
        const want = try std.fmt.bufPrint(&buf, "\"fact_index\":{d},\"fact_line\":{d},\"fact_source\":\"disk_tap\",\"opinion\":{{\"unattributed\":\"{s}\"}}", .{ i, i + 3, why });
        try testing.expect(std.mem.indexOf(u8, said, want) != null);
    }
    try run.stop();
}

/// A vCPU stopped by a pause in the middle of a report writes the rest once the computer runs again:
/// the report is waited for, however long the pause.
fn caseReportHalfWrittenAtPause(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    fake.ring = rings.buf;
    defer fake.ring = null;
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    try expectOk(try ask(run.r, .pause));
    // Reserved, and its commit word not written: the loop of the rings finds it so again and again.
    const word: *u64 = @ptrCast(@alignCast(rings.buf[daemon.ring_drain.data_off_min + 64 * daemon.ring_drain.rec_size ..].ptr));
    {
        run.r.bridge_mutex.lock();
        defer run.r.bridge_mutex.unlock();
        rings.write(70, managed.root_devs[0], 1);
        @atomicStore(u64, word, 0, .release);
    }
    const Seen = struct {
        fn probes(r: *managed.Runner) u64 {
            r.bridge_mutex.lock();
            defer r.bridge_mutex.unlock();
            return if (r.reader) |*x| x.stats.probes else 0;
        }

        fn reports(r: *managed.Runner) u64 {
            r.bridge_mutex.lock();
            defer r.bridge_mutex.unlock();
            return if (r.matcher) |m| m.nextReport() else 0;
        }
    };
    // Each pass looks at one slot of each ring.
    const from = Seen.probes(run.r);
    for (0..2000) |_| {
        if (Seen.probes(run.r) >= from + 2 * 2 * daemon.ring_drain.stall_drains_max) break;
        sys.sleepMs(5);
    } else return error.TestUnexpectedResult;
    try expectOk(try ask(run.r, .@"resume"));
    @atomicStore(u64, word, 1, .release);
    for (0..2000) |_| {
        if (Seen.reports(run.r) == 1) break;
        sys.sleepMs(5);
    } else return error.TestUnexpectedResult;
    run.r.bridge_mutex.lock();
    const passed_over = if (run.r.reader) |*x| x.stats.evicted else null;
    run.r.bridge_mutex.unlock();
    try testing.expectEqual(@as(?u64, 0), passed_over);
    try run.stop();
}

fn caseBurstOfRingRecords(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    // Freed after the runner is torn down.
    var rings = try Rings.make(2048);
    defer rings.free();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    for (0..1500) |i| rings.write(100 + i, managed.root_devs[0], 1);
    run.r.region = rings.buf;
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 1500), m.nextReport());
    try run.stop();
}

fn caseMachineEndedNoRing(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    fake.ring = rings.buf;
    defer fake.ring = null;
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    try testing.expect(run.r.region != null);
    try run.stopMachine();
    // libkrun frees the guest's memory, the rings in it, as its loop returns: on macOS the helper
    // reads its own mapping of them, elsewhere none.
    run.r.bridge_mutex.lock();
    const held = run.r.region != null;
    run.r.bridge_mutex.unlock();
    try testing.expectEqual(ring_map.owned, held);
    // A commit then is still decided and written, with no ring read.
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    obs.sink.emit(obs.sink.ctx, changed(23, 1));
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    try run.finish();
    var text: [4096]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try opinionsText(&w, &text), "\"fact_index\":0") != null);
}

test "the guest's last reports are read though libkrun unmaps the rings as its loop ends" {
    if (!ring_map.owned) return;
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    Fake.ring = rings.buf;
    Fake.unmap_on_run = &rings;
    Fake.last_reports = 5;
    defer {
        Fake.ring = null;
        Fake.unmap_on_run = null;
        Fake.last_reports = 0;
    }
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    try run.stopMachine();
    // The rings' loop goes on reading them, from the helper's own mapping.
    var waited_us: u64 = 0;
    var step_us: u64 = 250;
    const got = while (true) {
        run.r.bridge_mutex.lock();
        const n = run.r.matcher.?.nextReport();
        run.r.bridge_mutex.unlock();
        if (n == 5 or waited_us >= 2_000_000) break n;
        waited_us += backoffUs(&step_us, 5_000);
    };
    try testing.expectEqual(@as(u64, 5), got);
    try run.finish();
}

test "B2: env.sock exposes placeholder env vars on vsock 2204 without leaking secret values" {
    var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();

    try testing.expect(std.mem.endsWith(u8, Fake.portPath(2204).?, "-env"));
    try testing.expect(!Fake.portListens(2204).?);

    var sb: sys.PathBuf = undefined;
    const sock = try w.socketAt(&sb, .env);

    // Empty before any secret is attached.
    {
        const fd = try io.socket.connect(sock);
        defer sys.close(fd);
        var buf: [256]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try recvToEnd(fd, &buf));
    }

    try expectOk(try ask(run.r, .{ .attach_secret = .{
        .id = 5,
        .name = "anthropic",
        .value = "sk-ant-top-secret-value-12345",
        .placeholder = "ravine-secret-0000000000000005",
        .env_var = "ANTHROPIC_API_KEY",
        .hosts = &.{"api.anthropic.com"},
        .epoch = 2,
    } }));

    {
        const fd = try io.socket.connect(sock);
        defer sys.close(fd);
        var buf: [512]u8 = undefined;
        const n = try recvToEnd(fd, &buf);
        try testing.expectEqualStrings("ANTHROPIC_API_KEY=ravine-secret-0000000000000005\n", buf[0..n]);
        try testing.expect(std.mem.indexOf(u8, buf[0..n], "sk-ant-top-secret") == null);
    }

    // B6: rotating an attached secret overwrites its slot in place with a single env update.
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .name = "anthropic-v2", .value = "sk-ant-rotated-999", .placeholder = "ravine-secret-0000000000000005", .env_var = "ANTHROPIC_KEY_V2", .hosts = &.{"api.anthropic.com"}, .epoch = 3 } }));
    try testing.expectEqual(@as(usize, 1), run.r.attached.secret_count);
    try testing.expectEqual(@as(u64, 5), run.r.secrets[0].id);
    {
        const fd = try io.socket.connect(sock);
        defer sys.close(fd);
        var buf: [512]u8 = undefined;
        const n = try recvToEnd(fd, &buf);
        try testing.expectEqualStrings("ANTHROPIC_KEY_V2=ravine-secret-0000000000000005\n", buf[0..n]);
    }

    // Detaching clears the placeholder from env.sock.
    try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 5, .epoch = 4 } }));
    {
        const fd = try io.socket.connect(sock);
        defer sys.close(fd);
        var buf: [256]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try recvToEnd(fd, &buf));
    }
    try run.stop();
}

fn caseB10ForkUsesForkId(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();

    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));

    var dest_buf: sys.PathBuf = undefined;
    const dest = try sys.pathZ(&dest_buf, "{s}/computers/c-000000000000002a", .{w.data()});
    try sys.mkdirPrivate(dest);

    try expectOk(try ask(run.r, .{ .fork = .{ .target_id = 1, .fork_id = 42, .dest_dir = dest } }));

    var disk_buf: sys.PathBuf = undefined;
    const disk = try sys.pathZ(&disk_buf, "{s}/{s}", .{ dest, storage.chain.disk_name });
    _ = try sys.stat(disk);
    try run.stop();
}

fn caseB20fPauseOnFault(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();

    const mon = try monitor(run.r);
    defer closeClient(mon);

    run.r.hook.fault(false);
    run.r.pauseOnFault();
    switch (try mon.next()) {
        .paused_by_fault => {},
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(daemon.control.Phase.paused, run.r.phase);
    try run.stop();
}

/// What the network of a computer was as its machine went on, by the slot of its stand-in.
const AtResume = struct {
    var runner: [max_fake_slots]?*managed.Runner = @splat(null);
    var is_off: [max_fake_slots]bool = @splat(false);
    var is_told: [max_fake_slots]bool = @splat(false);

    fn look(slot: usize) void {
        // Whoever has the machine go on holds the runner's lock.
        const r = runner[slot] orelse return;
        is_off[slot] = isOff(r);
        is_told[slot] = fakeOf(slot).shutdown_asked.load(.acquire);
    }

    fn isOff(r: *managed.Runner) bool {
        const shared = r.net.shared orelse return false;
        return shared.policies.current.cfg.mode == boundaryMode(.closed) and !r.net.gvproxyRunning();
    }
};

/// A stop of a paused computer has it go on with its network off, so that it hears that it is to
/// shut down and writes its files out, whether you paused it or a full disk did.
fn caseStopOfPausedComputer(slot: usize) !void {
    const fake = fakeOf(slot);
    for ([_]enum { asked, fault }{ .asked, .fault }) |why| {
        var w = try World.make(1, .{ .epoch = 1, .mode = .open });
        defer w.remove();
        var run: Running = undefined;
        try run.startGvproxyIn(slot, &w, 1);
        defer run.end();
        switch (why) {
            .asked => try expectOk(try ask(run.r, .pause)),
            .fault => copyFailed(run.r),
        }
        try testing.expectEqual(control.Phase.paused, (try status(run.r)).phase);
        AtResume.runner[slot] = run.r;
        AtResume.is_off[slot] = false;
        fake.on_resume = AtResume.look;
        // The machine does not take the first ask: the network stays off all the same, tick after tick.
        fake.shutdown_fails = true;
        try expectErr(.failed, try ask(run.r, .stop));
        try testing.expectEqual(@as(u32, 1), fake.resumes.load(.acquire));
        try testing.expect(AtResume.is_off[slot]);
        try testing.expect(!AtResume.is_told[slot]);
        try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
        sys.sleepMs(100);
        {
            run.r.mutex.lock();
            defer run.r.mutex.unlock();
            try testing.expect(AtResume.isOff(run.r));
        }
        // Nothing asked of it now opens it again.
        _ = try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .open } });
        sys.sleepMs(50);
        {
            run.r.mutex.lock();
            defer run.r.mutex.unlock();
            try testing.expect(AtResume.isOff(run.r));
        }
        fake.shutdown_fails = false;
        try run.stop();
        try testing.expectEqual(@as(u32, 1), fake.resumes.load(.acquire));
    }
}

/// A computer that runs keeps its network until it is off: its programs may still have to say
/// something as they end.
fn caseStopOfRunningComputer(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .open });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    fake.shutdown_fails = true;
    try expectErr(.failed, try ask(run.r, .stop));
    const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
    try testing.expectEqual(boundaryMode(.open), shared.policies.current.cfg.mode);
    try testing.expectEqual(@as(u32, 0), fake.resumes.load(.acquire));
    fake.shutdown_fails = false;
    try run.stop();
}

/// The record of a computer whose power was cut says so at its next start, once.
fn casePowerCutIsRecorded(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    try sys.writeFileAtomic(w.dir(), storage.chain.power_cut, "");
    for ([_]bool{ true, false }, 1..) |was_cut, generation| {
        try w.setLease(generation, .{ .epoch = 1, .mode = .closed });
        var run: Running = undefined;
        try run.startIn(slot, &w, generation);
        defer run.end();
        const link = run.r.link orelse return error.TestUnexpectedResult;
        const tap = link.snapshot(.disk_tap);
        const said = std.mem.count(u8, tap.bytes[0..@intCast(tap.byte_hi)], "\"reason\":\"power_cut\"");
        try testing.expectEqual(@as(usize, @intFromBool(was_cut)), said);
        var pb: sys.PathBuf = undefined;
        try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&pb, "{s}/{s}", .{ w.dir(), storage.chain.power_cut })));
        try run.stop();
    }
}

fn caseResumeAfterFault(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    // A copy failed: the store takes no change until the computer goes on.
    run.r.hook.fault(false);
    run.r.mutex.lock();
    run.r.pauseOnFault();
    run.r.mutex.unlock();
    try testing.expectEqual(control.Phase.paused, (try status(run.r)).phase);
    // The guest writes the moment it runs again.
    fake.write_on_resume = 301;
    try expectOk(try ask(run.r, .@"resume"));
    try (fake.resume_write orelse return error.TestUnexpectedResult);
    try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
    try run.stop();
}

fn expectFault(r: *managed.Runner, want: []const u8) !void {
    const cl = try client(r);
    defer closeClient(cl);
    try cl.send(.status_why);
    switch (try cl.next()) {
        .status => |s| try testing.expectEqualStrings(want, s.fault),
        else => return error.TestUnexpectedResult,
    }
}

/// `status_why` says why a computer is paused for as long as it is paused for a disk fault, and for
/// nothing else. `status` never does.
/// Asks `status` as any engine does, and compares the line that comes back.
fn expectStatusLine(r: *managed.Runner, want: []const u8) !void {
    const cl = try client(r);
    defer closeClient(cl);
    try io.socket.sendAll(cl.fd, "{\"status\":{}}\n");
    var line: [512]u8 = undefined;
    var n: usize = 0;
    while (n == 0 or line[n - 1] != '\n') {
        const got = (try io.socket.recvSome(cl.fd, line[n..])) orelse return error.TestUnexpectedResult;
        if (got == 0) return error.TestUnexpectedResult;
        n += got;
    }
    try testing.expectEqualStrings(want, line[0..n]);
}

fn caseStatusSaysWhy(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const hook = &run.r.hook;
    try expectFault(run.r, "");
    try expectOk(try ask(run.r, .pause));
    try expectFault(run.r, "");
    try expectOk(try ask(run.r, .@"resume"));
    for ([_]bool{ true, false, true }) |full| {
        {
            run.r.mutex.lock();
            defer run.r.mutex.unlock();
            // Met, and the machine not paused for it yet: it is as running as `status` says.
            hook.fault(full);
            try testing.expectEqual(control.Phase.booted, run.r.phase);
            try testing.expectEqualStrings("", run.r.pausedFor());
            run.r.pauseOnFault();
        }
        // Every byte an engine from before this reads: its reader takes no name it does not know.
        try expectStatusLine(run.r, "{\"status\":{\"generation\":1,\"phase\":\"paused\",\"policy_epoch\":1}}\n");
        try expectFault(run.r, if (full) "no_space" else "failed");
        try expectOk(try ask(run.r, .@"resume"));
        try expectFault(run.r, "");
    }
    try run.stop();
}

/// A copy that failed: the store takes no change, and the helper has the computer to pause.
fn copyFailed(r: *managed.Runner) void {
    r.hook.fault(false);
    r.mutex.lock();
    r.pauseOnFault();
    r.mutex.unlock();
}

fn caseResumeRefusedAfterFault(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    copyFailed(run.r);
    // As on macOS, where a failure that does not say otherwise is one before any vCPU was asked.
    run.r.opts.resume_failure_is_refusal = true;
    // Withdrawn, or refused, whether or not the disk's worker still had a change of the guest's to
    // make: libkrun does not stop it with the vCPUs.
    for ([_][:0]const u8{ "timed out and withdrawn before the VM started the request", "resume: the event loop stopped while carrying it out" }) |says| {
        for ([_]?u64{ null, 301 }) |queued| {
            fake.resume_says = says;
            fake.write_on_resume = queued;
            try expectErr(.failed, try ask(run.r, .@"resume"));
            try testing.expectEqual(control.Phase.paused, (try status(run.r)).phase);
            try testing.expect(run.r.hook.pausedByFault());
        }
    }
    fake.resume_says = null;
    try expectOk(try ask(run.r, .@"resume"));
    try (fake.resume_write orelse return error.TestUnexpectedResult);
    try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
    try testing.expect(!run.r.hook.pausedByFault());
    try run.stop();
}

/// The lines one scenario's helper wrote in its log.
const Said = struct {
    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    fn say(line: []const u8) void {
        len = @min(line.len, buf.len);
        @memcpy(buf[0..len], line[0..len]);
    }
};

fn caseResumeLateAfterFault(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    var opts = options(&w, 1);
    opts.say = Said.say;
    try run.startSlot(slot, &w, opts);
    defer run.end();
    copyFailed(run.r);
    // Some vCPUs run, and the others as each answers.
    fake.resume_says = "resume: vcpu 1 did not resume within 1s; the VM runs again as each vCPU asked to resume answers";
    fake.write_on_resume = 301;
    // It is done, and the log has what took so long.
    Said.len = 0;
    try expectOk(try ask(run.r, .@"resume"));
    try testing.expect(std.mem.indexOf(u8, Said.buf[0..Said.len], "vcpu 1 did not resume within 1s") != null);
    try testing.expect(std.mem.indexOf(u8, Said.buf[0..Said.len], " ms ") != null);
    try (fake.resume_write orelse return error.TestUnexpectedResult);
    // It runs, and the helper says so: a fault from here on pauses it again.
    try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
    try testing.expect(!run.r.hook.pausedByFault() and !run.r.reached.paused.load(.acquire));
    try expectOk(try ask(run.r, .@"resume"));
    copyFailed(run.r);
    try testing.expectEqual(control.Phase.paused, (try status(run.r)).phase);
    try run.stop();
}

fn caseResumeFailedNobodyKnows(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    var opts = options(&w, 1);
    // As on Linux, where libkrun says the same of a resume no vCPU heard and of one that came late.
    opts.resume_failure_is_refusal = false;
    try run.startSlot(slot, &w, opts);
    defer run.end();
    copyFailed(run.r);
    fake.resume_says = "resume: vcpu response: Timeout";
    fake.write_on_resume = 301;
    try expectErr(.failed, try ask(run.r, .@"resume"));
    // The guest may run: what it writes lands, and a new fault pauses it.
    try (fake.resume_write orelse return error.TestUnexpectedResult);
    try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
    // It may not: a resume asked for again is asked of libkrun again, never answered from what the
    // helper supposes.
    const asked = fake.resumes.load(.acquire);
    try expectErr(.failed, try ask(run.r, .@"resume"));
    try testing.expectEqual(asked + 1, fake.resumes.load(.acquire));
    // One that surely runs none puts the pause back; the computer was not paused by a fault now.
    fake.resume_says = "timed out and withdrawn before the VM started the request";
    fake.write_on_resume = null;
    try expectErr(.failed, try ask(run.r, .@"resume"));
    try testing.expectEqual(control.Phase.paused, (try status(run.r)).phase);
    try testing.expect(run.r.reached.paused.load(.acquire) and !run.r.hook.pausedByFault());
    // Once done, it is known.
    fake.resume_says = null;
    try expectOk(try ask(run.r, .@"resume"));
    const known = fake.resumes.load(.acquire);
    try expectOk(try ask(run.r, .@"resume"));
    try testing.expectEqual(known, fake.resumes.load(.acquire));
    // A pause of a computer nobody knows of leaves it paused, for sure.
    fake.resume_says = "resume: vcpu response: Timeout";
    try expectOk(try ask(run.r, .pause));
    try expectErr(.failed, try ask(run.r, .@"resume"));
    try expectOk(try ask(run.r, .pause));
    try testing.expectEqual(control.Phase.paused, (try status(run.r)).phase);
    try run.stop();
}

fn caseFaultWhilePausedIsTold(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const mon = try monitor(run.r);
    defer closeClient(mon);
    try expectOk(try ask(run.r, .pause));
    const link = run.r.link orelse return error.TestUnexpectedResult;
    const line = link.snapshot(.disk_tap).next_n;
    // A change the guest had asked for before the pause fails after it.
    copyFailed(run.r);
    switch (try mon.next()) {
        .paused_by_fault => {},
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(line + 1, link.snapshot(.disk_tap).next_n);
    // Told once, however many of the helper's ticks see it.
    run.r.mutex.lock();
    run.r.pauseOnFault();
    run.r.mutex.unlock();
    try testing.expectEqual(line + 1, link.snapshot(.disk_tap).next_n);
    try run.stop();
}

/// The number of the disk tap's line kept that holds `needle`, counted from its first line.
fn tapLine(link: *managed_record.Link, needle: []const u8) !u64 {
    link.mutex.lock();
    defer link.mutex.unlock();
    const s = &link.streams[1];
    for (0..s.len) |i| {
        const e = s.entries[(s.head + i) % s.entries.len];
        if (std.mem.indexOf(u8, s.bytes[@intCast(e.off % s.bytes.len)..][0..e.len], needle) != null) return e.n;
    }
    return error.TestUnexpectedResult;
}

fn caseFactLineAmongMarks(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    const link = run.r.link orelse return error.TestUnexpectedResult;
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    // The mark of the start before the first fact, that of a checkpoint between two, and a gap of
    // the helper's own before the last.
    obs.sink.emit(obs.sink.ctx, changed(24, 1));
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
    obs.sink.emit(obs.sink.ctx, changed(25, 2));
    obs.sink.emit(obs.sink.ctx, .{ .commit = 2 });
    link.storageFault();
    obs.sink.emit(obs.sink.ctx, changed(26, 3));
    obs.sink.emit(obs.sink.ctx, .{ .commit = 3 });
    try testing.expectEqual(@as(u64, 3), m.nextFact());
    // The matcher let go of each once its opinion was written, which names its line.
    var text: [4096]u8 = undefined;
    const said = try opinionsText(&w, &text);
    for ([_][]const u8{ "\"ino\":24", "\"ino\":25", "\"ino\":26" }, [_]u64{ 2, 4, 6 }, 0..) |needle, line, i| {
        try testing.expectEqual(line, try tapLine(link, needle));
        var buf: [80]u8 = undefined;
        const want = try std.fmt.bufPrint(&buf, "\"fact_index\":{d},\"fact_line\":{d},\"fact_source\":\"disk_tap\"", .{ i, line });
        try testing.expect(std.mem.indexOf(u8, said, want) != null);
    }
    try run.stop();
}

fn caseFaultPauseEndsHolds(slot: usize) !void {
    const hold = @import("boundary").hold;
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const holds = &(run.r.net.shared orelse return error.TestUnexpectedResult).holds;
    var held: hold.Waiter = .{ .fp = .ofConnection("api.example.com", 443) };
    switch (try holds.admit(&held, .hold)) {
        .parked => {},
        .go, .refuse => return error.TestUnexpectedResult,
    }
    run.r.hook.fault(false);
    run.r.mutex.lock();
    run.r.pauseOnFault();
    run.r.mutex.unlock();
    const still_held = holds.parked(&held);
    if (still_held) holds.endAll();
    try testing.expect(!still_held);
    try run.stop();
}

/// Your yes for a held request, while a disk fault pauses the computer that sent it.
const AnswerInPause = struct {
    const hold = @import("boundary").hold;
    var runner: [max_fake_slots]?*managed.Runner = @splat(null);
    var reply: [max_fake_slots]?anyerror!void = @splat(null);

    fn say(slot: usize) void {
        reply[slot] = give(runner[slot] orelse return);
    }

    fn give(r: *managed.Runner) !void {
        const key = hold.Fingerprint.ofConnection("api.example.com", 443).key;
        var hex: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&hex, "{x}", .{key});
        try expectOk(try ask(r, .{ .answer = .{ .fingerprint = text, .line = 1, .answer = .allow_once, .rule_version = 1 } }));
    }
};

fn caseAnswerDuringFaultPause(slot: usize) !void {
    const hold = AnswerInPause.hold;
    var policy = try limited(1, &.{"example.com"});
    policy.ask_unlisted = true;
    var w = try World.make(1, policy);
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    const holds = &(run.r.net.shared orelse return error.TestUnexpectedResult).holds;
    var held: hold.Waiter = .{ .fp = .ofConnection("api.example.com", 443) };
    switch (try holds.admit(&held, .hold)) {
        .parked => {},
        .go, .refuse => return error.TestUnexpectedResult,
    }
    // The vCPUs are paused, the runner's lock is held, and the held requests have not ended yet.
    AnswerInPause.runner[slot] = run.r;
    AnswerInPause.reply[slot] = null;
    fakeOf(slot).on_pause = AnswerInPause.say;
    copyFailed(run.r);
    try (AnswerInPause.reply[slot] orelse return error.TestUnexpectedResult);
    // The answer let the request go; the pause's end of the holds came after it and changed
    // nothing, and no yes is kept for another request.
    const yes = switch (held.outcome orelse return error.TestUnexpectedResult) {
        .go => |y| y orelse return error.TestUnexpectedResult,
        .refuse => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(usize, 0), holds.counts().late);
    try testing.expect(try holds.spend(yes));
    try testing.expect(!try holds.spend(yes));
    try run.stop();
}

fn caseCheckpointPastMatcherMoments(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    // Every moment the matcher keeps is taken, as after that many checkpoints of one run.
    run.r.bridge_mutex.lock();
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    @memset(&m.counts.moments, .{ .count = m.count(), .kernel = 0, .kernel_at_line = 0, .commit = 0, .boundary = 0 });
    m.counts.moment_len = matcher.types.limits.moments;
    run.r.bridge_mutex.unlock();
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
    // Its delta is in the computer's folder.
    var fb: [storage.io.name_max]u8 = undefined;
    var pb: sys.PathBuf = undefined;
    _ = try sys.stat(try sys.pathZ(&pb, "{s}/{s}", .{ w.dir(), storage.chain.data_name(&fb, 1) }));
    run.r.bridge_mutex.lock();
    m.counts.moment_len = 0;
    run.r.bridge_mutex.unlock();
    try run.stop();
}

fn caseBoundaryLogLastCount(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    // A burst over the file's budget, no time after it, and then the computer's stop.
    const Clock = struct {
        fn stopped() u64 {
            return 1;
        }
    };
    const out = &run.r.net.record;
    _ = c.pthread_mutex_lock(&out.mutex);
    out.clock = Clock.stopped;
    out.budget = .{ .bytes = 0, .lines = 0, .bytes_ns = 1, .lines_ns = 1 };
    _ = c.pthread_mutex_unlock(&out.mutex);
    for (0..3) |_| out.write("\"kind\":\"lookup\"", .{});
    // Then calls that are written whatever the budget holds, past what one file does.
    out.file_max = 2048;
    for (0..40) |n| try testing.expect(out.put("\"kind\":\"service-call\",\"call\":{d}", .{n}));
    var older_buf: sys.PathBuf = undefined;
    _ = try sys.stat(try sys.pathZ(&older_buf, "{s}/boundary.log.1", .{w.dir()}));
    try run.stop();
    try expectRegistered(w.data(), computer_id);
    var pb: sys.PathBuf = undefined;
    const text = try sys.readFileAlloc(gpa, try sys.pathZ(&pb, "{s}/boundary.log", .{w.dir()}), 1 << 20);
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"why\":\"over-budget\",\"lines\":3,") != null);
}

fn caseConsoleLastLine(slot: usize) !void {
    const fake = fakeOf(slot);
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    var opts = options(&w, 1);
    opts.pty = true;
    try run.startSlot(slot, &w, opts);
    defer run.end();
    try sys.writeAll(fake.console_out, "a whole line\nlast words");
    try run.stop();
    var pb: sys.PathBuf = undefined;
    const fd = try sys.open(try sys.pathZ(&pb, "{s}/console.log", .{w.dir()}), .read);
    defer sys.close(fd);
    var text: [4096]u8 = undefined;
    const got = text[0..try sys.readFull(fd, &text)];
    try testing.expect(std.mem.indexOf(u8, got, "a whole line") != null);
    try testing.expect(std.mem.indexOf(u8, got, "[missing newline] last words\n") != null);
}

fn caseFactLineAfterFaultGap(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    // The disk tap's first line is the mark of where the disk is, and its second the pause's own
    // gap: the observer gave neither.
    run.r.hook.fault(false);
    run.r.pauseOnFault();
    const link = run.r.link orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 3), link.snapshot(.disk_tap).next_n);
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    obs.sink.emit(obs.sink.ctx, changed(24, 1));
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 1), m.nextFact());
    var text: [4096]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try opinionsText(&w, &text), "\"fact_line\":3,") != null);
    try run.stop();
}

/// A run that reads none of its disk says so once before any checkpoint, after the mark of the start.
fn expectDiskUnread(run: *Running) !void {
    try testing.expect(run.r.obs == null);
    const link = run.r.link orelse return error.TestUnexpectedResult;
    const tap = link.snapshot(.disk_tap);
    try testing.expectEqual(@as(u64, 3), tap.next_n);
    try testing.expect(std.mem.indexOf(u8, tap.bytes[0..@intCast(tap.byte_hi)], "\"reason\":\"journal\"") != null);
    try testing.expectEqual(@as(u64, 1), run.r.bridge.stats.disk_gaps);
    // The matcher takes no report of a file for one that the disk bore out or not.
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    try testing.expect(m.counts.diskGapUpTo(run.r.bridge.count, 1));
}

fn caseDiskNobodyCanReadIsOneGap(slot: usize) !void {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var pb: sys.PathBuf = undefined;
    {
        // A guest's root wiped the superblock before the last power-off.
        const fd = try sys.open(try sys.pathZ(&pb, "{s}/{s}", .{ w.dir(), storage.chain.disk_name }), .write_existing);
        defer sys.close(fd);
        const nothing: [storage.ext4.block_size]u8 = @splat(0);
        try sys.pwriteAll(fd, &nothing, 0);
    }
    var run: Running = undefined;
    try run.startIn(slot, &w, 1);
    defer run.end();
    try expectDiskUnread(&run);
    // Whatever the guest writes meanwhile, nobody follows.
    try expectPlace(&w, "nobody\n");
    try run.stop();
}

fn expectPlace(w: *const World, want: []const u8) !void {
    var pb: sys.PathBuf = undefined;
    const kept = try sys.readFileAlloc(gpa, try sys.pathZ(&pb, "{s}/{s}", .{ w.dir(), storage.chain.journal_place }), 4096);
    defer gpa.free(kept);
    try testing.expectEqualStrings(want, kept);
}

/// The next start of a computer whose log waits says a gap only when root moved the journal meanwhile:
/// nobody followed what is written back then. Once it was, the starts after say none.
fn caseJournalMovedBetweenStarts(slot: usize) !void {
    const image = storage.image;
    const bs = storage.ext4.block_size;
    const fake = fakeOf(slot);
    for ([_]bool{ false, true }) |moved| {
        var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
        defer w.remove();
        {
            var run: Running = undefined;
            try run.startIn(slot, &w, 1);
            defer run.end();
            try run.stop();
        }
        // The blocks themselves, and no number made of them.
        const at_first = std.fmt.comptimePrint("{d}+{d} since 0\n", .{ image.journal_block, image.journal_blocks });
        try expectPlace(&w, at_first);
        const disk = try gpa.alloc(u8, disk_blocks * bs);
        defer gpa.free(disk);
        try image.format(disk, true);
        const base: u64 = if (moved) 100 else image.journal_block;
        if (moved) try image.placeJournal(disk, true, base, image.journal_blocks, image.journal_blocks);
        var touched: std.ArrayList(u64) = .empty;
        defer touched.deinit(gpa);
        var j: image.Journal = .{ .base = base };
        try j.commit(disk, disk, &.{image.inodeBlock(20)}, &touched, gpa);
        var pb: sys.PathBuf = undefined;
        {
            const fd = try sys.open(try sys.pathZ(&pb, "{s}/{s}", .{ w.dir(), storage.chain.disk_name }), .write_existing);
            defer sys.close(fd);
            try sys.pwriteAll(fd, disk, 0);
        }
        // The first of these starts ends before its kernel wrote the log back; the second writes it back, and
        // leaves one of its own.
        for (2..5) |generation| {
            try w.setLease(generation, .{ .epoch = 1, .mode = .closed });
            var run: Running = undefined;
            try run.startIn(slot, &w, generation);
            defer run.end();
            const link = run.r.link orelse return error.TestUnexpectedResult;
            const tap = link.snapshot(.disk_tap);
            const said = std.mem.indexOf(u8, tap.bytes[0..@intCast(tap.byte_hi)], "\"reason\":\"journal\"") != null;
            try testing.expectEqual(moved and generation < 4, said);
            try testing.expect(run.r.obs != null);
            if (generation == 3) {
                const js = disk[@intCast(base * bs)..][0..bs];
                std.mem.writeInt(u32, js[0x18..0x1C], j.seq, .big);
                std.mem.writeInt(u32, js[0x1C..0x20], j.head, .big);
                image.sealJournal(js);
                try fake.guestWrite(base * bs, js);
            }
            try expectPlace(&w, if (!moved) at_first else if (generation == 2) "nobody\n" else "100+16 since 0\n");
            try run.stop();
        }
    }
}

test "managed helper scenarios run concurrently across isolated fake machines" {
    const CaseFn = *const fn (usize) anyerror!void;
    const cases = [_]CaseFn{
        caseGvproxyEndsByItself,
        caseSigninFrameTimeout,
        caseCaSockTimeout,
        caseWideningRollbackFails,
        caseMonitorStalledOrBusy,
        caseLifelinesFreshEachRestart,
        caseGvproxyStaysDownLingering,
        caseCallbackPortAndContract,
        caseCaSockHalfClose,
        caseCheckpointAndFork,
        caseMomentOfEverySource,
        caseUnreadDiskIsSaid,
        caseUnreadRingsAreSaid,
        caseLinkDelayedSender,
        caseCaDelayedReader,
        caseB10ForkUsesForkId,
        caseLifelineEngineAtLaunch,
        caseManagedHelperBootsAndStops,
        caseApplyAtSameEpoch,
        caseReadHostWideningRollback,
        caseForkTokenCmdline,
        caseConnectSshAndRefusesOthers,
        caseSecretAttachDetachWipe,
        caseBurstOfRingRecords,
        caseReportHalfWrittenAtPause,
        caseOpinionsNameTheirLines,
        caseConnectionReadsItsReport,
        caseLastWriteInPlace,
        caseLossBeforeCheckpoint,
        caseConnectionAfterCheckpoint,
        caseAuthorityServedOnCaSock,
        caseDetachBoundaryFailed,
        casePolicyTimedOutRetry,
        caseAttachTimedOutDetach,
        caseB20fPauseOnFault,
        caseFactLineAfterFaultGap,
        caseDiskNobodyCanReadIsOneGap,
        caseJournalMovedBetweenStarts,
        caseStopOfPausedComputer,
        caseStopOfRunningComputer,
        casePowerCutIsRecorded,
        caseResumeAfterFault,
        caseStatusSaysWhy,
        caseResumeRefusedAfterFault,
        caseResumeLateAfterFault,
        caseResumeFailedNobodyKnows,
        caseFaultWhilePausedIsTold,
        caseFaultPauseEndsHolds,
        caseAnswerDuringFaultPause,
        caseCheckpointPastMatcherMoments,
        caseConsoleLastLine,
        caseBoundaryLogLastCount,
        caseFactLineAmongMarks,
        caseNewSecretValueRefused,
        casePauseAndResume,
        caseDiskCommitOpinionsRunning,
        caseStopShutdownFailsPlainFallback,
        caseLinkReachesMonitors,
        caseDiskCommitBeforeStop,
        caseDiskCommitDrainsRings,
        caseMachineEndedNoRing,
    };
    const cpus = std.Thread.getCpuCount() catch 4;
    const n_workers = @min(max_fake_slots, @min(cases.len, @max(cpus, @as(usize, 1))));
    var next_case: std.atomic.Value(usize) = .init(0);
    var stop_workers: std.atomic.Value(bool) = .init(false);
    const Worker = struct {
        slot: usize,
        next: *std.atomic.Value(usize),
        stop: *std.atomic.Value(bool),
        failed_case: ?usize = null,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                const idx = self.next.fetchAdd(1, .monotonic);
                if (idx >= cases.len) return;
                cases[idx](self.slot) catch |e| {
                    self.failed_case = idx;
                    self.err = e;
                    self.stop.store(true, .release);
                    return;
                };
            }
        }
    };
    var workers: [max_fake_slots]Worker = undefined;
    var threads: [max_fake_slots]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        stop_workers.store(true, .release);
        for (threads[0..spawned]) |*t| t.join();
    }
    for (0..n_workers) |i| {
        workers[i] = .{ .slot = i, .next = &next_case, .stop = &stop_workers };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        spawned += 1;
    }
    for (threads[0..spawned]) |*t| t.join();
    spawned = 0;
    for (workers[0..n_workers]) |w| {
        if (w.err) |e| {
            std.debug.print("runner_test parallel case {?d} failed: {s}\n", .{ w.failed_case, @errorName(e) });
            return e;
        }
    }
    // Runs after `caseCallbackPortAndContract` so `freeLoopbackPort()` cannot race
    // `contract_probe`'s random loopback ports in 40000..59999.
    try caseForwardGenFence(0);
}

test "B15: register_launch and boundary connection facts feed Matcher and persist opinions" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();

    try expectOk(try ask(run.r, .{ .register_launch = .{ .run = 7, .name = "claude", .token = "tok-run-7" } }));
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 1), m.procs.launch_len);
    try testing.expectEqual(@as(u32, 7), m.procs.launches[0].run);

    // Feed a boundary connection line through the real LineHook into Matcher.connection.
    const hook = run.r.net.lines orelse return error.TestUnexpectedResult;
    hook.line_fn(hook.ctx, "{\"t\":10,\"computer\":\"0000000000000001\",\"kind\":\"connection\",\"id\":1,\"host\":\"example.com\",\"address\":\"93.184.216.34:443\",\"way\":\"passed\",\"ech\":false,\"sent\":10,\"received\":20}\n");
    // As the record does once it let its lock go.
    const after = hook.after_fn orelse return error.TestUnexpectedResult;
    after(hook.ctx);
    try testing.expectEqual(@as(u64, 1), m.nextFact());
    switch (m.facts[0].body) {
        .connection => |conn| {
            try testing.expectEqual(@as(u16, 443), conn.flow.dport);
            try testing.expectEqual(@as(u64, 1), conn.boundary_n);
        },
        .file, .left_out => return error.TestUnexpectedResult,
    }
    try run.stop();
}

test "a file the disk came with is said by its path from the guest's first write" {
    const image = storage.image;
    const bs = storage.ext4.block_size;
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    // The base disk holds /home/ravine/f1.
    const disk = try gpa.alloc(u8, disk_blocks * bs);
    defer gpa.free(disk);
    try image.format(disk, true);
    try image.makeDir(disk, 12, 26, image.root_ino, image.root_block, "home");
    try image.makeDir(disk, 13, 27, 12, 26, "ravine");
    try image.makeFile(disk, 14, 28, 27, "f1", "one");
    var db: sys.PathBuf = undefined;
    {
        const fd = try sys.open(try sys.pathZ(&db, "{s}/disk.raw", .{w.dir()}), .write_existing);
        defer sys.close(fd);
        try sys.pwriteAll(fd, disk, 0);
    }
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    // f1 is written again: its inode alone changes.
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    image.writeInode(logical, 14, 0x8180, 4, 1, 28, 1, 1);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{image.inodeBlock(14)}, &touched, gpa);
    for (touched.items) |b| try Fake.guestWrite(b * bs, disk[@intCast(b * bs)..][0..bs]);
    const l = run.r.link orelse return error.TestUnexpectedResult;
    l.mutex.lock();
    const said = std.mem.indexOf(u8, l.fields_buf, "\"path\":\"/home/ravine/f1\"") != null;
    l.mutex.unlock();
    try testing.expect(said);
    try run.stop();
}

/// A command sent on a connection of its own and not answered yet.
fn send(r: *managed.Runner, cmd: control.Command) !*control.Client {
    const cl = try client(r);
    errdefer closeClient(cl);
    try cl.send(cmd);
    return cl;
}

/// Waits, 10 s at most, until `n` calls of the control threads wait for the write hook or hold it.
fn awaitHookCallers(r: *managed.Runner, n: u32) !void {
    for (0..2000) |_| {
        if (r.hook.callers.load(.acquire) == n) return;
        sys.sleepMs(5);
    }
    return error.TestUnexpectedResult;
}

test "a change of the guest's that keeps the disk hook's lock holds up no command but a checkpoint" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const hosts = [_][]const u8{"example.com"};
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &hosts, .value = "value-five-0123456789" } }));
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 6, .hosts = &hosts, .value = "value-six-0123456789" } }));
    {
        // As a discard of the whole disk keeps it, while each block is copied.
        run.r.hook.mutex.lock();
        defer run.r.hook.mutex.unlock();
        const checkpoint = try send(run.r, .{ .checkpoint = .{ .id = 1 } });
        defer closeClient(checkpoint);
        try awaitHookCallers(run.r, 1);
        // The tick looks at the store every 10 ms meanwhile.
        try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
        try expectOk(try ask(run.r, .{ .register_launch = .{ .run = 1, .name = "agent", .token = "0123456789abcdef" } }));
        try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .closed } }));
        try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 5, .epoch = 3 } }));
        try expectOk(try ask(run.r, .{ .wipe_secret = .{ .id = 6 } }));
        try testing.expect(!run.r.vault.holds(5) and !run.r.vault.holds(6));
        try expectOk(try ask(run.r, .pause));
        try testing.expectEqual(control.Phase.paused, (try status(run.r)).phase);
        try expectOk(try ask(run.r, .@"resume"));
        try expectOk(try ask(run.r, .stop));
    }
    try run.stop();
}

/// `cmd` as the helper gets to it once the engine closed the connection it came on.
fn carryOutLate(r: *managed.Runner, cmd: control.Command) !control.Reply {
    var pair: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer sys.close(pair[0]);
    sys.close(pair[1]);
    var conn: serve.Conn = .{ .server = &r.server, .fd = pair[0] };
    const t = r.server.target;
    return t.command_fn(t.ctx, &conn, &cmd);
}

test "a command the engine gave up on is not carried out after a newer one, and one that takes away still is" {
    const hosts = [_][]const u8{"example.com"};
    var w = try World.make(1, try limited(1, &hosts));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const value = "value-five-0123456789";
    const attach: control.Command = .{ .attach_secret = .{ .id = 5, .epoch = 7, .hosts = &hosts, .value = value } };
    // A secret detached is not attached again by the attach given up before.
    try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 5, .epoch = 8 } }));
    _ = try carryOutLate(run.r, attach);
    try testing.expect(!run.r.vault.holds(5));
    // One attached again is not taken by the detach given up before, and is by a newer one.
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .epoch = 9, .hosts = &hosts, .value = value } }));
    // Nor by one that takes back an attach of the same number, which another engine asked for again.
    for ([_]u64{ 8, 9 }) |epoch| _ = try carryOutLate(run.r, .{ .detach_secret = .{ .id = 5, .epoch = epoch } });
    try testing.expect(run.r.vault.holds(5));
    _ = try carryOutLate(run.r, .{ .detach_secret = .{ .id = 5, .epoch = 10 } });
    try testing.expect(!run.r.vault.holds(5));
    // A secret deleted has no newer attach.
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 6, .epoch = 11, .hosts = &hosts, .value = value } }));
    _ = try carryOutLate(run.r, .{ .wipe_secret = .{ .id = 6 } });
    try testing.expect(!run.r.vault.holds(6));
    // A computer paused does not run again, and one resumed is not paused again.
    try expectOk(try ask(run.r, .pause));
    _ = try carryOutLate(run.r, .@"resume");
    try testing.expectEqual(control.Phase.paused, (try status(run.r)).phase);
    try expectOk(try ask(run.r, .@"resume"));
    _ = try carryOutLate(run.r, .pause);
    try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
    // A policy that widens stays given up; one that narrows is applied.
    _ = try carryOutLate(run.r, .{ .apply_policy = .{ .epoch = 12, .mode = .open, .narrowing = false } });
    try testing.expectEqual(@as(u64, 1), (try status(run.r)).policy_epoch);
    _ = try carryOutLate(run.r, .{ .apply_policy = .{ .epoch = 13, .mode = .closed } });
    try testing.expectEqual(@as(u64, 13), (try status(run.r)).policy_epoch);
    // One that takes a widening back at its own number is given up: the engine that started since asked
    // for the widening again, and was told that it is applied.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 14, .mode = .open, .narrowing = false } }));
    _ = try carryOutLate(run.r, .{ .apply_policy = .{ .epoch = 14, .mode = .closed } });
    try testing.expectEqual(boundaryMode(.open), run.r.net.shared.?.policies.current.cfg.mode);
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 14, .mode = .closed } }));
    // A checkpoint given up is in no list of the engine's: none is made, and nothing is forked.
    _ = try carryOutLate(run.r, .{ .checkpoint = .{ .id = 1 } });
    try testing.expectEqual(@as(?u64, null), run.r.store.?.openId());
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 2 } }));
    var dest_buf: sys.PathBuf = undefined;
    const dest = try sys.pathZ(&dest_buf, "{s}/computers/c-00000000000f0e09", .{w.data()});
    _ = try carryOutLate(run.r, .{ .fork = .{ .target_id = 2, .dest_dir = dest } });
    try testing.expectError(error.NotFound, sys.stat(dest));
    try run.stop();
}

/// Holds a fork at the start of each step after its clone, until the test lets it go or `patience_ms`
/// is over.
const ForkGate = struct {
    vtable: storage.io.StorageIo.VTable = undefined,
    real: *const storage.io.StorageIo.VTable = undefined,
    /// The steps the fork came to, and those the test let go.
    at: std.atomic.Value(u32) = .init(0),
    let_go: std.atomic.Value(u32) = .init(0),
    /// How many steps went on with no word of the test.
    not_let_go: std.atomic.Value(u32) = .init(0),

    const patience_ms = 1_000;
    /// The storage's calls carry its own state alone.
    var the: *ForkGate = undefined;

    fn put(g: *ForkGate, st: *storage.Store) void {
        g.real = st.s.vtable;
        g.vtable = st.s.vtable.*;
        g.vtable.open = open;
        g.vtable.rename = rename;
        the = g;
        st.s.vtable = &g.vtable;
    }

    /// Laying the deltas, the scrub and the flush each open the fork's file, and the last step names it.
    fn open(p: *anyopaque, name: []const u8) storage.io.Error!storage.io.Handle {
        if (storage.chain.idOf(name, "fork-", ".tmp") != null) the.wait();
        return the.real.open(p, name);
    }

    fn rename(p: *anyopaque, from: []const u8, to: []const u8) storage.io.Error!void {
        the.wait();
        return the.real.rename(p, from, to);
    }

    fn wait(g: *ForkGate) void {
        const n = g.at.fetchAdd(1, .acq_rel) + 1;
        for (0..patience_ms) |_| {
            if (g.let_go.load(.acquire) >= n) return;
            sys.sleepMs(1);
        }
        _ = g.not_let_go.fetchAdd(1, .acq_rel);
    }

    /// Waits, 10 s at most, until the fork comes to step `n`.
    fn await(g: *ForkGate, n: u32) !void {
        for (0..10_000) |_| {
            if (g.at.load(.acquire) >= n) return;
            sys.sleepMs(1);
        }
        return error.TestUnexpectedResult;
    }
};

test "the guest's writes go on while one of its checkpoints is forked, and the fork holds none of them" {
    const bs = storage.ext4.block_size;
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const fake = fakeOf(0);
    var disk_buf: sys.PathBuf = undefined;
    const disk = try fake.diskPath(&disk_buf);
    const steps = 4;
    var before: [steps][bs]u8 = undefined;
    for (&before, 0..) |*b, i| try readBlock(disk, 300 + i, b);
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
    var gate: ForkGate = .{};
    gate.put(&run.r.store.?);
    var dest_buf: sys.PathBuf = undefined;
    const dest = try sys.pathZ(&dest_buf, "{s}/computers/c-00000000000f0e01", .{w.data()});
    const forking = try send(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = dest, .fork_id = 9 } });
    defer closeClient(forking);
    const after: [bs]u8 = @splat('X');
    for (0..steps) |i| {
        try gate.await(@intCast(i + 1));
        try fake.guestWrite((300 + i) * bs, &after);
        gate.let_go.store(@intCast(i + 1), .release);
    }
    try expectOk(try forking.next());
    try testing.expectEqual(@as(u32, 0), gate.not_let_go.load(.acquire));
    var fork_buf: sys.PathBuf = undefined;
    const forked = try sys.pathZ(&fork_buf, "{s}/disk.raw", .{dest});
    for (&before, 0..) |*b, i| {
        var now: [bs]u8 = undefined;
        try readBlock(forked, 300 + i, &now);
        try testing.expectEqualSlices(u8, b, &now);
        try readBlock(disk, 300 + i, &now);
        try testing.expectEqualSlices(u8, &after, &now);
    }
    try run.stop();
}

test "a fork given up while it is made leaves nothing behind" {
    // At each step after the clone.
    for (1..5) |step| {
        var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
        defer w.remove();
        var run: Running = undefined;
        try run.start(&w, 1);
        defer run.end();
        try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
        var gate: ForkGate = .{};
        gate.put(&run.r.store.?);
        gate.let_go.store(@intCast(step - 1), .release);
        var dest_buf: sys.PathBuf = undefined;
        const dest = try sys.pathZ(&dest_buf, "{s}/computers/c-00000000000f0e01", .{w.data()});
        const forking = try send(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = dest, .fork_id = 9 } });
        try gate.await(@intCast(step));
        closeClient(forking);
        gate.let_go.store(4, .release);
        // It has its turn once the fork is over.
        try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 2 } }));
        // The step it was given up in is the last one: only a fork at its last is made all the same.
        if (step < 4) try testing.expectError(error.NotFound, sys.stat(dest));
        const left = try sys.listDir(gpa, w.dir());
        defer sys.freeNames(gpa, left);
        for (left) |name| try testing.expect(!std.mem.startsWith(u8, name, "fork-"));
        try run.stop();
    }
}

test "a checkpoint given up while it waits for the guest's change is never made" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const hook = &run.r.block;
    const done = hook.done orelse return error.TestUnexpectedResult;
    // The guest's change is let through, and takes longer to land than the engine waits.
    try testing.expect(hook.before(hook.ctx, .discard, 0, storage.ext4.block_size) != .fail);
    const checkpoint = try send(run.r, .{ .checkpoint = .{ .id = 1 } });
    try awaitHookCallers(run.r, 1);
    closeClient(checkpoint);
    done(hook.ctx, .discard, 0, storage.ext4.block_size, true);
    try awaitHookCallers(run.r, 0);
    const st = if (run.r.store) |*s| s else return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?u64, null), st.openId());
    // The next one, waited for, is made.
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 2 } }));
    try testing.expectEqual(@as(?u64, 2), st.openId());
    try run.stop();
}

/// The observer's events passed on, each gap and commit with a report of the guest's kernel put in
/// the ring just before it, as a guest that never stops reporting would; and how many of them read
/// the ring at once.
const Reporting = struct {
    r: *managed.Runner,
    rings: *Rings,
    under: storage.observer.Sink,
    reports: u32 = 0,
    read_at_once: u32 = 0,

    fn emit(ctx: *anyopaque, ev: storage.observer.Event) void {
        const t: *Reporting = @ptrCast(@alignCast(ctx));
        const m = t.r.matcher orelse return;
        switch (ev) {
            .gap, .commit => {
                t.rings.write(100 + t.reports, managed.root_devs[0], 1);
                t.reports += 1;
                const before = m.report_len;
                t.under.emit(t.under.ctx, ev);
                t.read_at_once += @intFromBool(m.report_len != before);
            },
            .fact => t.under.emit(t.under.ctx, ev),
        }
    }
};

test "the gaps of one write of the guest's read its reports once, at the write's end" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    var t: Reporting = .{ .r = run.r, .rings = &rings, .under = obs.sink };
    run.r.region = rings.buf;
    obs.sink = .{ .ctx = &t, .emit = Reporting.emit };
    // Blocks of the filesystem's own written outside its journal: a gap each.
    const table = obs.geo.groups[0].itable;
    const junk: [8 * storage.ext4.block_size]u8 = @splat(0xA5);
    try Fake.guestWrite(table * storage.ext4.block_size, &junk);
    try testing.expect(t.reports > 1);
    try testing.expectEqual(@as(u32, 0), t.read_at_once);
    // The guest was still held in its write when they were read: a power-off after it loses none.
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    try testing.expectEqual(t.reports, m.report_len);
    obs.sink = t.under;
    try run.stop();
}

test "the transactions of one write of the guest's read its reports once, at the write's end, and each is decided" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    var t: Reporting = .{ .r = run.r, .rings = &rings, .under = obs.sink };
    run.r.region = rings.buf;
    // As the observer says the transactions of one write that holds five.
    obs.beginCall();
    for (1..6) |tid| {
        t.under.emit(t.under.ctx, changed(100 + @as(u32, @intCast(tid)), @intCast(tid)));
        Reporting.emit(&t, .{ .commit = @intCast(tid) });
    }
    obs.endCall();
    try testing.expectEqual(@as(u32, 0), t.read_at_once);
    const after = run.r.hook.after orelse return error.TestUnexpectedResult;
    after.call(after.ctx);
    try testing.expectEqual(t.reports, m.nextReport());
    try testing.expectEqual(@as(u64, 5), m.nextFact());
    try testing.expectEqual(m.fact_len, m.decided);
    try run.stop();
}

test "checkpoints given up while the guest's change lands leave the helper's connections free for a pause" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const hook = &run.r.block;
    const done = hook.done orelse return error.TestUnexpectedResult;
    try testing.expect(hook.before(hook.ctx, .discard, 0, storage.ext4.block_size) != .fail);
    // One asked for after the other, each given up: as many as the helper serves at once.
    for (0..serve.conns_max) |i| {
        const cl = try send(run.r, .{ .checkpoint = .{ .id = 1 + i } });
        try awaitHookCallers(run.r, 1);
        closeClient(cl);
    }
    for (0..2000) |_| {
        if (run.r.server.served() == 0) break;
        sys.sleepMs(5);
    }
    // The change has still not landed.
    const taken = ask(run.r, .pause);
    done(hook.ctx, .discard, 0, storage.ext4.block_size, true);
    try expectOk(try taken);
    try run.stop();
}

test "a helper whose machine ended in the middle of the guest's change ends too, with a checkpoint waiting for that change" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const hook = &run.r.block;
    try testing.expect(hook.before(hook.ctx, .discard, 0, storage.ext4.block_size) != .fail);
    const checkpoint = try send(run.r, .{ .checkpoint = .{ .id = 1 } });
    defer closeClient(checkpoint);
    try awaitHookCallers(run.r, 1);
    // libkrun's loop ends, and its disk's worker with it: nobody will say the change is done.
    try run.stopMachine();
    const Ending = struct {
        fn end(r: *Running, ended: *std.atomic.Value(bool)) void {
            r.finish() catch {};
            ended.store(true, .release);
        }
    };
    var ended: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, Ending.end, .{ &run, &ended });
    for (0..2000) |_| {
        if (ended.load(.acquire)) break;
        sys.sleepMs(5);
    }
    const in_time = ended.load(.acquire);
    // Whatever it found, the test ends: the change is said done.
    if (!in_time) hook.done.?(hook.ctx, .discard, 0, storage.ext4.block_size, true);
    t.join();
    try testing.expect(in_time);
}

test "a fault told as the computer was resumed is not told again when it is paused for it" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const mon = try monitor(run.r);
    defer closeClient(mon);
    const link = run.r.link orelse return error.TestUnexpectedResult;
    const line = link.snapshot(.disk_tap).next_n;
    try expectOk(try ask(run.r, .pause));
    {
        // No tick comes in between: a change still with the disk's worker fails just after the
        // resume began, so the resume finds a fault nobody was told of, and tells it.
        run.r.mutex.lock();
        defer run.r.mutex.unlock();
        run.r.hook.beginResume();
        run.r.hook.fault(false);
        run.r.tellUntold();
        try testing.expectEqual(line + 1, link.snapshot(.disk_tap).next_n);
        // The resume is answered, and the computer runs, with a fault of its own to be paused for.
        run.r.hook.unpause();
        run.r.phase = .booted;
        try testing.expect(run.r.hook.pausedByFault());
        run.r.pauseOnFault();
        try testing.expectEqual(control.Phase.paused, run.r.phase);
        try testing.expectEqual(line + 1, link.snapshot(.disk_tap).next_n);
    }
    // One event for the engine too: the next it hears is of the next fault.
    switch (try mon.next()) {
        .paused_by_fault => {},
        else => return error.TestUnexpectedResult,
    }
    try expectOk(try ask(run.r, .@"resume"));
    run.r.hook.fault(false);
    switch (try mon.next()) {
        .paused_by_fault => {},
        else => return error.TestUnexpectedResult,
    }
    // The tick that told it is over: its line comes just after its event.
    run.r.mutex.lock();
    run.r.mutex.unlock();
    try testing.expectEqual(line + 2, link.snapshot(.disk_tap).next_n);
    try run.stop();
}

test "a policy and a connection's own thread wait for nothing the guest's disk holds, and the matcher hears connections in the order of their lines" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    const Lines = struct {
        fn write(record: *@import("boundary").record.Record, done: *std.atomic.Value(bool)) void {
            for (1..4) |id| record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"example.com\",\"address\":\"93.184.216.34:443\",\"way\":\"passed\",\"ech\":false,\"sent\":1,\"received\":2", .{id});
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const link = run.r.link orelse return error.TestUnexpectedResult;
    const first = link.snapshot(.boundary).next_n;
    // The disk's worker says one event after another, and has the bridge.
    run.r.bridge_mutex.lock();
    const writer = std.Thread.spawn(.{}, Lines.write, .{ shared.record, &done }) catch |err| {
        run.r.letBridgeGo();
        return err;
    };
    const said = said: {
        defer writer.join();
        defer run.r.letBridgeGo();
        for (0..2000) |_| {
            if (link.snapshot(.boundary).next_n > first) break;
            sys.sleepMs(5);
        }
        // The boundary takes a policy only once no line is searched with the values before it.
        const reply = ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .closed } });
        for (0..200) |_| {
            if (done.load(.acquire)) break;
            sys.sleepMs(5);
        }
        try testing.expectEqual(@as(u64, 0), m.nextFact());
        break :said .{ .reply = reply, .done = done.load(.acquire) };
    };
    try expectOk(try said.reply);
    try testing.expect(said.done);
    try testing.expectEqual(@as(u64, 3), m.nextFact());
    // Each opinion names its connection's line, in their order.
    const text = try testing.allocator.alloc(u8, 16 << 10);
    defer testing.allocator.free(text);
    var lines: FactLines = .{ .rest = try opinionsText(&w, text) };
    for (0..3) |i| try testing.expectEqual(first + i, lines.next());
    try testing.expectEqual(null, lines.next());
    try run.stop();
}

test "a connection recorded while another thread lets the matcher go is heard, with nobody else to come" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
    const m = run.r.matcher orelse return error.TestUnexpectedResult;
    const link = run.r.link orelse return error.TestUnexpectedResult;
    const Line = struct {
        fn write(record: *@import("boundary").record.Record) void {
            record.write("\"kind\":\"connection\",\"id\":1,\"host\":\"example.com\",\"address\":\"93.184.216.34:443\",\"way\":\"passed\",\"ech\":false,\"sent\":1,\"received\":2", .{});
        }
    };
    const rounds = 400;
    for (0..rounds) |n| {
        // One waits already: whoever lets the matcher go hears it and decides, and a second comes
        // at any point of that.
        run.r.bridge_mutex.lock();
        Line.write(shared.record);
        const other = std.Thread.spawn(.{}, Line.write, .{shared.record}) catch |err| {
            run.r.letBridgeGo();
            return err;
        };
        for (0..n % 40 * 50) |_| std.atomic.spinLoopHint();
        run.r.letBridgeGo();
        other.join();
        try testing.expectEqual(@as(usize, 0), link.connectionsWaiting());
    }
    try testing.expectEqual(@as(u64, 2 * rounds), m.nextFact());
    const text = try testing.allocator.alloc(u8, 256 << 10);
    defer testing.allocator.free(text);
    var lines: FactLines = .{ .rest = try opinionsText(&w, text) };
    var before: u64 = 0;
    var said: usize = 0;
    while (lines.next()) |line| : (said += 1) {
        try testing.expect(line > before);
        before = line;
    }
    // With no engine to take them, the record drops the lines it has no room for: those have none, nor
    // has the mark of where the disk was at the start.
    const kept = link.snapshot(.boundary);
    try testing.expectEqual(kept.numbered - kept.dropped - 1, said);
    try run.stop();
}

/// An authority of a test, standing for a root in the shipped list or for one nobody trusts.
const TestRoot = struct {
    const mint = @import("boundary").mint;

    fn make(allocator: std.mem.Allocator, seed: u8) error{OutOfMemory}!mint.Authority {
        const now = @divTrunc(sys.tryWallNs() catch 0, std.time.ns_per_s);
        return mint.Authority.create(allocator, @splat(seed), "Ravine test root", now, 30) catch error.OutOfMemory;
    }

    fn shipped(allocator: std.mem.Allocator) managed.mac_roots.Error![]u8 {
        var root = try make(allocator, 0x31);
        defer root.deinit(allocator);
        return mint.pem(allocator, "CERTIFICATE", root.cert);
    }

    fn unloadable(allocator: std.mem.Allocator) managed.mac_roots.Error![]u8 {
        return allocator.dupe(u8, "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n");
    }

    fn refused(_: std.mem.Allocator) managed.mac_roots.Error![]u8 {
        return error.Unavailable;
    }

    var said_buf: [512]u8 = undefined;
    var said_len: usize = 0;
    fn say(line: []const u8) void {
        said_len = @min(line.len, said_buf.len);
        @memcpy(said_buf[0..said_len], line[0..said_len]);
    }

    /// How the boundary of `r` finds host `host`, whose certificate `root` signed for `named`: null
    /// when its handshake ends well.
    fn whyRefused(r: *managed.Runner, root: *const mint.Authority, named: []const u8, host: [:0]const u8) !?[]const u8 {
        const tls = @import("boundary").tls;
        const shared = r.net.shared orelse return error.TestUnexpectedResult;
        var err: [200]u8 = undefined;
        const server_ctx = tls.stls_ctx_new(1, null, 0, &err, err.len) orelse return error.TestUnexpectedResult;
        defer tls.stls_ctx_free(server_ctx);
        const key = try mint.KeyPair.generateDeterministic(@splat(0x55));
        var key_buf: [160]u8 = undefined;
        const key_der = try mint.privateKeyDer(key, &key_buf);
        if (tls.stls_ctx_set_server_creds(server_ctx, root.cert.ptr, root.cert.len, key_der.ptr, key_der.len) == 0) return error.TestUnexpectedResult;
        const now = @divTrunc(try sys.tryWallNs(), std.time.ns_per_s);
        const leaf = try mint.leafCertificate(gpa, root, key.public_key, named, @splat(7), now, 5);
        defer gpa.free(leaf);
        var fds: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.TestUnexpectedResult;
        defer for (fds) |fd| sys.close(fd);
        for (fds) |fd| try io.socket.setNonBlocking(fd);
        const server = tls.stls_server_new(server_ctx, fds[0], leaf.ptr, leaf.len, null) orelse return error.TestUnexpectedResult;
        defer tls.stls_free(server);
        const client_side = tls.stls_client_new(try shared.host_side.get(10_000, -1, -1), fds[1], host.ptr, "", 0) orelse return error.TestUnexpectedResult;
        defer tls.stls_free(client_side);
        for (0..64) |_| {
            const a = tls.stls_handshake(client_side);
            if (a == tls.failed) {
                var f: tls.Fail = undefined;
                tls.stls_failure(client_side, &f);
                return tls.whyHostSide(&f);
            }
            const b = tls.stls_handshake(server);
            if (a == tls.done and b == tls.done) return null;
        }
        return error.TestUnexpectedResult;
    }
};

test "a host is trusted by a root macOS ships, whatever OpenSSL's file holds, and by no other" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var root = try TestRoot.make(gpa, 0x31);
    defer root.deinit(gpa);
    var stranger = try TestRoot.make(gpa, 0x32);
    defer stranger.deinit(gpa);
    TestRoot.said_len = 0;
    {
        var run: Running = undefined;
        var opts = options(&w, 1);
        opts.shipped_roots = TestRoot.shipped;
        opts.say = TestRoot.say;
        try run.startWith(&w, opts);
        defer run.end();
        try testing.expectEqual(@as(?[]const u8, null), try TestRoot.whyRefused(run.r, &root, "example.com", "example.com"));
        try testing.expectEqualStrings("certificate-from-an-unknown-authority", (try TestRoot.whyRefused(run.r, &stranger, "example.com", "example.com")).?);
        // The name is checked as before.
        try testing.expectEqualStrings("certificate-for-another-name", (try TestRoot.whyRefused(run.r, &root, "other.example", "example.com")).?);
        try testing.expectEqual(@as(usize, 0), TestRoot.said_len);
        try run.stop();
    }
    // Roots that cannot be read: those the last good read of this Mac wrote, whichever computer's
    // helper it was, and a line in the log. The file of OpenSSL's would bring back a root somebody
    // marked as never trusted.
    {
        try w.setLease(2, try limited(1, &.{"example.com"}));
        var run: Running = undefined;
        var opts = options(&w, 2);
        opts.shipped_roots = TestRoot.refused;
        opts.say = TestRoot.say;
        try run.startWith(&w, opts);
        defer run.end();
        try testing.expectEqual(@as(?[]const u8, null), try TestRoot.whyRefused(run.r, &root, "example.com", "example.com"));
        const said = TestRoot.said_buf[0..TestRoot.said_len];
        try testing.expect(std.mem.indexOf(u8, said, "Unavailable") != null and std.mem.indexOf(u8, said, "read last") != null);
        try run.stop();
    }
    // With no list ever read, one that holds no certificate, or one with a certificate that does not
    // read, which the boundary would refuse to start on: the file, and the log says what that gives
    // up.
    var pb: sys.PathBuf = undefined;
    const list = try sys.pathZ(&pb, "{s}/{s}", .{ w.data(), managed.roots_name });
    const good = try sys.readFileAlloc(gpa, list, 1 << 20);
    defer gpa.free(good);
    const cut = std.mem.lastIndexOf(u8, good, "-----END CERTIFICATE-----") orelse return error.TestUnexpectedResult;
    const broken = try std.mem.concat(gpa, u8, &.{ good, good[0 .. cut - 200], "\n-----END CERTIFICATE-----\n" });
    defer gpa.free(broken);
    const elsewhere = try daemon.lock.TestDir.make();
    defer elsewhere.remove();
    var ob: sys.PathBuf = undefined;
    const file = try sys.pathZ(&ob, "{s}/file.pem", .{elsewhere.path()});
    {
        const text = try @import("boundary").mint.pem(gpa, "CERTIFICATE", stranger.cert);
        defer gpa.free(text);
        try sys.writeFileAtomic(elsewhere.path(), "file.pem", text);
    }
    for ([_]?[]const u8{ null, "not a list", broken }, 3..) |left, generation| {
        try sys.unlink(list);
        if (left) |text| {
            var db: sys.PathBuf = undefined;
            try sys.writeFileAtomic(try sys.pathZ(&db, "{s}/roots", .{w.data()}), "shipped.pem", text);
        }
        try w.setLease(generation, try limited(1, &.{"example.com"}));
        var run: Running = undefined;
        var opts = options(&w, generation);
        opts.roots = file;
        opts.shipped_roots = TestRoot.refused;
        opts.say = TestRoot.say;
        TestRoot.said_len = 0;
        try run.startWith(&w, opts);
        defer run.end();
        try testing.expectEqual(@as(?[]const u8, null), try TestRoot.whyRefused(run.r, &stranger, "example.com", "example.com"));
        try testing.expectEqualStrings("certificate-from-an-unknown-authority", (try TestRoot.whyRefused(run.r, &root, "example.com", "example.com")).?);
        const said = TestRoot.said_buf[0..TestRoot.said_len];
        try testing.expect(std.mem.indexOf(u8, said, "Unavailable") != null and std.mem.indexOf(u8, said, opts.roots) != null);
        try testing.expect(std.mem.indexOf(u8, said, "never trusted") != null);
        try testing.expectEqual(left != null, std.mem.indexOf(u8, said, "does not load") != null);
        try run.stop();
    }
    // A list that was read and cannot be written is used all the same, and so is one the Mac gives
    // that does not load passed over.
    try sys.unlink(list);
    var fb: sys.PathBuf = undefined;
    const folder = try sys.pathZ(&fb, "{s}/roots", .{w.data()});
    try testing.expectEqual(@as(c_int, 0), c.chmod(folder, 0o500));
    defer _ = c.chmod(folder, 0o700);
    for ([_]managed.mac_roots.ReadFn{ TestRoot.shipped, TestRoot.unloadable }, 6..) |read, generation| {
        try w.setLease(generation, try limited(1, &.{"example.com"}));
        var run: Running = undefined;
        var opts = options(&w, generation);
        opts.shipped_roots = read;
        opts.say = TestRoot.say;
        TestRoot.said_len = 0;
        try run.startWith(&w, opts);
        defer run.end();
        const why = try TestRoot.whyRefused(run.r, &root, "example.com", "example.com");
        const said = TestRoot.said_buf[0..TestRoot.said_len];
        if (read == &TestRoot.shipped) {
            try testing.expectEqual(@as(?[]const u8, null), why);
            try testing.expect(std.mem.indexOf(u8, said, "could not be kept") != null);
        } else {
            try testing.expectEqualStrings("certificate-from-an-unknown-authority", why.?);
            try testing.expect(std.mem.indexOf(u8, said, "NotAList") != null);
        }
        try run.stop();
    }
}

test "a start waits for no roots of macOS and neither does a stop, and a host waits to be checked against them" {
    const Late = struct {
        var gate: std.atomic.Value(bool) = .init(false);
        fn read(allocator: std.mem.Allocator) managed.mac_roots.Error![]u8 {
            while (!gate.load(.acquire)) sys.sleepMs(1);
            return TestRoot.shipped(allocator);
        }
    };
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var root = try TestRoot.make(gpa, 0x31);
    defer root.deinit(gpa);
    var stranger = try TestRoot.make(gpa, 0x32);
    defer stranger.deinit(gpa);
    const fake = fakeOf(0);
    for ([_]bool{ true, false }, 1..) |come, generation| {
        fake.reset();
        Late.gate.store(false, .release);
        try w.setLease(generation, try limited(1, &.{"example.com"}));
        var lib = krun.Lib.fromTable(fake_tables[0]);
        defer lib.close() catch |err| std.debug.print("libkrun's stand-in stays open: {t}\n", .{err});
        var opts = options(&w, generation);
        opts.shipped_roots = Late.read;
        opts.shipped_roots_wait_ms = 120_000;
        // What reads the roots frees what it holds after the stop: not with the test's own allocator,
        // which would look for leaks before that.
        const r = try managed.Runner.create(std.heap.c_allocator, &lib, opts);
        var there = true;
        defer if (there) r.deinit();
        try testing.expectEqual(managed.Claimed.boot, try r.claim());
        try r.start();
        const shared = r.net.shared orelse return error.TestUnexpectedResult;
        try testing.expectError(error.TimedOut, shared.host_side.get(20, -1, -1));
        if (come) {
            Late.gate.store(true, .release);
            try testing.expectEqual(@as(?[]const u8, null), try TestRoot.whyRefused(r, &root, "example.com", "example.com"));
            try testing.expectEqualStrings("certificate-from-an-unknown-authority", (try TestRoot.whyRefused(r, &stranger, "example.com", "example.com")).?);
        }
        const asked = try sys.tryAwakeNs();
        there = false;
        r.deinit();
        try testing.expect(try sys.tryAwakeNs() - asked < 60 * std.time.ns_per_s);
        Late.gate.store(true, .release);
    }
}

test "a new file a killed helper left beside the roots goes with the next list written, and never one being written" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var root = try TestRoot.make(gpa, 0x31);
    defer root.deinit(gpa);
    var fb: sys.PathBuf = undefined;
    const folder = try sys.pathZ(&fb, "{s}/roots", .{w.data()});
    try sys.mkdirPrivate(folder);
    const left = ".new-00000000000000aa";
    var lb: sys.PathBuf = undefined;
    const left_path = try sys.pathZ(&lb, "{s}/{s}", .{ folder, left });
    for ([_]bool{ true, false }, 1..) |being_written, generation| {
        try sys.writeFileAtomic(folder, left, "part of a list");
        // Another helper writes the list now, or none does.
        const other: ?sys.Fd = if (being_written) try sys.openDir(folder) else null;
        defer if (other) |fd| sys.close(fd);
        if (other) |fd| try sys.lockExclusive(fd);
        try w.setLease(generation, try limited(1, &.{"example.com"}));
        var run: Running = undefined;
        var opts = options(&w, generation);
        opts.shipped_roots = TestRoot.shipped;
        try run.startWith(&w, opts);
        defer run.end();
        // Either way the run has the roots it read; stop first so the roots worker finishes its cache write.
        try testing.expectEqual(@as(?[]const u8, null), try TestRoot.whyRefused(run.r, &root, "example.com", "example.com"));
        try run.stop();
        try testing.expectEqual(being_written, if (sys.stat(left_path)) |_| true else |_| false);
        var pb: sys.PathBuf = undefined;
        const list = try sys.pathZ(&pb, "{s}/{s}", .{ w.data(), managed.roots_name });
        try testing.expectEqual(!being_written, if (sys.stat(list)) |_| true else |_| false);
    }
}

test "the roots macOS ships here load whole in the boundary's own TLS context" {
    if (!is_darwin) return testing.expectError(error.Unavailable, managed.mac_roots.read(gpa));
    const tls = @import("boundary").tls;
    const pem = try managed.mac_roots.read(gpa);
    defer gpa.free(pem);
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var pb: sys.PathBuf = undefined;
    const path = try sys.pathZ(&pb, "{s}/{s}", .{ dir.path(), "shipped.pem" });
    try sys.writeFileAtomic(dir.path(), "shipped.pem", pem);
    var err: [200]u8 = undefined;
    const ctx = tls.stls_ctx_new(0, path.ptr, 0, &err, err.len) orelse return error.TestUnexpectedResult;
    tls.stls_ctx_free(ctx);
    // One certificate that does not read refuses the whole list: a list that loads is taken whole.
    const cut = std.mem.lastIndexOf(u8, pem, "-----END CERTIFICATE-----").? - 200;
    const broken = try std.mem.concat(gpa, u8, &.{ pem[0..cut], "\n-----END CERTIFICATE-----\n" });
    defer gpa.free(broken);
    try sys.writeFileAtomic(dir.path(), "shipped.pem", broken);
    try testing.expect(tls.stls_ctx_new(0, path.ptr, 0, &err, err.len) == null);
}

test "the console's log and libkrun's keep their newest lines within a size, for as long as the computer runs" {
    const log_max = 32 * 1024;
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var opts = options(&w, 1);
    opts.pty = true;
    opts.log_max = log_max;
    // What the starts before left, of an older helper too, counts.
    var buf: sys.PathBuf = undefined;
    const names = [_][]const u8{ "console.log", "krun.log" };
    for (names) |name| {
        const fd = try sys.open(try sys.pathZ(&buf, "{s}/{s}", .{ w.dir(), name }), .append_create);
        defer sys.close(fd);
        for (0..4 * log_max / 8) |_| try sys.writeAll(fd, "earlier\n");
    }
    var run: Running = undefined;
    try run.startWith(&w, opts);
    defer run.end();
    // libkrun writes to the file it was given, and says one thing more as it ends the process.
    const krun_log = fakeOf(0).log_fd;
    var line_buf: [64]u8 = undefined;
    for (0..800) |i| {
        const line = try std.fmt.bufPrint(&line_buf, "{d:0>4} {s}\n", .{ i, "a line of some length, as they are" });
        try sys.writeAll(fakeOf(0).console_out, line);
        try sys.writeAll(krun_log, line);
        if (i % 100 == 0) sys.sleepMs(20);
    }
    for (0..10_000) |_| {
        if ((try sys.fstat(krun_log)).size <= log_max) break;
        sys.sleepMs(1);
    }
    try sys.writeAll(krun_log, "the last word\n");
    try run.stop();
    // A terminal ends each line of the guest's with a carriage return, which the log escapes.
    for (names, [_][]const u8{ "0799 a line of some length, as they are\\r\n", "the last word\n" }) |name, last| {
        const text = try sys.readFileAlloc(gpa, try sys.pathZ(&buf, "{s}/{s}", .{ w.dir(), name }), 1 << 20);
        defer gpa.free(text);
        errdefer std.debug.print("{s}: {d} bytes, to {s}\n", .{ name, text.len, text[text.len -| 120..] });
        try testing.expect(text.len <= log_max + "the last word\n".len);
        try testing.expect(std.mem.endsWith(u8, text, last));
    }
}

test "what a computer makes gvproxy log is bounded, and what was left out is counted" {
    // A stand-in with gvproxy's arguments: its lines go to the file it is named, or else to its
    // standard error, as gvproxy's do. A program in the computer makes it write 40,000.
    const bin = try daemon.lock.TestDir.make();
    defer bin.remove();
    var done_buf: sys.PathBuf = undefined;
    const done = try sys.pathZ(&done_buf, "{s}/done", .{bin.path()});
    var text_buf: [2048]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf,
        \\#!/bin/sh
        \\while [ $# -gt 0 ]; do
        \\  if [ "$1" = -log-file ]; then exec 2>"$2"; fi
        \\  shift
        \\done
        \\echo 'level=info msg="up"' >&2
        \\awk 'BEGIN {{ for (i = 0; i < 40000; i++) print "level=error msg=\"dhcp: unhandled message type: INFORM\" time=2026-12-23" }}' >&2
        \\sleep 0.3
        \\echo 'level=info msg="later"' >&2
        \\: >'{s}'
        \\exec sleep 600
        \\
    , .{done});
    var program_buf: sys.PathBuf = undefined;
    const program = try sys.pathZ(&program_buf, "{s}/gvproxy", .{bin.path()});
    const fd = try sys.open(program, .write_create);
    try sys.writeAll(fd, text);
    sys.close(fd);
    try sys.chmod(program, 0o700);

    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var opts = options(&w, 1);
    opts.gvproxy = .{ .program = program, .guard = guardProgram(), .guard_flag = null };
    // macOS refuses to start a program once in a long while.
    errdefer std.debug.print("the last program not started had error {d}\n", .{daemon.spawn.lastRefusal()});
    var run: Running = undefined;
    try run.startWith(&w, opts);
    defer run.end();
    for (0..20_000) |_| {
        if (sys.stat(done)) |_| break else |_| sys.sleepMs(1);
    } else return error.TestUnexpectedResult;
    try run.stop();
    var log_buf: sys.PathBuf = undefined;
    const log = try sys.readFileAlloc(gpa, try sys.pathZ(&log_buf, "{s}/gvproxy.log", .{w.dir()}), 16 << 20);
    defer gpa.free(log);
    try testing.expect(std.mem.startsWith(u8, log, "level=info msg=\"up\"\n"));
    // The budget at once, and what came back of it since.
    try testing.expect(log.len < daemon.console.bytes_cap + (daemon.console.bytes_cap >> 1));
    try testing.expect(std.mem.indexOf(u8, log, " lines, ") != null);
    try testing.expect(std.mem.endsWith(u8, log, "level=info msg=\"later\"\n"));
}

test "a computer starts in the default data folder of a Mac's account, whatever the length of its name" {
    // The longest is the last for which the control socket has room.
    for ([_]usize{ 9, 13, 14, 16, 25, 37 }) |letters| {
        errdefer std.debug.print("an account of {d} letters\n", .{letters});
        const root = try daemon.lock.TestDir.make();
        defer removeTree(root.path());
        const bytes = "/Users/".len + letters + "/Library/Application Support/Ravine".len;
        const pad: [128]u8 = @splat('a');
        var w: World = .{ .root = .{ .buf = undefined, .len = 0 }, .id = 1 };
        const data = try sys.pathZ(&w.root.buf, "{s}/{s}", .{ root.path(), pad[0 .. bytes - root.path().len - 1] });
        w.root.len = data.len;
        try testing.expectEqual(bytes, w.data().len);
        try sys.mkdirPrivate(data);
        try w.furnish(1, .{ .epoch = 1, .mode = .closed });
        var run: Running = undefined;
        try run.start(&w, 1);
        defer run.end();
        try run.stop();
    }
}

test "a widening told failed for want of gvproxy's start is in force nowhere, then or at a later tick" {
    if (!is_darwin) return;
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.startGvproxy(&w, 1);
    defer run.end();
    const first = gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult;
    // The system starts no guard of gvproxy, once.
    const program = setGuardProgram(run.r, "/nowhere/gvguard");
    const said = try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .open, .narrowing = false } });
    _ = setGuardProgram(run.r, program);
    try expectErr(.failed, said);
    try testing.expectEqual(@as(u64, 1), (try status(run.r)).policy_epoch);
    // The tick starts it again, closed as it was.
    _ = gvproxyOtherThan(run.r, first) orelse return error.TestUnexpectedResult;
    {
        run.r.mutex.lock();
        defer run.r.mutex.unlock();
        try testing.expectEqual(lease.Mode.closed, run.r.net.supervisor.?.policy.mode);
        try testing.expectEqual(lease.Mode.closed, run.r.helper.applied.mode);
        try testing.expectEqual(boundaryMode(.closed), run.r.net.shared.?.policies.current.cfg.mode);
    }
    // Asked again, it is applied.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 3, .mode = .open, .narrowing = false } }));
    try testing.expectEqual(@as(u64, 3), (try status(run.r)).policy_epoch);
    // A narrowing whose gvproxy does not start is in force all the same, and stays so.
    _ = setGuardProgram(run.r, "/nowhere/gvguard");
    const closed = try ask(run.r, .{ .apply_policy = .{ .epoch = 4, .mode = .closed } });
    _ = setGuardProgram(run.r, program);
    try expectErr(.failed, closed);
    try testing.expectEqual(@as(u64, 4), (try status(run.r)).policy_epoch);
    _ = gvproxyOtherThan(run.r, first) orelse return error.TestUnexpectedResult;
    run.r.mutex.lock();
    const mode = run.r.net.supervisor.?.policy.mode;
    run.r.mutex.unlock();
    try testing.expectEqual(lease.Mode.closed, mode);
    try run.stop();
}

/// Has gvproxy's guard started from `program`, and returns what it was started from before.
fn setGuardProgram(r: *managed.Runner, program: [*:0]const u8) [*:0]const u8 {
    r.mutex.lock();
    defer r.mutex.unlock();
    const guard = if (r.net.supervisor) |*sup| if (sup.config.guard) |*g| g else return program else return program;
    defer guard.program = program;
    return guard.program;
}

test "a widening the engine takes back at its own number leaves what was applied before it, its own holds gone too" {
    var w = try World.make(1, try limited(1, &.{"api.example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    // An extension's: a host, and a rule that denies.
    const deny = "deny\tx-deny\tapi.example.com\t\t\t";
    const wide: control.Command = .{ .apply_policy = .{ .epoch = 2, .mode = .limited, .hosts = &.{ "api.example.com", "api.new.com" }, .rules = &.{deny}, .narrowing = false } };
    const back: control.Command = .{ .apply_policy = .{ .epoch = 2, .mode = .limited, .hosts = &.{"api.example.com"} } };
    try expectOk(try ask(run.r, wide));
    try testing.expect((try boundaryReads(run.r, "api.new.com")).allowed);
    try expectOk(try ask(run.r, back));
    try testing.expect(!(try boundaryReads(run.r, "api.new.com")).allowed);
    {
        run.r.mutex.lock();
        defer run.r.mutex.unlock();
        try testing.expectEqual(@as(usize, 0), run.r.helper.applied.rules.slice().len);
        try testing.expectEqual(@as(u64, 2), run.r.helper.applied.epoch);
    }
    // A copy of the widening that comes late finds its number taken.
    try expectErr(.failed, try ask(run.r, wide));
    try testing.expect(!(try boundaryReads(run.r, "api.new.com")).allowed);
    // The next change goes on from there.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 3, .mode = .limited, .hosts = &.{ "api.example.com", "api.new.com" }, .narrowing = false } }));
    try testing.expect((try boundaryReads(run.r, "api.new.com")).allowed);
    try run.stop();
}

/// Hands out memory that holds one byte everywhere, and counts how much of it was ever written once
/// each allocation is freed (after worker threads have stopped, avoiding concurrent reads).
const Marked = struct {
    const mark = 0x5c;
    const page = 4096;
    mutex: sys.Mutex = .{},
    live: usize = 0,
    peak: usize = 0,
    written: usize = 0,

    fn allocator(m: *Marked) std.mem.Allocator {
        return .{ .ptr = m, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const m: *Marked = @ptrCast(@alignCast(ctx));
        const room = gpa.rawAlloc(len, alignment, ra) orelse return null;
        @memset(room[0..len], mark);
        m.mutex.lock();
        defer m.mutex.unlock();
        m.live += len;
        m.peak = @max(m.peak, m.live);
        return room;
    }

    fn free(ctx: *anyopaque, room: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const m: *Marked = @ptrCast(@alignCast(ctx));
        var pages = std.mem.window(u8, room, page, page);
        var touched: usize = 0;
        while (pages.next()) |p| {
            if (!std.mem.allEqual(u8, p, mark)) touched += p.len;
        }
        {
            m.mutex.lock();
            defer m.mutex.unlock();
            m.live -= room.len;
            m.written += touched;
        }
        gpa.rawFree(room, alignment, ra);
    }
};

test "a computer that did nothing yet takes little of the memory its tables have room for" {
    const fake = fakeOf(0);
    fake.reset();
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var marked: Marked = .{};
    var lib = krun.Lib.fromTable(fake_tables[0]);
    defer lib.close() catch |err| std.debug.print("libkrun's stand-in stays open: {t}\n", .{err});
    var opts = options(&w, 1);
    opts.record = .{};
    {
        const r = try managed.Runner.create(marked.allocator(), &lib, opts);
        defer r.deinit();
        try testing.expectEqual(managed.Claimed.boot, try r.claim());
        try r.start();
    }
    // The matcher's tables, 72 MiB, and the lines kept for the engine, 11 MiB, are nearly all of it.
    try testing.expectEqual(@as(usize, 0), marked.live);
    try testing.expect(marked.peak > 90 << 20);
    try testing.expect(marked.written < 16 << 20);
}

fn boundaryHostGetsSecret(r: *managed.Runner, host: []const u8) !bool {
    r.mutex.lock();
    defer r.mutex.unlock();
    const shared = r.net.shared orelse return error.TestUnexpectedResult;
    return shared.policies.current.cfg.hostGetsSecret(host);
}

test "revoke timed out followed by restartGvproxy or applyPolicy does not resurrect secret" {
    const ph5 = "ravine-secret-0000000000000005";
    const val5 = "value-five-0123456789";

    // Part A: TimedOut during detach followed by applyPolicy (all platforms).
    {
        var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
        defer w.remove();
        try w.setLeaseSecrets(1, try limited(1, &.{"api.anthropic.com"}), &.{5});
        var run: Running = undefined;
        try run.start(&w, 1);
        defer run.end();
        try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = val5 } }));
        try w.setLeaseSecrets(1, try limited(1, &.{"api.anthropic.com"}), &.{});
        plantFault(run.r, error.TimedOut, 2);
        try expectErr(.failed, try ask(run.r, .{ .detach_secret = .{ .id = 5 } }));
        // Secret must be wiped from vault immediately on TimedOut, never left stale.
        try testing.expect(heldValue(run.r, 5) == null);
        try testing.expect(!run.r.vault.holds(5));
        for (&run.r.vault.slots) |*s| try testing.expect(std.mem.indexOf(u8, &s.value, val5) == null);
        try testing.expect(boundaryValue(run.r, ph5) == null);
        // Retry while cut connections still haven't drained must still fail, not return ok early.
        try expectErr(.failed, try ask(run.r, .{ .wipe_secret = .{ .id = 5 } }));
        // Subsequent applyPolicy must NOT resurrect the revoked secret.
        try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .limited, .hosts = &.{ "api.anthropic.com", "other.example.com" }, .narrowing = false } }));
        try testing.expect(boundaryValue(run.r, ph5) == null);
        try testing.expect(heldValue(run.r, 5) == null);
        try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 5 } }));
        try run.stop();
    }

    // Part B: TimedOut during detach followed by restartGvproxy on a fresh lifeline.
    if (is_darwin) {
        var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
        defer w.remove();
        try w.setLeaseSecrets(1, try limited(1, &.{"api.anthropic.com"}), &.{5});
        var run: Running = undefined;
        try run.startGvproxy(&w, 1);
        defer run.end();
        const first = gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult;
        try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = val5 } }));
        try w.setLeaseSecrets(1, try limited(1, &.{"api.anthropic.com"}), &.{});
        plantFault(run.r, error.TimedOut, 1);
        try expectErr(.failed, try ask(run.r, .{ .detach_secret = .{ .id = 5 } }));
        try testing.expect(processGone(first));
        drainLingering(run.r);
        _ = gvproxyOtherThan(run.r, first) orelse return error.TestUnexpectedResult;
        try testing.expect(boundaryValue(run.r, ph5) == null);
        try testing.expect(heldValue(run.r, 5) == null);
        try testing.expect(!run.r.vault.holds(5));
        try run.stop();
    }

    // Part C: restartGvproxy reconciles secrets against lease.read even before detach_secret arrives.
    if (is_darwin) {
        var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
        defer w.remove();
        try w.setLeaseSecrets(1, try limited(1, &.{"api.anthropic.com"}), &.{5});
        var run: Running = undefined;
        try run.startGvproxy(&w, 1);
        defer run.end();
        const first = gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult;
        try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = val5 } }));
        // Engine unleased secret 5 on disk; gvproxy dies before detach_secret arrives.
        try w.setLeaseSecrets(1, try limited(1, &.{"api.anthropic.com"}), &.{});
        {
            run.r.mutex.lock();
            run.r.net.killGvproxy();
            run.r.mutex.unlock();
        }
        try testing.expect(processGone(first));
        _ = gvproxyOtherThan(run.r, first) orelse return error.TestUnexpectedResult;
        try testing.expect(boundaryValue(run.r, ph5) == null);
        try testing.expect(heldValue(run.r, 5) == null);
        try testing.expect(!run.r.vault.holds(5));
        for (&run.r.vault.slots) |*s| try testing.expect(std.mem.indexOf(u8, &s.value, val5) == null);
        try run.stop();
    }
}

test "rotate timed out followed by restartGvproxy or applyPolicy does not roll back to stale value" {
    const ph5 = "ravine-secret-0000000000000005";
    const v1 = "secret-v1-0123456789abcdef";
    const v2 = "secret-v2-9876543210fedcba";

    var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
    defer w.remove();
    try w.setLeaseSecrets(1, try limited(1, &.{"api.anthropic.com"}), &.{5});
    var run: Running = undefined;
    if (is_darwin) try run.startGvproxy(&w, 1) else try run.start(&w, 1);
    defer run.end();
    const first: ?c.pid_t = if (is_darwin) gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult else null;

    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = v1 } }));
    try testing.expectEqualStrings(v1, boundaryValue(run.r, ph5) orelse return error.TestUnexpectedResult);

    plantFault(run.r, error.TimedOut, 1);
    try expectErr(.failed, try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = v2 } }));
    // Vault must already reflect v2 and have wiped v1.
    try testing.expectEqualStrings(v2, heldValue(run.r, 5) orelse return error.TestUnexpectedResult);
    for (&run.r.vault.slots) |*s| try testing.expect(std.mem.indexOf(u8, &s.value, v1) == null);

    if (is_darwin) {
        try testing.expect(processGone(first.?));
        drainLingering(run.r);
        _ = gvproxyOtherThan(run.r, first) orelse return error.TestUnexpectedResult;
        // Fresh gvproxy lifeline must keep v2, never roll back to v1.
        try testing.expectEqualStrings(v2, boundaryValue(run.r, ph5) orelse return error.TestUnexpectedResult);
    }

    // Subsequent applyPolicy must also keep v2, never roll back to v1.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .limited, .hosts = &.{ "api.anthropic.com", "other.example.com" }, .narrowing = false } }));
    try testing.expectEqualStrings(v2, boundaryValue(run.r, ph5) orelse return error.TestUnexpectedResult);
    try run.stop();
}

test "host narrowing timed out followed by restartGvproxy or applyPolicy does not re-allow revoked host" {
    const val5 = "value-five-0123456789";

    var w = try World.make(1, try limited(1, &.{ "h1.example.com", "h2.example.com" }));
    defer w.remove();
    try w.setLeaseSecrets(1, try limited(1, &.{ "h1.example.com", "h2.example.com" }), &.{5});
    var run: Running = undefined;
    if (is_darwin) try run.startGvproxy(&w, 1) else try run.start(&w, 1);
    defer run.end();
    const first: ?c.pid_t = if (is_darwin) gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult else null;

    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{ "h1.example.com", "h2.example.com" }, .value = val5 } }));
    try testing.expect(try boundaryHostGetsSecret(run.r, "h1.example.com"));
    try testing.expect(try boundaryHostGetsSecret(run.r, "h2.example.com"));

    // Narrow hosts from {h1, h2} to {h1} with TimedOut.
    plantFault(run.r, error.TimedOut, 1);
    try expectErr(.failed, try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"h1.example.com"}, .value = val5 } }));

    if (is_darwin) {
        try testing.expect(processGone(first.?));
        drainLingering(run.r);
        const second = gvproxyOtherThan(run.r, first) orelse return error.TestUnexpectedResult;
        try testing.expect(try boundaryHostGetsSecret(run.r, "h1.example.com"));
        try testing.expect(!try boundaryHostGetsSecret(run.r, "h2.example.com"));

        // Widening hosts back to {h1, h2} with TimedOut must not persist the unacknowledged widening.
        plantFault(run.r, error.TimedOut, 1);
        try expectErr(.failed, try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{ "h1.example.com", "h2.example.com" }, .value = val5 } }));
        try testing.expect(processGone(second));
        drainLingering(run.r);
        _ = gvproxyOtherThan(run.r, second) orelse return error.TestUnexpectedResult;
        try testing.expect(try boundaryHostGetsSecret(run.r, "h1.example.com"));
        try testing.expect(!try boundaryHostGetsSecret(run.r, "h2.example.com"));
    }

    // Subsequent applyPolicy must not re-allow h2.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .limited, .hosts = &.{ "h1.example.com", "h2.example.com", "h3.example.com" }, .narrowing = false } }));
    try testing.expect(try boundaryHostGetsSecret(run.r, "h1.example.com"));
    try testing.expect(!try boundaryHostGetsSecret(run.r, "h2.example.com"));
    try run.stop();
}

test "a fork refuses an unsure disk or an unflushed checkpoint moment" {
    // Case 1: `flushDisk()` fails after `moment(2)`, leaving `ckpt-2.idx` on disk with `disk_unsure == true`.
    {
        var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
        defer w.remove();
        var run: Running = undefined;
        try run.start(&w, 1);
        defer run.end();

        try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));

        const FailDiskSync = struct {
            var real: *const storage.io.StorageIo.VTable = undefined;
            var disk_handle: storage.io.Handle = undefined;
            var vtable: storage.io.StorageIo.VTable = undefined;

            fn fullsync(ctx: *anyopaque, h: storage.io.Handle) storage.io.Error!void {
                if (h.id == disk_handle.id) return error.Failed;
                return real.fullsync(ctx, h);
            }
        };
        const st = &run.r.store.?;
        FailDiskSync.real = st.s.vtable;
        FailDiskSync.disk_handle = st.disk;
        FailDiskSync.vtable = st.s.vtable.*;
        FailDiskSync.vtable.fullsync = FailDiskSync.fullsync;
        st.s.vtable = &FailDiskSync.vtable;

        try expectErr(.failed, try ask(run.r, .{ .checkpoint = .{ .id = 2 } }));
        st.s.vtable = FailDiskSync.real;
        try testing.expect(st.disk_unsure);

        // Neither the failed checkpoint (2) nor an earlier checkpoint (1) may be forked while `disk_unsure` holds.
        var dest2_buf: sys.PathBuf = undefined;
        const dest2 = try sys.pathZ(&dest2_buf, "{s}/computers/c-00000000000f0e12", .{w.data()});
        try expectErr(.refused, try ask(run.r, .{ .fork = .{ .target_id = 2, .dest_dir = dest2, .fork_id = 12 } }));
        try testing.expectError(error.NotFound, sys.stat(dest2));

        var dest1_buf: sys.PathBuf = undefined;
        const dest1 = try sys.pathZ(&dest1_buf, "{s}/computers/c-00000000000f0e11", .{w.data()});
        try expectErr(.refused, try ask(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = dest1, .fork_id = 11 } }));
        try testing.expectError(error.NotFound, sys.stat(dest1));

        try run.stop();
    }

    // Case 2: `moment(1)` created `ckpt-1.idx` and is still in `store.moments` (before `flushDisk()`).
    {
        var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
        defer w.remove();
        var run: Running = undefined;
        try run.start(&w, 1);
        defer run.end();

        run.r.hook.enter();
        try run.r.store.?.moment(1);
        run.r.hook.leave();
        try testing.expect(!run.r.store.?.disk_unsure);
        try testing.expectEqual(@as(usize, 1), run.r.store.?.moment_count);
        try testing.expectEqual(@as(u64, 1), run.r.store.?.moments[0]);

        var dest_buf: sys.PathBuf = undefined;
        const dest = try sys.pathZ(&dest_buf, "{s}/computers/c-00000000000f0e13", .{w.data()});
        try expectErr(.refused, try ask(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = dest, .fork_id = 13 } }));
        try testing.expectError(error.NotFound, sys.stat(dest));

        // Once `flushDisk()` takes the moment, forking checkpoint 1 succeeds.
        var taken_buf: [storage.delta.moments_max]u64 = undefined;
        const taken = try run.r.hook.flushDisk(&taken_buf);
        try testing.expectEqualSlices(u64, &.{1}, taken);
        try expectOk(try ask(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = dest, .fork_id = 13 } }));
        try run.stop();
    }
}

test "a fork of a running computer flushes both destination and source directories after renaming the disk" {
    const Spy = struct {
        var dest_path: []const u8 = "";
        var src_path: []const u8 = "";
        var dest_disk_path: [:0]const u8 = "";
        var src_fork_path: [:0]const u8 = "";
        var flushed_dest = false;
        var flushed_src = false;
        var dest_after_rename = false;
        var src_after_rename = false;
        var fail_on: enum { none, dest, src } = .none;

        fn reset() void {
            flushed_dest = false;
            flushed_src = false;
            dest_after_rename = false;
            src_after_rename = false;
            fail_on = .none;
        }

        fn flushDir(path: [:0]const u8) sys.WriteError!void {
            const disk_there = if (sys.stat(dest_disk_path)) |_| true else |_| false;
            const src_gone = if (sys.stat(src_fork_path)) |_| false else |_| true;
            if (std.mem.eql(u8, path, dest_path)) {
                flushed_dest = true;
                dest_after_rename = disk_there and src_gone;
                if (fail_on == .dest) return error.WriteFailed;
            } else if (std.mem.eql(u8, path, src_path)) {
                flushed_src = true;
                src_after_rename = disk_there and src_gone;
                if (fail_on == .src) return error.WriteFailed;
            }
            return sys.flushDir(path);
        }
    };

    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));

    // 1. Happy path: both `dest` and `src` directories are flushed after `rename(made, dest_disk)`.
    var dest_buf: sys.PathBuf = undefined;
    const dest = try sys.pathZ(&dest_buf, "{s}/computers/c-00000000000f0e20", .{w.data()});
    var dest_disk_buf: sys.PathBuf = undefined;
    const dest_disk = try sys.pathZ(&dest_disk_buf, "{s}/disk.raw", .{dest});
    var src_fork_buf: sys.PathBuf = undefined;
    var fb: [storage.io.name_max]u8 = undefined;
    const src_fork = try sys.pathZ(&src_fork_buf, "{s}/{s}", .{ w.dir(), storage.chain.fork_raw(&fb, 20) });

    Spy.reset();
    Spy.dest_path = dest;
    Spy.src_path = w.dir();
    Spy.dest_disk_path = dest_disk;
    Spy.src_fork_path = src_fork;
    run.r.flush_dir = Spy.flushDir;

    try expectOk(try ask(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = dest, .fork_id = 20 } }));
    try testing.expect(Spy.flushed_dest);
    try testing.expect(Spy.flushed_src);
    try testing.expect(Spy.dest_after_rename);
    try testing.expect(Spy.src_after_rename);

    // 2. If either post-rename directory flush fails, `dest/disk.raw`, `fork.token` and
    // `journal.place` must remain intact so a disk never boots without its fork token.
    try sys.writeFileAtomic(w.dir(), "journal.place", "nobody\n");
    for ([_]@TypeOf(Spy.fail_on){ .dest, .src }, [_]u64{ 21, 22 }) |which, fid| {
        var fdest_buf: sys.PathBuf = undefined;
        const fdest = try sys.pathZ(&fdest_buf, "{s}/computers/c-00000000000f0e{d}", .{ w.data(), fid });
        var fdisk_buf: sys.PathBuf = undefined;
        const fdisk = try sys.pathZ(&fdisk_buf, "{s}/disk.raw", .{fdest});
        var ftok_buf: sys.PathBuf = undefined;
        const ftok = try sys.pathZ(&ftok_buf, "{s}/fork.token", .{fdest});
        var fplace_buf: sys.PathBuf = undefined;
        const fplace = try sys.pathZ(&fplace_buf, "{s}/journal.place", .{fdest});
        var fsrc_buf: sys.PathBuf = undefined;
        const fsrc = try sys.pathZ(&fsrc_buf, "{s}/{s}", .{ w.dir(), storage.chain.fork_raw(&fb, fid) });

        Spy.reset();
        Spy.dest_path = fdest;
        Spy.src_path = w.dir();
        Spy.dest_disk_path = fdisk;
        Spy.src_fork_path = fsrc;
        Spy.fail_on = which;

        try expectErr(.failed, try ask(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = fdest, .fork_id = fid } }));
        _ = try sys.stat(fdisk);
        _ = try sys.stat(ftok);
        _ = try sys.stat(fplace);
    }
    try run.stop();
}
