//! Turns Ubuntu's arm64 cloud image (qcow2 v3, GPT) into a whole-disk ext4 root filesystem for
//! Ravine, in pure Zig with no mount and no external tool (`computer-image`,
//! `computers-linux-main-on-a-mac`).
//!
//! Direct port of `vm/image/diskprep.py`:
//! - `qcow2ToRaw`: decodes qcow2 v3 (no backing file, no encryption, no snapshots, raw deflate
//!   compression only) to a sparse raw disk image.
//! - `extractRootfs`: locates the unique GPT partition labelled `cloudimg-rootfs`, verifies its
//!   ext4 superblock, and copies it sparsely to start at byte 0.
//! - `qcow2ExtractRootfs`: extracts `cloudimg-rootfs` straight from a qcow2 v3 file without
//!   materializing the intermediate GPT raw disk.
//! - `patchFstabInPlace`: comments out every active `/etc/fstab` line except `/` at the exact
//!   same byte length so systemd never drops into emergency mode on missing `/boot` or `/boot/efi`
//!   partitions, leaving ext4 metadata checksums untouched.
//! - `checkWholeDiskExt4`: refuses any MBR (`0x55 0xAA` at 510) or GPT (`EFI PART` at 512)
//!   signature, verifies ext4 on byte 0 with extents and a clean journal (`CONFIG_BLK_DEV_WRITE_MOUNTED=n`).

const std = @import("std");
const ext4 = @import("ext4.zig");

const c = std.c;
const flate = std.compress.flate;

pub const Error = error{
    /// The input is not the qcow2/GPT/ext4 shape Ravine expects; nothing usable was written.
    Refused,
    /// A file read, seek, write, truncate or flush failed.
    IoFailed,
    /// The volume ran out of space (`ENOSPC`).
    NoSpace,
    OutOfMemory,
};

/// Default GPT partition label of Ubuntu's arm64 cloud image root filesystem.
pub const default_rootfs_label = "cloudimg-rootfs";

/// Bounds that stop a hostile or corrupt qcow2 header from exhausting memory or disk.
pub const virtual_size_max: u64 = 64 * 1024 * 1024 * 1024;
pub const l1_entries_max: u32 = 1 << 20;
pub const gpt_entries_max: u32 = 1024;
pub const gpt_entry_size_max: u32 = 4096;
pub const fstab_size_max: usize = 256 * 1024;

const copy_chunk_len: usize = 256 * 1024;

pub const Summary = struct {
    blocks: u64,
    block_size: u32,
    label_buf: [16]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn label(self: *const Summary) []const u8 {
        return self.label_buf[0..self.label_len];
    }
};

// ---------------------------------------------------------------------------------------------
// Low-level POSIX file helpers (fd-based, EINTR-safe, F_FULLFSYNC on macOS)
// ---------------------------------------------------------------------------------------------

fn preadAll(fd: c.fd_t, buf: []u8, offset: u64) Error!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const at = std.math.cast(c.off_t, offset + done) orelse return error.Refused;
        const rc = c.pread(fd, buf[done..].ptr, buf.len - done, at);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.IoFailed,
        };
        if (rc == 0) break;
        done += @intCast(rc);
    }
    return done;
}

fn preadExact(fd: c.fd_t, buf: []u8, offset: u64) Error!void {
    const got = try preadAll(fd, buf, offset);
    if (got != buf.len) return error.Refused;
}

fn pwriteAll(fd: c.fd_t, bytes: []const u8, offset: u64) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const at = std.math.cast(c.off_t, offset + done) orelse return error.Refused;
        const rc = c.pwrite(fd, bytes[done..].ptr, bytes.len - done, at);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            .NOSPC => return error.NoSpace,
            else => return error.IoFailed,
        };
        if (rc == 0) return error.IoFailed;
        done += @intCast(rc);
    }
}

fn fileSize(fd: c.fd_t) Error!u64 {
    switch (@import("builtin").os.tag) {
        // `std.c` declares no `fstat` on Linux, where `struct stat` differs by architecture:
        // `statx` is the same on all of them.
        .linux => {
            const linux = std.os.linux;
            var stx: linux.Statx = undefined;
            switch (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &stx))) {
                .SUCCESS => {},
                else => return error.IoFailed,
            }
            // A file system may leave out a field it was asked for: one left out is not 0.
            if (!stx.mask.SIZE) return error.IoFailed;
            return stx.size;
        },
        else => {},
    }
    var st: c.Stat = undefined;
    while (true) {
        const rc = c.fstat(fd, &st);
        if (rc == 0) {
            if (st.size < 0) return error.Refused;
            return @intCast(st.size);
        }
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.IoFailed,
        }
    }
}

fn setFileSize(fd: c.fd_t, size: u64) Error!void {
    const sz = std.math.cast(c.off_t, size) orelse return error.Refused;
    while (true) {
        const rc = c.ftruncate(fd, sz);
        if (rc == 0) return;
        switch (c.errno(rc)) {
            .INTR => continue,
            .NOSPC => return error.NoSpace,
            else => return error.IoFailed,
        }
    }
}

fn flushFd(fd: c.fd_t) Error!void {
    if (@import("builtin").os.tag.isDarwin()) {
        while (true) {
            const rc = c.fcntl(fd, c.F.FULLFSYNC);
            if (rc != -1) return;
            switch (c.errno(rc)) {
                .INTR => continue,
                .NOSPC => return error.NoSpace,
                else => return error.IoFailed,
            }
        }
    } else {
        while (true) {
            const rc = c.fdatasync(fd);
            if (rc == 0) return;
            switch (c.errno(rc)) {
                .INTR => continue,
                .NOSPC => return error.NoSpace,
                else => return error.IoFailed,
            }
        }
    }
}

fn allZero(bytes: []const u8) bool {
    return std.mem.allEqual(u8, bytes, 0);
}

fn be16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .big);
}
fn be32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .big);
}
fn be64(b: []const u8, o: usize) u64 {
    return std.mem.readInt(u64, b[o..][0..8], .big);
}
fn le16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
fn le32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
fn le64(b: []const u8, o: usize) u64 {
    return std.mem.readInt(u64, b[o..][0..8], .little);
}

// ---------------------------------------------------------------------------------------------
// qcow2 v3 reader (raw deflate only, no backing file, no encryption, no snapshots)
// ---------------------------------------------------------------------------------------------

