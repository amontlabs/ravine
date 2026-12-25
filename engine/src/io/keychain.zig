//! Where the engine keeps the values of secrets across restarts (`secret-values-v2`): items of
//! the macOS Keychain, each named by an account the caller makes unique and holding bytes the
//! caller encodes. `Keychain` is the interface; `system` is the Mac's data protection Keychain,
//! `File` is an encrypted file of the data directory on a Linux host, which has no Keychain, and
//! `Memory` holds items in the engine's memory, for tests and the loop's simulator, with the
//! Keychain's failures planted on demand. No test reaches `system`: only `ravine-engine` names it.
//!
//! Every item is a generic password of the service `service`, made in the data protection
//! Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so a locked screen does not
//! stop an engine that restarts and the item never leaves this Mac. A Keychain that is locked
//! (`errSecInteractionNotAllowed`) is `Locked`, which a caller may try again; any other refusal is
//! `Unavailable`. An item not found is no failure: `remove` of it does nothing, and `list` leaves
//! it out. No call ever shows a dialog (`kSecUseAuthenticationUIFail`): one that would is
//! refused, and the engine's one thread never waits on a person.
//!
//! The data protection Keychain refuses a program signed without the entitlement it asks for
//! (`errSecMissingEntitlement`). A development build, signed ad hoc, then keeps its items in the
//! login Keychain, and `store` says so, which the engine records as a fact. A build signed with
//! an identity is never moved there: the refusal is `Unavailable`.

const std = @import("std");
const sys = @import("sys.zig");
const default_data = @import("default_data.zig");

/// The service of every item of Ravine's.
pub const service = "com.amontlabs.ravine.engine.secret";
/// The longest account name, and the most bytes an item holds (matches `secret_vault.item_max`).
pub const account_max = 96;
pub const data_max = 4130;

pub const Error = error{ Locked, Unavailable };

/// Where a Keychain keeps its items.
pub const Store = enum {
    /// In the engine's memory: tests and the loop's simulator.
    memory,
    /// The Mac's data protection Keychain.
    data_protection,
    /// The login Keychain, for a development build the data protection Keychain refused.
    login,
    /// On a Linux host: a file of the engine's data directory, encrypted with a key kept on the
    /// host (`File`). Whoever is root on the host can read the key.
    linux_file,
};
pub const ListError = Error || error{OutOfMemory};

/// An item read back. Both slices are the caller's to free with `freeItems`, which wipes them.
pub const Item = struct {
    account: []u8,
    data: []u8,
};

pub const Keychain = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Makes the item `account` hold `data`, in place of what it held.
        put: *const fn (ctx: *anyopaque, account: []const u8, data: []const u8) Error!void,
        /// Removes the item `account`, if there is one.
        remove: *const fn (ctx: *anyopaque, account: []const u8) Error!void,
        /// Every item of `service`, in no order.
        list: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) ListError![]Item,
        /// Where the items are kept, as the calls so far found.
        store: *const fn (ctx: *anyopaque) Store,
    };

    pub fn store(k: *const Keychain) Store {
        return k.vtable.store(k.ctx);
    }

    pub fn put(k: *const Keychain, account: []const u8, data: []const u8) Error!void {
        if (account.len == 0 or account.len > account_max or data.len > data_max) return error.Unavailable;
        return k.vtable.put(k.ctx, account, data);
    }

    pub fn remove(k: *const Keychain, account: []const u8) Error!void {
        return k.vtable.remove(k.ctx, account);
    }

    pub fn list(k: *const Keychain, gpa: std.mem.Allocator) ListError![]Item {
        return k.vtable.list(k.ctx, gpa);
    }
};

fn freeItemContents(gpa: std.mem.Allocator, items: []Item) void {
    for (items) |it| {
        std.crypto.secureZero(u8, it.data);
        gpa.free(it.data);
        gpa.free(it.account);
    }
}

pub fn freeItems(gpa: std.mem.Allocator, items: []Item) void {
    freeItemContents(gpa, items);
    gpa.free(items);
}

// ---------------------------------------------------------------------------------------------
// In memory
// ---------------------------------------------------------------------------------------------

/// Items held in memory, under a lock, as long as the value lives: a test that stops and starts
/// an engine keeps one across both. `locked` makes every call `Locked`, and `refuse_writes`
/// makes `put` and `remove` `Unavailable`, as a Keychain that refuses them. `refuse_new` refuses
/// only a `put` under a name that holds no item.
pub const Memory = struct {
    gpa: std.mem.Allocator,
    mutex: sys.Mutex = .{},
    items: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    locked: bool = false,
    refuse_writes: bool = false,
    refuse_new: bool = false,
    /// Where it says it keeps its items, for tests of what the engine does with that.
    said_store: Store = .memory,
    /// Calls made, of each kind, for tests that count them.
    puts: u64 = 0,
    removes: u64 = 0,
    lists: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Memory {
        return .{ .gpa = gpa };
    }

    pub fn deinit(m: *Memory) void {
        var it = m.items.iterator();
        while (it.next()) |e| {
            std.crypto.secureZero(u8, e.value_ptr.*);
            m.gpa.free(e.value_ptr.*);
            m.gpa.free(e.key_ptr.*);
        }
        m.items.deinit(m.gpa);
    }

    /// Returns an independent deep copy of this in-memory Keychain owned by `gpa`.
    pub fn clone(m: *Memory, gpa: std.mem.Allocator) error{OutOfMemory}!Memory {
        m.mutex.lock();
        defer m.mutex.unlock();
        var out: Memory = .{
            .gpa = gpa,
            .locked = m.locked,
            .refuse_writes = m.refuse_writes,
            .refuse_new = m.refuse_new,
            .said_store = m.said_store,
            .puts = m.puts,
            .removes = m.removes,
            .lists = m.lists,
        };
        errdefer out.deinit();
        try out.items.ensureTotalCapacity(gpa, m.items.count());
        var it = m.items.iterator();
        while (it.next()) |e| {
            const key = try gpa.dupe(u8, e.key_ptr.*);
            errdefer gpa.free(key);
            const val = try gpa.dupe(u8, e.value_ptr.*);
            out.items.putAssumeCapacity(key, val);
        }
        return out;
    }

    pub fn keychain(m: *Memory) Keychain {
        return .{ .ctx = m, .vtable = &memory_vtable };
    }

    /// The bytes item `account` holds, or null; for tests. Valid until the item changes.
    pub fn get(m: *Memory, account: []const u8) ?[]const u8 {
        m.mutex.lock();
        defer m.mutex.unlock();
        return m.items.get(account);
    }

    pub fn count(m: *Memory) usize {
        m.mutex.lock();
        defer m.mutex.unlock();
        return m.items.count();
    }

    fn put(ctx: *anyopaque, account: []const u8, data: []const u8) Error!void {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        m.mutex.lock();
        defer m.mutex.unlock();
        if (m.locked) return error.Locked;
        if (m.refuse_writes or (m.refuse_new and !m.items.contains(account))) return error.Unavailable;
        const copy = m.gpa.dupe(u8, data) catch |err| switch (err) {
            error.OutOfMemory => return error.Unavailable,
        };
        errdefer {
            std.crypto.secureZero(u8, copy);
            m.gpa.free(copy);
        }
        m.items.ensureUnusedCapacity(m.gpa, 1) catch |err| switch (err) {
            error.OutOfMemory => return error.Unavailable,
        };
        if (m.items.getPtr(account)) |old| {
            std.crypto.secureZero(u8, old.*);
            m.gpa.free(old.*);
            old.* = copy;
        } else {
            const key = m.gpa.dupe(u8, account) catch |err| switch (err) {
                error.OutOfMemory => return error.Unavailable,
            };
            m.items.putAssumeCapacity(key, copy);
        }
        m.puts += 1;
    }

    fn remove(ctx: *anyopaque, account: []const u8) Error!void {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        m.mutex.lock();
        defer m.mutex.unlock();
        if (m.locked) return error.Locked;
        if (m.refuse_writes) return error.Unavailable;
        m.removes += 1;
        const kv = m.items.fetchSwapRemove(account) orelse return;
        std.crypto.secureZero(u8, kv.value);
        m.gpa.free(kv.value);
        m.gpa.free(kv.key);
    }

    fn list(ctx: *anyopaque, gpa: std.mem.Allocator) ListError![]Item {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        m.mutex.lock();
        defer m.mutex.unlock();
        if (m.locked) return error.Locked;
        m.lists += 1;
        const out = try gpa.alloc(Item, m.items.count());
        var made: usize = 0;
        errdefer {
            freeItemContents(gpa, out[0..made]);
            gpa.free(out);
        }
        var it = m.items.iterator();
        while (it.next()) |e| {
            const account = try gpa.dupe(u8, e.key_ptr.*);
            errdefer gpa.free(account);
            out[made] = .{ .account = account, .data = try gpa.dupe(u8, e.value_ptr.*) };
            made += 1;
        }
        return out;
    }

    fn storeOf(ctx: *anyopaque) Store {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        return m.said_store;
    }

    const memory_vtable: Keychain.VTable = .{ .put = put, .remove = remove, .list = list, .store = storeOf };
};

