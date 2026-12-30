//! Run one Zig invocation against a managed per-checkout local cache.
//!
//! The wrapper picks the checkout's build root, takes a lease on its cache,
//! points `ZIG_LOCAL_CACHE_DIR` at it, seeds a new cache from a sibling of the
//! same repository, and runs the real Zig binary with stdio inherited. The
//! lease is released when Zig exits.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvironMap = std.process.Environ.Map;
const testing = std.testing;
const builtin = @import("builtin");

const stdx = @import("stdx");

const gc = @import("gc.zig");
const global = @import("global.zig");
const Record = @import("record.zig").Record;
const seed = @import("seed.zig");
const Store = @import("Store.zig");
const tree = @import("tree.zig");
const units = @import("units.zig");

const log = std.log.scoped(.shed);

// ast-grep-ignore: public-struct-field-default -- request bag: callers override individual fields
pub const Request = struct {
    io: Io,
    alloc: Allocator,
    env: *const EnvironMap,
    /// Absolute current directory of the invocation.
    cwd: []const u8,
    /// Arguments after `zig` (or after the `shed zig` subcommand).
    args: []const []const u8,
    /// Path of this executable, for skipping our own shim on PATH.
    self_exe: ?[]const u8 = null,
    /// Real Zig binary to run. When null it is resolved from SHED_ZIG or PATH.
    zig_exe: ?[]const u8 = null,
    /// Overrides SHED_CACHE_DIR and the default root.
    store_root: ?[]const u8 = null,
    /// Give this invocation a private overlay view of the shared global cache.
    /// Off by default so unit tests never unshare their own process.
    global_overlay: bool = false,
    /// Diagnostics sink. Normal Zig output goes to inherited stdio.
    out: *Io.Writer,
};

// ast-grep-ignore: public-struct-field-default -- options bag: defaults come from the environment
pub const Policy = struct {
    idle_days: u32 = Store.default_idle_days,
    max_size: u64 = Store.default_max_size,
    global_max_size: u64 = Store.default_global_max_size,
    sweep_interval_ns: i64 = Store.default_sweep_interval_ns,
    auto_gc: bool = true,
};

pub fn run(req: Request) !u8 {
    const io = req.io;
    const alloc = req.alloc;

    const zig = try resolveZig(alloc, io, req.env, req.cwd, req.self_exe, req.zig_exe);

    if (shouldPassThrough(req.env, req.args)) {
        return spawnZig(alloc, io, zig, req.args, req.cwd, req.env, req.out);
    }
    if (req.args.len > 0 and std.mem.eql(u8, req.args[0], "env")) {
        return runEnv(req, zig);
    }

    const root = try checkoutRoot(alloc, io, req.cwd, req.args);
    const key = try Store.keyFor(alloc, root);

    const raw_store_root = req.store_root orelse try Store.defaultRoot(alloc, req.env);
    const store_root = try makeAbsolute(alloc, req.cwd, raw_store_root);
    var store: Store = .init(alloc, io, store_root);
    try store.ensure();

    var lease = try store.acquireSharedLease(key);
    defer lease.release();

    const cache_dir = try store.cacheDir(alloc, key);
    try Io.Dir.cwd().createDirPath(io, cache_dir);
    // Zig creates configure output under local_cache/tmp/<rand> without
    // creating the directory first. Seeding copies h/c/o and omits tmp, so
    // every checkout cache needs it before Zig starts.
    const cache_tmp = try Io.Dir.path.join(alloc, &.{ cache_dir, "tmp" });
    try Io.Dir.cwd().createDirPath(io, cache_tmp);

    const incremental = argRequestsIncremental(req.args);
    const now_ns = wallNs(io);

    var rec: Record = blk: {
        if (store.readRecord(alloc, key)) |existing| break :blk existing;
        const repo = repoId(alloc, io, root);
        const fresh: Record = .{
            .checkout = root,
            .repo = repo,
            .created_ns = now_ns,
            .last_used_ns = now_ns,
            .incremental = incremental,
        };
        try store.writeRecord(key, fresh);
        break :blk fresh;
    };
    rec.checkout = root;
    rec.last_used_ns = now_ns;

    if (incremental and !rec.incremental) {
        unshareHardlinks(alloc, io, cache_dir) catch |err| {
            std.log.debug("unshare before incremental build failed: {t}", .{err});
        };
        rec.incremental = true;
    }
    try store.writeRecord(key, rec);

    if (!rec.incremental and !incremental and seed.cacheIsEmpty(alloc, io, cache_dir)) {
        _ = seed.fromSibling(&store, alloc, key, rec);
    }

    maybeSweep(&store, alloc, req.env, req.out, now_ns);

    var child_env = try req.env.clone(alloc);
    try child_env.put("ZIG_LOCAL_CACHE_DIR", cache_dir);
    try child_env.put("SHED_ACTIVE", "1");
    try child_env.put("SHED_ZIG", zig);
    try child_env.put("SHED_CACHE_DIR", store_root);

    var global_run: ?global.Run = null;
    if (req.global_overlay) {
        if (global.overlayLegacyRoot(alloc, req.env, req.cwd)) |_| {
            if (global.begin(alloc, io, &store, zig)) |started| {
                global_run = started;
                try child_env.put("ZIG_GLOBAL_CACHE_DIR", started.view_dir);
            } else |err| {
                req.out.print(
                    "shed: global cache overlay unavailable ({t}); using the shared global cache\n",
                    .{err},
                ) catch |print_err| {
                    log.debug("overlay warning failed: {t}", .{print_err});
                };
            }
        }
    }
    defer if (global_run) |*active| active.finish(1);

    const code = try spawnZig(alloc, io, zig, req.args, req.cwd, &child_env, req.out);

    if (global_run) |*active| {
        active.finish(code);
        global_run = null;
    }
    rec.last_used_ns = wallNs(io);
    try store.writeRecord(key, rec);
    return code;
}

