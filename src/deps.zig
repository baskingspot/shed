//! Dependency checks and updates against build.zig.zon.
//!
//! `probe` reports every direct dependency against its upstream tags.
//! `plan` turns update requests into URL and hash replacements. Both run
//! against a Backend so tests can supply tags and hashes without the network.

const std = @import("std");
const ArrayList = std.ArrayList;
const atomic = std.atomic;
const ArenaAllocator = std.heap.ArenaAllocator;
const page_allocator = std.heap.page_allocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const testing = std.testing;

const manifest = @import("Manifest.zig");
const pins = @import("pins.zig");

pub const RefsResult = union(enum) {
    ok: pins.Refs,
    failed: []const u8,
};

const LookupResult = anyerror!RefsResult;
const LookupMap = std.array_hash_map.String(void);
const max_lookup_workers = 8;

pub const Concurrency = enum {
    serial,
    concurrent,
};

pub const HashResult = union(enum) {
    ok: []const u8,
    failed: []const u8,
};

pub const Backend = struct {
    ctx: ?*anyopaque,
    zig: []const u8,
    /// `.concurrent` permits `probe` to run `ls_remote` on several threads
    /// at once. The callback must then be safe for concurrent calls.
    concurrency: Concurrency,
    ls_remote: *const fn (
        self: *const Backend,
        arena: Allocator,
        io: Io,
        repo: []const u8,
    ) anyerror!RefsResult,
    fetch_hash: *const fn (
        self: *const Backend,
        arena: Allocator,
        io: Io,
        cwd: []const u8,
        url: []const u8,
    ) anyerror!HashResult,
};

pub fn processBackend(zig: []const u8) Backend {
    return .{
        .ctx = null,
        .zig = zig,
        .concurrency = .concurrent,
        .ls_remote = runGit,
        .fetch_hash = runZigFetch,
    };
}

