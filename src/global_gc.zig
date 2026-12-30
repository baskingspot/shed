//! Collect global-cache outputs and tool layers under an explicit byte budget.
//!
//! Every tool manifest is invalidated before an output moves. Zig does not
//! record an output digest beside its manifest, so retaining any manifest can
//! turn an evicted output into a stale hit. Seed markers and a v2 retention
//! tombstone prevent reseeding. Collection never traverses `global/v1`.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const global = @import("global.zig");
const Store = @import("Store.zig");
const tree = @import("tree.zig");

const log = std.log.scoped(.shed);

pub const Kind = enum {
    shared_output,
    tool_layer,
};

pub const Entry = struct {
    kind: Kind,
    /// The digest or tool id. The caller's allocator owns this string.
    id: []const u8,
    /// Apparent bytes. Reflinks and hardlinks can share the extents.
    bytes: u64,
};

pub const Stats = struct {
    candidates: usize,
    candidate_bytes: u64,
    removals: []const Entry,
    protected: []const Entry,
    remaining_count: usize,
    remaining_bytes: u64,

    pub const empty: Stats = .{
        .candidates = 0,
        .candidate_bytes = 0,
        .removals = &.{},
        .protected = &.{},
        .remaining_count = 0,
        .remaining_bytes = 0,
    };
};

// ast-grep-ignore: public-struct-field-default -- collection mode: callers override one knob
pub const Options = struct {
    max_size: u64,
    dry_run: bool = false,
};

const Action = enum {
    keep,
    remove,
    protect,
};

const Measurement = struct {
    bytes: u64,
    mtime_ns: i64,
};

const Candidate = struct {
    entry: Entry,
    path: []const u8,
    mtime_ns: i64,
    action: Action = .keep,
    available: bool = true,
};

const Safety = enum {
    clear,
    blocked,
};

const Phase = enum {
    tools_invalidated,
};

const Hook = struct {
    context: ?*anyopaque,
    run: *const fn (?*anyopaque, Phase) anyerror!void,
};

const trash_dir_name = ".trash";
const seed_marker_name = ".seeded";
const tool_subdirs = [_][]const u8{ "h", "z", "b" };

pub fn collect(store: *Store, alloc: Allocator, opts: Options) !Stats {
    return collectWithHook(store, alloc, opts, null);
}

fn collectWithHook(store: *Store, alloc: Allocator, opts: Options, hook: ?Hook) !Stats {
    if (opts.max_size == 0) return .empty;
    const p = try global.paths(alloc, store);
    const trash_dir = try Io.Dir.path.join(alloc, &.{ p.root, trash_dir_name });
    const retention_marker = try Io.Dir.path.join(
        alloc,
        &.{ p.root, global.retention_marker_name },
    );
    var candidates: std.ArrayList(Candidate) = .empty;
    var stats: Stats = .empty;
    var moved = false;

    {
        const coordination = try global.lockCoordination(alloc, store);
        defer store.unlockFile(coordination);

        var leases: std.ArrayList(Store.Lease) = .empty;
        defer {
            for (leases.items) |*lease| lease.release();
        }

        var safety = try validateRuns(store, alloc, p.runs);
        try scanToolLayers(store, alloc, p.tools, &candidates);
        try scanSharedOutputs(store, alloc, p.shared, p.shared_o, &candidates);

        var shared_available = safety == .clear;
        if (safety == .clear) {
            safety = try acquireLayerLeases(
                store,
                alloc,
                candidates.items,
                &leases,
                &shared_available,
            );
        }
        if (!opts.dry_run and safety == .clear) try cleanTrash(store, alloc, trash_dir);
        try plan(alloc, candidates.items, shared_available, safety, opts.max_size);
        stats = try summarize(alloc, candidates.items);

        if (!opts.dry_run and safety == .clear and stats.removals.len > 0) {
            moved = true;
            try executeRemovals(
                store,
                alloc,
                candidates.items,
                trash_dir,
                retention_marker,
                hook,
            );
        }
    }

    if (moved) {
        cleanTrash(store, alloc, trash_dir) catch |err| {
            log.debug("global trash cleanup was deferred: {t}", .{err});
        };
    }
    return stats;
}

