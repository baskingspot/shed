//! shed: keep Zig's local build caches per checkout and its dependency pins
//! current.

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
const deps = @import("deps.zig");
const gc = @import("gc.zig");
const global = @import("global.zig");
const manifest = @import("Manifest.zig");
const pins = @import("pins.zig");
const Spinner = @import("Spinner.zig");
const Store = @import("Store.zig");
const tree = @import("tree.zig");
const units = @import("units.zig");
const wrap = @import("wrap.zig");

const log = std.log.scoped(.shed);

pub const version_text = build_options.version;

const Command = enum {
    zig,
    gc,
    rm,
    dedupe,
    status,
    outdated,
    update,
    setup,
    version,
    help,
};

const help_text =
    \\shed - manage Zig's build caches and dependency pins
    \\
    \\Usage:
    \\  shed <command> [options]
    \\
    \\Commands:
    \\  zig <args...>      Run zig with a managed per-checkout local cache
    \\  status             Show the cache root, layers, and managed checkouts
    \\  gc [options]       Remove caches whose checkout is gone, idle, or over budget
    \\  rm <checkout>...   Remove checkout caches now
    \\  dedupe [options]   Hardlink identical outputs across caches
    \\  outdated [options] Check direct build.zig.zon pins for newer releases
    \\  update [dep...]    Update direct build.zig.zon pins and rewrite the file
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
    \\  SHED_CONFIG            Vanity URL mapping file (see `shed help outdated`)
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
    \\Usage: shed status [options]
    \\
    \\Show worktree cache usage against the budget, apparent global layer,
    \\trash, and store sizes, the cache root, and one row per managed checkout
    \\cache. When SHED_GLOBAL_MAX_SIZE is set, also show global output and
    \\tool-layer use against that budget. States are live, idle (past the idle window),
    \\in use (a build holds its lease), gone (the checkout is missing), and no
    \\record. Rows sort by checkout path by default.
    \\
    \\Options:
    \\  -S          Sort by size, largest first
    \\  -t          Sort by last use, newest first
    \\  -r          Reverse the sort order
    \\  -h, --help  Show this help
    \\
;

const rm_help =
    \\Usage: shed rm <checkout>... [options]
    \\
    \\Remove the managed caches for one or more checkouts now, without waiting
    \\for the idle window or the size budget. Each checkout is the canonical path
    \\of its build root. A cache with a live build is not removed. Each cache is
    \\renamed into trash under its lease, then unreferenced store blobs are
    \\pruned. Shell glob expansion works as with rm.
    \\
    \\Options:
    \\  -n, --dry-run  Report what would be removed
    \\  -h, --help     Show this help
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

const outdated_help =
    \\Usage: shed outdated [options]
    \\
    \\Check every direct dependency in build.zig.zon against its upstream
    \\release tags. A tag pin reports a newer release. A commit pin is frozen.
    \\A branch pin is floating and is checked by `shed update`. A path
    \\dependency and a URL with no known upstream are reported and left alone.
    \\
    \\Options:
    \\      --check   Exit 1 when a newer release exists or a lookup fails
    \\  -h, --help    Show this help
    \\
    \\Vanity URL mappings come from $SHED_CONFIG, else
    \\$XDG_CONFIG_HOME/shed/config.zon, else ~/.config/shed/config.zon. Each
    \\.vanity entry has .url and .git templates with {name}, {repo}, and
    \\{version}. baskingspot.dev and GitHub tag archives are built in.
    \\
;

const update_help =
    \\Usage: shed update [dep[@ref]...] [options]
    \\
    \\Move direct dependencies to newer pins and write build.zig.zon. With no
    \\arguments, update every eligible direct dependency. A named dependency
    \\may name a tag, a branch, or a commit after @. Tag pins move to the
    \\newest compatible release; --latest crosses a major version. Commit
    \\pins stay frozen unless named with a ref. Branch pins
    \\re-fetch the same ref and update the hash. Path and unknown dependencies
    \\are skipped.
    \\
    \\Options:
    \\  -n, --dry-run  Report the plan without writing build.zig.zon
    \\      --latest   Allow a tag to move to the newest release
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
    arena: Allocator,
    env: *const EnvironMap,
    cwd: []const u8,
    self_exe: ?[]const u8,
    zig_exe: ?[]const u8 = null,
    palette: term.Palette = .init,
};

pub fn main(init: process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    const raw = try init.minimal.args.toSlice(arena);
    const argv = try arena.alloc([]const u8, raw.len);
    for (raw, 0..) |token, i| argv[i] = token;

    // stdx.stdio owns the buffered stdout and stderr streams; both must be
    // flushed before the process exits. The streams take no Io value and
    // latch write errors, so callers never thread one.
    const stdout = stdio.out.writer();
    const stderr = stdio.err.writer();
    defer stdio.flush();

    if (argv.len == 0) {
        try stdout.writeAll(help_text);
        return 0;
    }

    const cwd = process.currentPathAlloc(io, arena) catch ".";
    const self_exe = process.executablePathAlloc(io, arena) catch null;
    const palette: term.Palette = .detect(.auto, io, .stdout(), init.environ_map);

    const ctx: Context = .{
        .io = io,
        .arena = arena,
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
        try stdout.writeAll(help_text);
        return 0;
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
        .rm => runRm(ctx, rest, stdout, stderr),
        .dedupe => runDedupe(ctx, rest, stdout, stderr),
        .status => runStatus(ctx, rest, stdout, stderr),
        .outdated => runOutdated(ctx, rest, stdout, stderr),
        .update => runUpdate(ctx, rest, stdout, stderr),
        .setup => runSetup(ctx, rest, stdout, stderr),
        .version => runVersion(stdout),
        .help => runHelp(rest, stdout, stderr),
    };
}

fn runVersion(stdout: *Io.Writer) !u8 {
    try stdout.print("shed {s}\n", .{version_text});
    return 0;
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
        .rm => rm_help,
        .dedupe => dedupe_help,
        .status => status_help,
        .outdated => outdated_help,
        .update => update_help,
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
        .arena = ctx.arena,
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
    const root = try Store.defaultRoot(ctx.arena, ctx.env);
    const absolute = if (Io.Dir.path.isAbsolute(root))
        root
    else
        try Io.Dir.path.resolveAlloc(ctx.arena, &.{ ctx.cwd, root });
    return .init(ctx.arena, ctx.io, absolute);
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
    const sweep_lock = (try store.tryAcquireSweepLock(ctx.arena)) orelse {
        try stderr.writeAll("shed gc: another collection is already running; try again later\n");
        return 1;
    };
    defer store.unlockFile(sweep_lock);
    const now_ns = wrap.wallNs(ctx.io);
    const stats = blk: {
        var spinner: Spinner = try .init(ctx.arena, ctx.io, .stderr(), progressEnabled(ctx));
        defer spinner.finish();
        spinner.setLabel(if (opts.dry_run) "scanning caches" else "collecting caches");
        break :blk try gc.collect(&store, ctx.arena, opts, now_ns);
    };
    if (!opts.dry_run) {
        store.markSwept() catch |err| log.debug("sweep stamp was not written: {t}", .{err});
    }
    try writeGcReport(stdout, opts, stats);
    return gcExitCode(stats.global);
}

