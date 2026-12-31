//! Collect managed checkout caches and opted-in global-cache layers.
//!
//! Global collection reports apparent bytes. Dry-run skips every destructive
//! cleanup, including stale runs and interrupted trash deletion.
//!
//! A cache is collected when its checkout directory no longer exists, when it
//! has gone idle past the retention window, or when the managed caches exceed
//! the size budget. Collection removes the whole checkout cache, never files
//! inside one: Zig's manifests name output directories by a digest that is not
//! stored alongside them, so a partial deletion leaves a manifest that hits
//! and then fails on a missing output.

const std = @import("std");
const ArrayList = std.ArrayList;
const AutoHashMap = std.AutoHashMap;
const fmt = std.fmt;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const global = @import("global.zig");
const global_gc = @import("global_gc.zig");
const Store = @import("Store.zig");
const tree = @import("tree.zig");

const log = std.log.scoped(.shed);

pub const GlobalState = global_gc.State;
pub const GlobalStats = global_gc.Stats;

// ast-grep-ignore: public-struct-field-default -- options bag: callers override one knob
pub const Options = struct {
    idle_days: u32 = Store.default_idle_days,
    max_size: u64 = Store.default_max_size,
    global_max_size: u64 = Store.default_global_max_size,
    dry_run: bool = false,
};

pub const Reason = enum {
    checkout_gone,
    idle,
    over_budget,

    pub fn label(self: Reason) []const u8 {
        return switch (self) {
            .checkout_gone => "checkout gone",
            .idle => "idle",
            .over_budget => "over budget",
        };
    }
};

pub const Removal = struct {
    key: []const u8,
    checkout: ?[]const u8,
    bytes: u64,
    reason: Reason,
};

pub const Stats = struct {
    scanned: usize,
    removals: []const Removal,
    removed_bytes: u64,
    remaining_count: usize,
    remaining_bytes: u64,
    busy: usize,
    store_files: u64,
    store_bytes: u64,
    trash_entries: usize,
    trash_bytes: u64,
    stale_runs: usize,
    stale_run_bytes: u64,
    global: GlobalStats,

    pub const empty: Stats = .{
        .scanned = 0,
        .removals = &.{},
        .removed_bytes = 0,
        .remaining_count = 0,
        .remaining_bytes = 0,
        .busy = 0,
        .store_files = 0,
        .store_bytes = 0,
        .trash_entries = 0,
        .trash_bytes = 0,
        .stale_runs = 0,
        .stale_run_bytes = 0,
        .global = .empty,
    };
};

const Entry = struct {
    key: []const u8,
    dir: []const u8,
    checkout: ?[]const u8,
    size: u64,
    last_used_ns: i64,
    gone: bool,
};

const Mark = struct {
    index: usize,
    reason: Reason,
};

const TrashStats = struct {
    entries: usize = 0,
    bytes: u64 = 0,
};

