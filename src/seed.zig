//! Seed a new checkout's cache from a sibling checkout of the same repository.
//!
//! Zig's cache manifests name files relative to the build root and local cache
//! and record the digest of every file read, so a manifest copied from another
//! worktree is valid here: unchanged files hit, changed files miss. Manifests
//! and configuration blobs are copied because Zig writes and locks manifests in
//! place. Output directories are hardlinked because whole-cache compilations
//! replace `o/<digest>` by rename and never write inside it. ZIR (`z/`) is not
//! copied: it is rewritten in place and records the source file's inode and
//! mtime, which never match another checkout.

const std = @import("std");
const ArrayList = std.ArrayList;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Record = @import("record.zig").Record;
const Store = @import("Store.zig");

const log = std.log.scoped(.shed);

pub const Stats = struct {
    source_key: ?[]const u8,
    files_copied: u32,
    bytes_copied: u64,
    files_linked: u32,
    bytes_linked: u64,

    pub const empty: Stats = .{
        .source_key = null,
        .files_copied = 0,
        .bytes_copied = 0,
        .files_linked = 0,
        .bytes_linked = 0,
    };
};

const Candidate = struct {
    key: []const u8,
    last_used_ns: i64,
};

/// Copy a sibling cache into `dest_key` when that cache has no manifests yet.
/// Never fails the build: a seeding error leaves the destination empty and the
/// build compiles as usual.
pub fn fromSibling(
    store: *Store,
    alloc: Allocator,
    dest_key: []const u8,
    dest_record: Record,
) Stats {
    const repo = dest_record.repo orelse return .empty;
    if (dest_record.incremental) return .empty;

    const dest_cache = store.cacheDir(alloc, dest_key) catch return .empty;
    if (!cacheIsEmpty(alloc, store.io, dest_cache)) return .empty;

    const keys = store.listKeys(alloc) catch return .empty;
    var candidates: ArrayList(Candidate) = .empty;
    for (keys) |key| {
        if (mem.eql(u8, key, dest_key)) continue;
        const rec = store.readRecord(alloc, key) orelse continue;
        if (rec.incremental) continue;
        const source_repo = rec.repo orelse continue;
        if (!mem.eql(u8, repo, source_repo)) continue;
        const source_cache = store.cacheDir(alloc, key) catch continue;
        const source_h = Io.Dir.path.join(alloc, &.{ source_cache, "h" }) catch continue;
        if (!hasManifest(store.io, source_h)) continue;
        candidates.append(alloc, .{ .key = key, .last_used_ns = rec.last_used_ns }) catch continue;
    }
    mem.sort(Candidate, candidates.items, {}, moreRecentFirst);

    for (candidates.items) |candidate| {
        const maybe_lease = store.tryAcquireExclusiveLease(alloc, candidate.key) catch continue;
        var lease = maybe_lease orelse continue;
        defer lease.release();

        const source_cache = store.cacheDir(alloc, candidate.key) catch continue;
        var stats: Stats = seedTrees(alloc, store.io, source_cache, dest_cache) catch |err| {
            log.debug("seed from {s} failed: {t}", .{ candidate.key, err });
            continue;
        };
        stats.source_key = candidate.key;
        return stats;
    }
    return .empty;
}

fn moreRecentFirst(_: void, a: Candidate, b: Candidate) bool {
    return a.last_used_ns > b.last_used_ns;
}

/// Whether this cache has no manifest yet. `h/timestamp` is Zig's own clock
/// file and does not count.
pub fn cacheIsEmpty(alloc: Allocator, io: Io, cache_dir: []const u8) bool {
    const h_dir = Io.Dir.path.join(alloc, &.{ cache_dir, "h" }) catch return true;
    return !hasManifest(io, h_dir);
}

fn hasManifest(io: Io, h_dir: []const u8) bool {
    var dir = Io.Dir.cwd().openDir(io, h_dir, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (mem.eql(u8, entry.name, "timestamp")) continue;
        return true;
    }
    return false;
}

fn seedTrees(alloc: Allocator, io: Io, source_cache: []const u8, dest_cache: []const u8) !Stats {
    var stats: Stats = .empty;
    try Io.Dir.cwd().createDirPath(io, dest_cache);

    // Order matters. Outputs are linked before any manifest is copied, so a
    // seeding run killed partway leaves manifests that only name outputs that
    // exist. A manifest present without its output directory would hit the
    // cache and then fail to install a file that was never copied.
    const source_o = try Io.Dir.path.join(alloc, &.{ source_cache, "o" });
    const dest_o = try Io.Dir.path.join(alloc, &.{ dest_cache, "o" });
    try linkTree(alloc, io, source_o, dest_o, &stats);

    // Configuration blobs are immutable once written, but small; copy them
    // as independent files like manifests.
    try copyDirFiles(alloc, io, source_cache, dest_cache, "c", &stats);

    // Manifests are copied as independent files: Zig locks and rewrites them
    // in place, so two caches can never share one.
    try copyDirFiles(alloc, io, source_cache, dest_cache, "h", &stats);
    return stats;
}

