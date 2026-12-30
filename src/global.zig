//! A private overlay view of Zig's global cache for one invocation.
//!
//! Zig compiles the build runner and compiler_rt into the global cache, and
//! locks their manifests while compiling. Every `zig build` on a machine
//! therefore shares those manifest inodes, so a cold compile in one checkout
//! blocks every other build. This module gives each invocation a private
//! overlayfs view: its own manifest and ZIR upper layer over a shared lower
//! layer, with compiled outputs and package tarballs promoted back to a shared
//! store after the build.
//!
//! Layout under `$SHED_CACHE_DIR/global/v2`:
//!
//! ```text
//! shared/o/             compiled outputs shared by all views
//! shared/p/             package tarballs shared by all views
//! shared/.seeded        marker: the shared layer was seeded
//! tools/<id>/h/         global manifests for one real zig executable
//! tools/<id>/z/         global ZIR for one real zig executable
//! tools/<id>/b/         generated builtins for one real zig executable
//! tools/<id>/.seeded    marker: the tool layer was seeded
//! runs/<random>/upper/  writable upper layer for one invocation
//! runs/<random>/work/   overlay work directory for one invocation
//! runs/<random>/lease.lock shared for the life of the run
//! .generation.lock     shared by runs, exclusive for one generation reset
//! view/                 fixed mountpoint exported as ZIG_GLOBAL_CACHE_DIR
//! ```
//!
//! `view` is one fixed path under the store, not a path containing the random
//! run name. Every private mount namespace mounts that same path, so the path
//! embedded in compiled artifacts is identical for every build and outputs
//! deduplicate. The mountpoint itself stays an empty directory on the host.
//!
//! The shared and tool layers are seeded once from the machine's legacy Zig
//! global cache with reflink (`FICLONE`) only. If cloning is unavailable they
//! start with a valid empty layout instead of copying bytes. Every `h/` file
//! opened writable is copied up into the private upper layer, so manifest locks
//! never cross invocations. On exit, new or changed `h/` manifests, new `o/`
//! and `b/` directory entries, and new `p/` files are copied to a fresh temp
//! path and atomically renamed into the shared layers. `z/` is never promoted.
//!
//! A run is assembled under `runs/.tmp-<random>`. Its run lease exists before
//! an atomic rename publishes it under `runs/`. The run and generation leases
//! stay held through unmount and promotion. Cleanup takes the run lease
//! exclusively without waiting. Collection never traverses `global/v1`.
//!
//! V2 starts cold and never reads the legacy Zig cache. Missing directories
//! are recreated empty even when their `.seeded` markers survive. A collector
//! can therefore rename tools and outputs into trash, recreate them, and let
//! interrupted trash recovery finish without reviving stale manifests.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const EnvironMap = std.process.Environ.Map;
const testing = std.testing;
const builtin = @import("builtin");

const lease_test = @import("lease_test.zig");
const Store = @import("Store.zig");
const tree = @import("tree.zig");

const log = std.log.scoped(.shed);

/// Linux FICLONE ioctl (`_IOW(0x94, 9, int)`).
const reflink_ioctl: u32 = 0x40049409;
/// A run directory older than this is removed by `shed gc`.
pub const stale_run_ns: i64 = 24 * 60 * 60 * 1_000_000_000;
pub const generation_lease_name = ".generation.lock";
pub const run_lease_name = "lease.lock";
pub const run_tool_id_name = "tool_id";
pub const retention_marker_name = ".no-legacy-seed";
const run_temp_prefix = ".tmp-";
const coordination_name = ".coordination";
const leases_name = ".leases";
const shared_lease_name = "shared.lock";
const seed_marker_name = ".seeded";

const CloneResult = enum { cloned, unsupported };
const CloneError = error{ NoSpaceLeft, DiskQuota, InputOutput, CloneFailed };
const CloneFn = *const fn (?*anyopaque, Io, Io.File, Io.File) CloneError!CloneResult;

fn kernelClone(
    _: ?*anyopaque,
    io: Io,
    src: Io.File,
    dest: Io.File,
) CloneError!CloneResult {
    _ = io;
    if (builtin.os.tag != .linux) return .unsupported;
    const rc = linux.ioctl(dest.handle, reflink_ioctl, @intCast(src.handle));
    return cloneResultForErrno(linux.errno(rc));
}

fn cloneResultForErrno(err: linux.E) CloneError!CloneResult {
    return switch (err) {
        .SUCCESS => .cloned,
        .OPNOTSUPP, .XDEV, .NOSYS, .NOTTY, .INVAL => .unsupported,
        .NOSPC => error.NoSpaceLeft,
        .DQUOT => error.DiskQuota,
        .IO => error.InputOutput,
        else => error.CloneFailed,
    };
}

pub const Paths = struct {
    root: []const u8,
    shared: []const u8,
    shared_o: []const u8,
    shared_p: []const u8,
    tools: []const u8,
    runs: []const u8,
    generation_lease: []const u8,
    coordination: []const u8,
    leases: []const u8,
    leases_tools: []const u8,
    view: []const u8,
};

pub fn paths(alloc: Allocator, store: *const Store) !Paths {
    const root = try Io.Dir.path.join(alloc, &.{ store.root, "global", "v2" });
    const shared = try Io.Dir.path.join(alloc, &.{ root, "shared" });
    const shared_o = try Io.Dir.path.join(alloc, &.{ shared, "o" });
    const shared_p = try Io.Dir.path.join(alloc, &.{ shared, "p" });
    const tools = try Io.Dir.path.join(alloc, &.{ root, "tools" });
    const runs = try Io.Dir.path.join(alloc, &.{ root, "runs" });
    const generation_lease = try Io.Dir.path.join(alloc, &.{ root, generation_lease_name });
    const coordination = try Io.Dir.path.join(alloc, &.{ root, coordination_name });
    const leases = try Io.Dir.path.join(alloc, &.{ root, leases_name });
    const leases_tools = try Io.Dir.path.join(alloc, &.{ leases, "tools" });
    const view = try Io.Dir.path.join(alloc, &.{ root, "view" });
    return .{
        .root = root,
        .shared = shared,
        .shared_o = shared_o,
        .shared_p = shared_p,
        .tools = tools,
        .runs = runs,
        .generation_lease = generation_lease,
        .coordination = coordination,
        .leases = leases,
        .leases_tools = leases_tools,
        .view = view,
    };
}

pub fn viewDir(alloc: Allocator, store: *const Store) ![]const u8 {
    const p = try paths(alloc, store);
    return p.view;
}

/// The directory name for a Zig executable: BLAKE3 of its real path. Nix store
/// builds of Zig get distinct ids even when they share a version string.
pub fn toolId(alloc: Allocator, io: Io, zig_exe: []const u8) ![]const u8 {
    const real = Io.Dir.cwd().realPathFileAlloc(io, zig_exe, alloc) catch zig_exe;
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(real, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return alloc.dupe(u8, &hex);
}

/// The legacy global cache to seed from, or null when the overlay must not
/// run. An explicit `ZIG_GLOBAL_CACHE_DIR` outside the default `~/.cache/zig`
/// is respected as-is for test harnesses; `SHED_GLOBAL_CACHE=off` disables
/// the overlay; non-Linux has no unprivileged overlay path here.
pub fn overlayLegacyRoot(
    alloc: Allocator,
    env: *const EnvironMap,
    cwd: []const u8,
) ?[]const u8 {
    if (builtin.os.tag != .linux) return null;
    if (env.get("SHED_GLOBAL_CACHE")) |value| {
        if (ascii.eqlIgnoreCase(value, "off") or
            std.mem.eql(u8, value, "0") or
            ascii.eqlIgnoreCase(value, "false") or
            ascii.eqlIgnoreCase(value, "no")) return null;
    }
    const default_dir = defaultGlobalCache(alloc, env, cwd) orelse return null;
    if (env.get("ZIG_GLOBAL_CACHE_DIR")) |raw| {
        if (raw.len > 0) {
            const explicit = makeAbsolute(alloc, cwd, raw) catch return null;
            if (!pathUnder(explicit, default_dir)) return null;
        }
    }
    // Seed from the root of the legacy cache, not a version subdirectory an
    // environment may point at; the root holds the outputs worth keeping.
    return default_dir;
}

fn defaultGlobalCache(alloc: Allocator, env: *const EnvironMap, cwd: []const u8) ?[]const u8 {
    if (env.get("XDG_CACHE_HOME")) |cache_home| {
        if (cache_home.len > 0) {
            const joined = Io.Dir.path.join(alloc, &.{ cache_home, "zig" }) catch return null;
            return makeAbsolute(alloc, cwd, joined) catch null;
        }
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) {
            const joined = Io.Dir.path.join(alloc, &.{ home, ".cache", "zig" }) catch return null;
            return makeAbsolute(alloc, cwd, joined) catch null;
        }
    }
    return null;
}

fn makeAbsolute(alloc: Allocator, cwd: []const u8, path: []const u8) ![]const u8 {
    if (Io.Dir.path.isAbsolute(path)) return Io.Dir.path.resolveAlloc(alloc, &.{path});
    return Io.Dir.path.resolveAlloc(alloc, &.{ cwd, path });
}

fn pathUnder(path: []const u8, base: []const u8) bool {
    if (std.mem.eql(u8, path, base)) return true;
    if (path.len <= base.len) return false;
    return std.mem.startsWith(u8, path, base) and path[base.len] == '/';
}