// ---------------------------------------------------------------------------------------------
// A file on a Linux host
// ---------------------------------------------------------------------------------------------

/// The values of secrets on a Linux host, which has no Keychain (`linux-server-host`): one file
/// of the engine's data directory, `secrets.vault`, that holds every item encrypted with a key of
/// 32 random bytes (XChaCha20-Poly1305, a new nonce at each write, the file's head authenticated
/// with the items).
///
/// The key is, in this order: the file `$RAVINE_VAULT_KEY_FILE` names; the credential
/// `ravine-vault-key` systemd hands the engine's service in `$CREDENTIALS_DIRECTORY`, which it
/// can keep sealed by the machine's TPM; else `secrets.key` in the data directory, made at the
/// first start. The engine never makes or changes a key of the first two kinds.
///
/// A copy of the vault without its key reads as nothing. With `secrets.key` beside it, a copy of
/// the whole data directory holds both; and whoever is root on the host reads the key wherever
/// it is, and the engine's memory besides. The engine records where the values are kept
/// (`Store.linux_file`) and claims no more.
///
/// Every change reads the file, opens it with the key, makes the change and writes the whole
/// file anew beside the old one, flushed, then renamed over it (`sys.writeFileAtomic`): a reader
/// or a crash finds the old items or the new, never a part. A file that does not open with the
/// key is `Unavailable` and is never written over, so a wrong key loses no item. The files are
/// the engine's user's alone (0600): one anybody else may read is refused. No item stays in
/// memory between two calls, and every buffer an item passed through is wiped.
pub const File = struct {
    gpa: std.mem.Allocator,
    mutex: sys.Mutex = .{},
    dir_buf: sys.PathBuf = undefined,
    dir_len: usize = 0,
    key_path_buf: sys.PathBuf = undefined,
    key_path_len: usize = 0,
    key_source: KeySource = .data_dir,
    key: [key_len]u8 = @splat(0),
    key_loaded: bool = false,
    /// Why the last call that failed did, for whoever tells a person.
    problem: Problem = .none,

    pub const vault_name = "secrets.vault";
    pub const key_name = "secrets.key";
    /// The name of the key among the credentials systemd hands a service.
    pub const credential_name = "ravine-vault-key";
    pub const key_len = 32;
    /// The most items a vault holds: every secret of the largest state, with the tombstones and
    /// the values set aside that a long history leaves.
    pub const items_max = 4096;

    const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
    const magic = "RVNVAULT";
    const version: u32 = 1;
    /// The file's head: `magic`, then `version`, little-endian. Authenticated, not encrypted.
    const head_len = magic.len + 4;
    const item_bytes_max = 2 + account_max + 2 + data_max;
    const plain_max = 4 + items_max * item_bytes_max;
    const vault_min = head_len + Aead.nonce_length + 4 + Aead.tag_length;
    const vault_max = head_len + Aead.nonce_length + plain_max + Aead.tag_length;

    /// Where the key comes from.
    pub const KeySource = enum {
        /// `secrets.key` in the data directory, which the engine makes.
        data_dir,
        /// The file `$RAVINE_VAULT_KEY_FILE` names.
        key_file,
        /// The credential `ravine-vault-key` of the engine's systemd service.
        credential,
    };

    /// Why a call failed.
    pub const Problem = enum {
        none,
        key_missing,
        key_not_private,
        key_wrong_size,
        key_unreadable,
        key_not_made,
        vault_not_private,
        vault_unreadable,
        vault_not_a_vault,
        vault_newer,
        vault_wrong_key,
        vault_full,
        vault_not_written,
        no_random_bytes,
        out_of_memory,

        /// The problem in words, for the person who started the engine.
        pub fn text(p: Problem) []const u8 {
            return switch (p) {
                .none => "no problem",
                .key_missing => "the vault's key file is not there: put it back; the engine makes one only as secrets.key in its data directory, before there is a vault",
                .key_not_private => "the vault's key file must belong to the engine's user, with no access for anyone else (chmod 600)",
                .key_wrong_size => "the vault's key file must hold exactly 32 bytes",
                .key_unreadable => "the vault's key file could not be read",
                .key_not_made => "secrets.key could not be made in the data directory",
                .vault_not_private => "secrets.vault must belong to the engine's user, with no access for anyone else (chmod 600)",
                .vault_unreadable => "secrets.vault could not be read",
                .vault_not_a_vault => "secrets.vault is not a vault the engine wrote, or was cut short",
                .vault_newer => "secrets.vault was written by a newer engine",
                .vault_wrong_key => "secrets.vault does not open with this key: it was written with another key, or changed since",
                .vault_full => "secrets.vault holds as many items as it can",
                .vault_not_written => "secrets.vault could not be written",
                .no_random_bytes => "the system gave no random bytes",
                .out_of_memory => "out of memory",
            };
        }
    };

    /// A vault in `data_dir`, its key found as `env` says. Nothing is read or made yet: the data
    /// directory may not exist before the engine opens it.
    pub fn init(gpa: std.mem.Allocator, data_dir: []const u8, env: default_data.Env) error{NameTooLong}!File {
        var f: File = .{ .gpa = gpa };
        f.dir_len = (try sys.pathZ(&f.dir_buf, "{s}", .{std.mem.trimEnd(u8, data_dir, "/")})).len;
        if (env.get("RAVINE_VAULT_KEY_FILE")) |path| {
            f.key_source = .key_file;
            f.key_path_len = (try sys.pathZ(&f.key_path_buf, "{s}", .{path})).len;
            return f;
        }
        if (env.get("CREDENTIALS_DIRECTORY")) |creds| {
            const path = try sys.pathZ(&f.key_path_buf, "{s}/{s}", .{ creds, credential_name });
            // A service given other credentials and not this one keeps its key in the data
            // directory.
            const given = if (sys.stat(path)) |_| true else |err| switch (err) {
                error.NotFound => false,
                // A credential that is there and cannot be looked at is not passed over.
                error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => true,
            };
            if (given) {
                f.key_source = .credential;
                f.key_path_len = path.len;
                return f;
            }
        }
        f.key_path_len = (try sys.pathZ(&f.key_path_buf, "{s}/{s}", .{ f.dir(), key_name })).len;
        return f;
    }

    /// Wipes the key.
    pub fn deinit(f: *File) void {
        std.crypto.secureZero(u8, &f.key);
        f.key_loaded = false;
    }

    pub fn keychain(f: *File) Keychain {
        return .{ .ctx = f, .vtable = &file_vtable };
    }

    fn dir(f: *const File) [:0]const u8 {
        return f.dir_buf[0..f.dir_len :0];
    }

    /// The path of the key file.
    pub fn keyPath(f: *const File) [:0]const u8 {
        return f.key_path_buf[0..f.key_path_len :0];
    }

    fn fail(f: *File, problem: Problem) Error {
        f.problem = problem;
        return error.Unavailable;
    }

    fn release(f: *File, bytes: []u8) void {
        std.crypto.secureZero(u8, bytes);
        f.gpa.free(bytes);
    }

    /// Whether a file of the vault is the engine's user's alone.
    fn private(info: sys.Info) bool {
        return info.uid == sys.geteuid() and !info.sharedWithOthers();
    }

    /// The key, read once: from its file, which the engine makes when it is `secrets.key` and
    /// not there yet.
    fn loadKey(f: *File) Error!void {
        if (f.key_loaded) return;
        if (!try f.readKey()) try f.keyNotFound();
        f.key_loaded = true;
    }

    /// Once `readKey` found none: another start may be making one, and a vault after it.
    fn keyNotFound(f: *File) Error!void {
        switch (f.key_source) {
            .key_file, .credential => return f.fail(.key_missing),
            // A vault already there is of a key that is gone: a new one would not open it.
            .data_dir => {
                var vault_buf: sys.PathBuf = undefined;
                const vault = sys.pathZ(&vault_buf, "{s}/{s}", .{ f.dir(), vault_name }) catch |err| switch (err) {
                    error.NameTooLong => return f.fail(.vault_unreadable),
                };
                if (sys.stat(vault)) |_| {
                    // The key is made before the vault, so it is there by now if it ever was.
                    return if (!try f.readKey()) f.fail(.key_missing);
                } else |err| switch (err) {
                    error.NotFound => {},
                    error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return f.fail(.vault_unreadable),
                }
            },
        }
        var made: [key_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &made);
        sys.randomBytes(&made) catch |err| switch (err) {
            error.EntropyFailed => return f.fail(.no_random_bytes),
        };
        // Never over a key another start made meanwhile: the one found there is read back.
        _ = sys.writeFileNew(f.dir(), key_name, &made) catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => return f.fail(.key_not_made),
        };
        if (!try f.readKey()) return f.fail(.key_not_made);
    }

    /// Reads the key file into `f.key`; false when there is none.
    fn readKey(f: *File) Error!bool {
        const fd = sys.open(f.keyPath(), .read) catch |err| switch (err) {
            error.NotFound => return false,
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return f.fail(.key_unreadable),
        };
        defer sys.close(fd);
        const info = sys.fstat(fd) catch |err| switch (err) {
            error.ReadFailed => return f.fail(.key_unreadable),
        };
        switch (f.key_source) {
            .data_dir, .key_file => if (!private(info)) return f.fail(.key_not_private),
            // systemd keeps a service's credentials where only the service reads them, and may
            // grant that with an access list, which shows as a group's access.
            .credential => {},
        }
        if (info.size != key_len) return f.fail(.key_wrong_size);
        errdefer std.crypto.secureZero(u8, &f.key);
        const n = sys.readFull(fd, &f.key) catch |err| switch (err) {
            error.ReadFailed => return f.fail(.key_unreadable),
        };
        if (n != key_len) return f.fail(.key_unreadable);
        return true;
    }

    /// The items of the vault in the clear, as the file holds them: their count, then each
    /// item's account and bytes, each after its length. Null when there is no vault yet. The
    /// caller hands the buffer to `release`.
    fn readPlain(f: *File) Error!?[]u8 {
        var path_buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&path_buf, "{s}/{s}", .{ f.dir(), vault_name }) catch |err| switch (err) {
            error.NameTooLong => return f.fail(.vault_unreadable),
        };
        const fd = sys.open(path, .read) catch |err| switch (err) {
            error.NotFound => return null,
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return f.fail(.vault_unreadable),
        };
        defer sys.close(fd);
        const info = sys.fstat(fd) catch |err| switch (err) {
            error.ReadFailed => return f.fail(.vault_unreadable),
        };
        if (!private(info)) return f.fail(.vault_not_private);
        if (info.size < vault_min or info.size > vault_max) return f.fail(.vault_not_a_vault);
        const size: usize = @intCast(info.size);
        const sealed = f.gpa.alloc(u8, size) catch |err| switch (err) {
            error.OutOfMemory => return f.fail(.out_of_memory),
        };
        defer f.gpa.free(sealed);
        const n = sys.readFull(fd, sealed) catch |err| switch (err) {
            error.ReadFailed => return f.fail(.vault_unreadable),
        };
        if (n != size) return f.fail(.vault_unreadable);
        if (!std.mem.eql(u8, sealed[0..magic.len], magic)) return f.fail(.vault_not_a_vault);
        const said = std.mem.readInt(u32, sealed[magic.len..head_len], .little);
        if (said > version) return f.fail(.vault_newer);
        if (said != version) return f.fail(.vault_not_a_vault);
        const nonce = sealed[head_len..][0..Aead.nonce_length].*;
        const body = sealed[head_len + Aead.nonce_length .. size - Aead.tag_length];
        const tag = sealed[size - Aead.tag_length ..][0..Aead.tag_length].*;
        const plain = f.gpa.alloc(u8, body.len) catch |err| switch (err) {
            error.OutOfMemory => return f.fail(.out_of_memory),
        };
        errdefer f.release(plain);
        Aead.decrypt(plain, body, tag, sealed[0..head_len], nonce, f.key) catch |err| switch (err) {
            error.AuthenticationFailed => return f.fail(.vault_wrong_key),
        };
        if (!wellFormed(plain)) return f.fail(.vault_not_a_vault);
        return plain;
    }

    /// Writes the vault anew with the items of `plain`, under a nonce of its own.
    fn writePlain(f: *File, plain: []const u8) Error!void {
        const sealed = f.gpa.alloc(u8, head_len + Aead.nonce_length + plain.len + Aead.tag_length) catch |err| switch (err) {
            error.OutOfMemory => return f.fail(.out_of_memory),
        };
        defer f.gpa.free(sealed);
        @memcpy(sealed[0..magic.len], magic);
        std.mem.writeInt(u32, sealed[magic.len..head_len], version, .little);
        const nonce = sealed[head_len..][0..Aead.nonce_length];
        sys.randomBytes(nonce) catch |err| switch (err) {
            error.EntropyFailed => return f.fail(.no_random_bytes),
        };
        const tag = sealed[sealed.len - Aead.tag_length ..][0..Aead.tag_length];
        Aead.encrypt(sealed[head_len + Aead.nonce_length ..][0..plain.len], tag, plain, sealed[0..head_len], nonce.*, f.key);
        sys.writeFileAtomic(f.dir(), vault_name, sealed) catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => return f.fail(.vault_not_written),
        };
    }

    /// One item of a vault in the clear.
    const Entry = struct { account: []const u8, data: []const u8 };

    /// The items of `plain`, which `wellFormed` checked, one after the other.
    const Entries = struct {
        plain: []const u8,
        at: usize = 4,
        left: u32,

        fn of(plain: []const u8) Entries {
            return .{ .plain = plain, .left = std.mem.readInt(u32, plain[0..4], .little) };
        }

        fn next(it: *Entries) ?Entry {
            if (it.left == 0) return null;
            it.left -= 1;
            const account = it.field();
            return .{ .account = account, .data = it.field() };
        }

        fn field(it: *Entries) []const u8 {
            const len = std.mem.readInt(u16, it.plain[it.at..][0..2], .little);
            defer it.at += 2 + len;
            return it.plain[it.at + 2 ..][0..len];
        }
    };

    /// Whether `plain` is a count and that many items, each within the limits of an item, with
    /// nothing after the last.
    fn wellFormed(plain: []const u8) bool {
        if (plain.len < 4) return false;
        const count = std.mem.readInt(u32, plain[0..4], .little);
        if (count > items_max) return false;
        var at: usize = 4;
        for (0..count) |_| {
            for ([_]struct { min: usize, max: usize }{ .{ .min = 1, .max = account_max }, .{ .min = 0, .max = data_max } }) |bounds| {
                if (plain.len - at < 2) return false;
                const len = std.mem.readInt(u16, plain[at..][0..2], .little);
                if (len < bounds.min or len > bounds.max or plain.len - at - 2 < len) return false;
                at += 2 + len;
            }
        }
        return at == plain.len;
    }

    fn appendField(plain: []u8, at: *usize, bytes: []const u8) void {
        std.mem.writeInt(u16, plain[at.*..][0..2], @intCast(bytes.len), .little);
        @memcpy(plain[at.* + 2 ..][0..bytes.len], bytes);
        at.* += 2 + bytes.len;
    }

    /// Writes the vault with the items of `old` but the one named `account`, and with `added`
    /// after them when it is given.
    fn rewrite(f: *File, old: ?[]const u8, account: []const u8, added: ?[]const u8) Error!void {
        var count: u32 = 0;
        var size: usize = 4;
        if (old) |plain| {
            var it = Entries.of(plain);
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.account, account)) continue;
                count += 1;
                size += 4 + e.account.len + e.data.len;
            }
        }
        if (added) |data| {
            if (count == items_max) return f.fail(.vault_full);
            count += 1;
            size += 4 + account.len + data.len;
        }
        const plain = f.gpa.alloc(u8, size) catch |err| switch (err) {
            error.OutOfMemory => return f.fail(.out_of_memory),
        };
        defer f.release(plain);
        std.mem.writeInt(u32, plain[0..4], count, .little);
        var at: usize = 4;
        if (old) |before| {
            var it = Entries.of(before);
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.account, account)) continue;
                appendField(plain, &at, e.account);
                appendField(plain, &at, e.data);
            }
        }
        if (added) |data| {
            appendField(plain, &at, account);
            appendField(plain, &at, data);
        }
        std.debug.assert(at == plain.len);
        try f.writePlain(plain);
    }

    fn put(ctx: *anyopaque, account: []const u8, data: []const u8) Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        f.mutex.lock();
        defer f.mutex.unlock();
        try f.loadKey();
        const old = try f.readPlain();
        defer if (old) |plain| f.release(plain);
        try f.rewrite(old, account, data);
    }

    fn remove(ctx: *anyopaque, account: []const u8) Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        f.mutex.lock();
        defer f.mutex.unlock();
        try f.loadKey();
        const old = try f.readPlain() orelse return;
        defer f.release(old);
        var it = Entries.of(old);
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.account, account)) return f.rewrite(old, account, null);
        }
    }

    fn list(ctx: *anyopaque, gpa: std.mem.Allocator) ListError![]Item {
        const f: *File = @ptrCast(@alignCast(ctx));
        f.mutex.lock();
        defer f.mutex.unlock();
        try f.loadKey();
        const plain = try f.readPlain() orelse return gpa.alloc(Item, 0);
        defer f.release(plain);
        const out = try gpa.alloc(Item, std.mem.readInt(u32, plain[0..4], .little));
        var made: usize = 0;
        errdefer {
            freeItemContents(gpa, out[0..made]);
            gpa.free(out);
        }
        var it = Entries.of(plain);
        while (it.next()) |e| {
            const account = try gpa.dupe(u8, e.account);
            errdefer gpa.free(account);
            out[made] = .{ .account = account, .data = try gpa.dupe(u8, e.data) };
            made += 1;
        }
        return out;
    }

    fn storeOf(_: *anyopaque) Store {
        return .linux_file;
    }

    const file_vtable: Keychain.VTable = .{ .put = put, .remove = remove, .list = list, .store = storeOf };
};

