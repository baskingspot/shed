//! shed: keep Zig's local build caches per checkout, deduplicated, and
//! collected.

const std = @import("std");
const ArrayList = std.ArrayList;
const ascii = std.ascii;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const stringToEnum = std.meta.stringToEnum;
const process = std.process;
const EnvironMap = process.Environ.Map;
const testing = std.testing;
const builtin = @import("builtin");
const build_options = @import("build_options");

const cli = @import("cli");
const stdx = @import("stdx");
const stdio = stdx.stdio;
const term = stdx.term;

const dedupe = @import("dedupe.zig");
const gc = @import("gc.zig");
const global = @import("global.zig");
const Store = @import("Store.zig");
const tree = @import("tree.zig");
const units = @import("units.zig");
const wrap = @import("wrap.zig");

const log = std.log.scoped(.shed);

pub const version_text = build_options.version;

const Command = enum {
    zig,
    gc,
    dedupe,
    status,
    setup,
    version,
    help,
};

const help_text =
    \\shed - manage Zig's local build caches
    \\
    \\Usage:
    \\  shed <command> [options]
    \\
    \\Commands:
    \\  zig <args...>      Run zig with a managed per-checkout local cache
    \\  status             Show the cache root, layers, and managed checkouts
    \\  gc [options]       Remove caches whose checkout is gone, idle, or over budget
    \\  dedupe [options]   Hardlink identical outputs across caches
    \\  setup              Link the zig shim and print PATH instructions
    \\  version            Print the version
    \\  help [command]     Show this text, or help for one command
    \\
    \\When this binary is installed or linked as `zig`, every invocation runs
    \\through `shed zig`.
    \\
    \\Environment:
    \\  SHED_CACHE_DIR         Managed cache root (default $XDG_CACHE_HOME/shed)
    \\  SHED_ZIG               Real zig binary when PATH holds the shed shim
    \\  SHED_DISABLE=1         Run the real zig without the wrapper
    \\  SHED_NO_GC=1           Do not collect automatically during builds
    \\  SHED_IDLE_DAYS         Idle window for automatic collection (default 14)
    \\  SHED_MAX_SIZE          Worktree cache budget (default 20GiB; 0 disables)
    \\  SHED_GLOBAL_MAX_SIZE   Global outputs and tools budget (default 0; disabled)
    \\  SHED_GC_INTERVAL       Minimum time between automatic sweeps (default 1h)
    \\  SHED_GLOBAL_CACHE=off  Use the shared global cache without the per-build overlay
    \\
    \\Run `shed help <command>` for command options.
    \\
;

const gc_help =
    \\Usage: shed gc [options]
    \\
    \\Remove managed checkout caches whose checkout is gone, idle past the
    \\window, or over the size budget, oldest first. Then prune unreferenced
    \\store blobs. With a global budget, reset global outputs and tool layers
    \\in one step when their apparent size exceeds the budget and no build is
    \\using them. Packages, runs, and the store are excluded.
    \\
    \\Options:
    \\  -n, --dry-run              Report what would be removed
    \\      --idle-days N          Idle window in days (default 14; 0 disables)
    \\      --max-size SIZE        Worktree cache budget (default 20GiB; 0 disables)
    \\      --global-max-size SIZE Global outputs and tools budget (default 0; disabled)
    \\  -h, --help                 Show this help
    \\
    \\Defaults come from SHED_IDLE_DAYS, SHED_MAX_SIZE, and
    \\SHED_GLOBAL_MAX_SIZE; see 'shed help'.
    \\
;

const status_help =
    \\Usage: shed status
    \\
    \\Show worktree cache usage against the budget, apparent global layer,
    \\trash, and store sizes, the cache root, and one row per managed checkout
    \\cache. When SHED_GLOBAL_MAX_SIZE is set, also show global output and
    \\tool-layer use against that budget. States are live, idle (past the idle window),
    \\in use (a build holds its lease), gone (the checkout is missing), and no
    \\record.
    \\
    \\Options:
    \\  -h, --help  Show this help
    \\
;

const dedupe_help =
    \\Usage: shed dedupe [options]
    \\
    \\Compare output files that share a size, and hardlink identical contents
    \\through the store. Incremental caches and caches in use are skipped. A
    \\build in a checkout being processed waits until dedupe finishes.
    \\
    \\Options:
    \\  -n, --dry-run  Report what would be linked
    \\  -h, --help     Show this help
    \\
;

const setup_help =
    \\Usage: shed setup
    \\
    \\Link $SHED_CACHE_DIR/bin/zig to this executable and print the PATH line
    \\that makes plain `zig` run through shed.
    \\
    \\Options:
    \\  -h, --help  Show this help
    \\
;

const zig_help =
    \\Usage: shed zig <args...>
    \\
    \\Run zig with ZIG_LOCAL_CACHE_DIR set to this checkout's managed cache.
    \\Arguments go to the real zig binary unchanged. When this binary is linked
    \\as `zig`, the same wrapper runs directly. On Linux the global cache uses a
    \\private per-build overlay.
    \\
    \\Environment:
    \\  SHED_ZIG       Real zig binary when PATH holds the shed shim
    \\  SHED_DISABLE=1 Run zig without the wrapper
    \\
;

const version_help =
    \\Usage: shed version
    \\
    \\Print the version.
    \\
;

const help_help =
    \\Usage: shed help [command]
    \\
    \\Show the command list, or help for one command.
    \\
;