const RemoveTarget = struct {
    key: []const u8,
    checkout: []const u8,
};

fn runRm(ctx: Context, rest: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var targets: ArrayList([]const u8) = .empty;
    var dry_run = false;
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            try targets.append(ctx.arena, value);
        },
        .option => |opt| {
            if (opt.isSwitch("dry-run", 'n')) {
                dry_run = true;
            } else if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(rm_help);
                return 0;
            } else {
                try stderr.print("shed rm: unknown option '{f}'\n", .{opt});
                try printHint(stderr, "rm", "options");
                return 1;
            }
        },
    };

    if (targets.items.len == 0) {
        try stderr.writeAll("shed rm: missing checkout path\n");
        try printHint(stderr, "rm", "usage");
        return 1;
    }

    var store = try storeFor(ctx);
    try store.ensure();
    const sweep_lock = (try store.tryAcquireSweepLock(ctx.arena)) orelse {
        try stderr.writeAll("shed rm: another collection is already running; try again later\n");
        return 1;
    };
    defer store.unlockFile(sweep_lock);

    var failed = false;
    for (targets.items) |wanted| {
        const found = (try findRemoveTarget(ctx, &store, wanted)) orelse {
            try stderr.print("shed rm: no managed cache for '{s}'\n", .{wanted});
            failed = true;
            continue;
        };
        const result = try gc.removeOne(&store, ctx.arena, found.key, dry_run);
        switch (result.outcome) {
            .missing => {
                try stderr.print("shed rm: no managed cache for '{s}'\n", .{found.checkout});
                failed = true;
            },
            .busy => {
                try stderr.print("shed rm: {s} is in use by a running build\n", .{found.checkout});
                failed = true;
            },
            .removed, .would_remove => {
                var size_buf: [32]u8 = undefined;
                var size_writer: Io.Writer = .fixed(&size_buf);
                try formatSize(&size_writer, result.bytes);
                try stdout.print("{s: <12} {s: >10}  {s}\n", .{
                    if (dry_run) "would remove" else "removed",
                    size_writer.buffered(),
                    found.checkout,
                });
                try writeStorePruneCounts(stdout, dry_run, result.store_files, result.store_bytes);
            },
        }
    }
    return if (failed) 1 else 0;
}

fn findRemoveTarget(ctx: Context, store: *Store, input: []const u8) !?RemoveTarget {
    const raw = if (Io.Dir.path.isAbsolute(input))
        try Io.Dir.path.resolveAlloc(ctx.arena, &.{input})
    else
        try Io.Dir.path.resolveAlloc(ctx.arena, &.{ ctx.cwd, input });
    const canonical = Io.Dir.cwd().realPathFileAlloc(ctx.io, raw, ctx.arena) catch raw;
    const key = try Store.keyFor(ctx.arena, canonical);
    const entry = try store.entryDir(ctx.arena, key);
    if (tree.exists(ctx.io, entry)) {
        const checkout = if (store.readRecord(ctx.arena, key)) |rec| rec.checkout else canonical;
        return .{ .key = key, .checkout = checkout };
    }
    const keys = try store.listKeys(ctx.arena);
    for (keys) |candidate| {
        const rec = store.readRecord(ctx.arena, candidate) orelse continue;
        if (mem.eql(u8, rec.checkout, input) or
            mem.eql(u8, rec.checkout, raw) or
            mem.eql(u8, rec.checkout, canonical))
        {
            return .{ .key = candidate, .checkout = rec.checkout };
        }
    }
    return null;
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
    var size_buf: [32]u8 = undefined;
    var size_writer: Io.Writer = .fixed(&size_buf);
    for (stats.removals) |removal| {
        try writeCandidate(
            out,
            &size_writer,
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
    try out.print("stale runs: {s} {d} run{s}, ", .{
        if (dry_run) "would remove" else "removed",
        stats.stale_runs,
        if (stats.stale_runs == 1) "" else "s",
    });
    try formatSize(out, stats.stale_run_bytes);
    try out.writeAll(" apparent\n");
}

fn writeTrashResult(out: *Io.Writer, dry_run: bool, stats: gc.Stats) !void {
    if (stats.trash_entries == 0) return;
    try out.print("trash: {s} {d} entr{s}, ", .{
        if (dry_run) "would remove" else "removed",
        stats.trash_entries,
        if (stats.trash_entries == 1) "y" else "ies",
    });
    try formatSize(out, stats.trash_bytes);
    try out.writeAll(" apparent\n");
}

fn writeWorktreeResult(out: *Io.Writer, opts: gc.Options, stats: gc.Stats) !void {
    const verb = if (opts.dry_run) "would remove" else "removed";
    if (stats.removals.len == 0) {
        try out.print("worktrees: nothing to collect, {d} cache{s}, ", .{
            stats.remaining_count,
            if (stats.remaining_count == 1) "" else "s",
        });
        try formatSize(out, stats.remaining_bytes);
        try out.writeAll(" apparent");
    } else {
        try out.print("worktrees: {s} {d} cache{s}, ", .{
            verb,
            stats.removals.len,
            if (stats.removals.len == 1) "" else "s",
        });
        try formatSize(out, stats.removed_bytes);
        try out.writeAll(" apparent; kept ");
        try out.print("{d} cache{s}, ", .{
            stats.remaining_count,
            if (stats.remaining_count == 1) "" else "s",
        });
        try formatSize(out, stats.remaining_bytes);
        try out.writeAll(" apparent");
    }
    if (opts.max_size > 0) {
        try out.writeAll(" of ");
        try formatSize(out, opts.max_size);
        try out.writeAll(" budget");
    } else {
        try out.writeAll("; budget disabled");
    }
    try out.writeByte('\n');
}

fn writeStorePruneResult(out: *Io.Writer, dry_run: bool, stats: gc.Stats) !void {
    try writeStorePruneCounts(out, dry_run, stats.store_files, stats.store_bytes);
}

fn writeStorePruneCounts(out: *Io.Writer, dry_run: bool, files: u64, bytes: u64) !void {
    if (files == 0) return;
    try out.print("{s} {d} unreferenced store blob{s}, ", .{
        if (dry_run) "would prune" else "pruned",
        files,
        if (files == 1) "" else "s",
    });
    try formatSize(out, bytes);
    try out.writeByte('\n');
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
    switch (global_stats.state) {
        .disabled => {},
        .kept => {
            try out.writeAll("global: ");
            try writeGlobalApparent(out, global_stats.bytes, budget);
            try out.writeByte('\n');
        },
        .would_reset => {
            try out.writeAll("global: would reset outputs and tool layers, ");
            try writeGlobalApparent(out, global_stats.bytes, budget);
            try out.writeByte('\n');
        },
        .reset => {
            try out.writeAll("global: reset outputs and tool layers, ");
            try writeGlobalApparent(out, global_stats.bytes, budget);
            try out.writeByte('\n');
        },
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
                try out.writeAll("global: ");
                try writeGlobalApparent(out, global_stats.bytes, budget);
                try out.print(", not collected: {s}\n", .{reason});
            }
        },
    }
    if (global_stats.trash_entries > 0) {
        try out.print("global trash: {s} {d} entr{s}, ", .{
            if (dry_run) "would remove" else "removed",
            global_stats.trash_entries,
            if (global_stats.trash_entries == 1) "y" else "ies",
        });
        try formatSize(out, global_stats.trash_bytes);
        try out.writeAll(" apparent\n");
    }
}

