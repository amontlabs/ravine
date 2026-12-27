//! Pure-Zig ISO 9660 + Rock Ridge (`RRIP_1991A`) + Joliet (`%/E`) builder for cloud-init's
//! `cidata` NoCloud seed volume (`computer-image`, `computers-linux-main-on-a-mac`), plus the
//! `user-data` and `meta-data` generator that embeds `vm/image/guest-setup.sh`.
//!
//! Zero external tools (`hdiutil`, `mkisofs`, `genisoimage`, `python3`) are needed on a user's
//! Mac. Both Rock Ridge (`NM`/`PX`) and Joliet (`UCS-2BE`) directory trees are emitted so Linux
//! `CONFIG_ISO9660_FS=y` always sees exact lowercase `user-data` and `meta-data` filenames.

const std = @import("std");

/// Embedded single source of truth for the guest setup script (`vm/image/guest-setup.sh`).
pub const guest_setup_sh = @embedFile("guest_setup_sh");

pub const sector_size: usize = 2048;

pub const Error = error{
    InvalidName,
    InvalidInput,
    OutOfMemory,
};

pub const SeedFile = struct {
    /// Lowercase ASCII name (e.g. `"user-data"`, `"meta-data"`), <= 30 bytes.
    name: []const u8,
    /// Uppercase ISO 9660 Level-1 8.3-compatible name without `;1` (e.g. `"USER_DAT"`).
    iso_name: []const u8,
    data: []const u8,
};

/// Builds the cloud-init `#cloud-config` `user-data` for the offline base-disk prep boot.
///
/// The image signs in `ssh_pubkey_line`, the machine's own key, each line of `client_lines`, the
/// keys of the other machines the user let in (`ssh.clients.authorized`), and when
/// `ca_pubkey_line` is present, trusts that OpenSSH user CA (`TrustedUserCAKeys
/// /etc/ssh/ravine_user_ca.pub`).
///
/// Crucially, `sshd-vsock.socket` is enabled ONLY at the end of `runcmd`, AFTER `resize_rootfs`,
/// `guest-setup.sh`, and the `/dev/vda` whole-disk write-refusal layout verification have all
/// succeeded. The host can therefore treat the guest's SSH host-key handshake on `ssh.sock` as
/// proof that preparation succeeded and capture the exact host key without invoking `ssh`.
pub fn buildPrepUserData(gpa: std.mem.Allocator, ssh_pubkey_line: []const u8, client_lines: []const u8, ca_pubkey_line: ?[]const u8) Error![]u8 {
    const pubkey = std.mem.trim(u8, ssh_pubkey_line, " \t\r\n");
    try checkKeyLine(pubkey);
    const clients = std.mem.trimEnd(u8, client_lines, "\n");
    if (clients.len > 0) {
        var lines = std.mem.splitScalar(u8, clients, '\n');
        while (lines.next()) |line| try checkKeyLine(line);
    }
    const ca_pub: ?[]const u8 = if (ca_pubkey_line) |raw_ca| blk: {
        const trimmed = std.mem.trim(u8, raw_ca, " \t\r\n");
        try checkKeyLine(trimmed);
        if (!std.mem.startsWith(u8, trimmed, "ssh-ed25519 ")) return error.InvalidInput;
        break :blk trimmed;
    } else null;

    const b64_len = std.base64.standard.Encoder.calcSize(guest_setup_sh.len);
    const b64 = try gpa.alloc(u8, b64_len);
    defer gpa.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, guest_setup_sh);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa,
        \\#cloud-config
        \\users:
        \\  - name: ravine
        \\    shell: /bin/bash
        \\    lock_passwd: true
        \\    sudo: "ALL=(ALL) NOPASSWD:ALL"
        \\    ssh_authorized_keys: ["
    );
    try out.appendSlice(gpa, pubkey);
    if (clients.len > 0) {
        var lines = std.mem.splitScalar(u8, clients, '\n');
        while (lines.next()) |line| {
            try out.appendSlice(gpa, "\", \"");
            try out.appendSlice(gpa, line);
        }
    }
    try out.appendSlice(gpa,
        \\"]
        \\ssh_pwauth: false
        \\growpart: {mode: "off"}
        \\resize_rootfs: false
        \\write_files:
        \\  - path: /etc/systemd/system/sshd-vsock.socket
        \\    content: |
        \\      [Socket]
        \\      ListenStream=vsock::22
        \\      Accept=yes
        \\      [Install]
        \\      WantedBy=sockets.target
        \\  - path: /etc/systemd/system/sshd-vsock@.service
        \\    content: |
        \\      [Service]
        \\      ExecStart=-/usr/sbin/sshd -i
        \\      StandardInput=socket
        \\
    );
    if (ca_pub) |ca| {
        try out.appendSlice(gpa, "  - path: /etc/ssh/ravine_user_ca.pub\n    permissions: \"0644\"\n    content: |\n      ");
        try out.appendSlice(gpa, ca);
        try out.appendSlice(gpa,
            \\
            \\  - path: /etc/ssh/sshd_config.d/99-ravine-ca.conf
            \\    permissions: "0644"
            \\    content: |
            \\      TrustedUserCAKeys /etc/ssh/ravine_user_ca.pub
            \\
        );
    }
    try out.appendSlice(gpa,
        \\  - path: /run/ravine-guest-setup.sh
        \\    permissions: "0700"
        \\    encoding: b64
        \\    content: "
    );
    try out.appendSlice(gpa, b64);
    try out.appendSlice(gpa,
        \\"
        \\  - path: /run/ravine-prep.sh
        \\    permissions: "0700"
        \\    content: |
        \\      #!/bin/bash
        \\      set -euo pipefail
        \\      # Grow whole-disk ext4 online via EXT4_IOC_RESIZE_FS on `/` (works with
        \\      # CONFIG_BLK_DEV_WRITE_MOUNTED=n, whereas resize2fs opens /dev/vda O_RDWR).
        \\      python3 -c '
        \\      import fcntl, os, struct
        \\      dev_fd = os.open("/dev/vda", os.O_RDONLY)
        \\      try:
        \\          dev_bytes = struct.unpack("<Q", fcntl.ioctl(dev_fd, 0x80081272, b"\x00" * 8))[0]
        \\      finally:
        \\          os.close(dev_fd)
        \\      st = os.statvfs("/")
        \\      target_blocks = dev_bytes // st.f_frsize
        \\      if target_blocks > st.f_blocks:
        \\          root_fd = os.open("/", os.O_RDONLY)
        \\          try:
        \\              fcntl.ioctl(root_fd, 0x40086610, struct.pack("<Q", target_blocks))
        \\          finally:
        \\              os.close(root_fd)
        \\      '
        \\      systemctl daemon-reload
        \\      systemctl enable sshd-vsock.socket
        \\      /bin/bash /run/ravine-guest-setup.sh
        \\      src="$(findmnt -no SOURCE /)"
        \\      [ "$src" = /dev/vda ]
        \\      if ls /sys/block/vda/ | grep -q '^vda[0-9]'; then exit 1; fi
        \\      if sh -c 'exec 3>>/dev/vda' 2>/dev/null; then exit 1; fi
        \\      if losetup -f --show /dev/vda >/dev/null 2>&1; then exit 1; fi
        \\      if [ -e /proc/config.gz ] && zcat /proc/config.gz | grep -q '^CONFIG_BLK_DEV_WRITE_MOUNTED=y'; then exit 1; fi
        \\      [ -f /etc/ssh/ssh_host_ed25519_key ] || ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
        \\      # Offline prep has no NIC; cancel wait-online so ACPI shutdown does not stall 90 s.
        \\      systemctl kill --signal=SIGKILL systemd-networkd-wait-online.service 2>/dev/null || true
        \\      rm -f /run/ravine-guest-setup.sh /run/ravine-prep.sh
        \\      sync
        \\      systemctl start sshd-vsock.socket
        \\runcmd:
        \\  - [/bin/bash, /run/ravine-prep.sh]
        \\
    );

    return out.toOwnedSlice(gpa);
}