// ast-grep-ignore: public-struct-field-default -- request bag: tests override zig_exe and palette
pub const Context = struct {
    io: Io,
    alloc: Allocator,
    env: *const EnvironMap,
    cwd: []const u8,
    self_exe: ?[]const u8,
    zig_exe: ?[]const u8 = null,
    palette: term.Palette = .init,
};

pub fn main(init: process.Init) !u8 {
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
        try writeMissingCommand(stderr);
        return 1;
    }

    const cwd = process.currentPathAlloc(io, alloc) catch ".";
    const self_exe = process.executablePathAlloc(io, alloc) catch null;
    const palette: term.Palette = .detect(.auto, io, .stdout(), init.environ_map);

    const ctx: Context = .{
        .io = io,
        .alloc = alloc,
        .env = init.environ_map,
        .cwd = cwd,
        .self_exe = self_exe,
        .palette = palette,
    };
    return runCli(ctx, argv[0], argv[1..], stdout, stderr) catch |err| {
        writeTopError(stderr, err) catch |print_err| {
            log.debug("error output failed: {t}", .{print_err});
        };
        return 1;
    };
}

fn writeTopError(stderr: *Io.Writer, err: anyerror) !void {
    switch (err) {
        error.NoCacheDirectory => try stderr.writeAll(
            "shed: cannot determine the cache root; set SHED_CACHE_DIR or HOME\n",
        ),
        error.ZigNotFound => try stderr.writeAll(
            "shed: cannot find zig; set SHED_ZIG or put zig on PATH\n",
        ),
        else => try stderr.print("shed: {t}\n", .{err}),
    }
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
        try writeMissingCommand(stderr);
        return 1;
    }
    const name = argv[0];
    const rest = argv[1..];
    const command: Command = if (mem.eql(u8, name, "--version"))
        .version
    else if (mem.eql(u8, name, "--help") or mem.eql(u8, name, "-h"))
        .help
    else
        stringToEnum(Command, name) orelse {
            try writeUnknownCommand(stderr, name);
            return 1;
        };

    return switch (command) {
        .zig => runWrap(ctx, rest, stderr),
        .gc => runGc(ctx, rest, stdout, stderr),
        .dedupe => runDedupe(ctx, rest, stdout, stderr),
        .status => runStatus(ctx, rest, stdout, stderr),
        .setup => runSetup(ctx, rest, stdout, stderr),
        .version => runVersion(stdout),
        .help => runHelp(rest, stdout, stderr),
    };
}

fn runVersion(stdout: *Io.Writer) !u8 {
    try stdout.print("shed {s}\n", .{version_text});
    return 0;
}

fn writeMissingCommand(stderr: *Io.Writer) !void {
    try stderr.writeAll("shed: missing command\nRun 'shed help' for commands.\n");
}

fn writeUnknownCommand(stderr: *Io.Writer, command: []const u8) !void {
    try stderr.print("shed: unknown command '{s}'\n", .{command});
    try stderr.writeAll("Run 'shed help' for commands.\n");
}

fn runHelp(argv: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    if (argv.len == 0) {
        try stdout.writeAll(help_text);
        return 0;
    }
    if (argv.len > 1) {
        try stderr.print("shed help: unexpected argument '{s}'\n", .{argv[1]});
        try stderr.writeAll("Run 'shed help' for commands.\n");
        return 1;
    }
    const name = argv[0];
    const command = stringToEnum(Command, name) orelse {
        try writeUnknownCommand(stderr, name);
        return 1;
    };
    try stdout.writeAll(switch (command) {
        .zig => zig_help,
        .gc => gc_help,
        .dedupe => dedupe_help,
        .status => status_help,
        .setup => setup_help,
        .version => version_help,
        .help => help_help,
    });
    return 0;
}

fn printHint(writer: *Io.Writer, command: []const u8, what: []const u8) !void {
    try writer.print("Run 'shed {s} --help' for {s}.\n", .{ command, what });
}

fn isZigName(base: []const u8) bool {
    if (mem.eql(u8, base, "zig")) return true;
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
    const parsed = try parseGcOptions(ctx.env, rest, stdout, stderr);
    const opts = switch (parsed) {
        .options => |value| value,
        .help => return 0,
        .usage => return 1,
    };

    var store = try storeFor(ctx);
    try store.ensure();
    const sweep_lock = (try store.tryAcquireSweepLock(ctx.alloc)) orelse {
        try stderr.writeAll("shed gc: another collection is already running; try again later\n");
        return 1;
    };
    defer store.unlockFile(sweep_lock);
    const now_ns = wrap.wallNs(ctx.io);
    const stats = try gc.collect(&store, ctx.alloc, opts, now_ns);
    if (!opts.dry_run) {
        store.markSwept() catch |err| log.debug("sweep stamp was not written: {t}", .{err});
    }
    try writeGcReport(stdout, opts, stats);
    return gcExitCode(stats.global);
}

const GcArgs = union(enum) {
    options: gc.Options,
    help,
    usage,
};