fn validateRuns(store: *Store, alloc: Allocator, runs_path: []const u8) !Safety {
    const io = store.io;
    var dir = Io.Dir.cwd().openDir(io, runs_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .clear,
        else => return .blocked,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (true) {
        const maybe_entry = it.next(io) catch return .blocked;
        const entry = maybe_entry orelse break;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (entry.kind != .directory) return .blocked;
        const run_dir = try Io.Dir.path.join(alloc, &.{ runs_path, entry.name });
        _ = global.readRunToolId(alloc, io, run_dir) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .blocked,
        };
        const maybe_lease = global.tryAcquireRunLease(alloc, io, run_dir) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .blocked,
        };
        if (maybe_lease) |held| {
            var lease = held;
            lease.release();
        }
    }
    return .clear;
}

fn acquireLayerLeases(
    store: *Store,
    alloc: Allocator,
    candidates: []Candidate,
    leases: *std.ArrayList(Store.Lease),
    shared_available: *bool,
) !Safety {
    const maybe_shared = global.tryAcquireSharedLayerLease(alloc, store) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .blocked,
    };
    if (maybe_shared) |held| {
        try leases.append(alloc, held);
    } else {
        shared_available.* = false;
    }

    for (candidates) |*candidate| {
        if (candidate.entry.kind != .tool_layer) continue;
        const maybe_tool = global.tryAcquireToolLayerLease(
            alloc,
            store,
            candidate.entry.id,
        ) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .blocked,
        };
        if (maybe_tool) |held| {
            try leases.append(alloc, held);
        } else {
            candidate.available = false;
        }
    }
    return .clear;
}

fn scanToolLayers(
    store: *Store,
    alloc: Allocator,
    tools_path: []const u8,
    candidates: *std.ArrayList(Candidate),
) !void {
    const io = store.io;
    var dir = Io.Dir.cwd().openDir(io, tools_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (entry.kind != .directory or !validToolId(entry.name)) {
            return error.UnrecognizedGlobalLayout;
        }
        const tool_path = try Io.Dir.path.join(alloc, &.{ tools_path, entry.name });
        try validateToolLayout(alloc, io, tool_path);
        const measured = try measureTool(alloc, io, tool_path);
        const id = try alloc.dupe(u8, entry.name);
        try candidates.append(alloc, .{
            .entry = .{ .kind = .tool_layer, .id = id, .bytes = measured.bytes },
            .path = tool_path,
            .mtime_ns = measured.mtime_ns,
        });
    }
}

fn validateToolLayout(alloc: Allocator, io: Io, tool_path: []const u8) !void {
    const marker = try Io.Dir.path.join(alloc, &.{ tool_path, seed_marker_name });
    if (!tree.exists(io, marker)) return error.UnrecognizedGlobalLayout;

    var dir = try Io.Dir.cwd().openDir(io, tool_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (mem.eql(u8, entry.name, seed_marker_name)) {
            if (entry.kind != .file) return error.UnrecognizedGlobalLayout;
            continue;
        }
        var known = false;
        for (tool_subdirs) |name| {
            if (mem.eql(u8, entry.name, name)) known = true;
        }
        if (!known or entry.kind != .directory) return error.UnrecognizedGlobalLayout;
    }
}

fn measureTool(alloc: Allocator, io: Io, tool_path: []const u8) !Measurement {
    var bytes: u64 = 0;
    var mtime_ns = try pathMtimeNs(io, tool_path);
    for (tool_subdirs) |name| {
        const path = try Io.Dir.path.join(alloc, &.{ tool_path, name });
        const measured = try tree.statusSize(alloc, io, path);
        if (!measured.complete) return error.IncompleteGlobalAccounting;
        bytes +|= measured.bytes;
        mtime_ns = @max(mtime_ns, try pathMtimeNs(io, path));
    }
    return .{ .bytes = bytes, .mtime_ns = mtime_ns };
}