/// `zig env` reports the cache directories the wrapper uses. Run it through
/// the global overlay view without taking a checkout lease or creating a local
/// cache, so the reported global cache path matches a build.
fn runEnv(req: Request, zig: []const u8) !u8 {
    const alloc = req.alloc;
    const io = req.io;
    var child_env = try req.env.clone(alloc);
    var global_run: ?global.Run = null;
    var store: Store = undefined;
    if (req.global_overlay) {
        if (global.overlayLegacyRoot(alloc, req.env, req.cwd)) |_| {
            const raw_store_root = req.store_root orelse try Store.defaultRoot(alloc, req.env);
            const store_root = try makeAbsolute(alloc, req.cwd, raw_store_root);
            store = .init(alloc, io, store_root);
            if (global.begin(alloc, io, &store, zig)) |started| {
                global_run = started;
                try child_env.put("ZIG_GLOBAL_CACHE_DIR", started.view_dir);
            } else |err| {
                log.debug("global cache overlay unavailable for env: {t}", .{err});
            }
        }
    }
    defer if (global_run) |*active| active.finish(1);
    try child_env.put("SHED_ACTIVE", "1");
    const code = try spawnZig(alloc, io, zig, req.args, req.cwd, &child_env, req.out);
    if (global_run) |*active| {
        active.finish(code);
        global_run = null;
    }
    return code;
}

fn shouldPassThrough(env: *const EnvironMap, args: []const []const u8) bool {
    if (env.get("SHED_DISABLE")) |value| {
        if (std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true")) return true;
    }
    if (env.get("SHED_ACTIVE")) |value| {
        if (std.mem.eql(u8, value, "1")) return true;
    }
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--cache-dir") or
            std.mem.startsWith(u8, arg, "--cache-dir=")) return true;
    }
    if (args.len == 0) return true;
    if (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h") or
        std.mem.eql(u8, args[0], "--version") or std.mem.eql(u8, args[0], "-v"))
        return true;
    for (args) |arg| {
        if (arg.len == 0 or arg[0] == '-') continue;
        return isCachelessCommand(arg);
    }
    return true;
}