pub const Qcow2Header = struct {
    cluster_bits: u6,
    cluster_size: usize,
    per_l2: usize,
    virtual_size: u64,
    l1_size: u32,
    l1_offset: u64,
    file_len: u64,

    pub fn parse(src_fd: c.fd_t) Error!Qcow2Header {
        const flen = try fileSize(src_fd);
        if (flen < 104) return error.Refused;
        var h: [112]u8 = @splat(0);
        const read_len: usize = @intCast(@min(flen, 112));
        try preadExact(src_fd, h[0..read_len], 0);
        if (!std.mem.eql(u8, h[0..4], "QFI\xfb")) return error.Refused;
        const version = be32(&h, 4);
        const backing_off = be64(&h, 8);
        const backing_len = be32(&h, 16);
        const cluster_bits = be32(&h, 20);
        const size = be64(&h, 24);
        const crypt = be32(&h, 32);
        const l1_size = be32(&h, 36);
        const l1_off = be64(&h, 40);
        const nsnap = be32(&h, 60);
        const incompat = be64(&h, 72);
        const hdr_len = be32(&h, 100);

        if (version != 3) return error.Refused;
        if (backing_off != 0 or backing_len != 0) return error.Refused;
        if (crypt != 0) return error.Refused;
        if (nsnap != 0) return error.Refused;
        // Bit 0 ("dirty") changes nothing for a reader; any other incompatible bit is refused.
        if (incompat & ~@as(u64, 0x1) != 0) return error.Refused;
        if (hdr_len < 104 or hdr_len > flen) return error.Refused;
        // Compression type byte at 104 (when present): 0 is deflate.
        if (hdr_len > 104 and h[104] != 0) return error.Refused;
        if (cluster_bits < 9 or cluster_bits > 21) return error.Refused;
        if (size == 0 or size > virtual_size_max) return error.Refused;
        if (l1_size == 0 or l1_size > l1_entries_max) return error.Refused;

        const cb: u6 = @intCast(cluster_bits);
        const cs: usize = @as(usize, 1) << cb;
        const per_l2: usize = cs / 8;

        // Check l1_size * per_l2 * cs >= size without overflow.
        const l1_bytes = std.math.mul(u64, l1_size, 8) catch return error.Refused;
        const l1_end = std.math.add(u64, l1_off, l1_bytes) catch return error.Refused;
        if (l1_end > flen) return error.Refused;

        const clusters_needed = std.math.divCeil(u64, size, cs) catch return error.Refused;
        const max_clusters = std.math.mul(u64, l1_size, per_l2) catch return error.Refused;
        if (max_clusters < clusters_needed) return error.Refused;

        return .{
            .cluster_bits = cb,
            .cluster_size = cs,
            .per_l2 = per_l2,
            .virtual_size = size,
            .l1_size = l1_size,
            .l1_offset = l1_off,
            .file_len = flen,
        };
    }
};

const Qcow2Reader = struct {
    gpa: std.mem.Allocator,
    fd: c.fd_t,
    hdr: Qcow2Header,
    l1: []u64,
    l2_raw: []u8,
    cached_l1_index: ?usize = null,
    compressed_buf: []u8,
    window: *[flate.max_window_len]u8,

    fn init(gpa: std.mem.Allocator, fd: c.fd_t) Error!Qcow2Reader {
        const hdr = try Qcow2Header.parse(fd);
        const l1_raw = try gpa.alloc(u8, @as(usize, hdr.l1_size) * 8);
        defer gpa.free(l1_raw);
        try preadExact(fd, l1_raw, hdr.l1_offset);

        const l1 = try gpa.alloc(u64, hdr.l1_size);
        errdefer gpa.free(l1);
        for (l1, 0..) |*slot, i| {
            slot.* = be64(l1_raw, i * 8);
        }

        const l2_raw = try gpa.alloc(u8, hdr.cluster_size);
        errdefer gpa.free(l2_raw);

        // Worst-case compressed cluster: cluster_size + 1 sector (512 bytes) + safety headroom.
        // We clamp to the actual available bytes in the file per cluster.
        const compressed_buf = try gpa.alloc(u8, hdr.cluster_size + 4096);
        errdefer gpa.free(compressed_buf);

        const window = try gpa.create([flate.max_window_len]u8);
        errdefer gpa.destroy(window);

        return .{
            .gpa = gpa,
            .fd = fd,
            .hdr = hdr,
            .l1 = l1,
            .l2_raw = l2_raw,
            .compressed_buf = compressed_buf,
            .window = window,
        };
    }

    fn deinit(self: *Qcow2Reader) void {
        self.gpa.destroy(self.window);
        self.gpa.free(self.compressed_buf);
        self.gpa.free(self.l2_raw);
        self.gpa.free(self.l1);
    }

    /// Reads cluster `cluster_idx` into `out` (length == `hdr.cluster_size`).
    /// Returns `false` when the cluster is unallocated or zero (caller may skip writing to a
    /// sparse file, or zero `out` if reading directly).
    fn readCluster(self: *Qcow2Reader, cluster_idx: u64, out: []u8) Error!bool {
        const l1_idx: usize = @intCast(cluster_idx / self.hdr.per_l2);
        const l2_idx: usize = @intCast(cluster_idx % self.hdr.per_l2);
        if (l1_idx >= self.l1.len) return error.Refused;

        const l2_off = self.l1[l1_idx] & 0x00FF_FFFF_FFFF_FE00;
        if (l2_off == 0) return false;
        const l2_end = std.math.add(u64, l2_off, self.hdr.cluster_size) catch return error.Refused;
        if (l2_end > self.hdr.file_len) return error.Refused;

        if (self.cached_l1_index) |cached| {
            if (cached != l1_idx) {
                try preadExact(self.fd, self.l2_raw, l2_off);
                self.cached_l1_index = l1_idx;
            }
        } else {
            try preadExact(self.fd, self.l2_raw, l2_off);
            self.cached_l1_index = l1_idx;
        }

        const e2 = be64(self.l2_raw, l2_idx * 8);
        if (e2 & (@as(u64, 1) << 62) != 0) {
            // Compressed cluster (raw deflate).
            const x: u6 = @intCast(62 - (@as(u32, self.hdr.cluster_bits) - 8));
            const off_mask: u64 = (@as(u64, 1) << x) - 1;
            const nsec_bits: u6 = @intCast(62 - @as(u32, x));
            const nsec_mask: u64 = (@as(u64, 1) << nsec_bits) - 1;
            const off = e2 & off_mask;
            const nsec = ((e2 >> x) & nsec_mask) + 1;
            const raw_len_u64 = std.math.mul(u64, nsec, 512) catch return error.Refused;
            const pad_in_sector = off & 511;
            if (raw_len_u64 <= pad_in_sector) return error.Refused;
            const comp_len_u64 = raw_len_u64 - pad_in_sector;
            if (off >= self.hdr.file_len) return error.Refused;
            const avail = @min(comp_len_u64, self.hdr.file_len - off);
            if (avail == 0 or avail > self.compressed_buf.len) {
                // Resize compressed buffer if a compressed cluster spans more sectors than usual
                // (still strictly bounded by 2 * cluster_size + 4096).
                const max_comp = self.hdr.cluster_size * 2 + 4096;
                if (avail == 0 or avail > max_comp) return error.Refused;
                const bigger = try self.gpa.realloc(self.compressed_buf, @intCast(avail));
                self.compressed_buf = bigger;
            }
            const comp_slice = self.compressed_buf[0..@intCast(avail)];
            try preadExact(self.fd, comp_slice, off);
            try inflateExact(comp_slice, out, self.window);
            return true;
        }
        // Standard zero-cluster flag (bit 0).
        if (e2 & 1 != 0) return false;

        const off = e2 & 0x00FF_FFFF_FFFF_FE00;
        if (off == 0) return false;
        const data_end = std.math.add(u64, off, self.hdr.cluster_size) catch return error.Refused;
        if (data_end > self.hdr.file_len) return error.Refused;
        try preadExact(self.fd, out, off);
        return true;
    }

    /// Reads `buf.len` bytes from virtual byte offset `voff` of the qcow2 disk.
    fn readVirtual(self: *Qcow2Reader, voff: u64, buf: []u8, scratch: []u8) Error!void {
        const end = std.math.add(u64, voff, buf.len) catch return error.Refused;
        if (end > self.hdr.virtual_size) return error.Refused;
        var pos: usize = 0;
        const cs: u64 = self.hdr.cluster_size;
        while (pos < buf.len) {
            const cur = voff + pos;
            const cidx = cur / cs;
            const in_c: usize = @intCast(cur % cs);
            const take: usize = @min(buf.len - pos, self.hdr.cluster_size - in_c);
            const has_data = try self.readCluster(cidx, scratch);
            if (has_data) {
                @memcpy(buf[pos..][0..take], scratch[in_c..][0..take]);
            } else {
                @memset(buf[pos..][0..take], 0);
            }
            pos += take;
        }
    }
};

