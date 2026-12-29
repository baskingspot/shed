//! shed: keep Zig's local build caches per checkout, deduplicated, and
//! collected.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvironMap = std.process.Environ.Map;
const testing = std.testing;
const builtin = @import("builtin");
const build_options = @import("build_options");

const cli = @import("cli");
const stdx = @import("stdx");
const stdio = stdx.stdio;

const dedupe = @import("dedupe.zig");
const gc = @import("gc.zig");
const global = @import("global.zig");
const Store = @import("Store.zig");
const tree = @import("tree.zig");
const units = @import("units.zig");
const wrap = @import("wrap.zig");

const log = std.log.scoped(.shed);

pub const version_text = build_options.version;

const usage_text =
    \\shed - manage Zig's local build caches
    \\
    \\Usage:
    \\  shed zig <args...>          Run zig with a managed per-checkout local cache
    \\  shed gc [options]           Remove caches whose checkout is gone, idle, or over budget
    \\  shed dedupe [options]       Hardlink identical outputs across caches
    \\  shed status                 List managed caches and apparent layer sizes
    \\  shed setup                  Install a zig shim and print PATH instructions
    \\  shed version                Print the version
    \\  shed help                   Show this text
    \\
    \\When this binary is installed or linked as `zig`, every invocation runs
    \\through `shed zig`.
    \\
    \\Options for gc:
    \\  -n, --dry-run               Report what would be removed
    \\      --idle-days DAYS        Override the idle window (default 14)
    \\      --max-size SIZE         Override the worktree cache budget (default 20GiB; 0 disables)
    \\
    \\Options for dedupe:
    \\  -n, --dry-run               Report what would be linked
    \\
    \\Environment:
    \\  SHED_CACHE_DIR              Managed cache root (default $XDG_CACHE_HOME/shed)
    \\  SHED_ZIG                    Real zig binary when PATH holds the shed shim
    \\  SHED_DISABLE=1              Run the real zig without the wrapper
    \\  SHED_NO_GC=1                Do not collect automatically during builds
    \\  SHED_IDLE_DAYS              Idle window for automatic collection
    \\  SHED_MAX_SIZE               Worktree cache budget for automatic collection
    \\  SHED_GC_INTERVAL            Minimum time between automatic sweeps (default 1h)
    \\  SHED_GLOBAL_CACHE=off       Use the shared global cache without the per-build overlay
    \\
;

pub const Context = struct {
    io: Io,
    alloc: Allocator,
    env: *const EnvironMap,
    cwd: []const u8,
    self_exe: ?[]const u8,
    zig_exe: ?[]const u8 = null,
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const alloc = init.arena.allocator();

    const raw = try init.minimal.args.toSlice(alloc);
    const argv = try alloc.alloc([]const u8, raw.len);
    for (raw, 0..) |token, i| argv[i] = token;

    // stdx.stdio owns the buffered stdout and stderr streams; both must be
    // flushed before the process exits. The streams take no Io value and
    // latch write errors, so callers never thread one.
    const stdout = stdio.out.writer();
    const stderr = stdio.err.writer();
    defer stdio.flush();

    if (argv.len == 0) {
        stderr.writeAll(usage_text) catch |err| log.debug("usage output failed: {t}", .{err});
        return 1;
    }

    const cwd = std.process.currentPathAlloc(io, alloc) catch ".";
    const self_exe = std.process.executablePathAlloc(io, alloc) catch null;

    const ctx: Context = .{
        .io = io,
        .alloc = alloc,
        .env = init.environ_map,
        .cwd = cwd,
        .self_exe = self_exe,
    };
    return runCli(ctx, argv[0], argv[1..], stdout, stderr) catch |err| {
        stderr.print("shed: {t}\n", .{err}) catch |print_err| {
            log.debug("error output failed: {t}", .{print_err});
        };
        return 1;
    };
}