fn isCachelessCommand(command: []const u8) bool {
    const cacheless = [_][]const u8{
        "version", "targets", "fmt", "ast-check", "fetch", "libc", "help", "reduce",
    };
    for (cacheless) |name| {
        if (std.mem.eql(u8, command, name)) return true;
    }
    return false;
}

fn argRequestsIncremental(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-fincremental") or
            std.mem.eql(u8, arg, "--incremental")) return true;
    }
    return false;
}

pub fn resolveZig(
    alloc: Allocator,
    io: Io,
    env: *const EnvironMap,
    cwd: []const u8,
    self_exe: ?[]const u8,
    explicit: ?[]const u8,
) ![]const u8 {
    if (explicit) |path| {
        if (path.len > 0) return path;
    }
    if (env.get("SHED_ZIG")) |path| {
        if (path.len > 0) return path;
    }
    const path_var = env.get("PATH") orelse return error.ZigNotFound;
    const self_real: ?[]const u8 = if (self_exe) |path|
        Io.Dir.cwd().realPathFileAlloc(io, path, alloc) catch null
    else
        null;
    const exe_name: []const u8 = if (builtin.os.tag == .windows) "zig.exe" else "zig";

    var it = std.mem.splitScalar(u8, path_var, if (builtin.os.tag == .windows) ';' else ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const base = if (Io.Dir.path.isAbsolute(dir))
            dir
        else
            try Io.Dir.path.join(alloc, &.{ cwd, dir });
        const candidate = try Io.Dir.path.join(alloc, &.{ base, exe_name });
        Io.Dir.cwd().access(io, candidate, .{
            .execute = true,
            .follow_symlinks = true,
        }) catch continue;
        if (self_real) |self_path| {
            const candidate_real = Io.Dir.cwd().realPathFileAlloc(
                io,
                candidate,
                alloc,
            ) catch continue;
            if (std.mem.eql(u8, candidate_real, self_path)) continue;
        }
        return candidate;
    }
    return error.ZigNotFound;
}

pub fn checkoutRoot(
    alloc: Allocator,
    io: Io,
    cwd: []const u8,
    args: []const []const u8,
) ![]const u8 {
    if (buildFileRoot(alloc, io, cwd, args)) |root| return root;

    var dir: []const u8 = cwd;
    while (true) {
        const candidate = try Io.Dir.path.join(alloc, &.{ dir, "build.zig" });
        if (tree.exists(io, candidate)) {
            return Io.Dir.cwd().realPathFileAlloc(io, dir, alloc) catch dir;
        }
        const parent = Io.Dir.path.dirname(dir) orelse return canonicalDir(alloc, io, cwd);
        if (std.mem.eql(u8, parent, dir)) return canonicalDir(alloc, io, cwd);
        dir = parent;
    }
}

fn canonicalDir(alloc: Allocator, io: Io, path: []const u8) []const u8 {
    return Io.Dir.cwd().realPathFileAlloc(io, path, alloc) catch path;
}

fn buildFileRoot(alloc: Allocator, io: Io, cwd: []const u8, args: []const []const u8) ?[]const u8 {
    var i: usize = 0;
    var found: ?[]const u8 = null;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--build-file")) {
            if (i + 1 < args.len) {
                found = args[i + 1];
                break;
            }
        } else if (std.mem.startsWith(u8, arg, "--build-file=")) {
            found = arg["--build-file=".len..];
            break;
        }
    }
    const build_file = found orelse return null;
    const resolved = Io.Dir.path.resolveAlloc(alloc, &.{ cwd, build_file }) catch return null;
    const dir = Io.Dir.path.dirname(resolved) orelse return null;
    return canonicalDir(alloc, io, dir);
}

fn makeAbsolute(alloc: Allocator, cwd: []const u8, path: []const u8) ![]const u8 {
    if (Io.Dir.path.isAbsolute(path)) return Io.Dir.path.resolveAlloc(alloc, &.{path});
    return Io.Dir.path.resolveAlloc(alloc, &.{ cwd, path });
}

pub fn wallNs(io: Io) i64 {
    return @intCast(Io.Timestamp.now(io, .real).nanoseconds);
}

