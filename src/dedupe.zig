//! Hardlink identical output files across managed caches.
//!
//! Zig's local cache names outputs by a digest, but the bytes behind the same
//! digest can differ between checkouts because debug information embeds the
//! build path. Deduplication therefore compares file contents, not names, and
//! only considers files that share a size with another file somewhere in the
//! managed caches. Manifests (`h/`), configuration blobs (`c/`), and ZIR
//! (`z/`) are never touched: Zig writes all three in place.

const std = @import("std");
const ArrayList = std.ArrayList;
const atomic = std.atomic;
const AutoHashMap = std.AutoHashMap;
const Blake3 = std.crypto.hash.Blake3;
const fmt = std.fmt;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const Child = process.Child;
const testing = std.testing;
const Thread = std.Thread;

const lease_test = @import("lease_test.zig");
const Store = @import("Store.zig");
const tree = @import("tree.zig");

const log = std.log.scoped(.shed);

// ast-grep-ignore: public-struct-field-default -- options bag: callers override one knob
pub const Options = struct {
    dry_run: bool = false,
};

pub const Stats = struct {
    files_scanned: u64,
    files_hashed: u64,
    hashed_bytes: u64,
    groups_linked: u64,
    files_linked: u64,
    saved_bytes: u64,
    store_files: u64,
    store_bytes: u64,
    busy: usize,

    pub const empty: Stats = .{
        .files_scanned = 0,
        .files_hashed = 0,
        .hashed_bytes = 0,
        .groups_linked = 0,
        .files_linked = 0,
        .saved_bytes = 0,
        .store_files = 0,
        .store_bytes = 0,
        .busy = 0,
    };
};

const Entry = struct {
    path: []const u8,
    size: u64,
    inode: u64,
};

pub fn run(store: *Store, arena: Allocator, opts: Options) !Stats {
    try store.ensure();

    var stats: Stats = .empty;
    var leases: ArrayList(Store.Lease) = .empty;
    defer for (leases.items) |*lease| lease.release();

    var entries: ArrayList(Entry) = .empty;
    const keys = try store.listKeys(arena);
    for (keys) |key| {
        const rec = store.readRecord(arena, key);
        if (rec) |r| {
            if (r.incremental) continue;
        }
        // A dry-run probes and releases so its report matches the real run.
        // A real run holds every included cache through hashing and replacement.
        var lease = (try store.tryAcquireExclusiveLease(arena, key)) orelse {
            stats.busy += 1;
            continue;
        };
        if (opts.dry_run) {
            lease.release();
        } else {
            leases.append(arena, lease) catch |err| {
                lease.release();
                return err;
            };
        }

        const cache = try store.cacheDir(arena, key);
        const o_dir = try Io.Dir.path.join(arena, &.{ cache, "o" });
        const open_result = Io.Dir.cwd().openDir(store.io, o_dir, .{ .iterate = true });
        var dir = open_result catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(store.io);

        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(store.io)) |walk_entry| {
            if (walk_entry.kind != .file) continue;
            const stat = walk_entry.dir.statFile(store.io, walk_entry.basename, .{}) catch continue;
            const path = try Io.Dir.path.join(arena, &.{ o_dir, walk_entry.path });
            try entries.append(arena, .{ .path = path, .size = stat.size, .inode = stat.inode });
        }
    }

    mem.sort(Entry, entries.items, {}, bySizeThenPath);

    stats.files_scanned = entries.items.len;
    const store_dir = try store.storeDir(arena);

    const entry_jobs = try arena.alloc(?usize, entries.items.len);
    @memset(entry_jobs, null);
    var groups: ArrayList(CandidateGroup) = .empty;
    var jobs: ArrayList(HashJob) = .empty;
    try collectHashJobs(arena, entries.items, entry_jobs, &groups, &jobs);

    const digests = try arena.alloc(?[32]u8, jobs.items.len);
    @memset(digests, null);
    if (jobs.items.len > 0) {
        try hashJobs(store.io, jobs.items, digests);
        for (jobs.items, digests) |job, digest| {
            if (digest == null) continue;
            stats.files_hashed += 1;
            stats.hashed_bytes +|= job.size;
        }
    }
    try linkCandidateGroups(
        store,
        arena,
        store_dir,
        entries.items,
        entry_jobs,
        groups.items,
        digests,
        opts,
        &stats,
    );

    const pruned = try store.pruneStore(arena, opts.dry_run);
    stats.store_files = pruned.files;
    stats.store_bytes = pruned.bytes;
    return stats;
}