fn writeGlobalApparent(out: *Io.Writer, used: u64, budget: u64) !void {
    try formatSize(out, used);
    try out.writeAll(" of ");
    try formatSize(out, budget);
    try out.writeAll(" apparent");
}

fn writeCandidate(
    out: *Io.Writer,
    scratch: *Io.Writer,
    verb: []const u8,
    bytes: u64,
    target: []const u8,
    reason: []const u8,
) !void {
    scratch.end = 0;
    try formatSize(scratch, bytes);
    try out.print("{s: <12} {s: >10}  {s}  ({s})\n", .{
        verb,
        scratch.buffered(),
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
    const sweep_lock = (try store.tryAcquireSweepLock(ctx.arena)) orelse {
        try stderr.writeAll(
            "shed dedupe: another collection is already running; try again later\n",
        );
        return 1;
    };
    defer store.unlockFile(sweep_lock);
    const stats = blk: {
        var spinner: Spinner = try .init(ctx.arena, ctx.io, .stderr(), progressEnabled(ctx));
        defer spinner.finish();
        spinner.setLabel(if (opts.dry_run) "scanning outputs" else "deduplicating outputs");
        break :blk try dedupe.run(&store, ctx.arena, opts);
    };
    if (stats.groups_linked == 0) {
        try stdout.print("no duplicate outputs across {d} scanned file{s}\n", .{
            stats.files_scanned,
            if (stats.files_scanned == 1) "" else "s",
        });
    } else {
        try stdout.print("{s} {d} file{s} in {d} group{s}, ", .{
            if (opts.dry_run) "would link" else "linked",
            stats.files_linked,
            if (stats.files_linked == 1) "" else "s",
            stats.groups_linked,
            if (stats.groups_linked == 1) "" else "s",
        });
        try formatSize(stdout, stats.saved_bytes);
        try stdout.writeAll(" saved\n");
    }
    if (stats.busy > 0) {
        try stdout.print("skipped {d} cache{s} in use\n", .{
            stats.busy,
            if (stats.busy == 1) "" else "s",
        });
    }
    if (stats.store_files > 0) {
        try stdout.print("{s} {d} unreferenced store blob{s}, ", .{
            if (opts.dry_run) "would prune" else "pruned",
            stats.store_files,
            if (stats.store_files == 1) "" else "s",
        });
        try formatSize(stdout, stats.store_bytes);
        try stdout.writeByte('\n');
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
    size_bytes: u64,
    last_used_ns: i64,
    size_text: []const u8,
    age: []const u8,
    state: State,
};

const StatusSort = enum {
    size,
    last_used,
    path,
};

const StatusOrder = struct {
    mode: StatusSort = .path,
    reverse: bool = false,
};

fn runStatus(ctx: Context, rest: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var order: StatusOrder = .{};
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            try stderr.print("shed status: unexpected argument '{s}'\n", .{value});
            try printHint(stderr, "status", "usage");
            return 1;
        },
        .option => |opt| {
            if (opt.isShort('S')) {
                order.mode = .size;
            } else if (opt.isShort('t')) {
                order.mode = .last_used;
            } else if (opt.isShort('r')) {
                order.reverse = true;
            } else if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(status_help);
                return 0;
            } else {
                try stderr.print("shed status: unknown option '{f}'\n", .{opt});
                try printHint(stderr, "status", "usage");
                return 1;
            }
        },
    };

    const policy = wrap.policyFromEnv(ctx.env, stderr);
    var store = try storeFor(ctx);
    try store.ensure();
    const now_ns = wrap.wallNs(ctx.io);
    const measured = blk: {
        var spinner: Spinner = try .init(ctx.arena, ctx.io, .stderr(), progressEnabled(ctx));
        defer spinner.finish();
        spinner.setLabel("measuring caches");
        const snapshot = try collectStatus(ctx, &store, policy, now_ns, order);
        spinner.setLabel("measuring global cache");
        const space = try measureSpace(ctx, &store);
        break :blk .{ .snapshot = snapshot, .space = space };
    };
    const snapshot = measured.snapshot;
    const space = measured.space;

    try writeStatusSummary(ctx, stdout, policy, snapshot);
    try writeSpaceSummary(ctx, stdout, policy.global_max_size, space);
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
    order: StatusOrder,
) !StatusSnapshot {
    const keys = try store.listKeys(ctx.arena);
    var rows: ArrayList(StatusRow) = .empty;
    var row_buf: [32]u8 = undefined;
    var row_writer: Io.Writer = .fixed(&row_buf);
    var total: u64 = 0;
    var incomplete = false;
    const caches = try ctx.arena.alloc([]const u8, keys.len);
    for (keys, caches) |key, *cache| cache.* = try store.cacheDir(ctx.arena, key);
    const sizes = try tree.statusSizes(ctx.arena, ctx.io, caches);
    for (keys, sizes) |key, measured| {
        const rec = store.readRecord(ctx.arena, key);
        if (!measured.complete) incomplete = true;
        total +|= measured.bytes;

        var busy = true;
        if (try store.tryAcquireExclusiveLease(ctx.arena, key)) |lease| {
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
        try rows.append(ctx.arena, .{
            .key = key,
            .checkout = if (rec) |r| r.checkout else key,
            .size_bytes = measured.bytes,
            .last_used_ns = last_used,
            .size_text = try allocSize(ctx.arena, &row_writer, measured.bytes),
            .age = try allocAge(ctx.arena, &row_writer, now_ns, last_used),
            .state = state,
        });
    }
    mem.sort(StatusRow, rows.items, order, statusRowLessThan);
    return .{ .rows = rows.items, .total = total, .incomplete = incomplete };
}

fn writeStatusSummary(
    ctx: Context,
    out: *Io.Writer,
    policy: wrap.Policy,
    snapshot: StatusSnapshot,
) !void {
    try ctx.palette.paint(out, .bold, "worktrees:");
    try out.print(" {d} cache{s}, ", .{
        snapshot.rows.len,
        if (snapshot.rows.len == 1) "" else "s",
    });
    try formatSize(out, snapshot.total);
    try out.writeAll(" used");
    if (policy.max_size > 0) {
        try out.writeAll(" of ");
        try formatSize(out, policy.max_size);
        try out.writeAll(" budget");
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

fn measureStatusSize(arena: Allocator, io: Io, path: []const u8) tree.StatusSize {
    return tree.statusSize(arena, io, path) catch .{ .bytes = 0, .complete = false };
}

fn statusRowLessThan(order: StatusOrder, a: StatusRow, b: StatusRow) bool {
    const cmp: std.math.Order = switch (order.mode) {
        .size => std.math.order(a.size_bytes, b.size_bytes),
        .last_used => std.math.order(a.last_used_ns, b.last_used_ns),
        .path => mem.order(u8, a.checkout, b.checkout),
    };
    if (cmp != .eq) {
        const descending = switch (order.mode) {
            .size, .last_used => !order.reverse,
            .path => order.reverse,
        };
        return if (descending) cmp == .gt else cmp == .lt;
    }
    const path_order = mem.order(u8, a.checkout, b.checkout);
    if (path_order != .eq) return path_order == .lt;
    return mem.order(u8, a.key, b.key) == .lt;
}

fn pastIdle(now_ns: i64, last_used_ns: i64, idle_days: u32) bool {
    if (idle_days == 0 or last_used_ns <= 0 or now_ns < last_used_ns) return false;
    const idle_ns: i128 = @as(i128, idle_days) * 86400 * 1_000_000_000;
    const delta: i128 = @as(i128, now_ns) - @as(i128, last_used_ns);
    return delta > idle_ns;
}

fn allocSize(arena: Allocator, scratch: *Io.Writer, bytes: u64) ![]const u8 {
    scratch.end = 0;
    try formatSize(scratch, bytes);
    return arena.dupe(u8, scratch.buffered());
}

fn allocAge(arena: Allocator, scratch: *Io.Writer, now_ns: i64, then_ns: i64) ![]const u8 {
    scratch.end = 0;
    if (then_ns <= 0) {
        try scratch.writeAll("-");
    } else {
        try units.writeAge(scratch, now_ns, then_ns);
    }
    return arena.dupe(u8, scratch.buffered());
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

const SpaceSnapshot = struct {
    shared_o: tree.StatusSize,
    shared_bytes: u64,
    shared_complete: bool,
    tools: tree.StatusSize,
    runs: tree.StatusSize,
    trash_present: bool,
    trash: tree.StatusSize,
    store: tree.StatusSize,
    global_incomplete: bool,
};

fn measureSpace(ctx: Context, store: *const Store) !SpaceSnapshot {
    const arena = ctx.arena;
    const p = try global.paths(arena, store);
    const shared_o = measureStatusSize(arena, ctx.io, p.shared_o);
    const shared_p = measureStatusSize(arena, ctx.io, p.shared_p);
    const tools = measureStatusSize(arena, ctx.io, p.tools);
    const runs = measureStatusSize(arena, ctx.io, p.runs);
    const trash_path = try Io.Dir.path.join(arena, &.{ p.root, ".trash" });
    const trash_present = tree.exists(ctx.io, trash_path);
    const trash = measureStatusSize(arena, ctx.io, trash_path);
    const store_dir = try store.storeDir(arena);
    const store_bytes = measureStatusSize(arena, ctx.io, store_dir);
    const shared_complete = shared_o.complete and shared_p.complete;
    return .{
        .shared_o = shared_o,
        .shared_bytes = shared_o.bytes +| shared_p.bytes,
        .shared_complete = shared_complete,
        .tools = tools,
        .runs = runs,
        .trash_present = trash_present,
        .trash = trash,
        .store = store_bytes,
        .global_incomplete = !shared_complete or !tools.complete or !runs.complete or
            (trash_present and !trash.complete),
    };
}

fn writeSpaceSummary(
    ctx: Context,
    out: *Io.Writer,
    global_max_size: u64,
    space: SpaceSnapshot,
) !void {
    try ctx.palette.paint(out, .bold, "global apparent:");
    try out.writeAll(" shared ");
    try formatSize(out, space.shared_bytes);
    try out.writeAll(", tools ");
    try formatSize(out, space.tools.bytes);
    try out.writeAll(", runs ");
    try formatSize(out, space.runs.bytes);
    if (space.trash_present) {
        try out.writeAll(", trash ");
        try formatSize(out, space.trash.bytes);
    }
    if (space.global_incomplete) try out.writeAll(" (incomplete)");
    try out.writeByte('\n');
    if (global_max_size > 0) {
        try ctx.palette.paint(out, .bold, "global:");
        try out.writeByte(' ');
        try writeGlobalApparent(out, space.shared_o.bytes +| space.tools.bytes, global_max_size);
        try out.print("{s}\n", .{
            if (!space.shared_o.complete or !space.tools.complete) " (incomplete)" else "",
        });
    }
    try ctx.palette.paint(out, .bold, "store apparent:");
    try out.writeByte(' ');
    try formatSize(out, space.store.bytes);
    try out.print("{s}\n", .{if (space.store.complete) "" else " (incomplete)"});
}

fn formatSize(out: *Io.Writer, bytes: u64) !void {
    try units.writeSize(out, bytes);
}

fn runOutdated(ctx: Context, rest: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var check = false;
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            try stderr.print("shed outdated: unexpected argument '{s}'\n", .{value});
            try printHint(stderr, "outdated", "options");
            return 1;
        },
        .option => |opt| {
            if (opt.isSwitch("check", null)) {
                check = true;
            } else if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(outdated_help);
                return 0;
            } else {
                try stderr.print("shed outdated: unknown option '{f}'\n", .{opt});
                try printHint(stderr, "outdated", "options");
                return 1;
            }
        },
    };

    const manifest_data = (try loadManifestFor(ctx, "outdated", stderr)) orelse return 1;
    const rules = (try loadRulesFor(ctx, "outdated", stderr)) orelse return 1;
    const backend = deps.processBackend("");
    const report = blk: {
        var spinner: Spinner = try .init(ctx.arena, ctx.io, .stderr(), progressEnabled(ctx));
        defer spinner.finish();
        const progress: deps.Progress = .{ .ctx = &spinner, .report_fn = reportSpinner };
        break :blk try deps.probe(
            ctx.arena,
            ctx.io,
            &backend,
            &manifest_data,
            rules,
            progress,
        );
    };
    if (report.rows.len == 0) {
        try stdout.writeAll("no dependencies in build.zig.zon\n");
        return 0;
    }
    try writeOutdatedTable(ctx, stdout, report.rows);
    for (report.rows) |row| {
        if (row.state == .failed) {
            if (row.message) |message| {
                try stderr.print("shed outdated: {s}: {s}\n", .{ row.key, message });
            }
        }
    }
    if (report.errors > 0) return 1;
    if (check and report.updates > 0) return 1;
    return 0;
}

fn writeOutdatedTable(ctx: Context, out: *Io.Writer, rows: []const deps.Row) !void {
    var name_width: usize = "name".len;
    var pin_width: usize = "pin".len;
    var current_width: usize = "current".len;
    var latest_width: usize = "latest".len;
    for (rows) |row| {
        name_width = @max(name_width, row.key.len);
        pin_width = @max(pin_width, row.kind.label().len);
        current_width = @max(current_width, row.current.len);
        latest_width = @max(latest_width, row.latest.len);
    }

    try writeLeft(out, ctx.palette, .bold, "name", name_width);
    try out.writeAll("  ");
    try writeLeft(out, ctx.palette, .bold, "pin", pin_width);
    try out.writeAll("  ");
    try writeLeft(out, ctx.palette, .bold, "current", current_width);
    try out.writeAll("  ");
    try writeLeft(out, ctx.palette, .bold, "latest", latest_width);
    try out.writeAll("  ");
    try ctx.palette.paint(out, .bold, "status");
    try out.writeByte('\n');

    for (rows) |row| {
        try writeLeft(out, ctx.palette, .plain, row.key, name_width);
        try out.writeAll("  ");
        try writeLeft(out, ctx.palette, .plain, row.kind.label(), pin_width);
        try out.writeAll("  ");
        try writeLeft(out, ctx.palette, .plain, row.current, current_width);
        try out.writeAll("  ");
        try writeLeft(out, ctx.palette, .plain, row.latest, latest_width);
        try out.writeAll("  ");
        try ctx.palette.paint(out, rowStateStyle(row.state), row.state.label());
        try out.writeByte('\n');
    }
}

fn rowStateStyle(state: deps.RowState) term.Style {
    return switch (state) {
        .current => .plain,
        .update => .green,
        .newer => .yellow,
        .failed => .red,
        .frozen, .floating, .pinned, .path, .unknown => .dim,
    };
}

fn runUpdate(ctx: Context, rest: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var dry_run = false;
    var latest = false;
    var requests: ArrayList(deps.Request) = .empty;
    var cursor: cli.Args = .fromSlice(rest);
    while (cursor.next()) |tok| switch (tok) {
        .positional => |value| {
            const request = deps.parseRequest(value) catch {
                try stderr.print(
                    "shed update: invalid dependency '{s}'; use dep or dep@ref\n",
                    .{value},
                );
                try printHint(stderr, "update", "options");
                return 1;
            };
            try requests.append(ctx.arena, request);
        },
        .option => |opt| {
            if (opt.isSwitch("dry-run", 'n')) {
                dry_run = true;
            } else if (opt.isSwitch("latest", null)) {
                latest = true;
            } else if (opt.isSwitch("help", 'h')) {
                try stdout.writeAll(update_help);
                return 0;
            } else {
                try stderr.print("shed update: unknown option '{f}'\n", .{opt});
                try printHint(stderr, "update", "options");
                return 1;
            }
        },
    };

    const manifest_data = (try loadManifestFor(ctx, "update", stderr)) orelse return 1;
    for (requests.items, 0..) |request, i| {
        if (deps.findDep(&manifest_data, request.key) == null) {
            try stderr.print(
                "shed update: no dependency named '{s}' in {s}\n",
                .{ request.key, manifest_data.path },
            );
            return 1;
        }
        for (requests.items[0..i]) |previous| {
            if (mem.eql(u8, previous.key, request.key)) {
                try stderr.print("shed update: dependency '{s}' is named twice\n", .{request.key});
                return 1;
            }
        }
    }
    const rules = (try loadRulesFor(ctx, "update", stderr)) orelse return 1;
    const zig = wrap.resolveZig(
        ctx.arena,
        ctx.io,
        ctx.env,
        ctx.cwd,
        ctx.self_exe,
        ctx.zig_exe,
    ) catch |err| switch (err) {
        error.ZigNotFound => {
            try stderr.writeAll("shed update: cannot find zig; set SHED_ZIG or put zig on PATH\n");
            return 1;
        },
        else => return err,
    };
    const backend = deps.processBackend(zig);
    const project_dir = Io.Dir.path.dirname(manifest_data.path) orelse ctx.cwd;
    const result = blk: {
        var spinner: Spinner = try .init(ctx.arena, ctx.io, .stderr(), progressEnabled(ctx));
        defer spinner.finish();
        const progress: deps.Progress = .{ .ctx = &spinner, .report_fn = reportSpinner };
        break :blk try deps.plan(
            ctx.arena,
            ctx.io,
            &backend,
            &manifest_data,
            rules,
            progress,
            requests.items,
            project_dir,
            .{ .latest = latest },
        );
    };

    if (!dry_run and result.changes.len > 0) {
        var edits: ArrayList(manifest.Change) = .empty;
        for (result.changes) |change| {
            try edits.append(ctx.arena, .{
                .dep_index = change.dep_index,
                .url = change.new_url,
                .hash = change.new_hash,
            });
        }
        const rendered = try manifest_data.render(ctx.arena, edits.items);
        try Io.Dir.cwd().writeFile(ctx.io, .{
            .sub_path = manifest_data.path,
            .data = rendered,
        });
    }

    try writeUpdateReport(stdout, stderr, requests.items.len > 0, dry_run, result);
    return if (result.errors > 0) 1 else 0;
}

fn writeUpdateReport(
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    named: bool,
    dry_run: bool,
    result: deps.Plan,
) !void {
    const verb = if (dry_run) "would update" else "updated";
    for (result.changes) |change| {
        if (change.old_url != null and mem.eql(u8, change.old_url.?, change.new_url)) {
            try stdout.print(
                "{s} {s} {s} (hash changed)\n",
                .{ verb, change.key, change.new_label },
            );
        } else {
            try stdout.print(
                "{s} {s} {s} -> {s}\n",
                .{ verb, change.key, change.old_label, change.new_label },
            );
        }
    }

    var noted = false;
    for (result.notes) |note| switch (note.outcome) {
        .current => if (named) {
            try stdout.print("{s} {s}\n", .{ note.key, note.reason });
        },
        .failed => {
            noted = true;
            try stderr.print("shed update: {s}: {s}\n", .{ note.key, note.reason });
        },
        else => {
            noted = true;
            try stdout.print("{s}: {s}\n", .{ note.key, note.reason });
        },
    };
    if (result.changes.len == 0 and !named and !noted) {
        try stdout.writeAll("all dependencies are up to date\n");
    }
}

fn progressEnabled(ctx: Context) bool {
    const tty = Io.File.stderr().isTty(ctx.io) catch return false;
    if (!tty) return false;
    if (ctx.env.get("TERM")) |term_name| {
        if (mem.eql(u8, term_name, "dumb")) return false;
    }
    return true;
}

fn reportSpinner(raw: ?*anyopaque, label: []const u8) void {
    const spinner: *Spinner = @ptrCast(@alignCast(raw.?));
    spinner.setLabel(label);
}

fn loadManifestFor(ctx: Context, command: []const u8, stderr: *Io.Writer) !?manifest.Manifest {
    const root = manifest.findRoot(ctx.arena, ctx.io, ctx.cwd) catch |err| switch (err) {
        error.ManifestNotFound => {
            try stderr.print("shed {s}: no build.zig.zon found above {s}\n", .{ command, ctx.cwd });
            return null;
        },
        else => return err,
    };
    const path = try Io.Dir.path.join(ctx.arena, &.{ root, "build.zig.zon" });
    return manifest.load(ctx.arena, ctx.io, path) catch |err| switch (err) {
        error.InvalidManifest => {
            try stderr.print("shed {s}: invalid manifest {s}\n", .{ command, path });
            return null;
        },
        else => return err,
    };
}

fn loadRulesFor(ctx: Context, command: []const u8, stderr: *Io.Writer) !?[]const pins.Rule {
    return pins.loadRules(ctx.arena, ctx.io, ctx.env, ctx.cwd) catch |err| switch (err) {
        error.InvalidConfig => {
            try stderr.print("shed {s}: invalid dependency mapping config\n", .{command});
            return null;
        },
        else => return err,
    };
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
    const bin = try store.binDir(ctx.arena);
    try Io.Dir.cwd().createDirPath(ctx.io, bin);
    const exe_name: []const u8 = if (builtin.os.tag == .windows) "zig.exe" else "zig";
    const link_path = try Io.Dir.path.join(ctx.arena, &.{ bin, exe_name });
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
    const arena = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(arena);

    var out_buf: [8192]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{"help"}, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectStringStartsWith(
        out_writer.buffered(),
        "shed - manage Zig's build caches and dependency pins",
    );
    try testing.expect(mem.find(
        u8,
        out_writer.buffered(),
        "Run `shed help <command>`",
    ) != null);
}

test "no command prints help and succeeds" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(arena);

    var out_buf: [8192]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{}, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings(help_text, out_writer.buffered());
    try testing.expectEqual(@as(usize, 0), err_writer.buffered().len);
}

