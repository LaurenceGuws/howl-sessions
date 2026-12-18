//! Opens the Sessions picker or attaches directly to a local terminal.
const std = @import("std");
const cli = @import("cli");
const Client = @import("session_client");
const Socket = Client.Socket;
const ServerTarget = @import("server_target");
const Workspace = @import("Workspace.zig");
const Attachment = @import("Attachment.zig");
const build_options = @import("build_options");
const G = cli.Grammar(enum { open });

const command: G.Command = .{
    .name = "hs-tui",
    .description = "Choose and drive a terminal on a Howl Sessions server",
    .action = .open,
    .delimiter = .forbidden,
    .examples = &.{ "hs-tui", "hs-tui -s work -t 1", "In a terminal: PgUp/PgDn to browse history; Esc to return" },
    .options = &.{
        .{ .name = "config", .kind = .text, .value_name = "PATH", .description = "Read a different Lua server catalog" },
        .{ .name = "ssh-config", .kind = .text, .value_name = "PATH", .description = "Use an absolute OpenSSH config path for named SSH servers" },
        .{ .name = "session", .short = 's', .kind = .text, .value_name = "NAME", .description = "Choose a named session without the picker; requires -t" },
        .{ .name = "terminal", .short = 't', .kind = .unsigned, .value_name = "ID", .description = "Stable terminal ID in that session; requires -s" },
    },
};

const Choice = struct { session: Socket.SessionName, terminal: u64 };

/// Handles the small host grammar before opening the controlling terminal.
pub fn main(init: std.process.Init) !u8 {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    if (!args.skip()) return 2;
    var tokens: [12][]const u8 = undefined;
    var count: usize = 0;
    while (args.next()) |arg| {
        if (count == tokens.len) {
            try printDiagnostic(init, "too many arguments");
            return 2;
        }
        tokens[count] = arg;
        count += 1;
    }
    var bindings: [12]cli.Binding = undefined;
    switch (G.parse(&command, tokens[0..count], &bindings, .{ .tokens = 12, .bytes = 4096 })) {
        .help => |scope| {
            const file = std.Io.File.stdout();
            var buffer: [1024]u8 = undefined;
            var writer = file.writer(init.io, &buffer);
            try G.writeHelp(scope, &writer.interface, try cli.fileStyle(file, init.io, init.environ_map));
            try writer.interface.flush();
        },
        .version => {
            var buffer: [128]u8 = undefined;
            var writer = std.Io.File.stdout().writer(init.io, &buffer);
            try writer.interface.print("hs-tui {s}\n", .{build_options.version});
            try writer.interface.flush();
        },
        .failure => |failure| {
            const file = std.Io.File.stderr();
            var buffer: [1024]u8 = undefined;
            var writer = file.writer(init.io, &buffer);
            try G.writeDiagnostic(failure, &writer.interface, try cli.fileStyle(file, init.io, init.environ_map));
            try writer.interface.flush();
            return 2;
        },
        .invoke => |call| {
            const session = call.option("session");
            const terminal = call.option("terminal");
            if ((session == null) != (terminal == null) or (terminal != null and terminal.?.unsigned == 0)) {
                try printDiagnostic(init, "use -s NAME and a nonzero -t ID together, or omit both for the picker");
                return 2;
            }
            if (session != null and (call.option("config") != null or call.option("ssh-config") != null)) {
                try printDiagnostic(init, "config options select named servers in the picker; -s and -t attach directly to the default local server");
                return 2;
            }
            const direct: ?Choice = if (session) |name| .{
                .session = Socket.SessionName.parse(name.text) catch {
                    try printDiagnostic(init, "invalid session name");
                    return 2;
                },
                .terminal = terminal.?.unsigned,
            } else null;
            openWorkspace(init, direct, if (call.option("config")) |v| v.text else null, if (call.option("ssh-config")) |v| v.text else null) catch |err| {
                try printDiagnostic(init, switch (err) {
                    error.TtyRequired, error.TtyNotForeground => "this host requires a foreground controlling terminal",
                    error.LocalServerUnavailable, error.ConnectFailed => "local private server is not available; start howl-session-server first",
                    error.RuntimeDirectoryRequired => "XDG_RUNTIME_DIR must name your private runtime directory",
                    error.DriveInterrupted => return 130,
                    else => Attachment.failureMessage(err),
                });
                return 1;
            };
        },
    }
    return 0;
}

fn printDiagnostic(init: std.process.Init, message: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.File.stderr().writer(init.io, &buffer);
    try writer.interface.print("hs-tui: {s}\n", .{message});
    try writer.interface.flush();
}

fn openWorkspace(init: std.process.Init, direct: ?Choice, config: ?[]const u8, ssh_config: ?[]const u8) !void {
    const term = init.environ_map.get("TERM") orelse return error.TtyRequired;
    if (term.len == 0 or std.mem.eql(u8, term, "dumb")) return error.TtyRequired;
    const tty = std.posix.openat(std.Io.Dir.cwd().handle, "/dev/tty", .{
        .ACCMODE = .RDWR,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0) catch return error.TtyRequired;
    defer Socket.close(tty);
    try Attachment.requireForeground(tty);

    if (direct) |choice| {
        const deadline = try Socket.Deadline.start(3000);
        var connection = try ServerTarget.Connection.open(init, try ServerTarget.localAddress(init), null, deadline);
        defer connection.close(init.io);
        return Attachment.run(init.gpa, connection.fd(), choice.session.slice(), choice.terminal);
    }
    return Workspace.run(init, tty, config, ssh_config);
}

test {
    std.testing.refAllDecls(Attachment);
}