fn bySizeThenPath(_: void, a: Entry, b: Entry) bool {
    if (a.size != b.size) return a.size < b.size;
    return mem.order(u8, a.path, b.path) == .lt;
}

const CandidateGroup = struct {
    start: usize,
    end: usize,
};

const HashJob = struct {
    path: []const u8,
    size: u64,
};

const max_hash_workers = 32;
const parallel_job_threshold = 8;

fn collectHashJobs(
    arena: Allocator,
    entries: []const Entry,
    entry_jobs: []?usize,
    groups: *ArrayList(CandidateGroup),
    jobs: *ArrayList(HashJob),
) !void {
    var group_inodes: AutoHashMap(u64, void) = .init(arena);
    var inode_jobs: AutoHashMap(u64, usize) = .init(arena);
    var start: usize = 0;
    while (start < entries.len) {
        var end = start + 1;
        while (end < entries.len and entries[end].size == entries[start].size) end += 1;
        if (end - start >= 2) {
            group_inodes.clearRetainingCapacity();
            for (entries[start..end]) |entry| try group_inodes.put(entry.inode, {});
            // Every path in the group is already the same inode, so no link is possible.
            if (group_inodes.count() >= 2) {
                try groups.append(arena, .{ .start = start, .end = end });
                inode_jobs.clearRetainingCapacity();
                for (entries[start..end], start..) |entry, entry_index| {
                    const gop = try inode_jobs.getOrPut(entry.inode);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = jobs.items.len;
                        try jobs.append(arena, .{ .path = entry.path, .size = entry.size });
                    }
                    entry_jobs[entry_index] = gop.value_ptr.*;
                }
            }
        }
        start = end;
    }
}

const HashContext = struct {
    io: Io,
    jobs: []const HashJob,
    digests: []?[32]u8,
    next: atomic.Value(usize) = .init(0),

    fn worker(self: *HashContext) void {
        while (self.nextIndex()) |index| {
            self.digests[index] = hashFile(self.io, self.jobs[index].path) catch null;
        }
    }

    fn nextIndex(self: *HashContext) ?usize {
        const index = self.next.fetchAdd(1, .monotonic);
        return if (index < self.jobs.len) index else null;
    }
};

fn hashJobs(io: Io, jobs: []const HashJob, digests: []?[32]u8) !void {
    var context: HashContext = .{ .io = io, .jobs = jobs, .digests = digests };
    const cpu_count = Thread.getCpuCount() catch 1;
    const limit = @min(@max(cpu_count, 1), max_hash_workers);
    const workers = @min(jobs.len, limit);
    if (jobs.len >= parallel_job_threshold and workers > 1) {
        var group: Io.Group = .init;
        var started: usize = 0;
        while (started < workers) {
            group.concurrent(io, HashContext.worker, .{&context}) catch break;
            started += 1;
        }
        if (started > 0) {
            try group.await(io);
            return;
        }
    }
    context.worker();
}

fn linkCandidateGroups(
    store: *Store,
    arena: Allocator,
    store_dir: []const u8,
    entries: []const Entry,
    entry_jobs: []const ?usize,
    groups: []const CandidateGroup,
    digests: []const ?[32]u8,
    opts: Options,
    stats: *Stats,
) !void {
    var by_hash: AutoHashMap([32]u8, ArrayList(usize)) = .init(arena);
    for (groups) |candidate| {
        const group = entries[candidate.start..candidate.end];
        by_hash.clearRetainingCapacity();
        for (0..group.len) |offset| {
            const job_index = entry_jobs[candidate.start + offset] orelse continue;
            const digest = digests[job_index] orelse continue;
            const gop = try by_hash.getOrPut(digest);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(arena, offset);
        }
        var it = by_hash.iterator();
        while (it.next()) |hash_entry| {
            const list = hash_entry.value_ptr.items;
            if (list.len < 2) continue;
            try linkHashGroup(
                store,
                arena,
                store_dir,
                group,
                list,
                hash_entry.key_ptr.*,
                opts,
                stats,
            );
        }
    }
}