fn runGit(
    _: *const Backend,
    arena: Allocator,
    io: Io,
    repo: []const u8,
) !RefsResult {
    const result = process.run(arena, io, .{
        .argv = &.{ "git", "ls-remote", "--symref", repo },
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| {
        return .{ .failed = try arena.print("git ls-remote failed: {t}", .{err}) };
    };
    const code: u8 = switch (result.term) {
        .exited => |value| value,
        else => 1,
    };
    if (code != 0) {
        const text = mem.trim(u8, result.stderr, " \n\r\t");
        if (text.len > 0) return .{ .failed = try arena.dupe(u8, text) };
        return .{ .failed = try arena.print("git ls-remote exited with {d}", .{code}) };
    }
    return .{ .ok = try pins.parseRefs(arena, result.stdout) };
}

fn runZigFetch(
    self: *const Backend,
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    url: []const u8,
) !HashResult {
    if (self.zig.len == 0) return .{ .failed = "zig is not configured" };
    const result = process.run(arena, io, .{
        .argv = &.{ self.zig, "fetch", url },
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch |err| {
        return .{ .failed = try arena.print("zig fetch failed: {t}", .{err}) };
    };
    const code: u8 = switch (result.term) {
        .exited => |value| value,
        else => 1,
    };
    if (code != 0) {
        const text = mem.trim(u8, result.stderr, " \n\r\t");
        if (text.len > 0) return .{ .failed = try arena.dupe(u8, text) };
        return .{ .failed = try arena.print("zig fetch exited with {d}", .{code}) };
    }
    const hash = mem.trim(u8, result.stdout, " \n\r\t");
    if (hash.len == 0) return .{ .failed = "zig fetch printed no hash" };
    return .{ .ok = try arena.dupe(u8, hash) };
}

pub const Progress = struct {
    ctx: ?*anyopaque,
    report_fn: *const fn (ctx: ?*anyopaque, label: []const u8) void,

    pub const none: Progress = .{ .ctx = null, .report_fn = noop };

    fn noop(_: ?*anyopaque, _: []const u8) void {}

    pub fn report(self: Progress, label: []const u8) void {
        self.report_fn(self.ctx, label);
    }
};

const RefCache = struct {
    map: std.StringHashMapUnmanaged(RefsResult) = .empty,
    progress: Progress,

    fn get(
        self: *RefCache,
        arena: Allocator,
        io: Io,
        backend: *const Backend,
        repo: []const u8,
        label: []const u8,
    ) !RefsResult {
        if (self.map.get(repo)) |hit| return hit;
        self.progress.report(label);
        const result = try backend.ls_remote(backend, arena, io, repo);
        try self.map.put(arena, repo, result);
        return result;
    }
};

pub const RowState = enum {
    current,
    update,
    newer,
    frozen,
    floating,
    pinned,
    path,
    unknown,
    failed,

    pub fn label(self: RowState) []const u8 {
        return switch (self) {
            .current => "current",
            .update => "update",
            .newer => "newer",
            .frozen => "frozen",
            .floating => "floating",
            .pinned => "pinned",
            .path => "path",
            .unknown => "unknown",
            .failed => "error",
        };
    }
};

pub const Row = struct {
    key: []const u8,
    kind: pins.Kind,
    current: []const u8,
    latest: []const u8,
    state: RowState,
    message: ?[]const u8,
};

pub const ProbeReport = struct {
    rows: []const Row,
    updates: u32,
    errors: u32,
};

pub fn probe(
    arena: Allocator,
    io: Io,
    backend: *const Backend,
    manifest_data: *const manifest.Manifest,
    rules: []const pins.Rule,
    progress: Progress,
) !ProbeReport {
    var cache: RefCache = .{ .progress = progress };
    switch (backend.concurrency) {
        .serial => {},
        .concurrent => try prefetchRefs(arena, io, backend, &cache, manifest_data, rules),
    }
    var rows: ArrayList(Row) = .empty;
    var updates: u32 = 0;
    var errors: u32 = 0;
    for (manifest_data.deps) |dep| {
        const pin = try pins.classify(arena, rules, dep);
        const row = try probeOne(arena, io, backend, &cache, pin);
        if (row.state == .update or row.state == .newer) updates += 1;
        if (row.state == .failed) errors += 1;
        try rows.append(arena, row);
    }
    return .{
        .rows = try rows.toOwnedSlice(arena),
        .updates = updates,
        .errors = errors,
    };
}

const LookupSlot = struct {
    arena: ArenaAllocator,
    result: LookupResult,
};

const LookupContext = struct {
    io: Io,
    backend: *const Backend,
    repos: []const []const u8,
    slots: []LookupSlot,
    next: atomic.Value(usize) = .init(0),

    fn worker(self: *LookupContext) void {
        while (self.nextIndex()) |index| {
            const slot = &self.slots[index];
            const result = self.backend.ls_remote(
                self.backend,
                slot.arena.allocator(),
                self.io,
                self.repos[index],
            );
            slot.result = result;
            if (result) |_| {
                continue;
            } else |err| {
                if (err == error.Canceled) return;
            }
        }
    }

    fn nextIndex(self: *LookupContext) ?usize {
        const index = self.next.fetchAdd(1, .monotonic);
        return if (index < self.repos.len) index else null;
    }
};

fn cloneRefs(arena: Allocator, refs: pins.Refs) !pins.Refs {
    const tags = try arena.dupe(pins.Tag, refs.tags);
    for (tags) |*tag| {
        tag.name = try arena.dupe(u8, tag.name);
        tag.sha = try arena.dupe(u8, tag.sha);
    }
    const heads = try arena.dupe(pins.Tag, refs.heads);
    for (heads) |*entry| {
        entry.name = try arena.dupe(u8, entry.name);
        entry.sha = try arena.dupe(u8, entry.sha);
    }
    const head = if (refs.head) |sha| try arena.dupe(u8, sha) else null;
    return .{ .tags = tags, .heads = heads, .head = head };
}

fn cloneResult(arena: Allocator, result: RefsResult) !RefsResult {
    return switch (result) {
        .failed => |message| .{ .failed = try arena.dupe(u8, message) },
        .ok => |refs| .{ .ok = try cloneRefs(arena, refs) },
    };
}

fn prefetchRefs(
    arena: Allocator,
    io: Io,
    backend: *const Backend,
    cache: *RefCache,
    manifest_data: *const manifest.Manifest,
    rules: []const pins.Rule,
) !void {
    var repos: LookupMap = .empty;
    for (manifest_data.deps) |dep| {
        const pin = try pins.classify(arena, rules, dep);
        if (pin.kind != .tag and pin.kind != .ref) continue;
        const repo = pin.repo orelse continue;
        const gop = try repos.getOrPut(arena, repo);
        if (!gop.found_existing) gop.value_ptr.* = {};
    }
    if (repos.count() == 0) return;
    cache.progress.report("checking dependencies");

    const keys = repos.keys();
    const slots = try arena.alloc(LookupSlot, keys.len);
    defer {
        for (slots) |*slot| slot.arena.deinit();
    }
    for (slots) |*slot| {
        slot.* = .{ .arena = .init(page_allocator), .result = error.Canceled };
    }
    var context: LookupContext = .{
        .io = io,
        .backend = backend,
        .repos = keys,
        .slots = slots,
    };
    const workers = @min(keys.len, max_lookup_workers);
    var started: usize = 0;
    if (workers > 1) {
        var group: Io.Group = .init;
        defer group.cancel(io);
        while (started < workers) {
            group.concurrent(io, LookupContext.worker, .{&context}) catch break;
            started += 1;
        }
        if (started > 0) try group.await(io);
    }
    if (started == 0) context.worker();
    for (keys, 0..) |repo, index| {
        const result = try slots[index].result;
        try cache.map.put(arena, repo, try cloneResult(arena, result));
    }
}

fn probeOne(
    arena: Allocator,
    io: Io,
    backend: *const Backend,
    cache: *RefCache,
    pin: pins.Pin,
) !Row {
    switch (pin.kind) {
        .path => return makeRow(pin, pin.kind, "-", "-", .path, null),
        .unknown => return makeRow(pin, .unknown, "-", "-", .unknown, null),
        .commit => return makeRow(
            pin,
            .commit,
            pins.shortSha(pin.ref orelse ""),
            "-",
            .frozen,
            null,
        ),
        .branch => return makeRow(pin, .branch, pin.ref orelse "HEAD", "-", .floating, null),
        .tag, .ref => {},
    }
    const repo = pin.repo orelse return makeRow(
        pin,
        .unknown,
        currentText(pin),
        "-",
        .unknown,
        null,
    );
    const label = try arena.print("checking {s}", .{pin.key});
    const refs = switch (try cache.get(arena, io, backend, repo, label)) {
        .ok => |value| value,
        .failed => |message| return makeRow(pin, pin.kind, currentText(pin), "-", .failed, message),
    };
    const resolved = resolveKind(pin, refs);
    if (resolved.kind == .unknown) {
        return makeRow(resolved, .unknown, currentText(pin), "-", .unknown, try arena.print(
            "no tag or branch named {s}",
            .{pin.ref orelse "HEAD"},
        ));
    }
    if (resolved.kind == .branch) {
        return makeRow(resolved, .branch, resolved.ref orelse "HEAD", "-", .floating, null);
    }
    const current_ref = resolved.ref orelse "-";
    const current_version = pins.parseVersionTag(current_ref);
    const newest = refs.newestTag();
    const latest_text = if (newest) |tag| tag.name else "-";
    if (current_version == null) {
        return makeRow(resolved, .tag, current_ref, latest_text, .pinned, null);
    }
    const newest_tag = newest orelse return makeRow(
        resolved,
        .tag,
        current_ref,
        "-",
        .current,
        null,
    );
    const newest_version = pins.parseVersionTag(newest_tag.name).?;
    const state: RowState = if (!newest_version.newerThan(current_version.?))
        .current
    else if (newest_version.compatibleWith(current_version.?))
        .update
    else
        .newer;
    return makeRow(resolved, .tag, current_ref, latest_text, state, null);
}

fn makeRow(
    pin: pins.Pin,
    kind: pins.Kind,
    current: []const u8,
    latest: []const u8,
    state: RowState,
    message: ?[]const u8,
) Row {
    return .{
        .key = pin.key,
        .kind = kind,
        .current = current,
        .latest = latest,
        .state = state,
        .message = message,
    };
}

fn currentText(pin: pins.Pin) []const u8 {
    return switch (pin.kind) {
        .tag, .branch, .ref => pin.ref orelse "HEAD",
        .commit => pins.shortSha(pin.ref orelse ""),
        else => "-",
    };
}

fn resolveKind(pin: pins.Pin, refs: pins.Refs) pins.Pin {
    if (pin.kind != .ref) return pin;
    var out = pin;
    const ref = pin.ref orelse return out;
    if (refs.tagSha(ref) != null) {
        out.kind = .tag;
    } else if (refs.headSha(ref) != null or mem.eql(u8, ref, "HEAD")) {
        out.kind = .branch;
    } else {
        out.kind = .unknown;
    }
    return out;
}

pub const Request = struct {
    key: []const u8,
    target: ?[]const u8,
};

pub fn parseRequest(spec: []const u8) !Request {
    if (spec.len == 0) return error.InvalidRequest;
    if (mem.findScalar(u8, spec, '@')) |at| {
        if (at == 0 or at + 1 >= spec.len) return error.InvalidRequest;
        return .{ .key = spec[0..at], .target = spec[at + 1 ..] };
    }
    return .{ .key = spec, .target = null };
}

pub const Change = struct {
    dep_index: u32,
    key: []const u8,
    old_url: ?[]const u8,
    old_hash: ?[]const u8,
    new_url: []const u8,
    new_hash: []const u8,
    old_label: []const u8,
    new_label: []const u8,
};

pub const Outcome = enum {
    current,
    held,
    frozen,
    skipped,
    failed,
};

pub const Note = struct {
    key: []const u8,
    outcome: Outcome,
    reason: []const u8,
};

pub const Plan = struct {
    changes: []const Change,
    notes: []const Note,
    errors: u32,
};

// ast-grep-ignore: public-struct-field-default -- options bag: plan defaults to compatible updates
pub const Options = struct {
    latest: bool = false,
};

const Resolved = union(enum) {
    target: Target,
    skip: Skip,

    const Target = struct { url: []const u8, label: []const u8 };
    const Skip = struct { outcome: Outcome, reason: []const u8 };
};

pub fn findDep(manifest_data: *const manifest.Manifest, key: []const u8) ?usize {
    for (manifest_data.deps, 0..) |dep, i| {
        if (mem.eql(u8, dep.key, key)) return i;
    }
    return null;
}

pub fn plan(
    arena: Allocator,
    io: Io,
    backend: *const Backend,
    manifest_data: *const manifest.Manifest,
    rules: []const pins.Rule,
    progress: Progress,
    requests: []const Request,
    cwd: []const u8,
    opts: Options,
) !Plan {
    var cache: RefCache = .{ .progress = progress };
    var changes: ArrayList(Change) = .empty;
    var notes: ArrayList(Note) = .empty;
    var errors: u32 = 0;

    if (requests.len == 0) {
        var i: u32 = 0;
        const total: u32 = @intCast(manifest_data.deps.len);
        while (i < total) : (i += 1) {
            try planOne(
                arena,
                io,
                backend,
                &cache,
                manifest_data,
                rules,
                i,
                null,
                opts.latest,
                cwd,
                &changes,
                &notes,
                &errors,
            );
        }
    } else {
        for (requests, 0..) |request, i| {
            for (requests[0..i]) |previous| {
                if (mem.eql(u8, previous.key, request.key)) return error.DuplicateDependency;
            }
            const found = findDep(manifest_data, request.key) orelse return error.UnknownDependency;
            try planOne(
                arena,
                io,
                backend,
                &cache,
                manifest_data,
                rules,
                @intCast(found),
                request.target,
                opts.latest,
                cwd,
                &changes,
                &notes,
                &errors,
            );
        }
    }
    return .{
        .changes = try changes.toOwnedSlice(arena),
        .notes = try notes.toOwnedSlice(arena),
        .errors = errors,
    };
}

fn planOne(
    arena: Allocator,
    io: Io,
    backend: *const Backend,
    cache: *RefCache,
    manifest_data: *const manifest.Manifest,
    rules: []const pins.Rule,
    dep_index: u32,
    target: ?[]const u8,
    latest: bool,
    cwd: []const u8,
    changes: *ArrayList(Change),
    notes: *ArrayList(Note),
    errors: *u32,
) !void {
    const dep = manifest_data.deps[dep_index];
    const pin = try pins.classify(arena, rules, dep);
    if (pin.kind == .path) {
        try notes.append(arena, .{
            .key = pin.key,
            .outcome = .skipped,
            .reason = "path dependency",
        });
        return;
    }
    if (pin.kind == .unknown) {
        const reason = if (target != null)
            "no upstream repository to resolve a ref"
        else
            "no upstream mapping";
        try notes.append(arena, .{ .key = pin.key, .outcome = .skipped, .reason = reason });
        return;
    }

    const resolved = if (target) |ref_target|
        try resolveExplicit(arena, io, backend, cache, pin, ref_target)
    else
        try resolveDefault(arena, io, backend, cache, pin, latest);

    const wanted = switch (resolved) {
        .skip => |skip| {
            try notes.append(arena, .{
                .key = pin.key,
                .outcome = skip.outcome,
                .reason = skip.reason,
            });
            if (skip.outcome == .failed) errors.* += 1;
            return;
        },
        .target => |value| value,
    };

    cache.progress.report(try arena.print("fetching {s} {s}", .{ pin.key, wanted.label }));
    const hash_result = try backend.fetch_hash(backend, arena, io, cwd, wanted.url);
    const new_hash = switch (hash_result) {
        .failed => |message| {
            try notes.append(arena, .{ .key = pin.key, .outcome = .failed, .reason = message });
            errors.* += 1;
            return;
        },
        .ok => |value| value,
    };
    if (pin.hash) |old_hash| {
        if (mem.eql(u8, old_hash, new_hash)) {
            if (pin.url != null and mem.eql(u8, pin.url.?, wanted.url)) {
                try notes.append(arena, .{
                    .key = pin.key,
                    .outcome = .current,
                    .reason = try arena.print("up to date ({s})", .{wanted.label}),
                });
                return;
            }
        }
    }
    try changes.append(arena, .{
        .dep_index = dep_index,
        .key = pin.key,
        .old_url = pin.url,
        .old_hash = pin.hash,
        .new_url = wanted.url,
        .new_hash = new_hash,
        .old_label = currentText(pin),
        .new_label = wanted.label,
    });
}

fn resolveExplicit(
    arena: Allocator,
    io: Io,
    backend: *const Backend,
    cache: *RefCache,
    pin: pins.Pin,
    target: []const u8,
) !Resolved {
    const repo = pin.repo orelse return .{ .skip = .{
        .outcome = .failed,
        .reason = "no upstream repository",
    } };
    if (pins.isCommit(target)) {
        return .{ .target = .{
            .url = try pins.commitUrl(arena, pin, target),
            .label = pins.shortSha(target),
        } };
    }
    const ref = stripRefPrefix(target);
    const label = try arena.print("checking {s}", .{pin.key});
    const refs = switch (try cache.get(arena, io, backend, repo, label)) {
        .ok => |value| value,
        .failed => |message| return .{ .skip = .{ .outcome = .failed, .reason = message } },
    };
    if (refs.tagSha(ref) != null) {
        return .{ .target = .{
            .url = try pins.tagUrl(arena, pin, ref),
            .label = ref,
        } };
    }
    if (refs.headSha(ref) != null or mem.eql(u8, ref, "HEAD")) {
        return .{ .target = .{
            .url = try pins.branchUrl(arena, pin, ref),
            .label = ref,
        } };
    }
    return .{ .skip = .{
        .outcome = .failed,
        .reason = try arena.print("no tag or branch named {s}", .{ref}),
    } };
}

fn stripRefPrefix(target: []const u8) []const u8 {
    if (mem.startsWith(u8, target, "refs/tags/")) return target["refs/tags/".len..];
    if (mem.startsWith(u8, target, "refs/heads/")) return target["refs/heads/".len..];
    return target;
}

fn resolveDefault(
    arena: Allocator,
    io: Io,
    backend: *const Backend,
    cache: *RefCache,
    pin: pins.Pin,
    latest: bool,
) !Resolved {
    var resolved_pin = pin;
    if (resolved_pin.kind == .ref) {
        const repo = resolved_pin.repo orelse return .{ .skip = .{
            .outcome = .failed,
            .reason = "no upstream repository",
        } };
        const label = try arena.print("checking {s}", .{pin.key});
        const refs = switch (try cache.get(arena, io, backend, repo, label)) {
            .ok => |value| value,
            .failed => |message| return .{ .skip = .{ .outcome = .failed, .reason = message } },
        };
        resolved_pin = resolveKind(resolved_pin, refs);
        if (resolved_pin.kind == .unknown) {
            return .{ .skip = .{
                .outcome = .skipped,
                .reason = try arena.print("no tag or branch named {s}", .{pin.ref orelse "HEAD"}),
            } };
        }
    }
    return switch (resolved_pin.kind) {
        .commit => .{ .skip = .{
            .outcome = .frozen,
            .reason = "commit pin; name it with @ref to move",
        } },
        .branch => .{ .target = .{
            .url = resolved_pin.url orelse return .{ .skip = .{
                .outcome = .failed,
                .reason = "missing url",
            } },
            .label = resolved_pin.ref orelse "HEAD",
        } },
        .tag => try resolveTag(arena, io, backend, cache, resolved_pin, latest),
        else => .{ .skip = .{ .outcome = .skipped, .reason = "no upstream mapping" } },
    };
}

fn resolveTag(
    arena: Allocator,
    io: Io,
    backend: *const Backend,
    cache: *RefCache,
    pin: pins.Pin,
    latest: bool,
) !Resolved {
    const repo = pin.repo orelse return .{ .skip = .{
        .outcome = .failed,
        .reason = "no upstream repository",
    } };
    const label = try arena.print("checking {s}", .{pin.key});
    const refs = switch (try cache.get(arena, io, backend, repo, label)) {
        .ok => |value| value,
        .failed => |message| return .{ .skip = .{ .outcome = .failed, .reason = message } },
    };
    const current_ref = pin.ref orelse return .{ .skip = .{
        .outcome = .skipped,
        .reason = "missing tag",
    } };
    const current = pins.parseVersionTag(current_ref) orelse return .{ .skip = .{
        .outcome = .skipped,
        .reason = try arena.print("tag {s} is not a version", .{current_ref}),
    } };
    const newest = refs.newestTag() orelse return .{ .skip = .{
        .outcome = .current,
        .reason = "no release tags",
    } };
    const newest_version = pins.parseVersionTag(newest.name).?;
    if (!newest_version.newerThan(current)) {
        return .{ .skip = .{
            .outcome = .current,
            .reason = try arena.print("up to date ({s})", .{current_ref}),
        } };
    }
    if (latest or newest_version.compatibleWith(current)) {
        return .{ .target = .{
            .url = try pins.tagUrl(arena, pin, newest.name),
            .label = newest.name,
        } };
    }
    const compatible_tag = refs.newestCompatibleTag(current);
    if (compatible_tag) |tag| {
        const version = pins.parseVersionTag(tag.name).?;
        if (version.newerThan(current)) {
            return .{ .target = .{
                .url = try pins.tagUrl(arena, pin, tag.name),
                .label = tag.name,
            } };
        }
    }
    return .{ .skip = .{
        .outcome = .held,
        .reason = try arena.print(
            "held at {s}; newest is {s} (use --latest or @{s})",
            .{ current_ref, newest.name, newest.name },
        ),
    } };
}

test "probe reports tag updates, frozen commits, floating branches, and skipped pins" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const source =
        \\.{
        \\    .name = .demo,
        \\    .dependencies = .{
        \\        .cli = .{
        \\            .url = "https://baskingspot.dev/cli/v0.4.0.tar.gz",
        \\            .hash = "cli-0.4.0-abc",
        \\        },
        \\        .stdx = .{
        \\            .url = "https://baskingspot.dev/stdx/v0.11.0.tar.gz",
        \\            .hash = "stdx-0.11.0-def",
        \\        },
        \\        .frozen = .{
        \\            .url = "git+https://x.co/f#0123456789abcdef0123456789abcdef01234567",
        \\            .hash = "frozen-0.1.0-abc",
        \\        },
        \\        .branchy = .{
        \\            .url = "git+https://github.com/example/branchy#main",
        \\            .hash = "branchy-0.1.0-abc",
        \\        },
        \\        .local = .{
        \\            .path = "../local",
        \\        },
        \\        .tarball = .{
        \\            .url = "https://example.com/tarball-1.0.0.tar.gz",
        \\            .hash = "tarball-1.0.0-abc",
        \\        },
        \\    },
        \\}
    ;
    const parsed: manifest.Manifest = try .parse(arena, "build.zig.zon", source);
    const fake: Fake = .{
        .refs = &.{
            .{ .repo = "https://github.com/baskingspot/cli", .text =
            \\1111111111111111111111111111111111111111 refs/tags/v0.4.0
            \\2222222222222222222222222222222222222222 refs/tags/v0.5.0
            },
            .{ .repo = "https://github.com/baskingspot/stdx", .text =
            \\1111111111111111111111111111111111111111 refs/tags/v0.11.0
            \\2222222222222222222222222222222222222222 refs/tags/v0.12.0
            },
            .{ .repo = "https://github.com/example/branchy", .text =
            \\1111111111111111111111111111111111111111 refs/heads/main
            },
        },
    };
    const backend = fake.backend();
    const report = try probe(arena, io, &backend, &parsed, &pins.builtin_rules, Progress.none);
    try testing.expectEqual(@as(usize, 6), report.rows.len);
    try testing.expectEqual(@as(u32, 2), report.updates);
    try testing.expectEqual(@as(u32, 0), report.errors);

    try testing.expectEqualStrings("cli", report.rows[0].key);
    try testing.expectEqual(RowState.update, report.rows[0].state);
    try testing.expectEqualStrings("v0.5.0", report.rows[0].latest);
    try testing.expectEqual(RowState.update, report.rows[1].state);
    try testing.expectEqualStrings("v0.12.0", report.rows[1].latest);
    try testing.expectEqual(RowState.frozen, report.rows[2].state);
    try testing.expectEqual(RowState.floating, report.rows[3].state);
    try testing.expectEqual(RowState.path, report.rows[4].state);
    try testing.expectEqual(RowState.unknown, report.rows[5].state);
}

test "probe propagates a canceled lookup" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const source =
        \\.{
        \\    .name = .demo,
        \\    .dependencies = .{
        \\        .cli = .{
        \\            .url = "https://baskingspot.dev/cli/v0.4.0.tar.gz",
        \\            .hash = "cli-0.4.0-abc",
        \\        },
        \\    },
        \\}
    ;
    const parsed: manifest.Manifest = try .parse(arena, "build.zig.zon", source);
    const Cancel = struct {
        fn lsRemote(
            _: *const Backend,
            _: Allocator,
            _: Io,
            _: []const u8,
        ) anyerror!RefsResult {
            return error.Canceled;
        }

        fn fetchHash(
            _: *const Backend,
            _: Allocator,
            _: Io,
            _: []const u8,
            _: []const u8,
        ) anyerror!HashResult {
            return .{ .failed = "unused" };
        }
    };
    const backend: Backend = .{
        .ctx = null,
        .zig = "",
        .concurrency = .serial,
        .ls_remote = Cancel.lsRemote,
        .fetch_hash = Cancel.fetchHash,
    };
    try testing.expectError(
        error.Canceled,
        probe(arena, io, &backend, &parsed, &pins.builtin_rules, Progress.none),
    );
}

test "probe bounds concurrent lookups and keeps duplicate and manifest order" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var source_buf: [4096]u8 = undefined;
    var source_writer: Io.Writer = .fixed(&source_buf);
    try source_writer.writeAll(".{\n    .name = .demo,\n    .dependencies = .{\n");
    for (0..LookupHarness.repo_count) |i| {
        try source_writer.print(
            "        .r{d} = .{{\n" ++
                "            .url = \"git+https://example.test/r{d}#v0.1.0\",\n" ++
                "            .hash = \"r{d}-0.1.0-abc\",\n" ++
                "        }},\n",
            .{ i, i, i },
        );
    }
    try source_writer.writeAll(
        \\        .duplicate = .{
        \\            .url = "git+https://example.test/r3#v0.2.0",
        \\            .hash = "duplicate-0.2.0-abc",
        \\        },
        \\    },
        \\}
        \\
    );
    const parsed: manifest.Manifest = try .parse(arena, "build.zig.zon", source_writer.buffered());
    var state: LookupHarness.State = .{};
    const backend = LookupHarness.backend(&state);
    const rules: []const pins.Rule = &pins.builtin_rules;
    var future = try io.concurrent(probe, .{
        arena,
        io,
        &backend,
        &parsed,
        rules,
        Progress.none,
    });
    errdefer {
        if (future.cancel(io)) |_| {} else |_| {}
    }
    const watchdog: Io.Timeout = .{
        .duration = .{ .raw = Io.Duration.fromSeconds(5), .clock = .awake },
    };
    for (0..max_lookup_workers) |index| {
        try state.started[index].waitTimeout(io, watchdog);
    }
    try testing.expectEqual(@as(u32, max_lookup_workers), state.active.load(.acquire));
    try testing.expectEqual(@as(u32, max_lookup_workers), state.calls.load(.acquire));

    var index: usize = max_lookup_workers;
    while (index > 0) {
        index -= 1;
        state.release[index].set(io);
        try state.finished[index].waitTimeout(io, watchdog);
    }
    for (max_lookup_workers..LookupHarness.repo_count) |tail| {
        try state.started[tail].waitTimeout(io, watchdog);
        state.release[tail].set(io);
        try state.finished[tail].waitTimeout(io, watchdog);
    }
    const report = try future.await(io);
    try testing.expectEqual(@as(u32, LookupHarness.repo_count), state.calls.load(.acquire));
    try testing.expectEqual(@as(u32, max_lookup_workers), state.peak.load(.acquire));
    try testing.expect(state.peak.load(.acquire) <= @as(u32, max_lookup_workers));
    try testing.expectEqual(@as(usize, 11), report.rows.len);
    for (report.rows[0..LookupHarness.repo_count], 0..) |row, i| {
        const key = try arena.print("r{d}", .{i});
        try testing.expectEqualStrings(key, row.key);
        try testing.expectEqual(RowState.update, row.state);
        try testing.expectEqualStrings("v0.2.0", row.latest);
    }
    try testing.expectEqualStrings("duplicate", report.rows[LookupHarness.repo_count].key);
    try testing.expectEqual(RowState.current, report.rows[LookupHarness.repo_count].state);
    try testing.expectEqualStrings("v0.2.0", report.rows[LookupHarness.repo_count].current);
}

