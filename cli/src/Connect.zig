//! Owns the selected local or SSH stream for one CLI request.
const std = @import("std");
const Client = @import("session_client");
const Hopward = @import("hopward");
const Config = @import("Config.zig");
const Socket = Client.Socket;

/// An inventory read or one operation on an explicitly scoped terminal.
pub const Mode = union(enum) {
    once: struct { session: []const u8, terminal: u64, action: Client.Action },
    inventory: Client.Protocol.Inventory.View,
    scrollback: Client.Protocol.Scrollback,
};

/// Opens and closes the transport around one operation.
pub fn run(init: std.process.Init, address: Config.Address, ssh_config: ?[]const u8, mode: Mode, out: *std.Io.Writer) !void {
    switch (address) {
        .local => |endpoint| {
            if (ssh_config != null) return error.SshServerRequired;
            const deadline = try Socket.Deadline.start(3000);
            const fd = try Client.connect(endpoint, deadline);
            defer Socket.close(fd);
            return runConnected(init, fd, deadline, mode, out);
        },
        .remote_unix => |remote| {
            const deadline = try Socket.Deadline.start(3000);
            var connection = try Hopward.Connection.openUnix(init.io, remote.alias.slice(), remote.path.slice(), ssh_config);
            defer connection.close(init.io);
            return runConnected(init, connection.descriptor(), deadline, mode, out);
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
            return runConnected(init, connection.descriptor(), deadline, mode, out);
        },
    }
}

fn runConnected(init: std.process.Init, fd: std.os.linux.fd_t, deadline: Socket.Deadline, mode: Mode, out: *std.Io.Writer) !void {
    const allocator = init.gpa;
    if (mode == .once and mode.once.action == .input and
        (mode.once.action.input.len == 0 or mode.once.action.input.len > Client.Protocol.max_input_bytes)) return error.InvalidInputSize;
    switch (mode) {
        .inventory => |view| return Client.writeInventory(allocator, fd, deadline, view, out),
        .scrollback => |request| return Client.writeScrollback(allocator, fd, deadline, request, out),
        .once => |request| {
            const snapshot = try Client.attach(allocator, fd, request.session, request.terminal, request.action, deadline);
            defer snapshot.deinit(allocator);
            switch (request.action) {
                .observe => try snapshot.write(out),
                .input => try out.writeAll("input queued\n"),
                .resize => |size| try out.print("resize applied {d}x{d}\n", .{ size.rows, size.cols }),
            }
        },
    }
}