fn spawnZig(
    alloc: Allocator,
    io: Io,
    zig: []const u8,
    args: []const []const u8,
    cwd: []const u8,
    env: *const EnvironMap,
    out: *Io.Writer,
) !u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, zig);
    try argv.appendSlice(alloc, args);

    // Diagnostics collected before the build (warnings, a sweep summary) sit
    // in the buffered stderr stream. Flush them before the child writes to the
    // inherited descriptor, so the output keeps its order.
    out.flush() catch |err| log.debug("diagnostic flush failed: {t}", .{err});

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = env,
    });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code,
        else => blk: {
            out.print("shed: zig {f}\n", .{term}) catch |err| {
                log.debug("term report failed: {t}", .{err});
            };
            break :blk 1;
        },
    };
}

pub fn policyFromEnv(env: *const EnvironMap, out: *Io.Writer) Policy {
    var policy: Policy = .{};
    if (env.get("SHED_NO_GC")) |value| {
        if (std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true")) policy.auto_gc = false;
    }
    if (env.get("SHED_IDLE_DAYS")) |value| {
        if (stdx.fmt.atoi(u32, value)) |days| {
            policy.idle_days = days;
        } else |_| {
            warn(out, "shed: ignoring SHED_IDLE_DAYS={s}\n", value);
        }
    }
    if (env.get("SHED_MAX_SIZE")) |value| {
        if (units.parseSize(value)) |size| {
            policy.max_size = size;
        } else |_| {
            warn(out, "shed: ignoring SHED_MAX_SIZE={s}\n", value);
        }
    }
    if (env.get("SHED_GLOBAL_MAX_SIZE")) |value| {
        if (units.parseSize(value)) |size| {
            policy.global_max_size = size;
        } else |_| {
            warn(out, "shed: ignoring SHED_GLOBAL_MAX_SIZE={s}\n", value);
        }
    }
    if (env.get("SHED_GC_INTERVAL")) |value| {
        if (stdx.time.Duration.parse(value)) |duration| {
            const nanos: i96 = duration.toStd().nanoseconds;
            if (nanos >= 0 and nanos <= std.math.maxInt(i64)) {
                policy.sweep_interval_ns = @intCast(nanos);
            } else {
                warn(out, "shed: ignoring SHED_GC_INTERVAL={s}\n", value);
            }
        } else |_| {
            warn(out, "shed: ignoring SHED_GC_INTERVAL={s}\n", value);
        }
    }
    return policy;
}

fn warn(out: *Io.Writer, comptime text: []const u8, value: []const u8) void {
    out.print(text, .{value}) catch |err| log.debug("warn failed: {t}", .{err});
}

fn maybeSweep(
    store: *Store,
    alloc: Allocator,
    env: *const EnvironMap,
    out: *Io.Writer,
    now_ns: i64,
) void {
    const policy = policyFromEnv(env, out);
    if (!policy.auto_gc) return;
    if (!store.sweepDue(alloc, policy.sweep_interval_ns, now_ns)) return;

    const sweep_lock = (store.tryAcquireSweepLock(alloc) catch return) orelse return;
    defer store.unlockFile(sweep_lock);

    const stats = gc.collect(store, alloc, .{
        .idle_days = policy.idle_days,
        .max_size = policy.max_size,
        .global_max_size = policy.global_max_size,
    }, now_ns) catch return;
    store.markSwept() catch |err| log.debug("sweep stamp was not written: {t}", .{err});
    if (stats.global.state == .reset) {
        writeGlobalResetNotice(out, stats.global.bytes, policy.global_max_size);
    }
}

fn writeGlobalResetNotice(out: *Io.Writer, used: u64, budget: u64) void {
    var used_buf: [32]u8 = undefined;
    var used_writer: Io.Writer = .fixed(&used_buf);
    units.writeSize(&used_writer, used) catch return;
    var budget_buf: [32]u8 = undefined;
    var budget_writer: Io.Writer = .fixed(&budget_buf);
    units.writeSize(&budget_writer, budget) catch return;
    out.print(
        "shed: reset global cache ({s} apparent over {s} budget); this build starts cold\n",
        .{ used_writer.buffered(), budget_writer.buffered() },
    ) catch |err| log.debug("global reset notice failed: {t}", .{err});
}

fn repoId(alloc: Allocator, io: Io, root: []const u8) ?[]const u8 {
    if (!hasGitDir(alloc, io, root)) return null;
    const result = std.process.run(alloc, io, .{
        .argv = &.{ "git", "-C", root, "rev-parse", "--path-format=absolute", "--git-common-dir" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(1024),
    }) catch return null;
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (Io.Dir.path.isAbsolute(trimmed)) return alloc.dupe(u8, trimmed) catch null;
    return Io.Dir.path.resolveAlloc(alloc, &.{ root, trimmed }) catch null;
}

fn hasGitDir(alloc: Allocator, io: Io, root: []const u8) bool {
    var dir: []const u8 = root;
    while (true) {
        const candidate = Io.Dir.path.join(alloc, &.{ dir, ".git" }) catch return false;
        if (tree.exists(io, candidate)) return true;
        const parent = Io.Dir.path.dirname(dir) orelse return false;
        if (std.mem.eql(u8, parent, dir)) return false;
        dir = parent;
    }
}

/// Copy every hardlinked file under `cache/o` to a fresh inode. Incremental
/// compilations rewrite their output directory in place, so a cache that runs
/// one must not share an inode with any other.
fn unshareHardlinks(alloc: Allocator, io: Io, cache_dir: []const u8) !void {
    const o_dir = try Io.Dir.path.join(alloc, &.{ cache_dir, "o" });
    var dir = Io.Dir.cwd().openDir(io, o_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        if (stat.nlink <= 1) continue;
        const path = try Io.Dir.path.join(alloc, &.{ o_dir, entry.path });
        const parent = Io.Dir.path.dirname(path) orelse o_dir;
        const base = Io.Dir.path.basename(path);
        var random: [8]u8 = undefined;
        io.random(&random);
        const temp_name = try alloc.print("{s}.shed-unshare-{s}", .{
            base,
            std.fmt.bytesToHex(random, .lower),
        });
        const temp_path = try Io.Dir.path.join(alloc, &.{ parent, temp_name });
        Io.Dir.copyFile(Io.Dir.cwd(), path, Io.Dir.cwd(), temp_path, io, .{
            .replace = false,
            .make_path = false,
        }) catch continue;
        Io.Dir.renameAbsolute(temp_path, path, io) catch {
            Io.Dir.cwd().deleteFile(io, temp_path) catch |err| {
                log.debug("temp link was not removed: {t}", .{err});
            };
            continue;
        };
    }
}

fn testEnv(alloc: Allocator) !EnvironMap {
    var env: EnvironMap = .init(alloc);
    try env.put("SHED_NO_GC", "1");
    try env.put("ZIG_LOCAL_CACHE_DIR", "/parent/cache");
    return env;
}

fn writeFakeZig(io: Io, path: []const u8, exit_code: u8) !void {
    const script = try std.heap.page_allocator.print("#!/bin/sh\n" ++
        "printf 'local=%s\\n' \"${{ZIG_LOCAL_CACHE_DIR}}\" > \"$FAKE_ZIG_LOG\"\n" ++
        "printf 'active=%s\\n' \"${{SHED_ACTIVE}}\" >> \"$FAKE_ZIG_LOG\"\n" ++
        "printf 'args=%s\\n' \"$*\" >> \"$FAKE_ZIG_LOG\"\n" ++
        "exit {d}\n", .{exit_code});
    defer std.heap.page_allocator.free(script);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
}

fn writeBlankProject(alloc: Allocator, io: Io, dir: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, dir);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ dir, "build.zig" }),
        .data = "",
    });
}