test "probe cancellation stops concurrent lookups" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const source =
        \\.{
        \\    .name = .demo,
        \\    .dependencies = .{
        \\        .r0 = .{
        \\            .url = "git+https://example.test/r0#v0.1.0",
        \\            .hash = "r0-0.1.0-abc",
        \\        },
        \\        .r1 = .{
        \\            .url = "git+https://example.test/r1#v0.1.0",
        \\            .hash = "r1-0.1.0-abc",
        \\        },
        \\    },
        \\}
    ;
    const parsed: manifest.Manifest = try .parse(arena, "build.zig.zon", source);
    var state: LookupHarness.State = .{};
    const backend = LookupHarness.backend(&state);
    const rules: []const pins.Rule = &pins.builtin_rules;
    var future = try io.concurrent(probe, .{
        arena,
        io,
        &backend,
        &parsed,
        rules,
        Progress.none,
    });
    errdefer {
        if (future.cancel(io)) |_| {} else |_| {}
    }
    const watchdog: Io.Timeout = .{
        .duration = .{ .raw = Io.Duration.fromSeconds(5), .clock = .awake },
    };
    try state.started[0].waitTimeout(io, watchdog);
    try state.started[1].waitTimeout(io, watchdog);
    try testing.expectError(error.Canceled, future.cancel(io));
    try testing.expectEqual(@as(u32, 0), state.active.load(.acquire));
}