/// Holds a public key line to what the setup writes between double quotes as it is: printable,
/// and no quote or backslash.
fn checkKeyLine(line: []const u8) Error!void {
    if (line.len == 0) return error.InvalidInput;
    for (line) |ch| {
        if (ch < 0x20 or ch > 0x7e or ch == '"' or ch == '\\') return error.InvalidInput;
    }
}

/// Builds the cloud-init `meta-data` YAML using a unique hex instance id.
pub fn buildPrepMetaData(gpa: std.mem.Allocator, instance_hex: []const u8) Error![]u8 {
    if (instance_hex.len == 0 or instance_hex.len > 64) return error.InvalidInput;
    return std.fmt.allocPrint(gpa, "instance-id: ravine-base-{s}\nlocal-hostname: ravine\n", .{instance_hex});
}

/// Builds a complete ISO 9660 + Rock Ridge + Joliet `cidata` volume containing `user-data` and
/// `meta-data`.
pub fn buildCidIso(gpa: std.mem.Allocator, user_data: []const u8, meta_data: []const u8) Error![]u8 {
    const files = [_]SeedFile{
        .{ .name = "meta-data", .iso_name = "META_DAT", .data = meta_data },
        .{ .name = "user-data", .iso_name = "USER_DAT", .data = user_data },
    };
    return buildIso(gpa, "cidata", &files);
}

/// Builds an ISO 9660 image with volume label `volume_id` holding `files` in its root directory.
/// Sector map:
///   0..15 : System Area (zeroed)
///   16    : Primary Volume Descriptor (ISO 9660 + Rock Ridge root dir at sector 21)
///   17    : Supplementary Volume Descriptor (Joliet UCS-2BE root dir at sector 22)
///   18    : Volume Descriptor Set Terminator
///   19    : Primary L-Path Table
///   20    : Primary M-Path Table
///   21    : Primary + Rock Ridge Root Directory (1 sector)
///   22    : Joliet Root Directory (1 sector)
///   23    : Joliet L-Path Table
///   24    : Joliet M-Path Table
///   25..  : File extents, each padded to 2048-byte sector boundary
pub fn buildIso(gpa: std.mem.Allocator, volume_id: []const u8, files: []const SeedFile) Error![]u8 {
    if (volume_id.len == 0 or volume_id.len > 16) return error.InvalidName;
    if (files.len == 0 or files.len > 16) return error.InvalidInput;

    const pvd_lba: u32 = 16;
    const svd_lba: u32 = 17;
    const term_lba: u32 = 18;
    const pt_l_lba: u32 = 19;
    const pt_m_lba: u32 = 20;
    const root_lba: u32 = 21;
    const j_root_lba: u32 = 22;
    const j_pt_l_lba: u32 = 23;
    const j_pt_m_lba: u32 = 24;
    const first_file_lba: u32 = 25;

    var file_lbas: [16]u32 = undefined;
    var cur_lba: u32 = first_file_lba;
    for (files, 0..) |f, i| {
        if (f.name.len == 0 or f.name.len > 64 or f.iso_name.len == 0 or f.iso_name.len > 12) return error.InvalidName;
        file_lbas[i] = cur_lba;
        const sectors: u32 = @intCast(@max((f.data.len + sector_size - 1) / sector_size, 1));
        cur_lba += sectors;
    }
    const total_sectors: u32 = cur_lba;
    const total_bytes: usize = @as(usize, total_sectors) * sector_size;

    const img = try gpa.alloc(u8, total_bytes);
    errdefer gpa.free(img);
    @memset(img, 0);

    try writePrimaryRootDir(sectorSlice(img, root_lba), root_lba, files, file_lbas[0..files.len]);
    try writeJolietRootDir(sectorSlice(img, j_root_lba), j_root_lba, files, file_lbas[0..files.len]);
    writePathTable(sectorSlice(img, pt_l_lba), root_lba, .little);
    writePathTable(sectorSlice(img, pt_m_lba), root_lba, .big);
    writePathTable(sectorSlice(img, j_pt_l_lba), j_root_lba, .little);
    writePathTable(sectorSlice(img, j_pt_m_lba), j_root_lba, .big);
    try writeVolumeDescriptor(sectorSlice(img, pvd_lba), .primary, volume_id, total_sectors, pt_l_lba, pt_m_lba, root_lba);
    try writeVolumeDescriptor(sectorSlice(img, svd_lba), .joliet, volume_id, total_sectors, j_pt_l_lba, j_pt_m_lba, j_root_lba);
    {
        const term = sectorSlice(img, term_lba);
        term[0] = 255;
        @memcpy(term[1..6], "CD001");
        term[6] = 1;
    }

    // Copy file payloads into their sector extents.
    for (files, 0..) |f, i| {
        const off = @as(usize, file_lbas[i]) * sector_size;
        @memcpy(img[off..][0..f.data.len], f.data);
    }

    return img;
}

fn sectorSlice(img: []u8, lba: u32) *[sector_size]u8 {
    return img[@as(usize, lba) * sector_size ..][0..sector_size];
}

fn writeBoth16(dst: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, dst[off..][0..2], v, .little);
    std.mem.writeInt(u16, dst[off + 2 ..][0..2], v, .big);
}

fn writeBoth32(dst: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, dst[off..][0..4], v, .little);
    std.mem.writeInt(u32, dst[off + 4 ..][0..4], v, .big);
}