fn parseGcOptions(
    env: *const EnvironMap,
    rest: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !GcArgs {
    const policy = wrap.policyFromEnv(env, stderr);
    var opts: gc.Options = .{
        .idle_days = policy.idle_days,
        .max_size = policy.max_size,
        .global_max_size = policy.global_max_size,
    };
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            try stderr.print("shed gc: unexpected argument '{s}'\n", .{value});
            try printHint(stderr, "gc", "options");
            return .usage;
        },
        .option => |opt| {
            if (opt.isSwitch("dry-run", 'n')) {
                opts.dry_run = true;
            } else if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(gc_help);
                return .help;
            } else if (opt.is("idle-days", null)) {
                const value = cursor.takeValue(opt) orelse {
                    try stderr.writeAll("shed gc: --idle-days needs a value\n");
                    try printHint(stderr, "gc", "options");
                    return .usage;
                };
                opts.idle_days = stdx.fmt.atoi(u32, value) catch {
                    try stderr.print(
                        "shed gc: invalid --idle-days '{s}': expected a whole number of days\n",
                        .{value},
                    );
                    return .usage;
                };
            } else if (opt.is("max-size", null)) {
                const value = cursor.takeValue(opt) orelse {
                    try stderr.writeAll("shed gc: --max-size needs a value\n");
                    try printHint(stderr, "gc", "options");
                    return .usage;
                };
                opts.max_size = units.parseSize(value) catch {
                    try stderr.print(
                        "shed gc: invalid --max-size '{s}': expected a size like 20GiB\n",
                        .{value},
                    );
                    return .usage;
                };
            } else if (opt.is("global-max-size", null)) {
                const value = cursor.takeValue(opt) orelse {
                    try stderr.writeAll("shed gc: --global-max-size needs a value\n");
                    try printHint(stderr, "gc", "options");
                    return .usage;
                };
                opts.global_max_size = units.parseSize(value) catch {
                    try stderr.print(
                        "shed gc: invalid --global-max-size '{s}': expected a size like 20GiB\n",
                        .{value},
                    );
                    return .usage;
                };
            } else {
                try stderr.print("shed gc: unknown option '{f}'\n", .{opt});
                try printHint(stderr, "gc", "options");
                return .usage;
            }
        },
    };
    return .{ .options = opts };
}

fn writeGcReport(out: *Io.Writer, opts: gc.Options, stats: gc.Stats) !void {
    const verb = if (opts.dry_run) "would remove" else "removed";
    for (stats.removals) |removal| {
        try writeCandidate(
            out,
            verb,
            removal.bytes,
            removal.checkout orelse removal.key,
            removal.reason.label(),
        );
    }
    try writeGlobalResult(out, opts.global_max_size, stats.global, opts.dry_run);
    try writeStaleRunsResult(out, opts.dry_run, stats);
    try writeTrashResult(out, opts.dry_run, stats);
    try writeWorktreeResult(out, opts, stats);
    if (stats.busy > 0) {
        try out.print("skipped {d} cache{s} in use\n", .{
            stats.busy,
            if (stats.busy == 1) "" else "s",
        });
    }
    try writeStorePruneResult(out, opts.dry_run, stats);
}

fn writeStaleRunsResult(out: *Io.Writer, dry_run: bool, stats: gc.Stats) !void {
    if (stats.stale_runs == 0) return;
    var size_buf: [32]u8 = undefined;
    const size_text = try formatSize(&size_buf, stats.stale_run_bytes);
    try out.print("stale runs: {s} {d} run{s}, {s} apparent\n", .{
        if (dry_run) "would remove" else "removed",
        stats.stale_runs,
        if (stats.stale_runs == 1) "" else "s",
        size_text,
    });
}

fn writeTrashResult(out: *Io.Writer, dry_run: bool, stats: gc.Stats) !void {
    if (stats.trash_entries == 0) return;
    var size_buf: [32]u8 = undefined;
    const size_text = try formatSize(&size_buf, stats.trash_bytes);
    try out.print("trash: {s} {d} entr{s}, {s} apparent\n", .{
        if (dry_run) "would remove" else "removed",
        stats.trash_entries,
        if (stats.trash_entries == 1) "y" else "ies",
        size_text,
    });
}

fn writeWorktreeResult(out: *Io.Writer, opts: gc.Options, stats: gc.Stats) !void {
    const verb = if (opts.dry_run) "would remove" else "removed";
    if (stats.removals.len == 0) {
        var remain_buf: [32]u8 = undefined;
        const remain_size = try formatSize(&remain_buf, stats.remaining_bytes);
        try out.print("worktrees: nothing to collect, {d} cache{s}, {s} apparent", .{
            stats.remaining_count,
            if (stats.remaining_count == 1) "" else "s",
            remain_size,
        });
    } else {
        var removed_buf: [32]u8 = undefined;
        const removed_size = try formatSize(&removed_buf, stats.removed_bytes);
        var remain_buf: [32]u8 = undefined;
        const remain_size = try formatSize(&remain_buf, stats.remaining_bytes);
        try out.print(
            "worktrees: {s} {d} cache{s}, {s} apparent; kept {d} cache{s}, {s} apparent",
            .{
                verb,
                stats.removals.len,
                if (stats.removals.len == 1) "" else "s",
                removed_size,
                stats.remaining_count,
                if (stats.remaining_count == 1) "" else "s",
                remain_size,
            },
        );
    }
    if (opts.max_size > 0) {
        var budget_buf: [32]u8 = undefined;
        const budget_text = try formatSize(&budget_buf, opts.max_size);
        try out.print(" of {s} budget", .{budget_text});
    } else {
        try out.writeAll("; budget disabled");
    }
    try out.writeByte('\n');
}

fn writeStorePruneResult(out: *Io.Writer, dry_run: bool, stats: gc.Stats) !void {
    if (stats.store_files == 0) return;
    var size_buf: [32]u8 = undefined;
    const size_text = try formatSize(&size_buf, stats.store_bytes);
    try out.print("{s} {d} unreferenced store blob{s}, {s}\n", .{
        if (dry_run) "would prune" else "pruned",
        stats.store_files,
        if (stats.store_files == 1) "" else "s",
        size_text,
    });
}