// ---------------------------------------------------------------------------------------------
// The Mac's Keychain
// ---------------------------------------------------------------------------------------------

/// The Mac's data protection Keychain. Off a Mac, every call is `Unavailable`.
pub const system: Keychain = .{ .ctx = &system_ctx, .vtable = &system_vtable };

var system_ctx: u8 = 0;

const system_vtable: Keychain.VTable = .{ .put = System.put, .remove = System.remove, .list = System.list, .store = System.storeOf };

const macos = @import("macos.zig");
const peer_auth = @import("peer_auth.zig");
const CFTypeRef = macos.CFTypeRef;
const OSStatus = macos.OSStatus;
const Frameworks = macos.Frameworks;

const errSecSuccess: OSStatus = 0;
const errSecItemNotFound: OSStatus = -25300;
const errSecDuplicateItem: OSStatus = -25299;
const errSecInteractionNotAllowed: OSStatus = -25308;
const errSecMissingEntitlement: OSStatus = -34018;

fn statusError(status: OSStatus) Error {
    return if (status == errSecInteractionNotAllowed) error.Locked else error.Unavailable;
}

const System = struct {
    /// Whether items go to the data protection Keychain. A development build, signed ad hoc, that
    /// it refuses (`errSecMissingEntitlement`) keeps its items in the login Keychain instead,
    /// from then on. Only the engine's one thread calls the Keychain.
    var data_protection = true;

    fn storeOf(_: *anyopaque) Store {
        return if (data_protection) .data_protection else .login;
    }

    /// A refusal of the data protection Keychain for want of an entitlement, which the calls
    /// below take as a sign to use the login Keychain.
    const Inner = Error || error{MissingEntitlement};

    fn innerError(status: OSStatus) Inner {
        if (status == errSecMissingEntitlement and data_protection) return error.MissingEntitlement;
        return statusError(status);
    }

    /// Runs `op`, and once more on the login Keychain when the data protection Keychain refused
    /// the program for want of an entitlement.
    fn retried(comptime T: type, comptime op: anytype, args: anytype) (Error || error{OutOfMemory})!T {
        return @call(.auto, op, args) catch |err| switch (err) {
            error.MissingEntitlement => {
                // A build signed with an identity is never moved out of the data protection
                // Keychain: its refusal is said as it is.
                if (!fallbackAllowed(peer_auth.selfSigning())) return error.Unavailable;
                data_protection = false;
                return @call(.auto, op, args) catch |again| switch (again) {
                    error.MissingEntitlement => error.Unavailable,
                    else => |e| e,
                };
            },
            else => |e| e,
        };
    }

    fn frameworks() Error!*const Frameworks {
        return macos.frameworks();
    }

    /// The query that names the items of Ravine's in the data protection Keychain: the item
    /// `account`, or every item when it is null, with `extra_keys` and `extra_values`.
    fn query(f: *const Frameworks, account: CFTypeRef, svc: CFTypeRef, extra_keys: []const CFTypeRef, extra_values: []const CFTypeRef) Error!CFTypeRef {
        var keys: [8]CFTypeRef = undefined;
        var values: [8]CFTypeRef = undefined;
        keys[0..2].* = .{ f.kSecClass.*, f.kSecAttrService.* };
        values[0..2].* = .{ f.kSecClassGenericPassword.*, svc };
        var n: usize = 2;
        // Never a dialog: a call that would show one is refused.
        keys[n] = f.kSecUseAuthenticationUI.*;
        values[n] = f.kSecUseAuthenticationUIFail.*;
        n += 1;
        if (data_protection) {
            keys[n] = f.kSecUseDataProtectionKeychain.*;
            values[n] = f.kCFBooleanTrue.*;
            n += 1;
        }
        if (account != null) {
            keys[n] = f.kSecAttrAccount.*;
            values[n] = account;
            n += 1;
        }
        @memcpy(keys[n..][0..extra_keys.len], extra_keys);
        @memcpy(values[n..][0..extra_values.len], extra_values);
        n += extra_keys.len;
        return f.dict(keys[0..n], values[0..n]);
    }

    fn put(_: *anyopaque, account: []const u8, bytes: []const u8) Error!void {
        return retried(void, putOnce, .{ account, bytes }) catch |err| switch (err) {
            error.OutOfMemory => error.Unavailable,
            error.Locked, error.Unavailable => |e| e,
        };
    }

    fn remove(_: *anyopaque, account: []const u8) Error!void {
        return retried(void, removeOnce, .{account}) catch |err| switch (err) {
            error.OutOfMemory => error.Unavailable,
            error.Locked, error.Unavailable => |e| e,
        };
    }

    fn list(_: *anyopaque, gpa: std.mem.Allocator) ListError![]Item {
        return retried([]Item, listOnce, .{gpa});
    }

    fn putOnce(account: []const u8, bytes: []const u8) Inner!void {
        const f = try frameworks();
        const svc = try f.string(service);
        defer f.CFRelease(svc);
        const acc = try f.string(account);
        defer f.CFRelease(acc);
        // The bytes are not copied: the caller's buffer, which it wipes, is the only copy.
        const value = f.CFDataCreateWithBytesNoCopy(null, bytes.ptr, @intCast(bytes.len), f.kCFAllocatorNull.*) orelse return error.Unavailable;
        defer f.CFRelease(value);
        const add = try query(f, acc, svc, &.{ f.kSecValueData.*, f.kSecAttrAccessible.* }, &.{ value, f.kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly.* });
        defer f.CFRelease(add);
        const status = f.SecItemAdd(add, null);
        if (status == errSecSuccess) return;
        if (status != errSecDuplicateItem) return innerError(status);
        const match = try query(f, acc, svc, &.{}, &.{});
        defer f.CFRelease(match);
        const change = try f.dict(&.{f.kSecValueData.*}, &.{value});
        defer f.CFRelease(change);
        const updated = f.SecItemUpdate(match, change);
        if (updated != errSecSuccess) return innerError(updated);
    }

    fn removeOnce(account: []const u8) Inner!void {
        const f = try frameworks();
        const svc = try f.string(service);
        defer f.CFRelease(svc);
        const acc = try f.string(account);
        defer f.CFRelease(acc);
        const match = try query(f, acc, svc, &.{}, &.{});
        defer f.CFRelease(match);
        const status = f.SecItemDelete(match);
        if (status != errSecSuccess and status != errSecItemNotFound) return innerError(status);
    }

    /// The accounts of every item first, then each item's bytes, one at a time: the Keychain
    /// does not hand out the bytes of every item in one answer.
    fn listOnce(gpa: std.mem.Allocator) (Inner || error{OutOfMemory})![]Item {
        const f = try frameworks();
        const svc = try f.string(service);
        defer f.CFRelease(svc);
        const all = try query(f, null, svc, &.{ f.kSecMatchLimit.*, f.kSecReturnAttributes.* }, &.{ f.kSecMatchLimitAll.*, f.kCFBooleanTrue.* });
        defer f.CFRelease(all);
        var found: CFTypeRef = null;
        const status = f.SecItemCopyMatching(all, &found);
        if (status == errSecItemNotFound) return gpa.alloc(Item, 0);
        if (status != errSecSuccess) return innerError(status);
        defer f.CFRelease(found);
        if (found == null or f.CFGetTypeID(found) != f.CFArrayGetTypeID()) return error.Unavailable;
        const n: usize = @intCast(f.CFArrayGetCount(found));
        var out: std.ArrayList(Item) = .empty;
        errdefer {
            freeItemContents(gpa, out.items);
            out.deinit(gpa);
        }
        for (0..n) |i| {
            const attrs = f.CFArrayGetValueAtIndex(found, @intCast(i));
            if (attrs == null or f.CFGetTypeID(attrs) != f.CFDictionaryGetTypeID()) return error.Unavailable;
            const acc = f.CFDictionaryGetValue(attrs, f.kSecAttrAccount.*);
            if (acc == null or f.CFGetTypeID(acc) != f.CFStringGetTypeID()) continue;
            var name_buf: [account_max + 1]u8 = undefined;
            // An account longer than Ravine makes is not Ravine's.
            if (f.CFStringGetCString(acc, &name_buf, name_buf.len, macos.kCFStringEncodingUTF8) == 0) continue;
            const name = std.mem.sliceTo(&name_buf, 0);
            const one = try query(f, acc, svc, &.{ f.kSecMatchLimit.*, f.kSecReturnData.* }, &.{ f.kSecMatchLimitOne.*, f.kCFBooleanTrue.* });
            defer f.CFRelease(one);
            var bytes_ref: CFTypeRef = null;
            const got = f.SecItemCopyMatching(one, &bytes_ref);
            if (got == errSecItemNotFound) continue;
            if (got != errSecSuccess) return innerError(got);
            defer f.CFRelease(bytes_ref);
            if (bytes_ref == null or f.CFGetTypeID(bytes_ref) != f.CFDataGetTypeID()) return error.Unavailable;
            const len: usize = @intCast(f.CFDataGetLength(bytes_ref));
            if (len > data_max) return error.Unavailable;
            const ptr = f.CFDataGetBytePtr(bytes_ref) orelse return error.Unavailable;
            const account = try gpa.dupe(u8, name);
            errdefer gpa.free(account);
            const copy = try gpa.dupe(u8, ptr[0..len]);
            errdefer {
                std.crypto.secureZero(u8, copy);
                gpa.free(copy);
            }
            try out.append(gpa, .{ .account = account, .data = copy });
        }
        return out.toOwnedSlice(gpa);
    }
};

