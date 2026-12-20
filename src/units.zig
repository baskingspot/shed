//! Byte sizes and ages, for configuration and human-readable output.
//!
//! Sizes accept a strict decimal integer with an optional binary suffix: `K`,
//! `M`, `G`, `T`, each optionally written `KiB`, `MiB`, `GiB`, or `TiB`.

const std = @import("std");
const ascii = std.ascii;
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;

const stdx = @import("stdx");

pub const ParseSizeError = error{ InvalidSize, Overflow };

/// Parse a size such as `512M` or `20GiB`. Suffixes are powers of 1024.
pub fn parseSize(text: []const u8) ParseSizeError!u64 {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return error.InvalidSize;

    var split = trimmed.len;
    while (split > 0 and ascii.isAlphabetic(trimmed[split - 1])) split -= 1;
    const digits = trimmed[0..split];
    const suffix = trimmed[split..];
    if (digits.len == 0) return error.InvalidSize;

    const number = stdx.fmt.atoi(u64, digits) catch |err| switch (err) {
        error.InvalidCharacter => return error.InvalidSize,
        else => return error.Overflow,
    };
    const shift: u6 = suffixShift(suffix) orelse return error.InvalidSize;
    const factor: u64 = @as(u64, 1) << shift;
    return std.math.mul(u64, number, factor) catch error.Overflow;
}

fn suffixShift(suffix: []const u8) ?u6 {
    if (suffix.len == 0) return 0;
    var lower_buf: [4]u8 = undefined;
    if (suffix.len > lower_buf.len) return null;
    for (suffix, 0..) |byte, i| lower_buf[i] = ascii.toLower(byte);
    const lower = lower_buf[0..suffix.len];
    if (std.mem.eql(u8, lower, "b")) return 0;
    const unit: u6 = if (std.mem.eql(u8, lower, "k") or
        std.mem.eql(u8, lower, "kb") or
        std.mem.eql(u8, lower, "kib"))
        10
    else if (std.mem.eql(u8, lower, "m") or
        std.mem.eql(u8, lower, "mb") or
        std.mem.eql(u8, lower, "mib"))
        20
    else if (std.mem.eql(u8, lower, "g") or
        std.mem.eql(u8, lower, "gb") or
        std.mem.eql(u8, lower, "gib"))
        30
    else if (std.mem.eql(u8, lower, "t") or
        std.mem.eql(u8, lower, "tb") or
        std.mem.eql(u8, lower, "tib"))
        40
    else
        return null;
    return unit;
}

/// Write `bytes` with binary units: `512 B`, `1.3 GiB`, `145 GiB`.
pub fn writeSize(writer: *Io.Writer, bytes: u64) Io.Writer.Error!void {
    if (bytes < 1024) return writer.print("{d} B", .{bytes});

    const units = [_][]const u8{ "KiB", "MiB", "GiB", "TiB", "PiB" };
    var unit_index: usize = 0;
    var divisor: u64 = 1024;
    while (unit_index + 1 < units.len and bytes / divisor >= 1024) {
        divisor *= 1024;
        unit_index += 1;
    }
    const whole = bytes / divisor;
    const tenth = (bytes % divisor) * 10 / divisor;
    if (tenth == 0) return writer.print("{d} {s}", .{ whole, units[unit_index] });
    return writer.print("{d}.{d} {s}", .{ whole, tenth, units[unit_index] });
}

/// Write how long ago `then_ns` was, at wall-clock nanosecond resolution.
/// Both values are nanoseconds since the Unix epoch.
pub fn writeAge(writer: *Io.Writer, now_ns: i64, then_ns: i64) Io.Writer.Error!void {
    const delta_ns = now_ns - then_ns;
    if (delta_ns <= 0) return writer.writeAll("just now");
    const seconds: u64 = @intCast(@divFloor(delta_ns, 1_000_000_000));
    if (seconds < 60) return writer.print("{d}s ago", .{seconds});
    const minutes = seconds / 60;
    if (minutes < 60) return writer.print("{d}m ago", .{minutes});
    const hours = minutes / 60;
    if (hours < 24) return writer.print("{d}h ago", .{hours});
    return writer.print("{d}d ago", .{hours / 24});
}

test "parseSize accepts binary suffixes" {
    try testing.expectEqual(@as(u64, 0), try parseSize("0"));
    try testing.expectEqual(@as(u64, 512), try parseSize("512"));
    try testing.expectEqual(@as(u64, 512), try parseSize("512B"));
    try testing.expectEqual(@as(u64, 10 * 1024), try parseSize("10k"));
    try testing.expectEqual(@as(u64, 20 * 1024), try parseSize("20KiB"));
    try testing.expectEqual(@as(u64, 5 * 1024 * 1024 * 1024), try parseSize("5G"));
    try testing.expectEqual(@as(u64, 20 * 1024 * 1024 * 1024), try parseSize("20GiB"));
    try testing.expectEqual(@as(u64, 2) << 40, try parseSize("2T"));
}

test "parseSize rejects bad text" {
    try testing.expectError(error.InvalidSize, parseSize(""));
    try testing.expectError(error.InvalidSize, parseSize("G"));
    try testing.expectError(error.InvalidSize, parseSize("10X"));
    try testing.expectError(error.InvalidSize, parseSize("-1G"));
    try testing.expectError(error.InvalidSize, parseSize("1.5G"));
    try testing.expectError(error.Overflow, parseSize("99999999999T"));
}

test "writeSize formats" {
    var buffer: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeSize(&w, 512);
    try testing.expectEqualStrings("512 B", w.buffered());

    w = .fixed(&buffer);
    try writeSize(&w, 1300);
    try testing.expectEqualStrings("1.2 KiB", w.buffered());

    w = .fixed(&buffer);
    try writeSize(&w, 3 * 1024 * 1024 * 1024);
    try testing.expectEqualStrings("3 GiB", w.buffered());

    w = .fixed(&buffer);
    try writeSize(&w, 1536 * 1024 * 1024);
    try testing.expectEqualStrings("1.5 GiB", w.buffered());
}

test "writeAge formats" {
    const now: i64 = 10_000 * 1_000_000_000;
    const cases = [_]struct { i64, []const u8 }{
        .{ now - 5 * 1_000_000_000, "5s ago" },
        .{ now - 120 * 1_000_000_000, "2m ago" },
        .{ now - 3 * 3600 * 1_000_000_000, "3h ago" },
        .{ now - 5 * 86400 * 1_000_000_000, "5d ago" },
        .{ now + 1, "just now" },
    };
    for (cases) |case| {
        var buffer: [32]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        try writeAge(&w, now, case[0]);
        try testing.expectEqualStrings(case[1], w.buffered());
    }
}