pub fn runCli(
    ctx: Context,
    program_name: []const u8,
    argv: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    const base = Io.Dir.path.basename(program_name);
    if (isZigName(base)) return runWrap(ctx, argv, stderr);

    if (argv.len == 0) {
        try stderr.writeAll(usage_text);
        return 1;
    }
    const command = argv[0];
    const rest = argv[1..];

    if (std.mem.eql(u8, command, "zig")) return runWrap(ctx, rest, stderr);
    if (std.mem.eql(u8, command, "gc")) return runGc(ctx, rest, stdout, stderr);
    if (std.mem.eql(u8, command, "dedupe")) return runDedupe(ctx, rest, stdout, stderr);
    if (std.mem.eql(u8, command, "status")) return runStatus(ctx, rest, stdout, stderr);
    if (std.mem.eql(u8, command, "setup")) return runSetup(ctx, rest, stdout, stderr);
    if (std.mem.eql(u8, command, "version") or std.mem.eql(u8, command, "--version")) {
        try stdout.print("shed {s}\n", .{version_text});
        return 0;
    }
    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help") or
        std.mem.eql(u8, command, "-h"))
    {
        try stdout.writeAll(usage_text);
        return 0;
    }

    try stderr.print("shed: unknown command '{s}'\n", .{command});
    try stderr.writeAll(usage_text);
    return 1;
}

fn isZigName(base: []const u8) bool {
    if (std.mem.eql(u8, base, "zig")) return true;
    return builtin.os.tag == .windows and ascii.eqlIgnoreCase(base, "zig.exe");
}

fn runWrap(ctx: Context, args: []const []const u8, stderr: *Io.Writer) !u8 {
    return wrap.run(.{
        .io = ctx.io,
        .alloc = ctx.alloc,
        .env = ctx.env,
        .cwd = ctx.cwd,
        .args = args,
        .self_exe = ctx.self_exe,
        .zig_exe = ctx.zig_exe,
        .global_overlay = true,
        .out = stderr,
    });
}

fn storeFor(ctx: Context) !Store {
    const root = try Store.defaultRoot(ctx.alloc, ctx.env);
    const absolute = if (Io.Dir.path.isAbsolute(root))
        root
    else
        try Io.Dir.path.resolveAlloc(ctx.alloc, &.{ ctx.cwd, root });
    return .init(ctx.alloc, ctx.io, absolute);
}

fn runGc(ctx: Context, rest: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    const policy = wrap.policyFromEnv(ctx.env, stderr);
    var opts: gc.Options = .{
        .idle_days = policy.idle_days,
        .max_size = policy.max_size,
    };
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            try stderr.print("shed gc: unexpected argument '{s}'\n", .{value});
            return 1;
        },
        .option => |opt| {
            if (opt.isSwitch("dry-run", 'n')) {
                opts.dry_run = true;
            } else if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(usage_text);
                return 0;
            } else if (opt.is("idle-days", null)) {
                const value = cursor.takeValue(opt) orelse {
                    try stderr.writeAll("shed gc: --idle-days needs a value\n");
                    return 1;
                };
                opts.idle_days = stdx.fmt.atoi(u32, value) catch {
                    try stderr.print("shed gc: invalid --idle-days '{s}'\n", .{value});
                    return 1;
                };
            } else if (opt.is("max-size", null)) {
                const value = cursor.takeValue(opt) orelse {
                    try stderr.writeAll("shed gc: --max-size needs a value\n");
                    return 1;
                };
                opts.max_size = units.parseSize(value) catch {
                    try stderr.print("shed gc: invalid --max-size '{s}'\n", .{value});
                    return 1;
                };
            } else {
                try stderr.print("shed gc: unknown option {f}\n", .{opt});
                return 1;
            }
        },
    };

    var store = try storeFor(ctx);
    try store.ensure();
    const sweep_lock = (try store.tryAcquireSweepLock(ctx.alloc)) orelse {
        try stderr.writeAll("shed gc: another collection is already running\n");
        return 1;
    };
    defer store.unlockFile(sweep_lock);
    const now_ns = wrap.wallNs(ctx.io);
    const stats = try gc.collect(&store, ctx.alloc, opts, now_ns);
    if (!opts.dry_run) {
        store.markSwept() catch |err| log.debug("sweep stamp was not written: {t}", .{err});
    }

    const verb = if (opts.dry_run) "would remove" else "removed";
    for (stats.removals) |removal| {
        var size_buf: [32]u8 = undefined;
        var size_writer: Io.Writer = .fixed(&size_buf);
        try units.writeSize(&size_writer, removal.bytes);
        try stdout.print("{s} {s: >10}  {s}  ({s})\n", .{
            verb,
            size_writer.buffered(),
            removal.checkout orelse removal.key,
            removal.reason.label(),
        });
    }

    if (stats.removals.len == 0) {
        var size_buf: [32]u8 = undefined;
        var size_writer: Io.Writer = .fixed(&size_buf);
        try units.writeSize(&size_writer, stats.remaining_bytes);
        try stdout.print("nothing to collect: {d} cache{s}, {s}\n", .{
            stats.remaining_count,
            if (stats.remaining_count == 1) "" else "s",
            size_writer.buffered(),
        });
    } else {
        var size_buf: [32]u8 = undefined;
        var size_writer: Io.Writer = .fixed(&size_buf);
        try units.writeSize(&size_writer, stats.removed_bytes);
        try stdout.print("{s} {d} cache{s}, {s}; kept {d} cache{s}, ", .{
            if (opts.dry_run) "would free" else "freed ",
            stats.removals.len,
            if (stats.removals.len == 1) "" else "s",
            size_writer.buffered(),
            stats.remaining_count,
            if (stats.remaining_count == 1) "" else "s",
        });
        var remain_buf: [32]u8 = undefined;
        var remain_writer: Io.Writer = .fixed(&remain_buf);
        try units.writeSize(&remain_writer, stats.remaining_bytes);
        try stdout.print("{s}\n", .{remain_writer.buffered()});
    }
    if (stats.busy > 0) {
        try stdout.print("skipped {d} cache{s} in use\n", .{
            stats.busy,
            if (stats.busy == 1) "" else "s",
        });
    }
    if (stats.store_files > 0) {
        var size_buf: [32]u8 = undefined;
        var size_writer: Io.Writer = .fixed(&size_buf);
        try units.writeSize(&size_writer, stats.store_bytes);
        try stdout.print("{s} {d} unreferenced store blob{s}, {s}\n", .{
            if (opts.dry_run) "would prune" else "pruned",
            stats.store_files,
            if (stats.store_files == 1) "" else "s",
            size_writer.buffered(),
        });
    }
    try writeBudgetScope(stdout, opts.max_size);
    return 0;
}