fn writePaddedAscii(dst: []u8, text: []const u8) void {
    @memset(dst, ' ');
    const n = @min(dst.len, text.len);
    @memcpy(dst[0..n], text[0..n]);
}

fn writePaddedUcs2Be(dst: []u8, ascii: []const u8) void {
    var i: usize = 0;
    while (i + 1 < dst.len) : (i += 2) {
        const ch: u16 = if (i / 2 < ascii.len) ascii[i / 2] else ' ';
        std.mem.writeInt(u16, dst[i..][0..2], ch, .big);
    }
}

fn writeDate17(dst: []u8) void {
    @memcpy(dst[0..16], "2026120800000000");
    dst[16] = 0;
}

fn writeDirDate7(dst: []u8) void {
    // 2026-12-08 00:00:00 UTC (years since 1900 = 126).
    dst[0] = 126;
    dst[1] = 12;
    dst[2] = 8;
    dst[3] = 0;
    dst[4] = 0;
    dst[5] = 0;
    dst[6] = 0;
}

/// Which of the two trees a volume descriptor names: the ISO 9660 one, whose texts are ASCII, or
/// Joliet's, whose texts are UCS-2.
const Volume = enum { primary, joliet };

fn writeVolumeDescriptor(sec: *[sector_size]u8, volume: Volume, vol_id: []const u8, total_sectors: u32, pt_l: u32, pt_m: u32, root_lba: u32) Error!void {
    const text = switch (volume) {
        .primary => &writePaddedAscii,
        .joliet => &writePaddedUcs2Be,
    };
    sec[0] = switch (volume) {
        .primary => 1,
        .joliet => 2,
    };
    @memcpy(sec[1..6], "CD001");
    sec[6] = 1;
    text(sec[8..40], "LINUX");
    text(sec[40..72], vol_id);
    writeBoth32(sec, 80, total_sectors);
    switch (volume) {
        .primary => {},
        // Joliet Level 3 UCS-2 escape sequence.
        .joliet => @memcpy(sec[88..91], "%/E"),
    }
    writeBoth16(sec, 120, 1); // volume set size
    writeBoth16(sec, 124, 1); // volume sequence number
    writeBoth16(sec, 128, sector_size);
    writeBoth32(sec, 132, 10); // path table size (root entry only)
    std.mem.writeInt(u32, sec[140..144], pt_l, .little);
    std.mem.writeInt(u32, sec[148..152], pt_m, .big);
    _ = try writeDirRecord(sec[156..190], root_lba, sector_size, directory, &.{0x00}, &.{});
    text(sec[190..318], "");
    for ([_]usize{ 318, 446, 574 }) |at| text(sec[at..][0..128], "RAVINE"); // publisher, preparer, application
    for ([_]usize{ 702, 739, 776 }) |at| text(sec[at..][0..37], "");
    writeDate17(sec[813..830]);
    writeDate17(sec[830..847]);
    for ([_]usize{ 847, 864 }) |at| {
        @memset(sec[at..][0..16], '0'); // no expiry, effective at once
        sec[at + 16] = 0;
    }
    sec[881] = 1; // file structure version
}

fn writePathTable(sec: *[sector_size]u8, root_lba: u32, endian: std.builtin.Endian) void {
    sec[0] = 1; // length of dir identifier; the root's is one zero byte, padded to two
    std.mem.writeInt(u32, sec[2..6], root_lba, endian);
    std.mem.writeInt(u16, sec[6..8], 1, endian);
}

/// Writes the Primary + Rock Ridge root directory records (`.`, `..`, and each file with SUSP
/// `PX` + `NM` entries so Linux `isofs` sees exact lowercase names).
fn writePrimaryRootDir(sec: *[sector_size]u8, root_lba: u32, files: []const SeedFile, lbas: []const u32) Error!void {
    var pos: usize = 0;
    // `.` entry with SUSP SP + PX + ER ("RRIP_1991A").
    var dot_su: [160]u8 = undefined;
    var su_len: usize = 0;
    // SP (System Use Sharing Protocol Indicator)
    dot_su[su_len..][0..7].* = .{ 'S', 'P', 7, 1, 0xBE, 0xEF, 0 };
    su_len += 7;
    // PX (POSIX attributes: 040555 dir, nlink=2, uid=0, gid=0)
    su_len += writePx(dot_su[su_len..], 0o040555, 2, 1);
    // ER (Extension Reference: RRIP_1991A), its texts short so that the record stays under 255 bytes.
    const id = "RRIP_1991A";
    const about = "ROCK RIDGE";
    const source = "IEEE P1282";
    const er = [_]u8{ 'E', 'R', 8 + id.len + about.len + source.len, 1, id.len, about.len, source.len, 1 } ++ id ++ about ++ source;
    @memcpy(dot_su[su_len..][0..er.len], er);
    su_len += er.len;

    pos += try writeDirRecord(sec[pos..], root_lba, sector_size, directory, &.{0x00}, dot_su[0..su_len]);

    // `..` entry with PX.
    var ddot_su: [48]u8 = undefined;
    const ddot_su_len = writePx(&ddot_su, 0o040555, 2, 1);
    pos += try writeDirRecord(sec[pos..], root_lba, sector_size, directory, &.{0x01}, ddot_su[0..ddot_su_len]);

    // File entries (with ISO 9660 `NAME;1` plus Rock Ridge `PX` + `NM` for exact lowercase name).
    for (files, 0..) |f, i| {
        var iso_id: [16]u8 = undefined;
        const iso_len = f.iso_name.len + 2;
        @memcpy(iso_id[0..f.iso_name.len], f.iso_name);
        iso_id[f.iso_name.len] = ';';
        iso_id[f.iso_name.len + 1] = '1';

        var su: [128]u8 = undefined;
        var sl: usize = 0;
        sl += writePx(su[sl..], 0o100444, 1, @intCast(i + 2));
        // NM (Alternate Name)
        const nm_len = 5 + f.name.len;
        su[sl] = 'N';
        su[sl + 1] = 'M';
        su[sl + 2] = @intCast(nm_len);
        su[sl + 3] = 1; // version
        su[sl + 4] = 0; // flags
        @memcpy(su[sl + 5 ..][0..f.name.len], f.name);
        sl += nm_len;

        pos += try writeDirRecord(sec[pos..], lbas[i], @intCast(f.data.len), 0x00, iso_id[0..iso_len], su[0..sl]);
    }
}

