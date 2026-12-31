//! The managed cache root: one local Zig cache per checkout, plus the locks,
//! records, and content store that keep them safe to share and collect.
//!
//! Layout under the root:
//!
//! ```text
//! worktrees/v1/.coordination           short-lived gate around lease acquisition
//! worktrees/v1/.sweep.lock             held by the one collector that is running
//! worktrees/v1/.sweep                  mtime is the last completed sweep
//! worktrees/v1/.trash/                 caches renamed aside before deletion
//! worktrees/v1/<checkout digest>/cache ZIG_LOCAL_CACHE_DIR for that checkout
//! worktrees/v1/<checkout digest>/record.json
//! worktrees/v1/<checkout digest>/lease.lock
//! store/v1/<xx>/<blake3>               hardlink blobs shared across caches
//! global/v2/shared/{o,p}               shared global-cache outputs and packages
//! global/v2/tools/<id>/{h,z,b}         global-cache layers per real zig binary
//! global/v2/runs/<random>/{upper,work} one invocation's overlay upper layer
//! global/v2/.generation.lock           shared by builds, exclusive for a reset
//! global/v2/view                       fixed mountpoint for the overlay view
//! ```
//!
//! A build holds `lease.lock` shared for its whole run; the collector takes
//! `lease.lock` exclusive without waiting and renames a cache into `.trash`
//! only while holding it. Every acquisition of a lease happens while holding
//! `.coordination` shared, and every rename of a cache directory happens while
//! holding `.coordination` exclusive, so a collector cannot remove a directory
//! between a build creating it and locking it.

const std = @import("std");
const ArrayList = std.ArrayList;
const Hash = std.crypto.hash.Blake3;
const fmt = std.fmt;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const EnvironMap = process.Environ.Map;
const testing = std.testing;

const record = @import("record.zig");
const Record = @import("record.zig").Record;

const Store = @This();

const log = std.log.scoped(.shed);

io: Io,
alloc: Allocator,
/// Absolute path of the managed root.
root: []const u8,

pub const cache_dir_name = "cache";
pub const record_name = "record.json";
pub const lease_name = "lease.lock";
pub const coordination_name = ".coordination";
pub const sweep_lock_name = ".sweep.lock";
pub const sweep_stamp_name = ".sweep";
pub const trash_dir_name = ".trash";

/// 20 GiB across all managed caches. Collection evicts least recently used
/// caches when the total passes this.
pub const default_max_size: u64 = 20 * 1024 * 1024 * 1024;
/// Global output retention is opt-in. Zero disables it.
pub const default_global_max_size: u64 = 0;
/// 14 days without a build.
pub const default_idle_days: u32 = 14;
/// How often a wrapped build may run collection on its own.
pub const default_sweep_interval_ns: i64 = 60 * 60 * 1_000_000_000;

pub const Lease = struct {
    file: Io.File,
    io: Io,

    pub fn release(self: *Lease) void {
        self.file.unlock(self.io);
        self.file.close(self.io);
        self.* = undefined;
    }
};

pub fn init(alloc: Allocator, io: Io, root: []const u8) Store {
    return .{ .alloc = alloc, .io = io, .root = root };
}

/// `SHED_CACHE_DIR`, else `$XDG_CACHE_HOME/shed`, else `~/.cache/shed`.
/// Caller owns the returned path.
pub fn defaultRoot(alloc: Allocator, env: *const EnvironMap) ![]const u8 {
    if (env.get("SHED_CACHE_DIR")) |value| {
        if (value.len > 0) return alloc.dupe(u8, value);
    }
    if (env.get("XDG_CACHE_HOME")) |cache_home| {
        if (cache_home.len > 0) return Io.Dir.path.join(alloc, &.{ cache_home, "shed" });
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) return Io.Dir.path.join(alloc, &.{ home, ".cache", "shed" });
    }
    if (env.get("LOCALAPPDATA")) |local| {
        if (local.len > 0) return Io.Dir.path.join(alloc, &.{ local, "shed" });
    }
    return error.NoCacheDirectory;
}

