//! Linux host entry point for attach, watch and drive.
const std = @import("std");
const Client = @import("session_client");
const Drive = @import("Drive.zig");
const Hopward = @import("hopward");
const Config = @import("Config.zig");
const Socket = Client.Socket;

/// Choose a single one-shot action, a read-only watch, or duplex drive.
pub const Mode = union(enum) { once: Client.Action, watch, drive, inventory: Client.Protocol.Inventory.View };

/// Connects once and owns the transport until the chosen attach mode returns.
pub fn attach(init: std.process.Init, address: Config.Address, ssh_config: ?[]const u8, mode: Mode, terminal: ?u64, out: *std.Io.Writer) !void {
    if (mode == .once and mode.once == .input and
        (mode.once.input.len == 0 or mode.once.input.len > Client.Protocol.max_input_bytes)) return error.InvalidInputSize;
    switch (address) {
        .local => |endpoint| {
            if (ssh_config != null) return error.SshServerRequired;
            const deadline = try Socket.Deadline.start(3000);
            const fd = try Client.connect(endpoint, deadline);
            defer Socket.close(fd);
            return run(init, fd, deadline, mode, terminal, out);
        },
        .remote => |remote| {
            var draft: Hopward.route_config.Draft = .{};
            const transport = try draft.add_transport(0);
            try transport.name.set("ssh");
            transport.has_name = true;
            transport.kind = .ssh;
            transport.has_kind = true;
            transport.ssh_alias = remote.alias;
            transport.has_ssh_alias = true;
            const route = try draft.add_route(0);
            try route.name.set("server");
            route.has_name = true;
            try route.transport.set("ssh");
            route.has_transport = true;
            route.destination_host = remote.host;
            route.has_destination_host = true;
            route.destination_port = remote.port;
            route.has_destination_port = true;
            var diagnostic: Hopward.route_config.Diagnostic = .{};
            const plan = try draft.resolve(&diagnostic);
            const deadline = try Socket.Deadline.start(3000);
            var connection = try Hopward.Connection.open(init.io, &plan, "server", ssh_config);
            defer connection.close(init.io);
            return run(init, connection.descriptor(), deadline, mode, terminal, out);
        },
    }
}

fn run(init: std.process.Init, fd: std.os.linux.fd_t, deadline: Socket.Deadline, mode: Mode, terminal: ?u64, out: *std.Io.Writer) !void {
    const allocator = init.gpa;
    switch (mode) {
        .drive => return Drive.run(init, fd, terminal, deadline),
        .inventory => |view| return Client.writeInventory(allocator, fd, deadline, view, out),
        .watch => {
            var stream = try Client.Watch.open(fd, terminal, deadline);
            while (try stream.next(allocator)) |snapshot| {
                defer snapshot.deinit(allocator);
                try writeSnapshot(snapshot, out);
                try out.flush();
                try stream.acknowledge();
            }
        },
        .once => |action| {
            const snapshot = try Client.attach(allocator, fd, terminal, action, deadline);
            defer snapshot.deinit(allocator);
            try writeSnapshot(snapshot, out);
            switch (action) {
                .observe => {},
                .input => try out.writeAll("input queued\n"),
                .resize => |size| try out.print("resize applied {d}x{d}\n", .{ size.rows, size.cols }),
            }
        },
    }
}

fn writeSnapshot(snapshot: Client.Snapshot, out: *std.Io.Writer) !void {
    const header = snapshot.header;
    try out.print("attachment {d} revision {d} size {d}x{d} cursor {d},{d} visible={}\n", .{
        header.attachment, header.revision, header.rows, header.cols, header.cursor_row, header.cursor_col, header.cursor_visible,
    });
    try snapshot.write(out);
}