fn gcExitCode(global_stats: gc.GlobalStats) u8 {
    return if (global_stats.state == .failed) 1 else 0;
}

fn writeGlobalResult(
    out: *Io.Writer,
    budget: u64,
    global_stats: gc.GlobalStats,
    dry_run: bool,
) !void {
    var used_buf: [32]u8 = undefined;
    const used_text = try formatSize(&used_buf, global_stats.bytes);
    var budget_buf: [32]u8 = undefined;
    const budget_text = try formatSize(&budget_buf, budget);
    switch (global_stats.state) {
        .disabled => {},
        .kept => try out.print("global: {s} of {s} apparent\n", .{
            used_text,
            budget_text,
        }),
        .would_reset => try out.print(
            "global: would reset outputs and tool layers, {s} of {s} apparent\n",
            .{ used_text, budget_text },
        ),
        .reset => try out.print(
            "global: reset outputs and tool layers, {s} of {s} apparent\n",
            .{ used_text, budget_text },
        ),
        .busy, .failed => {
            const default_reason = if (global_stats.state == .busy)
                "a build is running"
            else
                "global collection failed";
            const reason = if (global_stats.reason.len > 0)
                global_stats.reason
            else
                default_reason;
            if (global_stats.bytes == 0) {
                try out.print("global: not collected: {s}\n", .{reason});
            } else {
                try out.print("global: {s} of {s} apparent, not collected: {s}\n", .{
                    used_text,
                    budget_text,
                    reason,
                });
            }
        },
    }
    if (global_stats.trash_entries > 0) {
        var trash_buf: [32]u8 = undefined;
        const trash_text = try formatSize(&trash_buf, global_stats.trash_bytes);
        try out.print("global trash: {s} {d} entr{s}, {s} apparent\n", .{
            if (dry_run) "would remove" else "removed",
            global_stats.trash_entries,
            if (global_stats.trash_entries == 1) "y" else "ies",
            trash_text,
        });
    }
}

fn writeCandidate(
    out: *Io.Writer,
    verb: []const u8,
    bytes: u64,
    target: []const u8,
    reason: []const u8,
) !void {
    var size_buf: [32]u8 = undefined;
    const size_text = try formatSize(&size_buf, bytes);
    try out.print("{s: <12} {s: >10}  {s}  ({s})\n", .{
        verb,
        size_text,
        target,
        reason,
    });
}

fn runDedupe(ctx: Context, rest: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var opts: dedupe.Options = .{};
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            try stderr.print("shed dedupe: unexpected argument '{s}'\n", .{value});
            try printHint(stderr, "dedupe", "options");
            return 1;
        },
        .option => |opt| {
            if (opt.isSwitch("dry-run", 'n')) {
                opts.dry_run = true;
            } else if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(dedupe_help);
                return 0;
            } else {
                try stderr.print("shed dedupe: unknown option '{f}'\n", .{opt});
                try printHint(stderr, "dedupe", "options");
                return 1;
            }
        },
    };

    var store = try storeFor(ctx);
    try store.ensure();
    const sweep_lock = (try store.tryAcquireSweepLock(ctx.alloc)) orelse {
        try stderr.writeAll(
            "shed dedupe: another collection is already running; try again later\n",
        );
        return 1;
    };
    defer store.unlockFile(sweep_lock);
    const stats = try dedupe.run(&store, ctx.alloc, opts);
    var size_buf: [32]u8 = undefined;
    const saved_size = try formatSize(&size_buf, stats.saved_bytes);
    if (stats.groups_linked == 0) {
        try stdout.print("no duplicate outputs across {d} scanned file{s}\n", .{
            stats.files_scanned,
            if (stats.files_scanned == 1) "" else "s",
        });
    } else {
        try stdout.print("{s} {d} file{s} in {d} group{s}, {s} saved\n", .{
            if (opts.dry_run) "would link" else "linked",
            stats.files_linked,
            if (stats.files_linked == 1) "" else "s",
            stats.groups_linked,
            if (stats.groups_linked == 1) "" else "s",
            saved_size,
        });
    }
    if (stats.busy > 0) {
        try stdout.print("skipped {d} cache{s} in use\n", .{
            stats.busy,
            if (stats.busy == 1) "" else "s",
        });
    }
    if (stats.store_files > 0) {
        var store_buf: [32]u8 = undefined;
        const store_size = try formatSize(&store_buf, stats.store_bytes);
        try stdout.print("{s} {d} unreferenced store blob{s}, {s}\n", .{
            if (opts.dry_run) "would prune" else "pruned",
            stats.store_files,
            if (stats.store_files == 1) "" else "s",
            store_size,
        });
    }
    return 0;
}

const State = enum {
    live,
    idle,
    in_use,
    gone,
    no_record,

    fn label(self: State) []const u8 {
        return switch (self) {
            .live => "live",
            .idle => "idle",
            .in_use => "in use",
            .gone => "gone",
            .no_record => "no record",
        };
    }

    fn style(self: State) term.Style {
        return switch (self) {
            .live => .green,
            .idle => .yellow,
            .in_use => .cyan,
            .gone => .red,
            .no_record => .dim,
        };
    }
};

const StatusRow = struct {
    key: []const u8,
    checkout: []const u8,
    size_text: []const u8,
    age: []const u8,
    state: State,
};