fn inflateExact(compressed: []const u8, out: []u8, window: *[flate.max_window_len]u8) Error!void {
    var in_reader: std.Io.Reader = .fixed(compressed);
    var dec: flate.Decompress = .init(&in_reader, .raw, window);
    var filled: usize = 0;
    while (filled < out.len) {
        const n = dec.reader.readSliceShort(out[filled..]) catch return error.Refused;
        if (n == 0) return error.Refused;
        filled += n;
    }
}

/// Converts a qcow2 v3 image (`src_fd`) into a sparse raw disk (`dst_fd`). Returns the raw virtual
/// size in bytes.
pub fn qcow2ToRaw(gpa: std.mem.Allocator, src_fd: c.fd_t, dst_fd: c.fd_t) Error!u64 {
    var qr = try Qcow2Reader.init(gpa, src_fd);
    defer qr.deinit();

    const cluster = try gpa.alloc(u8, qr.hdr.cluster_size);
    defer gpa.free(cluster);

    try setFileSize(dst_fd, qr.hdr.virtual_size);
    const total_clusters = std.math.divCeil(u64, qr.hdr.virtual_size, qr.hdr.cluster_size) catch return error.Refused;
    var cidx: u64 = 0;
    while (cidx < total_clusters) : (cidx += 1) {
        const vaddr = cidx * @as(u64, qr.hdr.cluster_size);
        const has_data = try qr.readCluster(cidx, cluster);
        if (!has_data) continue;
        const write_len: usize = @intCast(@min(@as(u64, qr.hdr.cluster_size), qr.hdr.virtual_size - vaddr));
        if (allZero(cluster[0..write_len])) continue;
        try pwriteAll(dst_fd, cluster[0..write_len], vaddr);
    }
    return qr.hdr.virtual_size;
}

// ---------------------------------------------------------------------------------------------
// GPT partition table lookup
// ---------------------------------------------------------------------------------------------

const PartitionRange = struct {
    start_byte: u64,
    length_bytes: u64,
};

fn findGptPartitionFromBytes(hdr: *const [92]u8, table: []const u8, entries: u32, esize: u32, label: []const u8) Error!PartitionRange {
    if (!std.mem.eql(u8, hdr[0..8], "EFI PART")) return error.Refused;
    var found_count: usize = 0;
    var first_lba: u64 = 0;
    var last_lba: u64 = 0;
    for (0..entries) |k| {
        const e = table[k * esize ..][0..esize];
        if (allZero(e[0..16])) continue;
        if (utf16LeNameMatchesAscii(e[56..128], label)) {
            found_count += 1;
            first_lba = le64(e, 32);
            last_lba = le64(e, 40);
        }
    }
    if (found_count != 1) return error.Refused;
    if (first_lba == 0 or last_lba < first_lba) return error.Refused;
    const start_byte = std.math.mul(u64, first_lba, 512) catch return error.Refused;
    const sectors = std.math.add(u64, last_lba - first_lba, 1) catch return error.Refused;
    const length_bytes = std.math.mul(u64, sectors, 512) catch return error.Refused;
    if (length_bytes < 2048) return error.Refused;
    return .{ .start_byte = start_byte, .length_bytes = length_bytes };
}

fn utf16LeNameMatchesAscii(raw_utf16: []const u8, ascii: []const u8) bool {
    if (raw_utf16.len % 2 != 0) return false;
    var n: usize = raw_utf16.len / 2;
    while (n > 0 and le16(raw_utf16, (n - 1) * 2) == 0) : (n -= 1) {}
    if (n != ascii.len) return false;
    for (0..n) |i| {
        const unit = le16(raw_utf16, i * 2);
        if (unit != ascii[i]) return false;
    }
    return true;
}

fn parseGptHeader(hdr: *const [92]u8) Error!struct { entries_lba: u64, n: u32, esize: u32 } {
    if (!std.mem.eql(u8, hdr[0..8], "EFI PART")) return error.Refused;
    const entries_lba = le64(hdr, 72);
    const n = le32(hdr, 80);
    const esize = le32(hdr, 84);
    if (esize < 128 or esize > gpt_entry_size_max or n == 0 or n > gpt_entries_max) return error.Refused;
    return .{ .entries_lba = entries_lba, .n = n, .esize = esize };
}

/// Extracts the single GPT partition named `label` from raw disk `disk_fd` into sparse `dst_fd`.
pub fn extractRootfs(gpa: std.mem.Allocator, disk_fd: c.fd_t, dst_fd: c.fd_t, label: []const u8) Error!u64 {
    const flen = try fileSize(disk_fd);
    if (flen < 512 + 92) return error.Refused;
    var hdr: [92]u8 = undefined;
    try preadExact(disk_fd, &hdr, 512);
    const info = try parseGptHeader(&hdr);
    const table_off = std.math.mul(u64, info.entries_lba, 512) catch return error.Refused;
    const table_len = std.math.mul(usize, info.n, info.esize) catch return error.Refused;
    const table_end = std.math.add(u64, table_off, table_len) catch return error.Refused;
    if (table_end > flen) return error.Refused;

    const table = try gpa.alloc(u8, table_len);
    defer gpa.free(table);
    try preadExact(disk_fd, table, table_off);

    const part = try findGptPartitionFromBytes(&hdr, table, info.n, info.esize, label);
    const part_end = std.math.add(u64, part.start_byte, part.length_bytes) catch return error.Refused;
    if (part_end > flen) return error.Refused;

    var sb: [1024]u8 = undefined;
    try preadExact(disk_fd, &sb, part.start_byte + 1024);
    if (le16(&sb, 56) != 0xEF53) return error.Refused;

    try setFileSize(dst_fd, part.length_bytes);
    const chunk = try gpa.alloc(u8, copy_chunk_len);
    defer gpa.free(chunk);

    var off: u64 = 0;
    while (off < part.length_bytes) {
        const take: usize = @intCast(@min(@as(u64, copy_chunk_len), part.length_bytes - off));
        try preadExact(disk_fd, chunk[0..take], part.start_byte + off);
        if (!allZero(chunk[0..take])) {
            try pwriteAll(dst_fd, chunk[0..take], off);
        }
        off += take;
    }
    return part.length_bytes;
}

/// Optional progress callback for long-running disk extraction (`done_bytes` advances monotonically
/// up to `total_bytes`, the extracted partition's length in bytes).
pub const Progress = struct {
    ctx: ?*anyopaque = null,
    on_progress: ?*const fn (ctx: ?*anyopaque, done_bytes: u64, total_bytes: u64) void = null,

    fn emit(self: Progress, done_bytes: u64, total_bytes: u64) void {
        if (self.on_progress) |cb| cb(self.ctx, done_bytes, total_bytes);
    }
};

/// Extracts the GPT partition named `label` straight from qcow2 v3 `src_fd` into sparse `dst_fd`,
/// skipping every cluster outside that partition.
pub fn qcow2ExtractRootfs(gpa: std.mem.Allocator, src_fd: c.fd_t, dst_fd: c.fd_t, label: []const u8) Error!u64 {
    return qcow2ExtractRootfsWithProgress(gpa, src_fd, dst_fd, label, .{});
}