fn copyDirFiles(
    alloc: Allocator,
    io: Io,
    source_cache: []const u8,
    dest_cache: []const u8,
    subdir: []const u8,
    stats: *Stats,
) !void {
    const source_dir = try Io.Dir.path.join(alloc, &.{ source_cache, subdir });
    var dir = Io.Dir.cwd().openDir(io, source_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    const dest_dir = try Io.Dir.path.join(alloc, &.{ dest_cache, subdir });
    try Io.Dir.cwd().createDirPath(io, dest_dir);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (mem.eql(u8, entry.name, "timestamp")) continue;
        const source_path = try Io.Dir.path.join(alloc, &.{ source_dir, entry.name });
        const dest_path = try Io.Dir.path.join(alloc, &.{ dest_dir, entry.name });
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        copyIfAbsent(io, source_path, dest_path) catch continue;
        stats.files_copied += 1;
        stats.bytes_copied += stat.size;
    }
}

fn copyIfAbsent(io: Io, source_path: []const u8, dest_path: []const u8) !void {
    Io.Dir.copyFile(Io.Dir.cwd(), source_path, Io.Dir.cwd(), dest_path, io, .{
        .replace = false,
        .make_path = true,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
}

fn linkTree(
    alloc: Allocator,
    io: Io,
    source_root: []const u8,
    dest_root: []const u8,
    stats: *Stats,
) !void {
    var dir = Io.Dir.cwd().openDir(io, source_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    try Io.Dir.cwd().createDirPath(io, dest_root);

    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        const source_path = try Io.Dir.path.join(alloc, &.{ source_root, entry.path });
        const dest_path = try Io.Dir.path.join(alloc, &.{ dest_root, entry.path });
        const dest_parent = Io.Dir.path.dirname(dest_path) orelse dest_root;
        try Io.Dir.cwd().createDirPath(io, dest_parent);

        const link_result = Io.Dir.hardLink(
            Io.Dir.cwd(),
            source_path,
            Io.Dir.cwd(),
            dest_path,
            io,
            .{},
        );
        link_result catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => {
                copyIfAbsent(io, source_path, dest_path) catch continue;
                stats.files_copied += 1;
                stats.bytes_copied += stat.size;
                continue;
            },
        };
        stats.files_linked += 1;
        stats.bytes_linked += stat.size;
    }
}

test "seed copies manifests and links outputs from a sibling" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const source_key = try Store.keyFor(alloc, "/work/src");
    const dest_key = try Store.keyFor(alloc, "/work/dst");
    var source_lease = try store.acquireSharedLease(source_key);
    source_lease.release();

    const source_cache = try store.cacheDir(alloc, source_key);
    try populateCache(alloc, io, source_cache);
    try store.writeRecord(source_key, .{
        .checkout = "/work/src",
        .repo = "/work/repo/.git",
        .created_ns = 1,
        .last_used_ns = 100,
    });

    var dest_lease = try store.acquireSharedLease(dest_key);
    defer dest_lease.release();
    const dest_record: Record = .{
        .checkout = "/work/dst",
        .repo = "/work/repo/.git",
        .created_ns = 2,
        .last_used_ns = 200,
    };
    const stats = fromSibling(&store, alloc, dest_key, dest_record);
    try testing.expect(stats.source_key != null);
    try testing.expectEqual(@as(u32, 1), stats.files_copied);
    try testing.expectEqual(@as(u32, 1), stats.files_linked);

    const dest_cache = try store.cacheDir(alloc, dest_key);
    const dest_manifest = try Io.Dir.path.join(alloc, &.{ dest_cache, "h", "manifest" });
    const source_manifest = try Io.Dir.path.join(alloc, &.{ source_cache, "h", "manifest" });
    const dest_stat = try Io.Dir.cwd().statFile(io, dest_manifest, .{});
    const source_stat = try Io.Dir.cwd().statFile(io, source_manifest, .{});
    // Copied manifests are independent inodes, so their locks never collide.
    try testing.expect(dest_stat.inode != source_stat.inode);

    const dest_output = try Io.Dir.path.join(alloc, &.{ dest_cache, "o", "abcd", "binary" });
    const source_output = try Io.Dir.path.join(alloc, &.{ source_cache, "o", "abcd", "binary" });
    const d2 = try Io.Dir.cwd().statFile(io, dest_output, .{});
    const s2 = try Io.Dir.cwd().statFile(io, source_output, .{});
    // Linked outputs share an inode.
    try testing.expectEqual(s2.inode, d2.inode);
}

test "seed skips a sibling of another repository" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const source_key = try Store.keyFor(alloc, "/work/src");
    const dest_key = try Store.keyFor(alloc, "/work/dst");
    var source_lease = try store.acquireSharedLease(source_key);
    source_lease.release();
    const source_cache = try store.cacheDir(alloc, source_key);
    try populateCache(alloc, io, source_cache);
    try store.writeRecord(source_key, .{
        .checkout = "/work/src",
        .repo = "/work/other/.git",
        .created_ns = 1,
        .last_used_ns = 100,
    });

    var dest_lease = try store.acquireSharedLease(dest_key);
    defer dest_lease.release();
    const stats = fromSibling(&store, alloc, dest_key, .{
        .checkout = "/work/dst",
        .repo = "/work/repo/.git",
        .created_ns = 2,
        .last_used_ns = 200,
    });
    try testing.expect(stats.source_key == null);
    try testing.expectEqual(@as(u32, 0), stats.files_copied);
}

fn populateCache(alloc: Allocator, io: Io, cache_dir: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, try Io.Dir.path.join(alloc, &.{ cache_dir, "h" }));
    try Io.Dir.cwd().createDirPath(io, try Io.Dir.path.join(alloc, &.{ cache_dir, "o", "abcd" }));
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ cache_dir, "h", "manifest" }),
        .data = "manifest-bytes",
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ cache_dir, "o", "abcd", "binary" }),
        .data = "output-bytes",
    });
}
