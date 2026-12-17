//! Offline command-line entry point. Runtime actions are only added with their owners.
const std = @import("std");
const cli = @import("cli");
const build_options = @import("build_options");

const Action = enum { completion };
const Shell = enum { bash, fish, zsh, nu, pwsh };
const G = cli.Grammar(Action);
const limits: cli.Limits = .{ .tokens = 8, .bytes = 4096 };

const root: G.Command = .{
    .name = "howl-session",
    .description = "Howl Sessions",
    .children = &.{.{
        .name = "completion",
        .description = "Generate a sourceable shell completion script",
        .action = .completion,
        .delimiter = .forbidden,
        .help_standalone = true,
        .arguments = &.{.{
            .name = "SHELL",
            .description = "Native shell adapter",
            .choices = cli.enumChoices(Shell),
        }},
    }},
};

/// Runs the one product grammar for help, version, discovery, and completion.
pub fn main(init: std.process.Init) !u8 {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    if (!args.skip()) return 2;
    // One extra token lets the parser report its normal admission diagnostic.
    var values: [limits.tokens + 1][]const u8 = undefined;
    var count: usize = 0;
    while (count < values.len) {
        values[count] = args.next() orelse break;
        count += 1;
    }
    const argv = values[0..count];
    var scratch: [limits.tokens]cli.Binding = undefined;
    var stdout_buffer: [4096]u8 = undefined;
    const file = std.Io.File.stdout();
    var stdout = file.writer(init.io, &stdout_buffer);
    const writer = &stdout.interface;

    if (argv.len != 0 and std.mem.eql(u8, argv[0], cli.introspection.endpoint)) {
        if (argv.len != 1) return 2;
        try G.writeSchema(&root, limits, writer);
    } else if (argv.len != 0 and std.mem.eql(u8, argv[0], cli.shell.endpoint)) {
        if (argv.len < 2 or argv.len > limits.tokens) return 2;
        if (!try complete(argv[1 .. argv.len - 1], argv[argv.len - 1], &scratch, writer)) return 2;
    } else {
        const command: []const []const u8 = if (argv.len == 0) &.{"--help"} else argv;
        switch (G.parse(&root, command, &scratch, limits)) {
            .help => |scope| try G.writeHelp(scope, writer, try cli.fileStyle(file, init.io, init.environ_map)),
            .version => try writer.print("{s} {s}\n", .{ root.name, build_options.version }),
            .invoke => |call| switch (call.action) {
                .completion => switch (call.argument(0).?.asEnum(Shell).?) {
                    .bash => try cli.shell.writeBash(root.name, writer),
                    .fish => try cli.shell.writeFish(root.name, writer),
                    .zsh => try cli.shell.writeZsh(root.name, writer),
                    .nu => try cli.shell.writeNu(root.name, writer),
                    .pwsh => try cli.shell.writePwsh(root.name, writer),
                },
            },
            .failure => |failure| {
                const err_file = std.Io.File.stderr();
                var stderr_buffer: [1024]u8 = undefined;
                var stderr = err_file.writer(init.io, &stderr_buffer);
                try G.writeDiagnostic(failure, &stderr.interface, try cli.fileStyle(err_file, init.io, init.environ_map));
                try stderr.interface.flush();
                return 2;
            },
        }
    }
    try writer.flush();
    return 0;
}

noinline fn complete(argv: []const []const u8, prefix: []const u8, scratch: []cli.Binding, writer: *std.Io.Writer) !bool {
    var candidates: [cli.shell.max_records]cli.Candidate = undefined;
    const suggestions = switch (G.complete(&root, argv, prefix, scratch, &candidates, limits)) {
        .failure => return false,
        .suggestions => |value| value,
    };
    var buffer: [cli.shell.max_bytes]u8 = undefined;
    var staging = std.Io.Writer.fixed(&buffer);
    var records: cli.shell.Records = .{ .writer = &staging };
    for (suggestions.candidates) |candidate| try records.writeStatic(candidate);
    try writer.writeAll(staging.buffered());
    return true;
}