fn runStatus(ctx: Context, rest: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            try stderr.print("shed status: unexpected argument '{s}'\n", .{value});
            try printHint(stderr, "status", "usage");
            return 1;
        },
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(status_help);
                return 0;
            }
            try stderr.print("shed status: unknown option '{f}'\n", .{opt});
            try printHint(stderr, "status", "usage");
            return 1;
        },
    };

    const policy = wrap.policyFromEnv(ctx.env, stderr);
    var store = try storeFor(ctx);
    try store.ensure();
    const now_ns = wrap.wallNs(ctx.io);
    const snapshot = try collectStatus(ctx, &store, policy, now_ns);

    try writeStatusSummary(ctx, stdout, policy, snapshot);
    try writeSpaceSummary(ctx, &store, stdout, policy.global_max_size);
    try ctx.palette.paint(stdout, .bold, "root:");
    try stdout.print(" {s}\n", .{store.root});

    if (snapshot.rows.len == 0) {
        try stdout.writeAll("no managed caches\n");
        return 0;
    }
    try writeStatusTable(stdout, ctx.palette, snapshot.rows);
    return 0;
}

const StatusSnapshot = struct {
    rows: []const StatusRow,
    total: u64,
    incomplete: bool,
};

fn collectStatus(
    ctx: Context,
    store: *Store,
    policy: wrap.Policy,
    now_ns: i64,
) !StatusSnapshot {
    const keys = try store.listKeys(ctx.alloc);
    var rows: ArrayList(StatusRow) = .empty;
    var total: u64 = 0;
    var incomplete = false;
    for (keys) |key| {
        const rec = store.readRecord(ctx.alloc, key);
        const cache = try store.cacheDir(ctx.alloc, key);
        const measured = measureStatusSize(ctx.alloc, ctx.io, cache);
        if (!measured.complete) incomplete = true;
        total +|= measured.bytes;

        var busy = true;
        if (try store.tryAcquireExclusiveLease(ctx.alloc, key)) |lease| {
            var held = lease;
            held.release();
            busy = false;
        }

        var state: State = .live;
        if (busy) {
            state = .in_use;
        } else if (rec) |r| {
            if (!tree.exists(ctx.io, r.checkout)) {
                state = .gone;
            } else if (pastIdle(now_ns, r.last_used_ns, policy.idle_days)) {
                state = .idle;
            }
        } else {
            state = .no_record;
        }

        const last_used = if (rec) |r| r.last_used_ns else 0;
        try rows.append(ctx.alloc, .{
            .key = key,
            .checkout = if (rec) |r| r.checkout else key,
            .size_text = try allocSize(ctx.alloc, measured.bytes),
            .age = try allocAge(ctx.alloc, now_ns, last_used),
            .state = state,
        });
    }
    mem.sort(StatusRow, rows.items, {}, statusRowLessThan);
    return .{ .rows = rows.items, .total = total, .incomplete = incomplete };
}

fn writeStatusSummary(
    ctx: Context,
    out: *Io.Writer,
    policy: wrap.Policy,
    snapshot: StatusSnapshot,
) !void {
    var used_buf: [32]u8 = undefined;
    const used_text = try formatSize(&used_buf, snapshot.total);
    try ctx.palette.paint(out, .bold, "worktrees:");
    try out.print(" {d} cache{s}, {s} used", .{
        snapshot.rows.len,
        if (snapshot.rows.len == 1) "" else "s",
        used_text,
    });
    if (policy.max_size > 0) {
        var budget_buf: [32]u8 = undefined;
        const budget_text = try formatSize(&budget_buf, policy.max_size);
        try out.print(" of {s} budget", .{budget_text});
    } else {
        try out.writeAll("; budget disabled");
    }
    if (policy.idle_days > 0) {
        try out.print("; idle after {d}d", .{policy.idle_days});
    } else {
        try out.writeAll("; idle collection disabled");
    }
    if (snapshot.incomplete) try out.writeAll(" (incomplete)");
    try out.writeByte('\n');
}

fn writeStatusTable(out: *Io.Writer, palette: term.Palette, rows: []const StatusRow) !void {
    var size_width: usize = 10;
    var age_width: usize = "last used".len;
    var state_width: usize = "state".len;
    for (rows) |row| {
        size_width = @max(size_width, row.size_text.len);
        age_width = @max(age_width, row.age.len);
        state_width = @max(state_width, row.state.label().len);
    }

    try out.writeByte('\n');
    try writeRight(out, palette, .bold, "size", size_width);
    try out.writeAll("  ");
    try writeRight(out, palette, .bold, "last used", age_width);
    try out.writeAll("  ");
    try writeLeft(out, palette, .bold, "state", state_width);
    try out.writeAll("  ");
    try palette.paint(out, .bold, "checkout");
    try out.writeByte('\n');
    for (rows) |row| {
        try writeRight(out, palette, .plain, row.size_text, size_width);
        try out.writeAll("  ");
        try writeRight(out, palette, .plain, row.age, age_width);
        try out.writeAll("  ");
        try writeLeft(out, palette, row.state.style(), row.state.label(), state_width);
        try out.writeAll("  ");
        try out.writeAll(row.checkout);
        try out.writeByte('\n');
    }
}

fn measureStatusSize(alloc: Allocator, io: Io, path: []const u8) tree.StatusSize {
    return tree.statusSize(alloc, io, path) catch .{ .bytes = 0, .complete = false };
}

fn statusRowLessThan(_: void, a: StatusRow, b: StatusRow) bool {
    const order = mem.order(u8, a.checkout, b.checkout);
    if (order != .eq) return order == .lt;
    return mem.order(u8, a.key, b.key) == .lt;
}

