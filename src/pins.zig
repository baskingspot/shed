//! Classify build.zig.zon dependency pins and find their upstream releases.
//!
//! A Zig dependency is a URL plus a content hash. There is no registry to ask
//! for versions, so a pin is resolved through the URL: a git+ URL names its own
//! repository, a tag archive URL is mapped to a repository by a rule, and a
//! plain tarball URL with no rule has no upstream to check.

const std = @import("std");
const ArrayList = std.ArrayList;
const ascii = std.ascii;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const EnvironMap = std.process.Environ.Map;
const testing = std.testing;

const manifest = @import("Manifest.zig");
const tree = @import("tree.zig");

pub const Kind = enum {
    tag,
    commit,
    branch,
    ref,
    path,
    unknown,

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .tag => "tag",
            .commit => "commit",
            .branch => "branch",
            .ref => "ref",
            .path => "path",
            .unknown => "unknown",
        };
    }
};

pub const Rule = struct {
    url: []const u8,
    git: []const u8,
};

/// The URL shapes shed understands without configuration. User rules from the
/// config file come first, so they can override these.
pub const builtin_rules = [_]Rule{
    .{
        .url = "https://baskingspot.dev/{name}/{version}.tar.gz",
        .git = "https://github.com/baskingspot/{name}",
    },
    .{
        .url = "https://github.com/{repo}/archive/refs/tags/{version}.tar.gz",
        .git = "https://github.com/{repo}",
    },
    .{
        .url = "https://github.com/{repo}/archive/{version}.tar.gz",
        .git = "https://github.com/{repo}",
    },
};

pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    pub fn newerThan(self: Version, other: Version) bool {
        if (self.major != other.major) return self.major > other.major;
        if (self.minor != other.minor) return self.minor > other.minor;
        return self.patch > other.patch;
    }

    /// The major version is the compatibility boundary. Zig pins carry no
    /// caret requirement, and 0.x minor releases are ordinary updates.
    pub fn compatibleWith(self: Version, current: Version) bool {
        return self.major == current.major;
    }
};

pub const Captures = struct {
    name: ?[]const u8,
    repo: ?[]const u8,
    version: ?[]const u8,
};

pub const Match = struct {
    rule: Rule,
    captures: Captures,
    repo: []const u8,
};

pub const Pin = struct {
    key: []const u8,
    url: ?[]const u8,
    hash: ?[]const u8,
    path: ?[]const u8,
    kind: Kind,
    ref: ?[]const u8,
    repo: ?[]const u8,
    rule: ?Rule,
    captures: Captures,
};

pub const Tag = struct {
    name: []const u8,
    sha: []const u8,
    peeled: bool,
};

pub const Refs = struct {
    tags: []const Tag,
    heads: []const Tag,
    head: ?[]const u8,

    pub fn tagSha(self: Refs, name: []const u8) ?[]const u8 {
        for (self.tags) |tag| {
            if (mem.eql(u8, tag.name, name)) return tag.sha;
        }
        return null;
    }

    pub fn headSha(self: Refs, name: []const u8) ?[]const u8 {
        for (self.heads) |tag| {
            if (mem.eql(u8, tag.name, name)) return tag.sha;
        }
        return null;
    }

    pub fn newestTag(self: Refs) ?Tag {
        var best: ?Tag = null;
        var best_version: ?Version = null;
        for (self.tags) |tag| {
            const version = parseVersionTag(tag.name) orelse continue;
            const better = if (best_version) |current| version.newerThan(current) else true;
            if (better) {
                best = tag;
                best_version = version;
            }
        }
        return best;
    }

    pub fn newestCompatibleTag(self: Refs, current: Version) ?Tag {
        var best: ?Tag = null;
        var best_version: ?Version = null;
        for (self.tags) |tag| {
            const version = parseVersionTag(tag.name) orelse continue;
            if (!version.compatibleWith(current)) continue;
            const better = if (best_version) |seen| version.newerThan(seen) else true;
            if (better) {
                best = tag;
                best_version = version;
            }
        }
        return best;
    }
};

const Config = struct {
    vanity: []const Rule = &.{},
};

const Placeholder = enum { name, repo, version };
const Part = union(enum) {
    literal: []const u8,
    capture: Placeholder,
};