fn readLog(alloc: Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024));
}

test "wrap runs the real zig with a managed local cache and lease" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 0);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });

    var env = try testEnv(alloc);
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const code = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{ "build", "--summary", "all" },
        .zig_exe = fake_zig,
        .store_root = store_root,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), code);

    const zig_log = try readLog(alloc, io, log_path);
    const key = try Store.keyFor(alloc, project);
    var store: Store = .init(alloc, io, store_root);
    const cache = try store.cacheDir(alloc, key);
    const expected_local = try alloc.print("local={s}\n", .{cache});
    try testing.expect(std.mem.find(u8, zig_log, expected_local) != null);
    try testing.expect(std.mem.find(u8, zig_log, "active=1\n") != null);
    try testing.expect(std.mem.find(u8, zig_log, "args=build --summary all\n") != null);

    const rec = store.readRecord(alloc, key) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(project, rec.checkout);
    try testing.expect(rec.last_used_ns > 0);
    try testing.expect(tree.exists(io, cache));
}

test "wrap seeds a new checkout cache with tmp" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const sibling = try Io.Dir.path.join(alloc, &.{ root, "sibling" });
    try Io.Dir.cwd().createDirPath(io, sibling);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 0);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });

    var store: Store = .init(alloc, io, store_root);
    try store.ensure();
    const sibling_key = try Store.keyFor(alloc, sibling);
    var sibling_lease = try store.acquireSharedLease(sibling_key);
    sibling_lease.release();
    const sibling_cache = try store.cacheDir(alloc, sibling_key);
    const sibling_h = try Io.Dir.path.join(alloc, &.{ sibling_cache, "h" });
    try Io.Dir.cwd().createDirPath(io, sibling_h);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ sibling_h, "manifest" }),
        .data = "manifest-bytes",
    });
    try store.writeRecord(sibling_key, .{
        .checkout = sibling,
        .repo = "/work/repo/.git",
        .created_ns = 1,
        .last_used_ns = 100,
    });

    const project_key = try Store.keyFor(alloc, project);
    try store.writeRecord(project_key, .{
        .checkout = project,
        .repo = "/work/repo/.git",
        .created_ns = 1,
        .last_used_ns = 1,
    });

    var env = try testEnv(alloc);
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const code = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{"build"},
        .zig_exe = fake_zig,
        .store_root = store_root,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), code);

    const project_cache = try store.cacheDir(alloc, project_key);
    const seeded_manifest = try Io.Dir.path.join(alloc, &.{ project_cache, "h", "manifest" });
    try testing.expect(tree.exists(io, seeded_manifest));
    const cache_tmp = try Io.Dir.path.join(alloc, &.{ project_cache, "tmp" });
    try testing.expect(tree.exists(io, cache_tmp));
}