fn pastIdle(now_ns: i64, last_used_ns: i64, idle_days: u32) bool {
    if (idle_days == 0 or last_used_ns <= 0 or now_ns < last_used_ns) return false;
    const idle_ns: i128 = @as(i128, idle_days) * 86400 * 1_000_000_000;
    const delta: i128 = @as(i128, now_ns) - @as(i128, last_used_ns);
    return delta > idle_ns;
}

fn allocSize(alloc: Allocator, bytes: u64) ![]const u8 {
    var buf: [32]u8 = undefined;
    const text = try formatSize(&buf, bytes);
    return alloc.dupe(u8, text);
}

fn allocAge(alloc: Allocator, now_ns: i64, then_ns: i64) ![]const u8 {
    if (then_ns <= 0) return alloc.dupe(u8, "-");
    var buf: [32]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try units.writeAge(&writer, now_ns, then_ns);
    return alloc.dupe(u8, writer.buffered());
}

fn writeSpaces(writer: *Io.Writer, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) try writer.writeByte(' ');
}

fn writeRight(
    writer: *Io.Writer,
    palette: term.Palette,
    style: term.Style,
    text: []const u8,
    width: usize,
) !void {
    try writeSpaces(writer, width -| text.len);
    try palette.paint(writer, style, text);
}

fn writeLeft(
    writer: *Io.Writer,
    palette: term.Palette,
    style: term.Style,
    text: []const u8,
    width: usize,
) !void {
    try palette.paint(writer, style, text);
    try writeSpaces(writer, width -| text.len);
}

fn writeSpaceSummary(
    ctx: Context,
    store: *const Store,
    out: *Io.Writer,
    global_max_size: u64,
) !void {
    const alloc = ctx.alloc;
    const p = try global.paths(alloc, store);
    const shared_o = measureStatusSize(alloc, ctx.io, p.shared_o);
    const shared_p = measureStatusSize(alloc, ctx.io, p.shared_p);
    const shared_bytes = shared_o.bytes +| shared_p.bytes;
    const shared_complete = shared_o.complete and shared_p.complete;
    const tools = measureStatusSize(alloc, ctx.io, p.tools);
    const runs = measureStatusSize(alloc, ctx.io, p.runs);
    const trash_path = try Io.Dir.path.join(alloc, &.{ p.root, ".trash" });
    const trash_present = tree.exists(ctx.io, trash_path);
    const trash = measureStatusSize(alloc, ctx.io, trash_path);
    const store_dir = try store.storeDir(alloc);
    const store_bytes = measureStatusSize(alloc, ctx.io, store_dir);
    const global_incomplete = !shared_complete or !tools.complete or !runs.complete or
        (trash_present and !trash.complete);

    var shared_buf: [32]u8 = undefined;
    var tools_buf: [32]u8 = undefined;
    var runs_buf: [32]u8 = undefined;
    var store_buf: [32]u8 = undefined;
    try ctx.palette.paint(out, .bold, "global apparent:");
    try out.print(" shared {s}, tools {s}, runs {s}", .{
        try formatSize(&shared_buf, shared_bytes),
        try formatSize(&tools_buf, tools.bytes),
        try formatSize(&runs_buf, runs.bytes),
    });
    if (trash_present) {
        var trash_buf: [32]u8 = undefined;
        try out.print(", trash {s}", .{try formatSize(&trash_buf, trash.bytes)});
    }
    if (global_incomplete) try out.writeAll(" (incomplete)");
    try out.writeByte('\n');
    if (global_max_size > 0) {
        var used_buf: [32]u8 = undefined;
        const used_text = try formatSize(&used_buf, shared_o.bytes +| tools.bytes);
        var budget_buf: [32]u8 = undefined;
        const budget_text = try formatSize(&budget_buf, global_max_size);
        try ctx.palette.paint(out, .bold, "global:");
        try out.print(" {s} of {s} apparent{s}\n", .{
            used_text,
            budget_text,
            if (!shared_o.complete or !tools.complete) " (incomplete)" else "",
        });
    }
    try ctx.palette.paint(out, .bold, "store apparent:");
    try out.print(" {s}{s}\n", .{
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
            try printHint(stderr, "setup", "usage");
            return 1;
        },
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(setup_help);
                return 0;
            }
            try stderr.print("shed setup: unknown option '{f}'\n", .{opt});
            try printHint(stderr, "setup", "usage");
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
        return 1;
    };
    try stdout.print("linked {s} -> {s}\n", .{ link_path, self_exe });
    try stdout.writeAll("\nPut that directory first on PATH, for example in ~/.zshrc:\n");
    try stdout.print("  export PATH=\"{s}:$PATH\"\n", .{bin});
    try stdout.writeAll("\nThen run zig as usual. `shed zig ...` works without PATH.\n");
    return 0;
}

test "help prints usage and succeeds" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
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
    try testing.expect(mem.find(
        u8,
        out_writer.buffered(),
        "Run `shed help <command>`",
    ) != null);
}

test "command help is specific to the command" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(alloc);

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{ "gc", "--help" }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectStringStartsWith(out_writer.buffered(), "Usage: shed gc [options]");
    try testing.expect(mem.find(u8, out_writer.buffered(), "--global-max-size") != null);
    try testing.expect(mem.find(u8, out_writer.buffered(), "Options for dedupe") == null);
}