pub const Run = struct {
    alloc: Allocator,
    io: Io,
    store: *Store,
    tool_id: []const u8,
    run_dir: []const u8,
    upper_dir: []const u8,
    work_dir: []const u8,
    view_dir: []const u8,
    run_lease: Store.Lease,
    generation_lease: Store.Lease,
    mounted: bool,

    /// Unmount, promote the upper layer into the shared store, and remove the
    /// run directory. Promotion failures are logged and never change the
    /// child's exit code. Every lease stays held until cleanup finishes.
    pub fn finish(self: *Run, exit_code: u8) void {
        defer self.releaseLeases();
        if (self.mounted and builtin.os.tag == .linux) {
            if (self.alloc.dupeSentinel(u8, self.view_dir, 0)) |view_z| {
                _ = linux.umount2(view_z.ptr, linux.MNT.DETACH);
            } else |_| {}
            self.mounted = false;
        }
        promote(
            self.alloc,
            self.io,
            self.store,
            self.tool_id,
            self.upper_dir,
            exit_code,
        ) catch |err| {
            log.debug("global cache promote failed: {t}", .{err});
        };
        cleanupRun(self.alloc, self.io, self.run_dir);
    }

    fn releaseLeases(self: *Run) void {
        self.run_lease.release();
        self.generation_lease.release();
    }
};

fn acquireGenerationLease(alloc: Allocator, store: *Store) !Store.Lease {
    const p = try paths(alloc, store);
    try Io.Dir.cwd().createDirPath(store.io, p.runs);
    const file = try Io.Dir.cwd().createFile(store.io, p.generation_lease, .{
        .read = true,
        .truncate = false,
        .lock = .shared,
    });
    return .{ .file = file, .io = store.io };
}

/// Try to exclude every v2 run from the generation. The stable lease file is
/// outside both reset targets, so no extra acquisition coordination is needed.
pub fn tryAcquireGenerationLease(alloc: Allocator, store: *Store) !?Store.Lease {
    const p = try paths(alloc, store);
    try Io.Dir.cwd().createDirPath(store.io, p.runs);
    const file = try Io.Dir.cwd().createFile(store.io, p.generation_lease, .{
        .read = true,
        .truncate = false,
    });
    errdefer file.close(store.io);
    const locked = try file.tryLock(store.io, .exclusive);
    if (!locked) {
        file.close(store.io);
        return null;
    }
    return .{ .file = file, .io = store.io };
}

fn openCoordination(alloc: Allocator, store: *Store, lock: Io.File.Lock) !Io.File {
    const p = try paths(alloc, store);
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(store.io, p.runs);
    try cwd.createDirPath(store.io, p.leases_tools);
    return cwd.createFile(store.io, p.coordination, .{
        .read = true,
        .truncate = false,
        .lock = lock,
    });
}

/// Exclude run setup while the caller checks a layer lease and renames that
/// layer. Release the returned file with `Store.unlockFile`.
pub fn lockCoordination(alloc: Allocator, store: *Store) !Io.File {
    return openCoordination(alloc, store, .exclusive);
}

fn tryAcquireLayerLease(store: *Store, path: []const u8) !?Store.Lease {
    const file = try Io.Dir.cwd().createFile(store.io, path, .{
        .read = true,
        .truncate = false,
    });
    errdefer file.close(store.io);
    const locked = try file.tryLock(store.io, .exclusive);
    if (!locked) {
        file.close(store.io);
        return null;
    }
    return .{ .file = file, .io = store.io };
}

/// Check the shared lower layer without waiting. The caller holds the global
/// coordination lock through this check and any rename that follows it.
pub fn tryAcquireSharedLayerLease(alloc: Allocator, store: *Store) !?Store.Lease {
    const p = try paths(alloc, store);
    const path = try Io.Dir.path.join(alloc, &.{ p.leases, shared_lease_name });
    return tryAcquireLayerLease(store, path);
}

fn toolLayerLeasePath(alloc: Allocator, p: Paths, tool_id: []const u8) ![]const u8 {
    if (!validToolId(tool_id)) return error.InvalidToolId;
    const name = try alloc.print("{s}.lock", .{tool_id});
    return Io.Dir.path.join(alloc, &.{ p.leases_tools, name });
}

/// Check one tool lower layer without waiting. The caller holds the global
/// coordination lock through this check and any rename that follows it.
pub fn tryAcquireToolLayerLease(
    alloc: Allocator,
    store: *Store,
    tool_id: []const u8,
) !?Store.Lease {
    const p = try paths(alloc, store);
    const path = try toolLayerLeasePath(alloc, p, tool_id);
    return tryAcquireLayerLease(store, path);
}

/// Read and validate the tool id published with a run. Invalid or unreadable
/// metadata is an error, so retention can fail closed instead of guessing.
pub fn readRunToolId(alloc: Allocator, io: Io, run_dir: []const u8) ![]const u8 {
    const path = try Io.Dir.path.join(alloc, &.{ run_dir, run_tool_id_name });
    const id = try Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(65));
    if (!validToolId(id)) return error.InvalidRunToolId;
    return id;
}

fn validToolId(id: []const u8) bool {
    if (id.len != 64) return false;
    for (id) |char| {
        if (ascii.isDigit(char)) continue;
        if (char >= 'a' and char <= 'f') continue;
        return false;
    }
    return true;
}

/// Try to exclude a running process from its published run directory. A
/// missing lease is an error. Legacy runs need that distinction for safety.
pub fn tryAcquireRunLease(alloc: Allocator, io: Io, run_dir: []const u8) !?Store.Lease {
    const path = try Io.Dir.path.join(alloc, &.{ run_dir, run_lease_name });
    const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    errdefer file.close(io);
    const locked = try file.tryLock(io, .exclusive);
    if (!locked) {
        file.close(io);
        return null;
    }
    return .{ .file = file, .io = io };
}

fn acquireRunLease(io: Io, path: []const u8) !Store.Lease {
    const file = try Io.Dir.cwd().createFile(io, path, .{
        .read = true,
        .truncate = false,
        .lock = .shared,
    });
    return .{ .file = file, .io = io };
}

const PublishedRun = struct {
    run_dir: []const u8,
    upper_dir: []const u8,
    work_dir: []const u8,
    lease: Store.Lease,
};

fn publishRun(alloc: Allocator, io: Io, p: Paths) !PublishedRun {
    var random: [16]u8 = undefined;
    io.random(&random);
    const run_name = try alloc.dupe(u8, &std.fmt.bytesToHex(random, .lower));
    const temp_name = try alloc.print("{s}{s}", .{ run_temp_prefix, run_name });
    const temp_dir = try Io.Dir.path.join(alloc, &.{ p.runs, temp_name });
    const run_dir = try Io.Dir.path.join(alloc, &.{ p.runs, run_name });
    const temp_upper = try Io.Dir.path.join(alloc, &.{ temp_dir, "upper" });
    const temp_work = try Io.Dir.path.join(alloc, &.{ temp_dir, "work" });
    const upper_dir = try Io.Dir.path.join(alloc, &.{ run_dir, "upper" });
    const work_dir = try Io.Dir.path.join(alloc, &.{ run_dir, "work" });
    errdefer cleanupRun(alloc, io, temp_dir);

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, temp_upper);
    try cwd.createDirPath(io, temp_work);
    const lease_path = try Io.Dir.path.join(alloc, &.{ temp_dir, run_lease_name });
    var lease = try acquireRunLease(io, lease_path);
    errdefer lease.release();

    // A scanner sees either no run or a complete run with its lease held.
    try cwd.renamePreserve(temp_dir, cwd, run_dir, io);
    return .{
        .run_dir = run_dir,
        .upper_dir = upper_dir,
        .work_dir = work_dir,
        .lease = lease,
    };
}

fn prepareRun(alloc: Allocator, io: Io, store: *Store, tool_id: []const u8) !Run {
    const p = try paths(alloc, store);
    var generation_lease = try acquireGenerationLease(alloc, store);
    errdefer generation_lease.release();
    const published = try publishRun(alloc, io, p);

    return .{
        .alloc = alloc,
        .io = io,
        .store = store,
        .tool_id = tool_id,
        .run_dir = published.run_dir,
        .upper_dir = published.upper_dir,
        .work_dir = published.work_dir,
        .view_dir = p.view,
        .run_lease = published.lease,
        .generation_lease = generation_lease,
        .mounted = false,
    };
}

/// Create the cold layout and a run directory, then mount the private overlay
/// view. Must run on Linux in the process that will spawn Zig.
pub fn begin(
    alloc: Allocator,
    io: Io,
    store: *Store,
    zig_exe: []const u8,
) !Run {
    if (builtin.os.tag != .linux) return error.OverlayUnsupported;
    const tool_id = try toolId(alloc, io, zig_exe);
    var active = try prepareRun(alloc, io, store, tool_id);
    errdefer active.finish(1);
    try ensureLayout(alloc, io, store, tool_id);

    const p = try paths(alloc, store);
    const tool_dir = try Io.Dir.path.join(alloc, &.{ p.tools, tool_id });
    try mountOverlay(alloc, io, p.view, tool_dir, p.shared, active.upper_dir, active.work_dir);
    active.mounted = true;
    return active;
}

/// Create empty `shared/{o,p}` and `tools/<id>/{h,z,b}` layouts. V2 never
/// reads the legacy global cache. Missing directories are recreated even when
/// their markers survive. Concurrent first invocations serialize on a seed
/// lock; later invocations take no lock.
pub fn ensureLayout(
    alloc: Allocator,
    io: Io,
    store: *Store,
    tool_id: []const u8,
) !void {
    return ensureLayoutWith(alloc, io, store, "", tool_id, .{
        .require_reflink = true,
        .skip_legacy = true,
    });
}