test "plan updates compatible tags, ignores frozen commits, and writes the manifest" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const source =
        \\.{
        \\    .name = .demo,
        \\    .dependencies = .{
        \\        .cli = .{
        \\            .url = "https://baskingspot.dev/cli/v0.4.0.tar.gz",
        \\            .hash = "cli-0.4.0-abc",
        \\        },
        \\        .frozen = .{
        \\            .url = "git+https://x.co/f#0123456789abcdef0123456789abcdef01234567",
        \\            .hash = "frozen-0.1.0-abc",
        \\        },
        \\    },
        \\}
    ;
    const parsed: manifest.Manifest = try .parse(arena, "build.zig.zon", source);
    const fake: Fake = .{
        .refs = &.{
            .{ .repo = "https://github.com/baskingspot/cli", .text =
            \\1111111111111111111111111111111111111111 refs/tags/v0.4.0
            \\2222222222222222222222222222222222222222 refs/tags/v0.4.1
            \\3333333333333333333333333333333333333333 refs/tags/v0.5.0
            },
        },
        .hashes = &.{
            .{ .url = "https://baskingspot.dev/cli/v0.5.0.tar.gz", .hash = "cli-0.5.0-new" },
        },
    };
    const backend = fake.backend();
    const rules = pins.builtin_rules[0..];
    const result = try plan(
        arena,
        io,
        &backend,
        &parsed,
        rules,
        Progress.none,
        &.{},
        "/tmp/project",
        .{},
    );
    try testing.expectEqual(@as(u32, 0), result.errors);
    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqualStrings("cli", result.changes[0].key);
    try testing.expectEqualStrings("v0.5.0", result.changes[0].new_label);
    try testing.expectEqualStrings(
        "https://baskingspot.dev/cli/v0.5.0.tar.gz",
        result.changes[0].new_url,
    );
    try testing.expectEqualStrings("cli-0.5.0-new", result.changes[0].new_hash);

    const rendered = try parsed.render(arena, &.{.{
        .dep_index = result.changes[0].dep_index,
        .url = result.changes[0].new_url,
        .hash = result.changes[0].new_hash,
    }});
    try testing.expect(mem.find(u8, rendered, "cli-0.5.0-new") != null);
    try testing.expect(mem.find(u8, rendered, "frozen-0.1.0-abc") != null);

    const frozen_note = result.notes[0];
    try testing.expectEqualStrings("frozen", frozen_note.key);
    try testing.expectEqual(Outcome.frozen, frozen_note.outcome);
}