pub fn collect(store: *Store, alloc: Allocator, opts: Options, now_ns: i64) !Stats {
    try store.ensure();
    const worktrees = try store.worktreesDir(alloc);
    const trash_dir = try Io.Dir.path.join(alloc, &.{ worktrees, Store.trash_dir_name });
    var global_stats: GlobalStats = .empty;
    const global_trash = global_gc.recoverTrash(store, alloc, opts.dry_run);
    global_stats.trash_entries = global_trash.entries;
    global_stats.trash_bytes = global_trash.bytes;
    const trash_stats = try cleanTrash(store, alloc, trash_dir, opts.dry_run);
    const stale_stats = global.cleanStaleRunsWithOptions(
        store,
        alloc,
        store.io,
        now_ns,
        .{ .dry_run = opts.dry_run },
    ) catch |err| blk: {
        log.debug("stale run cleanup failed: {t}", .{err});
        break :blk global.StaleRunStats{ .count = 0, .bytes = 0 };
    };

    const keys = try store.listKeys(alloc);
    var entries: ArrayList(Entry) = .empty;
    var total_bytes: u64 = 0;
    for (keys) |key| {
        const dir = try store.entryDir(alloc, key);
        const stat = Io.Dir.cwd().statFile(store.io, dir, .{}) catch continue;
        const rec = store.readRecord(alloc, key);
        const cache = try store.cacheDir(alloc, key);
        const size = tree.size(alloc, store.io, cache) catch 0;
        const last_used_ns: i64 = if (rec) |r| r.last_used_ns else @intCast(stat.mtime.nanoseconds);
        const checkout: ?[]const u8 = if (rec) |r| r.checkout else null;
        const gone = if (checkout) |path| !tree.exists(store.io, path) else false;
        try entries.append(alloc, .{
            .key = key,
            .dir = dir,
            .checkout = checkout,
            .size = size,
            .last_used_ns = last_used_ns,
            .gone = gone,
        });
        total_bytes +|= size;
    }

    var marks: ArrayList(Mark) = .empty;
    const marked = try alloc.alloc(bool, entries.items.len);
    @memset(marked, false);

    const idle_ns: i128 = @as(i128, opts.idle_days) * 86400 * 1_000_000_000;
    var remaining_bytes = total_bytes;
    for (entries.items, 0..) |entry, i| {
        const reason: ?Reason = if (entry.gone)
            .checkout_gone
        else if (opts.idle_days > 0 and now_ns >= entry.last_used_ns and
            @as(i128, now_ns - entry.last_used_ns) > idle_ns)
            .idle
        else
            null;
        if (reason) |r| {
            try marks.append(alloc, .{ .index = i, .reason = r });
            marked[i] = true;
            remaining_bytes -|= entry.size;
        }
    }

    if (opts.max_size > 0 and remaining_bytes > opts.max_size) {
        var order: ArrayList(usize) = .empty;
        for (entries.items, 0..) |_, i| {
            if (!marked[i]) try order.append(alloc, i);
        }
        mem.sort(usize, order.items, entries.items, oldestFirst);
        for (order.items) |i| {
            if (remaining_bytes <= opts.max_size) break;
            try marks.append(alloc, .{ .index = i, .reason = .over_budget });
            marked[i] = true;
            remaining_bytes -|= entries.items[i].size;
        }
    }

    var stats: Stats = .empty;
    stats.trash_entries = trash_stats.entries;
    stats.trash_bytes = trash_stats.bytes;
    stats.stale_runs = stale_stats.count;
    stats.stale_run_bytes = stale_stats.bytes;
    stats.scanned = entries.items.len;
    stats.remaining_count = entries.items.len;
    stats.remaining_bytes = total_bytes;

    var removals: ArrayList(Removal) = .empty;
    var trash_paths: ArrayList([]const u8) = .empty;

    {
        const coord = try store.lockCoordination();
        defer store.unlockFile(coord);

        if (!opts.dry_run) try Io.Dir.cwd().createDirPath(store.io, trash_dir);

        for (marks.items) |mark| {
            const entry = entries.items[mark.index];
            const lease_file_path = try Io.Dir.path.join(alloc, &.{ entry.dir, Store.lease_name });
            const lease_file = Io.Dir.cwd().createFile(store.io, lease_file_path, .{
                .read = true,
                .truncate = false,
            }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            const locked = lease_file.tryLock(store.io, .exclusive) catch {
                lease_file.close(store.io);
                continue;
            };
            if (!locked) {
                lease_file.close(store.io);
                stats.busy += 1;
                continue;
            }

            if (opts.dry_run) {
                lease_file.unlock(store.io);
                lease_file.close(store.io);
            } else {
                const trash_path = try uniqueTrashPath(alloc, store.io, trash_dir, entry.key);
                Io.Dir.renameAbsolute(entry.dir, trash_path, store.io) catch |err| switch (err) {
                    error.FileNotFound => {
                        lease_file.unlock(store.io);
                        lease_file.close(store.io);
                        continue;
                    },
                    else => {
                        lease_file.unlock(store.io);
                        lease_file.close(store.io);
                        return err;
                    },
                };
                lease_file.unlock(store.io);
                lease_file.close(store.io);
                try trash_paths.append(alloc, trash_path);
            }

            try removals.append(alloc, .{
                .key = entry.key,
                .checkout = entry.checkout,
                .bytes = entry.size,
                .reason = mark.reason,
            });
            stats.removed_bytes +|= entry.size;
        }
    }

    if (!opts.dry_run) {
        for (trash_paths.items) |path| {
            Io.Dir.cwd().deleteTree(store.io, path) catch |err| {
                log.debug("trash entry {s} was not removed: {t}", .{ path, err });
            };
        }
    }

    stats.removals = try removals.toOwnedSlice(alloc);
    stats.remaining_count -= stats.removals.len;
    stats.remaining_bytes = total_bytes -| stats.removed_bytes;

    const pruned = if (opts.dry_run)
        try pruneStoreDryRun(store, alloc, stats.removals)
    else
        try store.pruneStore(alloc, false);
    stats.store_files = pruned.files;
    stats.store_bytes = pruned.bytes;

    if (opts.global_max_size > 0) {
        const collected = global_gc.collect(store, alloc, .{
            .max_size = opts.global_max_size,
            .dry_run = opts.dry_run,
        });
        global_stats.state = collected.state;
        global_stats.bytes = collected.bytes;
        global_stats.reason = collected.reason;
        if (!opts.dry_run) _ = global_gc.recoverTrash(store, alloc, false);
    }
    stats.global = global_stats;
    return stats;
}

fn oldestFirst(entries: []const Entry, a: usize, b: usize) bool {
    if (entries[a].last_used_ns != entries[b].last_used_ns) {
        return entries[a].last_used_ns < entries[b].last_used_ns;
    }
    return mem.order(u8, entries[a].key, entries[b].key) == .lt;
}

fn uniqueTrashPath(alloc: Allocator, io: Io, trash_dir: []const u8, key: []const u8) ![]const u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    const hex = fmt.bytesToHex(random, .lower);
    const name = try alloc.print("{s}-{s}", .{ key, hex });
    return Io.Dir.path.join(alloc, &.{ trash_dir, name });
}