fn scanSharedOutputs(
    store: *Store,
    alloc: Allocator,
    shared_path: []const u8,
    outputs_path: []const u8,
    candidates: *std.ArrayList(Candidate),
) !void {
    const io = store.io;
    if (!tree.exists(io, shared_path)) return;
    const marker = try Io.Dir.path.join(alloc, &.{ shared_path, seed_marker_name });
    if (!tree.exists(io, marker)) return error.UnrecognizedGlobalLayout;

    var dir = Io.Dir.cwd().openDir(
        io,
        outputs_path,
        .{ .iterate = true },
    ) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (entry.kind != .directory or !validOutputId(entry.name)) {
            return error.UnrecognizedGlobalLayout;
        }
        const output_path = try Io.Dir.path.join(alloc, &.{ outputs_path, entry.name });
        const measured = try tree.statusSize(alloc, io, output_path);
        if (!measured.complete) return error.IncompleteGlobalAccounting;
        const id = try alloc.dupe(u8, entry.name);
        try candidates.append(alloc, .{
            .entry = .{ .kind = .shared_output, .id = id, .bytes = measured.bytes },
            .path = output_path,
            .mtime_ns = try pathMtimeNs(io, output_path),
        });
    }
}

fn pathMtimeNs(io: Io, path: []const u8) !i64 {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    return @intCast(stat.mtime.nanoseconds);
}

fn validToolId(id: []const u8) bool {
    return id.len == 64 and isLowerHex(id);
}

fn validOutputId(id: []const u8) bool {
    return id.len > 0 and id.len <= 128 and isLowerHex(id);
}

fn isLowerHex(id: []const u8) bool {
    for (id) |byte| {
        if ((byte < '0' or byte > '9') and (byte < 'a' or byte > 'f')) return false;
    }
    return true;
}

fn plan(
    alloc: Allocator,
    candidates: []Candidate,
    shared_available: bool,
    safety: Safety,
    max_size: u64,
) !void {
    var remaining_bytes = totalBytes(candidates);
    if (remaining_bytes <= max_size) return;
    if (safety == .blocked) {
        for (candidates) |*candidate| candidate.action = .protect;
        return;
    }

    var tools_available = true;
    for (candidates) |*candidate| {
        if (candidate.entry.kind != .tool_layer) continue;
        if (!candidate.available) {
            candidate.action = .protect;
            tools_available = false;
        }
    }

    const tool_order = try orderCandidates(alloc, candidates, .tool_layer);
    remaining_bytes = markTools(&tool_order, candidates, remaining_bytes, max_size);
    const outputs_safe = shared_available and tools_available;
    if (remaining_bytes > max_size and outputs_safe) {
        for (candidates) |*candidate| {
            if (candidate.entry.kind != .tool_layer) continue;
            if (candidate.action == .keep and candidate.entry.bytes > 0) {
                candidate.action = .remove;
                remaining_bytes -|= candidate.entry.bytes;
            }
        }
    }

    const output_order = try orderCandidates(alloc, candidates, .shared_output);
    for (output_order.items) |index| {
        if (remaining_bytes <= max_size) break;
        const candidate = &candidates[index];
        if (candidate.entry.bytes == 0) continue;
        candidate.action = if (outputs_safe) .remove else .protect;
        remaining_bytes -|= candidate.entry.bytes;
    }
}

fn orderCandidates(
    alloc: Allocator,
    candidates: []const Candidate,
    kind: Kind,
) !std.ArrayList(usize) {
    var order: std.ArrayList(usize) = .empty;
    for (candidates, 0..) |candidate, index| {
        if (candidate.entry.kind == kind and candidate.action == .keep) {
            try order.append(alloc, index);
        }
    }
    mem.sort(usize, order.items, candidates, oldestFirst);
    return order;
}

fn oldestFirst(candidates: []const Candidate, a: usize, b: usize) bool {
    if (candidates[a].mtime_ns != candidates[b].mtime_ns) {
        return candidates[a].mtime_ns < candidates[b].mtime_ns;
    }
    return mem.order(u8, candidates[a].entry.id, candidates[b].entry.id) == .lt;
}

fn markTools(
    order: *const std.ArrayList(usize),
    candidates: []Candidate,
    initial_bytes: u64,
    max_size: u64,
) u64 {
    var remaining_bytes = initial_bytes;
    for (order.items) |index| {
        if (remaining_bytes <= max_size) break;
        const candidate = &candidates[index];
        if (candidate.entry.bytes == 0) continue;
        candidate.action = .remove;
        remaining_bytes -|= candidate.entry.bytes;
    }
    return remaining_bytes;
}