pub fn parseVersionTag(tag: []const u8) ?Version {
    const body = if (tag.len > 0 and tag[0] == 'v') tag[1..] else tag;
    var parts = mem.splitScalar(u8, body, '.');
    const major_text = parts.next() orelse return null;
    const minor_text = parts.next() orelse return null;
    const patch_text = parts.next() orelse return null;
    if (parts.next() != null) return null;
    for ([_][]const u8{ major_text, minor_text, patch_text }) |text| {
        if (text.len == 0) return null;
        for (text) |c| {
            if (!ascii.isDigit(c)) return null;
        }
    }
    return .{
        .major = std.fmt.parseInt(u32, major_text, 10) catch return null,
        .minor = std.fmt.parseInt(u32, minor_text, 10) catch return null,
        .patch = std.fmt.parseInt(u32, patch_text, 10) catch return null,
    };
}

pub fn isCommit(ref: []const u8) bool {
    if (ref.len != 40) return false;
    for (ref) |c| {
        if (!ascii.isHex(c)) return false;
    }
    return true;
}

pub fn shortSha(ref: []const u8) []const u8 {
    return ref[0..@min(ref.len, 7)];
}

/// `$SHED_CONFIG`, else `$XDG_CONFIG_HOME/shed/config.zon`, else
/// `~/.config/shed/config.zon`. Configuration rules run before builtins.
pub fn loadRules(
    arena: Allocator,
    io: Io,
    env: *const EnvironMap,
    cwd: []const u8,
) ![]const Rule {
    var rules: ArrayList(Rule) = .empty;
    if (try configPath(arena, env, cwd)) |path| {
        if (tree.exists(io, path)) {
            const source = try Io.Dir.cwd().readFileAlloc(
                io,
                path,
                arena,
                .limited(1024 * 1024),
            );
            const configured = try parseConfig(arena, source);
            try rules.appendSlice(arena, configured);
        }
    }
    try rules.appendSlice(arena, &builtin_rules);
    return rules.toOwnedSlice(arena);
}

pub fn parseConfig(arena: Allocator, source: []const u8) ![]const Rule {
    const source_z = try arena.dupeSentinel(u8, source, 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(Config, .{
        .gpa = arena,
        .arena = arena,
        .source = source_z,
        .diagnostics = &diagnostics,
    }) catch return error.InvalidConfig;
    for (config.vanity) |rule| try validateRule(arena, rule);
    return config.vanity;
}

fn configPath(arena: Allocator, env: *const EnvironMap, cwd: []const u8) !?[]const u8 {
    if (env.get("SHED_CONFIG")) |path| {
        if (path.len > 0) {
            if (Io.Dir.path.isAbsolute(path)) return path;
            const resolved = try Io.Dir.path.resolveAlloc(arena, &.{ cwd, path });
            return resolved;
        }
    }
    if (env.get("XDG_CONFIG_HOME")) |home| {
        if (home.len > 0) {
            const path = try Io.Dir.path.join(arena, &.{ home, "shed", "config.zon" });
            return path;
        }
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) {
            const path = try Io.Dir.path.join(arena, &.{ home, ".config", "shed", "config.zon" });
            return path;
        }
    }
    return null;
}

fn validateRule(arena: Allocator, rule: Rule) !void {
    const url_parts = try splitPattern(arena, rule.url);
    var has_version = false;
    for (url_parts) |part| switch (part) {
        .capture => |ph| if (ph == .version) {
            has_version = true;
        },
        .literal => {},
    };
    if (!has_version) return error.InvalidConfig;
    _ = try splitPattern(arena, rule.git);
}

fn splitPattern(arena: Allocator, pattern: []const u8) ![]const Part {
    var parts: ArrayList(Part) = .empty;
    var seen: [3]bool = @splat(false);
    var start: usize = 0;
    var i: usize = 0;
    while (i < pattern.len) {
        const c = pattern[i];
        if (c == '}') return error.InvalidConfig;
        if (c != '{') {
            i += 1;
            continue;
        }
        if (i > start) try parts.append(arena, .{ .literal = pattern[start..i] });
        const close = mem.findScalarPos(u8, pattern, i + 1, '}') orelse
            return error.InvalidConfig;
        const name = pattern[i + 1 .. close];
        const ph: Placeholder = if (mem.eql(u8, name, "name"))
            .name
        else if (mem.eql(u8, name, "repo"))
            .repo
        else if (mem.eql(u8, name, "version"))
            .version
        else
            return error.InvalidConfig;
        const slot: usize = switch (ph) {
            .name => 0,
            .repo => 1,
            .version => 2,
        };
        if (seen[slot]) return error.InvalidConfig;
        seen[slot] = true;
        try parts.append(arena, .{ .capture = ph });
        i = close + 1;
        start = i;
    }
    if (start < pattern.len) try parts.append(arena, .{ .literal = pattern[start..] });
    return parts.toOwnedSlice(arena);
}