test "help status prints status help" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(alloc);

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{ "help", "status" }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectStringStartsWith(out_writer.buffered(), "Usage: shed status");
    try testing.expect(mem.find(u8, out_writer.buffered(), "idle") != null);
}

test "unknown command fails" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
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
    try testing.expect(mem.find(
        u8,
        err_writer.buffered(),
        "Run 'shed help' for commands.",
    ) != null);
}

test "gc errors quote the option and point at gc help" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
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
    }, "shed", &.{ "gc", "--bogus" }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 1), code);
    try testing.expectStringStartsWith(
        err_writer.buffered(),
        "shed gc: unknown option '--bogus'\n",
    );
    try testing.expect(mem.find(
        u8,
        err_writer.buffered(),
        "Run 'shed gc --help' for options.",
    ) != null);

    var err_buf2: [4096]u8 = undefined;
    var err_writer2: Io.Writer = .fixed(&err_buf2);
    const bad = try runCli(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{ "gc", "--idle-days", "nope" }, &out_writer, &err_writer2);
    try testing.expectEqual(@as(u8, 1), bad);
    try testing.expectStringStartsWith(
        err_writer2.buffered(),
        "shed gc: invalid --idle-days 'nope': expected a whole number of days\n",
    );
}

test "gc --dry-run reports a gone checkout" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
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
    try testing.expect(mem.find(
        u8,
        out_writer.buffered(),
        "apparent of 20 GiB budget\n",
    ) != null);
    try testing.expect(mem.find(
        u8,
        out_writer.buffered(),
        "global budget:",
    ) == null);
    try testing.expect(mem.find(u8, out_writer.buffered(), "global: ") == null);
    try testing.expect(tree.exists(io, try store.entryDir(alloc, key)));
}

test "status lists managed caches and apparent layer bytes" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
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
    try testing.expectStringStartsWith(
        out_writer.buffered(),
        "worktrees: 0 caches, 0 B used of 20 GiB budget; idle after 14d\n",
    );
    try testing.expect(mem.find(
        u8,
        out_writer.buffered(),
        "global apparent: shared 7 B, tools 5 B, runs 6 B\n",
    ) != null);
    try testing.expect(mem.find(u8, out_writer.buffered(), "global: ") == null);
    try testing.expect(mem.find(
        u8,
        out_writer.buffered(),
        "store apparent: 8 B\n",
    ) != null);
    try testing.expect(mem.find(u8, out_writer.buffered(), "root: ") != null);
    try testing.expect(mem.find(u8, out_writer.buffered(), store_root) != null);
    try testing.expect(mem.find(u8, out_writer.buffered(), "no managed caches") != null);

    const trash_dir = try Io.Dir.path.join(alloc, &.{ p.root, ".trash" });
    try writeTestFile(alloc, io, trash_dir, "leftover", "ab");
    try env.put("SHED_GLOBAL_MAX_SIZE", "1G");
    var budget_buf: [4096]u8 = undefined;
    var budget_writer: Io.Writer = .fixed(&budget_buf);
    const budget_code = try runCli(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = root,
        .self_exe = null,
    }, "shed", &.{"status"}, &budget_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), budget_code);
    try testing.expect(mem.find(
        u8,
        budget_writer.buffered(),
        "global apparent: shared 7 B, tools 5 B, runs 6 B, trash 2 B\n",
    ) != null);
    try testing.expect(mem.find(
        u8,
        budget_writer.buffered(),
        "global: 8 B of 1 GiB apparent\n",
    ) != null);
}

test "status reports unreadable global layers incomplete" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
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
    try writeTestFile(alloc, io, p.runs, "run/f", "123456");
    const nested = try Io.Dir.path.join(alloc, &.{ p.runs, "run", "work", "work" });
    try Io.Dir.cwd().createDirPath(io, nested);
    try Io.Dir.cwd().setFilePermissions(io, nested, .fromMode(0o000), .{});
    defer Io.Dir.cwd().setFilePermissions(io, nested, .fromMode(0o700), .{}) catch {};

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
    try testing.expectEqualStrings("", err_writer.buffered());
    try testing.expect(mem.find(
        u8,
        out_writer.buffered(),
        "global apparent: shared 0 B, tools 0 B, runs 6 B (incomplete)\n",
    ) != null);
    try testing.expect(mem.find(u8, out_writer.buffered(), "root: ") != null);
}