test "command help is specific to the command" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(arena);

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .arena = arena,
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
    const arena = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(arena);

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{ "help", "status" }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectStringStartsWith(out_writer.buffered(), "Usage: shed status");
    try testing.expect(mem.find(u8, out_writer.buffered(), "idle") != null);
}

test "help update and outdated print their commands" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(arena);

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{ "help", "update" }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectStringStartsWith(out_writer.buffered(), "Usage: shed update");
    try testing.expect(mem.find(u8, out_writer.buffered(), "--latest") != null);

    out_writer.end = 0;
    const outdated = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{ "help", "outdated" }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), outdated);
    try testing.expectStringStartsWith(out_writer.buffered(), "Usage: shed outdated");
    try testing.expect(mem.find(u8, out_writer.buffered(), "--check") != null);
}

test "unknown command fails" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(arena);

    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .arena = arena,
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
    const arena = arena_state.allocator();
    const io = testing.io;
    var env: EnvironMap = .init(arena);

    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const code = try runCli(.{
        .io = io,
        .arena = arena,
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

    err_writer.end = 0;
    const bad = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = "/",
        .self_exe = null,
    }, "shed", &.{ "gc", "--idle-days", "nope" }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 1), bad);
    try testing.expectStringStartsWith(
        err_writer.buffered(),
        "shed gc: invalid --idle-days 'nope': expected a whole number of days\n",
    );
}

