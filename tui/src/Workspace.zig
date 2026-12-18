//! The unattached TUI. The picker owns inventory; a terminal takes over
//! the foreground TTY only while explicitly attached.
const std = @import("std");
const Client = @import("session_client");
const ServerTarget = @import("server_target");
const Attachment = @import("Attachment.zig");
const Socket = Client.Socket;
const Inventory = Client.Protocol.Inventory;
const timeout_ms = 3000;

const Choice = struct { session: []const u8, terminal: u64 };
const Command = union(enum) { quit, blank, invalid, text: []const u8 };

/// Opens with no server connection and may return here after any detach.
pub fn run(init: std.process.Init, tty: std.os.linux.fd_t, config: ?[]const u8, ssh_config: ?[]const u8) !void {
    const file: std.Io.File = .{ .handle = tty, .flags = .{ .nonblocking = false } };
    var buffer: [1024]u8 = undefined;
    var writer = file.writer(init.io, &buffer);
    const out = &writer.interface;
    const catalog = ServerTarget.load(init, config) catch |err| load: {
        if (err != error.ServerConfigMissing or config != null)
            try out.print("Cannot read server config: {s}. The default local server is still available to select.\n", .{@errorName(err)});
        break :load ServerTarget.Catalog{};
    };

    var input: [128]u8 = undefined;
    while (true) {
        try out.writeAll("\nHowl Sessions | No terminal attached\n1. Local (default)\n");
        for (catalog.entries(), 2..) |*entry, index| {
            try out.print("{d}. ", .{index});
            // Lua labels are data, never terminal control sequences.
            for (entry.name()) |byte| try out.writeByte(if (std.ascii.isPrint(byte)) byte else '?');
            try out.writeByte('\n');
        }
        try out.writeAll("Choose a server number (q to quit) > ");
        try out.flush();
        const line = switch (try readCommand(init.io, file, &input)) {
            .quit => return,
            .blank, .invalid => continue,
            .text => |line| line,
        };
        const index = std.fmt.parseUnsigned(usize, line, 10) catch continue;
        if (index == 0 or index > catalog.len + 1) continue;
        const address = if (index == 1) ServerTarget.localAddress(init) catch |err| {
            try out.print("Server unavailable: {s}\n", .{@errorName(err)});
            continue;
        } else catalog.entries()[index - 2].address;
        if (try browse(init, file, out, address, if (address == .local) null else ssh_config)) return;
    }
}

fn browse(init: std.process.Init, tty: std.Io.File, out: *std.Io.Writer, address: ServerTarget.Address, ssh_config: ?[]const u8) !bool {
    var input: [128]u8 = undefined;
    while (true) {
        const body = readInventory(init, address, ssh_config) catch |err| {
            try out.print("Server unavailable: {s}. Choose it again to retry.\n", .{@errorName(err)});
            return false;
        };
        defer init.gpa.free(body);
        const catalog = Inventory.decode(body) catch |err| {
            try out.print("Server inventory was unreadable: {s}\n", .{@errorName(err)});
            return false;
        };
        var choices: [Inventory.max_sessions * Inventory.max_terminals]Choice = undefined;
        var count: usize = 0;
        try out.writeAll("\nSessions and terminals\n");
        for (catalog.sessions()) |*session| {
            try out.print("  {s}\n", .{session.name});
            for (session.terminals(), 1..) |item, position| {
                choices[count] = .{ .session = session.name, .terminal = item.id };
                count += 1;
                if (item.caption.len != 0)
                    try out.print("    {d}. {s}/{d}  {s}\n", .{ count, session.name, item.id, item.caption })
                else
                    try out.print("    {d}. {s}/{d}  term{d}\n", .{ count, session.name, item.id, position });
            }
        }
        if (catalog.sessions().len == 0) try out.writeAll("No sessions.\n");
        const can_manage = switch (address) {
            .local => |endpoint| endpoint == .unix,
            .remote_unix => true,
            .remote => false,
        };
        if (can_manage) try out.writeAll("s NAME: new session | t SESSION: new terminal\n");
        try out.writeAll("Choose a terminal number (r refresh, b servers, q quit) > ");
        try out.flush();
        while (true) {
            const line = switch (try readCommand(init.io, tty, &input)) {
                .quit => return true,
                .blank, .invalid => "",
                .text => |line| line,
            };
            if (std.mem.eql(u8, line, "b")) return false;
            if (std.mem.eql(u8, line, "r")) break;
            if (can_manage and line.len > 2 and line[1] == ' ' and (line[0] == 's' or line[0] == 't')) {
                const session = std.mem.trim(u8, line[2..], " \t");
                const name = Socket.SessionName.parse(session) catch {
                    try out.writeAll("Invalid session name. Try again > ");
                    try out.flush();
                    continue;
                };
                const kind: Client.Protocol.Change.Kind = if (line[0] == 's') .session_new else .terminal_new;
                const result = change(init, address, ssh_config, .{ .kind = kind, .session = name.slice() }) catch |err| {
                    if (err == error.ChangeOutcomeUnknown)
                        try out.writeAll("No creation receipt. Check the refreshed inventory before retrying.\n")
                    else
                        try out.print("Could not create: {s}\n", .{@errorName(err)});
                    break;
                };
                if (result.status != .ok) try out.print("Server refused creation: {s}\n", .{@tagName(result.status)});
                break;
            }
            const index = std.fmt.parseUnsigned(usize, line, 10) catch 0;
            if (index != 0 and index <= count) {
                attach(init, address, ssh_config, choices[index - 1]) catch |err| {
                    if (err == error.DriveInterrupted) return err;
                    try out.print("Attachment ended: {s}\n", .{Attachment.failureMessage(err)});
                };
                break;
            }
            try out.writeAll("Choose a listed terminal, r, b or q > ");
            try out.flush();
        }
    }
}

fn readCommand(io: std.Io, tty: std.Io.File, input: []u8) !Command {
    var read = try tty.readStreaming(io, &.{input});
    if (read == 0) return .quit;
    if (input[read - 1] != '\n') {
        // The controlling TTY is in canonical mode; discard oversized lines.
        while (input[read - 1] != '\n') {
            read = try tty.readStreaming(io, &.{input});
            if (read == 0) return .quit;
        }
        return .invalid;
    }
    const line = std.mem.trim(u8, input[0..read], " \t\r\n");
    if (std.mem.eql(u8, line, "q")) return .quit;
    return if (line.len == 0) .blank else .{ .text = line };
}

fn readInventory(init: std.process.Init, address: ServerTarget.Address, ssh_config: ?[]const u8) ![]u8 {
    const deadline = try Socket.Deadline.start(timeout_ms);
    var connection = try ServerTarget.Connection.open(init, address, ssh_config, deadline);
    defer connection.close(init.io);
    return Client.readInventory(init.gpa, connection.fd(), deadline);
}

fn change(init: std.process.Init, address: ServerTarget.Address, ssh_config: ?[]const u8, request: Client.Protocol.Change) !Client.Protocol.Change.Result {
    const deadline = try Socket.Deadline.start(timeout_ms);
    var connection = try ServerTarget.Connection.open(init, address, ssh_config, deadline);
    defer connection.close(init.io);
    return Client.changeOnStream(connection.fd(), request, deadline);
}

fn attach(init: std.process.Init, address: ServerTarget.Address, ssh_config: ?[]const u8, choice: Choice) !void {
    const deadline = try Socket.Deadline.start(timeout_ms);
    var connection = try ServerTarget.Connection.open(init, address, ssh_config, deadline);
    defer connection.close(init.io);
    return Attachment.run(init.gpa, connection.fd(), choice.session, choice.terminal);
}
