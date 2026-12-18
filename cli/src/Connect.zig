//! Owns the selected local or SSH stream for one CLI request.
const std = @import("std");
const Client = @import("session_client");
const ServerTarget = @import("server_target");
const Socket = Client.Socket;

/// An inventory read or one operation on an explicitly scoped terminal.
pub const Mode = union(enum) {
    once: struct { session: []const u8, terminal: u64, action: Client.Action },
    inventory: Client.Protocol.Inventory.View,
    scrollback: Client.Protocol.Scrollback,
};

/// Opens and closes the transport around one operation.
pub fn run(init: std.process.Init, address: ServerTarget.Address, ssh_config: ?[]const u8, mode: Mode, out: *std.Io.Writer) !void {
    const deadline = try Socket.Deadline.start(3000);
    var connection = try ServerTarget.Connection.open(init, address, ssh_config, deadline);
    defer connection.close(init.io);
    return runConnected(init, connection.fd(), deadline, mode, out);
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