fn writeBudgetScope(out: *Io.Writer, max_size: u64) !void {
    if (max_size == 0) {
        try out.writeAll(
            "budget: disabled; worktree caches only; global and store excluded\n",
        );
        return;
    }
    var size_buf: [32]u8 = undefined;
    var size_writer: Io.Writer = .fixed(&size_buf);
    try units.writeSize(&size_writer, max_size);
    try out.print(
        "budget: {s} worktree caches only; global and store excluded\n",
        .{size_writer.buffered()},
    );
}

fn runDedupe(ctx: Context, rest: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var opts: dedupe.Options = .{};
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            try stderr.print("shed dedupe: unexpected argument '{s}'\n", .{value});
            return 1;
        },
        .option => |opt| {
            if (opt.isSwitch("dry-run", 'n')) {
                opts.dry_run = true;
            } else if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(usage_text);
                return 0;
            } else {
                try stderr.print("shed dedupe: unknown option {f}\n", .{opt});
                return 1;
            }
        },
    };

    var store = try storeFor(ctx);
    try store.ensure();
    const sweep_lock = (try store.tryAcquireSweepLock(ctx.alloc)) orelse {
        try stderr.writeAll("shed dedupe: another collection is already running\n");
        return 1;
    };
    defer store.unlockFile(sweep_lock);
    const stats = try dedupe.run(&store, ctx.alloc, opts);
    var size_buf: [32]u8 = undefined;
    var size_writer: Io.Writer = .fixed(&size_buf);
    try units.writeSize(&size_writer, stats.saved_bytes);
    if (stats.groups_linked == 0) {
        try stdout.print("no duplicate outputs across {d} scanned file{s}\n", .{
            stats.files_scanned,
            if (stats.files_scanned == 1) "" else "s",
        });
    } else {
        try stdout.print("{s} {d} file{s} in {d} group{s}, {s}\n", .{
            if (opts.dry_run) "would link" else "linked",
            stats.files_linked,
            if (stats.files_linked == 1) "" else "s",
            stats.groups_linked,
            if (stats.groups_linked == 1) "" else "s",
            size_writer.buffered(),
        });
    }
    return 0;
}