fn linkHashGroup(
    store: *Store,
    arena: Allocator,
    store_dir: []const u8,
    group: []const Entry,
    list: []const usize,
    digest: [32]u8,
    opts: Options,
    stats: *Stats,
) !void {
    const canonical = group[list[0]];
    var distinct_inodes: AutoHashMap(u64, void) = .init(arena);
    for (list) |index| {
        try distinct_inodes.put(group[index].inode, {});
    }
    const copies = distinct_inodes.count();
    if (copies < 2) return;

    const saved_each = canonical.size;
    stats.saved_bytes +|= saved_each *| (copies - 1);

    var to_link: u32 = 0;
    for (list) |index| {
        if (group[index].inode != canonical.inode) to_link += 1;
    }
    stats.files_linked += to_link;
    stats.groups_linked += 1;
    if (opts.dry_run) return;

    const hex = fmt.bytesToHex(digest, .lower);
    const shard = try Io.Dir.path.join(arena, &.{ store_dir, hex[0..2] });
    try Io.Dir.cwd().createDirPath(store.io, shard);
    const blob_path = try Io.Dir.path.join(arena, &.{ shard, &hex });

    if (!tree.exists(store.io, blob_path)) {
        const link_result = Io.Dir.hardLink(
            Io.Dir.cwd(),
            canonical.path,
            Io.Dir.cwd(),
            blob_path,
            store.io,
            .{},
        );
        link_result catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return,
        };
    }

    for (list) |index| {
        const entry = group[index];
        if (entry.inode == canonical.inode) continue;
        replaceWithLink(arena, store.io, entry.path, blob_path) catch continue;
    }
}

fn replaceWithLink(arena: Allocator, io: Io, dest_path: []const u8, blob_path: []const u8) !void {
    var random: [8]u8 = undefined;
    io.random(&random);
    const suffix = fmt.bytesToHex(random, .lower);
    const dir_name = Io.Dir.path.dirname(dest_path) orelse ".";
    const base_name = Io.Dir.path.basename(dest_path);
    const temp_name = try arena.print("{s}.shed-link-{s}", .{ base_name, suffix });
    const temp_path = try Io.Dir.path.join(arena, &.{ dir_name, temp_name });

    try Io.Dir.hardLink(Io.Dir.cwd(), blob_path, Io.Dir.cwd(), temp_path, io, .{});
    errdefer Io.Dir.cwd().deleteFile(io, temp_path) catch |err| {
        log.debug("temp link was not removed: {t}", .{err});
    };
    try Io.Dir.renameAbsolute(temp_path, dest_path, io);
}

fn hashFile(io: Io, path: []const u8) ![32]u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);

    var hasher: Blake3 = .init(.{});
    var internal: [4096]u8 = undefined;
    var fr = file.reader(io, &internal);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = fr.interface.readSliceShort(&chunk) catch {
            return fr.err orelse error.ReadFailed;
        };
        if (n == 0) break;
        hasher.update(chunk[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn writeCacheFile(
    store: *Store,
    arena: Allocator,
    key: []const u8,
    rel_path: []const u8,
    data: []const u8,
) ![]const u8 {
    var lease = try store.acquireSharedLease(key);
    lease.release();
    const cache = try store.cacheDir(arena, key);
    const path = try Io.Dir.path.join(arena, &.{ cache, rel_path });
    const parent = Io.Dir.path.dirname(path) orelse cache;
    try Io.Dir.cwd().createDirPath(store.io, parent);
    try Io.Dir.cwd().writeFile(store.io, .{ .sub_path = path, .data = data });
    return path;
}

fn writeRecord(store: *Store, key: []const u8, checkout: []const u8) !void {
    try store.writeRecord(key, .{
        .checkout = checkout,
        .repo = null,
        .created_ns = 1,
        .last_used_ns = 1,
    });
}

test "dedupe hardlinks identical outputs through the store" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store: Store = .init(arena, io, root);
    try store.ensure();

    const checkout = try Io.Dir.path.join(arena, &.{ root, "checkout" });
    try Io.Dir.cwd().createDirPath(io, checkout);
    const key_a = try Store.keyFor(arena, "/work/a");
    const key_b = try Store.keyFor(arena, "/work/b");
    try writeRecord(&store, key_a, checkout);
    try writeRecord(&store, key_b, checkout);

    const path_a = try writeCacheFile(&store, arena, key_a, "o/aaaa/one", "identical-payload");
    const path_b = try writeCacheFile(&store, arena, key_b, "o/bbbb/two", "identical-payload");
    _ = try writeCacheFile(&store, arena, key_a, "o/aaaa/unique", "only-in-a");

    const stats = try run(&store, arena, .{});
    try testing.expectEqual(@as(u64, 1), stats.groups_linked);
    try testing.expectEqual(@as(u64, 1), stats.files_linked);
    try testing.expectEqual(@as(u64, 17), stats.saved_bytes);

    const stat_a = try Io.Dir.cwd().statFile(io, path_a, .{});
    const stat_b = try Io.Dir.cwd().statFile(io, path_b, .{});
    try testing.expectEqual(stat_a.inode, stat_b.inode);
    try testing.expect(stat_a.nlink >= 3);
}

test "dedupe dry run leaves files alone" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store: Store = .init(arena, io, root);
    try store.ensure();

    const checkout = try Io.Dir.path.join(arena, &.{ root, "checkout" });
    try Io.Dir.cwd().createDirPath(io, checkout);
    const key_a = try Store.keyFor(arena, "/work/a");
    const key_b = try Store.keyFor(arena, "/work/b");
    try writeRecord(&store, key_a, checkout);
    try writeRecord(&store, key_b, checkout);
    const path_a = try writeCacheFile(&store, arena, key_a, "o/aaaa/one", "same-bytes");
    const path_b = try writeCacheFile(&store, arena, key_b, "o/bbbb/two", "same-bytes");

    const stats = try run(&store, arena, .{ .dry_run = true });
    try testing.expectEqual(@as(u64, 10), stats.saved_bytes);
    const stat_a = try Io.Dir.cwd().statFile(io, path_a, .{});
    const stat_b = try Io.Dir.cwd().statFile(io, path_b, .{});
    try testing.expect(stat_a.inode != stat_b.inode);
}