fn totalBytes(candidates: []const Candidate) u64 {
    var total: u64 = 0;
    for (candidates) |candidate| total +|= candidate.entry.bytes;
    return total;
}

fn summarize(alloc: Allocator, candidates: []const Candidate) !Stats {
    var stats: Stats = .empty;
    stats.remaining_count = candidates.len;
    stats.remaining_bytes = totalBytes(candidates);
    var removals: std.ArrayList(Entry) = .empty;
    var protected: std.ArrayList(Entry) = .empty;

    for (candidates) |candidate| {
        switch (candidate.action) {
            .keep => {},
            .remove => {
                try removals.append(alloc, candidate.entry);
                stats.remaining_count -= 1;
                stats.remaining_bytes -|= candidate.entry.bytes;
            },
            .protect => try protected.append(alloc, candidate.entry),
        }
    }
    stats.candidates = removals.items.len + protected.items.len;
    stats.candidate_bytes = sumEntries(removals.items) +| sumEntries(protected.items);
    stats.removals = try removals.toOwnedSlice(alloc);
    stats.protected = try protected.toOwnedSlice(alloc);
    return stats;
}

fn sumEntries(entries: []const Entry) u64 {
    var total: u64 = 0;
    for (entries) |entry| total +|= entry.bytes;
    return total;
}

fn executeRemovals(
    store: *Store,
    alloc: Allocator,
    candidates: []const Candidate,
    trash_dir: []const u8,
    retention_marker: []const u8,
    hook: ?Hook,
) !void {
    const io = store.io;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = retention_marker, .data = "1\n" });
    try Io.Dir.cwd().createDirPath(io, trash_dir);
    for (candidates) |candidate| {
        if (candidate.action == .remove and candidate.entry.kind == .tool_layer) {
            try invalidateTool(alloc, io, candidate, trash_dir);
        }
    }

    if (hook) |injected| {
        for (candidates) |candidate| {
            if (candidate.action == .remove and candidate.entry.kind == .shared_output) {
                try injected.run(injected.context, .tools_invalidated);
                break;
            }
        }
    }

    for (candidates) |candidate| {
        if (candidate.action != .remove or candidate.entry.kind != .shared_output) continue;
        const prefix = try alloc.print("output-{s}", .{candidate.entry.id});
        _ = try moveToTrash(alloc, io, trash_dir, candidate.path, prefix);
    }
}

fn invalidateTool(alloc: Allocator, io: Io, candidate: Candidate, trash_dir: []const u8) !void {
    for (tool_subdirs) |name| {
        const source = try Io.Dir.path.join(alloc, &.{ candidate.path, name });
        if (tree.exists(io, source)) {
            const prefix = try alloc.print("tool-{s}-{s}", .{ candidate.entry.id, name });
            _ = try moveToTrash(alloc, io, trash_dir, source, prefix);
        }
        try Io.Dir.cwd().createDirPath(io, source);
    }
}

fn moveToTrash(
    alloc: Allocator,
    io: Io,
    trash_dir: []const u8,
    source: []const u8,
    prefix: []const u8,
) ![]const u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    const name = try alloc.print("{s}-{s}", .{ prefix, hex });
    const target = try Io.Dir.path.join(alloc, &.{ trash_dir, name });
    try Io.Dir.renameAbsolute(source, target, io);
    return target;
}

fn cleanTrash(store: *Store, alloc: Allocator, trash_dir: []const u8) !void {
    const io = store.io;
    var dir = Io.Dir.cwd().openDir(io, trash_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const path = try Io.Dir.path.join(alloc, &.{ trash_dir, entry.name });
        Io.Dir.cwd().deleteTree(io, path) catch |err| {
            log.debug("global trash entry {s} was not removed: {t}", .{ path, err });
        };
    }
}

const test_tool_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const test_tool_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

fn testStore(alloc: Allocator, io: Io, root: []const u8) !Store {
    var store: Store = .init(alloc, io, root);
    try store.ensure();
    return store;
}