pub fn worktreesDir(self: *const Store, alloc: Allocator) ![]const u8 {
    return Io.Dir.path.join(alloc, &.{ self.root, "worktrees", "v1" });
}

pub fn storeDir(self: *const Store, alloc: Allocator) ![]const u8 {
    return Io.Dir.path.join(alloc, &.{ self.root, "store", "v1" });
}

pub fn binDir(self: *const Store, alloc: Allocator) ![]const u8 {
    return Io.Dir.path.join(alloc, &.{ self.root, "bin" });
}

pub fn entryDir(self: *const Store, alloc: Allocator, key: []const u8) ![]const u8 {
    const worktrees = try self.worktreesDir(alloc);
    return Io.Dir.path.join(alloc, &.{ worktrees, key });
}

pub fn cacheDir(self: *const Store, alloc: Allocator, key: []const u8) ![]const u8 {
    const entry = try self.entryDir(alloc, key);
    return Io.Dir.path.join(alloc, &.{ entry, cache_dir_name });
}

pub fn recordPath(self: *const Store, alloc: Allocator, key: []const u8) ![]const u8 {
    const entry = try self.entryDir(alloc, key);
    return Io.Dir.path.join(alloc, &.{ entry, record_name });
}

pub fn leasePath(self: *const Store, alloc: Allocator, key: []const u8) ![]const u8 {
    const entry = try self.entryDir(alloc, key);
    return Io.Dir.path.join(alloc, &.{ entry, lease_name });
}

/// The directory name for a checkout: BLAKE3 of its canonical build root.
pub fn keyFor(alloc: Allocator, canonical_root: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    Hash.hash(canonical_root, &digest, .{});
    const hex = fmt.bytesToHex(digest, .lower);
    return alloc.dupe(u8, &hex);
}

pub fn ensure(self: *Store) !void {
    const cwd = Io.Dir.cwd();
    const worktrees = try self.worktreesDir(self.alloc);
    try cwd.createDirPath(self.io, worktrees);
    const store = try self.storeDir(self.alloc);
    try cwd.createDirPath(self.io, store);
    const coord = try Io.Dir.path.join(self.alloc, &.{ worktrees, coordination_name });
    const file = try cwd.createFile(self.io, coord, .{ .read = true, .truncate = false });
    file.close(self.io);
}

/// Sorted checkout keys under `worktrees/v1`, dot entries excluded.
pub fn listKeys(self: *Store, alloc: Allocator) ![]const []const u8 {
    const worktrees = try self.worktreesDir(alloc);
    const open_result = Io.Dir.cwd().openDir(self.io, worktrees, .{ .iterate = true });
    var dir = open_result catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(self.io);

    var keys: ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(self.io)) |entry| {
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        try keys.append(alloc, try alloc.dupe(u8, entry.name));
    }
    const owned = try keys.toOwnedSlice(alloc);
    mem.sort([]const u8, owned, {}, lessThanString);
    return owned;
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return mem.order(u8, a, b) == .lt;
}

pub fn readRecord(self: *const Store, alloc: Allocator, key: []const u8) ?Record {
    const path = self.recordPath(alloc, key) catch return null;
    return record.load(alloc, self.io, path);
}

pub fn writeRecord(self: *Store, key: []const u8, rec: Record) !void {
    const path = try self.recordPath(self.alloc, key);
    try record.save(self.alloc, self.io, path, rec);
}

/// Take a shared lease on the checkout's cache for the life of one build.
/// Creates the entry directory and the cache directory when missing.
pub fn acquireSharedLease(self: *Store, key: []const u8) !Lease {
    const worktrees = try self.worktreesDir(self.alloc);
    const coord_path = try Io.Dir.path.join(self.alloc, &.{ worktrees, coordination_name });
    const coord = try Io.Dir.cwd().createFile(self.io, coord_path, .{
        .read = true,
        .truncate = false,
        .lock = .shared,
    });
    defer {
        coord.unlock(self.io);
        coord.close(self.io);
    }

    const entry = try self.entryDir(self.alloc, key);
    try Io.Dir.cwd().createDirPath(self.io, entry);
    const lease_file_path = try Io.Dir.path.join(self.alloc, &.{ entry, lease_name });
    const file = try Io.Dir.cwd().createFile(self.io, lease_file_path, .{
        .read = true,
        .truncate = false,
        .lock = .shared,
    });
    return .{ .file = file, .io = self.io };
}