fn writePx(dst: []u8, mode: u32, nlink: u32, ino: u32) usize {
    // RRIP 1.12 PX entry = 44 bytes (with inode serial number).
    dst[0] = 'P';
    dst[1] = 'X';
    dst[2] = 44;
    dst[3] = 1;
    writeBoth32(dst, 4, mode);
    writeBoth32(dst, 12, nlink);
    writeBoth32(dst, 20, 0); // uid
    writeBoth32(dst, 28, 0); // gid
    writeBoth32(dst, 36, ino);
    return 44;
}

/// Writes the Joliet root directory records (`.`, `..`, and each file encoded in UCS-2BE).
fn writeJolietRootDir(sec: *[sector_size]u8, root_lba: u32, files: []const SeedFile, lbas: []const u32) Error!void {
    var pos: usize = 0;
    pos += try writeDirRecord(sec[pos..], root_lba, sector_size, directory, &.{0x00}, &.{});
    pos += try writeDirRecord(sec[pos..], root_lba, sector_size, directory, &.{0x01}, &.{});
    for (files, 0..) |f, i| {
        var ucs: [132]u8 = undefined;
        const ulen = (f.name.len + 2) * 2;
        for (f.name, 0..) |ch, k| {
            std.mem.writeInt(u16, ucs[k * 2 ..][0..2], ch, .big);
        }
        std.mem.writeInt(u16, ucs[f.name.len * 2 ..][0..2], ';', .big);
        std.mem.writeInt(u16, ucs[(f.name.len + 1) * 2 ..][0..2], '1', .big);
        pos += try writeDirRecord(sec[pos..], lbas[i], @intCast(f.data.len), 0x00, ucs[0..ulen], &.{});
    }
}

/// A directory record's flags for a directory.
const directory: u8 = 0x02;

fn writeDirRecord(dst: []u8, lba: u32, data_len: u32, flags: u8, name: []const u8, su: []const u8) Error!usize {
    const pad_after_name: usize = if (name.len % 2 == 0) 1 else 0;
    var rec_len = 33 + name.len + pad_after_name + su.len;
    if (rec_len % 2 != 0) rec_len += 1;
    if (rec_len > 255 or rec_len > dst.len) return error.InvalidInput;
    @memset(dst[0..rec_len], 0);
    dst[0] = @intCast(rec_len);
    writeBoth32(dst, 2, lba);
    writeBoth32(dst, 10, data_len);
    writeDirDate7(dst[18..25]);
    dst[25] = flags;
    writeBoth16(dst, 28, 1);
    dst[32] = @intCast(name.len);
    @memcpy(dst[33..][0..name.len], name);
    @memcpy(dst[33 + name.len + pad_after_name ..][0..su.len], su);
    return rec_len;
}

const testing = std.testing;

test "cidata ISO 9660 image carries valid PVD, Joliet SVD, Rock Ridge NM entries and exact payloads" {
    const gpa = testing.allocator;
    const ud = try buildPrepUserData(gpa, "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey ravine-base\n", "", null);
    defer gpa.free(ud);
    const md = try buildPrepMetaData(gpa, "0123456789abcdef");
    defer gpa.free(md);

    try testing.expect(std.mem.startsWith(u8, ud, "#cloud-config\n"));
    try testing.expect(std.mem.indexOf(u8, ud, "/run/ravine-guest-setup.sh") != null);
    try testing.expect(std.mem.indexOf(u8, ud, "/run/ravine-prep.sh") != null);
    // sshd-vsock.socket must be enabled before guest-setup (which checks is-enabled) and started
    // only after guest-setup and layout verification succeed under `set -euo pipefail`.
    const enable_pos = std.mem.indexOf(u8, ud, "systemctl enable sshd-vsock.socket").?;
    const setup_pos = std.mem.indexOf(u8, ud, "/bin/bash /run/ravine-guest-setup.sh").?;
    const layout_pos = std.mem.indexOf(u8, ud, "findmnt -no SOURCE /").?;
    const start_pos = std.mem.indexOf(u8, ud, "systemctl start sshd-vsock.socket").?;
    try testing.expect(enable_pos < setup_pos and setup_pos < layout_pos and layout_pos < start_pos);

    const iso = try buildCidIso(gpa, ud, md);
    defer gpa.free(iso);
    try testing.expectEqual(@as(usize, 0), iso.len % sector_size);

    // Verify PVD at sector 16.
    const pvd = iso[16 * sector_size ..][0..sector_size];
    try testing.expectEqual(@as(u8, 1), pvd[0]);
    try testing.expectEqualStrings("CD001", pvd[1..6]);
    try testing.expectEqualStrings("cidata", std.mem.trimEnd(u8, pvd[40..72], " "));

    // Verify Joliet SVD at sector 17.
    const svd = iso[17 * sector_size ..][0..sector_size];
    try testing.expectEqual(@as(u8, 2), svd[0]);
    try testing.expectEqualStrings("CD001", svd[1..6]);
    try testing.expectEqualStrings("%/E", svd[88..91]);

    // Verify Terminator at sector 18.
    const term = iso[18 * sector_size ..][0..sector_size];
    try testing.expectEqual(@as(u8, 255), term[0]);
    try testing.expectEqualStrings("CD001", term[1..6]);

    // Walk Primary + Rock Ridge root dir (sector 21) and verify exact file bytes for meta-data & user-data.
    const rr = iso[21 * sector_size ..][0..sector_size];
    var off: usize = 0;
    var found_ud = false;
    var found_md = false;
    while (off < sector_size and rr[off] != 0) {
        const rec_len = rr[off];
        const rec = rr[off..][0..rec_len];
        const lba = std.mem.readInt(u32, rec[2..6], .little);
        const size = std.mem.readInt(u32, rec[10..14], .little);
        const id_len = rec[32];
        const su_off = 33 + id_len + (if (id_len % 2 == 0) @as(usize, 1) else 0);
        // Scan SUSP entries for NM.
        var sp = su_off;
        while (sp + 4 <= rec_len) {
            const sig = rec[sp..][0..2];
            const elen = rec[sp + 2];
            if (elen < 4 or sp + elen > rec_len) break;
            if (std.mem.eql(u8, sig, "NM") and elen >= 5) {
                const nm = rec[sp + 5 .. sp + elen];
                const payload = iso[@as(usize, lba) * sector_size ..][0..size];
                if (std.mem.eql(u8, nm, "user-data")) {
                    try testing.expectEqualSlices(u8, ud, payload);
                    found_ud = true;
                } else if (std.mem.eql(u8, nm, "meta-data")) {
                    try testing.expectEqualSlices(u8, md, payload);
                    found_md = true;
                }
            }
            sp += elen;
        }
        off += rec_len;
    }
    try testing.expect(found_ud);
    try testing.expect(found_md);
}

