//! Linux host command grammar and attachment dispatch.
const std = @import("std");
const cli = @import("cli");
const build_options = @import("build_options");
const Connect = @import("Connect.zig");
const ServerTarget = @import("server_target");
const Client = @import("session_client");
const Socket = Client.Socket;

const Action = enum { show, scrollback_get, send, resize, input_run, input_status, input_cancel, session_ls, terminal_ls, session_new, session_rename, session_remove, terminal_new, terminal_rename, terminal_remove, stop, completion };
const Shell = enum { bash, fish, zsh, nu, pwsh };
const G = cli.Grammar(Action);
const limits: cli.Limits = .{ .tokens = 64, .bytes = 16 * 1024 };

const server_options = [_]cli.Option{
    .{ .name = "server", .kind = .text, .description = "Named server from Lua; omit for the local server" },
    .{ .name = "config", .kind = .text, .description = "Override the client Lua config for a named server" },
    .{ .name = "ssh-config", .kind = .text, .description = "Optional absolute OpenSSH config file for an SSH server" },
};

const session_selector: cli.Option = .{ .name = "session", .short = 's', .kind = .text, .value_name = "NAME", .required = true, .description = "Session name on the selected server" };
const terminal_selector: cli.Option = .{ .name = "terminal", .short = 't', .kind = .text, .value_name = "ID", .required = true, .description = "Terminal ID inside that session" };
const plan_options = [_]cli.Option{ session_selector, terminal_selector };
const terminal_options = server_options ++ plan_options;
const plan_incarnation: cli.Option = .{ .name = "incarnation", .kind = .unsigned, .description = "Expected incarnation from input status" };
const plan_commands = [_]G.Command{
    .{ .name = "run", .description = "Submit one bounded JSON plan from standard input", .action = .input_run, .delimiter = .forbidden, .help_standalone = true, .options = &(plan_options ++ [_]cli.Option{plan_incarnation}) },
    .{ .name = "status", .description = "Print active state and last receipt as JSON", .action = .input_status, .delimiter = .forbidden, .help_standalone = true, .options = &plan_options },
    .{ .name = "cancel", .description = "Cancel an exact plan and release its held keys", .action = .input_cancel, .delimiter = .forbidden, .help_standalone = true, .options = &(plan_options ++ [_]cli.Option{
        .{ .name = "incarnation", .kind = .unsigned, .required = true, .description = "Terminal incarnation from input status" },
        .{ .name = "id", .kind = .unsigned, .required = true, .description = "Active plan ID from input status" },
    }) },
};

const session_name: cli.Argument = .{ .name = "NAME", .description = "Session name" };
const session_list: G.Command = .{
    .name = "ls",
    .description = "List sessions on the selected server",
    .action = .session_ls,
    .delimiter = .forbidden,
    .help_standalone = true,
    .options = &server_options,
};
const session_mutations = [_]G.Command{ .{
    .name = "new",
    .description = "Create an empty session on the local server",
    .action = .session_new,
    .delimiter = .forbidden,
    .help_standalone = true,
    .arguments = &.{session_name},
}, .{
    .name = "rename",
    .description = "Rename a local session without moving its terminals",
    .action = .session_rename,
    .delimiter = .forbidden,
    .help_standalone = true,
    .arguments = &.{ session_name, .{ .name = "NEW_NAME", .description = "Replacement session name" } },
}, .{
    .name = "rm",
    .description = "Remove an empty local session",
    .action = .session_remove,
    .delimiter = .forbidden,
    .help_standalone = true,
    .arguments = &.{session_name},
} };
const session_commands = [_]G.Command{session_list} ++ session_mutations;

const terminal_commands = [_]G.Command{
    .{ .name = "ls", .description = "List terminals in one session", .action = .terminal_ls, .delimiter = .forbidden, .help_standalone = true, .options = &(server_options ++ [_]cli.Option{session_selector}) },
    .{ .name = "new", .description = "Start another terminal in a session", .action = .terminal_new, .delimiter = .forbidden, .help_standalone = true, .options = &.{session_selector} },
    .{ .name = "rename", .description = "Set a shared caption; pass an empty string to clear it", .action = .terminal_rename, .delimiter = .forbidden, .help_standalone = true, .options = &plan_options, .arguments = &.{.{ .name = "LABEL", .description = "Shared terminal caption" }} },
    .{ .name = "rm", .description = "Close a terminal and its child", .action = .terminal_remove, .delimiter = .forbidden, .help_standalone = true, .options = &plan_options },
};