test "plan --latest crosses a compatibility boundary" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const source =
        \\.{
        \\    .name = .demo,
        \\    .dependencies = .{
        \\        .stdx = .{
        \\            .url = "https://baskingspot.dev/stdx/v0.11.0.tar.gz",
        \\            .hash = "stdx-0.11.0-def",
        \\        },
        \\    },
        \\}
    ;
    const parsed: manifest.Manifest = try .parse(arena, "build.zig.zon", source);
    const fake: Fake = .{
        .refs = &.{.{
            .repo = "https://github.com/baskingspot/stdx",
            .text =
            \\1111111111111111111111111111111111111111 refs/tags/v0.11.0
            \\2222222222222222222222222222222222222222 refs/tags/v1.0.0
            ,
        }},
        .hashes = &.{.{
            .url = "https://baskingspot.dev/stdx/v1.0.0.tar.gz",
            .hash = "stdx-1.0.0-new",
        }},
    };
    const backend = fake.backend();
    const rules = pins.builtin_rules[0..];

    const held = try plan(
        arena,
        io,
        &backend,
        &parsed,
        rules,
        Progress.none,
        &.{},
        "/tmp/project",
        .{},
    );
    try testing.expectEqual(@as(usize, 0), held.changes.len);
    try testing.expectEqual(@as(usize, 1), held.notes.len);
    try testing.expectEqual(Outcome.held, held.notes[0].outcome);

    const moved = try plan(
        arena,
        io,
        &backend,
        &parsed,
        rules,
        Progress.none,
        &.{},
        "/tmp/project",
        .{ .latest = true },
    );
    try testing.expectEqual(@as(usize, 1), moved.changes.len);
    try testing.expectEqualStrings("v1.0.0", moved.changes[0].new_label);
}