test "the image signs in the machine's own key and each key of another machine let in, and no line that would end its quotes" {
    const gpa = testing.allocator;
    const own = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwnKey ravine-base\n";
    {
        const ud = try buildPrepUserData(gpa, own, "", null);
        defer gpa.free(ud);
        try testing.expect(std.mem.indexOf(u8, ud, "    ssh_authorized_keys: [\"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwnKey ravine-base\"]\n") != null);
        try testing.expect(std.mem.indexOf(u8, ud, "/etc/ssh/ravine_user_ca.pub") == null);
        try testing.expect(std.mem.indexOf(u8, ud, "TrustedUserCAKeys") == null);
    }
    {
        const ud = try buildPrepUserData(gpa, own, "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMac\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMini\n", null);
        defer gpa.free(ud);
        try testing.expect(std.mem.indexOf(u8, ud, "    ssh_authorized_keys: [\"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwnKey ravine-base\", \"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMac\", \"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMini\"]\n") != null);
        // The keys are the only users' keys of the setup, and the rest of it is as without them.
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, ud, "ssh_authorized_keys"));
        try testing.expect(std.mem.indexOf(u8, ud, "\nssh_pwauth: false\n") != null);
    }
    {
        const ca = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICaKey ravine-user-ca\n";
        const ud = try buildPrepUserData(gpa, own, "", ca);
        defer gpa.free(ud);
        try testing.expect(std.mem.indexOf(u8, ud, "  - path: /etc/ssh/ravine_user_ca.pub\n    permissions: \"0644\"\n    content: |\n      ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICaKey ravine-user-ca\n") != null);
        try testing.expect(std.mem.indexOf(u8, ud, "  - path: /etc/ssh/sshd_config.d/99-ravine-ca.conf\n    permissions: \"0644\"\n    content: |\n      TrustedUserCAKeys /etc/ssh/ravine_user_ca.pub\n") != null);
    }
    for ([_][]const u8{
        "ssh-ed25519 AAAA\"]\nruncmd: [evil]",
        "ssh-ed25519 AAAA\\",
        "ssh-ed25519 AAAA\n\nssh-ed25519 BBBB",
        "ssh-ed25519 AAAA\tx",
        "ssh-ed25519 AAAA\r",
    }) |hostile| try testing.expectError(error.InvalidInput, buildPrepUserData(gpa, own, hostile, null));
    for ([_][]const u8{
        "",
        "ssh-rsa AAAA ravine-user-ca",
        "ssh-ed25519 AAAA\nssh-ed25519 BBBB",
        "ssh-ed25519 AAAA\"",
        "ssh-ed25519 AAAA\\",
    }) |hostile_ca| try testing.expectError(error.InvalidInput, buildPrepUserData(gpa, own, "", hostile_ca));
    try testing.expectError(error.InvalidInput, buildPrepUserData(gpa, "", "", null));
    try testing.expectError(error.InvalidInput, buildPrepUserData(gpa, "ssh-ed25519 AAAA\"", "", null));
}

test "the guest setup writes the forwarder of the Mac's granted ports and its hardened unit, and enables the unit" {
    const setup = guest_setup_sh;
    const script_at = std.mem.indexOf(u8, setup, "cat > /usr/local/sbin/ravine-mac-services <<'S'").?;
    const unit_at = std.mem.indexOf(u8, setup, "cat > /etc/systemd/system/ravine-mac-services.service <<'U'").?;
    const enable_at = std.mem.indexOf(u8, setup, "systemctl enable ravine-callback.service ravine-ports.service ravine-ca-install.service ravine-env-sync.service ravine-mac-services.service").?;
    try testing.expect(script_at < unit_at and unit_at < enable_at);
    const script = setup[script_at..unit_at];
    // The grant list is read from vsock port 2207, a connection goes to 2206 behind the frame RVHS.
    try testing.expect(std.mem.indexOf(u8, script, "LIST_PORT = 2207") != null);
    try testing.expect(std.mem.indexOf(u8, script, "SERVICE_PORT = 2206") != null);
    try testing.expect(std.mem.indexOf(u8, script, "b\"RVHS\" + struct.pack(\">H\", port)") != null);
    try testing.expect(std.mem.indexOf(u8, script, "\"127.0.0.1\"") != null and std.mem.indexOf(u8, script, "\"::1\"") != null);
    // The unit runs it without privilege, as the other forwarder of the computer is run.
    const unit = setup[unit_at..enable_at];
    for ([_][]const u8{ "ExecStart=/usr/local/sbin/ravine-mac-services", "User=nobody", "Group=nogroup", "NoNewPrivileges=yes", "CapabilityBoundingSet=", "ProtectSystem=strict", "ProtectHome=yes", "PrivateTmp=yes", "WantedBy=multi-user.target" }) |line| {
        try testing.expect(std.mem.indexOf(u8, unit, line) != null);
    }
    // Setup fails, under `set -e`, when the unit is not enabled.
    try testing.expect(std.mem.indexOf(u8, setup, "systemctl is-enabled sshd-vsock.socket ravine-fork-identity.service ravine-callback.service ravine-ports.service ravine-ca-install.service ravine-env-sync.service ravine-mac-services.service") != null);
}