/// Whether a program signed as `signing` may keep its items in the login Keychain when the data
/// protection Keychain refuses it: only a development build, signed ad hoc.
pub fn fallbackAllowed(signing: peer_auth.Signing) bool {
    return switch (signing) {
        .ad_hoc => true,
        .unknown, .unsigned, .signed, .invalid => false,
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const testdir = @import("testdir.zig");

test "the Keychain in memory keeps, replaces, removes and lists items, and its planted failures are named" {
    var m: Memory = .init(testing.allocator);
    defer m.deinit();
    const k = m.keychain();
    try k.put("a", "one");
    try k.put("b", "two");
    try k.put("a", "three");
    try testing.expectEqualStrings("three", m.get("a").?);
    try k.remove("b");
    try k.remove("b");
    const items = try k.list(testing.allocator);
    defer freeItems(testing.allocator, items);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("a", items[0].account);
    m.locked = true;
    try testing.expectError(error.Locked, k.put("c", "x"));
    try testing.expectError(error.Locked, k.list(testing.allocator));
    m.locked = false;
    m.refuse_writes = true;
    try testing.expectError(error.Unavailable, k.put("c", "x"));
    try testing.expectError(error.Unavailable, k.put("", "x"));
}

test "the account and data limits hold for every Keychain" {
    var m: Memory = .init(testing.allocator);
    defer m.deinit();
    const k = m.keychain();
    const long: [account_max + 1]u8 = @splat('a');
    try testing.expectError(error.Unavailable, k.put(&long, "x"));
    const big: [data_max + 1]u8 = @splat(0);
    try testing.expectError(error.Unavailable, k.put("a", &big));
}

/// A data directory of a test's own, removed with the files of a vault in it.
const VaultDir = struct {
    td: testdir.TestDir,

    fn make() !VaultDir {
        return .{ .td = try testdir.make() };
    }

    fn path(d: *const VaultDir) [:0]const u8 {
        return d.td.path();
    }

    fn file(d: *const VaultDir, buf: *sys.PathBuf, name: []const u8) ![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ d.path(), name });
    }

    fn write(d: *const VaultDir, name: []const u8, bytes: []const u8) !void {
        try testdir.writeFile(d.path(), name, bytes);
    }

    fn read(d: *const VaultDir, name: []const u8) ![]u8 {
        var buf: sys.PathBuf = undefined;
        return sys.readFileAlloc(testing.allocator, try d.file(&buf, name), File.vault_max);
    }

    fn remove(d: *VaultDir) void {
        d.td.remove();
    }
};