test "an explicit ref pins a commit, tag, or branch" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const source =
        \\.{
        \\    .name = .demo,
        \\    .dependencies = .{
        \\        .stdx = .{
        \\            .url = "https://baskingspot.dev/stdx/v0.11.0.tar.gz",
        \\            .hash = "stdx-0.11.0-def",
        \\        },
        \\    },
        \\}
    ;
    const parsed: manifest.Manifest = try .parse(arena, "build.zig.zon", source);
    const commit_url =
        "git+https://github.com/baskingspot/stdx#" ++
        "0123456789abcdef0123456789abcdef01234567";
    const fake: Fake = .{
        .refs = &.{.{
            .repo = "https://github.com/baskingspot/stdx",
            .text =
            \\1111111111111111111111111111111111111111 refs/tags/v0.12.0
            \\2222222222222222222222222222222222222222 refs/heads/main
            ,
        }},
        .hashes = &.{
            .{ .url = "https://baskingspot.dev/stdx/v0.12.0.tar.gz", .hash = "stdx-0.12.0-new" },
            .{ .url = "git+https://github.com/baskingspot/stdx#main", .hash = "stdx-main-abc" },
            .{ .url = commit_url, .hash = "stdx-commit-abc" },
        },
    };
    const backend = fake.backend();
    const rules = pins.builtin_rules[0..];
    const sha = "0123456789abcdef0123456789abcdef01234567";

    const tag = try plan(
        arena,
        io,
        &backend,
        &parsed,
        rules,
        Progress.none,
        &.{.{ .key = "stdx", .target = "v0.12.0" }},
        "/tmp/project",
        .{},
    );
    try testing.expectEqualStrings(
        "https://baskingspot.dev/stdx/v0.12.0.tar.gz",
        tag.changes[0].new_url,
    );

    const branch = try plan(
        arena,
        io,
        &backend,
        &parsed,
        rules,
        Progress.none,
        &.{.{ .key = "stdx", .target = "main" }},
        "/tmp/project",
        .{},
    );
    try testing.expectEqualStrings(
        "git+https://github.com/baskingspot/stdx#main",
        branch.changes[0].new_url,
    );

    const commit = try plan(
        arena,
        io,
        &backend,
        &parsed,
        rules,
        Progress.none,
        &.{.{ .key = "stdx", .target = sha }},
        "/tmp/project",
        .{},
    );
    try testing.expectEqualStrings(commit_url, commit.changes[0].new_url);
}