/// Same as `qcow2ExtractRootfs`, reporting processed partition bytes via `progress`.
pub fn qcow2ExtractRootfsWithProgress(
    gpa: std.mem.Allocator,
    src_fd: c.fd_t,
    dst_fd: c.fd_t,
    label: []const u8,
    progress: Progress,
) Error!u64 {
    var qr = try Qcow2Reader.init(gpa, src_fd);
    defer qr.deinit();

    const cluster = try gpa.alloc(u8, qr.hdr.cluster_size);
    defer gpa.free(cluster);

    var hdr: [92]u8 = undefined;
    try qr.readVirtual(512, &hdr, cluster);
    const info = try parseGptHeader(&hdr);
    const table_off = std.math.mul(u64, info.entries_lba, 512) catch return error.Refused;
    const table_len = std.math.mul(usize, info.n, info.esize) catch return error.Refused;
    const table = try gpa.alloc(u8, table_len);
    defer gpa.free(table);
    try qr.readVirtual(table_off, table, cluster);

    const part = try findGptPartitionFromBytes(&hdr, table, info.n, info.esize, label);
    const part_end = std.math.add(u64, part.start_byte, part.length_bytes) catch return error.Refused;
    if (part_end > qr.hdr.virtual_size) return error.Refused;

    var sb: [1024]u8 = undefined;
    try qr.readVirtual(part.start_byte + 1024, &sb, cluster);
    if (le16(&sb, 56) != 0xEF53) return error.Refused;

    try setFileSize(dst_fd, part.length_bytes);
    progress.emit(0, part.length_bytes);
    const cs: u64 = qr.hdr.cluster_size;
    const first_cluster = part.start_byte / cs;
    const last_cluster = (part_end - 1) / cs;
    var cidx = first_cluster;
    while (cidx <= last_cluster) : (cidx += 1) {
        const c_start = cidx * cs;
        const c_end = c_start + cs;
        const ov_start = @max(c_start, part.start_byte);
        const ov_end = @min(c_end, part_end);
        const has_data = try qr.readCluster(cidx, cluster);
        if (has_data) {
            const slice_off: usize = @intCast(ov_start - c_start);
            const slice_len: usize = @intCast(ov_end - ov_start);
            const slice = cluster[slice_off..][0..slice_len];
            if (!allZero(slice)) {
                try pwriteAll(dst_fd, slice, ov_start - part.start_byte);
            }
        }
        progress.emit(ov_end - part.start_byte, part.length_bytes);
    }
    return part.length_bytes;
}

// ---------------------------------------------------------------------------------------------
// Whole-disk ext4 reader, in-place /etc/fstab editor and verifier
// ---------------------------------------------------------------------------------------------

const FdBlockReader = struct {
    fd: c.fd_t,
    size: u64,

    fn reader(self: *FdBlockReader) ext4.Reader {
        return .{ .ctx = self, .read = read };
    }

    fn read(ctx: *anyopaque, b: u64, out: *ext4.Block) ext4.Error!void {
        const self: *FdBlockReader = @ptrCast(@alignCast(ctx));
        const off = std.math.mul(u64, b, ext4.block_size) catch return error.Unreadable;
        const end = std.math.add(u64, off, ext4.block_size) catch return error.Unreadable;
        if (end > self.size) return error.Unreadable;
        const got = preadAll(self.fd, out, off) catch return error.Unreadable;
        if (got != ext4.block_size) return error.Unreadable;
    }
};

fn loadInode(geo: *const ext4.Geo, reader: ext4.Reader, ino: u32) Error!ext4.Inode {
    const loc = geo.inodeLoc(ino) catch return error.Refused;
    var blk: ext4.Block = undefined;
    reader.get(loc.block, &blk) catch return error.Refused;
    return ext4.Inode.parse(blk[loc.off..][0..geo.inode_size]) catch return error.Refused;
}

fn lookupPath(geo: *const ext4.Geo, reader: ext4.Reader, path: []const u8) Error!?u32 {
    var ino: u32 = 2;
    const trimmed = std.mem.trim(u8, path, "/");
    if (trimmed.len == 0) return ino;
    var it = std.mem.splitScalar(u8, trimmed, '/');
    var ext_buf: [ext4.extents_max]ext4.Extent = undefined;
    var tree_buf: [ext4.extents_max]u64 = undefined;
    var blk: ext4.Block = undefined;
    while (it.next()) |name| {
        if (name.len == 0) continue;
        const node = try loadInode(geo, reader, ino);
        switch (node.kind()) {
            .dir => {},
            .file, .link, .other => return error.Refused,
        }
        const walked = ext4.extents(geo, &node, reader, &ext_buf, &tree_buf) catch return error.Refused;
        var next_ino: ?u32 = null;
        for (ext_buf[0..walked.extents]) |ex| {
            var b: u64 = 0;
            while (b < ex.len) : (b += 1) {
                reader.get(ex.pblk + b, &blk) catch return error.Refused;
                var dir_it: ext4.Dirents = .{ .block = &blk };
                while (dir_it.next() catch return error.Refused) |de| {
                    if (std.mem.eql(u8, de.name, name)) {
                        next_ino = de.ino;
                    }
                }
            }
        }
        ino = next_ino orelse return null;
    }
    return ino;
}

const FilePiece = struct {
    disk_offset: u64,
    len: usize,
};

/// Comments out, in place and at the exact same length, every active `/etc/fstab` line except the
/// single `/` entry. File data sits outside ext4's metadata checksums, so keeping the length
/// identical leaves the filesystem clean.
pub fn patchFstabInPlace(gpa: std.mem.Allocator, rootfs_fd: c.fd_t) Error!void {
    const flen = try fileSize(rootfs_fd);
    if (flen < 2048) return error.Refused;
    var sb: [1024]u8 = undefined;
    try preadExact(rootfs_fd, &sb, 1024);
    const incompat = le32(&sb, 0x60);
    if (incompat & ext4.incompat_recover != 0) return error.Refused;
    if (incompat & ext4.incompat_inline != 0) return error.Refused;

    var br: FdBlockReader = .{ .fd = rootfs_fd, .size = flen };
    const reader = br.reader();
    var geo = ext4.Geo.parse(gpa, &sb, reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Refused,
    };
    defer geo.deinit(gpa);

    const fstab_ino = (try lookupPath(&geo, reader, "/etc/fstab")) orelse return error.Refused;
    const node = try loadInode(&geo, reader, fstab_ino);
    switch (node.kind()) {
        .file => {},
        .dir, .link, .other => return error.Refused,
    }
    if (node.size == 0 or node.size > fstab_size_max) return error.Refused;
    const size: usize = @intCast(node.size);

    // Refuse unwritten extents explicitly (ext4.extents masks bit 15, so re-walk leaf raw length
    // or verify extents cover the file contiguously). Here we check the raw extent tree directly
    // for unwritten extents (`raw_len > 32768`) before reading, matching diskprep.py.
    try refuseUnwrittenExtents(&geo, &node, reader);

    var ext_buf: [ext4.extents_max]ext4.Extent = undefined;
    var tree_buf: [ext4.extents_max]u64 = undefined;
    const walked = ext4.extents(&geo, &node, reader, &ext_buf, &tree_buf) catch return error.Refused;
    var pieces: [ext4.extents_max]FilePiece = undefined;
    var npieces: usize = 0;
    var want: u64 = 0;
    for (ext_buf[0..walked.extents]) |ex| {
        const expected_off = std.math.mul(u64, ex.lblk, ext4.block_size) catch return error.Refused;
        if (expected_off != want) return error.Refused;
        const max_bytes = std.math.mul(u64, ex.len, ext4.block_size) catch return error.Refused;
        const rem = size - @as(usize, @intCast(want));
        if (rem == 0) break;
        const n: usize = @intCast(@min(max_bytes, rem));
        const disk_off = std.math.mul(u64, ex.pblk, ext4.block_size) catch return error.Refused;
        pieces[npieces] = .{ .disk_offset = disk_off, .len = n };
        npieces += 1;
        want += n;
    }
    if (want != size) return error.Refused;

    const data = try gpa.alloc(u8, size);
    defer gpa.free(data);
    var pos: usize = 0;
    for (pieces[0..npieces]) |p| {
        try preadExact(rootfs_fd, data[pos..][0..p.len], p.disk_offset);
        pos += p.len;
    }

    try transformFstabBytes(data);

    pos = 0;
    for (pieces[0..npieces]) |p| {
        try pwriteAll(rootfs_fd, data[pos..][0..p.len], p.disk_offset);
        pos += p.len;
    }
}

