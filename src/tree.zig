//! Small filesystem walks shared by collection, seeding, and deduplication.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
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
pub fn size(alloc: Allocator, io: Io, path: []const u8) !u64 {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return 0,
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(alloc);
    defer walker.deinit();

    var total: u64 = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        total +|= stat.size;
    }
    return total;
}

test "size sums files and ignores a missing tree" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/one", .data = "12345" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/two", .data = "abc" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const total = try size(alloc, io, root);
    try testing.expectEqual(@as(u64, 8), total);

    const missing = try Io.Dir.path.join(alloc, &.{ root, "missing" });
    try testing.expectEqual(@as(u64, 0), try size(alloc, io, missing));
}