fn cleanTrash(
    store: *Store,
    alloc: Allocator,
    trash_dir: []const u8,
    dry_run: bool,
) !TrashStats {
    const open_result = Io.Dir.cwd().openDir(store.io, trash_dir, .{ .iterate = true });
    var dir = open_result catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer dir.close(store.io);

    var stats: TrashStats = .{};
    var it = dir.iterate();
    while (true) {
        const maybe_entry = it.next(store.io) catch |err| {
            log.debug("trash walk stopped: {t}", .{err});
            break;
        };
        const entry = maybe_entry orelse break;
        const path = Io.Dir.path.join(alloc, &.{ trash_dir, entry.name }) catch continue;
        const measured = trashEntrySize(alloc, store.io, path) catch |err| blk: {
            log.debug("trash entry {s} could not be measured: {t}", .{ path, err });
            break :blk tree.StatusSize{ .bytes = 0, .complete = false };
        };
        if (!dry_run) {
            Io.Dir.cwd().deleteTree(store.io, path) catch |err| {
                log.debug("trash entry {s} was not removed: {t}", .{ path, err });
                continue;
            };
        }
        stats.entries += 1;
        stats.bytes +|= measured.bytes;
    }
    return stats;
}

fn trashEntrySize(alloc: Allocator, io: Io, path: []const u8) !tree.StatusSize {
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind == .file) return .{ .bytes = stat.size, .complete = true };
    return tree.statusSize(alloc, io, path);
}

fn pruneStoreDryRun(
    store: *Store,
    alloc: Allocator,
    removals: []const Removal,
) !Store.PruneStats {
    const removed_links = try removedLinks(store, alloc, removals);
    const store_dir = try store.storeDir(alloc);
    var dir = Io.Dir.cwd().openDir(
        store.io,
        store_dir,
        .{ .iterate = true },
    ) catch |err| switch (err) {
        error.FileNotFound => return .empty,
        else => return err,
    };
    defer dir.close(store.io);

    var stats: Store.PruneStats = .empty;
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(store.io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(store.io, entry.basename, .{}) catch continue;
        const inode: u64 = @intCast(stat.inode);
        const removed = removed_links.get(inode) orelse 0;
        const link_count: u64 = @intCast(stat.nlink);
        if (link_count -| removed > 1) continue;
        stats.files += 1;
        stats.bytes +|= stat.size;
    }
    return stats;
}