fn ensureLayoutWith(
    alloc: Allocator,
    io: Io,
    store: *Store,
    legacy: []const u8,
    tool_id: []const u8,
    options: CopyOptions,
) !void {
    const p = try paths(alloc, store);
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, p.root);
    try cwd.createDirPath(io, p.shared);
    try cwd.createDirPath(io, p.tools);
    try cwd.createDirPath(io, p.runs);
    try cwd.createDirPath(io, p.view);

    const shared_marker = try Io.Dir.path.join(alloc, &.{ p.shared, seed_marker_name });
    const tool_dir = try Io.Dir.path.join(alloc, &.{ p.tools, tool_id });
    const tool_marker = try Io.Dir.path.join(alloc, &.{ tool_dir, seed_marker_name });
    if (tree.exists(io, shared_marker)) {
        try cwd.createDirPath(io, p.shared_o);
        try cwd.createDirPath(io, p.shared_p);
    }
    if (tree.exists(io, tool_marker)) try ensureToolDirs(alloc, io, tool_dir);
    if (tree.exists(io, shared_marker) and tree.exists(io, tool_marker)) return;

    const lock_path = try Io.Dir.path.join(alloc, &.{ p.root, ".seed.lock" });
    const lock = try cwd.createFile(io, lock_path, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
    });
    defer {
        lock.unlock(io);
        lock.close(io);
    }

    if (!tree.exists(io, shared_marker)) {
        try seedShared(alloc, io, legacy, p, options);
        try writeMarker(io, shared_marker);
    }
    if (!tree.exists(io, tool_marker)) {
        try seedTool(alloc, io, legacy, p.tools, tool_dir, tool_marker, options);
    }
}

fn seedShared(
    alloc: Allocator,
    io: Io,
    legacy: []const u8,
    p: Paths,
    options: CopyOptions,
) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, p.shared);
    const names = [_][]const u8{ "o", "p" };
    const dests = [_][]const u8{ p.shared_o, p.shared_p };
    var temps: [2]?[]const u8 = .{ null, null };
    errdefer {
        for (temps) |maybe_tmp| {
            if (maybe_tmp) |tmp| cwd.deleteTree(io, tmp) catch |err| {
                log.debug("seed temp dir was not removed: {t}", .{err});
            };
        }
    }

    var cold = false;
    for (names, 0..) |name, i| {
        if (tree.exists(io, dests[i])) continue;
        var random: [8]u8 = undefined;
        io.random(&random);
        const suffix = std.fmt.bytesToHex(random, .lower);
        const tmp_name = try alloc.print(".{s}.tmp-{s}", .{ name, suffix });
        const tmp = try Io.Dir.path.join(alloc, &.{ p.shared, tmp_name });
        try cwd.createDirPath(io, tmp);
        temps[i] = tmp;
        if (cold or options.skip_legacy) continue;
        const src = try Io.Dir.path.join(alloc, &.{ legacy, name });
        if (!tree.exists(io, src)) continue;
        var tree_options = options;
        tree_options.skip_hidden = true;
        copyTreeReflink(alloc, io, src, tmp, tree_options) catch |err| switch (err) {
            error.ReflinkUnsupported => cold = true,
            else => return err,
        };
    }

    if (cold) {
        for (temps) |maybe_tmp| {
            const tmp = maybe_tmp orelse continue;
            try cwd.deleteTree(io, tmp);
            try cwd.createDirPath(io, tmp);
        }
    }

    for (temps, 0..) |maybe_tmp, i| {
        const tmp = maybe_tmp orelse continue;
        cwd.renamePreserve(tmp, cwd, dests[i], io) catch |err| switch (err) {
            error.PathAlreadyExists => cwd.deleteTree(io, tmp) catch |delete_err| {
                log.debug("seed temp dir was not removed: {t}", .{delete_err});
            },
            else => return err,
        };
        temps[i] = null;
    }
    try cwd.createDirPath(io, p.shared_o);
    try cwd.createDirPath(io, p.shared_p);
}

fn seedTool(
    alloc: Allocator,
    io: Io,
    legacy: []const u8,
    tools_dir: []const u8,
    tool_dir: []const u8,
    marker: []const u8,
    options: CopyOptions,
) !void {
    const cwd = Io.Dir.cwd();
    var random: [8]u8 = undefined;
    io.random(&random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    const tmp_name = try alloc.print(".tmp-{s}", .{suffix});
    const tmp = try Io.Dir.path.join(alloc, &.{ tools_dir, tmp_name });
    try cwd.createDirPath(io, tmp);
    errdefer cwd.deleteTree(io, tmp) catch |err| {
        log.debug("seed temp dir was not removed: {t}", .{err});
    };

    const tmp_h = try Io.Dir.path.join(alloc, &.{ tmp, "h" });
    const tmp_z = try Io.Dir.path.join(alloc, &.{ tmp, "z" });
    const tmp_b = try Io.Dir.path.join(alloc, &.{ tmp, "b" });
    try cwd.createDirPath(io, tmp_h);
    try cwd.createDirPath(io, tmp_z);
    try cwd.createDirPath(io, tmp_b);

    // Seed manifests and ZIR. Builtins are not seeded: their content differs
    // between tool variants, and promoting a changed builtin replaces it.
    var cold = false;
    var h_options = options;
    h_options.skip_timestamp = true;
    h_options.skip_hidden = true;
    const legacy_h = try Io.Dir.path.join(alloc, &.{ legacy, "h" });
    if (!options.skip_legacy and tree.exists(io, legacy_h)) {
        copyTreeReflink(alloc, io, legacy_h, tmp_h, h_options) catch |err| switch (err) {
            error.ReflinkUnsupported => cold = true,
            else => return err,
        };
    }
    var z_options = options;
    z_options.skip_hidden = true;
    const legacy_z = try Io.Dir.path.join(alloc, &.{ legacy, "z" });
    if (!cold and !options.skip_legacy and tree.exists(io, legacy_z)) {
        copyTreeReflink(alloc, io, legacy_z, tmp_z, z_options) catch |err| switch (err) {
            error.ReflinkUnsupported => cold = true,
            else => return err,
        };
    }
    if (cold) {
        try cwd.deleteTree(io, tmp);
        try cwd.createDirPath(io, tmp);
        try cwd.createDirPath(io, tmp_h);
        try cwd.createDirPath(io, tmp_z);
        try cwd.createDirPath(io, tmp_b);
    }
    const tmp_marker = try Io.Dir.path.join(alloc, &.{ tmp, seed_marker_name });
    try writeMarker(io, tmp_marker);

    cwd.renamePreserve(tmp, cwd, tool_dir, io) catch |err| switch (err) {
        error.PathAlreadyExists => {
            cwd.deleteTree(io, tmp) catch |delete_err| {
                log.debug("seed temp dir was not removed: {t}", .{delete_err});
            };
        },
        else => return err,
    };
    try ensureToolDirs(alloc, io, tool_dir);
    if (!tree.exists(io, marker)) try writeMarker(io, marker);
}

fn ensureToolDirs(alloc: Allocator, io: Io, tool_dir: []const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, try Io.Dir.path.join(alloc, &.{ tool_dir, "h" }));
    try cwd.createDirPath(io, try Io.Dir.path.join(alloc, &.{ tool_dir, "z" }));
    try cwd.createDirPath(io, try Io.Dir.path.join(alloc, &.{ tool_dir, "b" }));
}

fn writeMarker(io: Io, path: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "1\n" });
}

const CopyOptions = struct {
    /// Seed copies fail with ReflinkUnsupported instead of copying bytes.
    require_reflink: bool = false,
    /// A retention tombstone starts every missing layout empty.
    skip_legacy: bool = false,
    clone: CloneFn = kernelClone,
    clone_ctx: ?*anyopaque = null,
    skip_timestamp: bool = false,
    skip_hidden: bool = false,
};

fn copyTreeReflink(
    alloc: Allocator,
    io: Io,
    src_root: []const u8,
    dest_root: []const u8,
    options: CopyOptions,
) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dest_root);
    var dir = cwd.openDir(io, src_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (options.skip_hidden and entry.basename.len > 0 and entry.basename[0] == '.') continue;
        if (options.skip_timestamp and std.mem.eql(u8, entry.basename, "timestamp")) continue;
        const src = try Io.Dir.path.join(alloc, &.{ src_root, entry.path });
        const dest = try Io.Dir.path.join(alloc, &.{ dest_root, entry.path });
        switch (entry.kind) {
            .directory => try cwd.createDirPath(io, dest),
            .file => {
                const parent = Io.Dir.path.dirname(dest) orelse dest_root;
                try cwd.createDirPath(io, parent);
                const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
                copyFile(
                    io,
                    src,
                    dest,
                    permissionBits(stat.permissions),
                    options,
                ) catch |err| switch (err) {
                    // The legacy cache is live while it is seeded; an entry
                    // replaced mid-walk is a miss later, not a failed seed.
                    error.FileNotFound => continue,
                    else => return err,
                };
            },
            .sym_link => {
                var link_buf: [4096]u8 = undefined;
                const len = entry.dir.readLink(io, entry.basename, &link_buf) catch continue;
                const parent = Io.Dir.path.dirname(dest) orelse dest_root;
                try cwd.createDirPath(io, parent);
                cwd.symLink(io, link_buf[0..len], dest, .{}) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
            },
            else => {},
        }
    }
}

fn permissionBits(permissions: Io.File.Permissions) Io.File.Permissions {
    return .fromMode(permissions.toMode() & 0o7777);
}

fn copyFile(
    io: Io,
    src_path: []const u8,
    dest_path: []const u8,
    permissions: Io.File.Permissions,
    options: CopyOptions,
) !void {
    const cwd = Io.Dir.cwd();
    const src = try cwd.openFile(io, src_path, .{ .mode = .read_only });
    defer src.close(io);
    const dest = try cwd.createFile(io, dest_path, .{
        .read = true,
        .truncate = true,
        .permissions = permissions,
    });
    errdefer cwd.deleteFile(io, dest_path) catch |delete_err| {
        log.debug("copy destination was not removed: {t}", .{delete_err});
    };
    defer dest.close(io);

    switch (try options.clone(options.clone_ctx, io, src, dest)) {
        .cloned => {
            try dest.setPermissions(io, permissions);
            return;
        },
        .unsupported => {
            if (options.require_reflink) return error.ReflinkUnsupported;
        },
    }

    try copyBytes(io, src, dest);
    try dest.setPermissions(io, permissions);
}

