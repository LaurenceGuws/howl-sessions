//! Linux host command grammar and attachment dispatch.
const std = @import("std");
const cli = @import("cli");
const build_options = @import("build_options");
const Attach = @import("Attach.zig");
const Client = @import("session_client");
const Socket = Client.Socket;

const Action = enum { attach, attach_route, attach_socket, attach_session, list, stop, completion };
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

const name_argument: cli.Argument = .{ .name = "NAME", .description = "Local session name" };

const host_commands = [_]G.Command{ .{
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
        .description = "Attach through a caller-owned route loaded from Lua",
        .action = .attach_route,
        .delimiter = .forbidden,
        .help_standalone = true,
        .arguments = &.{.{ .name = "ROUTE", .description = "Named Hopward route" }},
        .options = &.{
            .{ .name = "config", .kind = .text, .description = "Lua route configuration file" },
            .{ .name = "ssh-config", .kind = .text, .description = "Optional absolute OpenSSH config file" },
        },
    }, .{
        .name = "socket",
        .description = "Attach to a same-account Unix socket",
        .action = .attach_socket,
        .delimiter = .forbidden,
        .help_standalone = true,
        .arguments = &.{.{ .name = "PATH", .description = "Absolute Unix socket pathname" }},
    }, .{
        .name = "session",
        .description = "Attach by local session name",
        .action = .attach_session,
        .delimiter = .forbidden,
        .help_standalone = true,
        .arguments = &.{name_argument},
    } },
}, .{
    .name = "list",
    .description = "List private local sessions and their readiness",
    .action = .list,
    .delimiter = .forbidden,
    .help_standalone = true,
}, .{
    .name = "stop",
    .description = "Request shutdown of one private local session",
    .action = .stop,
    .delimiter = .forbidden,
    .help_standalone = true,
    .arguments = &.{name_argument},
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
} };

const root: G.Command = .{
    .name = "howl-session",
    .description = "Howl Sessions",
    .children = &host_commands,
};

/// Dispatches client commands through their shared grammar.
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
                .attach, .attach_route, .attach_socket, .attach_session => {
                    attachFromCli(init, call, writer) catch |err| {
                        const message = switch (err) {
                            error.InvalidSessionName => "invalid local session name",
                            error.RuntimeDirectoryRequired => "XDG_RUNTIME_DIR must name your private runtime directory",
                            error.RouteConfigRequired => "attach route requires --config",
                            error.RouteUnknown => "Hopward does not know that route",
                            error.InvalidRouteConfig => "invalid or unsupported Lua route configuration",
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
                            error.InvalidPort, error.InvalidAddress, error.InvalidInputSize, error.InvalidTerminalSize, error.InvalidSocketPath, error.RouteConfigRequired => 2,
                            else => 1,
                        };
                    };
                },
                .list, .stop => {
                    const outcome = if (call.action == .list)
                        listSessions(init, writer)
                    else
                        stopSession(init, call.argument(0).?.text, writer);
                    outcome catch |err| {
                        try reportError(init, @tagName(call.action), switch (err) {
                            error.InvalidSessionName => "invalid local session name",
                            error.RuntimeDirectoryRequired => "XDG_RUNTIME_DIR must name your private runtime directory",
                            error.StopOutcomeUnknown => "shutdown acknowledgment missing; check list before retrying",
                            else => @errorName(err),
                        });
                        return if (err == error.InvalidSessionName) 2 else 1;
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

/// Lists bounded socket candidates in name order, probing without attaching.
fn attachFromCli(init: std.process.Init, call: G.Invocation, out: *std.Io.Writer) !void {
    const mode: Attach.Mode = if (call.option("resize")) |value| blk: {
        const x = std.mem.indexOfScalar(u8, value.text, 'x') orelse return error.InvalidTerminalSize;
        const rows = std.fmt.parseUnsigned(u16, value.text[0..x], 10) catch return error.InvalidTerminalSize;
        const cols = std.fmt.parseUnsigned(u16, value.text[x + 1 ..], 10) catch return error.InvalidTerminalSize;
        if (rows == 0 or cols == 0) return error.InvalidTerminalSize;
        break :blk .{ .once = .{ .resize = .{ .rows = rows, .cols = cols } } };
    } else if (call.option("input")) |value|
        .{ .once = .{ .input = value.text } }
    else if (call.option("watch") != null)
        .watch
    else if (call.option("drive") != null)
        .drive
    else
        .{ .once = .observe };

    const value = call.argument(0).?.text;
    const address: Attach.Address = switch (call.action) {
        .attach => direct: {
            const port = call.argument(1).?.unsigned;
            if (port == 0 or port > std.math.maxInt(u16)) return error.InvalidPort;
            const ip = std.Io.net.Ip4Address.parse(value, @intCast(port)) catch return error.InvalidAddress;
            break :direct .{ .direct = .{ .tcp = ip } };
        },
        .attach_socket => .{ .direct = .{ .unix = try Socket.Path.parse(value) } },
        .attach_session => .{ .direct = .{ .unix = try Socket.localSessionPath(init.environ_map.get("XDG_RUNTIME_DIR"), value) } },
        .attach_route => .{ .route = .{
            .name = value,
            .config = (call.option("config") orelse return error.RouteConfigRequired).text,
            .ssh_config = if (call.option("ssh-config")) |option| option.text else null,
        } },
        .list, .stop, .completion => return error.InvalidAttachAction,
    };
    return Attach.attach(init, address, mode, out);
}

fn listSessions(init: std.process.Init, out: *std.Io.Writer) !void {
    const directory = Socket.SessionDirectory.open(init.environ_map.get("XDG_RUNTIME_DIR"), false) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer directory.deinit();
    var names: [64]Socket.SessionName = undefined;
    var count: usize = 0;
    var entries = directory.dir.iterate();
    var scanned: usize = 0;
    while (try entries.next(init.io)) |entry| {
        scanned += 1;
        if (scanned > 256) return error.SessionDirectoryLimit;
        if (entry.kind != .unix_domain_socket) continue;
        const name = Socket.SessionName.fromSocket(entry.name) catch continue;
        if (count == names.len) return error.SessionDirectoryLimit;
        names[count] = name;
        count += 1;
    }
    std.mem.sortUnstable(Socket.SessionName, names[0..count], {}, less);
    for (names[0..count]) |name| {
        const socket = try directory.endpoint(name);
        const running = if (Client.manage(socket, false, try Socket.Deadline.start(80))) |_| true else |_| false;
        try out.print("{s}\t{s}\n", .{ name.slice(), if (running) "running" else "unavailable" });
    }
}

/// Requests and acknowledges shutdown without cancelling another attachment.
fn stopSession(init: std.process.Init, value: []const u8, out: *std.Io.Writer) !void {
    const path = try Socket.localSessionPath(init.environ_map.get("XDG_RUNTIME_DIR"), value);
    try Client.manage(path, true, try Socket.Deadline.start(3000));
    try out.print("{s}: stop accepted\n", .{value});
}

fn less(_: void, a: Socket.SessionName, b: Socket.SessionName) bool {
    return std.mem.lessThan(u8, a.slice(), b.slice());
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

test {
    std.testing.refAllDecls(@import("RouteConfig.zig"));
}
