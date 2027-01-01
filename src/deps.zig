//! Dependency checks and updates against build.zig.zon.
//!
//! `probe` reports every direct dependency against its upstream tags.
//! `plan` turns update requests into URL and hash replacements. Both run
//! against a Backend so tests can supply tags and hashes without the network.

const std = @import("std");
const ArrayList = std.ArrayList;
const ArenaAllocator = std.heap.ArenaAllocator;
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

pub const HashResult = union(enum) {
    ok: []const u8,
    failed: []const u8,
};

pub const Backend = struct {
    ctx: ?*anyopaque,
    zig: []const u8,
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
    try testing.expectEqual(RowState.newer, report.rows[0].state);
    try testing.expectEqualStrings("v0.5.0", report.rows[0].latest);
    try testing.expectEqual(RowState.newer, report.rows[1].state);
    try testing.expectEqualStrings("v0.12.0", report.rows[1].latest);
    try testing.expectEqual(RowState.frozen, report.rows[2].state);
    try testing.expectEqual(RowState.floating, report.rows[3].state);
    try testing.expectEqual(RowState.path, report.rows[4].state);
    try testing.expectEqual(RowState.unknown, report.rows[5].state);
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
            .{ .url = "https://baskingspot.dev/cli/v0.4.1.tar.gz", .hash = "cli-0.4.1-new" },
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
    try testing.expectEqualStrings("v0.4.1", result.changes[0].new_label);
    try testing.expectEqualStrings(
        "https://baskingspot.dev/cli/v0.4.1.tar.gz",
        result.changes[0].new_url,
    );
    try testing.expectEqualStrings("cli-0.4.1-new", result.changes[0].new_hash);

    const rendered = try parsed.render(arena, &.{.{
        .dep_index = result.changes[0].dep_index,
        .url = result.changes[0].new_url,
        .hash = result.changes[0].new_hash,
    }});
    try testing.expect(mem.find(u8, rendered, "cli-0.4.1-new") != null);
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
            \\2222222222222222222222222222222222222222 refs/tags/v0.12.0
            ,
        }},
        .hashes = &.{.{
            .url = "https://baskingspot.dev/stdx/v0.12.0.tar.gz",
            .hash = "stdx-0.12.0-new",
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
    try testing.expectEqualStrings("v0.12.0", moved.changes[0].new_label);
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
