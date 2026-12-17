//! Linux host command grammar and attachment dispatch.
const std = @import("std");
const cli = @import("cli");
const build_options = @import("build_options");
const Attach = @import("Attach.zig");
const Config = @import("Config.zig");
const Client = @import("session_client");
const Socket = Client.Socket;

const Action = enum { attach, ls, session_ls, session_new, session_rename, session_remove, terminal_ls, terminal_new, terminal_rename, terminal_remove, stop, completion };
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

const server_argument: cli.Argument = .{ .name = "SERVER", .min = 0, .description = "Named server from Lua; omit for the local server" };
const server_options = [_]cli.Option{
    .{ .name = "config", .kind = .text, .description = "Override the client Lua config for a named server" },
    .{ .name = "ssh-config", .kind = .text, .description = "Optional absolute OpenSSH config file for an SSH server" },
};

const session_name: cli.Argument = .{ .name = "NAME", .description = "Session name" };
const terminal_id: cli.Argument = .{ .name = "ID", .description = "Numeric terminal ID from ls" };
const terminal_commands = [_]G.Command{
    .{ .name = "ls", .description = "List terminals in a session", .action = .terminal_ls, .delimiter = .forbidden, .help_standalone = true, .arguments = &.{session_name} },
    .{ .name = "new", .description = "Start another terminal in a session", .action = .terminal_new, .delimiter = .forbidden, .help_standalone = true, .arguments = &.{session_name} },
    .{ .name = "rename", .description = "Set the shared caption; pass an empty string to clear it", .action = .terminal_rename, .delimiter = .forbidden, .help_standalone = true, .arguments = &.{ session_name, terminal_id, .{ .name = "LABEL", .description = "Shared terminal caption" } } },
    .{ .name = "rm", .description = "Close a terminal and its child", .action = .terminal_remove, .delimiter = .forbidden, .help_standalone = true, .arguments = &.{ session_name, terminal_id } },
};

const session_commands = [_]G.Command{
    .{ .name = "terminal", .description = "Manage terminals inside a session", .children = &terminal_commands },
    .{ .name = "ls", .description = "List session names on the local server", .action = .session_ls, .delimiter = .forbidden, .help_standalone = true },
    .{ .name = "new", .description = "Create an empty session", .action = .session_new, .delimiter = .forbidden, .help_standalone = true, .arguments = &.{session_name} },
    .{ .name = "rename", .description = "Rename a session without moving its terminals", .action = .session_rename, .delimiter = .forbidden, .help_standalone = true, .arguments = &.{ session_name, .{ .name = "NEW_NAME", .description = "Replacement session name" } } },
    .{ .name = "rm", .description = "Remove an empty session", .action = .session_remove, .delimiter = .forbidden, .help_standalone = true, .arguments = &.{session_name} },
};