test "wrap repairs an existing cache that lacks tmp" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 0);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });

    var store: Store = .init(alloc, io, store_root);
    try store.ensure();
    const key = try Store.keyFor(alloc, project);
    var lease = try store.acquireSharedLease(key);
    lease.release();
    const cache = try store.cacheDir(alloc, key);
    const h = try Io.Dir.path.join(alloc, &.{ cache, "h" });
    try Io.Dir.cwd().createDirPath(io, h);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ h, "manifest" }),
        .data = "manifest-bytes",
    });
    try testing.expect(!tree.exists(io, try Io.Dir.path.join(alloc, &.{ cache, "tmp" })));

    var env = try testEnv(alloc);
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const code = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{"build"},
        .zig_exe = fake_zig,
        .store_root = store_root,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), code);
    const cache_tmp = try Io.Dir.path.join(alloc, &.{ cache, "tmp" });
    try testing.expect(tree.exists(io, cache_tmp));
}

test "wrap passes through when --cache-dir is given" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 0);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });

    var env = try testEnv(alloc);
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const code = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{ "build", "--cache-dir", "/tmp/elsewhere" },
        .zig_exe = fake_zig,
        .store_root = store_root,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), code);

    const zig_log = try readLog(alloc, io, log_path);
    try testing.expect(std.mem.find(u8, zig_log, "local=/parent/cache\n") != null);
    try testing.expect(std.mem.find(u8, zig_log, "active=\n") != null);
    try testing.expect(
        std.mem.find(u8, zig_log, "args=build --cache-dir /tmp/elsewhere\n") != null,
    );
    try testing.expect(!tree.exists(io, store_root));
}

