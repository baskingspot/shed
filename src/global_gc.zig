//! Reset the global output generation when it exceeds an explicit budget.
//!
//! A generation lease excludes every build before accounting starts. Collection
//! renames all tool layers, then shared outputs, into trash and recreates empty
//! directories. Missing layouts cold-start without legacy manifests, so an
//! interrupted reset cannot leave a fresh manifest against a missing output.
//! Packages, worktrees, `global/v1`, and the legacy Zig cache stay untouched.

const std = @import("std");
const fmt = std.fmt;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const global = @import("global.zig");
const Store = @import("Store.zig");
const tree = @import("tree.zig");

const log = std.log.scoped(.shed);

pub const State = enum {
    disabled,
    kept,
    would_reset,
    reset,
    busy,
    failed,
};

// ast-grep-ignore: public-struct-field-default -- empty outcome: zero budget disables collection
pub const Stats = struct {
    state: State = .disabled,
    /// Apparent bytes in shared outputs and tool layers before a reset.
    bytes: u64 = 0,
    trash_entries: usize = 0,
    trash_bytes: u64 = 0,
    /// A busy reason or an allocator-owned path and error.
    reason: []const u8 = "",

    pub const empty: Stats = .{};
};

// ast-grep-ignore: public-struct-field-default -- collection mode: callers override one knob
pub const Options = struct {
    max_size: u64,
    dry_run: bool = false,
};

// ast-grep-ignore: public-struct-field-default -- empty recovery: no interrupted trash
pub const Trash = struct {
    entries: usize = 0,
    bytes: u64 = 0,
};

const trash_dir_name = ".trash";
const test_tool_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const test_tool_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

pub fn collect(store: *Store, arena: Allocator, opts: Options) Stats {
    if (opts.max_size == 0) return .empty;
    const p = global.paths(arena, store) catch |err| return failure(arena, "global/v2", err);
    const maybe_lease = global.tryAcquireGenerationLease(arena, store) catch |err| {
        return failure(arena, p.root, err);
    };
    var lease = maybe_lease orelse return .{
        .state = .busy,
        .reason = "a build is running",
    };
    defer lease.release();

    const tools = tree.statusSize(arena, store.io, p.tools) catch |err| {
        return failure(arena, p.tools, err);
    };
    if (!tools.complete) return failure(arena, p.tools, error.IncompleteGlobalAccounting);
    const outputs = tree.statusSize(arena, store.io, p.shared_o) catch |err| {
        return failure(arena, p.shared_o, err);
    };
    if (!outputs.complete) return failure(arena, p.shared_o, error.IncompleteGlobalAccounting);

    const total = tools.bytes +| outputs.bytes;
    if (total <= opts.max_size) return .{ .state = .kept, .bytes = total };
    if (opts.dry_run) return .{ .state = .would_reset, .bytes = total };

    const trash_dir = Io.Dir.path.join(arena, &.{ p.root, trash_dir_name }) catch |err| {
        return failure(arena, p.root, err);
    };
    Io.Dir.cwd().createDirPath(store.io, trash_dir) catch |err| {
        return failure(arena, trash_dir, err);
    };
    resetLayer(arena, store.io, trash_dir, p.tools, "tools") catch |err| {
        return failure(arena, p.tools, err);
    };
    resetLayer(arena, store.io, trash_dir, p.shared_o, "outputs") catch |err| {
        return failure(arena, p.shared_o, err);
    };
    return .{ .state = .reset, .bytes = total };
}

/// Remove or report interrupted reset trash without taking the generation
/// lease. Trash is never a lower layer, so builds can continue during cleanup.
pub fn recoverTrash(store: *Store, arena: Allocator, dry_run: bool) Trash {
    const p = global.paths(arena, store) catch return .{};
    const trash_dir = Io.Dir.path.join(arena, &.{ p.root, trash_dir_name }) catch return .{};
    var dir = Io.Dir.cwd().openDir(
        store.io,
        trash_dir,
        .{ .iterate = true },
    ) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => {
            log.debug("global trash could not be opened: {t}", .{err});
            return .{};
        },
    };
    defer dir.close(store.io);

    var stats: Trash = .{};
    var it = dir.iterate();
    while (true) {
        const maybe_entry = it.next(store.io) catch |err| {
            log.debug("global trash walk stopped: {t}", .{err});
            break;
        };
        const entry = maybe_entry orelse break;
        const path = Io.Dir.path.join(arena, &.{ trash_dir, entry.name }) catch continue;
        const measured = trashEntrySize(arena, store.io, path) catch |err| blk: {
            log.debug("global trash entry {s} could not be measured: {t}", .{ path, err });
            break :blk tree.StatusSize{ .bytes = 0, .complete = false };
        };
        if (!dry_run) {
            Io.Dir.cwd().deleteTree(store.io, path) catch |err| {
                log.debug("global trash entry {s} was not removed: {t}", .{ path, err });
                continue;
            };
        }
        stats.entries += 1;
        stats.bytes +|= measured.bytes;
    }
    return stats;
}