const scrollback_commands = [_]G.Command{.{
    .name = "get",
    .description = "Print recently scrolled-off rows as text",
    .action = .scrollback_get,
    .delimiter = .forbidden,
    .help_standalone = true,
    .options = &(terminal_options ++ [_]cli.Option{
        .{ .name = "lines", .kind = .unsigned, .description = "Maximum rows (default 100, max 256)" },
    }),
}};

const host_commands = [_]G.Command{ session_list, .{
    .name = "session",
    .description = "List, create, rename or remove sessions",
    .children = &session_commands,
}, .{
    .name = "term",
    .description = "Manage terminals inside a session",
    .children = &terminal_commands,
}, .{
    .name = "show",
    .description = "Print the terminal's current visible screen once",
    .action = .show,
    .help_standalone = true,
    .delimiter = .forbidden,
    .options = &terminal_options,
}, .{
    .name = "scrollback",
    .description = "Read retained terminal output",
    .children = &scrollback_commands,
}, .{
    .name = "send",
    .description = "Send one literal input chunk and print its receipt",
    .action = .send,
    .help_standalone = true,
    .delimiter = .forbidden,
    .options = &(terminal_options ++ [_]cli.Option{
        .{ .name = "input", .kind = .text, .required = true, .value_syntax = .literal, .description = "Bytes to send; no newline is added" },
    }),
}, .{
    .name = "resize",
    .description = "Resize one terminal and print its receipt",
    .action = .resize,
    .help_standalone = true,
    .delimiter = .forbidden,
    .options = &(terminal_options ++ [_]cli.Option{
        .{ .name = "size", .kind = .text, .value_name = "ROWSxCOLS", .required = true, .description = "Rows first, then columns" },
    }),
}, .{
    .name = "input",
    .description = "Run, observe or cancel a local terminal input plan",
    .children = &plan_commands,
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
} } ++ session_mutations;