/// Runs the forwarder's own `forward`, as `vm/image/guest-setup.sh` writes it, over loopback TCP:
/// one socket pair stands for the guest program and its connection, another for the Mac's end of
/// the service channel, which `dial_mac` hands out. Prints one line per case that holds.
const forwarder_cases_py =
    \\import socket, sys, threading
    \\ns = {"__name__": "ravine_mac_services"}
    \\exec(compile(sys.stdin.read(), "ravine-mac-services", "exec"), ns)
    \\
    \\def pair():
    \\    ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    \\    ls.bind(("127.0.0.1", 0))
    \\    ls.listen(1)
    \\    a = socket.create_connection(ls.getsockname())
    \\    b, _ = ls.accept()
    \\    ls.close()
    \\    return a, b
    \\
    \\def start(mac_pair=pair, linger=30):
    \\    # As long as no case takes, but where the forwarder is to let go by itself.
    \\    ns["LINGER"] = linger
    \\    app, conn = pair()
    \\    mac, up = mac_pair()
    \\    ns["dial_mac"] = lambda port: up
    \\    slots = threading.BoundedSemaphore(1)
    \\    slots.acquire()
    \\    t = threading.Thread(target=ns["forward"], args=(conn, 11434, slots), daemon=True)
    \\    t.start()
    \\    for s in (app, mac):
    \\        s.settimeout(10)
    \\    return app, mac, slots, t
    \\
    \\def read_all(s):
    \\    out = b""
    \\    while True:
    \\        chunk = s.recv(65536)
    \\        if not chunk:
    \\            return out
    \\        out += chunk
    \\
    \\def ended(slots, t):
    \\    t.join(10)
    \\    return not t.is_alive() and slots.acquire(blocking=False)
    \\
    \\# The Mac ends the call (an idle limit, a refusal, a cut) while the guest keeps its socket open.
    \\app, mac, slots, t = start(linger=0.2)
    \\app.sendall(b"GET /api/tags")
    \\assert mac.recv(64) == b"GET /api/tags"
    \\mac.sendall(b"reply")
    \\mac.close()
    \\assert read_all(app) == b"reply", "the guest did not read the reply and its end"
    \\assert ended(slots, t), "a closed Mac side left the forwarder slot held"
    \\print("mac-close-frees-slot")
    \\app.close()
    \\
    \\# The guest shuts its write half after its request: the Mac reads the request whole, and the
    \\# guest the whole reply.
    \\app, mac, slots, t = start()
    \\app.sendall(b"POST /api/chat")
    \\app.shutdown(socket.SHUT_WR)
    \\assert read_all(mac) == b"POST /api/chat", "the guest's half-close did not reach the Mac as the end of its request"
    \\big = bytes(range(256)) * 8192
    \\def reply():
    \\    mac.sendall(big)
    \\    mac.close()
    \\sender = threading.Thread(target=reply, daemon=True)
    \\sender.start()
    \\assert read_all(app) == big, "the guest did not read the whole reply after its half-close"
    \\sender.join(3)
    \\assert ended(slots, t), "the forwarder slot was held after both sides ended"
    \\print("guest-half-close-reads-reply")
    \\app.close()
    \\
    \\# The Mac takes no more of a request, and answers it: a guest that sends all before it reads comes
    \\# to the answer.
    \\class TakesNoMore(socket.socket):
    \\    def sendall(self, data):
    \\        raise BrokenPipeError
    \\def refusing():
    \\    mac, up = pair()
    \\    return mac, TakesNoMore(fileno=up.detach())
    \\app, mac, slots, t = start(refusing)
    \\app.sendall(big)
    \\mac.sendall(b"413 too big")
    \\mac.close()
    \\assert read_all(app) == b"413 too big", "the guest did not read why its request was refused"
    \\app.shutdown(socket.SHUT_WR)
    \\assert ended(slots, t), "a refused request left the forwarder slot held"
    \\print("refused-upload-reads-answer")
    \\app.close()
    \\
    \\# The Mac answers and closes while the guest is still sending: the guest sends the rest, and its
    \\# connection ends as any other does.
    \\app, mac, slots, t = start(refusing)
    \\app.sendall(b"POST /api/chat")
    \\mac.sendall(b"413 too big")
    \\mac.close()
    \\assert app.recv(64) == b"413 too big", "the answer was not passed on"
    \\assert app.recv(64) == b"", "the end of the answer was not passed on"
    \\app.sendall(big)
    \\app.shutdown(socket.SHUT_WR)
    \\assert ended(slots, t), "a guest that sent all left the forwarder slot held"
    \\print("answered-upload-sent-whole")
    \\app.close()
    \\
    \\# A guest that never stops sending is let go all the same.
    \\app, mac, slots, t = start(refusing, 0.2)
    \\mac.close()
    \\def endless():
    \\    try:
    \\        while True:
    \\            app.sendall(big)
    \\    except OSError:
    \\        pass
    \\threading.Thread(target=endless, daemon=True).start()
    \\assert ended(slots, t), "a guest that sends without end keeps the forwarder slot"
    \\print("endless-upload-let-go")
    \\app.close()
;

/// The script `path` that `vm/image/guest-setup.sh` writes in the computer.
fn guestScript(comptime path: []const u8) []const u8 {
    const start = "cat > " ++ path ++ " <<'S'\n";
    const at = std.mem.indexOf(u8, guest_setup_sh, start).? + start.len;
    return guest_setup_sh[at .. std.mem.indexOfPos(u8, guest_setup_sh, at, "\nS\n").? + 1];
}

/// Runs `cases` with python3, given the guest's `script` on its standard input: each of `lines` is
/// printed by a case that holds.
fn expectCases(script: []const u8, cases: []const u8, lines: []const []const u8) !void {
    const fixture = @import("import/fixture_test.zig");
    const r = try fixture.run(testing.allocator, &.{ "python3", "-I", "-c", cases }, script, null);
    defer testing.allocator.free(r.out);
    errdefer std.debug.print("the cases exited {d}:\n{s}\n", .{ r.code, r.out });
    try testing.expectEqual(@as(u8, 0), r.code);
    for (lines) |line| try testing.expect(std.mem.indexOf(u8, r.out, line) != null);
}

test "the forwarder frees its slot once the Mac closes, though the guest holds its socket open, and a guest's half-close still reads the whole reply" {
    try expectCases(guestScript("/usr/local/sbin/ravine-mac-services"), forwarder_cases_py, &.{ "mac-close-frees-slot\n", "guest-half-close-reads-reply\n", "refused-upload-reads-answer\n", "answered-upload-sent-whole\n", "endless-upload-let-go\n" });
}