fn trashEntrySize(arena: Allocator, io: Io, path: []const u8) !tree.StatusSize {
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind == .file) return .{ .bytes = stat.size, .complete = true };
    return tree.statusSize(arena, io, path);
}

fn resetLayer(
    arena: Allocator,
    io: Io,
    trash_dir: []const u8,
    source: []const u8,
    prefix: []const u8,
) !void {
    _ = Io.Dir.cwd().statFile(io, source, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            try Io.Dir.cwd().createDirPath(io, source);
            return;
        },
        else => return err,
    };

    var random: [8]u8 = undefined;
    io.random(&random);
    const hex = fmt.bytesToHex(random, .lower);
    const name = try arena.print("{s}-{s}", .{ prefix, hex });
    const target = try Io.Dir.path.join(arena, &.{ trash_dir, name });
    try Io.Dir.renameAbsolute(source, target, io);
    try Io.Dir.cwd().createDirPath(io, source);
}

fn failure(arena: Allocator, path: []const u8, err: anyerror) Stats {
    const reason = arena.print("{s}: {t}", .{ path, err }) catch "global/v2 collection failed";
    return .{ .state = .failed, .reason = reason };
}

fn testStore(arena: Allocator, io: Io, root: []const u8) !Store {
    var store: Store = .init(arena, io, root);
    try store.ensure();
    return store;
}

fn testLayout(arena: Allocator, io: Io, store: *Store) !global.Paths {
    const p = try global.paths(arena, store);
    try Io.Dir.cwd().createDirPath(io, p.shared_o);
    try Io.Dir.cwd().createDirPath(io, p.shared_p);
    try Io.Dir.cwd().createDirPath(io, p.tools);
    try Io.Dir.cwd().createDirPath(io, p.runs);
    return p;
}

fn writeTestFile(
    arena: Allocator,
    io: Io,
    base: []const u8,
    rel: []const u8,
    data: []const u8,
) !void {
    const path = try Io.Dir.path.join(arena, &.{ base, rel });
    const parent = Io.Dir.path.dirname(path) orelse base;
    try Io.Dir.cwd().createDirPath(io, parent);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn makeTool(arena: Allocator, io: Io, p: global.Paths, id: []const u8) !void {
    const base = try Io.Dir.path.join(arena, &.{ p.tools, id });
    try writeTestFile(arena, io, base, "h/manifest", "12345");
    try writeTestFile(arena, io, base, "z/zir", "12345");
    try writeTestFile(arena, io, base, "b/builtin", "12345");
}

fn makeOutput(arena: Allocator, io: Io, p: global.Paths, id: []const u8, data: []const u8) !void {
    const base = try Io.Dir.path.join(arena, &.{ p.shared_o, id });
    try writeTestFile(arena, io, base, "blob", data);
}

test "a zero budget is disabled" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store = try testStore(arena, io, root);
    const p = try testLayout(arena, io, &store);
    try makeOutput(arena, io, p, "aa", "0123456789");

    const stats = collect(&store, arena, .{ .max_size = 0 });
    try testing.expectEqual(State.disabled, stats.state);
    try testing.expect(tree.exists(io, try Io.Dir.path.join(arena, &.{ p.shared_o, "aa" })));
}

test "dry run reports the exact aggregate without changes" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store = try testStore(arena, io, root);
    const p = try testLayout(arena, io, &store);
    try makeTool(arena, io, p, test_tool_a);
    try makeOutput(arena, io, p, "aa", "0123456789");

    const stats = collect(&store, arena, .{ .max_size = 1, .dry_run = true });
    try testing.expectEqual(State.would_reset, stats.state);
    try testing.expectEqual(@as(u64, 25), stats.bytes);
    try testing.expectEqual(@as(u64, 15), try tree.size(arena, io, p.tools));
    try testing.expectEqual(@as(u64, 10), try tree.size(arena, io, p.shared_o));
}