fn copyBytes(io: Io, src: Io.File, dest: Io.File) !void {
    var in_buf: [4096]u8 = undefined;
    var reader = src.reader(io, &in_buf);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch {
            return reader.err orelse error.ReadFailed;
        };
        if (n == 0) break;
        try dest.writeStreamingAll(io, chunk[0..n]);
    }
}

fn mountOverlay(
    alloc: Allocator,
    io: Io,
    view: []const u8,
    tools: []const u8,
    shared: []const u8,
    upper: []const u8,
    work: []const u8,
) !void {
    if (builtin.os.tag != .linux) return error.OverlayUnsupported;
    const euid = linux.geteuid();
    const egid = linux.getegid();

    const unshare_user = linux.unshare(linux.CLONE.NEWUSER);
    if (linux.errno(unshare_user) != .SUCCESS) return error.UnshareUserFailed;
    try writeProcFile(io, "/proc/self/setgroups", "deny\n");
    // Identity keeps normal file permissions intact. The namespace still
    // grants the capabilities needed for this private mount before exec.
    const uid_map = try alloc.print("{d} {d} 1\n", .{ euid, euid });
    try writeProcFile(io, "/proc/self/uid_map", uid_map);
    const gid_map = try alloc.print("{d} {d} 1\n", .{ egid, egid });
    try writeProcFile(io, "/proc/self/gid_map", gid_map);

    const unshare_mount = linux.unshare(linux.CLONE.NEWNS);
    if (linux.errno(unshare_mount) != .SUCCESS) return error.UnshareMountFailed;

    const make_private = linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0);
    if (linux.errno(make_private) != .SUCCESS) return error.MountPrivateFailed;

    const opts = try alloc.print(
        "lowerdir={s}:{s},upperdir={s},workdir={s},userxattr",
        .{ tools, shared, upper, work },
    );
    const opts_z = try alloc.dupeSentinel(u8, opts, 0);
    const view_z = try alloc.dupeSentinel(u8, view, 0);
    const mounted = linux.mount(
        "overlay",
        view_z.ptr,
        "overlay",
        0,
        @intFromPtr(opts_z.ptr),
    );
    if (linux.errno(mounted) != .SUCCESS) return error.OverlayMountFailed;
}

fn writeProcFile(io: Io, path: []const u8, data: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

/// Copy new and changed upper entries into the shared store. Exact targets are
/// copied to a fresh temp path before an atomic non-replacing rename, because
/// overlayfs tags directories created in the upper layer with its own xattrs.
pub fn promote(
    alloc: Allocator,
    io: Io,
    store: *Store,
    tool_id: []const u8,
    upper_dir: []const u8,
    exit_code: u8,
) !void {
    return promoteWithOptions(alloc, io, store, tool_id, upper_dir, exit_code, .{});
}

fn promoteWithOptions(
    alloc: Allocator,
    io: Io,
    store: *Store,
    tool_id: []const u8,
    upper_dir: []const u8,
    exit_code: u8,
    options: CopyOptions,
) !void {
    // A failed or interrupted build can leave a partial output directory or a
    // manifest that was never finalized. Never publish any of it: a partial
    // `o/<digest>` in the shared lower layer would poison later hits.
    if (exit_code != 0) return;
    const p = try paths(alloc, store);
    const tool_dir = try Io.Dir.path.join(alloc, &.{ p.tools, tool_id });
    try ensureToolDirs(alloc, io, tool_dir);

    // Manifests come last. A manifest without its output is a permanent stale
    // hit, so any output failure stops this promotion before the h/ pass.
    const outputs_complete = try promoteDirEntries(
        alloc,
        io,
        try Io.Dir.path.join(alloc, &.{ upper_dir, "o" }),
        p.shared_o,
        options,
    );
    const builtins_complete = try promoteDirEntries(
        alloc,
        io,
        try Io.Dir.path.join(alloc, &.{ upper_dir, "b" }),
        try Io.Dir.path.join(alloc, &.{ tool_dir, "b" }),
        options,
    );
    if (!outputs_complete or !builtins_complete) return error.IncompleteOutputPromotion;

    try promoteManifests(
        alloc,
        io,
        try Io.Dir.path.join(alloc, &.{ upper_dir, "h" }),
        try Io.Dir.path.join(alloc, &.{ tool_dir, "h" }),
    );
    _ = try promoteEntries(
        .promote_new,
        alloc,
        io,
        try Io.Dir.path.join(alloc, &.{ upper_dir, "p" }),
        p.shared_p,
        options,
    );
    // z/ is deliberately never promoted: ZIR is rewritten in place and its
    // header records source metadata from the private view.
}

fn promoteManifests(
    alloc: Allocator,
    io: Io,
    upper_h: []const u8,
    target_h: []const u8,
) !void {
    const cwd = Io.Dir.cwd();
    var dir = cwd.openDir(io, upper_h, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, "timestamp")) continue;
        const src = try Io.Dir.path.join(alloc, &.{ upper_h, entry.name });
        const dest = try Io.Dir.path.join(alloc, &.{ target_h, entry.name });
        if (filesEqual(alloc, io, src, dest)) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        var random: [8]u8 = undefined;
        io.random(&random);
        const suffix = std.fmt.bytesToHex(random, .lower);
        const tmp_name = try alloc.print(".tmp-{s}-{s}", .{ suffix, entry.name });
        const tmp = try Io.Dir.path.join(alloc, &.{ target_h, tmp_name });
        copyFile(io, src, tmp, permissionBits(stat.permissions), .{}) catch |err| {
            log.debug("manifest promote copy failed: {t}", .{err});
            continue;
        };
        Io.Dir.renameAbsolute(tmp, dest, io) catch |err| {
            cwd.deleteFile(io, tmp) catch |delete_err| {
                log.debug("manifest temp file was not removed: {t}", .{delete_err});
            };
            log.debug("manifest promote rename failed: {t}", .{err});
        };
    }
}

fn promoteDirEntries(
    alloc: Allocator,
    io: Io,
    upper_dir: []const u8,
    target_dir: []const u8,
    options: CopyOptions,
) !bool {
    return promoteEntries(.dirs, alloc, io, upper_dir, target_dir, options);
}

fn promoteEntries(
    comptime mode: enum { dirs, promote_new },
    alloc: Allocator,
    io: Io,
    upper_dir: []const u8,
    target_dir: []const u8,
    options: CopyOptions,
) !bool {
    const cwd = Io.Dir.cwd();
    var dir = cwd.openDir(io, upper_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    defer dir.close(io);
    try cwd.createDirPath(io, target_dir);

    var complete = true;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (mode == .dirs and entry.kind != .directory) continue;
        const target = try Io.Dir.path.join(alloc, &.{ target_dir, entry.name });
        if (tree.exists(io, target)) continue;
        const src = try Io.Dir.path.join(alloc, &.{ upper_dir, entry.name });
        var random: [8]u8 = undefined;
        io.random(&random);
        const suffix = std.fmt.bytesToHex(random, .lower);
        const tmp_name = try alloc.print(".tmp-{s}-{s}", .{ suffix, entry.name });
        const tmp = try Io.Dir.path.join(alloc, &.{ target_dir, tmp_name });

        switch (entry.kind) {
            .directory => {
                try cwd.createDirPath(io, tmp);
                errdefer cwd.deleteTree(io, tmp) catch |err| {
                    log.debug("global temp dir was not removed: {t}", .{err});
                };
                copyTreeReflink(alloc, io, src, tmp, options) catch |err| {
                    cwd.deleteTree(io, tmp) catch |delete_err| {
                        log.debug("global temp dir was not removed: {t}", .{delete_err});
                    };
                    log.debug("global entry promote copy failed: {t}", .{err});
                    complete = false;
                    continue;
                };
                cwd.renamePreserve(tmp, cwd, target, io) catch |err| switch (err) {
                    error.PathAlreadyExists => cwd.deleteTree(io, tmp) catch |delete_err| {
                        log.debug("global temp dir was not removed: {t}", .{delete_err});
                    },
                    else => {
                        cwd.deleteTree(io, tmp) catch |delete_err| {
                            log.debug("global temp dir was not removed: {t}", .{delete_err});
                        };
                        log.debug("global dir promote rename failed: {t}", .{err});
                        complete = false;
                    },
                };
            },
            .file => if (!promoteFile(io, dir, entry.name, src, target, tmp, options)) {
                complete = false;
            },
            else => {},
        }
    }
    return complete;
}

fn promoteFile(
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    src: []const u8,
    target: []const u8,
    tmp: []const u8,
    options: CopyOptions,
) bool {
    const cwd = Io.Dir.cwd();
    const stat = dir.statFile(io, name, .{}) catch return false;
    copyFile(io, src, tmp, permissionBits(stat.permissions), options) catch |err| {
        log.debug("global file promote copy failed: {t}", .{err});
        return false;
    };
    cwd.renamePreserve(tmp, cwd, target, io) catch |err| switch (err) {
        error.PathAlreadyExists => {
            cwd.deleteFile(io, tmp) catch |delete_err| {
                log.debug("global temp file was not removed: {t}", .{delete_err});
            };
            return true;
        },
        else => {
            cwd.deleteFile(io, tmp) catch |delete_err| {
                log.debug("global temp file was not removed: {t}", .{delete_err});
            };
            log.debug("global file promote rename failed: {t}", .{err});
            return false;
        },
    };
    return true;
}