test "dedupe links duplicate outputs across many size groups" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store: Store = .init(arena, io, root);
    try store.ensure();
    const checkout = try Io.Dir.path.join(arena, &.{ root, "checkout" });
    try Io.Dir.cwd().createDirPath(io, checkout);

    for (0..16) |i| {
        const key_a = try Store.keyFor(arena, try arena.print("/work/a-{d}", .{i}));
        const key_b = try Store.keyFor(arena, try arena.print("/work/b-{d}", .{i}));
        try writeRecord(&store, key_a, checkout);
        try writeRecord(&store, key_b, checkout);
        const payload = try arena.print("payload-{d:0>8}-padding", .{i});
        const rel_a = try arena.print("o/aaaa/one-{d}", .{i});
        const rel_b = try arena.print("o/bbbb/two-{d}", .{i});
        _ = try writeCacheFile(&store, arena, key_a, rel_a, payload);
        _ = try writeCacheFile(&store, arena, key_b, rel_b, payload);
    }

    const stats = try run(&store, arena, .{ .dry_run = true });
    try testing.expectEqual(@as(u64, 16), stats.groups_linked);
    try testing.expectEqual(@as(u64, 16), stats.files_linked);
}

test "dedupe skips a cache marked incremental" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store: Store = .init(arena, io, root);
    try store.ensure();

    const checkout = try Io.Dir.path.join(arena, &.{ root, "checkout" });
    try Io.Dir.cwd().createDirPath(io, checkout);
    const key_a = try Store.keyFor(arena, "/work/a");
    const key_b = try Store.keyFor(arena, "/work/b");
    try store.writeRecord(key_a, .{
        .checkout = checkout,
        .created_ns = 1,
        .last_used_ns = 1,
        .incremental = true,
    });
    try writeRecord(&store, key_b, checkout);
    _ = try writeCacheFile(&store, arena, key_a, "o/aaaa/one", "same-bytes");
    _ = try writeCacheFile(&store, arena, key_b, "o/bbbb/two", "same-bytes");

    const stats = try run(&store, arena, .{});
    try testing.expectEqual(@as(u64, 0), stats.saved_bytes);
}

fn dedupeLeaseHelper(arena: Allocator, io: Io) !void {
    var env = try lease_test.environment(arena);
    const root = env.get(lease_test.store_root_name) orelse return error.TestUnexpectedResult;
    const key = env.get(lease_test.checkout_key_name) orelse return error.TestUnexpectedResult;
    var store: Store = .init(arena, io, root);
    try store.ensure();
    var lease = try store.acquireSharedLease(key);
    defer lease.release();
    try lease_test.writeLine(io, "ready");
    try lease_test.waitForParent(io);
}