/// Take the lease exclusively when no build holds it. Used to snapshot a
/// cache for seeding and to check whether a cache is busy.
pub fn tryAcquireExclusiveLease(self: *Store, alloc: Allocator, key: []const u8) !?Lease {
    const worktrees = try self.worktreesDir(alloc);
    const coord_path = try Io.Dir.path.join(alloc, &.{ worktrees, coordination_name });
    const coord = try Io.Dir.cwd().createFile(self.io, coord_path, .{
        .read = true,
        .truncate = false,
        .lock = .shared,
    });
    defer {
        coord.unlock(self.io);
        coord.close(self.io);
    }

    const entry = try self.entryDir(alloc, key);
    _ = Io.Dir.cwd().statFile(self.io, entry, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const lease_file_path = try Io.Dir.path.join(alloc, &.{ entry, lease_name });
    const file = try Io.Dir.cwd().createFile(self.io, lease_file_path, .{
        .read = true,
        .truncate = false,
    });
    errdefer file.close(self.io);
    const locked = try file.tryLock(self.io, .exclusive);
    if (!locked) {
        file.close(self.io);
        return null;
    }
    return .{ .file = file, .io = self.io };
}

/// Block until no collector is moving cache directories, and keep every new
/// lease acquisition out while held.
pub fn lockCoordination(self: *Store) !Io.File {
    const worktrees = try self.worktreesDir(self.alloc);
    const coord_path = try Io.Dir.path.join(self.alloc, &.{ worktrees, coordination_name });
    return Io.Dir.cwd().createFile(self.io, coord_path, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
    });
}

pub fn unlockFile(self: *Store, file: Io.File) void {
    file.unlock(self.io);
    file.close(self.io);
}

/// One collector at a time. A caller that gets null leaves the running
/// collector alone.
pub fn tryAcquireSweepLock(self: *Store, alloc: Allocator) !?Io.File {
    const worktrees = try self.worktreesDir(alloc);
    const path = try Io.Dir.path.join(alloc, &.{ worktrees, sweep_lock_name });
    const file = try Io.Dir.cwd().createFile(self.io, path, .{
        .read = true,
        .truncate = false,
    });
    errdefer file.close(self.io);
    const locked = try file.tryLock(self.io, .exclusive);
    if (!locked) {
        file.close(self.io);
        return null;
    }
    return file;
}

/// Whether the last completed sweep is older than `interval_ns`.
pub fn sweepDue(self: *Store, alloc: Allocator, interval_ns: i64, now_ns: i64) bool {
    const worktrees = self.worktreesDir(alloc) catch return true;
    const stamp = Io.Dir.path.join(alloc, &.{ worktrees, sweep_stamp_name }) catch return true;
    const stat = Io.Dir.cwd().statFile(self.io, stamp, .{}) catch return true;
    const mtime_ns: i64 = @intCast(stat.mtime.nanoseconds);
    if (now_ns < mtime_ns) return true;
    return now_ns - mtime_ns >= interval_ns;
}

pub fn markSwept(self: *Store) !void {
    const worktrees = try self.worktreesDir(self.alloc);
    const stamp = try Io.Dir.path.join(self.alloc, &.{ worktrees, sweep_stamp_name });
    const file = try Io.Dir.cwd().createFile(self.io, stamp, .{ .truncate = true });
    file.close(self.io);
}

pub const PruneStats = struct {
    files: u64,
    bytes: u64,

    pub const empty: PruneStats = .{ .files = 0, .bytes = 0 };
};

