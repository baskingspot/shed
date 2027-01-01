//! Read dependency pins from build.zig.zon and rewrite URLs and hashes in
//! place without touching comments or layout.

const std = @import("std");
const ArrayList = std.ArrayList;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const Ast = std.zig.Ast;
const TokenIndex = Ast.TokenIndex;
const Zoir = std.zig.Zoir;
const ZonGen = std.zig.ZonGen;

const tree = @import("tree.zig");

pub const Manifest = @This();

const max_manifest_bytes = 4 * 1024 * 1024;

// ast-grep-ignore: public-struct-field-default -- manifest schema: url and hash, or path
pub const Dependency = struct {
    key: []const u8,
    url: ?[]const u8 = null,
    hash: ?[]const u8 = null,
    path: ?[]const u8 = null,
    url_token: ?TokenIndex = null,
    hash_token: ?TokenIndex = null,
};

pub const Change = struct {
    dep_index: u32,
    url: []const u8,
    hash: []const u8,
};

path: []const u8,
source: []const u8,
ast: Ast,
deps: []const Dependency,

pub fn parse(arena: Allocator, path: []const u8, source: []const u8) !Manifest {
    const source_z = try arena.dupeSentinel(u8, source, 0);
    const ast: Ast = try .parse(arena, source_z, .{ .mode = .zon });
    if (ast.errors.len > 0) return error.InvalidManifest;
    const zoir = try ZonGen.generate(arena, ast, .{});
    if (zoir.hasCompileErrors()) return error.InvalidManifest;
    const root = switch (Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |s| s,
        else => return error.InvalidManifest,
    };

    var deps: ArrayList(Dependency) = .empty;
    for (root.names, 0..) |name, i| {
        if (!mem.eql(u8, name.get(&zoir), "dependencies")) continue;
        const dep_value = switch (root.vals.at(@intCast(i)).get(&zoir)) {
            .struct_literal => |s| s,
            .empty_literal => break,
            else => return error.InvalidManifest,
        };
        for (dep_value.names, 0..) |dep_name, j| {
            const entry = switch (dep_value.vals.at(@intCast(j)).get(&zoir)) {
                .struct_literal => |s| s,
                .empty_literal => continue,
                else => return error.InvalidManifest,
            };
            const dependency = try parseDependency(
                arena,
                &ast,
                &zoir,
                dep_name.get(&zoir),
                entry,
            );
            try deps.append(arena, dependency);
        }
        break;
    }
    return .{
        .path = path,
        .source = source,
        .ast = ast,
        .deps = try deps.toOwnedSlice(arena),
    };
}

fn parseDependency(
    arena: Allocator,
    ast: *const Ast,
    zoir: *const Zoir,
    key: []const u8,
    entry: anytype,
) !Dependency {
    var dep: Dependency = .{ .key = try arena.dupe(u8, key) };
    for (entry.names, 0..) |field_name, k| {
        const value = entry.vals.at(@intCast(k));
        const field = field_name.get(zoir);
        if (mem.eql(u8, field, "url")) {
            dep.url = try stringValue(arena, zoir, value);
            dep.url_token = try stringToken(ast, zoir, value);
        } else if (mem.eql(u8, field, "hash")) {
            dep.hash = try stringValue(arena, zoir, value);
            dep.hash_token = try stringToken(ast, zoir, value);
        } else if (mem.eql(u8, field, "path")) {
            dep.path = try stringValue(arena, zoir, value);
        }
    }
    return dep;
}

fn stringValue(arena: Allocator, zoir: *const Zoir, value: Zoir.Node.Index) ![]const u8 {
    return switch (value.get(zoir)) {
        .string_literal => |s| try arena.dupe(u8, s),
        else => error.InvalidManifest,
    };
}

fn stringToken(ast: *const Ast, zoir: *const Zoir, value: Zoir.Node.Index) !TokenIndex {
    const node = value.getAstNode(zoir);
    const token = ast.nodeMainToken(node);
    if (ast.tokenTag(token) != .string_literal) return error.InvalidManifest;
    return token;
}

pub fn load(arena: Allocator, io: Io, path: []const u8) !Manifest {
    const source = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_manifest_bytes));
    return parse(arena, path, source);
}

/// The nearest directory at or above `cwd` that holds a build.zig.zon.
pub fn findRoot(arena: Allocator, io: Io, cwd: []const u8) ![]const u8 {
    var dir = cwd;
    while (true) {
        const candidate = try Io.Dir.path.join(arena, &.{ dir, "build.zig.zon" });
        if (tree.exists(io, candidate)) return dir;
        const parent = Io.Dir.path.dirname(dir) orelse return error.ManifestNotFound;
        if (mem.eql(u8, parent, dir)) return error.ManifestNotFound;
        dir = parent;
    }
}

/// Rewrite the URL and hash of every changed dependency, leaving all other
/// bytes of the manifest intact.
const Replacement = struct {
    start: u32,
    end: u32,
    text: []const u8,
};