const host_commands = [_]G.Command{ .{
    .name = "attach",
    .description = "Attach to the local server or a named server in Lua",
    .action = .attach,
    .help_standalone = true,
    .delimiter = .forbidden,
    .options = &(server_options ++ [_]cli.Option{
        .{ .name = "terminal", .kind = .text, .value_name = "ID", .description = "Select a terminal by its numeric ID from ls" },
        .{ .name = "input", .kind = .text, .value_syntax = .literal, .description = "Queue one literal input chunk; no newline is added" },
        .{ .name = "resize", .kind = .text, .value_name = "ROWSxCOLS", .description = "Resize the current terminal (rows first)" },
        .{ .name = "watch", .description = "Stay attached for read-only updates" },
        .{ .name = "drive", .description = "Stay attached and forward standard input" },
    }),
    .relations = attach_relations,
    .arguments = &.{server_argument},
    .examples = &.{ "howl-session attach --drive", "howl-session attach office --terminal 1" },
}, .{
    .name = "ls",
    .description = "List sessions and terminal captions on the selected server",
    .action = .ls,
    .delimiter = .forbidden,
    .help_standalone = true,
    .arguments = &.{server_argument},
    .options = &server_options,
}, .{
    .name = "session",
    .description = "Manage sessions on the local server",
    .children = &session_commands,
}, .{
    .name = "stop",
    .description = "Request shutdown of the local foreground server",
    .action = .stop,
    .delimiter = .forbidden,
    .help_standalone = true,
    .arguments = &.{.{ .name = "NAME", .min = 0, .description = "Named local development socket; omit for the default server" }},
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
                .attach, .ls, .session_ls, .terminal_ls => {
                    runOnServer(init, call, writer) catch |err| {
                        const message = switch (err) {
                            error.RuntimeDirectoryRequired => "XDG_RUNTIME_DIR must name your private runtime directory",
                            error.SessionMissing => "session not found; run session ls",
                            error.InvalidSessionName => "expected a valid session name",
                            error.UnknownServer => "unknown server in client Lua config",
                            error.InvalidServerConfig => "invalid server URI or Lua client config",
                            error.ServerConfigMissing => "client Lua config not found",
                            error.ServerConfigRequired => "set HOME or XDG_CONFIG_HOME, or pass --config",
                            error.ServerNameRequired => "--config requires a server name",
                            error.SshServerRequired => "--ssh-config requires an SSH server",
                            error.LocalServerUnavailable => "local private server is not available",
                            error.ConnectFailed => if (call.argument(0) == null) "local private server is not available" else "could not connect to the selected server",
                            error.InvalidSocketPath => "use an absolute Unix socket pathname",
                            error.SocketDirectoryNotPrivate => "the socket directory must be private and owned by this account",
                            error.SocketPeerNotOwner => "the socket peer is not running as this account",
                            error.AttachTimedOut => "server did not complete the attach handshake in time",
                            error.InvalidTerminalId => "--terminal requires a nonzero decimal ID from ls",
                            error.TerminalMissing => "terminal ID not found on the selected server; run ls again",
                            error.InvalidInputSize => "input must be 1 through 4096 bytes",
                            error.ControlOutcomeUnknown => "control acknowledgment missing; verify state before retrying",
                            error.TerminalBusy => "terminal busy; no change accepted",
                            error.ChildClosed => "child closed; no change accepted",
                            error.InvalidTerminalSize => "resize requires valid ROWSxCOLS within the server grid budget",
                            error.ControlFailed => "server could not apply the request",
                            error.TtyNotForeground => "drive requires the foreground terminal",
                            error.TtySizeReadFailed => "could not read the local terminal size",
                            error.TtyModeFailed => "could not set or restore local terminal mode",
                            error.DriveInterrupted => "drive interrupted; the remote terminal stays open",
                            error.ScreenRestoreFailed => "could not restore the local display",
                            error.DisplayStalled => "display stopped draining the final view",
                            else => @errorName(err),
                        };
                        try reportError(init, switch (call.action) {
                            .session_ls => "session ls",
                            .terminal_ls => "session terminal ls",
                            else => @tagName(call.action),
                        }, message);
                        return switch (err) {
                            error.InvalidSessionName, error.InvalidTerminalId, error.InvalidInputSize, error.InvalidTerminalSize, error.InvalidSocketPath, error.ServerNameRequired, error.SshServerRequired => 2,
                            else => 1,
                        };
                    };
                },
                .session_new, .session_rename, .session_remove, .terminal_new, .terminal_rename, .terminal_remove => {
                    const action = switch (call.action) {
                        .session_new => "session new",
                        .session_rename => "session rename",
                        .session_remove => "session rm",
                        .terminal_new => "session terminal new",
                        .terminal_rename => "session terminal rename",
                        .terminal_remove => "session terminal rm",
                        else => return 2,
                    };
                    const id = changeLocal(init, call) catch |err| {
                        try reportError(init, action, switch (err) {
                            error.RuntimeDirectoryRequired => "XDG_RUNTIME_DIR must name your private runtime directory",
                            error.LocalServerUnavailable, error.ConnectFailed => "local private server is not available",
                            error.InvalidChange => "invalid session name or terminal caption",
                            error.InvalidTerminalId => "expected a nonzero decimal terminal ID from ls",
                            error.SessionMissing => "session not found; run session ls",
                            error.SessionOccupied => "session name already exists",
                            error.SessionNotEmpty => "session still has terminals; close them first",
                            error.SessionLimit => "server is at its session limit",
                            error.TerminalMissing => "terminal ID not found in that session",
                            error.TerminalLimit => "session is at its terminal limit; no terminal created",
                            error.TerminalStartFailed => "server could not start its configured command; no terminal created",
                            error.ChangeOutcomeUnknown => "acknowledgment missing; check ls before retrying",
                            error.ChangeFailed => "server could not apply the change",
                            else => @errorName(err),
                        });
                        return switch (err) {
                            error.InvalidChange, error.InvalidTerminalId => 2,
                            else => 1,
                        };
                    };
                    switch (call.action) {
                        .terminal_new, .terminal_rename, .terminal_remove => try writer.print("{d}\n", .{id}),
                        .session_rename => try writer.print("{s}\n", .{call.argument(1).?.text}),
                        else => try writer.print("{s}\n", .{call.argument(0).?.text}),
                    }
                },
                .stop => {
                    const name = if (call.argument(0)) |value| value.text else null;
                    stopSession(init, name, writer) catch |err| {
                        try reportError(init, "stop", switch (err) {
                            error.InvalidSessionName => "invalid local session name",
                            error.RuntimeDirectoryRequired => "XDG_RUNTIME_DIR must name your private runtime directory",
                            error.StopOutcomeUnknown => "shutdown acknowledgment missing; check ls before retrying",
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

fn runOnServer(init: std.process.Init, call: G.Invocation, out: *std.Io.Writer) !void {
    const mode: Attach.Mode = if (call.action == .terminal_ls) mode: {
        const name = call.argument(0).?.text;
        if (name.len == 0) return error.InvalidSessionName;
        break :mode .{ .inventory = .{ .terminals = name } };
    } else if (call.action == .ls or call.action == .session_ls)
        .{ .inventory = if (call.action == .ls) .all else .sessions }
    else if (call.option("resize")) |value| blk: {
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

    const server = if (call.action != .terminal_ls and call.argument(0) != null) call.argument(0).?.text else null;
    const config = if (call.option("config")) |value| value.text else null;
    const ssh_config = if (call.option("ssh-config")) |value| value.text else null;
    const terminal = if (call.option("terminal")) |value| try parseTerminalId(value.text) else null;
    return Attach.attach(init, try Config.select(init, server, config), ssh_config, mode, terminal, out);
}

fn localPath(init: std.process.Init) !Socket.Path {
    return Socket.localServerPath(init.environ_map.get("XDG_RUNTIME_DIR"), false) catch |err| switch (err) {
        error.FileNotFound => return error.LocalServerUnavailable,
        else => return err,
    };
}

fn parseTerminalId(text: []const u8) !u64 {
    if (text.len == 0) return error.InvalidTerminalId;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidTerminalId;
    const id = std.fmt.parseUnsigned(u64, text, 10) catch return error.InvalidTerminalId;
    if (id == 0) return error.InvalidTerminalId;
    return id;
}

fn changeLocal(init: std.process.Init, call: G.Invocation) !u64 {
    const request: Client.Protocol.Change = .{
        .kind = switch (call.action) {
            .session_new => .session_new,
            .session_rename => .session_rename,
            .session_remove => .session_remove,
            .terminal_new => .terminal_new,
            .terminal_rename => .terminal_rename,
            .terminal_remove => .terminal_remove,
            else => return error.InvalidChange,
        },
        .session = call.argument(0).?.text,
        .terminal = switch (call.action) {
            .terminal_rename, .terminal_remove => try parseTerminalId(call.argument(1).?.text),
            else => 0,
        },
        .value = switch (call.action) {
            .session_rename => call.argument(1).?.text,
            .terminal_rename => call.argument(2).?.text,
            else => "",
        },
    };
    const result = try Client.change(try localPath(init), request, try Socket.Deadline.start(3000));
    return switch (result.status) {
        .ok => if (request.kind == .terminal_new) result.created else request.terminal,
        .invalid => error.InvalidChange,
        .session_missing => error.SessionMissing,
        .session_occupied => error.SessionOccupied,
        .session_not_empty => error.SessionNotEmpty,
        .session_limit => error.SessionLimit,
        .terminal_missing => error.TerminalMissing,
        .terminal_limit => error.TerminalLimit,
        .terminal_start_failed => error.TerminalStartFailed,
        .failed => error.ChangeFailed,
    };
}

fn stopSession(init: std.process.Init, name: ?[]const u8, out: *std.Io.Writer) !void {
    const runtime = init.environ_map.get("XDG_RUNTIME_DIR");
    const path = if (name) |value| try Socket.localSessionPath(runtime, value) else try Socket.localServerPath(runtime, false);
    try Client.manage(path, true, try Socket.Deadline.start(3000));
    try out.print("{s}: stop accepted\n", .{name orelse "local server"});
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
    std.testing.refAllDecls(@import("Config.zig"));
    std.testing.refAllDecls(@import("Drive.zig"));
}
