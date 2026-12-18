//! Foreground TUI for the private local Sessions server.
const std = @import("std");
const cli = @import("cli");
const Client = @import("session_client");
const Socket = Client.Socket;
const Inventory = Client.Protocol.Inventory;
const Attachment = @import("Attachment.zig");
const build_options = @import("build_options");
const G = cli.Grammar(enum { open });

const command: G.Command = .{
    .name = "hs-tui",
    .description = "Choose and drive a terminal on the local Howl Sessions server",
    .action = .open,
    .delimiter = .forbidden,
    .examples = &.{ "hs-tui", "hs-tui -s work -t 1", "In a terminal: PgUp/PgDn to browse history; Esc to return" },
    .options = &.{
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
            const direct: ?Choice = if (session) |name| .{
                .session = Socket.SessionName.parse(name.text) catch {
                    try printDiagnostic(init, "invalid session name");
                    return 2;
                },
                .terminal = terminal.?.unsigned,
            } else null;
            attachFromTty(init, direct) catch |err| {
                try printDiagnostic(init, switch (err) {
                    error.TtyRequired, error.TtyNotForeground => "this host requires a foreground controlling terminal",
                    error.LocalViewportTooLarge => std.fmt.comptimePrint("viewport exceeds {d} cells or {d} rows/columns; shrink the local terminal and reattach", .{ Client.Protocol.max_cells, Client.Protocol.max_axis }),
                    error.LocalServerUnavailable, error.ConnectFailed => "local private server is not available; start howl-session-server first",
                    error.RuntimeDirectoryRequired => "XDG_RUNTIME_DIR must name your private runtime directory",
                    error.TerminalMissing => "that terminal no longer exists; open the picker again",
                    error.PasteDisabled => "paste not sent: the application has not enabled bracketed paste",
                    error.PasteTooLarge => std.fmt.comptimePrint("paste not sent: text exceeds {d} bytes", .{Client.Protocol.Paste.max_bytes}),
                    error.InvalidPaste => "paste not sent: expected UTF-8 text without control keys",
                    error.IncompletePaste => "paste not sent: incomplete bracketed paste",
                    error.HistoryUnavailable => "history is only available on a private Unix attachment",
                    error.HistoryTimedOut => "history view did not arrive in time; the terminal may still be running",
                    error.ControlOutcomeUnknown => "input or resize receipt missing; inspect the terminal before retrying",
                    error.DriveInterrupted => return 130,
                    else => @errorName(err),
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

fn attachFromTty(init: std.process.Init, direct: ?Choice) !void {
    const term = init.environ_map.get("TERM") orelse return error.TtyRequired;
    if (term.len == 0 or std.mem.eql(u8, term, "dumb")) return error.TtyRequired;
    const tty = std.posix.openat(std.Io.Dir.cwd().handle, "/dev/tty", .{
        .ACCMODE = .RDWR,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0) catch return error.TtyRequired;
    defer Socket.close(tty);
    try Attachment.requireForeground(tty);
    const path = Socket.localServerPath(init.environ_map.get("XDG_RUNTIME_DIR"), false) catch |err| switch (err) {
        error.FileNotFound => return error.LocalServerUnavailable,
        else => return err,
    };
    const choice = direct orelse (try pickTerminal(init, tty, path) orelse return);
    const fd = try Client.connect(.{ .unix = path }, try Socket.Deadline.start(3000));
    defer Socket.close(fd);
    try Attachment.run(init.gpa, fd, choice.session.slice(), choice.terminal);
}

fn pickTerminal(init: std.process.Init, tty: std.os.linux.fd_t, path: Socket.Path) !?Choice {
    const deadline = try Socket.Deadline.start(3000);
    const body = fetch: {
        const fd = try Client.connect(.{ .unix = path }, deadline);
        defer Socket.close(fd);
        break :fetch try Client.readInventory(init.gpa, fd, deadline);
    };
    defer init.gpa.free(body);
    const catalog = try Inventory.decode(body);
    const file: std.Io.File = .{ .handle = tty, .flags = .{ .nonblocking = false } };
    var buffer: [1024]u8 = undefined;
    var writer = file.writer(init.io, &buffer);
    const out = &writer.interface;
    var choices: [Inventory.max_sessions * Inventory.max_terminals]Choice = undefined;
    var count: usize = 0;
    for (catalog.sessions()) |*session| {
        const name = try Socket.SessionName.parse(session.name);
        for (session.terminals(), 1..) |item, position| {
            choices[count] = .{ .session = name, .terminal = item.id };
            count += 1;
            if (item.caption.len != 0)
                try out.print("{d}. {s}/{d}  {s}\n", .{ count, session.name, item.id, item.caption })
            else
                try out.print("{d}. {s}/{d}  term{d}\n", .{ count, session.name, item.id, position });
        }
    }
    if (count == 0) {
        try out.writeAll("No terminals. Create one with hs new NAME and hs term new -s NAME.\n");
        try out.flush();
        return null;
    }
    while (true) {
        try out.writeAll("Choose a terminal number (q to quit) > ");
        try out.flush();
        var input: [128]u8 = undefined;
        var read = try file.readStreaming(init.io, &.{&input});
        if (read == 0) return null;
        const ended = input[read - 1] == '\n';
        while (!ended and input[read - 1] != '\n') {
            read = try file.readStreaming(init.io, &.{&input});
            if (read == 0) return null;
        }
        if (!ended) continue;
        const line = std.mem.trim(u8, input[0..read], " \t\r\n");
        if (line.len == 0 or std.mem.eql(u8, line, "q")) return null;
        const index = std.fmt.parseUnsigned(usize, line, 10) catch continue;
        if (index != 0 and index <= count) return choices[index - 1];
    }
}

test {
    std.testing.refAllDecls(Attachment);
}
