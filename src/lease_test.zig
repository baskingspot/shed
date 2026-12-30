//! Process helpers for lease regression tests.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvironMap = std.process.Environ.Map;
const mem = std.mem;
const process = std.process;
const testing = std.testing;

pub const helper_mode_name = "SHED_TEST_LEASE_HELPER";
pub const store_root_name = "SHED_TEST_STORE_ROOT";
pub const checkout_key_name = "SHED_TEST_CHECKOUT_KEY";
pub const tool_id_name = "SHED_TEST_TOOL_ID";

pub fn environment(alloc: Allocator) !EnvironMap {
    return testing.environ.createMap(alloc);
}

pub fn isHelper(alloc: Allocator, expected: []const u8) !bool {
    var env = try environment(alloc);
    defer env.deinit();
    const mode = env.get(helper_mode_name) orelse return false;
    return mem.eql(u8, mode, expected);
}

/// Re-run this test binary with one test selected. The helper environment
/// branch in that test holds the production lease instead of recursing.
pub fn spawn(
    alloc: Allocator,
    io: Io,
    test_name: []const u8,
    env: *const EnvironMap,
) !process.Child {
    const executable = try process.executablePathAlloc(io, alloc);
    const filter = try alloc.print("--filter={s}", .{test_name});
    return process.spawn(io, .{
        .argv = &.{
            executable,
            "--format=quiet",
            "--timeout=30s",
            filter,
        },
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
}

pub fn readLine(alloc: Allocator, io: Io, child: *process.Child) ![]const u8 {
    var buffer: [128]u8 = undefined;
    var reader = child.stdout.?.reader(io, &buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    return alloc.dupe(u8, line);
}

pub fn writeLine(io: Io, line: []const u8) !void {
    const stdout = Io.File.stdout();
    try stdout.writeStreamingAll(io, line);
    try stdout.writeStreamingAll(io, "\n");
}

/// Wait until the parent releases stdin. EOF also lets a helper exit when its
/// parent fails before the explicit release.
pub fn waitForParent(io: Io) !void {
    var buffer: [1]u8 = undefined;
    var byte: [1]u8 = undefined;
    var reader = Io.File.stdin().reader(io, &buffer);
    _ = try reader.interface.readSliceShort(&byte);
}

pub fn stop(io: Io, child: *process.Child) !void {
    try child.stdin.?.writeStreamingAll(io, "x");
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try testing.expectEqual(@as(u8, 0), code),
        else => return error.TestUnexpectedResult,
    }
}

/// Terminate and reap the helper. The kernel releases every lease it held.
pub fn interrupt(io: Io, child: *process.Child) void {
    child.kill(io);
}