/// Runs the port agent's own `pump`, as `vm/image/guest-setup.sh` writes it, between a socket pair that
/// stands for the Mac's connection and a program on loopback TCP. Prints one line per case that holds.
const port_agent_cases_py =
    \\import socket, sys, threading, time
    \\ns = {"__name__": "ravine_ports"}
    \\exec(compile(sys.stdin.read(), "ravine-ports", "exec"), ns)
    \\
    \\def start(*idle):
    \\    ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    \\    ls.bind(("127.0.0.1", 0))
    \\    ls.listen(1)
    \\    up = socket.create_connection(ls.getsockname())
    \\    program, _ = ls.accept()
    \\    ls.close()
    \\    mac, conn = socket.socketpair()
    \\    def run():
    \\        ns["pump"](conn, up, *idle)
    \\        up.close()
    \\        conn.close()
    \\    t = threading.Thread(target=run, daemon=True)
    \\    t.start()
    \\    for s in (mac, program):
    \\        s.settimeout(5)
    \\    return mac, program, t
    \\
    \\def send(s, data):
    \\    def run():
    \\        try:
    \\            s.sendall(data)
    \\            s.shutdown(socket.SHUT_WR)
    \\        except OSError:
    \\            pass
    \\    threading.Thread(target=run, daemon=True).start()
    \\
    \\def read(s, n=None):
    \\    out = b""
    \\    while n is None or len(out) < n:
    \\        chunk = s.recv(65536)
    \\        if not chunk:
    \\            break
    \\        out += chunk
    \\    return out
    \\
    \\big = bytes(range(256)) * 32768
    \\
    \\def upload(mac, program):
    \\    # Until every buffer on the way is full, the program having read a first part.
    \\    send(mac, big)
    \\    program.recv(1024)
    \\    time.sleep(0.5)
    \\
    \\# A program answers an upload from its head, and reads no more of it.
    \\mac, program, t = start()
    \\upload(mac, program)
    \\program.sendall(b"413 too big")
    \\assert read(mac, 11) == b"413 too big", "the answer was not passed on"
    \\program.close()
    \\try:
    \\    assert read(mac) == b"", "the program's end was not passed on"
    \\except ConnectionResetError:
    \\    pass  # Linux says so of an end that left some of the upload unread.
    \\t.join(5)
    \\assert not t.is_alive(), "the bridge outlived the program"
    \\print("refused-upload-answered")
    \\
    \\# A program reads no more of an upload, and says much before it closes.
    \\mac, program, t = start()
    \\upload(mac, program)
    \\send(program, big)
    \\assert read(mac, len(big)) == big, "the answer did not come whole"
    \\program.close()
    \\print("answer-outlives-upload")
    \\
    \\# A program sends back what it reads, before it read all.
    \\mac, program, t = start()
    \\def echo():
    \\    while True:
    \\        data = program.recv(65536)
    \\        if not data:
    \\            break
    \\        program.sendall(data)
    \\    program.close()
    \\threading.Thread(target=echo, daemon=True).start()
    \\send(mac, big)
    \\assert read(mac) == big, "both ways at once did not come whole"
    \\t.join(5)
    \\assert not t.is_alive(), "the bridge outlived both its sides"
    \\print("both-ways-whole")
    \\
    \\# The Mac left, and the program neither reads nor writes nor ends.
    \\mac, program, t = start(0.5)
    \\upload(mac, program)
    \\mac.close()
    \\t.join(5)
    \\assert not t.is_alive(), "the bridge is held for as long as the program likes"
    \\print("stuck-program-let-go")
    \\
    \\# Neither side ended, and neither says anything for much longer than a bridge that lost one may stay quiet.
    \\mac, program, t = start(0.3)
    \\time.sleep(1.5)
    \\assert t.is_alive(), "a quiet bridge was cut while both its sides were open"
    \\mac.sendall(b"still here")
    \\assert read(program, 10) == b"still here", "the Mac's bytes did not come after the quiet"
    \\program.sendall(b"so am I")
    \\assert read(mac, 7) == b"so am I", "the program's bytes did not come after the quiet"
    \\print("quiet-bridge-kept")
    \\
    \\# Once one side ended, the other has its time and no more.
    \\mac.shutdown(socket.SHUT_WR)
    \\assert read(program) == b"", "the Mac's end was not passed on"
    \\t.join(5)
    \\assert not t.is_alive(), "a bridge that lost a side is held for as long as the other likes"
    \\print("half-open-bridge-let-go")
;

test "the port agent passes on what a program says to an upload it does not take, and holds no bridge for one that takes nothing" {
    try expectCases(guestScript("/usr/local/sbin/ravine-ports"), port_agent_cases_py, &.{ "refused-upload-answered\n", "answer-outlives-upload\n", "both-ways-whole\n", "stuck-program-let-go\n", "quiet-bridge-kept\n", "half-open-bridge-let-go\n" });
}

test "a fork's own host key is on its disk before the token that says it was made, and both before SSH answers" {
    const fixture = @import("import/fixture_test.zig");
    const a = testing.allocator;
    const mark = "cat > /usr/local/sbin/ravine-fork-identity <<'S'\n";
    const body_at = std.mem.indexOf(u8, guest_setup_sh, mark).? + mark.len;
    const body = guest_setup_sh[body_at .. std.mem.indexOfPos(u8, guest_setup_sh, body_at, "\nS\n").? + 1];
    const dir = try @import("helper_daemon").lock.TestDir.make();
    defer dir.remove();
    // The script runs here on a folder that stands for the guest's root. Every path it names is moved
    // into it, and a path the test does not know keeps the script from running at all.
    const roots = [_][]const u8{ "/etc/", "/var/", "/home/", "/root/", "/proc/" };
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(a);
    try script.print(a, "R={s}\nPATH=$R/bin:/usr/bin:/bin\n", .{dir.path()});
    for (body, 0..) |ch, i| {
        if (ch == '/' and (i == 0 or std.mem.indexOfScalar(u8, " \t\n'\"=<>!", body[i - 1]) != null)) {
            const rest = body[i..];
            for (roots) |r| {
                if (std.mem.startsWith(u8, rest, r)) break try script.appendSlice(a, "$R");
            } else if (!std.mem.startsWith(u8, rest, "/dev/null") and !std.mem.startsWith(u8, rest, "/bin/sh\n")) return error.TestUnexpectedResult;
        }
        try script.append(a, ch);
    }
    const setup =
        \\cd "$1" && mkdir -p bin proc etc/ssh var/lib/dbus && cd bin || exit 1
        \\echo "console=hvc0 ravine.fork=00ff00ff00ff00ff quiet" > ../proc/cmdline
        \\echo parent > ../etc/ssh/ssh_host_ed25519_key
        \\echo 0a0a0a0a0a0a0a0a > ../var/lib/ravine-fork
        \\printf '#!/bin/sh\nfor f; do :; done\necho fork > "$f"\n' > ssh-keygen
        \\printf '#!/bin/sh\ncd "%s" && echo "key $(cat etc/ssh/ssh_host_ed25519_key), token $(cat var/lib/ravine-fork)"\n' "$1" > sync
        \\printf '#!/bin/sh\n' > hostname
        \\cp hostname systemd-machine-id-setup
        \\chmod 755 *
    ;
    const made = try fixture.run(a, &.{ "sh", "-c", setup, "sh", dir.path() }, "", null);
    defer a.free(made.out);
    try testing.expectEqual(@as(u8, 0), made.code);
    // What each flush puts on the drive: a power cut leaves one of these.
    const r = try fixture.run(a, &.{ "sh", "-s" }, script.items, null);
    defer a.free(r.out);
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings("key fork, token 0a0a0a0a0a0a0a0a\nkey fork, token 00ff00ff00ff00ff\n", r.out);
}