test "a branch pin re-fetches the same URL and updates its hash" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const source =
        \\.{
        \\    .name = .demo,
        \\    .dependencies = .{
        \\        .tool = .{
        \\            .url = "git+https://x.co/t#main",
        \\            .hash = "tool-0.1.0-old",
        \\        },
        \\    },
        \\}
    ;
    const parsed: manifest.Manifest = try .parse(arena, "build.zig.zon", source);
    const fake: Fake = .{
        .refs = &.{.{ .repo = "https://x.co/t", .text =
        \\1111111111111111111111111111111111111111 refs/heads/main
        }},
        .hashes = &.{.{
            .url = "git+https://x.co/t#main",
            .hash = "tool-0.1.0-new",
        }},
    };
    const backend = fake.backend();
    const rules = pins.builtin_rules[0..];
    const result = try plan(
        arena,
        io,
        &backend,
        &parsed,
        rules,
        Progress.none,
        &.{.{ .key = "tool", .target = null }},
        "/tmp/project",
        .{},
    );
    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqualStrings("main", result.changes[0].old_label);
    try testing.expectEqualStrings("main", result.changes[0].new_label);
    try testing.expectEqualStrings("tool-0.1.0-new", result.changes[0].new_hash);
}

test "parseRequest reads a name and an optional ref" {
    const plain = try parseRequest("stdx");
    try testing.expectEqualStrings("stdx", plain.key);
    try testing.expect(plain.target == null);
    const pinned = try parseRequest("stdx@v0.12.0");
    try testing.expectEqualStrings("stdx", pinned.key);
    try testing.expectEqualStrings("v0.12.0", pinned.target.?);
    try testing.expectError(error.InvalidRequest, parseRequest(""));
    try testing.expectError(error.InvalidRequest, parseRequest("@v0.12.0"));
    try testing.expectError(error.InvalidRequest, parseRequest("stdx@"));
}

