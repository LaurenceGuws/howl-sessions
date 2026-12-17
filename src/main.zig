//! Howl Sessions command grammar and foreground dispatch.
const std = @import("std");
const cli = @import("cli");
const build_options = @import("build_options");
const Foreground = @import("Foreground.zig");
const Client = @import("Client.zig");
const Drive = @import("Drive.zig");

const Action = enum { attach, completion, serve };
const Shell = enum { bash, fish, zsh, nu, pwsh };
const G = cli.Grammar(Action);
const limits: cli.Limits = .{ .tokens = 64, .bytes = 16 * 1024 };

const root: G.Command = .{
    .name = "howl-session",
    .description = "Howl Sessions",
    .children = &.{ .{
        .name = "serve",
        .description = "Run one terminal in the foreground using Lua config",
        .action = .serve,
        .forward = true,
        .help_standalone = true,
        .options = &.{.{
            .name = "config",
            .kind = .text,
            .required = true,
            .description = "Startup Lua config path",
        }},
        .examples = &.{"howl-session serve --config server.lua -- /usr/bin/bash"},
    }, .{
        .name = "attach",
        .description = "Read or watch snapshots, or submit one input or resize",
        .action = .attach,
        .help_standalone = true,
        .delimiter = .forbidden,
        .options = &.{ .{
            .name = "input",
            .kind = .text,
            .value_syntax = .literal,
            .description = "Queue one literal input chunk; no newline is added",
        }, .{
            .name = "resize",
            .kind = .text,
            .value_name = "ROWSxCOLS",
            .description = "Resize the current terminal (rows first)",
        }, .{
            .name = "watch",
            .description = "Stay attached for read-only updates",
        }, .{
            .name = "drive",
            .description = "Stay attached and forward standard input",
        } },
        .relations = &.{
            .{ .kind = .conflicts, .option = "input", .other = "resize" },
            .{ .kind = .conflicts, .option = "watch", .other = "input" },
            .{ .kind = .conflicts, .option = "watch", .other = "resize" },
            .{ .kind = .conflicts, .option = "drive", .other = "watch" },
            .{ .kind = .conflicts, .option = "drive", .other = "input" },
            .{ .kind = .conflicts, .option = "drive", .other = "resize" },
        },
        .arguments = &.{
            .{ .name = "IPV4", .description = "Numeric IPv4 address" },
            .{ .name = "PORT", .kind = .unsigned, .description = "TCP port" },
        },
    }, .{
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
    } },
};

/// Dispatches the shared grammar and foreground server.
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
                .attach => attach(
                    init,
                    call.argument(0).?.text,
                    call.argument(1).?.unsigned,
                    if (call.option("input")) |value| value.text else null,
                    if (call.option("resize")) |value| value.text else null,
                    call.option("watch") != null,
                    call.option("drive") != null,
                    writer,
                ) catch |err| {
                    const message = switch (err) {
                        error.InvalidPort => "port must be 1 through 65535",
                        error.InvalidAddress => "use a numeric IPv4 address",
                        error.AttachTimedOut => "server did not complete the attach handshake in time",
                        error.InvalidInputSize => "input must be 1 through 4096 bytes",
                        error.ControlOutcomeUnknown => "control acknowledgment missing; verify state before retrying",
                        error.TerminalBusy => "terminal busy; no change accepted",
                        error.ChildClosed => "child closed; no change accepted",
                        error.InvalidTerminalSize => "resize requires valid ROWSxCOLS within the server grid budget",
                        error.ControlFailed => "server could not apply the request",
                        error.DisplayStalled => "display stopped draining the final view",
                        else => @errorName(err),
                    };
                    try reportError(init, "attach", message);
                    return switch (err) {
                        error.InvalidPort, error.InvalidAddress, error.InvalidInputSize, error.InvalidTerminalSize => 2,
                        else => 1,
                    };
                },
                .serve => {
                    const config = call.option("config").?.text;
                    return Foreground.serve(init, config, call.forwarded, writer) catch |err| {
                        const message = switch (err) {
                            error.AbsoluteProgramRequired => "provide an absolute program path after --",
                            error.ExternalBindRequiresPeerAuthentication => "non-loopback listening requires peer authentication",
                            else => @errorName(err),
                        };
                        try reportError(init, "serve", message);
                        return switch (err) {
                            error.AbsoluteProgramRequired, error.ExternalBindRequiresPeerAuthentication => 2,
                            else => 1,
                        };
                    };
                },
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

fn attach(init: std.process.Init, host: []const u8, port: u64, input: ?[]const u8, resize: ?[]const u8, watch: bool, drive: bool, out: *std.Io.Writer) !void {
    if (port == 0 or port > std.math.maxInt(u16)) return error.InvalidPort;
    const endpoint = std.Io.net.Ip4Address.parse(host, @intCast(port)) catch return error.InvalidAddress;
    const allocator = init.gpa;
    if (drive) return Drive.run(init, endpoint);
    if (watch) {
        var stream = try Client.Watch.open(endpoint);
        defer stream.deinit();
        while (try stream.next(allocator)) |snapshot| {
            defer snapshot.deinit(allocator);
            try writeSnapshot(snapshot, out);
            try out.flush();
            try stream.acknowledge();
        }
        return;
    }
    const action: Client.Action = if (resize) |size| blk: {
        const x = std.mem.indexOfScalar(u8, size, 'x') orelse return error.InvalidTerminalSize;
        const rows = std.fmt.parseUnsigned(u16, size[0..x], 10) catch return error.InvalidTerminalSize;
        const cols = std.fmt.parseUnsigned(u16, size[x + 1 ..], 10) catch return error.InvalidTerminalSize;
        if (rows == 0 or cols == 0) return error.InvalidTerminalSize;
        break :blk .{ .resize = .{ .rows = rows, .cols = cols } };
    } else if (input) |bytes| .{ .input = bytes } else .observe;
    const snapshot = try Client.attach(allocator, endpoint, action, 3000);
    defer snapshot.deinit(allocator);
    try writeSnapshot(snapshot, out);
    switch (action) {
        .observe => {},
        .input => try out.writeAll("input queued\n"),
        .resize => |size| try out.print("resize applied {d}x{d}\n", .{ size.rows, size.cols }),
    }
}

fn writeSnapshot(snapshot: Client.Snapshot, out: *std.Io.Writer) !void {
    const header = snapshot.header;
    try out.print("attachment {d} revision {d} size {d}x{d} cursor {d},{d} visible={}\n", .{
        header.attachment, header.revision, header.rows, header.cols, header.cursor_row, header.cursor_col, header.cursor_visible,
    });
    try snapshot.write(out);
}

fn reportError(init: std.process.Init, action: []const u8, message: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &buffer);
    try stderr.interface.print("howl-session {s}: {s}\n", .{ action, message });
    try stderr.interface.flush();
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