test "wrap passes through zig --help unchanged" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 0);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });

    var env = try testEnv(alloc);
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const code = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{"--help"},
        .zig_exe = fake_zig,
        .store_root = store_root,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), code);

    const zig_log = try readLog(alloc, io, log_path);
    try testing.expect(std.mem.find(u8, zig_log, "local=/parent/cache\n") != null);
    try testing.expect(std.mem.find(u8, zig_log, "active=\n") != null);
    try testing.expect(std.mem.find(u8, zig_log, "args=--help\n") != null);
    try testing.expect(!tree.exists(io, store_root));
}

test "wrap runs zig init instead of passing through" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 0);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });

    var env = try testEnv(alloc);
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const code = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{"init"},
        .zig_exe = fake_zig,
        .store_root = store_root,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), code);
    const zig_log = try readLog(alloc, io, log_path);
    try testing.expect(std.mem.find(u8, zig_log, "active=1\n") != null);
    const key = try Store.keyFor(alloc, project);
    var store: Store = .init(alloc, io, store_root);
    const cache = try store.cacheDir(alloc, key);
    const expected = try alloc.print("local={s}\n", .{cache});
    try testing.expect(std.mem.find(u8, zig_log, expected) != null);
}

test "wrap leaves an explicit global cache alone" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 0);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    const explicit_global = try Io.Dir.path.join(alloc, &.{ root, "explicit-global" });

    var env = try testEnv(alloc);
    try env.put("HOME", try Io.Dir.path.join(alloc, &.{ root, "home" }));
    try env.put("ZIG_GLOBAL_CACHE_DIR", explicit_global);
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const code = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{"build"},
        .zig_exe = fake_zig,
        .store_root = store_root,
        .global_overlay = true,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expect(!tree.exists(io, try Io.Dir.path.join(alloc, &.{ store_root, "global" })));
    try testing.expectEqual(@as(usize, 0), out_writer.buffered().len);
}

test "wrap runs env without taking a checkout lease" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 0);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });

    var env = try testEnv(alloc);
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const code = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{"env"},
        .zig_exe = fake_zig,
        .store_root = store_root,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), code);
    const zig_log = try readLog(alloc, io, log_path);
    try testing.expect(std.mem.find(u8, zig_log, "local=/parent/cache\n") != null);
    try testing.expect(std.mem.find(u8, zig_log, "args=env\n") != null);
    try testing.expect(!tree.exists(io, store_root));
}

test "wrap returns the child exit code" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 7);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });

    var env = try testEnv(alloc);
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const code = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{"build"},
        .zig_exe = fake_zig,
        .store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" }),
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 7), code);
}

test "wrap auto-collects once when the sweep is due" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 0);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });

    var store: Store = .init(alloc, io, store_root);
    try store.ensure();
    const gone = try Io.Dir.path.join(alloc, &.{ root, "gone" });
    const gone_key = try Store.keyFor(alloc, gone);
    var lease = try store.acquireSharedLease(gone_key);
    lease.release();
    try store.writeRecord(gone_key, .{
        .checkout = gone,
        .created_ns = 1,
        .last_used_ns = 1,
    });

    var env = try testEnv(alloc);
    _ = env.orderedRemove("SHED_NO_GC");
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const code = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{"build"},
        .zig_exe = fake_zig,
        .store_root = store_root,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expect(!tree.exists(io, try store.entryDir(alloc, gone_key)));
    try testing.expectEqual(@as(usize, 0), out_writer.buffered().len);
    try testing.expect(store.sweepDue(alloc, Store.default_sweep_interval_ns, wallNs(io)) == false);
}