fn removedLinks(
    store: *Store,
    alloc: Allocator,
    removals: []const Removal,
) !AutoHashMap(u64, u64) {
    var links: AutoHashMap(u64, u64) = .init(alloc);
    for (removals) |removal| {
        const cache = try store.cacheDir(alloc, removal.key);
        try countCacheLinks(store, alloc, cache, &links);
    }
    return links;
}

fn countCacheLinks(
    store: *Store,
    alloc: Allocator,
    cache: []const u8,
    links: *AutoHashMap(u64, u64),
) !void {
    var dir = Io.Dir.cwd().openDir(store.io, cache, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(store.io);
    var walker = try dir.walk(alloc);
    defer walker.deinit();

    while (try walker.next(store.io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(store.io, entry.basename, .{}) catch continue;
        if (stat.nlink <= 1) continue;
        const inode: u64 = @intCast(stat.inode);
        const gop = try links.getOrPut(inode);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
}

fn makeEntry(
    store: *Store,
    alloc: Allocator,
    root: []const u8,
    key: []const u8,
    checkout: []const u8,
    last_used_ns: i64,
    payload: []const u8,
) !void {
    var lease = try store.acquireSharedLease(key);
    lease.release();
    const cache = try store.cacheDir(alloc, key);
    try Io.Dir.cwd().createDirPath(store.io, try Io.Dir.path.join(alloc, &.{ cache, "o" }));
    try Io.Dir.cwd().writeFile(store.io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ cache, "o", "blob" }),
        .data = payload,
    });
    _ = root;
    try store.writeRecord(key, .{
        .checkout = checkout,
        .repo = null,
        .created_ns = 1,
        .last_used_ns = last_used_ns,
    });
}

fn writeTestFile(
    alloc: Allocator,
    io: Io,
    base: []const u8,
    rel: []const u8,
    data: []const u8,
) !void {
    const path = try Io.Dir.path.join(alloc, &.{ base, rel });
    const parent = Io.Dir.path.dirname(path) orelse base;
    try Io.Dir.cwd().createDirPath(io, parent);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn makeRunLease(alloc: Allocator, io: Io, run_dir: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ run_dir, global.run_lease_name }),
        .data = "",
    });
}

test "collect removes a cache whose checkout is gone" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const live = try Io.Dir.path.join(alloc, &.{ root, "live" });
    try Io.Dir.cwd().createDirPath(io, live);
    const gone = try Io.Dir.path.join(alloc, &.{ root, "gone" });

    const key_live = try Store.keyFor(alloc, live);
    const key_gone = try Store.keyFor(alloc, gone);
    const now: i64 = 1_000_000_000_000;
    try makeEntry(&store, alloc, root, key_live, live, now, "live");
    try makeEntry(&store, alloc, root, key_gone, gone, now, "gone");

    const stats = try collect(&store, alloc, .{}, now);
    try testing.expectEqual(@as(usize, 2), stats.scanned);
    try testing.expectEqual(@as(usize, 1), stats.removals.len);
    try testing.expectEqual(Reason.checkout_gone, stats.removals[0].reason);
    try testing.expectEqualStrings(key_gone, stats.removals[0].key);
    try testing.expect(!tree.exists(io, try store.entryDir(alloc, key_gone)));
    try testing.expect(tree.exists(io, try store.entryDir(alloc, key_live)));
}

test "collect removes an idle cache" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const live = try Io.Dir.path.join(alloc, &.{ root, "live" });
    try Io.Dir.cwd().createDirPath(io, live);
    const key = try Store.keyFor(alloc, live);
    const now: i64 = 1_000_000_000_000_000_000;
    const twenty_days_ago = now - 20 * 86400 * 1_000_000_000;
    try makeEntry(&store, alloc, root, key, live, twenty_days_ago, "old");

    const stats = try collect(&store, alloc, .{ .idle_days = 14 }, now);
    try testing.expectEqual(@as(usize, 1), stats.removals.len);
    try testing.expectEqual(Reason.idle, stats.removals[0].reason);
    try testing.expect(!tree.exists(io, try store.entryDir(alloc, key)));
}