fn filesEqual(alloc: Allocator, io: Io, a: []const u8, b: []const u8) bool {
    const cwd = Io.Dir.cwd();
    const a_bytes = cwd.readFileAlloc(io, a, alloc, .limited(64 * 1024 * 1024)) catch return false;
    const b_bytes = cwd.readFileAlloc(io, b, alloc, .limited(64 * 1024 * 1024)) catch return false;
    return std.mem.eql(u8, a_bytes, b_bytes);
}

/// Remove a run directory, including the mode-000 `work/work` directory that
/// overlayfs leaves behind. Best effort: a failure is logged.
pub fn cleanupRun(alloc: Allocator, io: Io, run_dir: []const u8) void {
    const work = Io.Dir.path.join(alloc, &.{ run_dir, "work" }) catch return;
    const nested = Io.Dir.path.join(alloc, &.{ work, "work" }) catch work;
    chmodPath(io, work);
    chmodPath(io, nested);
    Io.Dir.cwd().deleteTree(io, run_dir) catch |err| {
        log.debug("run dir {s} was not removed: {t}", .{ run_dir, err });
    };
}

fn chmodPath(io: Io, path: []const u8) void {
    Io.Dir.cwd().setFilePermissions(io, path, .fromMode(0o700), .{}) catch |err| {
        log.debug("chmod {s} failed: {t}", .{ path, err });
    };
}

pub const StaleRunStats = struct {
    count: usize,
    bytes: u64,
};

// ast-grep-ignore: public-struct-field-default -- collection mode: callers override one knob
pub const StaleRunOptions = struct {
    dry_run: bool = false,
};

/// Remove abandoned run directories older than `stale_run_ns`. An existing
/// lease makes a run recognizable. Anything else stays in place. Called by
/// `shed gc`.
pub fn cleanStaleRuns(
    store: *Store,
    alloc: Allocator,
    io: Io,
    now_ns: i64,
) !usize {
    const stats = try cleanStaleRunsWithOptions(store, alloc, io, now_ns, .{});
    return stats.count;
}

/// Report or remove stale runs. Dry-run takes the same nonblocking leases but
/// changes no files, permissions, or directories.
pub fn cleanStaleRunsWithOptions(
    store: *Store,
    alloc: Allocator,
    io: Io,
    now_ns: i64,
    opts: StaleRunOptions,
) !StaleRunStats {
    const p = try paths(alloc, store);
    var dir = Io.Dir.cwd().openDir(io, p.runs, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .count = 0, .bytes = 0 },
        else => return err,
    };
    defer dir.close(io);
    var stats: StaleRunStats = .{ .count = 0, .bytes = 0 };
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0) continue;
        if (entry.name[0] == '.' and !std.mem.startsWith(u8, entry.name, run_temp_prefix)) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        const mtime_ns: i64 = @intCast(stat.mtime.nanoseconds);
        if (now_ns < mtime_ns) continue;
        if (now_ns - mtime_ns < stale_run_ns) continue;
        const run_dir = try Io.Dir.path.join(alloc, &.{ p.runs, entry.name });
        var lease = (tryAcquireRunLease(alloc, io, run_dir) catch continue) orelse continue;
        const bytes = try runBytes(alloc, io, run_dir);
        if (!opts.dry_run) cleanupRun(alloc, io, run_dir);
        if (opts.dry_run or !tree.exists(io, run_dir)) {
            stats.count += 1;
            stats.bytes +|= bytes;
        }
        lease.release();
    }
    return stats;
}

fn runBytes(alloc: Allocator, io: Io, run_dir: []const u8) !u64 {
    var dir = Io.Dir.cwd().openDir(io, run_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return 0,
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walkSelectively(alloc);
    defer walker.deinit();
    var total: u64 = 0;
    while (true) {
        const maybe_entry = try walker.next(io);
        const entry = maybe_entry orelse break;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        if (entry.kind == .directory) {
            // Overlay work directories are mode-000 and empty. Dry-run must
            // not chmod them just to prove that they contain no files.
            if (stat.permissions.toMode() & 0o777 == 0) continue;
            try walker.enter(io, entry);
            continue;
        }
        if (entry.kind == .file) total +|= stat.size;
    }
    return total;
}

fn pathExists(alloc: Allocator, io: Io, base: []const u8, rel: []const u8) !bool {
    const path = try Io.Dir.path.join(alloc, &.{ base, rel });
    return tree.exists(io, path);
}

fn readRel(alloc: Allocator, io: Io, base: []const u8, rel: []const u8) ![]u8 {
    const path = try Io.Dir.path.join(alloc, &.{ base, rel });
    return Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4096));
}

fn writeRel(alloc: Allocator, io: Io, base: []const u8, rel: []const u8, data: []const u8) !void {
    const path = try Io.Dir.path.join(alloc, &.{ base, rel });
    const parent = Io.Dir.path.dirname(path) orelse base;
    try Io.Dir.cwd().createDirPath(io, parent);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn writeRunMetadata(alloc: Allocator, io: Io, run_dir: []const u8, tool_id: []const u8) !void {
    try writeRel(alloc, io, run_dir, run_tool_id_name, tool_id);
    try writeRel(alloc, io, run_dir, run_lease_name, "");
}

const SeedFixture = struct {
    tmp: testing.TmpDir,
    store: Store,
    legacy: []const u8,
    tool_id: []const u8,
    p: Paths,

    fn init(alloc: Allocator, io: Io) !SeedFixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
        const legacy = try Io.Dir.path.join(alloc, &.{ root, "legacy" });
        const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
        try populateLegacy(alloc, io, legacy);
        var store: Store = .init(alloc, io, store_root);
        try store.ensure();
        const tool_id = try Store.keyFor(alloc, "/zig/bin/zig");
        return .{
            .tmp = tmp,
            .store = store,
            .legacy = legacy,
            .tool_id = tool_id,
            .p = try paths(alloc, &store),
        };
    }

    fn deinit(self: *SeedFixture) void {
        self.tmp.cleanup();
        self.* = undefined;
    }
};

fn testRejectClone(_: ?*anyopaque, _: Io, _: Io.File, _: Io.File) CloneError!CloneResult {
    return .unsupported;
}

fn testCopyClone(_: ?*anyopaque, io: Io, src: Io.File, dest: Io.File) CloneError!CloneResult {
    copyBytes(io, src, dest) catch return error.InputOutput;
    return .cloned;
}

fn testInputOutputClone(_: ?*anyopaque, _: Io, _: Io.File, _: Io.File) CloneError!CloneResult {
    return error.InputOutput;
}

fn testSeedPolicy() CopyOptions {
    return .{ .require_reflink = true, .clone = testCopyClone };
}

fn ensureLayoutTest(
    alloc: Allocator,
    io: Io,
    store: *Store,
    legacy: []const u8,
    tool_id: []const u8,
) !void {
    return ensureLayoutWith(alloc, io, store, legacy, tool_id, testSeedPolicy());
}

const PartialClone = struct {
    remaining: usize,
    calls: usize = 0,

    fn clone(
        ctx: ?*anyopaque,
        io: Io,
        src: Io.File,
        dest: Io.File,
    ) CloneError!CloneResult {
        const self: *PartialClone = @ptrCast(@alignCast(ctx orelse return .unsupported));
        self.calls += 1;
        if (self.remaining == 0) return .unsupported;
        self.remaining -= 1;
        copyBytes(io, src, dest) catch return error.InputOutput;
        return .cloned;
    }
};

fn hasTempEntry(io: Io, dir_path: []const u8) !bool {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.find(u8, entry.name, ".tmp-") != null) return true;
    }
    return false;
}

test "seed starts cold when reflink is unsupported and does not reseed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var fx: SeedFixture = try .init(alloc, io);
    defer fx.deinit();
    const tool_dir = try Io.Dir.path.join(alloc, &.{ fx.p.tools, fx.tool_id });

    const cold: CopyOptions = .{ .require_reflink = true, .clone = testRejectClone };
    try ensureLayoutWith(alloc, io, &fx.store, fx.legacy, fx.tool_id, cold);
    try testing.expect(try pathExists(alloc, io, fx.p.shared, seed_marker_name));
    try testing.expect(try pathExists(alloc, io, tool_dir, seed_marker_name));
    try testing.expect(tree.exists(io, fx.p.shared_o));
    try testing.expect(tree.exists(io, fx.p.shared_p));
    try testing.expect(!try pathExists(alloc, io, fx.p.shared_o, "digest123/file"));
    try testing.expect(!try pathExists(alloc, io, fx.p.shared_p, "pkg.tar.gz"));
    try testing.expect(!try pathExists(alloc, io, tool_dir, "h/abcdef0123456789"));
    try testing.expect(!try pathExists(alloc, io, tool_dir, "z/zirfile"));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ tool_dir, "b" })));
    try testing.expect(!try hasTempEntry(io, fx.p.shared));
    try testing.expect(!try hasTempEntry(io, fx.p.tools));

    // Markers short-circuit a second invocation even if cloning works now.
    try ensureLayoutWith(alloc, io, &fx.store, fx.legacy, fx.tool_id, testSeedPolicy());
    try testing.expect(!try pathExists(alloc, io, fx.p.shared_o, "digest123/file"));
    try testing.expect(!try pathExists(alloc, io, tool_dir, "h/abcdef0123456789"));
}