/// The environment of a test: at most the two variables a vault reads.
const VaultEnv = struct {
    key_file: ?[]const u8 = null,
    credentials: ?[]const u8 = null,

    fn env(e: *const VaultEnv) default_data.Env {
        return .{ .ctx = e, .get_fn = get };
    }

    fn get(ctx: ?*const anyopaque, name: [:0]const u8) ?[]const u8 {
        const e: *const VaultEnv = @ptrCast(@alignCast(ctx.?));
        if (std.mem.eql(u8, name, "RAVINE_VAULT_KEY_FILE")) return e.key_file;
        if (std.mem.eql(u8, name, "CREDENTIALS_DIRECTORY")) return e.credentials;
        return null;
    }
};

test "a vault file keeps, replaces, removes and lists items across restarts, under a key it makes once" {
    var dir = try VaultDir.make();
    defer dir.remove();
    const none: VaultEnv = .{};
    {
        var f = try File.init(testing.allocator, dir.path(), none.env());
        defer f.deinit();
        const k = f.keychain();
        try testing.expectEqual(Store.linux_file, k.store());
        // Nothing yet: no item, and no failure.
        const empty = try k.list(testing.allocator);
        defer freeItems(testing.allocator, empty);
        try testing.expectEqual(@as(usize, 0), empty.len);
        try k.remove("nothing");
        try k.put("a", "one");
        try k.put("b", "two");
        try k.put("a", "three");
        try k.remove("b");
        try k.remove("b");
        const long: [account_max]u8 = @splat('n');
        const big: [data_max]u8 = @splat(0xEE);
        try k.put(&long, &big);
        try k.put("empty", "");
    }
    // The key and the vault are the user's alone, and the key is 32 bytes.
    var buf: sys.PathBuf = undefined;
    const key_info = try sys.stat(try dir.file(&buf, File.key_name));
    try testing.expectEqual(@as(u64, File.key_len), key_info.size);
    try testing.expectEqual(@as(u32, 0o600), key_info.mode);
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(try dir.file(&buf, File.vault_name))).mode);
    const key_before = try dir.read(File.key_name);
    defer testing.allocator.free(key_before);

    // Another engine, later: the same items, under the same key.
    var f = try File.init(testing.allocator, dir.path(), none.env());
    defer f.deinit();
    const k = f.keychain();
    const items = try k.list(testing.allocator);
    defer freeItems(testing.allocator, items);
    try testing.expectEqual(@as(usize, 3), items.len);
    var seen: usize = 0;
    for (items) |it| {
        if (std.mem.eql(u8, it.account, "a")) {
            try testing.expectEqualStrings("three", it.data);
            seen += 1;
        } else if (std.mem.eql(u8, it.account, "empty")) {
            try testing.expectEqual(@as(usize, 0), it.data.len);
            seen += 1;
        } else {
            try testing.expectEqual(@as(usize, account_max), it.account.len);
            try testing.expect(std.mem.allEqual(u8, it.data, 0xEE));
            try testing.expectEqual(@as(usize, data_max), it.data.len);
            seen += 1;
        }
    }
    try testing.expectEqual(@as(usize, 3), seen);
    const key_after = try dir.read(File.key_name);
    defer testing.allocator.free(key_after);
    try testing.expectEqualSlices(u8, key_before, key_after);
    // No new file is left beside the vault.
    const names = try sys.listDir(testing.allocator, dir.path());
    defer sys.freeNames(testing.allocator, names);
    try testing.expectEqual(@as(usize, 2), names.len);
}