test "collect keeps a busy cache and takes it later" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const gone = try Io.Dir.path.join(alloc, &.{ root, "gone" });
    const key = try Store.keyFor(alloc, gone);
    const now: i64 = 1_000_000_000_000;
    try makeEntry(&store, alloc, root, key, gone, now, "gone");

    var lease = try store.acquireSharedLease(key);
    const busy = try collect(&store, alloc, .{}, now);
    try testing.expectEqual(@as(usize, 0), busy.removals.len);
    try testing.expectEqual(@as(usize, 1), busy.busy);
    try testing.expect(tree.exists(io, try store.entryDir(alloc, key)));

    lease.release();
    const later = try collect(&store, alloc, .{}, now);
    try testing.expectEqual(@as(usize, 1), later.removals.len);
    try testing.expect(!tree.exists(io, try store.entryDir(alloc, key)));
}

test "collect evicts least recently used caches over the budget" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const live = try Io.Dir.path.join(alloc, &.{ root, "live" });
    try Io.Dir.cwd().createDirPath(io, live);
    const now: i64 = 1_000_000_000_000;
    const old_key = try Store.keyFor(alloc, "/checkouts/old");
    const new_key = try Store.keyFor(alloc, "/checkouts/new");
    try makeEntry(&store, alloc, root, old_key, live, now - 1000, "0123456789");
    try makeEntry(&store, alloc, root, new_key, live, now - 500, "0123456789");

    const stats = try collect(&store, alloc, .{
        .max_size = 15,
        .idle_days = 14,
    }, now);
    try testing.expectEqual(@as(usize, 1), stats.removals.len);
    try testing.expectEqual(Reason.over_budget, stats.removals[0].reason);
    try testing.expectEqualStrings(old_key, stats.removals[0].key);
    try testing.expect(tree.exists(io, try store.entryDir(alloc, new_key)));
}

test "collect removes stale overlay runs and keeps fresh ones" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();
    const p = try global.paths(alloc, &store);
    try Io.Dir.cwd().createDirPath(io, p.runs);

    const old_run = try Io.Dir.path.join(alloc, &.{ p.runs, "oldrun" });
    const old_nested = try Io.Dir.path.join(alloc, &.{ old_run, "work", "work" });
    try Io.Dir.cwd().createDirPath(io, old_nested);
    try Io.Dir.cwd().setFilePermissions(io, old_nested, .fromMode(0o000), .{});
    try makeRunLease(alloc, io, old_run);
    const young_run = try Io.Dir.path.join(alloc, &.{ p.runs, "youngrun" });
    const young_nested = try Io.Dir.path.join(alloc, &.{ young_run, "work", "work" });
    try Io.Dir.cwd().createDirPath(io, young_nested);
    try Io.Dir.cwd().setFilePermissions(io, young_nested, .fromMode(0o000), .{});
    try makeRunLease(alloc, io, young_run);

    const old_time: i64 = 1_000_000_000_000_000_000;
    try Io.Dir.cwd().setTimestamps(io, old_run, .{
        .access_timestamp = .{ .new = .{ .nanoseconds = old_time } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = old_time } },
    });
    const now = old_time + global.stale_run_ns + 1;
    try Io.Dir.cwd().setTimestamps(io, young_run, .{
        .access_timestamp = .{ .new = .{ .nanoseconds = now - 1 } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = now - 1 } },
    });

    const stats = try collect(&store, alloc, .{}, now);
    try testing.expectEqual(@as(usize, 0), stats.scanned);
    try testing.expectEqual(@as(usize, 1), stats.stale_runs);
    try testing.expect(!tree.exists(io, old_run));
    try testing.expect(tree.exists(io, young_run));
}

