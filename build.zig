const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // `-Dstrip`: no debug info, as the release workflow ships it.
    const strip = b.option(bool, "strip", "Omit debug info (the release build)");

    // Both dependencies are the org's: `cli` is the argv cursor, and `stdx`
    // holds the primitives shed reaches for instead of writing its own.
    const stdx = b.dependency("stdx", .{ .target = target, .optimize = optimize });
    const cli = b.dependency("cli", .{ .target = target, .optimize = optimize });

    const options = b.addOptions();
    options.addOption([]const u8, "version", getVersion(b));

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "stdx", .module = stdx.module("stdx") },
            .{ .name = "cli", .module = cli.module("cli") },
        },
    });
    exe_mod.addOptions("build_options", options);

    const exe = b.addExecutable(.{
        .name = "shed",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run shed");
    run_step.dependOn(&run_cmd.step);

    // testingx is lazy: only this build's tests use the runner. The first
    // configure pass returns null, and the build runner fetches it and reruns
    // this script.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "stdx", .module = stdx.module("stdx") },
            .{ .name = "cli", .module = cli.module("cli") },
        },
    });
    test_mod.addOptions("build_options", options);
    const testingx_dep = b.dependencyLazy("testingx", .{ .target = target }) catch null;
    const exe_tests = b.addTest(.{
        .root_module = test_mod,
        .test_runner = if (testingx_dep) |dep|
            .{ .path = dep.path("src/runner.zig"), .mode = .simple }
        else
            null,
    });
    const run_tests = b.addRunArtifact(exe_tests);
    run_tests.addPassthruArgs();
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    const fmt_check = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "build.zig", "build.zig.zon" }),
        .check = true,
    });
    test_step.dependOn(&fmt_check.step);
}

fn getVersion(b: *std.Build) []const u8 {
    // A Nix build has no `.git`, so the package passes the version it read
    // from build.zig.zon.
    if (b.option(
        []const u8,
        "version",
        "The version to report; defaults to `git describe`",
    )) |version| {
        return version;
    }

    const git_describe = switch (b.runFallible(
        &.{ "git", "describe", "--match", "v*.*.*", "--tags" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        else => return "0.0.0",
    };
    const trimmed = std.mem.trim(u8, git_describe, " \n\r");
    const without_v = if (trimmed.len > 0 and trimmed[0] == 'v') trimmed[1..] else trimmed;

    if (std.mem.findScalar(u8, without_v, '-')) |dash_idx| {
        const tag_part = without_v[0..dash_idx];
        const rest = without_v[dash_idx + 1 ..];
        if (std.mem.findScalar(u8, rest, '-')) |second_dash| {
            const count = rest[0..second_dash];
            const hash = rest[second_dash + 1 ..];
            const hash_without_g = if (hash.len > 0 and hash[0] == 'g') hash[1..] else hash;
            return b.fmt("{s}-{s}+{s}", .{ tag_part, count, hash_without_g });
        }
    }
    return without_v;
}
