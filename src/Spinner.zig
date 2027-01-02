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
const default_frame_interval = Io.Duration.fromMilliseconds(80);
const label_max = 96;

const State = struct {
    mutex: Io.Mutex = .init,
    stop: Io.Event = .unset,
    wrote: bool = false,
    label: [label_max]u8 = undefined,
    label_len: usize = 0,
};

io: Io,
file: Io.File,
state: *State,
thread: ?Thread,
enabled: bool,
/// Time between frame writes.
frame_interval: Io.Duration,

pub fn init(arena: Allocator, io: Io, file: Io.File, enabled: bool) !Spinner {
    const state = try arena.create(State);
    state.* = .{};
    return .{
        .io = io,
        .file = file,
        .state = state,
        .thread = null,
        .enabled = enabled,
        .frame_interval = default_frame_interval,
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
    self.thread = Thread.spawn(.{}, loop, .{
        self.state,
        self.io,
        self.file,
        self.frame_interval,
    }) catch {
        self.enabled = false;
        return;
    };
}

/// Stop the animation and clear the line when a frame reached the terminal.
pub fn finish(self: *Spinner) void {
    const thread = self.thread orelse return;
    self.thread = null;
    self.enabled = false;
    self.state.stop.set(self.io);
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

fn loop(state: *State, io: Io, file: Io.File, interval: Io.Duration) void {
    var frame: usize = 0;
    const timeout: Io.Timeout = .{ .duration = .{ .raw = interval, .clock = .awake } };
    while (true) {
        state.stop.waitTimeout(io, timeout) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return,
        };
        if (state.stop.isSet()) return;
        var label_buf: [label_max]u8 = undefined;
        state.mutex.lockUncancelable(io);
        const len = state.label_len;
        @memcpy(label_buf[0..len], state.label[0..len]);
        state.mutex.unlock(io);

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

fn waitForWrite(spinner: *Spinner, io: Io) !void {
    var attempts: u32 = 0;
    while (attempts < 5_000) : (attempts += 1) {
        spinner.state.mutex.lockUncancelable(io);
        const wrote = spinner.state.wrote;
        spinner.state.mutex.unlock(io);
        if (wrote) return;
        try io.sleep(Io.Duration.fromMilliseconds(1), .awake);
    }
    return error.TestTimeout;
}

fn waitUntilWaiting(spinner: *Spinner, io: Io) !void {
    var attempts: u32 = 0;
    while (attempts < 1_000) : (attempts += 1) {
        if (@atomicLoad(Io.Event, &spinner.state.stop, .acquire) == .waiting) return;
        try io.sleep(Io.Duration.fromMilliseconds(1), .awake);
    }
    return error.TestTimeout;
}

test "disabled spinner writes nothing" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile(io, "out", .{ .truncate = true });
    defer file.close(io);
    var spinner: Spinner = try .init(arena, io, file, false);
    defer spinner.finish();
    spinner.setLabel("checking stdx");
    spinner.finish();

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
    defer file.close(io);
    var spinner: Spinner = try .init(arena, io, file, true);
    defer spinner.finish();
    spinner.frame_interval = Io.Duration.fromMilliseconds(5);
    spinner.setLabel("checking stdx");
    try waitForWrite(&spinner, io);
    spinner.finish();

    const data = try tmp.dir.readFileAlloc(io, "out", arena, .limited(1024));
    try testing.expect(mem.find(u8, data, "checking stdx") != null);
    try testing.expectStringEndsWith(data, "\r\x1b[2K");
}

test "finish cancels a waiting spinner without waiting for the frame interval" {
    const Outcome = enum { within_watchdog, timed_out };
    const Finish = struct {
        fn run(spinner: *Spinner, io: Io, done: *Io.Event) void {
            spinner.finish();
            done.set(io);
        }
    };

    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile(io, "out", .{ .truncate = true });
    defer file.close(io);
    var spinner: Spinner = try .init(arena, io, file, true);
    defer spinner.finish();
    spinner.frame_interval = Io.Duration.fromSeconds(5);
    spinner.setLabel("checking stdx");
    try waitUntilWaiting(&spinner, io);

    var done: Io.Event = .unset;
    const finisher: Thread = try .spawn(.{}, Finish.run, .{ &spinner, io, &done });
    const watchdog: Io.Timeout = .{
        .duration = .{ .raw = Io.Duration.fromSeconds(1), .clock = .awake },
    };
    var outcome: Outcome = .within_watchdog;
    done.waitTimeout(io, watchdog) catch |err| switch (err) {
        error.Timeout, error.Canceled => outcome = .timed_out,
    };
    finisher.join();

    try testing.expectEqual(Outcome.within_watchdog, outcome);
    const data = try tmp.dir.readFileAlloc(io, "out", arena, .limited(1024));
    try testing.expectEqual(@as(usize, 0), data.len);
}