/// Delete store blobs that no cache links to any more. A blob is one hardlink
/// in the store plus one in each cache that shares it, so a link count of one
/// means only the store still names it.
pub fn pruneStore(self: *Store, alloc: Allocator, dry_run: bool) !PruneStats {
    const store_dir = try self.storeDir(alloc);
    const open_result = Io.Dir.cwd().openDir(self.io, store_dir, .{ .iterate = true });
    var dir = open_result catch |err| switch (err) {
        error.FileNotFound => return .empty,
        else => return err,
    };
    defer dir.close(self.io);

    const Candidate = struct { path: []const u8, bytes: u64 };
    var candidates: ArrayList(Candidate) = .empty;

    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(self.io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(self.io, entry.basename, .{}) catch continue;
        if (stat.nlink > 1) continue;
        const path = try Io.Dir.path.join(alloc, &.{ store_dir, entry.path });
        try candidates.append(alloc, .{ .path = path, .bytes = stat.size });
    }

    var stats: PruneStats = .empty;
    for (candidates.items) |candidate| {
        if (!dry_run) {
            Io.Dir.cwd().deleteFile(self.io, candidate.path) catch continue;
        }
        stats.files += 1;
        stats.bytes += candidate.bytes;
    }
    if (!dry_run) {
        // The store has one level of two-hex-digit directories. Delete empty
        // ones so an empty store holds no skeletons.
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const shard_dir = try Io.Dir.path.join(alloc, &.{ store_dir, entry.name });
            Io.Dir.cwd().deleteDir(self.io, shard_dir) catch |err| {
                log.debug("store shard was not empty: {t}", .{err});
            };
        }
    }
    return stats;
}

test "keys are stable and distinct" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const a = try Store.keyFor(alloc, "/work/a");
    const b = try Store.keyFor(alloc, "/work/b");
    const a_again = try Store.keyFor(alloc, "/work/a");
    try testing.expectEqualStrings(a, a_again);
    try testing.expect(!mem.eql(u8, a, b));
    try testing.expectEqual(@as(usize, 64), a.len);
}

test "a shared lease keeps a second exclusive lease out" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const key = try Store.keyFor(alloc, "/work/checkout");
    var lease = try store.acquireSharedLease(key);
    try testing.expect(try store.tryAcquireExclusiveLease(alloc, key) == null);

    lease.release();
    var exclusive = (try store.tryAcquireExclusiveLease(alloc, key)) orelse
        return error.TestUnexpectedResult;
    exclusive.release();
}

test "a cache directory is created under its key" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const key = try Store.keyFor(alloc, "/work/checkout");
    var lease = try store.acquireSharedLease(key);
    lease.release();

    const cache = try store.cacheDir(alloc, key);
    try Io.Dir.cwd().createDirPath(io, cache);
    const keys = try store.listKeys(alloc);
    try testing.expectEqual(@as(usize, 1), keys.len);
    try testing.expectEqualStrings(key, keys[0]);
}

test "store prune removes only unlinked blobs" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const store_dir = try store.storeDir(alloc);
    const shard = try Io.Dir.path.join(alloc, &.{ store_dir, "ab" });
    try Io.Dir.cwd().createDirPath(io, shard);
    const blob = try Io.Dir.path.join(alloc, &.{ shard, "deadbeef" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = blob, .data = "blob-data" });

    // One blob has no cache pointing at it and one is still linked from a cache.
    const live_blob = try Io.Dir.path.join(alloc, &.{ shard, "cafebabe" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live_blob, .data = "kept" });
    const kept_copy = try Io.Dir.path.join(alloc, &.{ root, "kept-copy" });
    try Io.Dir.hardLink(Io.Dir.cwd(), live_blob, Io.Dir.cwd(), kept_copy, io, .{});

    const pruned = try store.pruneStore(alloc, false);
    try testing.expectEqual(@as(u64, 1), pruned.files);
    try testing.expect(!rootExists(io, blob));
    try testing.expect(rootExists(io, live_blob));
}

fn rootExists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}