pub fn matchUrl(arena: Allocator, rules: []const Rule, url: []const u8) !?Match {
    for (rules) |rule| {
        const parts = try splitPattern(arena, rule.url);
        var captures: Captures = .{ .name = null, .repo = null, .version = null };
        if (!matchAt(parts, 0, url, 0, &captures)) continue;
        return .{
            .rule = rule,
            .captures = captures,
            .repo = try expand(arena, rule.git, captures),
        };
    }
    return null;
}

fn matchAt(
    parts: []const Part,
    index: usize,
    url: []const u8,
    pos: usize,
    captures: *Captures,
) bool {
    if (index == parts.len) return pos == url.len;
    switch (parts[index]) {
        .literal => |literal| {
            if (!mem.startsWith(u8, url[pos..], literal)) return false;
            return matchAt(parts, index + 1, url, pos + literal.len, captures);
        },
        .capture => |placeholder| {
            var end = pos;
            while (end < url.len) {
                end += 1;
                const c = url[end - 1];
                if (placeholder != .repo and c == '/') break;
                if (c == '?' or c == '#') break;
                const saved = getCapture(captures, placeholder);
                setCapture(captures, placeholder, url[pos..end]);
                if (matchAt(parts, index + 1, url, end, captures)) return true;
                setCapture(captures, placeholder, saved);
            }
            return false;
        },
    }
}

fn getCapture(captures: *const Captures, placeholder: Placeholder) ?[]const u8 {
    return switch (placeholder) {
        .name => captures.name,
        .repo => captures.repo,
        .version => captures.version,
    };
}

fn setCapture(captures: *Captures, placeholder: Placeholder, value: ?[]const u8) void {
    switch (placeholder) {
        .name => captures.name = value,
        .repo => captures.repo = value,
        .version => captures.version = value,
    }
}

fn expand(arena: Allocator, template: []const u8, captures: Captures) ![]const u8 {
    var out: ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] != '{') {
            try out.append(arena, template[i]);
            i += 1;
            continue;
        }
        const close = mem.findScalarPos(u8, template, i + 1, '}') orelse
            return error.InvalidConfig;
        const name = template[i + 1 .. close];
        const value = if (mem.eql(u8, name, "name"))
            captures.name orelse return error.InvalidConfig
        else if (mem.eql(u8, name, "repo"))
            captures.repo orelse return error.InvalidConfig
        else if (mem.eql(u8, name, "version"))
            captures.version orelse return error.InvalidConfig
        else
            return error.InvalidConfig;
        try out.appendSlice(arena, value);
        i = close + 1;
    }
    return out.toOwnedSlice(arena);
}

pub fn classify(
    arena: Allocator,
    rules: []const Rule,
    dep: manifest.Dependency,
) !Pin {
    var pin: Pin = .{
        .key = dep.key,
        .url = dep.url,
        .hash = dep.hash,
        .path = dep.path,
        .kind = .unknown,
        .ref = null,
        .repo = null,
        .rule = null,
        .captures = .{ .name = null, .repo = null, .version = null },
    };
    if (dep.url == null) {
        pin.kind = if (dep.path != null) .path else .unknown;
        return pin;
    }
    const url = dep.url.?;
    if (mem.startsWith(u8, url, "git+")) {
        const rest = url["git+".len..];
        const hash_pos = mem.findScalar(u8, rest, '#');
        pin.repo = if (hash_pos) |p| rest[0..p] else rest;
        const fragment = if (hash_pos) |p| rest[p + 1 ..] else "";
        if (fragment.len == 0) {
            pin.kind = .branch;
            return pin;
        }
        if (isCommit(fragment)) {
            pin.kind = .commit;
            pin.ref = fragment;
            return pin;
        }
        if (mem.startsWith(u8, fragment, "refs/tags/")) {
            pin.ref = fragment["refs/tags/".len..];
            pin.kind = .tag;
        } else if (mem.startsWith(u8, fragment, "refs/heads/")) {
            pin.ref = fragment["refs/heads/".len..];
            pin.kind = .branch;
        } else {
            pin.ref = fragment;
            pin.kind = if (parseVersionTag(fragment) != null) .tag else .ref;
        }
        return pin;
    }
    if (try matchUrl(arena, rules, url)) |matched| {
        pin.repo = matched.repo;
        pin.rule = matched.rule;
        pin.captures = matched.captures;
        pin.ref = matched.captures.version;
        pin.kind = if (pin.ref != null and parseVersionTag(pin.ref.?) != null) .tag else .ref;
        return pin;
    }
    pin.kind = .unknown;
    return pin;
}

