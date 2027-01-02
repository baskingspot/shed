//! Small filesystem walks shared by collection, seeding, and deduplication.

const std = @import("std");
const atomic = std.atomic;
const ArenaAllocator = std.heap.ArenaAllocator;
const page_allocator = std.heap.page_allocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const max_tree_workers = 8;

/// Whether `path` names anything at all. Errors other than absence read as
/// absent: the caller is asking whether a recorded checkout still exists, and
/// an unreadable path is not something a build can use.
pub fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Total size of the regular files beneath `path`. A missing directory has
/// size zero.
pub fn size(arena: Allocator, io: Io, path: []const u8) !u64 {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return 0,
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(arena);
    defer walker.deinit();

    var total: u64 = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        total +|= stat.size;
    }
    return total;
}

/// `size` for several trees at once. A tree that cannot be opened reads as
/// zero bytes. Results stay in the order of `trees`.
pub fn sizesOrZero(arena: Allocator, io: Io, trees: []const []const u8) ![]u64 {
    return walk(u64, arena, io, trees, measureSize);
}

pub const StatusSize = struct {
    bytes: u64,
    complete: bool,
};

/// Apparent size for status output. A child directory can vanish or refuse
/// to open while the walk passes through it; skip that child and keep moving.
/// Unreadable children mark the total incomplete instead of failing status.
/// If the walker stalls on repeated FileNotFound errors, stop and mark the
/// total incomplete.
pub fn statusSize(arena: Allocator, io: Io, path: []const u8) !StatusSize {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .bytes = 0, .complete = true },
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(arena);
    defer walker.deinit();

    var total: u64 = 0;
    var missing: usize = 0;
    var complete = true;
    const max_missing: usize = 64;
    while (true) {
        const maybe_entry = walker.next(io) catch |err| switch (err) {
            error.FileNotFound => {
                missing += 1;
                if (missing > max_missing) {
                    complete = false;
                    break;
                }
                continue;
            },
            error.Canceled => return error.Canceled,
            else => {
                complete = false;
                continue;
            },
        };
        const entry = maybe_entry orelse break;
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                missing += 1;
                if (missing > max_missing) {
                    complete = false;
                    break;
                }
                continue;
            },
            error.Canceled => return error.Canceled,
            else => {
                complete = false;
                continue;
            },
        };
        total +|= stat.size;
    }
    return .{ .bytes = total, .complete = complete };
}

/// `statusSize` for several trees at once. A tree that cannot be opened reads
/// as zero bytes and incomplete. Results stay in the order of `trees`.
pub fn statusSizes(arena: Allocator, io: Io, trees: []const []const u8) ![]StatusSize {
    return walk(StatusSize, arena, io, trees, measureStatus);
}

fn measureSize(io: Io, path: []const u8) Io.Cancelable!u64 {
    var scratch: ArenaAllocator = .init(page_allocator);
    defer scratch.deinit();
    if (size(scratch.allocator(), io, path)) |total| {
        return total;
    } else |err| {
        if (err == error.Canceled) return error.Canceled;
        return 0;
    }
}

fn measureStatus(io: Io, path: []const u8) Io.Cancelable!StatusSize {
    var scratch: ArenaAllocator = .init(page_allocator);
    defer scratch.deinit();
    if (statusSize(scratch.allocator(), io, path)) |measured| {
        return measured;
    } else |err| {
        if (err == error.Canceled) return error.Canceled;
        return .{ .bytes = 0, .complete = false };
    }
}

fn WalkContext(comptime T: type) type {
    return struct {
        const Self = @This();

        io: Io,
        paths: []const []const u8,
        out: []T,
        measure: *const fn (Io, []const u8) Io.Cancelable!T,
        next: atomic.Value(usize) = .init(0),
        canceled: atomic.Value(bool) = .init(false),

        fn worker(self: *Self) void {
            while (self.nextIndex()) |index| {
                self.out[index] = self.measure(self.io, self.paths[index]) catch {
                    self.canceled.store(true, .release);
                    return;
                };
            }
        }

        fn nextIndex(self: *Self) ?usize {
            const index = self.next.fetchAdd(1, .monotonic);
            return if (index < self.paths.len) index else null;
        }
    };
}

fn walk(
    comptime T: type,
    arena: Allocator,
    io: Io,
    paths: []const []const u8,
    measure: *const fn (Io, []const u8) Io.Cancelable!T,
) ![]T {
    const out = try arena.alloc(T, paths.len);
    if (paths.len == 0) return out;
    const Context = WalkContext(T);
    var context: Context = .{
        .io = io,
        .paths = paths,
        .out = out,
        .measure = measure,
    };
    const workers = @min(paths.len, max_tree_workers);
    var started: usize = 0;
    if (workers > 1) {
        var group: Io.Group = .init;
        defer group.cancel(io);
        while (started < workers) {
            group.concurrent(io, Context.worker, .{&context}) catch break;
            started += 1;
        }
        if (started > 0) try group.await(io);
    }
    if (started == 0) context.worker();
    if (context.canceled.load(.acquire)) return error.Canceled;
    return out;
}

test "size sums files and ignores a missing tree" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/one", .data = "12345" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/two", .data = "abc" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const total = try size(arena, io, root);
    try testing.expectEqual(@as(u64, 8), total);

    const measured = try statusSize(arena, io, root);
    try testing.expect(measured.complete);
    try testing.expectEqual(@as(u64, 8), measured.bytes);

    const missing = try Io.Dir.path.join(arena, &.{ root, "missing" });
    try testing.expectEqual(@as(u64, 0), try size(arena, io, missing));
    try testing.expectEqual(@as(u64, 0), (try statusSize(arena, io, missing)).bytes);
}

test "statusSize marks an unreadable child incomplete and keeps walking" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "a/hidden");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/one", .data = "12345" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/hidden/secret", .data = "abc" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const hidden = try Io.Dir.path.join(arena, &.{ root, "a", "hidden" });
    try Io.Dir.cwd().setFilePermissions(io, hidden, .fromMode(0o000), .{});
    defer Io.Dir.cwd().setFilePermissions(io, hidden, .fromMode(0o700), .{}) catch {};

    const measured = try statusSize(arena, io, root);
    try testing.expect(!measured.complete);
    try testing.expectEqual(@as(u64, 5), measured.bytes);
}

test "statusSizes and sizesOrZero preserve input order" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/one", .data = "12345" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/two", .data = "abc" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const a = try Io.Dir.path.join(arena, &.{ root, "a" });
    const b = try Io.Dir.path.join(arena, &.{ root, "b" });
    const missing = try Io.Dir.path.join(arena, &.{ root, "missing" });
    const paths = [_][]const u8{ b, missing, a };

    const sizes = try sizesOrZero(arena, io, &paths);
    try testing.expectEqual(@as(usize, 3), sizes.len);
    try testing.expectEqual(@as(u64, 3), sizes[0]);
    try testing.expectEqual(@as(u64, 0), sizes[1]);
    try testing.expectEqual(@as(u64, 5), sizes[2]);

    const statuses = try statusSizes(arena, io, &paths);
    try testing.expectEqual(@as(usize, 3), statuses.len);
    try testing.expectEqual(@as(u64, 3), statuses[0].bytes);
    try testing.expect(statuses[0].complete);
    try testing.expectEqual(@as(u64, 0), statuses[1].bytes);
    try testing.expect(statuses[1].complete);
    try testing.expectEqual(@as(u64, 5), statuses[2].bytes);
    try testing.expect(statuses[2].complete);
}
