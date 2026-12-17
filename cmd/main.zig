//! Howl Sessions command grammar and foreground dispatch.
const std = @import("std");
const cli = @import("cli");
const build_options = @import("build_options");
const Foreground = @import("session_foreground");
const Host = @import("session_linux_host");

const Action = enum { attach, attach_route, attach_socket, completion, serve };
const Shell = enum { bash, fish, zsh, nu, pwsh };
const G = cli.Grammar(Action);
const limits: cli.Limits = .{ .tokens = 64, .bytes = 16 * 1024 };

const attach_relations: []const cli.Relation = &.{
    .{ .kind = .conflicts, .option = "input", .other = "resize" },
    .{ .kind = .conflicts, .option = "watch", .other = "input" },
    .{ .kind = .conflicts, .option = "watch", .other = "resize" },
    .{ .kind = .conflicts, .option = "drive", .other = "watch" },
    .{ .kind = .conflicts, .option = "drive", .other = "input" },
    .{ .kind = .conflicts, .option = "drive", .other = "resize" },
};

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
            .inherited = true,
            .description = "Queue one literal input chunk; no newline is added",
        }, .{
            .name = "resize",
            .kind = .text,
            .value_name = "ROWSxCOLS",
            .inherited = true,
            .description = "Resize the current terminal (rows first)",
        }, .{
            .name = "watch",
            .inherited = true,
            .description = "Stay attached for read-only updates",
        }, .{
            .name = "drive",
            .inherited = true,
            .description = "Stay attached and forward standard input",
        } },
        .relations = attach_relations,
        .arguments = &.{
            .{ .name = "IPV4", .description = "Numeric IPv4 address" },
            .{ .name = "PORT", .kind = .unsigned, .description = "TCP port" },
        },
        .children = &.{ .{
            .name = "route",
            .description = "Attach through an already active Hopward route",
            .action = .attach_route,
            .delimiter = .forbidden,
            .help_standalone = true,
            .arguments = &.{.{ .name = "ROUTE", .description = "Named Hopward route" }},
        }, .{
            .name = "socket",
            .description = "Attach to a same-account Unix socket",
            .action = .attach_socket,
            .delimiter = .forbidden,
            .help_standalone = true,
            .arguments = &.{.{ .name = "PATH", .description = "Absolute Unix socket pathname" }},
        } },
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
                .attach, .attach_route, .attach_socket => Host.attach(
                    init,
                    switch (call.action) {
                        .attach => .{ .tcp = .{ .host = call.argument(0).?.text, .port = call.argument(1).?.unsigned } },
                        .attach_route => .{ .route = call.argument(0).?.text },
                        .attach_socket => .{ .unix = call.argument(0).?.text },
                        else => return 2,
                    },
                    if (call.option("input")) |value| value.text else null,
                    if (call.option("resize")) |value| value.text else null,
                    call.option("watch") != null,
                    call.option("drive") != null,
                    writer,
                ) catch |err| {
                    const message = switch (err) {
                        error.InvalidRouteName => "invalid Hopward route name",
                        error.RouteUnknown => "Hopward does not know that route",
                        error.RouteNotReady => "Hopward route is not ready",
                        error.InvalidHopwardReply => "no valid endpoint reply from Hopward; check resident version",
                        error.InvalidPort => "port must be 1 through 65535",
                        error.InvalidAddress => "use a numeric IPv4 address",
                        error.InvalidSocketPath => "use an absolute Unix socket pathname",
                        error.SocketDirectoryNotPrivate => "the socket directory must be private and owned by this account",
                        error.SocketPeerNotOwner => "the socket peer is not running as this account",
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
                        error.InvalidPort, error.InvalidAddress, error.InvalidInputSize, error.InvalidTerminalSize, error.InvalidRouteName, error.InvalidSocketPath => 2,
                        else => 1,
                    };
                },
                .serve => {
                    const config = call.option("config").?.text;
                    return Foreground.serve(init, config, call.forwarded, writer) catch |err| {
                        const message = switch (err) {
                            error.AbsoluteProgramRequired => "provide an absolute program path after --",
                            error.ExternalBindRequiresPeerAuthentication => "non-loopback listening requires peer authentication",
                            error.InvalidSocketPath => "use an absolute Unix socket pathname",
                            error.SocketDirectoryNotPrivate => "the socket directory must be private and owned by this account",
                            error.SocketPathOccupied => "socket pathname already exists; refusing to replace it",
                            else => @errorName(err),
                        };
                        try reportError(init, "serve", message);
                        return switch (err) {
                            error.AbsoluteProgramRequired, error.ExternalBindRequiresPeerAuthentication, error.InvalidSocketPath => 2,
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