fn runStatus(ctx: Context, rest: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            try stderr.print("shed status: unexpected argument '{s}'\n", .{value});
            return 1;
        },
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(usage_text);
                return 0;
            }
            try stderr.print("shed status: unknown option {f}\n", .{opt});
            return 1;
        },
    };

    var store = try storeFor(ctx);
    try store.ensure();
    const now_ns = wrap.wallNs(ctx.io);
    try stdout.print("{s}\n", .{store.root});
    try writeSpaceSummary(ctx, &store, stdout);

    const keys = try store.listKeys(ctx.alloc);
    if (keys.len == 0) {
        try stdout.writeAll("no managed caches\n");
        return 0;
    }

    try pad(stdout, "checkout", 40);
    try stdout.print("{s: >10}  {s: >9}  state\n", .{ "size", "last used" });
    var total: u64 = 0;
    var status_incomplete = false;
    for (keys) |key| {
        const rec = store.readRecord(ctx.alloc, key);
        const cache = try store.cacheDir(ctx.alloc, key);
        const measured = try tree.statusSize(ctx.alloc, ctx.io, cache);
        const size = measured.bytes;
        if (!measured.complete) status_incomplete = true;
        total +|= size;
        const last_used = if (rec) |r| r.last_used_ns else 0;
        const checkout = if (rec) |r| r.checkout else key;
        var state: []const u8 = "live";
        if (rec) |r| {
            if (!tree.exists(ctx.io, r.checkout)) state = "gone";
        } else {
            state = "no record";
        }
        if (std.mem.eql(u8, state, "live")) {
            if (store.tryAcquireExclusiveLease(ctx.alloc, key) catch null) |lease| {
                var l = lease;
                l.release();
            } else {
                state = "in use";
            }
        }

        var size_buf: [32]u8 = undefined;
        var size_writer: Io.Writer = .fixed(&size_buf);
        try units.writeSize(&size_writer, size);
        var age_buf: [32]u8 = undefined;
        var age_writer: Io.Writer = .fixed(&age_buf);
        if (last_used > 0) {
            try units.writeAge(&age_writer, now_ns, last_used);
        } else {
            try age_writer.writeAll("-");
        }
        try pad(stdout, checkout, 40);
        try stdout.print("{s: >10}  {s: >9}  {s}\n", .{
            size_writer.buffered(),
            age_writer.buffered(),
            state,
        });
    }
    var total_buf: [32]u8 = undefined;
    var total_writer: Io.Writer = .fixed(&total_buf);
    try units.writeSize(&total_writer, total);
    try stdout.print("total: {d} cache{s}, {s}{s}\n", .{
        keys.len,
        if (keys.len == 1) "" else "s",
        total_writer.buffered(),
        if (status_incomplete) " (incomplete)" else "",
    });
    return 0;
}

fn pad(writer: *Io.Writer, text: []const u8, width: usize) !void {
    try writer.writeAll(text);
    var i = text.len;
    while (i < width) : (i += 1) try writer.writeByte(' ');
    try writer.writeAll("  ");
}

fn writeSpaceSummary(ctx: Context, store: *const Store, out: *Io.Writer) !void {
    const alloc = ctx.alloc;
    const p = try global.paths(alloc, store);
    const shared = try tree.statusSize(alloc, ctx.io, p.shared);
    const tools = try tree.statusSize(alloc, ctx.io, p.tools);
    const runs = try tree.statusSize(alloc, ctx.io, p.runs);
    const store_dir = try store.storeDir(alloc);
    const store_bytes = try tree.statusSize(alloc, ctx.io, store_dir);
    const global_incomplete = !shared.complete or !tools.complete or !runs.complete;

    var shared_buf: [32]u8 = undefined;
    var tools_buf: [32]u8 = undefined;
    var runs_buf: [32]u8 = undefined;
    var store_buf: [32]u8 = undefined;
    try out.print("global apparent: shared {s}, tools {s}, runs {s}{s}\n", .{
        try formatSize(&shared_buf, shared.bytes),
        try formatSize(&tools_buf, tools.bytes),
        try formatSize(&runs_buf, runs.bytes),
        if (global_incomplete) " (incomplete)" else "",
    });
    try out.print("store apparent: {s}{s}\n", .{
        try formatSize(&store_buf, store_bytes.bytes),
        if (store_bytes.complete) "" else " (incomplete)",
    });
}

fn formatSize(buf: *[32]u8, bytes: u64) ![]const u8 {
    var writer: Io.Writer = .fixed(buf);
    try units.writeSize(&writer, bytes);
    return writer.buffered();
}