test "layout starts cold and recreates missing directories" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var fx: SeedFixture = try .init(alloc, io);
    defer fx.deinit();

    const second_tool = try Store.keyFor(alloc, "/other/zig/bin/zig");
    for ([_][]const u8{ fx.tool_id, second_tool }) |id| {
        try ensureLayout(alloc, io, &fx.store, id);
        const tool_dir = try Io.Dir.path.join(alloc, &.{ fx.p.tools, id });
        try testing.expect(try pathExists(alloc, io, tool_dir, seed_marker_name));
        try testing.expect(!try pathExists(alloc, io, tool_dir, "h/abcdef0123456789"));
        try testing.expect(!try pathExists(alloc, io, tool_dir, "z/zirfile"));
        try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ tool_dir, "b" })));
    }
    try testing.expect(!try pathExists(alloc, io, fx.p.shared_o, "digest123/file"));
    try testing.expect(!try pathExists(alloc, io, fx.p.shared_p, "pkg.tar.gz"));

    // A reset can leave markers with missing directories. Recovery recreates
    // empty directories without reading the legacy manifests or outputs.
    const first_tool = try Io.Dir.path.join(alloc, &.{ fx.p.tools, fx.tool_id });
    try Io.Dir.cwd().deleteTree(io, fx.p.shared_o);
    try Io.Dir.cwd().deleteTree(io, try Io.Dir.path.join(alloc, &.{ first_tool, "h" }));
    try ensureLayout(alloc, io, &fx.store, fx.tool_id);
    try testing.expect(tree.exists(io, fx.p.shared_o));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ first_tool, "h" })));
    try testing.expect(!try pathExists(alloc, io, fx.p.shared_o, "digest123/file"));
    try testing.expect(!try pathExists(alloc, io, first_tool, "h/abcdef0123456789"));
}

test "seed uses reflink clones and leaves no temp dirs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var fx: SeedFixture = try .init(alloc, io);
    defer fx.deinit();
    const tool_dir = try Io.Dir.path.join(alloc, &.{ fx.p.tools, fx.tool_id });
    try ensureLayoutTest(alloc, io, &fx.store, fx.legacy, fx.tool_id);
    try testing.expectEqualStrings(
        "output-bytes",
        try readRel(alloc, io, fx.p.shared_o, "digest123/file"),
    );
    try testing.expectEqualStrings(
        "tarball-bytes",
        try readRel(alloc, io, fx.p.shared_p, "pkg.tar.gz"),
    );
    try testing.expectEqualStrings(
        "manifest-bytes",
        try readRel(alloc, io, tool_dir, "h/abcdef0123456789"),
    );
    try testing.expectEqualStrings("zir-bytes", try readRel(alloc, io, tool_dir, "z/zirfile"));
    try testing.expect(!try pathExists(alloc, io, tool_dir, "b/builtin/file"));
    try testing.expect(!try hasTempEntry(io, fx.p.shared));
    try testing.expect(!try hasTempEntry(io, fx.p.tools));
}

test "seed cleans a partial clone and starts cold" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var fx: SeedFixture = try .init(alloc, io);
    defer fx.deinit();
    const tool_dir = try Io.Dir.path.join(alloc, &.{ fx.p.tools, fx.tool_id });

    var partial: PartialClone = .{ .remaining = 1 };
    const policy: CopyOptions = .{
        .require_reflink = true,
        .clone = PartialClone.clone,
        .clone_ctx = @ptrCast(&partial),
    };
    try ensureLayoutWith(alloc, io, &fx.store, fx.legacy, fx.tool_id, policy);
    try testing.expect(partial.calls >= 2);
    try testing.expect(!try pathExists(alloc, io, fx.p.shared_o, "digest123/file"));
    try testing.expect(!try pathExists(alloc, io, fx.p.shared_p, "pkg.tar.gz"));
    try testing.expect(!try pathExists(alloc, io, tool_dir, "h/abcdef0123456789"));
    try testing.expect(!try pathExists(alloc, io, tool_dir, "z/zirfile"));
    try testing.expect(tree.exists(io, fx.p.shared_o));
    try testing.expect(tree.exists(io, fx.p.shared_p));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ tool_dir, "h" })));
    try testing.expect(!try hasTempEntry(io, fx.p.shared));
    try testing.expect(!try hasTempEntry(io, fx.p.tools));
}

test "seed propagates real clone IO failures without marking layout" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var fx: SeedFixture = try .init(alloc, io);
    defer fx.deinit();
    const tool_dir = try Io.Dir.path.join(alloc, &.{ fx.p.tools, fx.tool_id });

    const fail: CopyOptions = .{
        .require_reflink = true,
        .clone = testInputOutputClone,
    };
    try testing.expectError(
        error.InputOutput,
        ensureLayoutWith(alloc, io, &fx.store, fx.legacy, fx.tool_id, fail),
    );
    try testing.expect(!try pathExists(alloc, io, fx.p.shared, seed_marker_name));
    try testing.expect(!try pathExists(alloc, io, tool_dir, seed_marker_name));
    try testing.expect(!try pathExists(alloc, io, fx.p.shared_o, "digest123/file"));
    try testing.expect(!try pathExists(alloc, io, tool_dir, "h/abcdef0123456789"));
    try testing.expect(!try hasTempEntry(io, fx.p.shared));
    try testing.expect(!try hasTempEntry(io, fx.p.tools));

    try ensureLayoutTest(alloc, io, &fx.store, fx.legacy, fx.tool_id);
    try testing.expect(try pathExists(alloc, io, fx.p.shared_o, "digest123/file"));
    try testing.expect(try pathExists(alloc, io, tool_dir, "h/abcdef0123456789"));
}

test "clone errno separates unsupported from real IO failures" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try testing.expectEqual(CloneResult.unsupported, try cloneResultForErrno(.OPNOTSUPP));
    try testing.expectEqual(CloneResult.unsupported, try cloneResultForErrno(.XDEV));
    try testing.expectEqual(CloneResult.unsupported, try cloneResultForErrno(.NOSYS));
    try testing.expectError(error.NoSpaceLeft, cloneResultForErrno(.NOSPC));
    try testing.expectError(error.DiskQuota, cloneResultForErrno(.DQUOT));
    try testing.expectError(error.InputOutput, cloneResultForErrno(.IO));
    try testing.expectError(error.CloneFailed, cloneResultForErrno(.PERM));
}

fn populateLegacy(alloc: Allocator, io: Io, root: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const files = [_]struct { []const u8, []const u8 }{
        .{ "h/abcdef0123456789", "manifest-bytes" },
        .{ "z/zirfile", "zir-bytes" },
        .{ "o/digest123/file", "output-bytes" },
        .{ "p/pkg.tar.gz", "tarball-bytes" },
        .{ "b/builtin/file", "builtin-bytes" },
    };
    for (files) |pair| {
        const path = try Io.Dir.path.join(alloc, &.{ root, pair[0] });
        const parent = Io.Dir.path.dirname(path) orelse root;
        try cwd.createDirPath(io, parent);
        try cwd.writeFile(io, .{ .sub_path = path, .data = pair[1] });
    }
}

test "layout seeds shared and tool layers and skips builtins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const legacy = try Io.Dir.path.join(alloc, &.{ root, "legacy" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    try populateLegacy(alloc, io, legacy);
    var store: Store = .init(alloc, io, store_root);
    try store.ensure();

    const tool_id = try Store.keyFor(alloc, "/zig/bin/zig");
    try ensureLayoutTest(alloc, io, &store, legacy, tool_id);

    const p = try paths(alloc, &store);
    try testing.expect(try pathExists(alloc, io, p.shared_o, "digest123/file"));
    try testing.expect(try pathExists(alloc, io, p.shared_p, "pkg.tar.gz"));
    const tool_dir = try Io.Dir.path.join(alloc, &.{ p.tools, tool_id });
    try testing.expect(try pathExists(alloc, io, tool_dir, "h/abcdef0123456789"));
    try testing.expect(try pathExists(alloc, io, tool_dir, "z/zirfile"));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ tool_dir, "b" })));
    try testing.expect(!try pathExists(alloc, io, tool_dir, "b/builtin/file"));

    const shared_marker = try Io.Dir.path.join(alloc, &.{ p.shared, seed_marker_name });
    try testing.expect(tree.exists(io, shared_marker));
    try testing.expect(try pathExists(alloc, io, tool_dir, seed_marker_name));

    // A second call is a no-op and leaves the seeded contents intact.
    try ensureLayoutTest(alloc, io, &store, legacy, tool_id);
    const out = try Io.Dir.cwd().readFileAlloc(
        io,
        try Io.Dir.path.join(alloc, &.{ p.shared_o, "digest123", "file" }),
        alloc,
        .limited(1024),
    );
    try testing.expectEqualStrings("output-bytes", out);
}

test "copy fallback copies bytes and permissions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const src = try Io.Dir.path.join(alloc, &.{ root, "src" });
    const dst = try Io.Dir.path.join(alloc, &.{ root, "dst" });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = src,
        .data = "fallback-bytes",
        .flags = .{ .permissions = .fromMode(0o751) },
    });
    try copyFile(io, src, dst, .fromMode(0o751), .{ .clone = testRejectClone });
    const data = try Io.Dir.cwd().readFileAlloc(io, dst, alloc, .limited(1024));
    try testing.expectEqualStrings("fallback-bytes", data);
    const stat = try Io.Dir.cwd().statFile(io, dst, .{});
    try testing.expectEqual(@as(u32, 0o751), @as(u32, permissionBits(stat.permissions).toMode()));
}