test "wrap unshares hardlinked outputs before an incremental build" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const project = try Io.Dir.path.join(alloc, &.{ root, "project" });
    try writeBlankProject(alloc, io, project);
    const fake_zig = try Io.Dir.path.join(alloc, &.{ root, "fake-zig" });
    try writeFakeZig(io, fake_zig, 0);
    const log_path = try Io.Dir.path.join(alloc, &.{ root, "zig.log" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });

    var env = try testEnv(alloc);
    try env.put("FAKE_ZIG_LOG", log_path);
    var out_buf: [1024]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buf);

    const first = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{"build"},
        .zig_exe = fake_zig,
        .store_root = store_root,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), first);

    var store: Store = .init(alloc, io, store_root);
    const key = try Store.keyFor(alloc, project);
    const cache = try store.cacheDir(alloc, key);
    const o_dir = try Io.Dir.path.join(alloc, &.{ cache, "o", "abcd" });
    try Io.Dir.cwd().createDirPath(io, o_dir);
    const shared_path = try Io.Dir.path.join(alloc, &.{ o_dir, "binary" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = shared_path, .data = "binary-bytes" });
    const other = try Io.Dir.path.join(alloc, &.{ root, "other-link" });
    try Io.Dir.hardLink(Io.Dir.cwd(), shared_path, Io.Dir.cwd(), other, io, .{});
    const before = try Io.Dir.cwd().statFile(io, shared_path, .{});
    try testing.expectEqual(@as(u32, 2), before.nlink);

    const second = try run(.{
        .io = io,
        .alloc = alloc,
        .env = &env,
        .cwd = project,
        .args = &.{ "build", "-fincremental" },
        .zig_exe = fake_zig,
        .store_root = store_root,
        .out = &out_writer,
    });
    try testing.expectEqual(@as(u8, 0), second);

    const after = try Io.Dir.cwd().statFile(io, shared_path, .{});
    try testing.expectEqual(@as(u32, 1), after.nlink);
    const rec = store.readRecord(alloc, key) orelse return error.TestUnexpectedResult;
    try testing.expect(rec.incremental);
}

test "global reset notice is one stderr line" {
    var buf: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&buf);
    writeGlobalResetNotice(&out, 74 * 1024 * 1024 * 1024, 40 * 1024 * 1024 * 1024);
    try testing.expectEqualStrings(
        "shed: reset global cache (74 GiB apparent over 40 GiB budget); this build starts cold\n",
        out.buffered(),
    );
}

test "policy reads the environment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var env: EnvironMap = .init(alloc);
    try env.put("SHED_NO_GC", "1");
    try env.put("SHED_IDLE_DAYS", "3");
    try env.put("SHED_MAX_SIZE", "5G");
    try env.put("SHED_GLOBAL_MAX_SIZE", "2G");
    try env.put("SHED_GC_INTERVAL", "30m");
    var buf: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&buf);
    const policy = policyFromEnv(&env, &out);
    try testing.expectEqual(false, policy.auto_gc);
    try testing.expectEqual(@as(u32, 3), policy.idle_days);
    try testing.expectEqual(@as(u64, 5 * 1024 * 1024 * 1024), policy.max_size);
    try testing.expectEqual(@as(u64, 2 * 1024 * 1024 * 1024), policy.global_max_size);
    try testing.expectEqual(@as(i64, 30 * 60 * 1_000_000_000), policy.sweep_interval_ns);
    try testing.expectEqual(@as(usize, 0), out.buffered().len);
}

test "policy ignores a bad value and keeps the rest" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var env: EnvironMap = .init(alloc);
    try env.put("SHED_IDLE_DAYS", "nope");
    try env.put("SHED_MAX_SIZE", "2G");
    try env.put("SHED_GLOBAL_MAX_SIZE", "nope");
    var buf: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&buf);
    const policy = policyFromEnv(&env, &out);
    try testing.expectEqual(Store.default_idle_days, policy.idle_days);
    try testing.expectEqual(@as(u64, 2 * 1024 * 1024 * 1024), policy.max_size);
    try testing.expectStringStartsWith(out.buffered(), "shed: ignoring SHED_IDLE_DAYS=nope");
    try testing.expect(std.mem.find(
        u8,
        out.buffered(),
        "shed: ignoring SHED_GLOBAL_MAX_SIZE=nope",
    ) != null);
}
