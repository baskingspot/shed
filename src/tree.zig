//! Small filesystem walks shared by collection, seeding, and deduplication.

const std = @import("std");
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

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
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        total +|= stat.size;
    }
    return total;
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
            else => {
                complete = false;
                continue;
            },
        };
        total +|= stat.size;
    }
    return .{ .bytes = total, .complete = complete };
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
