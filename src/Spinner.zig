//! A small terminal spinner for network calls.
//!
//! The spinner writes only to a terminal. It starts on the first label, redraws
//! one line every frame interval, and clears that line when finished. A call
//! that finishes before the first frame leaves no output behind.

const std = @import("std");
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const Thread = std.Thread;

const Spinner = @This();

const log = std.log.scoped(.spinner);

const frames = [_][]const u8{
    "⠋",
    "⠙",
    "⠹",
    "⠸",
    "⠼",
    "⠴",
    "⠦",
    "⠧",
    "⠇",
    "⠏",
};
const frame_interval = Io.Duration.fromMilliseconds(80);
const label_max = 96;

const State = struct {
    mutex: Io.Mutex = .init,
    stop: bool = false,
    wrote: bool = false,
    label: [label_max]u8 = undefined,
    label_len: usize = 0,
};

io: Io,
file: Io.File,
state: *State,
thread: ?Thread,
enabled: bool,

pub fn init(arena: Allocator, io: Io, file: Io.File, enabled: bool) !Spinner {
    const state = try arena.create(State);
    state.* = .{};
    return .{
        .io = io,
        .file = file,
        .state = state,
        .thread = null,
        .enabled = enabled,
    };
}

/// Set the work description. The first call starts the animation.
pub fn setLabel(self: *Spinner, label: []const u8) void {
    if (!self.enabled) return;
    self.state.mutex.lockUncancelable(self.io);
    const len = @min(label.len, label_max);
    @memcpy(self.state.label[0..len], label[0..len]);
    self.state.label_len = len;
    self.state.mutex.unlock(self.io);
    if (self.thread != null) return;
    self.thread = Thread.spawn(.{}, loop, .{ self.state, self.io, self.file }) catch {
        self.enabled = false;
        return;
    };
}

/// Stop the animation and clear the line when a frame reached the terminal.
pub fn finish(self: *Spinner) void {
    const thread = self.thread orelse return;
    self.thread = null;
    self.enabled = false;
    self.state.mutex.lockUncancelable(self.io);
    self.state.stop = true;
    self.state.mutex.unlock(self.io);
    thread.join();
    self.state.mutex.lockUncancelable(self.io);
    const wrote = self.state.wrote;
    self.state.mutex.unlock(self.io);
    if (wrote) {
        self.file.writeStreamingAll(self.io, "\r\x1b[2K") catch |err| {
            log.debug("spinner clear failed: {t}", .{err});
        };
    }
}

fn loop(state: *State, io: Io, file: Io.File) void {
    var frame: usize = 0;
    while (true) {
        io.sleep(frame_interval, .awake) catch return;
        var label_buf: [label_max]u8 = undefined;
        state.mutex.lockUncancelable(io);
        const stop = state.stop;
        const len = state.label_len;
        @memcpy(label_buf[0..len], state.label[0..len]);
        state.mutex.unlock(io);
        if (stop) return;

        var line_buf: [label_max + 32]u8 = undefined;
        var writer: Io.Writer = .fixed(&line_buf);
        writer.print("\r\x1b[2K{s} {s}", .{ frames[frame], label_buf[0..len] }) catch return;
        file.writeStreamingAll(io, writer.buffered()) catch return;
        state.mutex.lockUncancelable(io);
        state.wrote = true;
        state.mutex.unlock(io);
        frame = (frame + 1) % frames.len;
    }
}

test "disabled spinner writes nothing" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile(io, "out", .{ .truncate = true });
    var spinner: Spinner = try .init(arena, io, file, false);
    spinner.setLabel("checking stdx");
    spinner.finish();
    file.close(io);

    const data = try tmp.dir.readFileAlloc(io, "out", arena, .limited(1024));
    try testing.expectEqual(@as(usize, 0), data.len);
}

test "enabled spinner draws a frame and clears it" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile(io, "out", .{ .truncate = true });
    var spinner: Spinner = try .init(arena, io, file, true);
    spinner.setLabel("checking stdx");
    try io.sleep(Io.Duration.fromMilliseconds(300), .awake);
    spinner.finish();
    file.close(io);

    const data = try tmp.dir.readFileAlloc(io, "out", arena, .limited(1024));
    try testing.expect(mem.find(u8, data, "checking stdx") != null);
    try testing.expectStringEndsWith(data, "\r\x1b[2K");
}