test "gc --dry-run reports a gone checkout" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store_root = try Io.Dir.path.join(arena, &.{ root, "shed" });
    var env: EnvironMap = .init(arena);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");

    var store: Store = .init(arena, io, store_root);
    try store.ensure();
    const gone = try Io.Dir.path.join(arena, &.{ root, "gone" });
    const key = try Store.keyFor(arena, gone);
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
        .arena = arena,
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
    try testing.expect(tree.exists(io, try store.entryDir(arena, key)));
}

test "status lists managed caches and apparent layer bytes" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store_root = try Io.Dir.path.join(arena, &.{ root, "shed" });
    var env: EnvironMap = .init(arena);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");

    var store: Store = .init(arena, io, store_root);
    try store.ensure();
    const p = try global.paths(arena, &store);
    try writeTestFile(arena, io, p.shared_o, "a", "abc");
    try writeTestFile(arena, io, p.shared_p, "b", "defg");
    try writeTestFile(arena, io, p.tools, "id/h/c", "12345");
    try writeTestFile(arena, io, p.runs, "run/f", "123456");
    try writeTestFile(arena, io, try store.storeDir(arena), "ab/blob", "12345678");

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);
    const code = try runCli(.{
        .io = io,
        .arena = arena,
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

    const trash_dir = try Io.Dir.path.join(arena, &.{ p.root, ".trash" });
    try writeTestFile(arena, io, trash_dir, "leftover", "ab");
    try env.put("SHED_GLOBAL_MAX_SIZE", "1G");
    out_writer.end = 0;
    const budget_code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = root,
        .self_exe = null,
    }, "shed", &.{"status"}, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), budget_code);
    try testing.expect(mem.find(
        u8,
        out_writer.buffered(),
        "global apparent: shared 7 B, tools 5 B, runs 6 B, trash 2 B\n",
    ) != null);
    try testing.expect(mem.find(
        u8,
        out_writer.buffered(),
        "global: 8 B of 1 GiB apparent\n",
    ) != null);
}