test "LOW-1: ravine-fork-identity deletes real user timers without following intermediate symlinks" {
    const fixture = @import("import/fixture_test.zig");
    const a = testing.allocator;
    const mark = "cat > /usr/local/sbin/ravine-fork-identity <<'S'\n";
    const body_at = std.mem.indexOf(u8, guest_setup_sh, mark).? + mark.len;
    const body = guest_setup_sh[body_at .. std.mem.indexOfPos(u8, guest_setup_sh, body_at, "\nS\n").? + 1];
    const dir = try @import("helper_daemon").lock.TestDir.make();
    defer dir.remove();
    const roots = [_][]const u8{ "/etc/", "/var/", "/home/", "/root/", "/proc/" };
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(a);
    try script.print(a, "R={s}\nPATH=$R/bin:/usr/bin:/bin\n", .{dir.path()});
    for (body, 0..) |ch, i| {
        if (ch == '/' and (i == 0 or std.mem.indexOfScalar(u8, " \t\n'\"=<>!", body[i - 1]) != null)) {
            const rest = body[i..];
            for (roots) |r| {
                if (std.mem.startsWith(u8, rest, r)) break try script.appendSlice(a, "$R");
            } else if (!std.mem.startsWith(u8, rest, "/dev/null") and !std.mem.startsWith(u8, rest, "/bin/sh\n")) return error.TestUnexpectedResult;
        }
        try script.append(a, ch);
    }
    const setup =
        \\cd "$1" && mkdir -p bin proc etc/ssh etc/victim var/lib/dbus home/bob/.config/systemd/user/timers.target.wants home/alice/.config/systemd/user && cd bin || exit 1
        \\echo "console=hvc0 ravine.fork=1122334455667788 quiet" > ../proc/cmdline
        \\touch ../home/bob/.config/systemd/user/timers.target.wants/real.timer
        \\touch ../etc/victim/important.timer
        \\ln -s "$1/etc/victim" ../home/alice/.config/systemd/user/timers.target.wants
        \\printf '#!/bin/sh\nfor f; do :; done\necho fork > "$f"\n' > ssh-keygen
        \\printf '#!/bin/sh\n' > sync
        \\cp sync hostname
        \\cp sync systemd-machine-id-setup
        \\chmod 755 *
    ;
    const made = try fixture.run(a, &.{ "sh", "-c", setup, "sh", dir.path() }, "", null);
    defer a.free(made.out);
    try testing.expectEqual(@as(u8, 0), made.code);
    const r = try fixture.run(a, &.{ "sh", "-s" }, script.items, null);
    defer a.free(r.out);
    try testing.expectEqual(@as(u8, 0), r.code);
    const check = try fixture.run(a, &.{ "sh", "-c", "test ! -e \"$1/home/bob/.config/systemd/user/timers.target.wants/real.timer\" && test -f \"$1/etc/victim/important.timer\"", "sh", dir.path() }, "", null);
    defer a.free(check.out);
    try testing.expectEqual(@as(u8, 0), check.code);
}

test "LOW-1: guest-setup bashrc update uses single O_RDWR|O_NOFOLLOW fd and refuses symlinks and hardlinks" {
    const fixture = @import("import/fixture_test.zig");
    const a = testing.allocator;
    const start_mark = "for rc in /home/ravine/.bashrc /etc/skel/.bashrc /root/.bashrc; do\n";
    const end_mark = "\ndone\n";
    const start_at = std.mem.indexOf(u8, guest_setup_sh, start_mark) orelse return error.TestUnexpectedResult;
    const end_at = (std.mem.indexOfPos(u8, guest_setup_sh, start_at, end_mark) orelse return error.TestUnexpectedResult) + end_mark.len;
    const snippet = guest_setup_sh[start_at..end_at];
    const dir = try @import("helper_daemon").lock.TestDir.make();
    defer dir.remove();
    // Rewrite the rc paths into the sandbox directory (including a hardlink target and a missing file).
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(a);
    try script.print(a, "set -euo pipefail\nR={s}\n", .{dir.path()});
    const replaced = try std.mem.replaceOwned(u8, a, snippet, "for rc in /home/ravine/.bashrc /etc/skel/.bashrc /root/.bashrc;", "for rc in \"$R/home/ravine/.bashrc\" \"$R/etc/skel/.bashrc\" \"$R/root/.bashrc\" \"$R/hardlink/.bashrc\" \"$R/missing/.bashrc\";");
    defer a.free(replaced);
    try script.appendSlice(a, replaced);
    const setup =
        \\cd "$1" && mkdir -p home/ravine etc/skel root hardlink etc/victim || exit 1
        \\printf 'orig-ravine\n' > home/ravine/.bashrc
        \\printf 'orig-victim\n' > etc/victim/target
        \\ln -s "$1/etc/victim/target" home/ravine/.bashrc.ravine
        \\ln -s "$1/etc/victim/target" etc/skel/.bashrc
        \\ln etc/victim/target hardlink/.bashrc
        \\printf 'orig-root\n' > root/.bashrc
    ;
    const made = try fixture.run(a, &.{ "bash", "-c", setup, "bash", dir.path() }, "", null);
    defer a.free(made.out);
    try testing.expectEqual(@as(u8, 0), made.code);
    // Run twice to verify idempotency (line prepended only once).
    for (0..2) |_| {
        const r = try fixture.run(a, &.{ "bash", "-s" }, script.items, null);
        defer a.free(r.out);
        try testing.expectEqual(@as(u8, 0), r.code);
    }
    const verify =
        \\test "$(grep -c '/etc/profile.d/ravine.sh' "$1/home/ravine/.bashrc")" -eq 1 &&
        \\grep -q 'orig-ravine' "$1/home/ravine/.bashrc" &&
        \\test "$(grep -c '/etc/profile.d/ravine.sh' "$1/root/.bashrc")" -eq 1 &&
        \\test "$(cat "$1/etc/victim/target")" = "orig-victim"
    ;
    const check = try fixture.run(a, &.{ "bash", "-c", verify, "bash", dir.path() }, "", null);
    defer a.free(check.out);
    try testing.expectEqual(@as(u8, 0), check.code);
}

test "LOW-A: guest-setup bashrc update uses single O_RDWR|O_NOFOLLOW fd with no shell grep/cat TOCTOU" {
    const start_mark = "for rc in /home/ravine/.bashrc /etc/skel/.bashrc /root/.bashrc;";
    const end_mark = "\ndone\n";
    const start_at = std.mem.indexOf(u8, guest_setup_sh, start_mark) orelse return error.TestUnexpectedResult;
    const end_at = (std.mem.indexOfPos(u8, guest_setup_sh, start_at, end_mark) orelse return error.TestUnexpectedResult) + end_mark.len;
    const snippet = guest_setup_sh[start_at..end_at];
    // Must not shell out to grep/cat on "$rc" before python opens it; must use single O_RDWR | O_NOFOLLOW fd.
    try testing.expect(std.mem.indexOf(u8, snippet, "grep -q") == null);
    try testing.expect(std.mem.indexOf(u8, snippet, "cat \"$rc\"") == null);
    try testing.expect(std.mem.indexOf(u8, snippet, "os.O_RDWR | os.O_NOFOLLOW") != null);
}