test "a vault file holds no account and no value in the clear, and is written anew under a new nonce" {
    var dir = try VaultDir.make();
    defer dir.remove();
    const none: VaultEnv = .{};
    var f = try File.init(testing.allocator, dir.path(), none.env());
    defer f.deinit();
    const k = f.keychain();
    try k.put("history-7/secret-12", "sk-live-0123456789abcdef");
    const first = try dir.read(File.vault_name);
    defer testing.allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "sk-live-0123456789abcdef") == null);
    try testing.expect(std.mem.indexOf(u8, first, "history-7/secret-12") == null);
    try testing.expectEqualStrings("RVNVAULT", first[0..8]);
    // The same item again: every byte after the head differs.
    try k.put("history-7/secret-12", "sk-live-0123456789abcdef");
    const second = try dir.read(File.vault_name);
    defer testing.allocator.free(second);
    try testing.expectEqual(first.len, second.len);
    try testing.expect(!std.mem.eql(u8, first[12..36], second[12..36]));
    try testing.expect(!std.mem.eql(u8, first[36..], second[36..]));
}

test "a vault that does not open with the key is refused and never written over" {
    var dir = try VaultDir.make();
    defer dir.remove();
    const none: VaultEnv = .{};
    {
        var f = try File.init(testing.allocator, dir.path(), none.env());
        defer f.deinit();
        try f.keychain().put("a", "kept-value");
    }
    const sealed = try dir.read(File.vault_name);
    defer testing.allocator.free(sealed);

    // Another key in the key's place.
    const good_key = try dir.read(File.key_name);
    defer testing.allocator.free(good_key);
    const other_key: [File.key_len]u8 = @splat(7);
    try dir.write(File.key_name, &other_key);
    {
        var f = try File.init(testing.allocator, dir.path(), none.env());
        defer f.deinit();
        const k = f.keychain();
        try testing.expectError(error.Unavailable, k.list(testing.allocator));
        try testing.expectEqual(File.Problem.vault_wrong_key, f.problem);
        try testing.expectError(error.Unavailable, k.put("b", "new"));
        try testing.expectError(error.Unavailable, k.remove("a"));
        const after = try dir.read(File.vault_name);
        defer testing.allocator.free(after);
        try testing.expectEqualSlices(u8, sealed, after);
    }
    try dir.write(File.key_name, good_key);

    // One bit changed anywhere, the file cut short, or another file under its name.
    const cases = [_]struct { at: usize, problem: File.Problem }{
        .{ .at = 0, .problem = .vault_not_a_vault },
        .{ .at = 8, .problem = .vault_newer },
        .{ .at = 12, .problem = .vault_wrong_key },
        .{ .at = 40, .problem = .vault_wrong_key },
        .{ .at = sealed.len - 1, .problem = .vault_wrong_key },
    };
    for (cases) |case| {
        const changed = try testing.allocator.dupe(u8, sealed);
        defer testing.allocator.free(changed);
        changed[case.at] ^= 0x10;
        try dir.write(File.vault_name, changed);
        var f = try File.init(testing.allocator, dir.path(), none.env());
        defer f.deinit();
        try testing.expectError(error.Unavailable, f.keychain().list(testing.allocator));
        try testing.expectEqual(case.problem, f.problem);
    }
    for ([_][]const u8{ sealed[0 .. sealed.len - 1], sealed[0..20], "" }) |cut| {
        try dir.write(File.vault_name, cut);
        var f = try File.init(testing.allocator, dir.path(), none.env());
        defer f.deinit();
        try testing.expectError(error.Unavailable, f.keychain().put("b", "new"));
        const after = try dir.read(File.vault_name);
        defer testing.allocator.free(after);
        try testing.expectEqualSlices(u8, cut, after);
    }
    // Put back whole, it opens again.
    try dir.write(File.vault_name, sealed);
    var f = try File.init(testing.allocator, dir.path(), none.env());
    defer f.deinit();
    const items = try f.keychain().list(testing.allocator);
    defer freeItems(testing.allocator, items);
    try testing.expectEqualStrings("kept-value", items[0].data);
}