test "promotion copies new entries, replaces manifests, skips existing and z" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const legacy = try Io.Dir.path.join(alloc, &.{ root, "legacy" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    try populateLegacy(alloc, io, legacy);
    var store: Store = .init(alloc, io, store_root);
    try store.ensure();

    const tool_id = try Store.keyFor(alloc, "/zig/bin/zig");
    try ensureLayoutTest(alloc, io, &store, legacy, tool_id);
    const p = try paths(alloc, &store);
    const tool_dir = try Io.Dir.path.join(alloc, &.{ p.tools, tool_id });
    const tool_h = try Io.Dir.path.join(alloc, &.{ tool_dir, "h" });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ tool_h, "changed" }),
        .data = "old-manifest",
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ tool_h, "same" }),
        .data = "same-manifest",
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ p.shared_p, "existing.tar.gz" }),
        .data = "old-pkg",
    });

    const upper = try Io.Dir.path.join(alloc, &.{ root, "upper" });
    const h = try Io.Dir.path.join(alloc, &.{ upper, "h" });
    const o = try Io.Dir.path.join(alloc, &.{ upper, "o" });
    const b = try Io.Dir.path.join(alloc, &.{ upper, "b" });
    const pkg = try Io.Dir.path.join(alloc, &.{ upper, "p" });
    const z = try Io.Dir.path.join(alloc, &.{ upper, "z" });
    try writeRel(alloc, io, h, "new", "new-manifest");
    try writeRel(alloc, io, h, "changed", "newer-manifest");
    try writeRel(alloc, io, h, "same", "same-manifest");
    try writeRel(alloc, io, h, "timestamp", "clock");
    try writeRel(alloc, io, o, "newdigest/file", "new-output");
    try writeRel(alloc, io, o, "digest123/file", "upper-output");
    try writeRel(alloc, io, b, "newbuiltin/builtin.zig", "new-builtin");
    try writeRel(alloc, io, pkg, "new.tar.gz", "new-pkg");
    try writeRel(alloc, io, pkg, "existing.tar.gz", "upper-pkg");
    try writeRel(alloc, io, z, "zirfile", "upper-zir");

    try promote(alloc, io, &store, tool_id, upper, 0);

    try testing.expect(try pathExists(alloc, io, tool_h, "new"));
    try testing.expectEqualStrings("newer-manifest", try readRel(alloc, io, tool_h, "changed"));
    try testing.expectEqualStrings("same-manifest", try readRel(alloc, io, tool_h, "same"));
    try testing.expect(!try pathExists(alloc, io, tool_h, "timestamp"));
    try testing.expectEqualStrings(
        "new-output",
        try readRel(alloc, io, p.shared_o, "newdigest/file"),
    );
    try testing.expectEqualStrings(
        "output-bytes",
        try readRel(alloc, io, p.shared_o, "digest123/file"),
    );
    try testing.expectEqualStrings("new-builtin", try readRel(
        alloc,
        io,
        try Io.Dir.path.join(alloc, &.{ tool_dir, "b" }),
        "newbuiltin/builtin.zig",
    ));
    try testing.expectEqualStrings("new-pkg", try readRel(alloc, io, p.shared_p, "new.tar.gz"));
    try testing.expectEqualStrings(
        "old-pkg",
        try readRel(alloc, io, p.shared_p, "existing.tar.gz"),
    );
    try testing.expectEqualStrings("zir-bytes", try readRel(alloc, io, tool_dir, "z/zirfile"));
}

test "a failed exit promotes nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const legacy = try Io.Dir.path.join(alloc, &.{ root, "legacy" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    try populateLegacy(alloc, io, legacy);
    var store: Store = .init(alloc, io, store_root);
    try store.ensure();
    const tool_id = try Store.keyFor(alloc, "/zig/bin/zig");
    try ensureLayoutTest(alloc, io, &store, legacy, tool_id);
    const p = try paths(alloc, &store);

    const upper = try Io.Dir.path.join(alloc, &.{ root, "upper" });
    const pkg = try Io.Dir.path.join(alloc, &.{ upper, "p" });
    const h = try Io.Dir.path.join(alloc, &.{ upper, "h" });
    const o = try Io.Dir.path.join(alloc, &.{ upper, "o", "partial" });
    try Io.Dir.cwd().createDirPath(io, pkg);
    try Io.Dir.cwd().createDirPath(io, h);
    try Io.Dir.cwd().createDirPath(io, o);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ pkg, "failed-exit.tar.gz" }),
        .data = "bad",
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ h, "partial-manifest" }),
        .data = "partial",
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(alloc, &.{ o, "file" }),
        .data = "partial",
    });
    try promote(alloc, io, &store, tool_id, upper, 1);
    try testing.expect(!try pathExists(alloc, io, p.shared_p, "failed-exit.tar.gz"));
    const tool_dir = try Io.Dir.path.join(alloc, &.{ p.tools, tool_id });
    try testing.expect(!try pathExists(alloc, io, tool_dir, "h/partial-manifest"));
    try testing.expect(!try pathExists(alloc, io, p.shared_o, "partial"));
}

test "an output failure promotes no manifests" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    var fx: SeedFixture = try .init(alloc, io);
    defer fx.deinit();

    const root = try fx.tmp.dir.realPathFileAlloc(io, ".", alloc);
    const upper = try Io.Dir.path.join(alloc, &.{ root, "upper" });
    try writeRel(alloc, io, upper, "h/new-manifest", "manifest");
    try writeRel(alloc, io, upper, "o/partial/file", "partial-output");
    const policy: CopyOptions = .{ .clone = testInputOutputClone };
    try testing.expectError(
        error.IncompleteOutputPromotion,
        promoteWithOptions(alloc, io, &fx.store, fx.tool_id, upper, 0, policy),
    );

    const tool_dir = try Io.Dir.path.join(alloc, &.{ fx.p.tools, fx.tool_id });
    try testing.expect(!try pathExists(alloc, io, tool_dir, "h/new-manifest"));
    try testing.expect(!try pathExists(alloc, io, fx.p.shared_o, "partial"));
    try testing.expect(!try hasTempEntry(io, fx.p.shared_o));
}

test "concurrent promotion of one digest keeps one complete copy" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const legacy = try Io.Dir.path.join(alloc, &.{ root, "legacy" });
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    try populateLegacy(alloc, io, legacy);
    var store: Store = .init(alloc, io, store_root);
    try store.ensure();
    const tool_id = try Store.keyFor(alloc, "/zig/bin/zig");
    try ensureLayoutTest(alloc, io, &store, legacy, tool_id);
    const p = try paths(alloc, &store);

    const upper_a = try Io.Dir.path.join(alloc, &.{ root, "upper-a" });
    const upper_b = try Io.Dir.path.join(alloc, &.{ root, "upper-b" });
    for ([_][]const u8{ upper_a, upper_b }, [_][]const u8{ "first", "second" }) |upper, payload| {
        const dir = try Io.Dir.path.join(alloc, &.{ upper, "o", "racedigest" });
        try Io.Dir.cwd().createDirPath(io, dir);
        try Io.Dir.cwd().writeFile(io, .{
            .sub_path = try Io.Dir.path.join(alloc, &.{ dir, "file" }),
            .data = payload,
        });
    }
    try promote(alloc, io, &store, tool_id, upper_a, 0);
    try promote(alloc, io, &store, tool_id, upper_b, 0);
    const data = try Io.Dir.cwd().readFileAlloc(
        io,
        try Io.Dir.path.join(alloc, &.{ p.shared_o, "racedigest", "file" }),
        alloc,
        .limited(1024),
    );
    try testing.expectEqualStrings("first", data);
    var dir = try Io.Dir.cwd().openDir(io, p.shared_o, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        try testing.expect(!std.mem.startsWith(u8, entry.name, ".tmp-"));
    }
}

test "stale runs are removed and mode-000 work dirs are cleaned" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    var store: Store = .init(alloc, io, store_root);
    try store.ensure();
    const p = try paths(alloc, &store);
    try Io.Dir.cwd().createDirPath(io, p.runs);

    const tool_id = try Store.keyFor(alloc, "/zig/bin/zig");
    const old_run = try Io.Dir.path.join(alloc, &.{ p.runs, "oldrun" });
    const old_work = try Io.Dir.path.join(alloc, &.{ old_run, "work" });
    const old_nested = try Io.Dir.path.join(alloc, &.{ old_work, "work" });
    try Io.Dir.cwd().createDirPath(io, old_nested);
    try Io.Dir.cwd().setFilePermissions(io, old_nested, .fromMode(0o000), .{});
    try writeRunMetadata(alloc, io, old_run, tool_id);
    const young_run = try Io.Dir.path.join(alloc, &.{ p.runs, "youngrun" });
    const young_work = try Io.Dir.path.join(alloc, &.{ young_run, "work" });
    const young_nested = try Io.Dir.path.join(alloc, &.{ young_work, "work" });
    try Io.Dir.cwd().createDirPath(io, young_nested);
    try Io.Dir.cwd().setFilePermissions(io, young_nested, .fromMode(0o000), .{});
    try writeRunMetadata(alloc, io, young_run, tool_id);
    const legacy_run = try Io.Dir.path.join(alloc, &.{ p.runs, "legacyrun" });
    try Io.Dir.cwd().createDirPath(io, legacy_run);

    const old_time: i64 = 1_000_000_000_000_000_000;
    try Io.Dir.cwd().setTimestamps(io, old_run, .{
        .access_timestamp = .{ .new = .{ .nanoseconds = old_time } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = old_time } },
    });
    const now = old_time + stale_run_ns + 1;
    try Io.Dir.cwd().setTimestamps(io, young_run, .{
        .access_timestamp = .{ .new = .{ .nanoseconds = now - 1 } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = now - 1 } },
    });
    try Io.Dir.cwd().setTimestamps(io, legacy_run, .{
        .access_timestamp = .{ .new = .{ .nanoseconds = old_time } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = old_time } },
    });
    const dry = try cleanStaleRunsWithOptions(&store, alloc, io, now, .{ .dry_run = true });
    try testing.expectEqual(@as(usize, 1), dry.count);
    try testing.expect(dry.bytes > 0);
    try testing.expect(tree.exists(io, old_run));
    try testing.expect(tree.exists(io, young_run));
    const nested_stat = try Io.Dir.cwd().statFile(io, old_nested, .{});
    try testing.expectEqual(@as(u32, 0), nested_stat.permissions.toMode() & 0o777);
    const removed = try cleanStaleRuns(&store, alloc, io, now);
    try testing.expectEqual(@as(usize, 1), removed);
    try testing.expect(!tree.exists(io, old_run));
    try testing.expect(tree.exists(io, young_run));
    try testing.expect(tree.exists(io, legacy_run));
}

