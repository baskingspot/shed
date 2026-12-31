const std = @import("std");
const Io = std.Io;
const print = std.debug.print;
const process = std.process;

// Writes docs/content/reference.md from shed's command help. The generated
// page keeps the site's command reference level with the program.

pub fn main(init: process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len < 4 or args.len % 2 != 0) {
        print("Usage: {s} <name> <help-file>... <output-file>\n", .{args[0]});
        return error.InvalidArgs;
    }

    const output_file = args[args.len - 1];
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();

    try output.writer.writeAll(
        \\+++
        \\title = "Command reference"
        \\template = "page.html"
        \\+++
        \\
        \\# Command reference
        \\
        \\Every command and option, as shed prints it. Run `shed help COMMAND` for one command.
        \\
    );

    var index: usize = 1;
    while (index < args.len - 1) : (index += 2) {
        const name = args[index];
        const help_file = args[index + 1];
        const help_content = try Io.Dir.cwd().readFileAlloc(
            init.io,
            help_file,
            gpa,
            .limited(1024 * 1024),
        );
        defer gpa.free(help_content);

        try output.writer.print("\n## {s}\n\n```text\n", .{name});
        try output.writer.writeAll(help_content);
        if (help_content.len == 0 or help_content[help_content.len - 1] != '\n') {
            try output.writer.writeByte('\n');
        }
        try output.writer.writeAll("```\n");
    }

    try output.writer.writeAll("\nBack to [the guide](../).\n");
    try Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = output_file,
        .data = output.written(),
    });
}