test "dry run reports removals without touching the cache" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const gone = try Io.Dir.path.join(alloc, &.{ root, "gone" });
    const key = try Store.keyFor(alloc, gone);
    try makeEntry(&store, alloc, root, key, gone, 1_000, "gone");

    const p = try global.paths(alloc, &store);
    const stale_run = try Io.Dir.path.join(alloc, &.{ p.runs, "stale" });
    try Io.Dir.cwd().createDirPath(io, stale_run);
    try makeRunLease(alloc, io, stale_run);
    const worktrees = try store.worktreesDir(alloc);
    const pending_trash = try Io.Dir.path.join(
        alloc,
        &.{ worktrees, Store.trash_dir_name, "pending" },
    );
    try Io.Dir.cwd().createDirPath(io, pending_trash);
    const loose_trash = try Io.Dir.path.join(alloc, &.{ worktrees, Store.trash_dir_name, "loose" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = loose_trash, .data = "fourteen-bytes" });

    const now: i64 = 1_000_000_000_000_000_000;
    const old_time = now - global.stale_run_ns - 1;
    try Io.Dir.cwd().setTimestamps(io, stale_run, .{
        .access_timestamp = .{ .new = .{ .nanoseconds = old_time } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = old_time } },
    });
    const stats = try collect(&store, alloc, .{ .dry_run = true }, now);
    try testing.expectEqual(@as(usize, 1), stats.removals.len);
    try testing.expectEqual(@as(usize, 2), stats.trash_entries);
    try testing.expectEqual(@as(u64, 14), stats.trash_bytes);
    try testing.expectEqual(@as(usize, 1), stats.stale_runs);
    try testing.expect(tree.exists(io, try store.entryDir(alloc, key)));
    try testing.expect(tree.exists(io, stale_run));
    try testing.expect(tree.exists(io, pending_trash));
    try testing.expect(tree.exists(io, loose_trash));
}

test "dry run includes store blobs released by selected caches" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store: Store = .init(alloc, io, root);
    try store.ensure();

    const live = try Io.Dir.path.join(alloc, &.{ root, "live" });
    try Io.Dir.cwd().createDirPath(io, live);
    const gone = try Io.Dir.path.join(alloc, &.{ root, "gone" });
    const live_key = try Store.keyFor(alloc, live);
    const gone_key = try Store.keyFor(alloc, gone);
    try makeEntry(&store, alloc, root, live_key, live, 1_000, "live");
    try makeEntry(&store, alloc, root, gone_key, gone, 1_000, "gone");

    const store_dir = try store.storeDir(alloc);
    const blob_a = try Io.Dir.path.join(alloc, &.{ store_dir, "aa", "one" });
    const blob_b = try Io.Dir.path.join(alloc, &.{ store_dir, "bb", "two" });
    try writeTestFile(alloc, io, store_dir, "aa/one", "abc");
    try writeTestFile(alloc, io, store_dir, "bb/two", "defg");
    const gone_cache = try store.cacheDir(alloc, gone_key);
    const live_cache = try store.cacheDir(alloc, live_key);
    const gone_a = try Io.Dir.path.join(alloc, &.{ gone_cache, "o", "a" });
    const gone_b = try Io.Dir.path.join(alloc, &.{ gone_cache, "o", "b" });
    const live_b = try Io.Dir.path.join(alloc, &.{ live_cache, "o", "b" });
    try Io.Dir.hardLink(Io.Dir.cwd(), blob_a, Io.Dir.cwd(), gone_a, io, .{});
    try Io.Dir.hardLink(Io.Dir.cwd(), blob_b, Io.Dir.cwd(), gone_b, io, .{});
    try Io.Dir.hardLink(Io.Dir.cwd(), blob_b, Io.Dir.cwd(), live_b, io, .{});

    const stats = try collect(&store, alloc, .{ .dry_run = true }, 1_000);
    try testing.expectEqual(@as(usize, 1), stats.removals.len);
    try testing.expectEqual(@as(u64, 1), stats.store_files);
    try testing.expectEqual(@as(u64, 3), stats.store_bytes);
    try testing.expect(tree.exists(io, blob_a));
    try testing.expect(tree.exists(io, blob_b));
}