test "a vault or a key anyone else may read is refused" {
    var dir = try VaultDir.make();
    defer dir.remove();
    const none: VaultEnv = .{};
    {
        var f = try File.init(testing.allocator, dir.path(), none.env());
        defer f.deinit();
        try f.keychain().put("a", "one");
    }
    var buf: sys.PathBuf = undefined;
    for ([_]struct { name: []const u8, problem: File.Problem }{
        .{ .name = File.vault_name, .problem = .vault_not_private },
        .{ .name = File.key_name, .problem = .key_not_private },
    }) |case| {
        try sys.chmod(try dir.file(&buf, case.name), 0o640);
        var f = try File.init(testing.allocator, dir.path(), none.env());
        defer f.deinit();
        try testing.expectError(error.Unavailable, f.keychain().list(testing.allocator));
        try testing.expectEqual(case.problem, f.problem);
        try sys.chmod(try dir.file(&buf, case.name), 0o600);
    }
    // A key that is not 32 bytes is no key.
    try dir.write(File.key_name, "too short");
    var f = try File.init(testing.allocator, dir.path(), none.env());
    defer f.deinit();
    try testing.expectError(error.Unavailable, f.keychain().put("b", "two"));
    try testing.expectEqual(File.Problem.key_wrong_size, f.problem);
    try testing.expect(f.problem.text().len > 0);
}