const root: G.Command = .{
    .name = "hs",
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
                .show, .scrollback_get, .send, .resize, .session_ls, .terminal_ls => {
                    runOnServer(init, call, writer) catch |err| {
                        const message = switch (err) {
                            error.RuntimeDirectoryRequired => "XDG_RUNTIME_DIR must name your private runtime directory",
                            error.SessionMissing => "session not found; run hs ls",
                            error.InvalidSessionName => "expected a valid session name",
                            error.UnknownServer => "unknown server in client Lua config",
                            error.InvalidServerConfig => "invalid server URI or Lua client config",
                            error.ServerConfigMissing => "client Lua config not found",
                            error.ServerConfigRequired => "set HOME or XDG_CONFIG_HOME, or pass --config",
                            error.ServerNameRequired => "--config requires a server name",
                            error.SshServerRequired => "--ssh-config requires an SSH server",
                            error.LocalServerUnavailable => "local private server is not available",
                            error.ConnectFailed => if (selectedServer(call) == null) "local private server is not available" else "could not connect to the selected server",
                            error.InvalidSocketPath => "use an absolute Unix socket pathname",
                            error.SocketDirectoryNotPrivate => "the socket directory must be private and owned by this account",
                            error.SocketPeerNotOwner => "the socket peer is not running as this account",
                            error.AttachTimedOut => "server did not complete the attach handshake in time",
                            error.InvalidScrollbackLines => "--lines must be between 1 and 256",
                            error.ScrollbackAlternateScreen => "primary scrollback is unavailable while the alternate screen is active",
                            error.ScrollbackUnixRequired => "scrollback requires an account-private Unix server",
                            error.ScrollbackTooLarge => "scrollback exceeds 64 KiB; request fewer rows with --lines",
                            error.InvalidTerminalId => "--terminal requires a nonzero decimal ID from ls",
                            error.TerminalMissing => "terminal not found in the selected session; run hs term ls -s NAME",
                            error.InvalidInputSize => "input must be 1 through 4096 bytes",
                            error.ControlOutcomeUnknown => "control acknowledgment missing; verify state before retrying",
                            error.TerminalBusy => "terminal busy; no change accepted",
                            error.ChildClosed => "child closed; no change accepted",
                            error.InvalidTerminalSize => "resize requires valid ROWSxCOLS within the server grid budget",
                            error.ControlFailed => "server could not apply the request",
                            else => @errorName(err),
                        };
                        try reportError(init, switch (call.action) {
                            .scrollback_get => "scrollback get",
                            .session_ls => "ls",
                            .terminal_ls => "term ls",
                            else => @tagName(call.action),
                        }, message);
                        return switch (err) {
                            error.InvalidSessionName, error.InvalidTerminalId, error.InvalidInputSize, error.InvalidTerminalSize, error.InvalidScrollbackLines, error.InvalidSocketPath, error.ServerNameRequired, error.SshServerRequired => 2,
                            else => 1,
                        };
                    };
                },
                .session_new, .session_rename, .session_remove, .terminal_new, .terminal_rename, .terminal_remove => {
                    const action = switch (call.action) {
                        .session_new => "new",
                        .session_rename => "rename",
                        .session_remove => "rm",
                        .terminal_new => "term new",
                        .terminal_rename => "term rename",
                        .terminal_remove => "term rm",
                        else => return 2,
                    };
                    const id = changeLocal(init, call) catch |err| {
                        try reportError(init, action, switch (err) {
                            error.RuntimeDirectoryRequired => "XDG_RUNTIME_DIR must name your private runtime directory",
                            error.LocalServerUnavailable, error.ConnectFailed => "local private server is not available",
                            error.InvalidChange => "invalid session name or terminal caption",
                            error.InvalidTerminalId => "expected a nonzero decimal terminal ID from hs term ls",
                            error.SessionMissing => "session not found; run hs ls",
                            error.SessionOccupied => "session name already exists",
                            error.SessionNotEmpty => "session still has terminals; close them first",
                            error.SessionLimit => "server is at its session limit",
                            error.TerminalMissing => "terminal ID not found in that session",
                            error.TerminalLimit => "session is at its terminal limit; no terminal created",
                            error.TerminalStartFailed => "server could not start its configured command; no terminal created",
                            error.ChangeOutcomeUnknown => switch (call.action) {
                                .terminal_new, .terminal_rename, .terminal_remove => "acknowledgment missing; check hs term ls before retrying",
                                else => "acknowledgment missing; check hs session ls before retrying",
                            },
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
                .input_run, .input_status, .input_cancel => {
                    runInputPlan(init, call, writer) catch |err| {
                        try reportError(init, "input", switch (err) {
                            error.InvalidPlan => "expected a bounded JSON array of input steps",
                            error.InvalidTerminalId => "expected a nonzero decimal terminal ID from hs term ls",
                            error.InputPlanRefused => "server refused the request; see the JSON result",
                            error.InputPlanOutcomeUnknown => "receipt missing; query input status before retrying",
                            error.LocalServerUnavailable, error.ConnectFailed => "local private server is not available",
                            else => @errorName(err),
                        });
                        return if (err == error.InvalidPlan or err == error.InvalidTerminalId) 2 else 1;
                    };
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

fn selectedServer(call: G.Invocation) ?[]const u8 {
    return if (call.option("server")) |value| value.text else null;
}

fn runOnServer(init: std.process.Init, call: G.Invocation, out: *std.Io.Writer) !void {
    const mode: Connect.Mode = switch (call.action) {
        .session_ls => .{ .inventory = .sessions },
        .terminal_ls => .{ .inventory = .{ .terminals = call.option("session").?.text } },
        .scrollback_get => scrollback: {
            const session = call.option("session").?.text;
            const name = try Socket.SessionName.parse(session);
            const terminal = try parseTerminalId(call.option("terminal").?.text);
            const lines = if (call.option("lines")) |value| value.unsigned else Client.Protocol.Scrollback.default_lines;
            if (lines == 0 or lines > Client.Protocol.Scrollback.max_lines) return error.InvalidScrollbackLines;
            break :scrollback .{ .scrollback = .{ .session = session[0..name.len], .terminal = terminal, .lines = @intCast(lines) } };
        },
        .show, .send, .resize => once: {
            const session = call.option("session").?.text;
            const name = try Socket.SessionName.parse(session);
            const terminal = try parseTerminalId(call.option("terminal").?.text);
            const action: Client.Action = if (call.option("size")) |value| resize: {
                const x = std.mem.indexOfScalar(u8, value.text, 'x') orelse return error.InvalidTerminalSize;
                const rows = std.fmt.parseUnsigned(u16, value.text[0..x], 10) catch return error.InvalidTerminalSize;
                const cols = std.fmt.parseUnsigned(u16, value.text[x + 1 ..], 10) catch return error.InvalidTerminalSize;
                if (Client.Protocol.gridCellCount(rows, cols)) |_| {} else |_| return error.InvalidTerminalSize;
                break :resize .{ .resize = .{ .rows = rows, .cols = cols } };
            } else if (call.option("input")) |value| .{ .input = value.text } else .observe;
            break :once .{ .once = .{ .session = session[0..name.len], .terminal = terminal, .action = action } };
        },
        else => return error.InvalidChange,
    };
    const config = if (call.option("config")) |value| value.text else null;
    const ssh_config = if (call.option("ssh-config")) |value| value.text else null;
    return Connect.run(init, try ServerTarget.select(init, selectedServer(call), config), ssh_config, mode, out);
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
        .session = if (call.option("session")) |value| value.text else call.argument(0).?.text,
        .terminal = switch (call.action) {
            .terminal_rename, .terminal_remove => try parseTerminalId(call.option("terminal").?.text),
            else => 0,
        },
        .value = switch (call.action) {
            .session_rename => call.argument(1).?.text,
            .terminal_rename => call.argument(0).?.text,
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

fn runInputPlan(init: std.process.Init, call: G.Invocation, out: *std.Io.Writer) !void {
    const Plan = Client.Protocol.InputPlan;
    var request: Plan.Request = .{
        .op = switch (call.action) {
            .input_run => .run,
            .input_status => .status,
            .input_cancel => .cancel,
            else => return error.InvalidPlan,
        },
        .session = call.option("session").?.text,
        .terminal = try parseTerminalId(call.option("terminal").?.text),
        .incarnation = if (call.option("incarnation")) |value| value.unsigned else null,
        .id = if (call.option("id")) |value| value.unsigned else null,
    };
    var parsed: ?std.json.Parsed([]const Plan.Step) = null;
    defer if (parsed) |data| data.deinit();
    if (request.op == .run) {
        const linux = std.os.linux;
        const fd = std.Io.File.stdin().handle;
        var input: [Plan.max_bytes + 1]u8 = undefined;
        var len: usize = 0;
        while (len < input.len) {
            const tail = input[len..];
            const count = linux.read(fd, tail.ptr, tail.len);
            switch (linux.errno(count)) {
                .INTR => continue,
                .SUCCESS => if (count == 0) break,
                else => return error.InputPlanReadFailed,
            }
            len += count;
        }
        if (len > Plan.max_bytes) return error.InvalidPlan;
        parsed = std.json.parseFromSlice([]const Plan.Step, init.gpa, input[0..len], .{ .allocate = .alloc_always }) catch return error.InvalidPlan;
        request.steps = parsed.?.value;
    }
    const reply = try Client.inputPlan(init.gpa, try localPath(init), request, try Socket.Deadline.start(3000));
    try std.json.Stringify.value(reply, .{}, out);
    try out.writeByte('\n');
    if (reply.code != .ok) {
        try out.flush();
        return error.InputPlanRefused;
    }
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
    try stderr.interface.print("hs {s}: {s}\n", .{ action, message });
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
    std.testing.refAllDecls(ServerTarget);
}