fn runSetup(ctx: Context, rest: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            try stderr.print("shed setup: unexpected argument '{s}'\n", .{value});
            return 1;
        },
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(usage_text);
                return 0;
            }
            try stderr.print("shed setup: unknown option {f}\n", .{opt});
            return 1;
        },
    };

    var store = try storeFor(ctx);
    try store.ensure();
    const self_exe = ctx.self_exe orelse {
        try stderr.writeAll("shed setup: cannot find this executable's path\n");
        return 1;
    };
    const bin = try store.binDir(ctx.alloc);
    try Io.Dir.cwd().createDirPath(ctx.io, bin);
    const exe_name: []const u8 = if (builtin.os.tag == .windows) "zig.exe" else "zig";
    const link_path = try Io.Dir.path.join(ctx.alloc, &.{ bin, exe_name });
    Io.Dir.cwd().deleteFile(ctx.io, link_path) catch |err| {
        log.debug("old shim link was not removed: {t}", .{err});
    };
    Io.Dir.symLinkAbsolute(ctx.io, self_exe, link_path, .{}) catch |err| {
        try stderr.writeAll("shed setup: cannot link the zig shim\n");
        try stderr.print("  {s} -> {s}: {t}\n", .{ link_path, self_exe, err });
        try stderr.writeAll("shed setup: put a directory holding a zig link first on PATH\n");
        return 1;
    };
    try stdout.print("linked {s} -> {s}\n", .{ link_path, self_exe });
    try stdout.writeAll("\nPut that directory first on PATH, for example in ~/.zshrc:\n");
    try stdout.print("  export PATH=\"{s}:$PATH\"\n", .{bin});
    try stdout.writeAll("\nThen run zig as usual. `shed zig ...` works without PATH.\n");
    return 0;
}

test "help prints usage and succeeds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(alloc);

    var out_buf: [8192]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{"help"}, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectStringStartsWith(
        out_writer.buffered(),
        "shed - manage Zig's local build caches",
    );
}

test "unknown command fails" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(alloc);

    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{"bogus"}, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 1), code);
    try testing.expectStringStartsWith(err_writer.buffered(), "shed: unknown command 'bogus'");
}

test "gc --dry-run reports a gone checkout" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    var env: EnvironMap = .init(alloc);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");

    var store: Store = .init(alloc, io, store_root);
    try store.ensure();
    const gone = try Io.Dir.path.join(alloc, &.{ root, "gone" });
    const key = try Store.keyFor(alloc, gone);
    var lease = try store.acquireSharedLease(key);
    lease.release();
    try store.writeRecord(key, .{
        .checkout = gone,
        .created_ns = 1,
        .last_used_ns = 1,
    });

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);
    const code = try runCli(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = root,
        .self_exe = null,
    }, "shed", &.{ "gc", "--dry-run" }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectStringStartsWith(out_writer.buffered(), "would remove");
    try testing.expect(std.mem.find(
        u8,
        out_writer.buffered(),
        "budget: 20 GiB worktree caches only; global and store excluded",
    ) != null);
    try testing.expect(tree.exists(io, try store.entryDir(alloc, key)));
}

test "status lists managed caches and apparent layer bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    var env: EnvironMap = .init(alloc);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");

    var store: Store = .init(alloc, io, store_root);
    try store.ensure();
    const p = try global.paths(alloc, &store);
    try writeTestFile(alloc, io, p.shared_o, "a", "abc");
    try writeTestFile(alloc, io, p.shared_p, "b", "defg");
    try writeTestFile(alloc, io, p.tools, "id/h/c", "12345");
    try writeTestFile(alloc, io, p.runs, "run/f", "123456");
    try writeTestFile(alloc, io, try store.storeDir(alloc), "ab/blob", "12345678");

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);
    const code = try runCli(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = root,
        .self_exe = null,
    }, "shed", &.{"status"}, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectStringStartsWith(out_writer.buffered(), store_root);
    try testing.expect(std.mem.find(
        u8,
        out_writer.buffered(),
        "global apparent: shared 7 B, tools 5 B, runs 6 B\n",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        out_writer.buffered(),
        "store apparent: 8 B\n",
    ) != null);
    try testing.expect(std.mem.find(u8, out_writer.buffered(), "no managed caches") != null);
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