test "a vault's key is the file the environment names, then systemd's credential, and the engine makes neither" {
    var dir = try VaultDir.make();
    defer dir.remove();
    var keys = try VaultDir.make();
    defer keys.remove();
    var key_buf: sys.PathBuf = undefined;
    const key_path = try keys.file(&key_buf, "host.key");

    // A key file that is not there is never made, and neither is `secrets.key`.
    const named: VaultEnv = .{ .key_file = key_path };
    {
        var f = try File.init(testing.allocator, dir.path(), named.env());
        defer f.deinit();
        try testing.expectEqual(File.KeySource.key_file, f.key_source);
        try testing.expectError(error.Unavailable, f.keychain().put("a", "one"));
        try testing.expectEqual(File.Problem.key_missing, f.problem);
        var buf: sys.PathBuf = undefined;
        try testing.expectError(error.NotFound, sys.stat(key_path));
        try testing.expectError(error.NotFound, sys.stat(try dir.file(&buf, File.key_name)));
        try testing.expectError(error.NotFound, sys.stat(try dir.file(&buf, File.vault_name)));
    }
    const host_key: [File.key_len]u8 = @splat(0x42);
    try keys.write("host.key", &host_key);
    {
        var f = try File.init(testing.allocator, dir.path(), named.env());
        defer f.deinit();
        try f.keychain().put("a", "one");
        var buf: sys.PathBuf = undefined;
        try testing.expectError(error.NotFound, sys.stat(try dir.file(&buf, File.key_name)));
    }
    // The credential of that name, when systemd gave one: the same key opens the vault, though
    // an access list shows on it as a group's access.
    try keys.write(File.credential_name, &host_key);
    var cred_buf: sys.PathBuf = undefined;
    try sys.chmod(try keys.file(&cred_buf, File.credential_name), 0o440);
    const creds: VaultEnv = .{ .credentials = keys.path() };
    {
        var f = try File.init(testing.allocator, dir.path(), creds.env());
        defer f.deinit();
        try testing.expectEqual(File.KeySource.credential, f.key_source);
        const items = try f.keychain().list(testing.allocator);
        defer freeItems(testing.allocator, items);
        try testing.expectEqualStrings("one", items[0].data);
    }
    // The file the environment names comes before the credential.
    const both: VaultEnv = .{ .key_file = key_path, .credentials = keys.path() };
    var first = try File.init(testing.allocator, dir.path(), both.env());
    defer first.deinit();
    try testing.expectEqual(File.KeySource.key_file, first.key_source);
    // Credentials without this one: the key is `secrets.key` in the data directory.
    const other: VaultEnv = .{ .credentials = dir.path() };
    var own = try File.init(testing.allocator, dir.path(), other.env());
    defer own.deinit();
    try testing.expectEqual(File.KeySource.data_dir, own.key_source);
    var want_buf: sys.PathBuf = undefined;
    try testing.expectEqualStrings(try dir.file(&want_buf, File.key_name), own.keyPath());
}

test "a vault that fails an allocation fails its call and loses no item" {
    var dir = try VaultDir.make();
    defer dir.remove();
    const none: VaultEnv = .{};
    {
        var f = try File.init(testing.allocator, dir.path(), none.env());
        defer f.deinit();
        try f.keychain().put("a", "one");
    }
    // A put and a remove of another item, with each allocation of the two failed in turn, and
    // every one after it.
    var failed: usize = 0;
    for (0..12) |fail_at| {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        var f = try File.init(failing.allocator(), dir.path(), none.env());
        defer f.deinit();
        const k = f.keychain();
        for ([_]Error!void{ k.put("b", "two"), k.remove("b") }) |result| {
            result catch |err| switch (err) {
                error.Unavailable => {
                    try testing.expectEqual(File.Problem.out_of_memory, f.problem);
                    failed += 1;
                },
                error.Locked => return error.TestUnexpectedResult,
            };
        }
        // Whatever failed, the item written before is there, whole, and no other is.
        var check = try File.init(testing.allocator, dir.path(), none.env());
        defer check.deinit();
        const items = try check.keychain().list(testing.allocator);
        defer freeItems(testing.allocator, items);
        for (items) |it| {
            if (std.mem.eql(u8, it.account, "a")) try testing.expectEqualStrings("one", it.data) else try testing.expectEqualStrings("two", it.data);
        }
        try testing.expect(items.len == 1 or items.len == 2);
        try check.keychain().remove("b");
    }
    // Some of the allocations did fail, and the last runs had room for all of them.
    try testing.expect(failed > 0);
    var f = try File.init(testing.allocator, dir.path(), none.env());
    defer f.deinit();
    const items = try f.keychain().list(testing.allocator);
    defer freeItems(testing.allocator, items);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("one", items[0].data);
}

test "only a build signed ad hoc keeps its items in the login Keychain, and a Keychain in memory says where it keeps them" {
    try testing.expect(fallbackAllowed(.ad_hoc));
    for ([_]peer_auth.Signing{ .unknown, .unsigned, .signed, .invalid }) |s| try testing.expect(!fallbackAllowed(s));
    var m: Memory = .init(testing.allocator);
    defer m.deinit();
    try testing.expectEqual(Store.memory, m.keychain().store());
    m.said_store = .login;
    try testing.expectEqual(Store.login, m.keychain().store());
}

test "a cloned in-memory Keychain keeps items independent of its source without leaking" {
    var m: Memory = .init(testing.allocator);
    defer m.deinit();
    try m.keychain().put("acct-1", "secret-1");
    try m.keychain().put("acct-2", "secret-2");
    m.said_store = .login;

    var copy = try m.clone(testing.allocator);
    defer copy.deinit();
    try testing.expectEqual(Store.login, copy.keychain().store());
    try testing.expectEqualStrings("secret-1", copy.get("acct-1").?);
    try testing.expectEqualStrings("secret-2", copy.get("acct-2").?);

    try copy.keychain().put("acct-1", "changed");
    try copy.keychain().remove("acct-2");
    try testing.expectEqualStrings("secret-1", m.get("acct-1").?);
    try testing.expectEqualStrings("secret-2", m.get("acct-2").?);
}

test "OOM mid-way through Memory.list frees full slice without allocator length mismatch" {
    var m: Memory = .init(testing.allocator);
    defer m.deinit();
    try m.keychain().put("acct-1", "secret-1");
    try m.keychain().put("acct-2", "secret-2");
    try m.keychain().put("acct-3", "secret-3");
    for (0..8) |fail_idx| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_idx });
        if (m.keychain().list(failing.allocator())) |items| {
            freeItems(failing.allocator(), items);
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "a vault whose secrets.key is gone is said to miss it, and no other key takes its place" {
    var dir = try VaultDir.make();
    defer dir.remove();
    const none: VaultEnv = .{};
    {
        var f = try File.init(testing.allocator, dir.path(), none.env());
        defer f.deinit();
        try f.keychain().put("a", "value");
    }
    var key_buf: sys.PathBuf = undefined;
    const key_path = try dir.file(&key_buf, File.key_name);
    const key = try dir.read(File.key_name);
    defer testing.allocator.free(key);
    try sys.unlink(key_path);
    {
        var f = try File.init(testing.allocator, dir.path(), none.env());
        defer f.deinit();
        try testing.expectError(error.Unavailable, f.keychain().put("b", "new"));
        try testing.expectEqual(File.Problem.key_missing, f.problem);
        try testing.expectError(error.NotFound, sys.stat(key_path));
    }
    // Put back, it opens the vault again.
    try testing.expectEqual(sys.Created.written, try sys.writeFileNew(dir.path(), File.key_name, key));
    var f = try File.init(testing.allocator, dir.path(), none.env());
    defer f.deinit();
    try f.keychain().put("b", "new");
}

test "a key another start makes, and its vault, after this one found none is not called missing" {
    var dir = try VaultDir.make();
    defer dir.remove();
    const none: VaultEnv = .{};
    var f = try File.init(testing.allocator, dir.path(), none.env());
    defer f.deinit();
    try testing.expect(!try f.readKey());
    {
        var other = try File.init(testing.allocator, dir.path(), none.env());
        defer other.deinit();
        try other.keychain().put("a", "value");
        try f.keyNotFound();
        try testing.expectEqualSlices(u8, &other.key, &f.key);
    }
    try f.keychain().put("b", "new");
}