/// The URL a tag pin takes for a new tag. A vanity rule keeps its shape; a
/// git+ pin names the tag directly.
pub fn tagUrl(arena: Allocator, pin: Pin, tag: []const u8) ![]const u8 {
    if (pin.rule) |rule| {
        var captures = pin.captures;
        captures.version = tag;
        return expand(arena, rule.url, captures);
    }
    const repo = pin.repo orelse return error.NoUpstream;
    return arena.print("git+{s}#{s}", .{ repo, tag });
}

pub fn commitUrl(arena: Allocator, pin: Pin, sha: []const u8) ![]const u8 {
    const repo = pin.repo orelse return error.NoUpstream;
    return arena.print("git+{s}#{s}", .{ repo, sha });
}

pub fn branchUrl(arena: Allocator, pin: Pin, branch: []const u8) ![]const u8 {
    const repo = pin.repo orelse return error.NoUpstream;
    return arena.print("git+{s}#{s}", .{ repo, branch });
}

pub fn parseRefs(arena: Allocator, text: []const u8) !Refs {
    var tags: ArrayList(Tag) = .empty;
    var heads: ArrayList(Tag) = .empty;
    var head: ?[]const u8 = null;
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or mem.startsWith(u8, line, "ref:")) continue;
        const sep = mem.findAny(u8, line, " \t") orelse continue;
        const sha = line[0..sep];
        const name = mem.trimStart(u8, line[sep + 1 ..], " \t");
        if (mem.eql(u8, name, "HEAD")) {
            head = sha;
        } else if (mem.startsWith(u8, name, "refs/tags/")) {
            var tag_name = name["refs/tags/".len..];
            var peeled = false;
            if (mem.endsWith(u8, tag_name, "^{}")) {
                tag_name = tag_name[0 .. tag_name.len - 3];
                peeled = true;
            }
            try putTag(arena, &tags, tag_name, sha, peeled);
        } else if (mem.startsWith(u8, name, "refs/heads/")) {
            try heads.append(arena, .{
                .name = name["refs/heads/".len..],
                .sha = sha,
                .peeled = false,
            });
        }
    }
    return .{
        .tags = try tags.toOwnedSlice(arena),
        .heads = try heads.toOwnedSlice(arena),
        .head = head,
    };
}

fn putTag(
    arena: Allocator,
    tags: *ArrayList(Tag),
    name: []const u8,
    sha: []const u8,
    peeled: bool,
) !void {
    for (tags.items) |*tag| {
        if (!mem.eql(u8, tag.name, name)) continue;
        if (peeled or !tag.peeled) {
            tag.sha = sha;
            tag.peeled = peeled;
        }
        return;
    }
    try tags.append(arena, .{ .name = name, .sha = sha, .peeled = peeled });
}

test "classify reads tag, commit, branch, path, and unknown pins" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tag = try classify(arena, &builtin_rules, .{
        .key = "stdx",
        .url = "https://baskingspot.dev/stdx/v0.11.0.tar.gz",
        .hash = "stdx-0.11.0-abc",
    });
    try testing.expectEqual(Kind.tag, tag.kind);
    try testing.expectEqualStrings("v0.11.0", tag.ref.?);
    try testing.expectEqualStrings("https://github.com/baskingspot/stdx", tag.repo.?);

    const commit = try classify(arena, &builtin_rules, .{
        .key = "tree",
        .url = "git+https://github.com/example/tree#0123456789abcdef0123456789abcdef01234567",
        .hash = "tree-0.1.0-abc",
    });
    try testing.expectEqual(Kind.commit, commit.kind);
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", commit.ref.?);
    try testing.expectEqualStrings("https://github.com/example/tree", commit.repo.?);

    const branch = try classify(arena, &builtin_rules, .{
        .key = "mainline",
        .url = "git+https://github.com/example/mainline#main",
        .hash = "mainline-0.1.0-abc",
    });
    try testing.expectEqual(Kind.ref, branch.kind);
    try testing.expectEqualStrings("main", branch.ref.?);

    const floating = try classify(arena, &builtin_rules, .{
        .key = "head",
        .url = "git+https://github.com/example/head",
        .hash = "head-0.1.0-abc",
    });
    try testing.expectEqual(Kind.branch, floating.kind);
    try testing.expect(floating.ref == null);

    const path = try classify(arena, &builtin_rules, .{
        .key = "local",
        .path = "../local",
    });
    try testing.expectEqual(Kind.path, path.kind);

    const unknown = try classify(arena, &builtin_rules, .{
        .key = "tarball",
        .url = "https://example.com/pkg-1.0.0.tar.gz",
        .hash = "pkg-1.0.0-abc",
    });
    try testing.expectEqual(Kind.unknown, unknown.kind);
}