const LookupHarness = struct {
    const repo_count = 10;

    const State = struct {
        active: atomic.Value(u32) = .init(0),
        peak: atomic.Value(u32) = .init(0),
        calls: atomic.Value(u32) = .init(0),
        started: [repo_count]Io.Event = @splat(.unset),
        release: [repo_count]Io.Event = @splat(.unset),
        finished: [repo_count]Io.Event = @splat(.unset),
    };

    const refs_text =
        "1111111111111111111111111111111111111111 refs/tags/v0.1.0\n" ++
        "2222222222222222222222222222222222222222 refs/tags/v0.2.0\n";

    fn backend(state: *State) Backend {
        return .{
            .ctx = @ptrCast(state),
            .zig = "",
            .concurrency = .concurrent,
            .ls_remote = lsRemote,
            .fetch_hash = fetchHash,
        };
    }

    fn lsRemote(
        backend_self: *const Backend,
        arena: Allocator,
        io: Io,
        repo: []const u8,
    ) anyerror!RefsResult {
        const state: *State = @ptrCast(@alignCast(backend_self.ctx.?));
        const prefix = "https://example.test/r";
        if (!mem.startsWith(u8, repo, prefix)) return .{ .failed = "unexpected repo" };
        const suffix = repo[prefix.len..];
        if (suffix.len != 1 or suffix[0] < '0' or suffix[0] > '9') {
            return .{ .failed = "unexpected repo" };
        }
        const index: usize = suffix[0] - '0';
        _ = state.calls.fetchAdd(1, .monotonic);
        const active = state.active.fetchAdd(1, .acq_rel) + 1;
        _ = state.peak.fetchMax(active, .monotonic);
        defer _ = state.active.fetchSub(1, .acq_rel);
        state.started[index].set(io);
        try state.release[index].wait(io);
        const result: RefsResult = .{ .ok = try pins.parseRefs(arena, refs_text) };
        state.finished[index].set(io);
        return result;
    }

    fn fetchHash(
        _: *const Backend,
        _: Allocator,
        _: Io,
        _: []const u8,
        _: []const u8,
    ) anyerror!HashResult {
        return .{ .failed = "unused" };
    }
};

const Fake = struct {
    const RefEntry = struct { repo: []const u8, text: []const u8 };
    const HashEntry = struct { url: []const u8, hash: []const u8 };

    refs: []const RefEntry = &.{},
    hashes: []const HashEntry = &.{},
    fail_refs: ?[]const u8 = null,

    fn backend(self: *const Fake) Backend {
        return .{
            .ctx = @ptrCast(@constCast(self)),
            .zig = "",
            .concurrency = .serial,
            .ls_remote = lsRemote,
            .fetch_hash = fetchHash,
        };
    }

    fn lsRemote(
        backend_self: *const Backend,
        arena: Allocator,
        io: Io,
        repo: []const u8,
    ) !RefsResult {
        _ = io;
        const self: *const Fake = @ptrCast(@alignCast(backend_self.ctx.?));
        if (self.fail_refs) |message| return .{ .failed = message };
        for (self.refs) |entry| {
            if (!mem.eql(u8, entry.repo, repo)) continue;
            return .{ .ok = try pins.parseRefs(arena, entry.text) };
        }
        return .{ .failed = try arena.print("no fake refs for {s}", .{repo}) };
    }

    fn fetchHash(
        backend_self: *const Backend,
        arena: Allocator,
        io: Io,
        cwd: []const u8,
        url: []const u8,
    ) !HashResult {
        _ = io;
        _ = cwd;
        const self: *const Fake = @ptrCast(@alignCast(backend_self.ctx.?));
        for (self.hashes) |entry| {
            if (mem.eql(u8, entry.url, url)) return .{ .ok = entry.hash };
        }
        return .{ .failed = try arena.print("no fake hash for {s}", .{url}) };
    }
};