fn spawnDedupeHelper(
    arena: Allocator,
    io: Io,
    test_name: []const u8,
    root: []const u8,
    key: []const u8,
) !Child {
    var env = try lease_test.environment(arena);
    _ = env.orderedRemove("TESTINGX_FILTER");
    _ = env.orderedRemove("TESTINGX_SKIP");
    try env.put(lease_test.helper_mode_name, "dedupe");
    try env.put(lease_test.store_root_name, root);
    try env.put(lease_test.checkout_key_name, key);
    return lease_test.spawn(arena, io, test_name, &env);
}

test "dedupe skips a live cache across processes" {
    const test_name = "dedupe skips a live cache across processes";
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    if (try lease_test.isHelper(arena, "dedupe")) {
        try dedupeLeaseHelper(arena, io);
        return;
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store: Store = .init(arena, io, root);
    try store.ensure();
    const checkout = try Io.Dir.path.join(arena, &.{ root, "checkout" });
    try Io.Dir.cwd().createDirPath(io, checkout);
    const key_a = try Store.keyFor(arena, "/work/live-a");
    const key_b = try Store.keyFor(arena, "/work/live-b");
    try writeRecord(&store, key_a, checkout);
    try writeRecord(&store, key_b, checkout);
    const path_a = try writeCacheFile(&store, arena, key_a, "o/aaaa/one", "process-bytes");
    const path_b = try writeCacheFile(&store, arena, key_b, "o/bbbb/two", "process-bytes");

    var child = try spawnDedupeHelper(arena, io, test_name, root, key_a);
    defer child.kill(io);
    try testing.expectEqualStrings("ready", try lease_test.readLine(arena, io, &child));
    const dry = try run(&store, arena, .{ .dry_run = true });
    try testing.expectEqual(@as(usize, 1), dry.busy);
    try testing.expectEqual(@as(u64, 0), dry.groups_linked);
    const busy = try run(&store, arena, .{});
    try testing.expectEqual(@as(usize, 1), busy.busy);
    try testing.expectEqual(@as(u64, 0), busy.groups_linked);
    const busy_a = try Io.Dir.cwd().statFile(io, path_a, .{});
    const busy_b = try Io.Dir.cwd().statFile(io, path_b, .{});
    try testing.expect(busy_a.inode != busy_b.inode);

    try lease_test.stop(io, &child);
    const later = try run(&store, arena, .{});
    try testing.expectEqual(@as(usize, 0), later.busy);
    try testing.expectEqual(@as(u64, 1), later.groups_linked);
    const later_a = try Io.Dir.cwd().statFile(io, path_a, .{});
    const later_b = try Io.Dir.cwd().statFile(io, path_b, .{});
    try testing.expectEqual(later_a.inode, later_b.inode);
}

test "dedupe proceeds after a lease holder is interrupted" {
    const test_name = "dedupe proceeds after a lease holder is interrupted";
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    if (try lease_test.isHelper(arena, "dedupe")) {
        try dedupeLeaseHelper(arena, io);
        return;
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store: Store = .init(arena, io, root);
    try store.ensure();
    const checkout = try Io.Dir.path.join(arena, &.{ root, "checkout" });
    try Io.Dir.cwd().createDirPath(io, checkout);
    const key_a = try Store.keyFor(arena, "/work/interrupted-a");
    const key_b = try Store.keyFor(arena, "/work/interrupted-b");
    try writeRecord(&store, key_a, checkout);
    try writeRecord(&store, key_b, checkout);
    const path_a = try writeCacheFile(&store, arena, key_a, "o/aaaa/one", "interrupt-bytes");
    const path_b = try writeCacheFile(&store, arena, key_b, "o/bbbb/two", "interrupt-bytes");

    var child = try spawnDedupeHelper(arena, io, test_name, root, key_a);
    defer child.kill(io);
    try testing.expectEqualStrings("ready", try lease_test.readLine(arena, io, &child));
    lease_test.interrupt(io, &child);

    const stats = try run(&store, arena, .{});
    try testing.expectEqual(@as(usize, 0), stats.busy);
    try testing.expectEqual(@as(u64, 1), stats.groups_linked);
    const stat_a = try Io.Dir.cwd().statFile(io, path_a, .{});
    const stat_b = try Io.Dir.cwd().statFile(io, path_b, .{});
    try testing.expectEqual(stat_a.inode, stat_b.inode);
}