fn refuseUnwrittenExtents(geo: *const ext4.Geo, ino: *const ext4.Inode, reader: ext4.Reader) Error!void {
    if (ino.flags & ext4.extents_flag == 0) return error.Refused;
    try checkUnwrittenNode(geo, &ino.iblock, reader, ext4.depth_max + 1);
}

fn checkUnwrittenNode(geo: *const ext4.Geo, bytes: []const u8, reader: ext4.Reader, budget: u32) Error!void {
    if (budget == 0 or bytes.len < 12) return error.Refused;
    if (le16(bytes, 0) != 0xF30A) return error.Refused;
    const entries = le16(bytes, 2);
    const max = le16(bytes, 4);
    const depth = le16(bytes, 6);
    if (entries > max or 12 + 12 * @as(usize, max) > bytes.len or depth > ext4.depth_max) return error.Refused;
    for (0..entries) |i| {
        const e = bytes[12 + 12 * i ..][0..12];
        if (depth == 0) {
            const raw = le16(e, 4);
            if (raw > 32768) return error.Refused;
        } else {
            const leaf = @as(u64, le32(e, 4)) | (@as(u64, le16(e, 8)) << 32);
            if (!geo.within(leaf, 1)) return error.Refused;
            var child: ext4.Block = undefined;
            reader.get(leaf, &child) catch return error.Refused;
            try checkUnwrittenNode(geo, &child, reader, budget - 1);
        }
    }
}

/// Edits `/etc/fstab` bytes in place, commenting out every active non-root mount at the exact same
/// byte length. Refuses if the root mount count is not 1.
pub fn transformFstabBytes(data: []u8) Error!void {
    var kept: usize = 0;
    var start: usize = 0;
    while (start <= data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, start, '\n') orelse data.len;
        const line = data[start..nl];
        // Split ASCII whitespace fields (spaces, tabs, CR) to find first two columns.
        var i: usize = 0;
        while (i < line.len and isAsciiSpace(line[i])) : (i += 1) {}
        if (i < line.len and line[i] != '#') {
            const f0_start = i;
            while (i < line.len and !isAsciiSpace(line[i])) : (i += 1) {}
            _ = f0_start;
            while (i < line.len and isAsciiSpace(line[i])) : (i += 1) {}
            const f1_start = i;
            while (i < line.len and !isAsciiSpace(line[i])) : (i += 1) {}
            const f1 = line[f1_start..i];
            if (f1.len > 0) {
                if (std.mem.eql(u8, f1, "/")) {
                    kept += 1;
                } else {
                    // Replace the first byte of the line with '#' to preserve exact file length.
                    line[0] = '#';
                }
            }
        }
        if (nl == data.len) break;
        start = nl + 1;
    }
    if (kept != 1) return error.Refused;
}

fn isAsciiSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\x0b' or ch == '\x0c';
}

/// Checks that `img_fd` is a clean whole-disk ext4 filesystem starting at byte 0 with no MBR or
/// GPT remnants and with extents enabled.
pub fn checkWholeDiskExt4(gpa: std.mem.Allocator, img_fd: c.fd_t) Error!Summary {
    const flen = try fileSize(img_fd);
    if (flen < 2048) return error.Refused;
    var head: [2048]u8 = undefined;
    try preadExact(img_fd, &head, 0);
    if (head[510] == 0x55 and head[511] == 0xAA) return error.Refused;
    if (std.mem.eql(u8, head[512..520], "EFI PART")) return error.Refused;

    const sb = head[1024..2048];
    const incompat = le32(sb, 0x60);
    if (incompat & ext4.incompat_extents == 0) return error.Refused;
    if (incompat & ext4.incompat_recover != 0) return error.Refused;
    if (incompat & ext4.incompat_inline != 0) return error.Refused;

    var br: FdBlockReader = .{ .fd = img_fd, .size = flen };
    var geo = ext4.Geo.parse(gpa, sb, br.reader()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Refused,
    };
    defer geo.deinit(gpa);

    const fs_bytes = std.math.mul(u64, geo.blocks_count, ext4.block_size) catch return error.Refused;
    if (fs_bytes > flen) return error.Refused;

    var summary: Summary = .{ .blocks = geo.blocks_count, .block_size = ext4.block_size };
    const raw_label = sb[0x78..0x88];
    var len: usize = raw_label.len;
    while (len > 0 and raw_label[len - 1] == 0) : (len -= 1) {}
    @memcpy(summary.label_buf[0..len], raw_label[0..len]);
    summary.label_len = @intCast(len);
    return summary;
}

/// Returns true when `path` exists as a regular file inside the whole-disk ext4 image `img_fd`.
pub fn hasRegularFile(gpa: std.mem.Allocator, img_fd: c.fd_t, path: []const u8) Error!bool {
    const flen = try fileSize(img_fd);
    if (flen < 2048) return error.Refused;
    var sb: [1024]u8 = undefined;
    try preadExact(img_fd, &sb, 1024);
    var br: FdBlockReader = .{ .fd = img_fd, .size = flen };
    const reader = br.reader();
    var geo = ext4.Geo.parse(gpa, &sb, reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Refused,
    };
    defer geo.deinit(gpa);

    const found = (try lookupPath(&geo, reader, path)) orelse return false;
    const node = try loadInode(&geo, reader, found);
    return switch (node.kind()) {
        .file => true,
        .dir, .link, .other => false,
    };
}

/// End-to-end conversion of a verified Ubuntu qcow2 file at `qcow2_path` into a checked, flushed
/// whole-disk ext4 file at `rootfs_part_path` (with `/etc/fstab` patched to mount only `/`).
pub fn convertUbuntuQcow2(gpa: std.mem.Allocator, qcow2_path: [:0]const u8, rootfs_part_path: [:0]const u8) Error!Summary {
    return convertUbuntuQcow2WithProgress(gpa, qcow2_path, rootfs_part_path, .{});
}