test "reset removes outputs and tools but preserves packages and v1" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store = try testStore(arena, io, root);
    const p = try testLayout(arena, io, &store);
    try makeTool(arena, io, p, test_tool_a);
    try makeOutput(arena, io, p, "aa", "0123456789");
    try writeTestFile(arena, io, p.shared_p, "package", "package");
    try writeTestFile(arena, io, root, "global/v1/shared/o/cc/blob", "v1");

    const stats = collect(&store, arena, .{ .max_size = 1 });
    try testing.expectEqual(State.reset, stats.state);
    try testing.expectEqual(@as(u64, 25), stats.bytes);
    try testing.expectEqual(@as(u64, 0), try tree.size(arena, io, p.tools));
    try testing.expectEqual(@as(u64, 0), try tree.size(arena, io, p.shared_o));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(arena, &.{ p.shared_p, "package" })));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(arena, &.{ root, "global/v1" })));
}

test "a generation at budget is kept" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store = try testStore(arena, io, root);
    const p = try testLayout(arena, io, &store);
    try makeOutput(arena, io, p, "aa", "0123456789");

    const stats = collect(&store, arena, .{ .max_size = 10 });
    try testing.expectEqual(State.kept, stats.state);
    try testing.expectEqual(@as(u64, 10), stats.bytes);
    try testing.expectEqual(@as(u64, 10), try tree.size(arena, io, p.shared_o));
}

test "a busy generation changes nothing" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store = try testStore(arena, io, root);
    const p = try testLayout(arena, io, &store);
    try makeTool(arena, io, p, test_tool_a);
    try makeOutput(arena, io, p, "aa", "0123456789");
    var lease = (try global.tryAcquireGenerationLease(arena, &store)) orelse
        return error.TestUnexpectedResult;
    defer lease.release();

    const stats = collect(&store, arena, .{ .max_size = 1 });
    try testing.expectEqual(State.busy, stats.state);
    try testing.expectEqual(@as(u64, 15), try tree.size(arena, io, p.tools));
    try testing.expectEqual(@as(u64, 10), try tree.size(arena, io, p.shared_o));
}

test "an interrupted reset cold-starts and later recovers trash" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store = try testStore(arena, io, root);
    const p = try testLayout(arena, io, &store);
    try makeTool(arena, io, p, test_tool_a);
    try makeOutput(arena, io, p, "aa", "0123456789");
    const trash_dir = try Io.Dir.path.join(arena, &.{ p.root, trash_dir_name });
    try Io.Dir.cwd().createDirPath(io, trash_dir);
    try resetLayer(arena, io, trash_dir, p.tools, "tools");

    try global.ensureLayout(arena, io, &store, test_tool_b);
    const manifests = try Io.Dir.path.join(arena, &.{ p.tools, test_tool_b, "h" });
    try testing.expectEqual(@as(u64, 0), try tree.size(arena, io, manifests));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(arena, &.{ p.shared_o, "aa" })));

    const stats = collect(&store, arena, .{ .max_size = 1 });
    try testing.expectEqual(State.reset, stats.state);
    try testing.expect(!tree.exists(io, try Io.Dir.path.join(arena, &.{ p.shared_o, "aa" })));
    const recovered = recoverTrash(&store, arena, false);
    try testing.expect(recovered.entries >= 2);
    try testing.expectEqual(@as(u64, 0), try tree.size(arena, io, trash_dir));
}

test "a missing trash parent does not look like a missing source" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store = try testStore(arena, io, root);
    const p = try testLayout(arena, io, &store);
    try makeTool(arena, io, p, test_tool_a);
    const missing_trash = try Io.Dir.path.join(arena, &.{ p.root, "missing", "trash" });

    try testing.expectError(
        error.FileNotFound,
        resetLayer(arena, io, missing_trash, p.tools, "tools"),
    );
    try testing.expectEqual(@as(u64, 15), try tree.size(arena, io, p.tools));
}

test "trash recovery supports dry-run and real cleanup" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var store = try testStore(arena, io, root);
    const p = try testLayout(arena, io, &store);
    const pending = try Io.Dir.path.join(arena, &.{ p.root, trash_dir_name, "pending" });
    try writeTestFile(arena, io, pending, "blob", "pending");
    const loose = try Io.Dir.path.join(arena, &.{ p.root, trash_dir_name, "loose" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = loose, .data = "fourteen-bytes" });

    const dry = recoverTrash(&store, arena, true);
    try testing.expectEqual(@as(usize, 2), dry.entries);
    try testing.expectEqual(@as(u64, 21), dry.bytes);
    try testing.expect(tree.exists(io, pending));
    try testing.expect(tree.exists(io, loose));
    const real = recoverTrash(&store, arena, false);
    try testing.expectEqual(@as(usize, 2), real.entries);
    try testing.expect(!tree.exists(io, pending));
    try testing.expect(!tree.exists(io, loose));
}