fn testLayout(alloc: Allocator, io: Io, store: *Store) !global.Paths {
    const p = try global.paths(alloc, store);
    try Io.Dir.cwd().createDirPath(io, p.shared_o);
    try Io.Dir.cwd().createDirPath(io, p.tools);
    try Io.Dir.cwd().createDirPath(io, p.runs);
    try writeTestFile(alloc, io, p.shared, ".seeded", "1\n");
    return p;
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

fn makeTool(alloc: Allocator, io: Io, p: global.Paths, id: []const u8) !void {
    const base = try Io.Dir.path.join(alloc, &.{ p.tools, id });
    try writeTestFile(alloc, io, base, ".seeded", "1\n");
    try writeTestFile(alloc, io, base, "h/manifest", "12345");
    try writeTestFile(alloc, io, base, "z/zir", "12345");
    try writeTestFile(alloc, io, base, "b/builtin", "12345");
}

fn makeOutput(alloc: Allocator, io: Io, p: global.Paths, id: []const u8, data: []const u8) !void {
    const base = try Io.Dir.path.join(alloc, &.{ p.shared_o, id });
    try writeTestFile(alloc, io, base, "blob", data);
}

fn interruptAfterTools(_: ?*anyopaque, _: Phase) anyerror!void {
    return error.InjectedInterruption;
}

test "a zero budget is disabled and changes nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store = try testStore(alloc, io, root);
    const p = try testLayout(alloc, io, &store);
    try makeOutput(alloc, io, p, "aa", "0123456789");

    const stats = try collect(&store, alloc, .{ .max_size = 0 });
    try testing.expectEqual(@as(usize, 0), stats.candidates);
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ p.shared_o, "aa" })));
    const marker = try Io.Dir.path.join(alloc, &.{ p.root, global.retention_marker_name });
    try testing.expect(!tree.exists(io, marker));
}

test "dry run reports apparent candidates without deleting anything" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store = try testStore(alloc, io, root);
    const p = try testLayout(alloc, io, &store);
    try makeTool(alloc, io, p, test_tool_a);
    try makeOutput(alloc, io, p, "aa", "0123456789");
    const pending = try Io.Dir.path.join(alloc, &.{ p.root, ".trash", "pending" });
    try writeTestFile(alloc, io, pending, "blob", "pending");

    const stats = try collect(&store, alloc, .{ .max_size = 1, .dry_run = true });
    try testing.expectEqual(@as(usize, 2), stats.candidates);
    try testing.expectEqual(@as(u64, 25), stats.candidate_bytes);
    try testing.expectEqual(@as(usize, 2), stats.removals.len);
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ p.shared_o, "aa" })));
    const manifest = try Io.Dir.path.join(alloc, &.{ p.tools, test_tool_a, "h", "manifest" });
    try testing.expect(tree.exists(io, manifest));
    try testing.expect(tree.exists(io, pending));
    const marker = try Io.Dir.path.join(alloc, &.{ p.root, global.retention_marker_name });
    try testing.expect(!tree.exists(io, marker));
}

test "output eviction invalidates tools first and recovers after interruption" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store = try testStore(alloc, io, root);
    const p = try testLayout(alloc, io, &store);
    try makeTool(alloc, io, p, test_tool_a);
    try makeOutput(alloc, io, p, "aa", "0123456789");
    const output = try Io.Dir.path.join(alloc, &.{ p.shared_o, "aa" });
    const tool = try Io.Dir.path.join(alloc, &.{ p.tools, test_tool_a });
    const hook: Hook = .{ .context = null, .run = interruptAfterTools };

    try testing.expectError(error.InjectedInterruption, collectWithHook(
        &store,
        alloc,
        .{ .max_size = 1 },
        hook,
    ));
    try testing.expect(tree.exists(io, output));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ tool, ".seeded" })));
    const marker = try Io.Dir.path.join(alloc, &.{ p.root, global.retention_marker_name });
    try testing.expect(tree.exists(io, marker));
    const manifests = try Io.Dir.path.join(alloc, &.{ tool, "h" });
    try testing.expectEqual(@as(u64, 0), try tree.size(alloc, io, manifests));

    const recovered = try collect(&store, alloc, .{ .max_size = 1 });
    try testing.expectEqual(@as(usize, 1), recovered.removals.len);
    try testing.expect(!tree.exists(io, output));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ tool, ".seeded" })));
}