/// Same as `convertUbuntuQcow2`, reporting rootfs extraction progress via `progress`.
pub fn convertUbuntuQcow2WithProgress(
    gpa: std.mem.Allocator,
    qcow2_path: [:0]const u8,
    rootfs_part_path: [:0]const u8,
    progress: Progress,
) Error!Summary {
    const src_fd = openRegular(qcow2_path, false) catch return error.IoFailed;
    defer _ = c.close(src_fd);
    const dst_fd = openRegular(rootfs_part_path, true) catch return error.IoFailed;
    defer _ = c.close(dst_fd);

    _ = try qcow2ExtractRootfsWithProgress(gpa, src_fd, dst_fd, default_rootfs_label, progress);
    try patchFstabInPlace(gpa, dst_fd);
    const summary = try checkWholeDiskExt4(gpa, dst_fd);
    try flushFd(dst_fd);
    return summary;
}

fn openRegular(path: [:0]const u8, create_rw: bool) Error!c.fd_t {
    const flags: c.O = if (create_rw)
        .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true }
    else
        .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true };
    while (true) {
        const fd = c.open(path.ptr, flags, @as(c.mode_t, 0o600));
        if (fd >= 0) return fd;
        switch (c.errno(fd)) {
            .INTR => continue,
            .NOSPC => return error.NoSpace,
            else => return error.IoFailed,
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const image = @import("image.zig");

/// Builds a synthetic ext4 image in memory containing `/etc/fstab` with `fstab_text` and an
/// optional marker file at `/etc/cloud/cloud-init.disabled`.
fn buildTestExt4(gpa: std.mem.Allocator, fstab_text: []const u8, include_cloud_disabled: bool) ![]u8 {
    const img = try gpa.alloc(u8, 64 * image.block_size);
    errdefer gpa.free(img);
    try image.format(img, true);

    // Put volume label "cloudimg-rootfs" into superblock at 0x78..0x88.
    @memcpy(img[1024 + 0x78 ..][0..15], "cloudimg-rootfs");

    // Inode 11: /etc (dir), data block 25.
    const etc_ino: u32 = 11;
    const etc_blk: u64 = 25;
    image.setInodeUsed(img, etc_ino, true);
    image.setBlockUsed(img, etc_blk, true);
    image.writeInode(img, etc_ino, 0x41ED, image.block_size, 2, etc_blk, 1, 1);
    initEmptyDirBlock(img, etc_blk, etc_ino, image.root_ino);
    try addDirEntry(img, image.root_block, etc_ino, 2, "etc");

    // Inode 12: /etc/fstab (regular file), data block 26.
    const fstab_ino: u32 = 12;
    const fstab_blk: u64 = 26;
    image.setInodeUsed(img, fstab_ino, true);
    image.setBlockUsed(img, fstab_blk, true);
    @memcpy(img[fstab_blk * image.block_size ..][0..fstab_text.len], fstab_text);
    image.writeInode(img, fstab_ino, 0x81A4, fstab_text.len, 1, fstab_blk, 1, 1);
    try addDirEntry(img, etc_blk, fstab_ino, 1, "fstab");

    if (include_cloud_disabled) {
        const cloud_ino: u32 = 13;
        const cloud_blk: u64 = 27;
        image.setInodeUsed(img, cloud_ino, true);
        image.setBlockUsed(img, cloud_blk, true);
        image.writeInode(img, cloud_ino, 0x41ED, image.block_size, 2, cloud_blk, 1, 1);
        initEmptyDirBlock(img, cloud_blk, cloud_ino, etc_ino);
        try addDirEntry(img, etc_blk, cloud_ino, 2, "cloud");

        const dis_ino: u32 = 14;
        const dis_blk: u64 = 28;
        image.setInodeUsed(img, dis_ino, true);
        image.setBlockUsed(img, dis_blk, true);
        image.writeInode(img, dis_ino, 0x81A4, 0, 1, dis_blk, 1, 1);
        try addDirEntry(img, cloud_blk, dis_ino, 1, "cloud-init.disabled");
    }

    return img;
}

fn initEmptyDirBlock(img: []u8, blk_num: u64, self_ino: u32, parent_ino: u32) void {
    const b = img[@intCast(blk_num * image.block_size)..][0..image.block_size];
    @memset(b, 0);
    std.mem.writeInt(u32, b[0..4], self_ino, .little);
    std.mem.writeInt(u16, b[4..6], 12, .little);
    b[6] = 1;
    b[7] = 2;
    b[8] = '.';
    std.mem.writeInt(u32, b[12..16], parent_ino, .little);
    std.mem.writeInt(u16, b[16..18], image.block_size - 12, .little);
    b[18] = 2;
    b[19] = 2;
    b[20] = '.';
    b[21] = '.';
}

fn addDirEntry(img: []u8, dir_blk: u64, ino: u32, ftype: u8, name: []const u8) !void {
    const b = img[@intCast(dir_blk * image.block_size)..][0..image.block_size];
    var off: usize = 0;
    while (off < image.block_size) {
        const rec = le16(b, off + 4);
        const nl = b[off + 6];
        const actual = ((8 + @as(usize, nl) + 3) / 4) * 4;
        const need = ((8 + name.len + 3) / 4) * 4;
        if (off + rec == image.block_size and rec >= actual + need) {
            std.mem.writeInt(u16, b[off + 4 ..][0..2], @intCast(actual), .little);
            const next_off = off + actual;
            std.mem.writeInt(u32, b[next_off..][0..4], ino, .little);
            std.mem.writeInt(u16, b[next_off + 4 ..][0..2], @intCast(image.block_size - next_off), .little);
            b[next_off + 6] = @intCast(name.len);
            b[next_off + 7] = ftype;
            @memcpy(b[next_off + 8 ..][0..name.len], name);
            return;
        }
        off += rec;
    }
    return error.TestUnexpectedResult;
}

/// Wraps `rootfs_bytes` inside a synthetic GPT disk (protective MBR at LBA 0, GPT at LBA 1,
/// entries at LBA 2, dummy `BOOT` partition at LBA 64..127, `cloudimg-rootfs` starting at LBA 128).
fn buildTestGptDisk(gpa: std.mem.Allocator, rootfs_bytes: []const u8) ![]u8 {
    const root_lba: u64 = 128; // 64 KiB aligned
    const root_sectors: u64 = rootfs_bytes.len / 512;
    const total_sectors: u64 = root_lba + root_sectors + 64;
    const disk = try gpa.alloc(u8, @intCast(total_sectors * 512));
    @memset(disk, 0);

    // Protective MBR signature at 510.
    disk[510] = 0x55;
    disk[511] = 0xAA;

    // GPT header at LBA 1 (byte 512).
    const hdr = disk[512..604];
    @memcpy(hdr[0..8], "EFI PART");
    std.mem.writeInt(u64, hdr[72..80], 2, .little); // entries_lba
    std.mem.writeInt(u32, hdr[80..84], 4, .little); // 4 entries
    std.mem.writeInt(u32, hdr[84..88], 128, .little); // 128 bytes/entry

    // Entry 0: dummy BOOT partition.
    const e0 = disk[2 * 512 ..][0..128];
    e0[0] = 0x11;
    std.mem.writeInt(u64, e0[32..40], 64, .little);
    std.mem.writeInt(u64, e0[40..48], 127, .little);
    writeUtf16Le(e0[56..128], "BOOT");

    // Entry 1: cloudimg-rootfs partition.
    const e1 = disk[2 * 512 + 128 ..][0..128];
    e1[0] = 0x22;
    std.mem.writeInt(u64, e1[32..40], root_lba, .little);
    std.mem.writeInt(u64, e1[40..48], root_lba + root_sectors - 1, .little);
    writeUtf16Le(e1[56..128], default_rootfs_label);

    @memcpy(disk[@intCast(root_lba * 512)..][0..rootfs_bytes.len], rootfs_bytes);
    return disk;
}

fn writeUtf16Le(dst: []u8, ascii: []const u8) void {
    @memset(dst, 0);
    for (ascii, 0..) |ch, i| {
        std.mem.writeInt(u16, dst[i * 2 ..][0..2], ch, .little);
    }
}

/// Builds a valid qcow2 v3 file with 64 KiB clusters (`cluster_bits = 16`):
/// even non-zero clusters are stored raw-deflate compressed (stored deflate blocks, valid RFC 1951
/// raw deflate), odd non-zero clusters are stored uncompressed, all-zero clusters are unallocated.
fn buildTestQcow2(gpa: std.mem.Allocator, raw_disk: []const u8) ![]u8 {
    const cluster_bits: u6 = 16;
    const cs: usize = @as(usize, 1) << cluster_bits;
    const nclusters: usize = (raw_disk.len + cs - 1) / cs;
    // Layout: cluster 0 = header, cluster 1 = L1 table, cluster 2 = L2 table, clusters 3+ = data.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, 0, cs * 3);

    // Header at offset 0.
    const h = out.items[0..112];
    @memcpy(h[0..4], "QFI\xfb");
    std.mem.writeInt(u32, h[4..8], 3, .big); // version 3
    std.mem.writeInt(u32, h[20..24], cluster_bits, .big);
    std.mem.writeInt(u64, h[24..32], raw_disk.len, .big);
    std.mem.writeInt(u32, h[36..40], 1, .big); // l1_size = 1
    std.mem.writeInt(u64, h[40..48], cs, .big); // l1_off = cluster 1
    std.mem.writeInt(u32, h[100..104], 105, .big); // hdr_len = 105 (includes compression type 0)
    h[104] = 0; // deflate

    // L1[0] points to L2 at cluster 2.
    std.mem.writeInt(u64, out.items[cs..][0..8], cs * 2, .big);

    for (0..nclusters) |ci| {
        const start = ci * cs;
        const end = @min(start + cs, raw_disk.len);
        var buf: [cs]u8 = @splat(0);
        @memcpy(buf[0 .. end - start], raw_disk[start..end]);
        if (allZero(&buf)) {
            // Unallocated / zero cluster.
            if (ci % 3 == 0) {
                // Explicit zero flag (bit 0).
                std.mem.writeInt(u64, out.items[cs * 2 + ci * 8 ..][0..8], 1, .big);
            }
            continue;
        }
        if (ci % 2 == 0) {
            // Compress as raw deflate (RFC 1951 non-compressed blocks: BFINAL + BTYPE=00 + LEN + NLEN + payload).
            // Place at a non-sector-aligned offset (+17 bytes) to exercise sub-sector offset math!
            try out.appendNTimes(gpa, 0xCC, 17);
            const comp_off: u64 = out.items.len;
            const comp = try rawDeflateStored(gpa, &buf);
            defer gpa.free(comp);
            try out.appendSlice(gpa, comp);
            // Compute nsec matching qcow2 spec: nsec * 512 - (off & 511) >= comp.len.
            const pad_in_sec = comp_off & 511;
            const nsec: u64 = (comp.len + pad_in_sec + 511) / 512;
            const total_end = comp_off + (nsec * 512 - pad_in_sec);
            if (out.items.len < total_end) {
                try out.appendNTimes(gpa, 0xAA, @intCast(total_end - out.items.len));
            }
            const x: u6 = @intCast(62 - (@as(u32, cluster_bits) - 8));
            const e2: u64 = (@as(u64, 1) << 62) | ((nsec - 1) << x) | comp_off;
            std.mem.writeInt(u64, out.items[cs * 2 + ci * 8 ..][0..8], e2, .big);
        } else {
            // Align to cluster boundary for standard uncompressed cluster.
            const rem = out.items.len % cs;
            if (rem != 0) try out.appendNTimes(gpa, 0, cs - rem);
            const off: u64 = out.items.len;
            try out.appendSlice(gpa, &buf);
            std.mem.writeInt(u64, out.items[cs * 2 + ci * 8 ..][0..8], off, .big);
        }
    }

    return out.toOwnedSlice(gpa);
}

/// Encodes `plain` as valid RFC 1951 raw deflate using stored blocks (BTYPE=00), exercising
/// `std.compress.flate.Decompress` cleanly without relying on any external compressor.
fn rawDeflateStored(gpa: std.mem.Allocator, plain: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (pos < plain.len) {
        const take: u16 = @intCast(@min(plain.len - pos, 32768));
        const final: u8 = if (pos + take == plain.len) 1 else 0;
        try out.append(gpa, final); // BFINAL | BTYPE=00
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u16, hdr[0..2], take, .little);
        std.mem.writeInt(u16, hdr[2..4], ~take, .little);
        try out.appendSlice(gpa, &hdr);
        try out.appendSlice(gpa, plain[pos..][0..take]);
        pos += take;
    }
    return out.toOwnedSlice(gpa);
}

var tmp_seq = std.atomic.Value(u64).init(1);

fn makeTmpFile(name_buf: *[128:0]u8, tag: []const u8) !struct { fd: c.fd_t, path: [:0]const u8 } {
    const seq = tmp_seq.fetchAdd(1, .monotonic);
    const pid = c.getpid();
    const path = std.mem.printSentinel(name_buf[0..128], "/tmp/ravine-dp-{s}-{d}-{d}", .{ tag, pid, seq }, 0) catch return error.IoFailed;
    const fd = try openRegular(path, true);
    return .{ .fd = fd, .path = path };
}

test "qcow2 v3 with compressed and raw clusters converts to whole-disk ext4 and patches /etc/fstab" {
    const gpa = testing.allocator;
    const fstab_in =
        \\LABEL=cloudimg-rootfs   /         ext4   discard,commit=30,errors=remount-ro  0 1
        \\LABEL=BOOT              /boot     ext4   defaults                             0 2
        \\LABEL=UEFI              /boot/efi vfat   umask=0077                           0 1
        \\# existing comment
        \\
    ;
    const ext4_img = try buildTestExt4(gpa, fstab_in, true);
    defer gpa.free(ext4_img);

    const gpt_disk = try buildTestGptDisk(gpa, ext4_img);
    defer gpa.free(gpt_disk);

    const qcow2_bytes = try buildTestQcow2(gpa, gpt_disk);
    defer gpa.free(qcow2_bytes);

    var q_buf: [128:0]u8 = undefined;
    const qf = try makeTmpFile(&q_buf, "qcow2");
    defer {
        _ = c.close(qf.fd);
        _ = c.unlink(qf.path.ptr);
    }
    try pwriteAll(qf.fd, qcow2_bytes, 0);

    // 1. Test two-step qcow2ToRaw + extractRootfs matches original GPT & ext4 bytes bit-for-bit.
    var raw_buf: [128:0]u8 = undefined;
    const rawf = try makeTmpFile(&raw_buf, "raw");
    defer {
        _ = c.close(rawf.fd);
        _ = c.unlink(rawf.path.ptr);
    }
    const raw_sz = try qcow2ToRaw(gpa, qf.fd, rawf.fd);
    try testing.expectEqual(@as(u64, gpt_disk.len), raw_sz);
    const got_raw = try gpa.alloc(u8, gpt_disk.len);
    defer gpa.free(got_raw);
    try preadExact(rawf.fd, got_raw, 0);
    try testing.expectEqualSlices(u8, gpt_disk, got_raw);

    var ext_buf: [128:0]u8 = undefined;
    const extf = try makeTmpFile(&ext_buf, "ext");
    defer {
        _ = c.close(extf.fd);
        _ = c.unlink(extf.path.ptr);
    }
    const root_sz = try extractRootfs(gpa, rawf.fd, extf.fd, default_rootfs_label);
    try testing.expectEqual(@as(u64, ext4_img.len), root_sz);
    const got_ext = try gpa.alloc(u8, ext4_img.len);
    defer gpa.free(got_ext);
    try preadExact(extf.fd, got_ext, 0);
    try testing.expectEqualSlices(u8, ext4_img, got_ext);

    // 2. Test direct single-pass convertUbuntuQcow2 (qcow2ExtractRootfs + patchFstabInPlace + check).
    var out_buf: [128:0]u8 = undefined;
    const outf = try makeTmpFile(&out_buf, "rootfs");
    _ = c.close(outf.fd);
    defer _ = c.unlink(outf.path.ptr);

    const summary = try convertUbuntuQcow2(gpa, qf.path, outf.path);
    try testing.expectEqual(@as(u64, 64), summary.blocks);
    try testing.expectEqual(@as(u32, 4096), summary.block_size);
    try testing.expectEqualStrings("cloudimg-rootfs", summary.label());

    const check_fd = try openRegular(outf.path, false);
    defer _ = c.close(check_fd);
    try testing.expect(try hasRegularFile(gpa, check_fd, "/etc/fstab"));
    try testing.expect(try hasRegularFile(gpa, check_fd, "/etc/cloud/cloud-init.disabled"));
    try testing.expect(!(try hasRegularFile(gpa, check_fd, "/etc/does-not-exist")));

    // Verify /etc/fstab kept only `/` active and commented out /boot and /boot/efi at exact length.
    var patched_fstab: [fstab_in.len]u8 = undefined;
    try preadExact(check_fd, &patched_fstab, 26 * image.block_size);
    try testing.expect(std.mem.indexOf(u8, &patched_fstab, "LABEL=cloudimg-rootfs   /") != null);
    try testing.expect(std.mem.indexOf(u8, &patched_fstab, "#ABEL=BOOT              /boot") != null);
    try testing.expect(std.mem.indexOf(u8, &patched_fstab, "#ABEL=UEFI              /boot/efi") != null);
}

test "diskprep refuses malformed qcow2, GPT with missing/duplicate rootfs, MBR/GPT remnants and bad fstab" {
    const gpa = testing.allocator;

    // Bad qcow2 magic.
    var bad_buf: [128:0]u8 = undefined;
    const badf = try makeTmpFile(&bad_buf, "badq");
    defer {
        _ = c.close(badf.fd);
        _ = c.unlink(badf.path.ptr);
    }
    var bad_bytes: [124]u8 = @splat(0);
    @memcpy(bad_bytes[0..4], "NOPE");
    try pwriteAll(badf.fd, &bad_bytes, 0);
    var out_buf: [128:0]u8 = undefined;
    const outf = try makeTmpFile(&out_buf, "out");
    defer {
        _ = c.close(outf.fd);
        _ = c.unlink(outf.path.ptr);
    }
    try testing.expectError(error.Refused, qcow2ToRaw(gpa, badf.fd, outf.fd));

    // Whole-disk ext4 check refuses MBR 0x55AA and GPT EFI PART signatures.
    const ext4_img = try buildTestExt4(gpa, "LABEL=root / ext4 defaults 0 1\n", false);
    defer gpa.free(ext4_img);

    const with_mbr = try gpa.dupe(u8, ext4_img);
    defer gpa.free(with_mbr);
    with_mbr[510] = 0x55;
    with_mbr[511] = 0xAA;
    var mbr_buf: [128:0]u8 = undefined;
    const mbrf = try makeTmpFile(&mbr_buf, "mbr");
    defer {
        _ = c.close(mbrf.fd);
        _ = c.unlink(mbrf.path.ptr);
    }
    try pwriteAll(mbrf.fd, with_mbr, 0);
    try testing.expectError(error.Refused, checkWholeDiskExt4(gpa, mbrf.fd));

    const with_gpt = try gpa.dupe(u8, ext4_img);
    defer gpa.free(with_gpt);
    @memcpy(with_gpt[512..520], "EFI PART");
    try pwriteAll(mbrf.fd, with_gpt, 0);
    try testing.expectError(error.Refused, checkWholeDiskExt4(gpa, mbrf.fd));

    // Dirty journal (`INCOMPAT_RECOVER`) is refused.
    const dirty = try gpa.dupe(u8, ext4_img);
    defer gpa.free(dirty);
    const incompat = le32(dirty[1024..2048], 0x60) | ext4.incompat_recover;
    std.mem.writeInt(u32, dirty[1024 + 0x60 ..][0..4], incompat, .little);
    try pwriteAll(mbrf.fd, dirty, 0);
    try testing.expectError(error.Refused, checkWholeDiskExt4(gpa, mbrf.fd));

    // transformFstabBytes refuses 0 or 2 root entries.
    var no_root = "/dev/vda2 /boot ext4 defaults 0 2\n".*;
    try testing.expectError(error.Refused, transformFstabBytes(&no_root));
    var two_roots = "/dev/vda / ext4 defaults 0 1\n/dev/vdb / ext4 defaults 0 1\n".*;
    try testing.expectError(error.Refused, transformFstabBytes(&two_roots));
}

test "convertUbuntuQcow2WithProgress reports monotonic progress to partition size" {
    const gpa = testing.allocator;
    const ext4_img = try buildTestExt4(gpa, "LABEL=cloudimg-rootfs / ext4 defaults 0 1\n", false);
    defer gpa.free(ext4_img);
    const gpt_disk = try buildTestGptDisk(gpa, ext4_img);
    defer gpa.free(gpt_disk);
    const qcow2_bytes = try buildTestQcow2(gpa, gpt_disk);
    defer gpa.free(qcow2_bytes);

    var q_buf: [128:0]u8 = undefined;
    const qf = try makeTmpFile(&q_buf, "prog-q");
    defer {
        _ = c.close(qf.fd);
        _ = c.unlink(qf.path.ptr);
    }
    try pwriteAll(qf.fd, qcow2_bytes, 0);

    var out_buf: [128:0]u8 = undefined;
    const outf = try makeTmpFile(&out_buf, "prog-r");
    _ = c.close(outf.fd);
    defer _ = c.unlink(outf.path.ptr);

    const Tracker = struct {
        calls: usize = 0,
        last_done: u64 = 0,
        total: u64 = 0,
        monotonic: bool = true,

        fn onProgress(raw: ?*anyopaque, done: u64, total: u64) void {
            const ptr = raw orelse return;
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.calls > 0 and (done < self.last_done or total != self.total)) {
                self.monotonic = false;
            }
            if (done > total) self.monotonic = false;
            self.calls += 1;
            self.last_done = done;
            self.total = total;
        }
    };

    var tracker: Tracker = .{};
    _ = try convertUbuntuQcow2WithProgress(gpa, qf.path, outf.path, .{
        .ctx = &tracker,
        .on_progress = Tracker.onProgress,
    });

    try testing.expect(tracker.calls >= 2);
    try testing.expect(tracker.monotonic);
    try testing.expectEqual(@as(u64, ext4_img.len), tracker.total);
    try testing.expectEqual(@as(u64, ext4_img.len), tracker.last_done);
}
