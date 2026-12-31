//! The per-cache record: which checkout owns a cache and when it was used.
//!
//! The record sits beside the cache directory, not inside it, so collecting or
//! emptying the cache never loses the facts collection needs.

const std = @import("std");
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const json = std.json;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

pub const version: u8 = 1;
/// A record is a handful of paths and two timestamps. Anything larger is not a
/// record this tool wrote.
pub const max_bytes: usize = 64 * 1024;

// ast-grep-ignore: public-struct-field-default -- record.json schema: absent fields default
pub const Record = struct {
    version: u8 = 1,
    /// Canonical absolute path of the checkout's build root.
    checkout: []const u8,
    /// Absolute path of the repository's shared git directory, when the
    /// checkout is in a git repository. Caches with the same value are
    /// worktrees of one repository and may seed each other.
    repo: ?[]const u8 = null,
    /// Wall-clock nanoseconds since the Unix epoch.
    created_ns: i64,
    last_used_ns: i64,
    /// Set when an incremental compilation ran in this cache. Incremental
    /// output files are written in place, so this cache is never hardlinked
    /// with another one.
    incremental: bool = false,
};

pub fn load(arena: Allocator, io: Io, path: []const u8) ?Record {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes)) catch
        return null;
    const parsed = json.parseFromSliceLeaky(Record, arena, bytes, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    if (parsed.version != version) return null;
    if (parsed.checkout.len == 0) return null;
    return parsed;
}

pub fn save(arena: Allocator, io: Io, path: []const u8, rec: Record) !void {
    const bytes = try json.Stringify.valueAlloc(arena, rec, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    });
    var atomic = try Io.Dir.cwd().createFileAtomic(io, path, .{
        .replace = true,
        .make_path = true,
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.replace(io);
}

test "a record round trips" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try Io.Dir.path.join(arena, &.{ dir_path, "record.json" });

    const original: Record = .{
        .checkout = "/work/project",
        .repo = "/work/repo/.git",
        .created_ns = 1_700_000_000_000_000_000,
        .last_used_ns = 1_700_000_123_000_000_000,
    };
    try save(arena, io, path, original);

    const loaded = load(arena, io, path) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(original.checkout, loaded.checkout);
    try testing.expectEqualStrings(original.repo.?, loaded.repo.?);
    try testing.expectEqual(original.created_ns, loaded.created_ns);
    try testing.expectEqual(original.last_used_ns, loaded.last_used_ns);
    try testing.expect(!loaded.incremental);
}

test "a missing record loads as null" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", arena_state.allocator());
    const name = "does-not-exist.json";
    const path = try Io.Dir.path.join(arena_state.allocator(), &.{ dir_path, name });
    try testing.expect(load(arena_state.allocator(), io, path) == null);
}

test "a record with another schema version is ignored" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = "{\"version\":2,\"checkout\":\"/x\"}";
    try tmp.dir.writeFile(io, .{ .sub_path = "record.json", .data = data });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try Io.Dir.path.join(arena, &.{ dir_path, "record.json" });
    try testing.expect(load(arena, io, path) == null);
}
