//! Owns one alternate screen. The pane shows a picker until it borrows a
//! live attachment, then returns to inventory without leaving the screen.
const std = @import("std");
const Client = @import("session_client");
const ServerTarget = @import("server_target");
const Attachment = @import("Attachment.zig");
const Tty = @import("Tty.zig");
const Socket = Client.Socket;
const Inventory = Client.Protocol.Inventory;
const timeout_ms = 3000;
const enter_workspace = "\x1b[?1049h";
const leave_workspace = "\x18\x1b[0m\x1b[?1049l\x1b[0 q\x1b[?25h";
const clear_pane = "\x1b[0m\x1b[H\x1b[2J";

const Choice = struct { session: []const u8, terminal: u64 };
const Command = union(enum) { quit, blank, invalid, text: []const u8 };

/// Opens a single empty pane before connecting to any server.
pub fn run(init: std.process.Init, tty: *const Tty, config: ?[]const u8, ssh_config: ?[]const u8) !void {
    tty.writeScreen(enter_workspace) catch |err| {
        try tty.writeScreen(leave_workspace);
        return err;
    };
    const outcome = chooseServer(init, tty, config, ssh_config);
    try tty.writeScreen(leave_workspace);
    return outcome;
}

fn chooseServer(init: std.process.Init, tty: *const Tty, config: ?[]const u8, ssh_config: ?[]const u8) !void {
    var page: std.Io.Writer.Allocating = .init(init.gpa);
    defer page.deinit();
    const out = &page.writer;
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
        try showPane(tty, &page);
        const line = switch (try readCommand(tty, &input)) {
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
        if (try browse(init, tty, &page, address, if (address == .local) null else ssh_config)) return;
    }
}

fn browse(init: std.process.Init, tty: *const Tty, page: *std.Io.Writer.Allocating, address: ServerTarget.Address, ssh_config: ?[]const u8) !bool {
    const out = &page.writer;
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
        try showPane(tty, page);
        while (true) {
            const line = switch (try readCommand(tty, &input)) {
                .quit => return true,
                .blank, .invalid => "",
                .text => |line| line,
            };
            if (std.mem.eql(u8, line, "b")) return false;
            if (std.mem.eql(u8, line, "r")) break;
            if (can_manage and line.len > 2 and line[1] == ' ' and (line[0] == 's' or line[0] == 't')) {
                const session = std.mem.trim(u8, line[2..], " \t");
                const name = Socket.SessionName.parse(session) catch {
                    try tty.writeScreen("Invalid session name. Try again > ");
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
                attach(init, tty, address, ssh_config, choices[index - 1]) catch |err| {
                    if (err == error.DriveInterrupted) return err;
                    try out.print("Attachment ended: {s}\n", .{Attachment.failureMessage(err)});
                };
                break;
            }
            try tty.writeScreen("Choose a listed terminal, r, b or q > ");
        }
    }
}

fn showPane(tty: *const Tty, page: *std.Io.Writer.Allocating) !void {
    try tty.writeScreen(clear_pane);
    try tty.writeScreen(page.written());
    page.clearRetainingCapacity();
}

fn readCommand(tty: *const Tty, input: []u8) !Command {
    var read = try tty.readCooked(input);
    if (read == 0) return .quit;
    if (input[read - 1] != '\n') {
        // The controlling TTY is in canonical mode; discard oversized lines.
        while (input[read - 1] != '\n') {
            read = try tty.readCooked(input);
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

fn attach(init: std.process.Init, tty: *const Tty, address: ServerTarget.Address, ssh_config: ?[]const u8, choice: Choice) !void {
    const deadline = try Socket.Deadline.start(timeout_ms);
    var connection = try ServerTarget.Connection.open(init, address, ssh_config, deadline);
    defer connection.close(init.io);
    return Attachment.run(init.gpa, tty, connection.fd(), choice.session, choice.terminal, .pane);
}