test "status reports unreadable global layers incomplete" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store_root = try Io.Dir.path.join(arena, &.{ root, "shed" });
    var env: EnvironMap = .init(arena);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");

    var store: Store = .init(arena, io, store_root);
    try store.ensure();
    const p = try global.paths(arena, &store);
    try writeTestFile(arena, io, p.runs, "run/f", "123456");
    const nested = try Io.Dir.path.join(arena, &.{ p.runs, "run", "work", "work" });
    try Io.Dir.cwd().createDirPath(io, nested);
    try Io.Dir.cwd().setFilePermissions(io, nested, .fromMode(0o000), .{});
    defer Io.Dir.cwd().setFilePermissions(io, nested, .fromMode(0o700), .{}) catch {};

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);
    const code = try runCli(.{
        .io = io,
        .arena = arena,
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
    const arena = arena_state.allocator();
    const io = testing.io;
    const now_ns = wrap.wallNs(io);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store_root = try Io.Dir.path.join(arena, &.{ root, "shed" });
    var env: EnvironMap = .init(arena);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");
    try env.put("SHED_MAX_SIZE", "1G");
    try env.put("SHED_IDLE_DAYS", "14");

    var store: Store = .init(arena, io, store_root);
    try store.ensure();

    const live = try Io.Dir.path.join(arena, &.{ root, "live" });
    const idle = try Io.Dir.path.join(arena, &.{ root, "idle" });
    const gone = try Io.Dir.path.join(arena, &.{ root, "gone" });
    const busy = try Io.Dir.path.join(arena, &.{ root, "busy" });
    try Io.Dir.cwd().createDirPath(io, live);
    try Io.Dir.cwd().createDirPath(io, idle);
    try Io.Dir.cwd().createDirPath(io, busy);

    const live_key = try Store.keyFor(arena, live);
    const idle_key = try Store.keyFor(arena, idle);
    const gone_key = try Store.keyFor(arena, gone);
    const busy_key = try Store.keyFor(arena, busy);
    const no_record_key = try Store.keyFor(arena, "/work/no-record");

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
        .arena = arena,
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

    out_writer.end = 0;
    const tty_code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = root,
        .self_exe = null,
        .palette = .{ .enabled = true },
    }, "shed", &.{"status"}, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), tty_code);
    try testing.expect(mem.find(u8, out_writer.buffered(), "\x1b[1m") != null);
    try testing.expect(mem.find(u8, out_writer.buffered(), "\x1b[") != null);
}