test "planner evicts oldest tools before oldest outputs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var candidates = [_]Candidate{
        .{
            .entry = .{ .kind = .tool_layer, .id = "old-tool", .bytes = 10 },
            .path = "old-tool",
            .mtime_ns = 1,
        },
        .{
            .entry = .{ .kind = .tool_layer, .id = "new-tool", .bytes = 10 },
            .path = "new-tool",
            .mtime_ns = 2,
        },
        .{
            .entry = .{ .kind = .shared_output, .id = "old-output", .bytes = 10 },
            .path = "old-output",
            .mtime_ns = 1,
        },
        .{
            .entry = .{ .kind = .shared_output, .id = "new-output", .bytes = 10 },
            .path = "new-output",
            .mtime_ns = 2,
        },
    };

    try plan(alloc, &candidates, true, .clear, 15);
    try testing.expectEqual(Action.remove, candidates[0].action);
    try testing.expectEqual(Action.remove, candidates[1].action);
    try testing.expectEqual(Action.remove, candidates[2].action);
    try testing.expectEqual(Action.keep, candidates[3].action);
}

test "a busy shared layer protects output candidates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store = try testStore(alloc, io, root);
    const p = try testLayout(alloc, io, &store);
    try makeOutput(alloc, io, p, "aa", "0123456789");
    var lease: Store.Lease = undefined;
    {
        const coordination = try global.lockCoordination(alloc, &store);
        defer store.unlockFile(coordination);
        lease = (try global.tryAcquireSharedLayerLease(alloc, &store)) orelse
            return error.TestUnexpectedResult;
    }
    defer lease.release();

    const stats = try collect(&store, alloc, .{ .max_size = 1 });
    try testing.expectEqual(@as(usize, 0), stats.removals.len);
    try testing.expectEqual(@as(usize, 1), stats.protected.len);
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ p.shared_o, "aa" })));
}

test "an unrecognized run blocks global removal and trash recovery" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store = try testStore(alloc, io, root);
    const p = try testLayout(alloc, io, &store);
    try makeTool(alloc, io, p, test_tool_a);
    try makeOutput(alloc, io, p, "aa", "0123456789");
    const legacy_run = try Io.Dir.path.join(alloc, &.{ p.runs, "legacy", "upper" });
    try Io.Dir.cwd().createDirPath(io, legacy_run);
    const pending = try Io.Dir.path.join(alloc, &.{ p.root, ".trash", "pending" });
    try writeTestFile(alloc, io, pending, "blob", "pending");

    const stats = try collect(&store, alloc, .{ .max_size = 1 });
    try testing.expectEqual(@as(usize, 0), stats.removals.len);
    try testing.expectEqual(@as(usize, 2), stats.protected.len);
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ p.shared_o, "aa" })));
    const manifest = try Io.Dir.path.join(alloc, &.{ p.tools, test_tool_a, "h", "manifest" });
    try testing.expect(tree.exists(io, manifest));
    try testing.expect(tree.exists(io, pending));
}

test "retention tombstones prevent reseeding and leave v1 intact" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    var store = try testStore(alloc, io, root);
    const p = try testLayout(alloc, io, &store);
    try makeTool(alloc, io, p, test_tool_a);
    try makeOutput(alloc, io, p, "aa", "0123456789");
    try writeTestFile(alloc, io, root, "global/v1/shared/o/cc/blob", "v1");
    _ = try collect(&store, alloc, .{ .max_size = 1 });

    const legacy = try Io.Dir.path.join(alloc, &.{ root, "legacy" });
    try writeTestFile(alloc, io, legacy, "h/restored", "bad");
    try writeTestFile(alloc, io, legacy, "o/bb/blob", "bad");
    try global.ensureLayout(alloc, io, &store, legacy, test_tool_b);
    const restored = try Io.Dir.path.join(alloc, &.{ p.tools, test_tool_b, "h", "restored" });
    try testing.expect(!tree.exists(io, restored));
    const new_marker = try Io.Dir.path.join(alloc, &.{ p.tools, test_tool_b, ".seeded" });
    try testing.expect(tree.exists(io, new_marker));
    try testing.expect(!tree.exists(io, try Io.Dir.path.join(alloc, &.{ p.shared_o, "bb" })));
    const v1_output = try Io.Dir.path.join(alloc, &.{ root, "global", "v1", "shared", "o", "cc" });
    try testing.expect(tree.exists(io, v1_output));
}