test "status puts state before checkout and distinguishes idle from in use" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    const now_ns = wrap.wallNs(io);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    var env: EnvironMap = .init(alloc);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");
    try env.put("SHED_MAX_SIZE", "1G");
    try env.put("SHED_IDLE_DAYS", "14");

    var store: Store = .init(alloc, io, store_root);
    try store.ensure();

    const live = try Io.Dir.path.join(alloc, &.{ root, "live" });
    const idle = try Io.Dir.path.join(alloc, &.{ root, "idle" });
    const gone = try Io.Dir.path.join(alloc, &.{ root, "gone" });
    const busy = try Io.Dir.path.join(alloc, &.{ root, "busy" });
    try Io.Dir.cwd().createDirPath(io, live);
    try Io.Dir.cwd().createDirPath(io, idle);
    try Io.Dir.cwd().createDirPath(io, busy);

    const live_key = try Store.keyFor(alloc, live);
    const idle_key = try Store.keyFor(alloc, idle);
    const gone_key = try Store.keyFor(alloc, gone);
    const busy_key = try Store.keyFor(alloc, busy);
    const no_record_key = try Store.keyFor(alloc, "/work/no-record");

    var lease = try store.acquireSharedLease(live_key);
    lease.release();
    try store.writeRecord(live_key, .{
        .checkout = live,
        .created_ns = 1,
        .last_used_ns = now_ns,
    });
    lease = try store.acquireSharedLease(idle_key);
    lease.release();
    try store.writeRecord(idle_key, .{
        .checkout = idle,
        .created_ns = 1,
        .last_used_ns = now_ns - 20 * 86400 * 1_000_000_000,
    });
    lease = try store.acquireSharedLease(gone_key);
    lease.release();
    try store.writeRecord(gone_key, .{
        .checkout = gone,
        .created_ns = 1,
        .last_used_ns = now_ns,
    });
    var busy_lease = try store.acquireSharedLease(busy_key);
    defer busy_lease.release();
    try store.writeRecord(busy_key, .{
        .checkout = busy,
        .created_ns = 1,
        .last_used_ns = now_ns,
    });
    var no_record_lease = try store.acquireSharedLease(no_record_key);
    no_record_lease.release();

    var out_buf: [8192]u8 = undefined;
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
    const rendered = out_writer.buffered();
    try testing.expectStringStartsWith(
        rendered,
        "worktrees: 5 caches,",
    );
    try testing.expect(mem.find(u8, rendered, "of 1 GiB budget; idle after 14d\n") != null);
    const header_pos = mem.find(u8, rendered, "      size  last used  state") orelse
        return error.TestUnexpectedResult;
    try testing.expect(mem.find(u8, rendered[header_pos..], "checkout") != null);
    try testing.expect(mem.find(u8, rendered, "  live       ") != null);
    try testing.expect(mem.find(u8, rendered, "  idle       ") != null);
    try testing.expect(mem.find(u8, rendered, "  in use     ") != null);
    try testing.expect(mem.find(u8, rendered, "  gone       ") != null);
    try testing.expect(mem.find(u8, rendered, "  no record  ") != null);
    try testing.expect(mem.find(u8, rendered, live) != null);
    try testing.expect(mem.find(u8, rendered, idle) != null);
    try testing.expect(mem.find(u8, rendered, busy) != null);
    try testing.expect(mem.find(u8, rendered, "\x1b[") == null);

    var tty_buf: [8192]u8 = undefined;
    var tty_writer: Io.Writer = .fixed(&tty_buf);
    var tty_err_buf: [1024]u8 = undefined;
    var tty_err_writer: Io.Writer = .fixed(&tty_err_buf);
    const tty_code = try runCli(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = root,
        .self_exe = null,
        .palette = .{ .enabled = true },
    }, "shed", &.{"status"}, &tty_writer, &tty_err_writer);
    try testing.expectEqual(@as(u8, 0), tty_code);
    try testing.expect(mem.find(u8, tty_writer.buffered(), "\x1b[1m") != null);
    try testing.expect(mem.find(u8, tty_writer.buffered(), "\x1b[") != null);
}

test "global result lines report aggregate state and reason" {
    var buf: [512]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try writeGlobalResult(&writer, 0, .{ .state = .disabled }, false);
    try testing.expectEqual(@as(usize, 0), writer.buffered().len);

    var kept_buf: [512]u8 = undefined;
    var kept: Io.Writer = .fixed(&kept_buf);
    try writeGlobalResult(&kept, 40 * 1024 * 1024 * 1024, .{
        .state = .kept,
        .bytes = 31 * 1024 * 1024 * 1024,
    }, false);
    try testing.expectEqualStrings("global: 31 GiB of 40 GiB apparent\n", kept.buffered());

    var busy_buf: [512]u8 = undefined;
    var busy: Io.Writer = .fixed(&busy_buf);
    try writeGlobalResult(&busy, 40 * 1024 * 1024 * 1024, .{
        .state = .busy,
        .bytes = 74 * 1024 * 1024 * 1024,
        .reason = "a build is running",
    }, true);
    try testing.expectEqualStrings(
        "global: 74 GiB of 40 GiB apparent, not collected: a build is running\n",
        busy.buffered(),
    );

    var unmeasured_buf: [512]u8 = undefined;
    var unmeasured: Io.Writer = .fixed(&unmeasured_buf);
    try writeGlobalResult(&unmeasured, 40 * 1024 * 1024 * 1024, .{
        .state = .busy,
        .bytes = 0,
        .reason = "a build is running",
    }, true);
    try testing.expectEqualStrings(
        "global: not collected: a build is running\n",
        unmeasured.buffered(),
    );

    var reset_buf: [512]u8 = undefined;
    var reset: Io.Writer = .fixed(&reset_buf);
    try writeGlobalResult(&reset, 40 * 1024 * 1024 * 1024, .{
        .state = .would_reset,
        .bytes = 74 * 1024 * 1024 * 1024,
        .trash_entries = 2,
        .trash_bytes = 1024,
    }, true);
    try testing.expectEqualStrings(
        "global: would reset outputs and tool layers, 74 GiB of 40 GiB apparent\n" ++
            "global trash: would remove 2 entries, 1 KiB apparent\n",
        reset.buffered(),
    );
}

test "gc exit code is nonzero only when global collection failed" {
    try testing.expectEqual(@as(u8, 0), gcExitCode(.{ .state = .disabled }));
    try testing.expectEqual(@as(u8, 0), gcExitCode(.{ .state = .kept }));
    try testing.expectEqual(@as(u8, 0), gcExitCode(.{ .state = .busy }));
    try testing.expectEqual(@as(u8, 1), gcExitCode(.{ .state = .failed }));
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