test "status sorts rows by size by default and supports sort modes" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const now_ns = wrap.wallNs(io);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store_root = try Io.Dir.path.join(arena, &.{ root, "shed" });
    var env: EnvironMap = .init(arena);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");

    var store: Store = .init(arena, io, store_root);
    try store.ensure();

    const entries = [_]struct { name: []const u8, bytes: usize, age_ns: i64 }{
        .{ .name = "alpha", .bytes = 3, .age_ns = 0 },
        .{ .name = "bravo", .bytes = 1, .age_ns = 100 * 1_000_000_000 },
        .{ .name = "charlie", .bytes = 5, .age_ns = 50 * 1_000_000_000 },
    };
    for (entries) |entry| {
        const checkout = try Io.Dir.path.join(arena, &.{ root, entry.name });
        try Io.Dir.cwd().createDirPath(io, checkout);
        const key = try Store.keyFor(arena, checkout);
        var lease = try store.acquireSharedLease(key);
        lease.release();
        try store.writeRecord(key, .{
            .checkout = checkout,
            .created_ns = 1,
            .last_used_ns = now_ns - entry.age_ns,
        });
        const cache = try store.cacheDir(arena, key);
        const payload = try arena.alloc(u8, entry.bytes);
        @memset(payload, 'x');
        try writeTestFile(arena, io, cache, "o/out", payload);
    }

    const Case = struct { args: []const []const u8, expected: []const []const u8 };
    const cases = [_]Case{
        .{
            .args = &.{"status"},
            .expected = &.{ "alpha", "bravo", "charlie" },
        },
        .{
            .args = &.{ "status", "-S" },
            .expected = &.{ "charlie", "alpha", "bravo" },
        },
        .{
            .args = &.{ "status", "-t" },
            .expected = &.{ "alpha", "charlie", "bravo" },
        },
        .{
            .args = &.{ "status", "-S", "-r" },
            .expected = &.{ "bravo", "alpha", "charlie" },
        },
        .{
            .args = &.{ "status", "-t", "-r" },
            .expected = &.{ "bravo", "charlie", "alpha" },
        },
    };
    var out_buf: [8192]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);
    for (cases) |case| {
        out_writer.end = 0;
        err_writer.end = 0;
        const code = try runCli(.{
            .io = io,
            .arena = arena,
            .env = &env,
            .cwd = root,
            .self_exe = null,
        }, "shed", case.args, &out_writer, &err_writer);
        try testing.expectEqual(@as(u8, 0), code);
        const rendered = out_writer.buffered();
        var previous: usize = 0;
        for (case.expected) |name| {
            const pos = mem.find(u8, rendered, name) orelse
                return error.TestUnexpectedResult;
            try testing.expect(pos >= previous);
            previous = pos;
        }
    }
}

test "rm removes one checkout cache and prunes its store blob" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store_root = try Io.Dir.path.join(arena, &.{ root, "shed" });
    var env: EnvironMap = .init(arena);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");

    var store: Store = .init(arena, io, store_root);
    try store.ensure();

    const keep_checkout = try Io.Dir.path.join(arena, &.{ root, "keep" });
    const drop_checkout = try Io.Dir.path.join(arena, &.{ root, "drop" });
    try Io.Dir.cwd().createDirPath(io, keep_checkout);
    try Io.Dir.cwd().createDirPath(io, drop_checkout);
    const keep_key = try Store.keyFor(arena, keep_checkout);
    const drop_key = try Store.keyFor(arena, drop_checkout);
    var lease = try store.acquireSharedLease(keep_key);
    lease.release();
    lease = try store.acquireSharedLease(drop_key);
    lease.release();
    try store.writeRecord(keep_key, .{
        .checkout = keep_checkout,
        .created_ns = 1,
        .last_used_ns = 1,
    });
    try store.writeRecord(drop_key, .{
        .checkout = drop_checkout,
        .created_ns = 1,
        .last_used_ns = 1,
    });

    const keep_cache = try store.cacheDir(arena, keep_key);
    const drop_cache = try store.cacheDir(arena, drop_key);
    try writeTestFile(arena, io, keep_cache, "o/out", "keep");
    const store_dir = try store.storeDir(arena);
    const blob = try Io.Dir.path.join(arena, &.{ store_dir, "aa", "blob" });
    try writeTestFile(arena, io, store_dir, "aa/blob", "shared");
    try Io.Dir.cwd().createDirPath(io, try Io.Dir.path.join(arena, &.{ drop_cache, "o" }));
    const drop_out = try Io.Dir.path.join(arena, &.{ drop_cache, "o", "out" });
    try Io.Dir.hardLink(Io.Dir.cwd(), blob, Io.Dir.cwd(), drop_out, io, .{});

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);

    const dry_code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = root,
        .self_exe = null,
    }, "shed", &.{ "rm", "--dry-run", drop_checkout }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), dry_code);
    try testing.expectStringStartsWith(out_writer.buffered(), "would remove");
    try testing.expect(tree.exists(io, try store.entryDir(arena, drop_key)));
    try testing.expect(tree.exists(io, blob));

    out_writer.end = 0;
    err_writer.end = 0;
    const code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = root,
        .self_exe = null,
    }, "shed", &.{ "rm", drop_checkout }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectStringStartsWith(out_writer.buffered(), "removed");
    try testing.expect(mem.find(
        u8,
        out_writer.buffered(),
        "pruned 1 unreferenced store blob",
    ) != null);
    try testing.expect(!tree.exists(io, try store.entryDir(arena, drop_key)));
    try testing.expect(!tree.exists(io, blob));
    try testing.expect(tree.exists(io, try store.entryDir(arena, keep_key)));
    try testing.expect(tree.exists(io, keep_checkout));
}