test "stale run cleanup handles a clean run directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    try Io.Dir.cwd().createDirPath(io, try Io.Dir.path.join(alloc, &.{ root, "run", "work" }));
    cleanupRun(alloc, io, try Io.Dir.path.join(alloc, &.{ root, "run" }));
    try testing.expect(!tree.exists(io, try Io.Dir.path.join(alloc, &.{ root, "run" })));
}

fn globalLeaseHelper(alloc: Allocator, io: Io) !void {
    var env = try lease_test.environment(alloc);
    const root = env.get(lease_test.store_root_name) orelse return error.TestUnexpectedResult;
    const tool_id = env.get(lease_test.tool_id_name) orelse return error.TestUnexpectedResult;
    var store: Store = .init(alloc, io, root);
    var active = try prepareRun(alloc, io, &store, tool_id);
    defer active.finish(1);
    try lease_test.writeLine(io, Io.Dir.path.basename(active.run_dir));
    try lease_test.waitForParent(io);
}

fn spawnGlobalHelper(
    alloc: Allocator,
    io: Io,
    test_name: []const u8,
    root: []const u8,
    tool_id: []const u8,
) !std.process.Child {
    var env = try lease_test.environment(alloc);
    _ = env.orderedRemove("TESTINGX_FILTER");
    _ = env.orderedRemove("TESTINGX_SKIP");
    try env.put(lease_test.helper_mode_name, "global-run");
    try env.put(lease_test.store_root_name, root);
    try env.put(lease_test.tool_id_name, tool_id);
    return lease_test.spawn(alloc, io, test_name, &env);
}

fn setRunTimestamp(io: Io, run_dir: []const u8, timestamp_ns: i64) !void {
    try Io.Dir.cwd().setTimestamps(io, run_dir, .{
        .access_timestamp = .{ .new = .{ .nanoseconds = timestamp_ns } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = timestamp_ns } },
    });
}

fn makeAbandonedRun(
    alloc: Allocator,
    io: Io,
    p: Paths,
    tool_id: []const u8,
    old_time: i64,
) ![]const u8 {
    const run_dir = try Io.Dir.path.join(alloc, &.{ p.runs, "abandoned" });
    const nested = try Io.Dir.path.join(alloc, &.{ run_dir, "work", "work" });
    try Io.Dir.cwd().createDirPath(io, nested);
    try Io.Dir.cwd().setFilePermissions(io, nested, .fromMode(0o000), .{});
    try writeRunMetadata(alloc, io, run_dir, tool_id);
    try setRunTimestamp(io, run_dir, old_time);
    return run_dir;
}

const GenerationExpectation = enum { busy, free };

fn expectGenerationLease(
    alloc: Allocator,
    store: *Store,
    expected: GenerationExpectation,
) !void {
    const maybe_lease = try tryAcquireGenerationLease(alloc, store);
    switch (expected) {
        .busy => try testing.expect(maybe_lease == null),
        .free => {
            var lease = maybe_lease orelse return error.TestUnexpectedResult;
            lease.release();
        },
    }
}

test "global run leases skip a live old run and release cleanly" {
    const test_name = "global run leases skip a live old run and release cleanly";
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    if (try lease_test.isHelper(alloc, "global-run")) {
        try globalLeaseHelper(alloc, io);
        return;
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    var store: Store = .init(alloc, io, store_root);
    try store.ensure();
    const p = try paths(alloc, &store);
    const tool_id = try Store.keyFor(alloc, "/zig/bin/zig");
    const old_time: i64 = 1_000_000_000_000_000_000;
    const now = old_time + stale_run_ns + 1;
    const abandoned = try makeAbandonedRun(alloc, io, p, tool_id, old_time);
    const legacy = try Io.Dir.path.join(alloc, &.{ p.runs, "legacy" });
    try Io.Dir.cwd().createDirPath(io, legacy);
    try setRunTimestamp(io, legacy, old_time);

    var child = try spawnGlobalHelper(alloc, io, test_name, store_root, tool_id);
    defer child.kill(io);
    const run_name = try lease_test.readLine(alloc, io, &child);
    const active = try Io.Dir.path.join(alloc, &.{ p.runs, run_name });
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ active, run_lease_name })));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ active, "upper" })));
    try testing.expect(tree.exists(io, try Io.Dir.path.join(alloc, &.{ active, "work" })));
    try testing.expect(!try hasTempEntry(io, p.runs));
    try setRunTimestamp(io, active, old_time);

    const removed = try cleanStaleRuns(&store, alloc, io, now);
    try testing.expectEqual(@as(usize, 1), removed);
    try testing.expect(!tree.exists(io, abandoned));
    try testing.expect(tree.exists(io, active));
    try testing.expect(tree.exists(io, legacy));
    try testing.expect((try tryAcquireRunLease(alloc, io, active)) == null);
    try expectGenerationLease(alloc, &store, .busy);

    try lease_test.stop(io, &child);
    try testing.expect(!tree.exists(io, active));
    try testing.expect(tree.exists(io, legacy));
    try expectGenerationLease(alloc, &store, .free);
}

test "global run leases release on interruption" {
    const test_name = "global run leases release on interruption";
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = testing.io;
    if (try lease_test.isHelper(alloc, "global-run")) {
        try globalLeaseHelper(alloc, io);
        return;
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const store_root = try Io.Dir.path.join(alloc, &.{ root, "shed" });
    var store: Store = .init(alloc, io, store_root);
    try store.ensure();
    const p = try paths(alloc, &store);
    const tool_id = try Store.keyFor(alloc, "/zig/bin/zig");
    const old_time: i64 = 1_000_000_000_000_000_000;
    const now = old_time + stale_run_ns + 1;
    const legacy = try Io.Dir.path.join(alloc, &.{ p.runs, "legacy" });
    try Io.Dir.cwd().createDirPath(io, legacy);
    try setRunTimestamp(io, legacy, old_time);

    var child = try spawnGlobalHelper(alloc, io, test_name, store_root, tool_id);
    defer child.kill(io);
    const run_name = try lease_test.readLine(alloc, io, &child);
    const active = try Io.Dir.path.join(alloc, &.{ p.runs, run_name });
    try setRunTimestamp(io, active, old_time);
    lease_test.interrupt(io, &child);

    try testing.expect(tree.exists(io, active));
    var lease = (try tryAcquireRunLease(alloc, io, active)) orelse
        return error.TestUnexpectedResult;
    lease.release();
    try expectGenerationLease(alloc, &store, .free);
    const removed = try cleanStaleRuns(&store, alloc, io, now);
    try testing.expectEqual(@as(usize, 1), removed);
    try testing.expect(!tree.exists(io, active));
    try testing.expect(tree.exists(io, legacy));
}

test "overlay policy honors explicit global cache and off switch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const cwd = "/work/project";

    var env: EnvironMap = .init(alloc);
    try env.put("HOME", "/home/matt");

    if (builtin.os.tag != .linux) {
        try testing.expect(overlayLegacyRoot(alloc, &env, cwd) == null);
        try env.put("ZIG_GLOBAL_CACHE_DIR", "/home/matt/.cache/zig");
        try testing.expect(overlayLegacyRoot(alloc, &env, cwd) == null);
        _ = env.orderedRemove("ZIG_GLOBAL_CACHE_DIR");
        try env.put("SHED_GLOBAL_CACHE", "off");
        try testing.expect(overlayLegacyRoot(alloc, &env, cwd) == null);
        try env.put("XDG_CACHE_HOME", "/home/matt/.cache-custom");
        _ = env.orderedRemove("SHED_GLOBAL_CACHE");
        try testing.expect(overlayLegacyRoot(alloc, &env, cwd) == null);
        return;
    }

    const default_root = overlayLegacyRoot(alloc, &env, cwd) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/home/matt/.cache/zig", default_root);

    try env.put("ZIG_GLOBAL_CACHE_DIR", "/tmp/harness/global");
    try testing.expect(overlayLegacyRoot(alloc, &env, cwd) == null);

    try env.put("ZIG_GLOBAL_CACHE_DIR", "/home/matt/.cache/zig");
    const explicit_default = overlayLegacyRoot(alloc, &env, cwd) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/home/matt/.cache/zig", explicit_default);

    try env.put("ZIG_GLOBAL_CACHE_DIR", "/home/matt/.cache/zig/0.17.1");
    const explicit_sub = overlayLegacyRoot(alloc, &env, cwd) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/home/matt/.cache/zig", explicit_sub);

    try env.put("ZIG_GLOBAL_CACHE_DIR", "/home/matt/.cache/zig-variant");
    try testing.expect(overlayLegacyRoot(alloc, &env, cwd) == null);

    _ = env.orderedRemove("ZIG_GLOBAL_CACHE_DIR");
    try env.put("SHED_GLOBAL_CACHE", "off");
    try testing.expect(overlayLegacyRoot(alloc, &env, cwd) == null);

    _ = env.orderedRemove("SHED_GLOBAL_CACHE");
    try env.put("XDG_CACHE_HOME", "/home/matt/.cache-custom");
    const xdg_root = overlayLegacyRoot(alloc, &env, cwd) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/home/matt/.cache-custom/zig", xdg_root);
}