pub fn render(self: *const Manifest, arena: Allocator, changes: []const Change) ![]const u8 {
    var replacements: ArrayList(Replacement) = .empty;
    for (changes) |change| {
        const dep = self.deps[change.dep_index];
        const url_token = dep.url_token orelse return error.MissingField;
        const hash_token = dep.hash_token orelse return error.MissingField;
        try replacements.append(arena, try replacementFor(&self.ast, url_token, change.url, arena));
        const replacement = try replacementFor(&self.ast, hash_token, change.hash, arena);
        try replacements.append(arena, replacement);
    }
    mem.sort(Replacement, replacements.items, {}, replacementLessThan);

    var out: ArrayList(u8) = .empty;
    var cursor: u32 = 0;
    for (replacements.items) |rep| {
        if (rep.start < cursor) return error.OverlappingChange;
        try out.appendSlice(arena, self.source[cursor..rep.start]);
        try out.appendSlice(arena, rep.text);
        cursor = rep.end;
    }
    try out.appendSlice(arena, self.source[cursor..]);
    return out.toOwnedSlice(arena);
}

fn replacementFor(
    ast: *const Ast,
    token: TokenIndex,
    value: []const u8,
    arena: Allocator,
) !Replacement {
    const start = ast.tokenStart(token);
    const end = start + @as(u32, @intCast(ast.tokenSlice(token).len));
    return .{ .start = start, .end = end, .text = try quote(arena, value) };
}

fn quote(arena: Allocator, value: []const u8) ![]const u8 {
    var out: ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (value) |c| switch (c) {
        '"' => try out.appendSlice(arena, "\\\""),
        '\\' => try out.appendSlice(arena, "\\\\"),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        else => try out.append(arena, c),
    };
    try out.append(arena, '"');
    return out.toOwnedSlice(arena);
}

fn replacementLessThan(_: void, a: Replacement, b: Replacement) bool {
    return a.start < b.start;
}

test "parse reads every dependency field and keeps manifest order" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\.{
        \\    .name = .demo,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x1234,
        \\    .dependencies = .{
        \\        // a comment survives edits
        \\        .cli = .{
        \\            .url = "https://x.co/cli/v0.4.0.tar.gz",
        \\            .hash = "cli-0.4.0-abc",
        \\        },
        \\        .stdx = .{
        \\            .url = "git+https://x.co/stdx#abc123",
        \\            .hash = "stdx-0.11.0-def",
        \\        },
        \\        .local = .{
        \\            .path = "../local",
        \\        },
        \\    },
        \\}
    ;
    const parsed: Manifest = try .parse(arena, "build.zig.zon", source);
    try testing.expectEqual(@as(usize, 3), parsed.deps.len);
    try testing.expectEqualStrings("cli", parsed.deps[0].key);
    try testing.expectEqualStrings("https://x.co/cli/v0.4.0.tar.gz", parsed.deps[0].url.?);
    try testing.expectEqualStrings("cli-0.4.0-abc", parsed.deps[0].hash.?);
    try testing.expect(parsed.deps[0].url_token != null);
    try testing.expectEqualStrings("stdx", parsed.deps[1].key);
    try testing.expectStringStartsWith(parsed.deps[1].url.?, "git+https://");
    try testing.expectEqualStrings("local", parsed.deps[2].key);
    try testing.expectEqualStrings("../local", parsed.deps[2].path.?);
    try testing.expect(parsed.deps[2].url == null);
}

test "render rewrites only the changed url and hash" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\.{
        \\    .name = .demo,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x1234,
        \\    .dependencies = .{
        \\        // a comment survives edits
        \\        .cli = .{
        \\            .url = "https://x.co/cli/v0.4.0.tar.gz",
        \\            .hash = "cli-0.4.0-abc",
        \\        },
        \\        .stdx = .{
        \\            .url = "https://x.co/stdx/v0.11.0.tar.gz",
        \\            .hash = "stdx-0.11.0-def",
        \\        },
        \\    },
        \\}
    ;
    const parsed: Manifest = try .parse(arena, "build.zig.zon", source);
    const rendered = try parsed.render(arena, &.{.{
        .dep_index = 1,
        .url = "https://x.co/stdx/v0.12.0.tar.gz",
        .hash = "stdx-0.12.0-new",
    }});
    const expected =
        \\.{
        \\    .name = .demo,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x1234,
        \\    .dependencies = .{
        \\        // a comment survives edits
        \\        .cli = .{
        \\            .url = "https://x.co/cli/v0.4.0.tar.gz",
        \\            .hash = "cli-0.4.0-abc",
        \\        },
        \\        .stdx = .{
        \\            .url = "https://x.co/stdx/v0.12.0.tar.gz",
        \\            .hash = "stdx-0.12.0-new",
        \\        },
        \\    },
        \\}
    ;
    try testing.expectEqualStrings(expected, rendered);
}

test "an empty dependencies table yields no dependencies" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\.{
        \\    .name = .demo,
        \\    .dependencies = .{},
        \\}
    ;
    const parsed: Manifest = try .parse(arena, "build.zig.zon", source);
    try testing.expectEqual(@as(usize, 0), parsed.deps.len);
}

test "a manifest without dependencies is valid and empty" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\.{
        \\    .name = .demo,
        \\}
    ;
    const parsed: Manifest = try .parse(arena, "build.zig.zon", source);
    try testing.expectEqual(@as(usize, 0), parsed.deps.len);
}