test "rm removes multiple checkouts and continues past a missing one" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store_root = try Io.Dir.path.join(arena, &.{ root, "shed" });
    var env: EnvironMap = .init(arena);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");

    var store: Store = .init(arena, io, store_root);
    try store.ensure();

    const names = [_][]const u8{ "foo", "bar", "baz" };
    var checkouts: [names.len][]const u8 = undefined;
    var keys: [names.len][]const u8 = undefined;
    for (names, 0..) |name, i| {
        const checkout = try Io.Dir.path.join(arena, &.{ root, name });
        try Io.Dir.cwd().createDirPath(io, checkout);
        const key = try Store.keyFor(arena, checkout);
        var lease = try store.acquireSharedLease(key);
        lease.release();
        try store.writeRecord(key, .{
            .checkout = checkout,
            .created_ns = 1,
            .last_used_ns = 1,
        });
        checkouts[i] = checkout;
        keys[i] = key;
    }

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);
    const first_code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = root,
        .self_exe = null,
    }, "shed", &.{ "rm", checkouts[0], checkouts[1] }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 0), first_code);
    try testing.expect(mem.find(u8, out_writer.buffered(), checkouts[0]) != null);
    try testing.expect(mem.find(u8, out_writer.buffered(), checkouts[1]) != null);
    try testing.expect(!tree.exists(io, try store.entryDir(arena, keys[0])));
    try testing.expect(!tree.exists(io, try store.entryDir(arena, keys[1])));
    try testing.expect(tree.exists(io, try store.entryDir(arena, keys[2])));

    out_writer.end = 0;
    err_writer.end = 0;
    const missing = try Io.Dir.path.join(arena, &.{ root, "missing" });
    const mixed_code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = root,
        .self_exe = null,
    }, "shed", &.{ "rm", missing, checkouts[2] }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 1), mixed_code);
    try testing.expect(mem.find(u8, err_writer.buffered(), "no managed cache") != null);
    try testing.expect(mem.find(u8, out_writer.buffered(), checkouts[2]) != null);
    try testing.expect(!tree.exists(io, try store.entryDir(arena, keys[2])));
}

test "rm refuses a busy cache and an unknown checkout" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store_root = try Io.Dir.path.join(arena, &.{ root, "shed" });
    var env: EnvironMap = .init(arena);
    try env.put("SHED_CACHE_DIR", store_root);
    try env.put("SHED_NO_GC", "1");

    var store: Store = .init(arena, io, store_root);
    try store.ensure();

    const busy_checkout = try Io.Dir.path.join(arena, &.{ root, "busy" });
    try Io.Dir.cwd().createDirPath(io, busy_checkout);
    const busy_key = try Store.keyFor(arena, busy_checkout);
    var busy_lease = try store.acquireSharedLease(busy_key);
    defer busy_lease.release();
    try store.writeRecord(busy_key, .{
        .checkout = busy_checkout,
        .created_ns = 1,
        .last_used_ns = 1,
    });

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer: Io.Writer = .fixed(&err_buf);
    const busy_code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = root,
        .self_exe = null,
    }, "shed", &.{ "rm", busy_checkout }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 1), busy_code);
    try testing.expect(mem.find(u8, err_writer.buffered(), "is in use by a running build") != null);
    try testing.expect(tree.exists(io, try store.entryDir(arena, busy_key)));

    err_writer.end = 0;
    const missing = try Io.Dir.path.join(arena, &.{ root, "missing" });
    const missing_code = try runCli(.{
        .io = io,
        .arena = arena,
        .env = &env,
        .cwd = root,
        .self_exe = null,
    }, "shed", &.{ "rm", missing }, &out_writer, &err_writer);
    try testing.expectEqual(@as(u8, 1), missing_code);
    try testing.expect(mem.find(u8, err_writer.buffered(), "no managed cache") != null);
}

test "global result lines report aggregate state and reason" {
    var buf: [512]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try writeGlobalResult(&writer, 0, .{ .state = .disabled }, false);
    try testing.expectEqual(@as(usize, 0), writer.buffered().len);

    writer.end = 0;
    try writeGlobalResult(&writer, 40 * 1024 * 1024 * 1024, .{
        .state = .kept,
        .bytes = 31 * 1024 * 1024 * 1024,
    }, false);
    try testing.expectEqualStrings("global: 31 GiB of 40 GiB apparent\n", writer.buffered());

    writer.end = 0;
    try writeGlobalResult(&writer, 40 * 1024 * 1024 * 1024, .{
        .state = .busy,
        .bytes = 74 * 1024 * 1024 * 1024,
        .reason = "a build is running",
    }, true);
    try testing.expectEqualStrings(
        "global: 74 GiB of 40 GiB apparent, not collected: a build is running\n",
        writer.buffered(),
    );

    writer.end = 0;
    try writeGlobalResult(&writer, 40 * 1024 * 1024 * 1024, .{
        .state = .busy,
        .bytes = 0,
        .reason = "a build is running",
    }, true);
    try testing.expectEqualStrings(
        "global: not collected: a build is running\n",
        writer.buffered(),
    );

    writer.end = 0;
    try writeGlobalResult(&writer, 40 * 1024 * 1024 * 1024, .{
        .state = .would_reset,
        .bytes = 74 * 1024 * 1024 * 1024,
        .trash_entries = 2,
        .trash_bytes = 1024,
    }, true);
    try testing.expectEqualStrings(
        "global: would reset outputs and tool layers, 74 GiB of 40 GiB apparent\n" ++
            "global trash: would remove 2 entries, 1 KiB apparent\n",
        writer.buffered(),
    );
}

test "gc exit code is nonzero only when global collection failed" {
    try testing.expectEqual(@as(u8, 0), gcExitCode(.{ .state = .disabled }));
    try testing.expectEqual(@as(u8, 0), gcExitCode(.{ .state = .kept }));
    try testing.expectEqual(@as(u8, 0), gcExitCode(.{ .state = .busy }));
    try testing.expectEqual(@as(u8, 1), gcExitCode(.{ .state = .failed }));
}

fn writeTestFile(
    arena: Allocator,
    io: Io,
    base: []const u8,
    rel: []const u8,
    data: []const u8,
) !void {
    const path = try Io.Dir.path.join(arena, &.{ base, rel });
    const parent = Io.Dir.path.dirname(path) orelse base;
    try Io.Dir.cwd().createDirPath(io, parent);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}