test "GitHub tag archives map to their repository" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pin = try classify(arena, &builtin_rules, .{
        .key = "tool",
        .url = "https://github.com/owner/tool/archive/refs/tags/v1.2.3.tar.gz",
        .hash = "tool-1.2.3-abc",
    });
    try testing.expectEqual(Kind.tag, pin.kind);
    try testing.expectEqualStrings("https://github.com/owner/tool", pin.repo.?);
    try testing.expectEqualStrings(
        "https://github.com/owner/tool/archive/refs/tags/v1.3.0.tar.gz",
        try tagUrl(arena, pin, "v1.3.0"),
    );
}

test "custom rules match vanity URL terms and rebuild the URL" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const config =
        \\.{
        \\    .vanity = .{
        \\        .{
        \\            .url = "https://pkg.example.com/{name}/{version}.tar.gz",
        \\            .git = "https://git.example.com/team/{name}",
        \\        },
        \\    },
        \\}
    ;
    const custom = try parseConfig(arena, config);
    var rules: ArrayList(Rule) = .empty;
    try rules.appendSlice(arena, custom);
    try rules.appendSlice(arena, &builtin_rules);

    const pin = try classify(arena, rules.items, .{
        .key = "widget",
        .url = "https://pkg.example.com/widget/v2.0.0.tar.gz",
        .hash = "widget-2.0.0-abc",
    });
    try testing.expectEqual(Kind.tag, pin.kind);
    try testing.expectEqualStrings("https://git.example.com/team/widget", pin.repo.?);
    try testing.expectEqualStrings(
        "https://pkg.example.com/widget/v2.1.0.tar.gz",
        try tagUrl(arena, pin, "v2.1.0"),
    );
}

test "invalid custom rules are rejected" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.InvalidConfig, parseConfig(arena,
        \\.{
        \\    .vanity = .{
        \\        .{ .url = "https://example.com/fixed.tar.gz", .git = "https://github.com/a/b" },
        \\    },
        \\}
    ));
    try testing.expectError(error.InvalidConfig, parseConfig(arena,
        \\.{
        \\    .vanity = .{
        \\        .{
        \\            .url = "https://example.com/{nope}/{version}.tar.gz",
        \\            .git = "https://github.com/a/b",
        \\        },
        \\    },
        \\}
    ));
}

test "compatibility uses the major version as the boundary" {
    const v1_2_3 = parseVersionTag("v1.2.3").?;
    try testing.expect((parseVersionTag("v1.3.0").?).compatibleWith(v1_2_3));
    try testing.expect(!(parseVersionTag("v2.0.0").?).compatibleWith(v1_2_3));

    const v0_11_0 = parseVersionTag("v0.11.0").?;
    try testing.expect((parseVersionTag("v0.11.4").?).compatibleWith(v0_11_0));
    try testing.expect((parseVersionTag("v0.12.0").?).compatibleWith(v0_11_0));
    try testing.expect(!(parseVersionTag("v1.0.0").?).compatibleWith(v0_11_0));

    try testing.expect(parseVersionTag("v0.12.0").?.newerThan(v0_11_0));
    try testing.expect(parseVersionTag("0.1.0") != null);
    try testing.expect(parseVersionTag("v1.2") == null);
    try testing.expect(parseVersionTag("v1.2.3-rc1") == null);
}

test "ls-remote output keeps tags, heads, and HEAD" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const output =
        \\1234567890123456789012345678901234567890 HEAD
        \\ref: refs/heads/main HEAD
        \\1111111111111111111111111111111111111111 refs/heads/main
        \\2222222222222222222222222222222222222222 refs/tags/v0.1.0
        \\3333333333333333333333333333333333333333 refs/tags/v0.2.0
        \\4444444444444444444444444444444444444444 refs/tags/v0.2.0^{}
        \\5555555555555555555555555555555555555555 refs/tags/weird
    ;
    const refs = try parseRefs(arena, output);
    try testing.expectEqualStrings(
        "1111111111111111111111111111111111111111",
        refs.headSha("main").?,
    );
    try testing.expectEqualStrings(
        "2222222222222222222222222222222222222222",
        refs.tagSha("v0.1.0").?,
    );
    try testing.expectEqualStrings(
        "4444444444444444444444444444444444444444",
        refs.tagSha("v0.2.0").?,
    );
    try testing.expectEqualStrings(
        "5555555555555555555555555555555555555555",
        refs.tagSha("weird").?,
    );
    try testing.expectEqualStrings("v0.2.0", refs.newestTag().?.name);
}
